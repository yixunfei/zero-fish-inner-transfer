import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

const discoveryPort = 47590;
final _group = InternetAddress('239.255.42.99');
final _broadcast = InternetAddress('255.255.255.255');
final _wifiName = RegExp(r'wi-?fi|wlan|wireless|无线', caseSensitive: false);
const _interval = Duration(seconds: 2);
const _expiry = Duration(seconds: 7);
const _interfaceTimeout = Duration(seconds: 3);
const _maxInterfaceQueries = 2;
const _maxInterfaceRetryDelay = Duration(seconds: 60);
const _discoveryTag = 'zero-inner-chat';

class LocalAddress {
  const LocalAddress(this.interface, this.endpoint);

  final NetworkInterface interface;
  final Endpoint endpoint;
}

class NearbyDevice {
  const NearbyDevice(
    this.id,
    this.name,
    this.endpoint,
    this.lastSeen, {
    this.supportsIdentity = false,
  });

  final String id;
  final String name;
  final Endpoint endpoint;
  final Duration lastSeen;
  final bool supportsIdentity;
}

class DiscoveredDevices {
  final _routes = <String, Map<Endpoint, NearbyDevice>>{};

  bool contains(String id, Endpoint endpoint) =>
      _routes[id]?.containsKey(endpoint) ?? false;

  List<NearbyDevice> get candidates => [
    for (final routes in _routes.values) ...routes.values,
  ];

  List<NearbyDevice> preferredDevices(bool Function(NearbyDevice) prefer) => [
    for (final routes in _routes.values)
      routes.values.firstWhere(prefer, orElse: () => routes.values.first),
  ];

  bool observe(NearbyDevice device) {
    final routes = _routes[device.id];
    final endpoint = device.endpoint;
    if (routes != null) {
      final previous = routes[endpoint];
      if (previous != null) {
        routes[endpoint] = device;
        return previous.name != device.name ||
            previous.supportsIdentity != device.supportsIdentity;
      }
      if (routes.length >= 8) return false;
    }

    MapEntry<String, Map<Endpoint, NearbyDevice>>? owner;
    for (final entry in _routes.entries) {
      if (entry.value.containsKey(endpoint)) {
        owner = entry;
        break;
      }
    }
    if (routes == null && _routes.length >= 256 && owner?.value.length != 1) {
      return false;
    }
    if (owner != null) {
      owner.value.remove(endpoint);
      if (owner.value.isEmpty) _routes.remove(owner.key);
    }
    (_routes[device.id] ??= {})[endpoint] = device;
    return true;
  }

  bool expireBefore(Duration oldest) {
    var changed = false;
    _routes.removeWhere((_, routes) {
      final before = routes.length;
      routes.removeWhere((_, device) => device.lastSeen < oldest);
      if (routes.length != before) changed = true;
      return routes.isEmpty;
    });
    return changed;
  }

  void clear() => _routes.clear();
}

class Discovery {
  Discovery({
    required this.port,
    required this.sessionId,
    required this.name,
    required this.announce,
    required this.update,
    required this.onNetworkChanged,
    Future<List<NetworkInterface>> Function()? listInterfaces,
    this.udpPort = discoveryPort,
    this.supportsIdentity = false,
  }) : _listInterfaces = listInterfaces ?? _systemInterfaces;

  final int port;
  final int udpPort;
  final String sessionId;
  final bool supportsIdentity;
  final String Function() name;
  final bool Function() announce;
  final void Function(bool changed) update;
  final void Function() onNetworkChanged;
  final Future<List<NetworkInterface>> Function() _listInterfaces;
  final _clock = Stopwatch()..start();
  final _devices = DiscoveredDevices();
  RawDatagramSocket? _socket;
  Timer? _timer;
  var _generation = 0;
  var _interfaceQueries = 0;
  var _interfaceTimeouts = 0;
  Duration _retryInterfacesAt = Duration.zero;
  int? _pollingGeneration;
  bool _refreshAgain = false;
  Set<(int, InternetAddress)>? _network;
  List<LocalAddress>? _lastKnownAddresses;

  List<LocalAddress>? get lastKnownAddresses => _lastKnownAddresses;
  List<LocalAddress> get addresses =>
      hasInterfaceSnapshot ? _lastKnownAddresses! : const [];
  bool get hasInterfaceSnapshot => _network != null;
  List<NearbyDevice> get candidates => _devices.candidates;
  List<NearbyDevice> preferredDevices(bool Function(NearbyDevice) prefer) =>
      _devices.preferredDevices(prefer);
  bool get multicastReady => _socket != null;

  bool hasCandidate(String id, Endpoint endpoint) =>
      _devices.contains(id, endpoint);

  void start() {
    if (_timer != null) return;
    _timer = Timer.periodic(_interval, (_) {
      if (_pollingGeneration == _generation) {
        _maintainDiscovery();
      }
      unawaited(refresh());
    });
    unawaited(refresh());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _invalidateNetwork();
  }

  void resetNetwork() {
    _invalidateNetwork();
    _interfaceTimeouts = 0;
    _retryInterfacesAt = Duration.zero;
    onNetworkChanged();
    update(true);
    unawaited(refresh());
  }

  void _invalidateNetwork() {
    _generation++;
    _network = null;
    _clearDiscovery();
  }

  void _clearDiscovery() {
    _socket?.close();
    _socket = null;
    _devices.clear();
  }

  Future<void> refresh() async {
    if (_timer == null) return;
    final generation = _generation;
    if (_pollingGeneration == generation) {
      _refreshAgain = true;
      return;
    }
    _pollingGeneration = generation;
    _refreshAgain = false;
    try {
      await _poll(generation);
    } finally {
      if (_pollingGeneration == generation) {
        _pollingGeneration = null;
        if (_refreshAgain) unawaited(refresh());
      }
    }
  }

  Future<void> _poll(int generation) async {
    final interfaces = await _readInterfaces(generation);
    if (generation != _generation) return;
    if (interfaces == null) {
      _maintainDiscovery();
      return;
    }
    final current = [
      for (final interface in interfaces)
        for (final address in interface.addresses)
          LocalAddress(interface, Endpoint(address, port)),
    ];
    current.sort((a, b) {
      final priority = _addressPriority(a).compareTo(_addressPriority(b));
      if (priority != 0) return priority;
      final address = a.endpoint.toString().compareTo(b.endpoint.toString());
      return address == 0
          ? a.interface.index.compareTo(b.interface.index)
          : address;
    });
    final interfacesWithAddresses = {
      for (final route in current)
        (route.interface.index, route.endpoint.address),
    };
    final previous = _network;
    var changed = false;
    if (previous == null ||
        previous.length != interfacesWithAddresses.length ||
        !previous.containsAll(interfacesWithAddresses)) {
      _network = interfacesWithAddresses;
      _lastKnownAddresses = List.unmodifiable(current);
      _clearDiscovery();
      if (previous != null) onNetworkChanged();
      changed = true;
    }
    if (generation != _generation) return;
    if (_socket == null && interfaces.isNotEmpty) {
      final opened = await _open(interfaces);
      if (generation != _generation) {
        opened?.close();
        return;
      }
      _socket = opened;
      changed = changed || opened != null;
    }
    _maintainDiscovery(changed: changed);
  }

  Future<List<NetworkInterface>?> _readInterfaces(int generation) async {
    if (_interfaceQueries >= _maxInterfaceQueries ||
        _clock.elapsed < _retryInterfacesAt) {
      return null;
    }
    _interfaceQueries++;
    try {
      final result = await Future.sync(
        _listInterfaces,
      ).timeout(_interfaceTimeout);
      if (generation == _generation) {
        _interfaceTimeouts = 0;
        _retryInterfacesAt = Duration.zero;
      }
      return result;
    } on TimeoutException {
      if (generation != _generation) return null;
      // An OS query may never return. Retry with backoff to bound the rate
      // of new queries, and only use results received within their deadline.
      if (_interfaceTimeouts < 6) _interfaceTimeouts++;
      if (_interfaceTimeouts > 1) {
        final delay = _interval * (1 << (_interfaceTimeouts - 1));
        _retryInterfacesAt =
            _clock.elapsed +
            (delay > _maxInterfaceRetryDelay ? _maxInterfaceRetryDelay : delay);
      }
      return null;
    } on SocketException {
      return null;
    } finally {
      _interfaceQueries--;
    }
  }

  void _maintainDiscovery({bool changed = false}) {
    final expired = _devices.expireBefore(_clock.elapsed - _expiry);
    update(changed || expired);
    if (announce()) _advertise();
  }

  int _addressPriority(LocalAddress route) {
    if (route.endpoint.address.isLinkLocal) return 2;
    return _wifiName.hasMatch(route.interface.name) ? 0 : 1;
  }

  static Future<List<NetworkInterface>> _systemInterfaces() =>
      NetworkInterface.list(
        includeLinkLocal: true,
        type: InternetAddressType.IPv4,
      );

  Future<RawDatagramSocket?> _open(List<NetworkInterface> interfaces) async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        udpPort,
        ttl: 1,
      );
      var joined = false;
      for (final interface in interfaces) {
        try {
          socket.joinMulticast(_group, interface);
          joined = true;
        } on SocketException {
          // A virtual adapter or a changing interface can reject membership.
        } on OSError {
          // Continue on the remaining interfaces.
        }
      }
      if (!joined) {
        try {
          socket.joinMulticast(_group);
        } on Exception {
          // Broadcast and manual connection are still available.
        }
      }
      socket.broadcastEnabled = true;
      socket.writeEventsEnabled = false;
      socket.listen(
        (event) {
          if (event == RawSocketEvent.read && identical(_socket, socket)) {
            for (
              var packet = socket.receive();
              packet != null;
              packet = socket.receive()
            ) {
              _receive(packet);
            }
          }
        },
        onError: (Object _) {
          socket.close();
          if (identical(_socket, socket)) {
            _socket = null;
            update(true);
          }
        },
      );
      return socket;
    } on Exception {
      return null;
    }
  }

  void _advertise() {
    final socket = _socket;
    if (socket == null) return;
    final payload = utf8.encode(
      jsonEncode({
        'app': _discoveryTag,
        'version': protocolVersion,
        'id': sessionId,
        'name': name(),
        'port': port,
        if (supportsIdentity) 'identity': true,
      }),
    );
    try {
      socket.send(payload, _broadcast, udpPort);
    } on SocketException {
      // Keep multicast available when the network blocks broadcast.
    }
    for (final route in addresses) {
      try {
        // IPPROTO_IP / IP_MULTICAST_IF uses an IPv4 address as its value.
        socket.setRawOption(
          RawSocketOption(
            0,
            Platform.isWindows ? 9 : 32,
            route.endpoint.address.rawAddress,
          ),
        );
        socket.send(payload, _group, udpPort);
      } on Exception {
        // Address changes may race the poll. Manual addresses remain usable.
      }
    }
  }

  void _receive(Datagram packet) {
    if (packet.data.length > 512 ||
        addresses.any((route) => route.endpoint.address == packet.address)) {
      return;
    }
    try {
      final message = jsonObject(jsonDecode(utf8.decode(packet.data)));
      if (message['app'] != _discoveryTag ||
          message['version'] != protocolVersion) {
        return;
      }
      final id = jsonString(message, 'id');
      final name = jsonString(message, 'name');
      final port = message['port'];
      if (!jobIdPattern.hasMatch(id) ||
          id == sessionId ||
          !validAlias(name) ||
          port is! int ||
          port < 1 ||
          port > 65535) {
        return;
      }
      final endpoint = Endpoint(packet.address, port);
      if (_devices.observe(
        NearbyDevice(
          id,
          name,
          endpoint,
          _clock.elapsed,
          supportsIdentity: message['identity'] == true,
        ),
      )) {
        update(true);
      }
    } on FormatException {
      // Ignore unrelated or malformed multicast datagrams.
    }
  }
}
