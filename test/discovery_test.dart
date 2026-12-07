import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zero_fish_inner_transfer/core/discovery.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/core/nearby_verification.dart';
import 'package:zero_fish_inner_transfer/core/transfer_service.dart'
    show TransferCancellation;

void main() {
  test('初次使用时也会核验支持设备资料的附近端点', () async {
    final endpoint = Endpoint(InternetAddress('192.168.1.20'), 47591);
    final device = NearbyDevice(
      newJobId(),
      '公告名称',
      endpoint,
      Duration.zero,
      supportsIdentity: true,
    );
    final identity = PeerIdentity(
      '应用名称',
      'a' * 64,
      device: const DeviceDescription('Android', '系统名称', model: '型号'),
    );
    final done = Completer<void>();
    final verification = NearbyVerification(
      probe: (_, _, _) async => throw StateError('新设备应通过 TLS 读取资料'),
      identify: (target, id, _) async {
        expect(target, endpoint);
        expect(id, device.id);
        return identity;
      },
      update: done.complete,
    );
    verification.refresh([device], enabled: true, pairedNames: {});
    await done.future.timeout(const Duration(seconds: 2));
    expect(verification.peer(device), identity);
  });

  test('同一设备保留各端点并优先展示已核验地址，端点独立过期', () {
    final devices = DiscoveredDevices();
    final first = Endpoint(InternetAddress('192.168.1.20'), 47591);
    final alternate = Endpoint(InternetAddress('192.168.2.20'), 47591);
    final sameName = Endpoint(InternetAddress('192.168.1.21'), 47591);

    expect(
      devices.observe(NearbyDevice('a', '开发机', first, Duration.zero)),
      true,
    );
    expect(
      devices.observe(
        NearbyDevice('a', '开发机', alternate, const Duration(seconds: 2)),
      ),
      true,
    );
    expect(
      devices.observe(
        NearbyDevice('b', '开发机', sameName, const Duration(seconds: 2)),
      ),
      true,
    );
    expect(devices.candidates.map((peer) => peer.endpoint), [
      first,
      alternate,
      sameName,
    ]);
    expect(
      devices.preferredDevices((_) => false).map((peer) => peer.endpoint),
      [first, sameName],
    );
    expect(
      devices
          .preferredDevices((peer) => peer.endpoint == alternate)
          .map((peer) => peer.endpoint),
      [alternate, sameName],
    );

    expect(
      devices.observe(
        NearbyDevice('a', '开发机', first, const Duration(seconds: 4)),
      ),
      false,
    );
    expect(devices.expireBefore(const Duration(seconds: 2)), false);
    expect(devices.expireBefore(const Duration(seconds: 3)), true);
    expect(
      devices
          .preferredDevices((peer) => peer.endpoint == alternate)
          .single
          .endpoint,
      first,
    );
    expect(devices.expireBefore(const Duration(seconds: 5)), true);
    expect(devices.candidates, isEmpty);
  });

  test('同一端点发布新进程标识时替换旧条目，保留旧进程的其他端点', () async {
    final devices = DiscoveredDevices();
    final endpoint = Endpoint(InternetAddress('192.168.1.20'), 47591);
    final alternate = Endpoint(InternetAddress('192.168.2.20'), 47591);
    final old = NearbyDevice('old', '开发机', endpoint, Duration.zero);
    final originalAlternate = NearbyDevice(
      'old',
      '开发机',
      alternate,
      Duration.zero,
    );
    final restarted = NearbyDevice(
      'new',
      '开发机',
      endpoint,
      const Duration(seconds: 1),
    );
    final identity = PeerIdentity('开发机', 'a' * 64);
    final replies = <Completer<PeerIdentity?>>[];
    var elapsed = Duration.zero;
    final verification = NearbyVerification(
      elapsed: () => elapsed,
      probe: (_, _, _) {
        final reply = Completer<PeerIdentity?>();
        replies.add(reply);
        return reply.future;
      },
      update: () {},
    );
    void refresh() => verification.refresh(
      devices.candidates,
      enabled: true,
      pairedNames: {identity.name},
    );

    devices.observe(old);
    devices.observe(originalAlternate);
    refresh();
    replies.single.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(old), identity);

    elapsed = const Duration(seconds: 2);
    expect(devices.observe(restarted), isTrue);
    refresh();
    expect(devices.candidates, [originalAlternate, restarted]);
    expect(
      devices.preferredDevices((peer) => verification.peer(peer) != null),
      [originalAlternate, restarted],
    );
    expect(verification.peer(old), isNull);
    expect(verification.peer(restarted), isNull);
    replies.last.completeError(const SocketException('探测失败'));
    await Future<void>.delayed(Duration.zero);

    elapsed = const Duration(seconds: 4);
    refresh();
    expect(replies, hasLength(3));
    replies.last.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(restarted), identity);

    final moved = NearbyDevice(
      'new',
      '开发机',
      alternate,
      const Duration(seconds: 2),
    );
    expect(devices.observe(moved), isTrue);
    expect(devices.candidates, [restarted, moved]);
    expect(devices.preferredDevices((_) => false), [restarted]);
  });

  test('发现表满时允许同址替换，新增分组受限时保留原路线', () {
    final devices = DiscoveredDevices();
    final address = InternetAddress('192.168.1.20');
    final advertised = [
      for (var index = 0; index < 256; index++)
        NearbyDevice(
          '$index',
          '设备',
          Endpoint(address, 48000 + index),
          Duration.zero,
        ),
    ];
    for (final device in advertised) {
      expect(devices.observe(device), isTrue);
    }
    final alternate = NearbyDevice(
      '0',
      '设备',
      Endpoint(address, 49000),
      Duration.zero,
    );
    expect(devices.observe(alternate), isTrue);
    NearbyDevice replacement(NearbyDevice device) =>
        NearbyDevice('new', '设备', device.endpoint, const Duration(seconds: 1));
    expect(devices.observe(replacement(advertised.first)), isFalse);
    expect(devices.candidates, contains(advertised.first));
    expect(devices.observe(replacement(advertised[1])), isTrue);
    expect(devices.preferredDevices((_) => false), hasLength(256));
    expect(devices.candidates, isNot(contains(advertised[1])));
    expect(devices.expireBefore(const Duration(seconds: 1)), isTrue);
    expect(devices.candidates.single.endpoint, advertised[1].endpoint);
  });

  test('停止后重新发现时立即查询新网络，忽略旧接口结果', () async {
    final oldInterfaces = await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    );
    final oldQuery = Completer<List<NetworkInterface>>();
    final nextUpdate = Completer<void>();
    final seen = <List<LocalAddress>>[];
    var queries = 0;
    late final Discovery discovery;
    discovery = Discovery(
      port: 47591,
      sessionId: newJobId(),
      name: () => '验证设备',
      announce: () => false,
      update: (_) {
        seen.add(discovery.addresses);
        if (!nextUpdate.isCompleted) nextUpdate.complete();
      },
      onNetworkChanged: () {},
      listInterfaces: () {
        queries++;
        return queries == 1 ? oldQuery.future : Future.value([]);
      },
    );
    try {
      discovery.start();
      discovery.stop();
      discovery.start();
      expect(queries, 2);
      await nextUpdate.future.timeout(const Duration(seconds: 2));
      oldQuery.complete(oldInterfaces);
      await Future<void>.delayed(Duration.zero);
      expect(seen.single, isEmpty);
      expect(discovery.addresses, isEmpty);
    } finally {
      discovery.stop();
      if (!oldQuery.isCompleted) oldQuery.complete([]);
    }
  });

  test('显式重置时先清除旧网络状态，再等待接口查询', () async {
    final interfaces = await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    );
    final querying = Completer<List<NetworkInterface>>();
    final firstUpdate = Completer<void>();
    final refreshed = Completer<void>();
    var invalidated = 0;
    var updates = 0;
    var queries = 0;
    final discovery = Discovery(
      port: 47591,
      sessionId: newJobId(),
      name: () => '验证设备',
      announce: () => false,
      update: (_) {
        updates++;
        if (updates == 1) firstUpdate.complete();
        if (updates == 3) refreshed.complete();
      },
      onNetworkChanged: () => invalidated++,
      listInterfaces: () =>
          ++queries == 1 ? Future.value(interfaces) : querying.future,
    );
    try {
      discovery.start();
      await firstUpdate.future.timeout(const Duration(seconds: 2));
      expect(discovery.addresses, isNotEmpty);
      final previous = discovery.addresses;
      discovery.resetNetwork();
      expect(invalidated, 1);
      expect(updates, 2);
      expect(discovery.addresses, isEmpty);
      expect(discovery.hasInterfaceSnapshot, isFalse);
      expect(discovery.lastKnownAddresses, previous);
      querying.complete(interfaces);
      await refreshed.future.timeout(const Duration(seconds: 2));
      expect(discovery.hasInterfaceSnapshot, isTrue);
      expect(discovery.addresses, isNotEmpty);
    } finally {
      discovery.stop();
      if (!querying.isCompleted) querying.complete([]);
    }
  });

  test('接口查询挂起后自动取得新快照，迟到结果不会恢复旧网络', () async {
    final native = await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    );
    final interface = native.first;
    final old = _ListedInterface(interface.name, interface.index, [
      interface.addresses.first,
    ]);
    final next = _ListedInterface(interface.name, interface.index + 1000, [
      interface.addresses.first,
    ]);
    final stalled = Completer<List<NetworkInterface>>();
    final stalledRetry = Completer<List<NetworkInterface>>();
    final initial = Completer<void>();
    final recovered = Completer<void>();
    final reserved = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final udpPort = reserved.port;
    reserved.close();
    var queries = 0;
    var changes = 0;
    late final Discovery discovery;
    discovery = Discovery(
      port: 47591,
      udpPort: udpPort,
      sessionId: newJobId(),
      name: () => '验证设备',
      announce: () => false,
      update: (_) {
        final current = discovery.addresses.singleOrNull?.interface;
        if (current == old && !initial.isCompleted) initial.complete();
        if (current == next && !recovered.isCompleted) recovered.complete();
      },
      onNetworkChanged: () => changes++,
      listInterfaces: () => switch (++queries) {
        1 => Future.value([old]),
        2 => stalled.future,
        3 => stalledRetry.future,
        _ => Future.value([next]),
      },
    );
    try {
      discovery.start();
      await initial.future.timeout(const Duration(seconds: 2));
      final polling = discovery.refresh();
      expect(queries, 2);
      expect(discovery.addresses.single.interface, same(old));
      await recovered.future.timeout(const Duration(seconds: 14));
      expect(stalled.isCompleted, isFalse);
      expect(stalledRetry.isCompleted, isFalse);
      expect(changes, 1);

      stalled.complete([old]);
      await polling;
      await Future<void>.delayed(Duration.zero);
      expect(discovery.addresses.single.interface, same(next));
      expect(changes, 1);
    } finally {
      discovery.stop();
      if (!stalled.isCompleted) stalled.complete([old]);
      stalledRetry.complete([old]);
    }
  });

  test('同一 IPv4 的接口换序保留设备和核验，实际移除接口才重置', () async {
    final native = await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    );
    final actual = native.firstWhere(
      (entry) => entry.addresses.any((ip) => !ip.isLoopback && !ip.isLinkLocal),
      orElse: () => native.first,
    );
    final address = actual.addresses.first;
    final first = _ListedInterface('Ethernet A', actual.index, [address]);
    final second = _ListedInterface('Ethernet B', actual.index + 1000, [
      address,
    ]);
    var interfaces = <NetworkInterface>[first, second];
    final reserved = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final port = reserved.port;
    reserved.close();
    final sender = await RawDatagramSocket.bind(
      InternetAddress('127.0.0.2'),
      0,
    );
    final listening = Completer<void>();
    final verified = Completer<void>();
    final identity = PeerIdentity('配对验证设备', 'a' * 64);
    final verification = NearbyVerification(
      probe: (_, _, _) async => identity,
      update: () {
        if (!verified.isCompleted) verified.complete();
      },
    );
    var networkChanges = 0;
    late final Discovery discovery;
    discovery = Discovery(
      port: 47591,
      udpPort: port,
      sessionId: newJobId(),
      name: () => '验证设备',
      announce: () => false,
      listInterfaces: () async => interfaces,
      update: (_) {
        if (discovery.multicastReady && !listening.isCompleted) {
          listening.complete();
        }
        verification.refresh(
          discovery.candidates,
          enabled: true,
          pairedNames: {identity.name},
        );
      },
      onNetworkChanged: () {
        networkChanges++;
        verification.reset();
      },
    );
    try {
      discovery.start();
      await listening.future.timeout(const Duration(seconds: 2));
      sender.send(
        utf8.encode(
          jsonEncode({
            'app': 'zero-inner-chat',
            'version': protocolVersion,
            'id': newJobId(),
            'name': identity.name,
            'port': 47591,
          }),
        ),
        InternetAddress.loopbackIPv4,
        port,
      );
      await verified.future.timeout(const Duration(seconds: 2));
      final peer = discovery.candidates.single;
      final initialOrder = discovery.addresses
          .map((route) => route.interface.index)
          .toList();
      expect(verification.peer(peer), identity);

      interfaces = [second, first];
      await discovery.refresh();
      expect(networkChanges, 0);
      expect(
        discovery.addresses.map((route) => route.interface.index),
        initialOrder,
      );
      expect(discovery.candidates.single, peer);
      expect(verification.peer(peer), identity);

      interfaces = [first];
      await discovery.refresh();
      expect(networkChanges, 1);
      expect(discovery.candidates, isEmpty);
      expect(verification.peer(peer), isNull);
    } finally {
      discovery.stop();
      sender.close();
    }
  });

  test('接口枚举失败保留已有网络，确认接口为空后才清除设备', () async {
    final interfaces = await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    );
    final reserved = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final port = reserved.port;
    reserved.close();
    final sender = await RawDatagramSocket.bind(
      InternetAddress('127.0.0.2'),
      0,
    );
    final listening = Completer<void>();
    final seen = Completer<void>();
    final seenDuringFailure = Completer<void>();
    var readInterfaces = () async => interfaces;
    var resets = 0;
    late final Discovery discovery;
    discovery = Discovery(
      port: 47591,
      udpPort: port,
      sessionId: newJobId(),
      name: () => '验证设备',
      announce: () => false,
      listInterfaces: () => readInterfaces(),
      onNetworkChanged: () => resets++,
      update: (_) {
        if (discovery.multicastReady && !listening.isCompleted) {
          listening.complete();
        }
        if (discovery.candidates.isNotEmpty && !seen.isCompleted) {
          seen.complete();
        }
        if (discovery.candidates.length == 2 &&
            !seenDuringFailure.isCompleted) {
          seenDuringFailure.complete();
        }
      },
    );
    void announce(int endpointPort) {
      sender.send(
        utf8.encode(
          jsonEncode({
            'app': 'zero-inner-chat',
            'version': protocolVersion,
            'id': newJobId(),
            'name': '已发现的设备',
            'port': endpointPort,
          }),
        ),
        InternetAddress.loopbackIPv4,
        port,
      );
    }

    try {
      discovery.start();
      await listening.future.timeout(const Duration(seconds: 2));
      announce(47591);
      await seen.future.timeout(const Duration(seconds: 2));
      final addresses = discovery.addresses;
      final candidate = discovery.candidates.single;

      readInterfaces = () async =>
          throw const SocketException('fixture: interface query failed');
      await discovery.refresh();
      expect(discovery.addresses, addresses);
      expect(discovery.candidates, [candidate]);
      expect(discovery.multicastReady, isTrue);
      expect(resets, 0);
      announce(47592);
      await seenDuringFailure.future.timeout(const Duration(seconds: 2));

      readInterfaces = () async => [];
      await discovery.refresh();
      expect(discovery.hasInterfaceSnapshot, isTrue);
      expect(discovery.addresses, isEmpty);
      expect(discovery.candidates, isEmpty);
      expect(discovery.multicastReady, isFalse);
      expect(resets, 1);

      readInterfaces = () async => interfaces;
      await discovery.refresh();
      expect(
        discovery.addresses.map((route) => route.endpoint),
        addresses.map((route) => route.endpoint),
      );
      expect(discovery.multicastReady, isTrue);
      expect(resets, 2);
    } finally {
      discovery.stop();
      sender.close();
    }
  });

  test('接口查询挂起时，仍按各自的 UDP 公告移除过期端点', () async {
    final interfaces = await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    );
    final reserved = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final port = reserved.port;
    reserved.close();
    final sender = await RawDatagramSocket.bind(
      InternetAddress('127.0.0.2'),
      0,
    );
    final stalled = Completer<List<NetworkInterface>>();
    final retry = Completer<List<NetworkInterface>>();
    final checking = Completer<void>();
    final listening = Completer<void>();
    final bothSeen = Completer<void>();
    final oneExpired = Completer<void>();
    final id = newJobId();
    void announce(int endpointPort) {
      sender.send(
        utf8.encode(
          jsonEncode({
            'app': 'zero-inner-chat',
            'version': protocolVersion,
            'id': id,
            'name': '双端点设备',
            'port': endpointPort,
          }),
        ),
        InternetAddress.loopbackIPv4,
        port,
      );
    }

    late final Discovery discovery;
    var queries = 0;
    discovery = Discovery(
      port: 47591,
      udpPort: port,
      sessionId: newJobId(),
      name: () => '验证设备',
      announce: () => false,
      onNetworkChanged: () {},
      update: (_) {
        if (discovery.multicastReady && !listening.isCompleted) {
          listening.complete();
        }
        final ports = discovery.candidates
            .map((peer) => peer.endpoint.port)
            .toSet();
        if (ports.length == 2 && !bothSeen.isCompleted) bothSeen.complete();
        if (bothSeen.isCompleted &&
            ports.length == 1 &&
            ports.contains(47592) &&
            !oneExpired.isCompleted) {
          oneExpired.complete();
        }
      },
      listInterfaces: () {
        if (++queries == 1) return Future.value(interfaces);
        if (!checking.isCompleted) checking.complete();
        return queries == 2 ? stalled.future : retry.future;
      },
    );
    Timer? keepAlive;
    try {
      discovery.start();
      await listening.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw StateError('未打开 UDP 发现套接字'),
      );
      // On Windows the first loopback packet can be lost during socket startup.
      final advertiseBoth = Timer.periodic(const Duration(milliseconds: 50), (
        _,
      ) {
        announce(47591);
        announce(47592);
      });
      try {
        await bothSeen.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () => throw StateError('未收到两个回环公告'),
        );
      } finally {
        advertiseBoth.cancel();
      }
      keepAlive = Timer.periodic(
        const Duration(seconds: 1),
        (_) => announce(47592),
      );
      await checking.future.timeout(const Duration(seconds: 3));
      await oneExpired.future.timeout(const Duration(seconds: 9));
      expect(stalled.isCompleted, isFalse);
      expect(retry.isCompleted, isFalse);
      expect(queries, 3);
      expect(discovery.candidates.single.endpoint.port, 47592);
    } finally {
      keepAlive?.cancel();
      discovery.stop();
      sender.close();
      stalled.complete(interfaces);
      retry.complete(interfaces);
    }
  });

  test('端点离线再上线时丢弃旧核验，重新核验才能恢复标记', () async {
    final id = newJobId();
    final endpoint = Endpoint(InternetAddress.loopbackIPv4, 47591);
    final identity = PeerIdentity('已配对设备', 'a' * 64);
    final original = NearbyDevice(id, identity.name, endpoint, Duration.zero);
    const returnedAt = Duration(seconds: 2);
    final returned = NearbyDevice(id, identity.name, endpoint, returnedAt);
    final replies = <Completer<PeerIdentity?>>[];
    final requests = <TransferCancellation>[];
    var elapsed = Duration.zero;
    var updates = 0;
    final verification = NearbyVerification(
      elapsed: () => elapsed,
      probe: (_, _, cancellation) {
        requests.add(cancellation);
        final reply = Completer<PeerIdentity?>();
        replies.add(reply);
        return reply.future;
      },
      update: () => updates++,
    );
    void refresh(List<NearbyDevice> devices) => verification.refresh(
      devices,
      enabled: true,
      pairedNames: {identity.name},
    );

    refresh([original]);
    elapsed = const Duration(seconds: 1);
    refresh([]);
    elapsed = returnedAt;
    refresh([returned]);
    replies.single.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(returned), isNull);
    expect(requests.single.cancelled, isTrue);
    expect(updates, 0);

    refresh([returned]);
    expect(replies, hasLength(2));
    replies.last.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(returned), identity);
    expect(updates, 1);

    elapsed = const Duration(seconds: 14);
    refresh([returned]);
    expect(replies, hasLength(3));
    requests.last
        .cancel(); // The network probe timed out with the endpoint still present.
    replies.last.complete(null);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(returned), isNull);
    expect(updates, 2);
    elapsed = const Duration(seconds: 16);
    refresh([returned]);
    expect(replies, hasLength(3));
    elapsed = const Duration(seconds: 26);
    refresh([returned]);
    replies.last.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(returned), identity);
  });

  test('大量新端点出现时，已核验设备在到期前得到复核', () async {
    final paired = NearbyDevice(
      newJobId(),
      '已配对设备',
      Endpoint(InternetAddress.loopbackIPv4, 47591),
      Duration.zero,
    );
    final devices = [
      for (var port = 48000; port < 48030; port++)
        NearbyDevice(
          newJobId(),
          '新设备',
          Endpoint(InternetAddress.loopbackIPv4, port),
          Duration.zero,
        ),
      paired,
    ];
    final identity = PeerIdentity(paired.name, 'a' * 64);
    final renewedAt = <int>[];
    final checkedNew = <String>{};
    var elapsed = Duration.zero;
    final verification = NearbyVerification(
      elapsed: () => elapsed,
      update: () {},
      probe: (_, id, _) async {
        if (id != paired.id) {
          checkedNew.add(id);
          return null;
        }
        renewedAt.add(elapsed.inSeconds);
        return identity;
      },
    );
    for (var seconds = 0; seconds <= 38; seconds += 2) {
      elapsed = Duration(seconds: seconds);
      verification.refresh(devices, enabled: true, pairedNames: {paired.name});
      await Future<void>.delayed(Duration.zero);
      expect(
        verification.peer(paired),
        identity,
        reason: 'elapsed ${seconds}s',
      );
    }
    expect(renewedAt, [0, 18, 36]);
    expect(checkedNew, hasLength(17));
  });
}

class _ListedInterface implements NetworkInterface {
  const _ListedInterface(this.name, this.index, this.addresses);

  @override
  final String name;
  @override
  final int index;
  @override
  final List<InternetAddress> addresses;
}
