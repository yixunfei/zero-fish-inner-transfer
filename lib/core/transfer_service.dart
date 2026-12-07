import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path/path.dart' as p;

import 'chat_message.dart';
import 'connection.dart';
import 'item_transfer.dart';
import 'models.dart';
import 'pairing.dart';
import 'receipt_journal.dart';
import 'received_files.dart';
import 'resume_store.dart';

const _itemReceiptTimeout = Duration(seconds: 60);
const _destinationCheckTimeout = Duration(seconds: 15);
const _maxInitialReceiptWrites = 4;
const _maxPendingInbound = 4;
const _inboundLimits = {
  'identify': 4,
  'probe': 4,
  'query': 2,
  'chat': 2,
  'pair': 1,
  'offer': 1,
};

class _TcpConnectTimeout extends TransferException {
  const _TcpConnectTimeout() : super('连接超时，请核对设备地址、网络和防火墙');
}

class _ItemReceiptTimeout extends TimeoutException {
  _ItemReceiptTimeout() : super('等待接收回执超时，保存结果待核对', _itemReceiptTimeout);
}

typedef _ReceiptKey = (String fingerprint, String id);
typedef RetrySource = ({String jobId, List<int> itemIndices});
typedef IncomingRoute = ({InternetAddress? address, bool Function() isCurrent});

class TransferCancellation {
  String? _reason;
  void Function()? _abort;

  bool get cancelled => _reason != null;
  String? get reason => _reason;

  void watch(void Function() abort) {
    _abort = abort;
    if (cancelled) abort();
  }

  void cancel({String reason = '已取消传输'}) {
    _reason ??= reason;
    _abort?.call();
  }

  void clear() => _abort = null;

  void check() {
    if (_reason case final message?) throw TransferException(message);
  }
}

class OutgoingTransfer {
  OutgoingTransfer({
    required this.endpoint,
    required List<SendItem> items,
    this.expectedFingerprint,
    this.expectedDiscoveryId,
    this.requirePairing = false,
    this.retrySource,
    String? id,
  }) : items = List.unmodifiable(items),
       offers = List.unmodifiable(items.map((item) => item.offer)),
       createdAt = DateTime.now(),
       id = id ?? newJobId();

  OutgoingTransfer.restored({
    required this.endpoint,
    required List<ItemOffer> offers,
    required this.id,
    required this.createdAt,
    required this.peer,
    required this.failure,
    required this.needsReceipt,
    required List<ItemReceipt> results,
    this.onlyNextUnconfirmed = false,
    this.retrySource,
    String? targetFingerprint,
  }) : items = const [],
       offers = List.unmodifiable(offers),
       requirePairing = false,
       expectedDiscoveryId = null,
       expectedFingerprint = peer?.fingerprint ?? targetFingerprint {
    this.results.addAll(results);
    ended = true;
  }

  Endpoint endpoint;
  final List<SendItem> items;
  final List<ItemOffer> offers;
  final String id;
  final DateTime createdAt;
  final String? expectedFingerprint;
  final String? expectedDiscoveryId;
  final bool requirePairing;
  final RetrySource? retrySource;
  final cancellation = TransferCancellation();
  final results = <ItemReceipt>[];
  final _retriedIndices = <int>{};
  PeerIdentity? peer;
  String phase = '正在连接';
  String? failure;
  TransferProgress? progress;
  bool ended = false;
  bool needsReceipt = false;
  bool onlyNextUnconfirmed = false;
  bool peerIdentityChanged = false;
  bool nearbySelectionChanged = false;
  bool resumeNegotiated = false;
  bool networkInterrupted = false;
  int resumedBytes = 0;
  bool get canContinue =>
      ended &&
      resumeNegotiated &&
      !canReselectDestination &&
      items.isNotEmpty &&
      (needsReceipt || retryableItems.isNotEmpty);
  bool get canReselectDestination =>
      peerIdentityChanged || nearbySelectionChanged;

  int get retriedCount => _retriedIndices.length;

  bool wasRetried(int index) => _retriedIndices.contains(index);

  void registerRetry(OutgoingTransfer retry) {
    final source = retry.retrySource;
    if (source == null ||
        source.jobId != id ||
        retry.id == id ||
        source.itemIndices.length != retry.offers.length) {
      return;
    }
    for (final (position, index) in source.itemIndices.indexed) {
      if (index < 0 ||
          index >= offers.length ||
          (index < results.length && results[index].saved)) {
        return;
      }
      final original = offers[index];
      final copied = retry.offers[position];
      if (original.kind != copied.kind ||
          original.name != copied.name ||
          original.size != copied.size) {
        return;
      }
    }
    _retriedIndices.addAll(source.itemIndices);
  }

  bool isReceiptPending(int index) =>
      needsReceipt &&
      index >= results.length &&
      (!onlyNextUnconfirmed || index == results.length);

  Iterable<int> get _retryableIndices sync* {
    if (!ended) return;
    for (var index = 0; index < items.length; index++) {
      if (_retriedIndices.contains(index)) continue;
      final retryable = index < results.length
          ? !results[index].saved
          : !isReceiptPending(index);
      if (retryable) yield index;
    }
  }

  List<SendItem> get retryableItems => [
    for (final index in _retryableIndices) items[index],
  ];

  OutgoingTransfer? prepareRetry(Endpoint endpoint) {
    final indices = _retryableIndices.toList();
    if (indices.isEmpty || nearbySelectionChanged) return null;
    final fingerprint = peer?.fingerprint ?? expectedFingerprint;
    return OutgoingTransfer(
      endpoint: endpoint,
      items: [for (final index in indices) items[index]],
      expectedFingerprint: fingerprint,
      expectedDiscoveryId: fingerprint == null ? expectedDiscoveryId : null,
      requirePairing: peer == null && requirePairing,
      retrySource: (jobId: id, itemIndices: List.unmodifiable(indices)),
    );
  }
}

class IncomingTransfer {
  IncomingTransfer({
    required this.peer,
    required this.id,
    required this.items,
    required this.destination,
    required this.cancellation,
  });

  final PeerIdentity peer;
  final DateTime createdAt = DateTime.now();
  final String id;
  final List<ItemOffer> items;
  final ReceiveDestination destination;
  final TransferCancellation cancellation;
  final received = <ReceivedItem>[];
  Map<int, String> get savedLocations => _savedLocations(received);

  Map<int, String> _savedLocations(List<ReceivedItem> entries) => {
    for (final item in entries)
      if (item.file case final file?)
        item.receipt.index: Platform.isAndroid
            ? destination.label
            : p.dirname(file.source),
  };
  String phase = '等待确认';
  String? failure;
  TransferProgress? progress;
  String? publishingLocation;
  bool ended = false;
}

class Receiver {
  const Receiver({
    required this.available,
    required this.autoAccept,
    required this.destination,
    required this.ask,
    required this.update,
    required this.onAuthenticated,
    this.incomingRoute,
    this.deviceDescription,
    this.onContact,
    this.onChat,
  });

  final bool Function() available;
  final bool Function(String fingerprint) autoAccept;
  final ReceiveDestination Function() destination;
  final UserDecision Function(IncomingTransfer) ask;
  final void Function(IncomingTransfer) update;
  final void Function(PeerIdentity, InternetAddress localAddress)
  onAuthenticated;
  final Future<IncomingRoute> Function(Socket)? incomingRoute;
  final DeviceDescription? deviceDescription;
  final void Function(PeerIdentity, Endpoint)? onContact;
  final Future<void> Function(PeerIdentity, ChatMessage)? onChat;
}

class TransferService {
  TransferService(
    this.pairing,
    this.receiver,
    this.receipts, {
    this.resumeStore,
  });

  final PairingProtocol pairing;
  final Receiver receiver;
  final ReceiptJournal receipts;
  final ResumeStore? resumeStore;
  final discoveryId = newJobId();
  final _inbound = <TransferCancellation, Future<void>>{};
  final _admitted = <TransferCancellation, String>{};
  final _readingReceipts = <_ReceiptKey>{};
  final _receiptAccess = <_ReceiptKey, Future<void>>{};
  final _initialReceiptWrites = <_ReceiptKey, Future<void>>{};
  final _busyStorage = <Object, int>{};
  final _pendingSpaceChecks = <Object, int>{};
  ServerSocket? _listener;
  _ReceiptKey? _receivingReceipt;
  SecureLink? _authenticatingOffer;
  SecureLink? _authenticatingPair;
  TransferCancellation? _preflightingOffer;
  IncomingTransfer? _latestIncoming;

  int? get port => _listener?.port;

  void cancelIncomingChecks() {
    // A peer waiting for its user after our confirmation only watches for EOF.
    _authenticatingOffer?.abort();
    _authenticatingPair?.abort();
    _preflightingOffer?.cancel();
  }

  bool isStorageBusy(ReceiveDestination destination) {
    final key = destination.storageKey;
    return _busyStorage.containsKey(key) ||
        _pendingSpaceChecks.containsKey(key);
  }

  Future<void> start({
    InternetAddress? address,
    int port = defaultTransferPort,
  }) async {
    final context = pairing.identity.serverContext(transferAlpn);
    final listener = await ServerSocket.bind(
      address ?? InternetAddress.anyIPv4,
      port,
    );
    _listener = listener;
    listener.listen((raw) {
      if (_inbound.length - _admitted.length >= _maxPendingInbound) {
        raw.destroy();
        return;
      }
      final cancellation = TransferCancellation()..watch(raw.destroy);
      _inbound[cancellation] = _serve(raw, context, cancellation).then<void>(
        (_) {
          _inbound.remove(cancellation);
        },
        onError: (Object error, StackTrace stack) {
          _inbound.remove(cancellation);
          _reportIncomingError(error, stack);
        },
      );
    }, onError: _reportIncomingError);
  }

  Future<void> close() async {
    final listener = _listener;
    _listener = null;
    _latestIncoming = null;
    try {
      await listener?.close();
    } catch (error, stack) {
      _reportIncomingError(error, stack);
    }
    final sessions = Map.of(_inbound);
    for (final cancellation in sessions.keys) {
      cancellation.cancel();
    }
    await Future.wait(sessions.values);
    await Future.wait(_initialReceiptWrites.values);
  }

  Future<void> send(
    OutgoingTransfer job, {
    required void Function() update,
    Iterable<Endpoint> Function()? availableAlternates,
    Future<void> Function()? beforePayload,
    Future<void> Function()? afterReceipt,
  }) async {
    SecureLink? link;
    try {
      validateBatch(job.offers);
      final (endpoint, raw) = await _connectForSend(
        job,
        availableAlternates,
        update,
      );
      link = await _secure(raw, job.cancellation);
      job.phase = '正在验证设备';
      update();
      job.peer = await pairing.connect(
        link,
        SessionIntent.offer,
        expectedFingerprint: job.expectedFingerprint,
        expectedDiscoveryId: job.expectedDiscoveryId,
        requirePairing: job.requirePairing,
      );
      job.cancellation.check();
      job.endpoint = endpoint;
      receiver.onAuthenticated(job.peer!, link.socket.address);
      await _sendBatch(link, job, update, beforePayload, afterReceipt);
    } on Exception catch (error) {
      job.peerIdentityChanged = error is PeerIdentityChanged;
      job.nearbySelectionChanged = error is NearbySelectionChanged;
      job.networkInterrupted =
          !job.cancellation.cancelled &&
          (error is SocketException ||
              error is TimeoutException ||
              error is _TcpConnectTimeout ||
              error is TransferException &&
                  (error.message == '连接中断' || error.message == '连接或等待响应超时'));
      job.failure = job.cancellation.reason ?? transferError(error);
    } finally {
      await link?.finish();
      job.cancellation.clear();
      job.ended = true;
      update();
    }
  }

  Future<void> _sendBatch(
    SecureLink link,
    OutgoingTransfer job,
    void Function() update,
    Future<void> Function()? beforePayload,
    Future<void> Function()? afterReceipt,
  ) async {
    job.resumeNegotiated =
        link.fileResume && job.offers.any((item) => item.resumeKey != null);
    await link.send('offer', {
      'id': job.id,
      'items': job.offers.map((item) => item.toJson()).toList(),
      if (job.resumeNegotiated) 'resume': true,
    });
    job.phase = '等待接收方确认';
    update();
    final offerTimeout = job.offers.any((item) => item.kind == ItemKind.file)
        ? decisionReadTimeout + _destinationCheckTimeout
        : decisionReadTimeout;
    final reply = await link.receive({
      'decision',
      'receipt',
    }, headerTimeout: offerTimeout);
    if (reply['type'] == 'receipt') {
      await _applyReceipt(
        job,
        job.endpoint,
        BatchReceipt.fromJson(reply['receipt']),
      );
      return;
    }
    if (!jsonBool(reply, 'accepted')) {
      throw TransferException(
        reply['reason'] == 'timeout' ? '接收申请已超时' : '对方拒绝了本批传输',
      );
    }
    if (beforePayload != null) await beforePayload();
    job.cancellation.check();
    await link.send('begin');
    final meter = _ProgressMeter(job.offers, (progress) {
      job.progress = progress;
      update();
    });
    for (var index = 0; index < job.items.length; index++) {
      job.cancellation.check();
      job.phase = '正在发送';
      meter.start(index);
      job.needsReceipt = true;
      job.onlyNextUnconfirmed = true;
      final receipt = await _sendAndConfirm(link, job, index, meter);
      job.results.add(receipt);
      job.needsReceipt = false;
      job.onlyNextUnconfirmed = false;
      if (afterReceipt != null) {
        job.phase = '正在记录回执';
        update();
        await afterReceipt();
      }
    }
    job.phase = '正在结束传输';
    update();
  }

  Future<ItemReceipt> _sendAndConfirm(
    SecureLink link,
    OutgoingTransfer job,
    int index,
    _ProgressMeter meter,
  ) async {
    final offer = job.items[index].offer;
    final checkpoint = job.resumeNegotiated && offer.resumeKey != null
        ? await _readCheckpoint(link, offer)
        : null;
    // The receiving side can cancel while the sender is still writing.
    final pending = link.receive({'itemReceipt'}, headerTimeout: null);
    Exception? receiveError;
    unawaited(
      pending.then<void>(
        (_) {},
        onError: (Object error) {
          if (error is Exception) receiveError = error;
          link.abort();
        },
      ),
    );
    final String? digest;
    try {
      digest = await sendItem(
        link,
        job.items[index],
        meter.advance,
        checkpoint: checkpoint,
        onResumed: (bytes) => job.resumedBytes += bytes,
      );
    } on Exception {
      if (receiveError case final error?) throw error;
      rethrow;
    }
    job.phase = '等待接收回执';
    meter.publish(paused: true);
    final Map<String, Object?> reply;
    try {
      reply = await link.awaitResponse(pending, _itemReceiptTimeout);
    } on TimeoutException {
      throw _ItemReceiptTimeout();
    }
    final receipt = ItemReceipt.fromJson(reply['receipt']);
    if (receipt.index != index || (receipt.saved && receipt.digest != digest)) {
      throw const FormatException('接收回执与发送条目不一致');
    }
    return receipt;
  }

  Future<ResumeCheckpoint> _readCheckpoint(
    SecureLink link,
    ItemOffer offer,
  ) async {
    final fields = await link.receive({
      'checkpoint',
    }, headerTimeout: resumePreparationTimeout);
    final offset = fields['offset'];
    final digest = fields['digest'];
    if (offset is! int ||
        offset < 0 ||
        offset > offer.size ||
        (offset == 0
            ? digest != null
            : digest is! String || !fingerprintPattern.hasMatch(digest))) {
      throw const FormatException('续传范围或校验值无效');
    }
    return (offset: offset, digest: digest as String?);
  }

  Future<void> query(
    OutgoingTransfer job,
    Endpoint endpoint, {
    Future<void> Function(OutgoingTransfer)? record,
    TransferCancellation? cancellation,
  }) async {
    final fingerprint = job.peer?.fingerprint;
    if (fingerprint == null) {
      throw const TransferException('缺少经验证的接收设备身份');
    }
    final operation = cancellation ?? TransferCancellation();
    SecureLink? link;
    late final BatchReceipt receipt;
    try {
      link = await _open(endpoint, operation);
      await pairing.connect(
        link,
        SessionIntent.query,
        expectedFingerprint: fingerprint,
      );
      await link.send('query', {'id': job.id});
      final response = await link.receive({'receipt'});
      if (response['receipt'] == null) {
        throw const TransferException('对方没有此任务的回执，请在接收设备核对');
      }
      receipt = BatchReceipt.fromJson(response['receipt']);
    } finally {
      await link?.finish();
      operation.clear();
    }
    await _applyReceipt(job, endpoint, receipt, record: record);
  }

  Future<PeerIdentity?> verifyNearby(
    Endpoint endpoint,
    String advertisedId,
    TransferCancellation cancellation,
  ) => _inspectNearby(endpoint, cancellation, (link) async {
    final peer = await pairing.connect(link, SessionIntent.probe);
    final presence = await link.receive({'presence'});
    return presence['id'] == advertisedId ? peer : null;
  });

  Future<PeerIdentity?> identifyNearby(
    Endpoint endpoint,
    String advertisedId,
    TransferCancellation cancellation,
  ) => _inspectNearby(
    endpoint,
    cancellation,
    (link) => pairing.identify(link, advertisedId),
  );

  Future<PeerIdentity?> _inspectNearby(
    Endpoint endpoint,
    TransferCancellation cancellation,
    Future<PeerIdentity?> Function(SecureLink) inspect,
  ) async {
    SecureLink? link;
    Future<PeerIdentity?> verify() async {
      final connected = link = await _open(endpoint, cancellation);
      return inspect(connected);
    }

    try {
      return await verify().timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          cancellation.cancel();
          return null;
        },
      );
    } on Exception {
      return null;
    } finally {
      await link?.finish();
      cancellation.clear();
    }
  }

  Future<PeerIdentity> pairAt(
    Endpoint endpoint,
    TransferCancellation cancellation, {
    String? expectedFingerprint,
    String? expectedDiscoveryId,
  }) async {
    SecureLink? link;
    try {
      link = await _open(endpoint, cancellation);
      final peer = await pairing.connect(
        link,
        SessionIntent.pair,
        expectedFingerprint: expectedFingerprint,
        expectedDiscoveryId: expectedDiscoveryId,
      );
      await link.send('pair', {'port': port});
      await link.receive({'paired'});
      return peer;
    } finally {
      await link?.finish();
      cancellation.clear();
    }
  }

  Future<void> sendChat(
    Endpoint endpoint,
    String fingerprint,
    ChatMessage message,
    TransferCancellation cancellation,
  ) async {
    SecureLink? link;
    try {
      link = await _open(endpoint, cancellation);
      await pairing.connect(
        link,
        SessionIntent.chat,
        expectedFingerprint: fingerprint,
      );
      await link.send('chat', {...message.toJson(), 'port': port});
      final receipt = await link.receive({'chatAck'});
      if (receipt['id'] != message.id) {
        throw const FormatException('聊天回执与消息不一致');
      }
    } finally {
      await link?.finish();
      cancellation.clear();
    }
  }

  Future<void> _applyReceipt(
    OutgoingTransfer job,
    Endpoint endpoint,
    BatchReceipt receipt, {
    Future<void> Function(OutgoingTransfer)? record,
  }) async {
    if (receipt.id != job.id ||
        receipt.itemCount != job.offers.length ||
        receipt.items.length < job.results.length) {
      throw const FormatException('任务回执与发送记录不一致');
    }
    for (var index = 0; index < job.results.length; index++) {
      final before = job.results[index];
      final after = receipt.items[index];
      if (before.outcome != after.outcome ||
          before.digest != after.digest ||
          before.savedName != after.savedName) {
        throw const FormatException('任务回执与发送记录不一致');
      }
    }
    final needsReceipt = !receipt.complete && receipt.publishing != false;
    final onlyNextUnconfirmed = receipt.publishing == true;
    final failure = receipt.complete
        ? null
        : switch (receipt.publishing) {
            false => '对端未保存其余条目',
            true => null,
            null => '对端保留了已确认的条目，其余条目需核对',
          };
    if (record != null) {
      await record(
        OutgoingTransfer.restored(
          endpoint: endpoint,
          offers: job.offers,
          id: job.id,
          createdAt: job.createdAt,
          peer: job.peer,
          failure: failure,
          needsReceipt: needsReceipt,
          results: receipt.items,
          onlyNextUnconfirmed: onlyNextUnconfirmed,
          retrySource: job.retrySource,
        ),
      );
    }
    job.endpoint = endpoint;
    job.results
      ..clear()
      ..addAll(receipt.items);
    job.needsReceipt = needsReceipt;
    job.onlyNextUnconfirmed = onlyNextUnconfirmed;
    job.failure = failure;
  }

  Future<SecureLink> _open(
    Endpoint endpoint,
    TransferCancellation cancellation,
  ) async => _secure(
    await _connectTcp(endpoint, cancellation, connectTimeout),
    cancellation,
  );

  Future<(Endpoint, Socket)> _connectForSend(
    OutgoingTransfer job,
    Iterable<Endpoint> Function()? availableAlternates,
    void Function() update,
  ) async {
    final first = job.endpoint;
    final candidates = [
      first,
      if (job.expectedFingerprint != null &&
          job.expectedDiscoveryId != null &&
          availableAlternates != null)
        ...availableAlternates().where((endpoint) => endpoint != first).toSet(),
    ];
    final perAddress = connectTimeout ~/ candidates.length;
    Exception? connectionFailure;
    for (final endpoint in candidates) {
      if (endpoint != first) {
        job.cancellation.check();
        if (!availableAlternates!().contains(endpoint)) continue;
        job.phase = '正在尝试备用地址';
        update();
      }
      try {
        final socket = await _connectTcp(
          endpoint,
          job.cancellation,
          perAddress,
        );
        return (endpoint, socket);
      } on Exception catch (error) {
        job.cancellation.check();
        if (error is! SocketException && error is! _TcpConnectTimeout) rethrow;
        connectionFailure = error;
      }
    }
    throw connectionFailure!;
  }

  Future<Socket> _connectTcp(
    Endpoint endpoint,
    TransferCancellation cancellation,
    Duration timeout,
  ) async {
    cancellation.check();
    final connection = await Socket.startConnect(
      endpoint.address,
      endpoint.port,
    );
    cancellation.watch(connection.cancel);
    final raw = await connection.socket.timeout(
      timeout,
      onTimeout: () {
        connection.cancel();
        throw const _TcpConnectTimeout();
      },
    );
    cancellation.watch(raw.destroy);
    cancellation.check();
    raw.setOption(SocketOption.tcpNoDelay, true);
    return raw;
  }

  Future<SecureLink> _secure(
    Socket raw,
    TransferCancellation cancellation,
  ) async {
    cancellation.check();
    // TLS takes ownership of the socket during the handshake. Stop waiting on
    // cancellation and discard the secure link if it becomes available later.
    final cancelled = Completer<SecureLink>();
    final handshake = connectLink(raw).then((link) {
      if (cancellation.cancelled) link.abort();
      return link;
    });
    final opening = Future.any([handshake, cancelled.future]);
    cancellation.watch(() {
      raw.destroy();
      if (!cancelled.isCompleted) {
        cancelled.completeError(TransferException(cancellation.reason!));
      }
    });
    final link = await opening;
    cancellation.watch(link.abort);
    cancellation.check();
    return link;
  }

  Future<void> _serve(
    Socket raw,
    SecurityContext context,
    TransferCancellation cancellation,
  ) async {
    SecureLink? link;
    var reserved = false;
    try {
      final localAddress = raw.address;
      raw.setOption(SocketOption.tcpNoDelay, true);
      final captureRoute = receiver.incomingRoute;
      final route = captureRoute == null ? null : await captureRoute(raw);
      cancellation.check();
      link = await acceptLink(raw, context);
      cancellation.watch(link.abort);
      final hello = await link.awaitResponse(
        link.receive({'hello'}),
        connectTimeout,
      );
      final purpose = jsonString(hello, 'intent');
      final limit = _inboundLimits[purpose];
      if (limit == null) throw const FormatException('无效的连接用途');
      if (_admitted.values.where((value) => value == purpose).length >= limit) {
        await link.send('error', {'code': 'busy'});
        return;
      }
      _admitted[cancellation] = purpose;
      if (purpose == 'identify') {
        await _describe(link, hello);
        return;
      }
      if (purpose == SessionIntent.pair.name) {
        _authenticatingPair = link;
      }
      if (purpose == SessionIntent.offer.name) {
        reserved = true;
        _authenticatingOffer = link;
      }
      final (peer, intent) = await pairing
          .accept(
            link,
            hello,
            canReceive: receiver.available,
            discoveryId: discoveryId,
            fileResume: resumeStore != null,
          )
          .whenComplete(() {
            if (identical(_authenticatingOffer, link)) {
              _authenticatingOffer = null;
            }
          });
      if (intent == SessionIntent.probe) {
        await link.send('presence', {'id': discoveryId});
        return;
      }
      if (route?.isCurrent() != false) {
        receiver.onAuthenticated(peer, route?.address ?? localAddress);
      }
      final request = await link.receive({intent.name});
      if (intent == SessionIntent.pair || intent == SessionIntent.chat) {
        await _receiveContact(link, peer, intent, request);
        return;
      }
      final id = jsonString(request, 'id');
      final key = (peer.fingerprint, id);
      if (intent == SessionIntent.query) {
        await _queryReceipt(link, key);
        return;
      }
      if (_readingReceipts.contains(key) ||
          _initialReceiptWrites.containsKey(key)) {
        await link.send('error', {'code': 'busy'});
        return;
      }
      _receivingReceipt = key;
      if (await _replyWithReceipt(link, key)) return;
      if (!receiver.available()) {
        await link.send('error', {'code': 'disabled'});
        return;
      }
      if (_initialReceiptWrites.length >= _maxInitialReceiptWrites) {
        await link.send('error', {'code': 'busy'});
        return;
      }
      final entries = request['items'];
      if (entries is! List<Object?> || entries.length > maxBatchItems) {
        throw const FormatException('无效的申请清单');
      }
      final items = entries.map(ItemOffer.fromJson).toList();
      validateBatch(items);
      await _receiveBatch(
        link,
        IncomingTransfer(
          peer: peer,
          id: id,
          items: items,
          destination: receiver.destination(),
          cancellation: cancellation,
        ),
        checkpoints: request['resume'] == true ? resumeStore : null,
      );
    } on Exception {
      // Connections that have not submitted an authenticated offer do not
      // change the receiver's transfer history.
    } finally {
      if (identical(_authenticatingPair, link)) _authenticatingPair = null;
      if (reserved) _receivingReceipt = null;
      try {
        if (link == null) {
          raw.destroy();
        } else {
          await link.finish();
        }
      } finally {
        _admitted.remove(cancellation);
        cancellation.clear();
      }
    }
  }

  Future<void> _describe(SecureLink link, Map<String, Object?> hello) async {
    final description = receiver.deviceDescription;
    if (description == null || hello['version'] != protocolVersion) {
      throw const FormatException('设备资料不可用');
    }
    if (!receiver.available()) {
      await link.send('error', {'code': 'disabled'});
      return;
    }
    await link.send('identity', {
      'id': discoveryId,
      'name': pairing.name(),
      'device': description.toJson(),
    });
  }

  Future<void> _receiveContact(
    SecureLink link,
    PeerIdentity peer,
    SessionIntent intent,
    Map<String, Object?> request,
  ) async {
    if (!receiver.available() || !pairing.isPaired(peer.fingerprint)) {
      await link.send('error', {'code': 'disabled'});
      return;
    }
    final port = request['port'];
    if (port is! int || port < 1 || port > 65535) {
      throw const FormatException('无效的设备端口');
    }
    if (intent == SessionIntent.pair) {
      receiver.onContact?.call(peer, Endpoint(link.socket.remoteAddress, port));
      await link.send('paired');
      return;
    }
    final accept = receiver.onChat;
    if (accept == null) return;
    final message = ChatMessage.fromJson(request);
    try {
      await accept(peer, message);
    } on Exception {
      await link.send('error', {'code': 'storage'});
      return;
    }
    receiver.onContact?.call(peer, Endpoint(link.socket.remoteAddress, port));
    await link.send('chatAck', {'id': message.id});
  }

  Future<void> _queryReceipt(SecureLink link, _ReceiptKey key) async {
    // Only settled receipts can tell the sender which items are safe to retry.
    if (_receivingReceipt == key ||
        _initialReceiptWrites.containsKey(key) ||
        !_readingReceipts.add(key)) {
      await link.send('error', {'code': 'busy'});
      return;
    }
    try {
      await _replyWithReceipt(link, key, query: true);
    } finally {
      _readingReceipts.remove(key);
    }
  }

  Future<bool> _replyWithReceipt(
    SecureLink link,
    _ReceiptKey key, {
    bool query = false,
  }) async {
    final (fingerprint, id) = key;
    BatchReceipt? prior;
    var unreadable = false;
    try {
      prior = await _accessReceipt(key, () => receipts.find(fingerprint, id));
    } on ReceiptReadException {
      unreadable = true;
    }
    if (!pairing.isPaired(fingerprint)) {
      await link.send('error', {'code': query ? 'pairing' : 'disabled'});
      return true;
    }
    if (unreadable) {
      await link.send('error', {'code': 'receipt_storage'});
      return true;
    }
    if (!query && prior == null) return false;
    await link.send('receipt', {'receipt': prior?.toJson()});
    return true;
  }

  Future<T> _accessReceipt<T>(_ReceiptKey key, Future<T> Function() access) {
    // A read must release the receipt before a late result replaces it.
    final operation = (_receiptAccess[key] ?? Future<void>.value()).then(
      (_) => access(),
    );
    late final Future<void> finished;
    void release() {
      if (identical(_receiptAccess[key], finished)) _receiptAccess.remove(key);
    }

    finished = operation.then<void>(
      (_) => release(),
      onError: (Object _) {
        release();
      },
    );
    _receiptAccess[key] = finished;
    return operation;
  }

  Future<void> _receiveBatch(
    SecureLink link,
    IncomingTransfer job, {
    ResumeStore? checkpoints,
  }) async {
    final files = job.items.where((item) => item.kind == ItemKind.file);
    if (files.isNotEmpty) job.phase = '正在检查接收目录';
    job.cancellation.watch(link.cancelIncoming);
    _latestIncoming = job;
    try {
      receiver.update(job);
      job.cancellation.check();
      link.watchForPeerClose();
      if (files.isNotEmpty &&
          !await _checkDestination(link, job, batchSize(files))) {
        return;
      }
      if (link.isClosed) throw const TransferException('连接中断');
      job.phase = '等待确认';
      if (!await _approve(link, job)) return;
      job.phase = '正在接收';
      final meter = _ProgressMeter(job.items, (progress) {
        job.progress = progress;
        receiver.update(job);
      });
      for (var index = 0; index < job.items.length; index++) {
        job.cancellation.check();
        meter.start(index);
        final offer = job.items[index];
        final item = await receiveItem(
          link,
          offer,
          index,
          job.destination,
          meter.advance,
          recordPublishing: (location) async {
            await _record(job, publishingLocation: location);
            job.publishingLocation = location;
          },
          holdFileCleanup: (completion) => unawaited(
            _trackStorage(
              job.destination,
              () => completion,
            ).then<void>((_) {}, onError: _reportIncomingError),
          ),
          settlePublication: (item) => _settlePublication(job, item),
          resume: checkpoints != null && offer.resumeKey != null
              ? () => checkpoints.open(
                  job.peer.fingerprint,
                  offer,
                  job.destination,
                  () => link.isClosed,
                )
              : null,
        );
        job.publishingLocation = null;
        job.received.add(item);
        await _record(job);
        await link.send('itemReceipt', {'receipt': item.receipt.toJson()});
        meter.publish();
      }
    } on Exception catch (error) {
      job.failure = job.cancellation.cancelled
          ? '本机已取消传输'
          : transferError(error);
    } catch (_) {
      job.failure = '接收过程中发生异常，请重试';
      rethrow;
    } finally {
      job.ended = true;
      receiver.update(job);
    }
  }

  Future<void> _settlePublication(
    IncomingTransfer job,
    ReceivedItem item,
  ) async {
    try {
      await _accessReceipt(
        (job.peer.fingerprint, job.id),
        () => _record(
          job,
          received: [...job.received, item],
          preserveHistoryOrder: true,
        ),
      );
    } on Exception catch (error, stack) {
      // The last durable receipt still marks this file as possibly published.
      _reportIncomingError(error, stack);
      return;
    }
    job.received.add(item);
    job.publishingLocation = null;
    if (identical(_latestIncoming, job)) receiver.update(job);
  }

  Future<T> _trackStorage<T>(
    ReceiveDestination destination,
    Future<T> Function() operation,
  ) async {
    final key = destination.storageKey;
    _busyStorage.update(key, (count) => count + 1, ifAbsent: () => 1);
    try {
      return await operation();
    } finally {
      _releaseStorage(_busyStorage, key);
    }
  }

  Future<bool> _checkSpace(ReceiveDestination destination, int bytes) async {
    final key = destination.storageKey;
    _pendingSpaceChecks.update(key, (count) => count + 1, ifAbsent: () => 1);
    try {
      return await destination.hasSpace(bytes);
    } finally {
      _releaseStorage(_pendingSpaceChecks, key);
    }
  }

  void _releaseStorage(Map<Object, int> operations, Object key) {
    final remaining = operations[key]! - 1;
    if (remaining == 0) {
      operations.remove(key);
    } else {
      operations[key] = remaining;
    }
  }

  Future<bool> _checkDestination(
    SecureLink link,
    IncomingTransfer job,
    int bytes,
  ) async {
    var code = 'storage_busy';
    final key = job.destination.storageKey;
    // Allow a retry after a timed-out probe while bounding outstanding I/O.
    if (!_busyStorage.containsKey(key) && (_pendingSpaceChecks[key] ?? 0) < 2) {
      _preflightingOffer = job.cancellation;
      try {
        final ready = await Future.any<bool>([
          _trackStorage(
            job.destination,
            () => _checkSpace(
              job.destination,
              bytes,
            ).timeout(_destinationCheckTimeout),
          ),
          link.whenClosing.then((_) => throw const TransferException('连接中断')),
        ]);
        if (ready) return true;
        code = 'space';
      } on FileSystemException catch (error) {
        code = isDiskFull(error) ? 'space' : 'storage';
      } on TimeoutException {
        code = 'storage_timeout';
      } finally {
        _preflightingOffer = null;
      }
    }
    job.failure = switch (code) {
      'space' => '接收目录空间不足',
      'storage_busy' => '接收目录仍在检查，请稍后重试',
      'storage_timeout' => '接收目录检查超时，请稍后重试',
      _ => '无法访问接收目录',
    };
    await link.send('error', {'code': code});
    return false;
  }

  Future<bool> _approve(SecureLink link, IncomingTransfer job) async {
    final fingerprint = job.peer.fingerprint;
    bool allowed() => receiver.available() && pairing.isPaired(fingerprint);

    final begin = link.receive({'begin'}, headerTimeout: decisionReadTimeout);
    // Disconnection also ends a pending approval. Early payload can never
    // reach the receive loop until a decision has been sent.
    final beforeApprovalEnded = begin.then<Never>(
      (_) => throw const FormatException('传输尚未获准'),
    );
    unawaited(beforeApprovalEnded.then<void>((_) {}, onError: (_, _) {}));
    final automatic = receiver.autoAccept(fingerprint);
    String? refusal;
    if (!allowed()) {
      refusal = 'declined';
    } else if (!automatic) {
      final decision = receiver.ask(job);
      try {
        refusal = await Future.any<String?>([
          decision.answer
              .then((yes) => yes ? null : 'declined')
              .timeout(decisionTimeout, onTimeout: () => 'timeout'),
          beforeApprovalEnded,
        ]);
      } finally {
        decision.resolve(false);
        decision.dismiss();
      }
    }
    if (refusal == null && allowed()) {
      try {
        await Future.any<void>([
          _writeInitialReceipt(job),
          beforeApprovalEnded,
        ]);
      } on FileSystemException {
        await link.send('error', {'code': 'storage'});
        job.failure = '无法记录接收任务';
        return false;
      }
      // Settings can change while the initial receipt is being written.
      job.cancellation.check();
      if (allowed() && (!automatic || receiver.autoAccept(fingerprint))) {
        await link.send('decision', {'accepted': true});
        await begin;
        return true;
      }
    }
    await link.send('decision', {
      'accepted': false,
      'reason': refusal ?? 'declined',
    });
    job.failure = refusal == 'timeout' ? '接收申请已超时' : '本机拒绝了此传输';
    return false;
  }

  Future<void> _writeInitialReceipt(IncomingTransfer job) {
    final key = (job.peer.fingerprint, job.id);
    final write = Future<void>.sync(() => _record(job));
    // A cancelled connection releases the receive lane. Keep this task's
    // receipt reserved until the write settles, including during shutdown.
    _initialReceiptWrites[key] = write
        .then<void>((_) {}, onError: (_, _) {})
        .whenComplete(() {
          _initialReceiptWrites.remove(key);
        });
    return write;
  }

  Future<void> _record(
    IncomingTransfer job, {
    String? publishingLocation,
    List<ReceivedItem>? received,
    bool preserveHistoryOrder = false,
  }) {
    final entries = received ?? job.received;
    return receipts.save(
      job.peer.fingerprint,
      BatchReceipt(
        id: job.id,
        itemCount: job.items.length,
        complete: entries.length == job.items.length,
        items: entries.map((item) => item.receipt).toList(),
        publishing: entries.length < job.items.length
            ? publishingLocation != null
            : null,
        startedAt: job.createdAt,
      ),
      offers: job.items,
      savedLocations: job._savedLocations(entries),
      publishingLocation: publishingLocation,
      preserveHistoryOrder: preserveHistoryOrder,
    );
  }
}

void _reportIncomingError(Object error, StackTrace stack) {
  developer.log(
    '接收服务发生异常',
    name: 'zero_inner_chat.transfer',
    error: error,
    stackTrace: stack,
  );
}

String transferError(Exception error) => switch (error) {
  TransferException() => error.message,
  HandshakeException() => '无法建立 TLS 1.3 加密连接',
  SocketException() => '无法连接或连接中断，请检查设备地址、网络和防火墙',
  _ItemReceiptTimeout() => error.message!,
  TimeoutException() => '连接或等待响应超时',
  FileSystemException() => '无法读取或写入本机文件，请检查空间和访问权限',
  FormatException() => '设备验证或传输协议校验失败',
  _ => '传输未完成，请检查连接后重试',
};

class _ProgressMeter {
  _ProgressMeter(this.items, this.update) : total = batchSize(items);

  final List<ItemOffer> items;
  final void Function(TransferProgress) update;
  final int total;
  final _stopwatch = Stopwatch()..start();
  int _bytes = 0;
  int _index = 0;
  int _previousBytes = 0;
  int _previousTime = 0;

  void start(int index) {
    _index = index;
    publish();
  }

  void advance(int count) {
    _bytes += count;
    if (_stopwatch.elapsedMilliseconds - _previousTime >= 200) publish();
  }

  void publish({bool paused = false}) {
    final now = _stopwatch.elapsedMilliseconds;
    final elapsed = now - _previousTime;
    final speed = !paused && elapsed > 0
        ? (_bytes - _previousBytes) * 1000 / elapsed
        : 0.0;
    _previousBytes = _bytes;
    _previousTime = now;
    update(
      TransferProgress(
        itemName: items[_index].name,
        itemNumber: _index + 1,
        itemCount: items.length,
        bytes: _bytes,
        totalBytes: total,
        bytesPerSecond: speed,
      ),
    );
  }
}
