import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import '../core/discovery.dart';
import '../core/models.dart';
import '../core/nearby_verification.dart';
import '../core/pairing.dart';
import '../core/receipt_journal.dart';
import '../core/receive_partials.dart';
import '../core/received_files.dart';
import '../core/resume_store.dart';
import '../core/send_history.dart';
import '../core/transfer_service.dart';
import 'android_receive_destination.dart';
import 'android_socket_address.dart';
import 'appearance.dart';
import 'chat_controller.dart';
import 'chat_history.dart';
import 'folder_archive.dart';
import 'platform_bridge.dart';
import 'profile.dart';

const _receiveLocationUnavailable = '无法访问接收位置，请检查目录或更改接收位置';
const _sendNetworkChanged = '网络状态已更新，请重新核对对方地址后重试';
const _sendHistoryUnavailable = '无法保存发送记录，请检查本机空间和访问权限';
const _sharedTextReviewRequired = '请先处理待确认的分享文本';

typedef DraftSnapshot = ({List<SendItem> items, int networkGeneration});
typedef ConversationDrop =
    bool Function(
      Offset physicalPosition,
      Future<ImportedContent> Function() load,
    );
typedef _DraftText = ({String value, SendItem item});

sealed class Approval {
  const Approval(this.decision);
  final UserDecision decision;
}

class PairApproval extends Approval {
  const PairApproval(super.decision, this.peer, this.code);
  final PeerIdentity peer;
  final String code;
}

class ReceiveApproval extends Approval {
  const ReceiveApproval(super.decision, this.job);
  final IncomingTransfer job;
}

class TransferModel extends ChangeNotifier with WidgetsBindingObserver {
  TransferModel._(this.platform, this.profile);

  final PlatformBridge platform;
  final Profile profile;
  TransferService? _service;
  TransferService get _transfer => _service!;
  late final SendHistory _history;
  NearbyVerification? _verification;
  NearbyVerification get _nearbyVerification => _verification!;
  late final ReceivePartials _receivePartials;
  Discovery? _discovery;
  Discovery get discovery => _discovery!;
  ChatController? _chat;
  ChatController get chat => _chat!;
  Future<void>? _shutdown;
  final _contactEndpoints = <String, Endpoint>{};
  final conversationDropTargets = <ConversationDrop>{};
  TransferCancellation? _pairing;
  Future<PeerIdentity?>? _pairOperation;
  AndroidReceiveDestination? _androidDestination;
  bool _changingDirectory = false;
  // A null fingerprint records a mismatch and requires pairing on a fresh send.
  final _endpointFingerprints = <Endpoint, String?>{};
  var _networkGeneration = 0;
  final _files = <SendItem>[];
  final approvals = <Approval>[];
  final outgoing = <OutgoingTransfer>[];
  IncomingTransfer? incoming;
  late final RecordedIncoming? recoveredIncoming;
  late final List<RecordedIncoming> recoveredReceipts;
  final _recentReceives = <String, IncomingTransfer>{};
  final _notifiedReceives = <String>{};

  Iterable<IncomingTransfer> get recentReceives => _recentReceives.values;
  _DraftText? _text;
  _DraftText? _pendingSharedText;
  int _pendingFileImports = 0;
  Future<void>? _lastDesktopImport;
  int _draftGeneration = 0;
  bool querying = false;
  TransferCancellation? _queryCancellation;
  Completer<void>? _outgoingOperation;
  bool _foreground = !Platform.isAndroid;
  bool _closed = false;
  HotspotStatus hotspot = const HotspotStatus();
  Set<(int, InternetAddress)>? _beforeHotspot;
  Set<(int, InternetAddress)> _stoppedHotspot = {};
  ({String name, (int, InternetAddress) route})? _hotspotConnection;
  String? notice;

  List<SendItem> get files => List.unmodifiable(_files);
  String get draftText => _text?.value ?? '';
  String? get pendingSharedText => _pendingSharedText?.value;
  List<SendItem> get _draftItems => [..._files, ?_text?.item];
  DraftSnapshot get draftSnapshot => (
    items: List.unmodifiable(_draftItems),
    networkGeneration: _networkGeneration,
  );
  bool get hasDraft => _files.isNotEmpty || _text != null;
  bool get importing => _pendingFileImports != 0;
  bool get canSendDraft =>
      hasDraft &&
      _pendingSharedText == null &&
      !importing &&
      !sending &&
      !querying;
  bool get sending => !querying && _outgoingOperation != null;
  bool get canChangeDirectory =>
      !_changingDirectory && (incoming?.ended ?? true);
  bool get usesCustomAndroidDirectory => _androidDestination != null;
  bool get receiveDirectoryNeedsPermission =>
      _androidDestination?.permissionLost ?? false;
  String get receiveLocation => _destination().label;
  int get draftCount => _files.length + (_text == null ? 0 : 1);
  int get draftSize =>
      batchSize(_files.map((item) => item.offer)) +
      (_text?.item.offer.size ?? 0);
  int get port => _transfer.port!;
  String? get hotspotPeer => _hotspotConnection?.name;
  bool get pairing => _pairing != null;
  Directory get _folderWork =>
      Directory(p.join(profile.support.path, folderArchiveDirectory));

  PeerIdentity? identifiedNearby(NearbyDevice device) =>
      _nearbyVerification.peer(device);

  String peerName(String fingerprint) {
    final paired = profile.paired[fingerprint];
    if (paired != null && paired.note.isNotEmpty) return paired.note;
    for (final route in discovery.candidates) {
      final peer = identifiedNearby(route);
      if (peer?.fingerprint == fingerprint) return peer!.name;
    }
    return paired?.identity.name ?? fingerprint.substring(0, 8).toUpperCase();
  }

  Endpoint? chatEndpoint(String fingerprint) {
    if (!_transfer.pairing.isPaired(fingerprint)) return null;
    for (final device in nearby) {
      if (verifiedNearby(device)?.fingerprint == fingerprint) {
        return device.endpoint;
      }
    }
    return _contactEndpoints[fingerprint];
  }

  Endpoint? _sendEndpoint(String fingerprint) =>
      _transfer.pairing.isPaired(fingerprint)
      ? chatEndpoint(fingerprint) ?? profile.paired[fingerprint]?.lastEndpoint
      : null;

  Iterable<LocalAddress> get hotspotAddresses => hotspot.state == 'ready'
      ? _hotspotCandidates(discovery.addresses)
      : const [];

  List<NearbyDevice> get nearby {
    final sorted = discovery.preferredDevices(
      (device) => identifiedNearby(device) != null,
    );
    final fingerprints = <String>{};
    sorted.removeWhere((route) {
      final peer = identifiedNearby(route);
      return peer != null && !fingerprints.add(peer.fingerprint);
    });
    sorted.sort((a, b) {
      final firstPeer = verifiedNearby(a);
      final secondPeer = verifiedNearby(b);
      final first = firstPeer != null ? 0 : 1;
      final second = secondPeer != null ? 0 : 1;
      final byTrust = first.compareTo(second);
      if (byTrust != 0) return byTrust;
      final byName = (identifiedNearby(a)?.name ?? a.name).compareTo(
        identifiedNearby(b)?.name ?? b.name,
      );
      return byName == 0
          ? a.endpoint.toString().compareTo(b.endpoint.toString())
          : byName;
    });
    return sorted;
  }

  PeerIdentity? verifiedNearby(NearbyDevice device) {
    final peer = identifiedNearby(device);
    return profile.paired.containsKey(peer?.fingerprint) ? peer : null;
  }

  static Future<TransferModel> initialize({
    Future<List<NetworkInterface>> Function()? listInterfaces,
    List<String> launchPaths = const [],
    bool recoverIdentity = false,
  }) async {
    final platform = PlatformBridge();
    TransferModel? model;
    try {
      platform.bufferDesktopDrops(launchPaths);
      final profile = await Profile.load(
        platform,
        recoverIdentity: recoverIdentity,
      );
      model = TransferModel._(platform, profile);
      await model._start(listInterfaces);
      if (profile.recoveryNotice case final warning?) {
        model.notice = [warning, ?model.notice].join('\n');
      }
      return model;
    } on Object {
      if (model == null) {
        platform.dispose();
      } else {
        model.dispose();
        await model._shutdown;
      }
      rethrow;
    }
  }

  Future<void> _start(
    Future<List<NetworkInterface>> Function()? listInterfaces,
  ) async {
    final journal = ReceiptJournal(
      Directory(p.join(profile.support.path, 'receipts')),
    );
    final checkpoints = ResumeStore(
      Directory(p.join(profile.support.path, 'checkpoints')),
    );
    unawaited(checkpoints.cleanExpired().catchError((Object _) {}));
    unawaited(cleanFolderArchives(_folderWork).catchError((Object _) {}));
    List<RecordedIncoming> previousReceipts = const [];
    try {
      previousReceipts = await journal.recoverRecent();
    } on FileSystemException {
      notice = '无法读取接收回执记录，请检查本机空间和访问权限';
    }
    recoveredReceipts = List.unmodifiable(previousReceipts);
    recoveredIncoming = recoveredReceipts.firstOrNull;
    _receivePartials = ReceivePartials(
      Directory(p.join(profile.support.path, 'receive-partials')),
    );
    if (Platform.isAndroid) {
      _androidDestination = await platform.receiveTree(
        onPermissionLost: _onReceivePermissionLost,
      );
    }
    List<File>? startupPartials;
    try {
      // Limit late cleanup to records that existed before accepting new files.
      startupPartials = await _receivePartials.cleanupCandidates();
    } on FileSystemException {
      startupPartials = null;
    }
    unawaited(_cleanReceivePartials(startupPartials));
    _history = SendHistory(Directory(p.join(profile.support.path, 'sent')));
    await _restoreHistory();
    final chatHistory = ChatHistory(
      File(p.join(profile.support.path, 'chat.json')),
    );
    try {
      await chatHistory.load();
    } on Object {
      notice = '无法读取本机聊天记录，请检查数据目录';
    }
    _service = TransferService(
      PairingProtocol(
        identity: profile.identity,
        name: () => profile.name,
        isPaired: (id) => profile.paired.containsKey(id),
        remember: (identity) async {
          await profile.remember(identity);
          _nearbyVerification.reset();
          _notify();
        },
        ask: (peer, code) =>
            _ask((decision) => PairApproval(decision, peer, code)),
      ),
      Receiver(
        available: () =>
            _foreground && profile.receiveEnabled && !_changingDirectory,
        autoAccept: (id) => profile.paired[id]?.autoAccept ?? false,
        destination: _destination,
        ask: (job) => _ask((decision) => ReceiveApproval(decision, job)),
        update: (job) {
          incoming = job;
          final key = '${job.peer.fingerprint}-${job.id}';
          if (_recentReceives.putIfAbsent(key, () => job) != job) {
            _recentReceives.remove(key);
            _recentReceives[key] = job;
          }
          if (_recentReceives.length > 100) {
            final retired = _recentReceives.keys.first;
            _recentReceives.remove(retired);
            _notifiedReceives.remove(retired);
          }
          if (job.ended &&
              chat.history.showsActivity(job.peer.fingerprint, job.createdAt) &&
              job.received.any((item) => item.file != null) &&
              _notifiedReceives.add(key)) {
            chat.markIncoming(job.peer.fingerprint);
          }
          _notify();
        },
        onAuthenticated: _recordHotspotConnection,
        incomingRoute: Platform.isAndroid ? _captureIncomingRoute : null,
        deviceDescription: profile.device,
        onContact: _recordContact,
        onChat: (peer, message) => chat.receive(peer, message),
      ),
      journal,
      resumeStore: checkpoints,
    );
    _chat = ChatController(
      history: chatHistory,
      service: _transfer,
      endpointFor: _sendEndpoint,
      update: _notify,
    );
    _verification = NearbyVerification(
      probe: _transfer.verifyNearby,
      identify: _transfer.identifyNearby,
      update: _notify,
    );
    try {
      await _transfer.start();
    } on SocketException {
      await _transfer.start(port: 0);
    }
    _discovery = Discovery(
      port: port,
      sessionId: _transfer.discoveryId,
      name: () => profile.name,
      announce: () =>
          _foreground && profile.receiveEnabled && !_changingDirectory,
      update: _discoveryUpdated,
      onNetworkChanged: _onNetworkChanged,
      listInterfaces: listInterfaces,
      supportsIdentity: true,
    );
    platform.listen(
      onHotspot: _updateHotspot,
      onShare: _loadShare,
      onDesktopFiles: _loadDesktopFiles,
    );
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    try {
      if (Platform.isAndroid) {
        // Initialization can finish after the Activity has gone into the background.
        await _updateAndroidVisibility(binding.lifecycleState);
      } else {
        discovery.start();
      }
      hotspot = await platform.hotspotStatus();
    } on PlatformException {
      notice = '系统网络或分享服务暂时不可用，可使用手动地址';
    }
    if (Platform.isAndroid) unawaited(_loadShare());
  }

  Future<void> _restoreHistory() async {
    String? warning;
    try {
      final history = await _history.load();
      outgoing.addAll(history.jobs);
      if (history.unreadable > 0) {
        warning = '${history.unreadable} 条发送记录无法读取';
      }
    } on FileSystemException {
      warning = '无法读取发送历史';
    }
    if (warning != null) {
      notice = [if (notice != null) notice, warning].join('\n');
    }
  }

  Future<void> _cleanReceivePartials(List<File>? startupPartials) async {
    final local = _localDestination();
    final tree = _androidDestination;
    Future<int?> clean(Future<int> Function() operation) async {
      try {
        return await operation();
      } on Exception {
        return null;
      }
    }

    final counts = await Future.wait([
      if (startupPartials == null)
        Future<int?>.value()
      else
        clean(() => local.removePartials(candidates: startupPartials)),
      if (tree != null) clean(tree.removePartials),
    ]);
    if (_closed || notice != null || receiveDirectoryNeedsPermission) return;
    final sameDestination =
        identical(tree, _androidDestination) &&
        (tree != null ||
            p.equals(local.directory.path, profile.destination.path));
    final removed = counts.nonNulls.fold(0, (sum, count) => sum + count);
    if (sameDestination && counts.last == null) {
      showNotice(_receiveLocationUnavailable);
    } else if (removed > 0) {
      showNotice('上次接收已中断，清理了 $removed 个临时文件');
    }
  }

  ReceivedFiles _localDestination() => ReceivedFiles(
    profile.destination,
    platform.availableBytes,
    _receivePartials,
  );

  ReceiveDestination _destination() =>
      _androidDestination ?? _localDestination();

  void _onReceivePermissionLost(AndroidReceiveDestination folder) {
    if (identical(folder, _androidDestination)) _notify();
  }

  void _discoveryUpdated(bool changed) {
    if (_closed) return;
    if (_hotspotConnection case final connection?
        when discovery.hasInterfaceSnapshot) {
      final current = _matchingHotspotRoute(connection.route.$2);
      if (current != connection.route) {
        _hotspotConnection = null;
        changed = true;
      }
    }
    if (_stoppedHotspot.isNotEmpty &&
        discovery.hasInterfaceSnapshot &&
        hotspot.state != 'starting' &&
        hotspot.state != 'queued' &&
        hotspot.state != 'ready') {
      _stoppedHotspot.retainAll(discovery.addresses.map(_interfaceAddress));
    }
    final verifiedChanged = _nearbyVerification.refresh(
      discovery.candidates,
      enabled: _foreground && !sending && !querying,
      pairedNames: {
        for (final peer in profile.paired.values) peer.identity.name,
      },
    );
    if (changed || verifiedChanged) _notify();
  }

  void _resetNetworkVerification({bool clearContacts = true}) {
    _networkGeneration++;
    _endpointFingerprints.clear();
    if (clearContacts) _contactEndpoints.clear();
    _pairing?.cancel(reason: _sendNetworkChanged);
    _chat?.resetNetwork();
    _verification?.reset();
  }

  void _recordContact(PeerIdentity peer, Endpoint endpoint) {
    if (_closed || !profile.paired.containsKey(peer.fingerprint)) return;
    _contactEndpoints[peer.fingerprint] = endpoint;
    if (profile.paired[peer.fingerprint]?.lastEndpoint != endpoint) {
      unawaited(
        profile.rememberEndpoint(peer.fingerprint, endpoint).catchError((
          Object _,
        ) {
          if (!_closed) showNotice('连接成功，无法保存此设备的上次地址');
        }),
      );
    }
    _notify();
  }

  Future<PeerIdentity?> pairAt(
    Endpoint endpoint, {
    String? nearbyId,
    String? fingerprint,
  }) async {
    if (pairing) return null;
    if (nearbyId != null && !discovery.hasCandidate(nearbyId, endpoint)) {
      showNotice(const NearbySelectionChanged().message);
      return null;
    }
    final cancellation = _pairing = TransferCancellation();
    final operation = _pairOperation = _pair(
      endpoint,
      cancellation,
      nearbyId,
      fingerprint,
    );
    _notify();
    try {
      return await operation;
    } finally {
      _pairOperation = null;
      _pairing = null;
      _notify();
    }
  }

  Future<PeerIdentity?> _pair(
    Endpoint endpoint,
    TransferCancellation cancellation,
    String? nearbyId,
    String? fingerprint,
  ) async {
    final generation = _networkGeneration;
    try {
      final peer = await _transfer.pairAt(
        endpoint,
        cancellation,
        expectedDiscoveryId: nearbyId,
        expectedFingerprint: fingerprint ?? _endpointFingerprints[endpoint],
      );
      if (_networkGeneration != generation || _closed) return null;
      _recordContact(peer, endpoint);
      _endpointFingerprints[endpoint] = peer.fingerprint;
      showNotice('已连接 ${peer.name}，可以聊天或发送草稿');
      return peer;
    } on Exception catch (error) {
      showNotice(cancellation.reason ?? transferError(error));
      return null;
    }
  }

  void _onNetworkChanged() {
    _resetNetworkVerification();
    if (!sending) return;
    final job = outgoing.first;
    if (!job.ended && job.peer == null) {
      job.cancellation.cancel(reason: _sendNetworkChanged);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.isAndroid) return;
    unawaited(_updateAndroidVisibility(state).catchError((Object _) {}));
  }

  Future<void> _updateAndroidVisibility(AppLifecycleState? state) async {
    final visible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_foreground == visible) return;
    _foreground = visible;
    if (visible) {
      discovery.start();
    } else {
      discovery.stop();
      // System pickers can hide the Activity. Future connections still pin
      // the peer key, even when using the last manually connected address.
      _resetNetworkVerification(clearContacts: false);
      _pauseIncoming();
    }
    final multicast = platform.multicast(visible);
    _notify();
    await multicast;
  }

  UserDecision _ask(Approval Function(UserDecision) create) {
    late final UserDecision decision;
    decision = UserDecision(
      dismiss: () {
        if (_closed) return;
        approvals.removeWhere((item) => item.decision == decision);
        _notify();
      },
    );
    if (_closed) {
      decision.resolve(false);
    } else {
      final approval = create(decision);
      approvals.add(approval);
      if (profile.requestPopups) unawaited(platform.showIncomingRequest());
      _notify();
    }
    return decision;
  }

  void respond(Approval approval, bool accepted) {
    approval.decision.resolve(accepted);
    approval.decision.dismiss();
  }

  void _declineReceiveApprovals({String? fingerprint}) {
    for (final approval in approvals.whereType<ReceiveApproval>().toList()) {
      if (fingerprint == null || approval.job.peer.fingerprint == fingerprint) {
        respond(approval, false);
      }
    }
  }

  void _pauseIncoming() {
    _transfer.cancelIncomingChecks();
    _declineReceiveApprovals();
  }

  Future<void> chooseFiles() async {
    if (importing) return;
    await _loadFiles(platform.pickFiles, '无法打开文件选择器或读取所选文件');
  }

  Future<ImportedContent> pickFolderAttachment() =>
      platform.pickSendFolder(_folderWork);

  Future<void> chooseFolder() async {
    if (importing) return;
    await _loadFiles(pickFolderAttachment, '无法打包所选文件夹，请检查文件名、权限和可用空间');
  }

  Future<void> _loadDesktopFiles(
    List<String> paths,
    int unreadable,
    int limited,
    Offset? position,
  ) async {
    Future<ImportedContent> load() => platform.fromPaths(
      paths,
      nativeUnreadable: unreadable,
      nativeLimited: limited,
    );
    if (position != null) {
      for (final target in conversationDropTargets.toList().reversed) {
        if (target(position, load)) return;
      }
    }
    final previous = _lastDesktopImport;
    final done = Completer<void>();
    _lastDesktopImport = done.future;
    try {
      await _loadFiles(() async {
        try {
          return await load();
        } finally {
          // Read batches concurrently, then apply them in arrival order.
          if (previous != null) await previous;
        }
      }, '无法读取拖入的文件');
    } finally {
      done.complete();
    }
  }

  Future<void> _loadFiles(
    Future<ImportedContent?> Function() load,
    String failureNotice, {
    bool drain = false,
  }) async {
    final generation = _draftGeneration;
    _pendingFileImports++;
    _notify();
    try {
      while (!_closed && generation == _draftGeneration) {
        final content = await load();
        if (content == null || _closed || generation != _draftGeneration) {
          return;
        }
        _import(content);
        if (!drain) break;
      }
    } on Exception {
      if (!_closed && generation == _draftGeneration) showNotice(failureNotice);
    } finally {
      if (generation == _draftGeneration) {
        _pendingFileImports--;
        _notify();
      }
    }
  }

  Future<void> _loadShare() =>
      _loadFiles(platform.takeShare, '无法读取分享的内容，请重新分享', drain: true);

  void _import(ImportedContent content) {
    final issues = Map<ImportIssue, int>.of(content.issues);
    var size = draftSize;
    for (final file in content.files) {
      final totalBytes = size + file.offer.size;
      final issue = _draftLimit(draftCount + 1, totalBytes);
      if (issue != null) {
        issues.addIssue(issue);
      } else {
        _files.add(file);
        size = totalBytes;
      }
    }
    if (content.text case final String text
        when text.isNotEmpty &&
            text != draftText &&
            text != pendingSharedText) {
      if (_pendingSharedText != null) {
        issues.addIssue(ImportIssue.pendingText);
      } else {
        try {
          final shared = (value: text, item: SendItem.text(text));
          if (_text != null) {
            _pendingSharedText = shared;
          } else if (_draftLimit(draftCount + 1, size + shared.item.offer.size)
              case final ImportIssue issue) {
            issues.addIssue(issue);
          } else {
            _text = shared;
          }
        } on TransferException {
          issues.addIssue(ImportIssue.textSize);
        }
      }
    }
    if (issues.isNotEmpty) {
      final skipped = issues.values.fold(0, (total, count) => total + count);
      final summary = [
        for (final issue in ImportIssue.values)
          if (issues[issue] case final int count) '$count 项${issue.label}',
      ].join('，');
      final next = issues.containsKey(ImportIssue.pendingText)
          ? '。请先处理待确认的分享文本，再重新分享未添加的内容'
          : '';
      showNotice('$skipped 项未添加。$summary$next');
    }
    _notify();
  }

  ImportIssue? _draftLimit(int count, int bytes) {
    if (count > maxBatchItems) return ImportIssue.draftItems;
    if (bytes > maxBatchBytes) return ImportIssue.draftSize;
    return null;
  }

  void setText(String value) {
    _assignText(
      value.isEmpty ? null : (value: value, item: SendItem.text(value)),
    );
    _notify();
  }

  void resolveSharedText(String expected, {required bool replace}) {
    final shared = _pendingSharedText;
    if (shared == null || shared.value != expected) return;
    if (replace) _assignText(shared);
    _clearPendingSharedText();
    _notify();
  }

  void _clearPendingSharedText() {
    _pendingSharedText = null;
    if (notice == _sharedTextReviewRequired) notice = null;
  }

  void _assignText(_DraftText? text) {
    if (text != null &&
        _draftLimit(
              _files.length + 1,
              batchSize(_files.map((item) => item.offer)) +
                  text.item.offer.size,
            ) !=
            null) {
      throw const TransferException('批次超过条目数或大小限制，请先移除部分文件');
    }
    _text = text;
  }

  void removeFile(SendItem item) {
    _files.remove(item);
    _notify();
  }

  void clearDraft() {
    if (Platform.isAndroid) {
      unawaited(
        platform.discardPendingAndroidImports().catchError((Object _) {}),
      );
    }
    _draftGeneration++;
    platform.discardDesktopImports();
    _pendingFileImports = 0;
    _lastDesktopImport = null;
    _files.clear();
    _text = null;
    _clearPendingSharedText();
    _notify();
  }

  Future<void> sendTo(
    Endpoint endpoint, {
    String? verifiedFingerprint,
    String? nearbyId,
    DraftSnapshot? reviewedDraft,
  }) async {
    if (_pendingSharedText != null) {
      showNotice(_sharedTextReviewRequired);
      return;
    }
    final items = _draftItems;
    if (reviewedDraft != null) {
      if (reviewedDraft.networkGeneration != _networkGeneration) {
        showNotice('网络状态已更新，请重新核对草稿和对方地址后发送');
        return;
      }
      if (importing || !listEquals(items, reviewedDraft.items)) {
        showNotice(importing ? '正在读取新内容，请核对草稿后再发送' : '发送内容已变化，请核对草稿后再发送');
        return;
      }
    }
    if (!canSendDraft) return;
    if (nearbyId != null && !discovery.hasCandidate(nearbyId, endpoint)) {
      showNotice(const NearbySelectionChanged().message);
      return;
    }
    final networkGeneration = _networkGeneration;
    final expected = verifiedFingerprint ?? _endpointFingerprints[endpoint];
    final job = OutgoingTransfer(
      endpoint: endpoint,
      items: items,
      expectedFingerprint: expected,
      expectedDiscoveryId: nearbyId,
      requirePairing:
          expected == null && _endpointFingerprints.containsKey(endpoint),
    );
    await _send(
      job,
      networkGeneration,
      availableAlternates: nearbyId != null && verifiedFingerprint != null
          ? () => [
              for (final route in discovery.candidates)
                if (route.id == nearbyId &&
                    route.endpoint != endpoint &&
                    identifiedNearby(route)?.fingerprint == verifiedFingerprint)
                  route.endpoint,
            ]
          : null,
    );
  }

  Future<void> retry(OutgoingTransfer job, Endpoint endpoint) async {
    if (sending || querying) return;
    if (job.prepareRetry(endpoint) case final retry?) {
      await _send(retry, _networkGeneration, retryOf: job);
    }
  }

  Future<void> continueTransfer(OutgoingTransfer job, Endpoint endpoint) async {
    if (sending || querying || !job.canContinue) return;
    if (job.needsReceipt) await query(job, endpoint);
    await retry(job, endpoint);
  }

  Future<OutgoingTransfer> sendConversationFiles(
    String fingerprint,
    List<SendItem> files,
  ) async {
    if (sending || querying) throw const TransferException('请等待当前传输结束');
    final address = _sendEndpoint(fingerprint);
    if (address == null) throw const TransferException('设备离线，请重新连接后发送');
    validateBatch(files.map((file) => file.offer).toList());
    final job = OutgoingTransfer(
      endpoint: address,
      items: files,
      expectedFingerprint: fingerprint,
    );
    await _send(
      job,
      _networkGeneration,
      consumeDraft: false,
      propagateError: true,
    );
    return job;
  }

  void addToDraft(OutgoingTransfer job) {
    if (!job.canReselectDestination) return;
    final items = job.retryableItems;
    if (items.isEmpty) return;
    if (_pendingSharedText != null) {
      throw const TransferException(_sharedTextReviewRequired);
    }
    final files = [
      for (final item in items.toSet())
        if (item.offer.kind == ItemKind.file && !_files.contains(item)) item,
    ];
    final originalText = items
        .where((item) => item.offer.kind == ItemKind.text)
        .singleOrNull;
    var text = _text;
    if (originalText != null) {
      final value = originalText.textValue;
      if (value == null) throw const TransferException('原文本在本次会话中不可用');
      if (text != null && text.value != value) {
        throw const TransferException('草稿已有其他文本，请先处理当前草稿');
      }
      text ??= (value: value, item: originalText);
    }
    validateBatch([
      for (final item in [..._files, ...files, ?text?.item]) item.offer,
    ]);
    _files.addAll(files);
    _text = text;
    showNotice('内容已加入草稿，请重新选择并核对接收设备');
  }

  Future<void> _send(
    OutgoingTransfer job,
    int networkGeneration, {
    OutgoingTransfer? retryOf,
    Iterable<Endpoint> Function()? availableAlternates,
    bool consumeDraft = true,
    bool propagateError = false,
  }) async {
    final operation = _outgoingOperation = Completer<void>();
    job.phase = '正在记录发送任务';
    outgoing.insert(0, job);
    _notify();
    try {
      try {
        await _saveSendRecord(job);
      } on TransferException catch (error) {
        outgoing.remove(job);
        notice = error.message;
        if (propagateError) rethrow;
        return;
      }
      if (retryOf != null) {
        retryOf.registerRetry(job);
      } else if (consumeDraft) {
        final submitted = job.items.toSet();
        _files.removeWhere(submitted.contains);
        if (submitted.contains(_text?.item)) _text = null;
      }
      if (notice == _sendHistoryUnavailable) notice = null;
      job.phase = '正在连接';
      _notify();
      if (networkGeneration != _networkGeneration) {
        job.failure = job.cancellation.reason ?? _sendNetworkChanged;
        job.ended = true;
        _notify();
      } else {
        await _transmit(job, availableAlternates);
        if (networkGeneration == _networkGeneration) {
          _updateEndpointFingerprint(job);
        }
      }
      try {
        await _saveSendRecord(job);
      } on TransferException {
        showNotice('发送结果无法更新到本机历史');
      }
      await _autoRecover(job, networkGeneration);
    } finally {
      _outgoingOperation = null;
      operation.complete();
      _notify();
    }
  }

  Future<void> _transmit(
    OutgoingTransfer job,
    Iterable<Endpoint> Function()? availableAlternates,
  ) => _transfer.send(
    job,
    update: _notify,
    availableAlternates: availableAlternates,
    beforePayload: () => _saveSendRecord(job, payloadStarted: true),
    afterReceipt: () async {
      try {
        await _saveSendRecord(job, payloadStarted: true);
      } on TransferException {
        // Do not send another item until its receipt is recorded locally.
        if (job.results.length < job.offers.length) rethrow;
      }
    },
  );

  Future<void> _autoRecover(OutgoingTransfer first, int generation) async {
    var current = first;
    for (var attempt = 1; attempt <= 3; attempt++) {
      if (_closed ||
          !current.networkInterrupted ||
          current.cancellation.cancelled ||
          !current.resumeNegotiated ||
          (!current.needsReceipt && current.results.isEmpty) ||
          !current.offers.any((item) => item.kind == ItemKind.file)) {
        return;
      }
      current.phase = current.needsReceipt ? '等待自动核对接收结果' : '等待自动续传';
      _notify();
      await Future<void>.delayed(Duration(seconds: attempt * 2));
      if (_closed || generation != _networkGeneration) return;
      final fingerprint =
          current.peer?.fingerprint ?? current.expectedFingerprint;
      if (fingerprint == null || !profile.paired.containsKey(fingerprint)) {
        return;
      }
      final endpoint = _sendEndpoint(fingerprint) ?? current.endpoint;
      if (current.needsReceipt) {
        current.phase = '正在核对接收结果';
        _notify();
        try {
          await _queryReceipt(current, endpoint);
          if (_closed || generation != _networkGeneration) return;
          _notify();
        } on Exception {
          continue;
        }
        if (current.needsReceipt) return;
      }
      final retry = current.prepareRetry(endpoint);
      if (retry == null) return;
      retry.phase = '正在自动续传';
      outgoing.insert(0, retry);
      _notify();
      try {
        await _saveSendRecord(retry);
      } on TransferException {
        outgoing.remove(retry);
        showNotice(_sendHistoryUnavailable);
        return;
      }
      current.registerRetry(retry);
      await _transmit(retry, null);
      try {
        await _saveSendRecord(retry);
      } on TransferException {
        showNotice('自动续传结果无法更新到本机历史');
      }
      current = retry;
    }
  }

  void _updateEndpointFingerprint(OutgoingTransfer job) {
    final endpoint = job.endpoint;
    if (job.peer case final peer?) {
      _endpointFingerprints[endpoint] = peer.fingerprint;
    } else if (job.peerIdentityChanged &&
        (!_endpointFingerprints.containsKey(endpoint) ||
            _endpointFingerprints[endpoint] == job.expectedFingerprint)) {
      _endpointFingerprints[endpoint] = null;
    }
  }

  Future<void> _saveSendRecord(
    OutgoingTransfer job, {
    bool payloadStarted = false,
  }) async {
    try {
      await _history.save(job, payloadStarted: payloadStarted);
    } on FileSystemException {
      throw const TransferException(_sendHistoryUnavailable);
    }
  }

  Future<void> query(OutgoingTransfer job, Endpoint endpoint) async {
    if (querying || sending || !job.ended) return;
    final networkGeneration = _networkGeneration;
    final operation = _outgoingOperation = Completer<void>();
    querying = true;
    _notify();
    try {
      await _queryReceipt(job, endpoint);
      if (networkGeneration == _networkGeneration &&
          profile.paired.containsKey(job.peer?.fingerprint)) {
        _updateEndpointFingerprint(job);
      }
    } finally {
      querying = false;
      _outgoingOperation = null;
      operation.complete();
      _notify();
    }
  }

  Future<void> _queryReceipt(OutgoingTransfer job, Endpoint endpoint) async {
    if (_closed) throw const TransferException('查询已取消');
    final cancellation = _queryCancellation = TransferCancellation();
    try {
      await _transfer.query(
        job,
        endpoint,
        cancellation: cancellation,
        record: _saveSendRecord,
      );
    } finally {
      _queryCancellation = null;
    }
  }

  Future<void> setDeviceName(String name) async {
    await profile.rename(name.trim());
    unawaited(discovery.refresh());
    _notify();
  }

  Future<void> setDeviceNote(String fingerprint, String note) async {
    await profile.setNote(fingerprint, note.trim());
    _notify();
  }

  Future<void> setContact(String fingerprint, String note, String email) async {
    await profile.setContact(fingerprint, note.trim(), email: email.trim());
    _notify();
  }

  Future<void> setTheme(ThemeMode mode) async {
    await profile.setTheme(mode);
    _notify();
  }

  Future<void> setAppearance(Appearance appearance, {List<int>? photo}) async {
    await profile.setAppearance(appearance, photo: photo);
    _notify();
  }

  Future<void> setReceive(bool value) async {
    await profile.setReceiveEnabled(value);
    if (!value) _pauseIncoming();
    unawaited(discovery.refresh());
    _notify();
  }

  Future<void> setRequestPopups(bool value) async {
    await profile.setRequestPopups(value);
    _notify();
  }

  Future<void> changeDirectory({bool useDefault = false}) async {
    if (!canChangeDirectory) {
      throw const TransferException('请在本次接收结束后更换保存位置');
    }
    _changingDirectory = true;
    _notify();
    try {
      if (Platform.isAndroid) {
        if (useDefault) {
          await platform.useDefaultReceiveTree();
          _androidDestination = null;
        } else if (await platform.receiveTree(
              pick: true,
              onPermissionLost: _onReceivePermissionLost,
            )
            case final folder?) {
          _androidDestination = folder;
        } else {
          return;
        }
      } else {
        final path = await platform.pickDirectory();
        if (path == null) return;
        await _changeWindowsDirectory(path);
      }
      if (notice == _receiveLocationUnavailable) notice = null;
    } finally {
      _changingDirectory = false;
      unawaited(discovery.refresh());
      _notify();
    }
  }

  Future<void> _changeWindowsDirectory(String path) async {
    final directory = Directory(await Directory(path).resolveSymbolicLinks());
    final support = await profile.support.resolveSymbolicLinks();
    if (p.equals(support, directory.path) ||
        p.isWithin(support, directory.path)) {
      throw const TransferException('请选择应用配置目录之外的位置');
    }
    final candidate = ReceivedFiles(
      directory,
      platform.availableBytes,
      _receivePartials,
    );
    if (!_transfer.isStorageBusy(candidate)) {
      await candidate.verifyWritable();
      await candidate.removePartials();
    }
    await profile.setDestination(directory);
  }

  Future<List<ReceivedFile>> savedFiles() async {
    final files = await _destination().listFiles();
    files.sort((a, b) => a.name.compareTo(b.name));
    return files;
  }

  Future<void> setAutoReceive(String fingerprint, bool value) async {
    await profile.setAutoAccept(fingerprint, value);
    _notify();
  }

  Future<void> forget(String fingerprint) async {
    await _transfer.pairing.revoke(
      fingerprint,
      () => profile.forget(fingerprint),
    );
    _endpointFingerprints.removeWhere((_, verified) => verified == fingerprint);
    _contactEndpoints.remove(fingerprint);
    chat.unread.remove(fingerprint);
    _nearbyVerification.reset();
    _declineReceiveApprovals(fingerprint: fingerprint);
    _notify();
  }

  Future<void> clearConversation({String? fingerprint}) async {
    await chat.history.clear(fingerprint: fingerprint);
    if (fingerprint == null) {
      chat.unread.clear();
    } else {
      chat.unread.remove(fingerprint);
    }
    _notify();
  }

  Future<void> forgetAllContacts() async {
    if (sending || chat.sending || querying || pairing) {
      throw const TransferException('请等待当前连接或发送完成');
    }
    _transfer.cancelIncomingChecks();
    await _transfer.pairing.revokeAll(profile.forgetAll);
    _contactEndpoints.clear();
    _endpointFingerprints.clear();
    chat.unread.clear();
    _nearbyVerification.reset();
    _declineReceiveApprovals();
    _notify();
  }

  void _updateHotspot(HotspotStatus status) {
    if (hotspot.state == 'ready' && status.state != 'ready') {
      _stoppedHotspot = _hotspotCandidates(
        discovery.lastKnownAddresses ?? const [],
      ).map(_interfaceAddress).toSet();
    }
    hotspot = status;
    if (status.state != 'ready') _hotspotConnection = null;
    if (status.state != 'starting' && status.state != 'queued') {
      discovery.resetNetwork();
    }
    _notify();
  }

  Future<IncomingRoute> _captureIncomingRoute(Socket socket) async {
    final status = hotspot;
    final generation = _networkGeneration;
    final ready = status.state == 'ready';
    final address = ready && socket.address == InternetAddress.anyIPv4
        ? await androidSocketAddress(socket)
        : null;
    return (
      address: address,
      isCurrent: () =>
          ready &&
          identical(hotspot, status) &&
          generation == _networkGeneration,
    );
  }

  void _recordHotspotConnection(PeerIdentity peer, InternetAddress address) {
    if (_matchingHotspotRoute(address) case final route?) {
      _hotspotConnection = (name: peer.name, route: route);
      _notify();
    }
  }

  (int, InternetAddress)? _matchingHotspotRoute(InternetAddress address) {
    if (hotspot.state != 'ready') return null;
    final route = discovery.addresses
        .where((route) => route.endpoint.address == address)
        .singleOrNull;
    if (route == null) return null;
    final key = _interfaceAddress(route);
    return _beforeHotspot?.contains(key) == false ? key : null;
  }

  Future<void> startHotspot() async {
    // A cancelled request can briefly expose its interface before release.
    if (hotspot.state != 'stopping') {
      final known = discovery.hasInterfaceSnapshot || _stoppedHotspot.isNotEmpty
          ? discovery.lastKnownAddresses
          : null;
      _beforeHotspot = known?.map(_interfaceAddress).toSet()
        ?..removeAll(_stoppedHotspot);
    }
    await platform.startHotspot();
  }

  (int, InternetAddress) _interfaceAddress(LocalAddress route) =>
      (route.interface.index, route.endpoint.address);

  Iterable<LocalAddress> _hotspotCandidates(List<LocalAddress> routes) {
    final baseline = _beforeHotspot;
    if (baseline == null) return const [];
    return routes.where(
      (route) => !baseline.contains(_interfaceAddress(route)),
    );
  }

  Future<void> stopHotspot() async => platform.stopHotspot();

  void showNotice(String text) {
    notice = text;
    _notify();
  }

  void dismissNotice() {
    notice = null;
    _notify();
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    WidgetsBinding.instance.removeObserver(this);
    platform.dispose();
    _discovery?.stop();
    _resetNetworkVerification();
    for (final approval in approvals) {
      approval.decision.resolve(false);
    }
    if (sending) outgoing.first.cancellation.cancel();
    _queryCancellation?.cancel();
    _shutdown =
        Future.wait<void>([
              ?_service?.close(),
              ?_pairOperation?.then<void>((_) {}),
              ?_chat?.pending,
              ?_outgoingOperation?.future,
              if (Platform.isAndroid) platform.multicast(false),
            ])
            .whenComplete(profile.close)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                FlutterError.reportError(
                  FlutterErrorDetails(
                    exception: error,
                    stack: stack,
                    context: ErrorDescription('closing the transfer model'),
                  ),
                );
              },
            );
    super.dispose();
  }
}
