import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'connection.dart';
import 'identity.dart';
import 'models.dart';

enum SessionIntent { offer, query, probe, pair, chat }

extension on SessionIntent {
  bool get allowsConfirmation =>
      this == SessionIntent.offer || this == SessionIntent.pair;
}

class PeerIdentityChanged extends TransferException {
  const PeerIdentityChanged()
    : super('对方的设备密钥已变化。请核对目标。若要发送给此地址上的设备，请新建任务并核对配对码');
}

class NearbySelectionChanged extends TransferException {
  const NearbySelectionChanged() : super('无法核对所选附近设备，请重新选择，或核对后使用手动地址');
}

class UserDecision {
  UserDecision({required this.dismiss});

  final void Function() dismiss;
  final _answer = Completer<bool>();
  Future<bool> get answer => _answer.future;

  void resolve(bool accepted) {
    if (!_answer.isCompleted) _answer.complete(accepted);
  }
}

class PairingProtocol {
  PairingProtocol({
    required this.identity,
    required this.name,
    required bool Function(String) isPaired,
    required this.remember,
    required this.ask,
  }) : _readTrust = isPaired;

  final DeviceIdentity identity;
  final String Function() name;
  final bool Function(String) _readTrust;
  final Future<void> Function(PeerIdentity) remember;
  final UserDecision Function(PeerIdentity, String) ask;
  final _confirmations = <SecureLink, String>{};
  final _revocations = <String, Future<void>>{};
  Future<void>? _clearTrust;

  bool isPaired(String fingerprint) =>
      _clearTrust == null &&
      !_revocations.containsKey(fingerprint) &&
      _readTrust(fingerprint);

  Future<void> revokeAll(Future<void> Function() remove) =>
      _clearTrust ??= Future<void>.microtask(() async {
        for (final link in _confirmations.keys.toList()) {
          link.abort();
        }
        await remove();
      }).whenComplete(() => _clearTrust = null);

  Future<PeerIdentity> identify(SecureLink link, String discoveryId) async {
    final server = _serverKey(link);
    _rejectSelf(server);
    await link.send('hello', {
      'version': protocolVersion,
      'intent': 'identify',
    });
    final response = await link.receive({'identity'});
    if (response['id'] != discoveryId) throw const NearbySelectionChanged();
    return PeerIdentity(
      _alias(response),
      server.fingerprint,
      device: DeviceDescription.fromJson(response['device']),
    );
  }

  DeviceKey _serverKey(SecureLink link) {
    final certificate = link.socket.peerCertificate;
    if (certificate == null) {
      throw const TransferException('对方未提供设备证书');
    }
    return DeviceKey.fromCertificate(certificate.pem);
  }

  void _rejectSelf(DeviceKey server) {
    if (server.fingerprint == identity.key.fingerprint) {
      throw const TransferException('该地址属于本机');
    }
  }

  Future<void> revoke(String fingerprint, Future<void> Function() remove) {
    return _revocations.putIfAbsent(fingerprint, () {
      return Future<void>.microtask(() async {
        // Closing a link can remove its pending confirmation immediately.
        for (final MapEntry(key: link, value: id)
            in _confirmations.entries.toList()) {
          if (id == fingerprint) link.abort();
        }
        await remove();
      }).whenComplete(() {
        _revocations.remove(fingerprint);
      });
    });
  }

  Future<PeerIdentity> connect(
    SecureLink link,
    SessionIntent intent, {
    String? expectedFingerprint,
    String? expectedDiscoveryId,
    bool requirePairing = false,
  }) async {
    final server = _serverKey(link);
    if (expectedFingerprint != null &&
        server.fingerprint != expectedFingerprint) {
      throw const PeerIdentityChanged();
    }
    _rejectSelf(server);
    if ((intent == SessionIntent.probe || intent == SessionIntent.chat) &&
        !isPaired(server.fingerprint)) {
      throw const TransferException('对方未通过配对确认');
    }
    final certificateHash = sha256
        .convert(link.socket.peerCertificate!.der)
        .toString();
    final localName = name();
    final nonce = base64Url.encode(randomBytes(32));
    final transcriptBase = [
      intent.name,
      identity.key.fingerprint,
      server.fingerprint,
      certificateHash,
      localName,
    ];
    final commitment = _commit(transcriptBase, nonce);
    await link.send('hello', {
      'version': protocolVersion,
      'intent': intent.name,
      'name': localName,
      'key': identity.key.wire,
      'commitment': commitment,
    });
    final challenge = await link.receive({'challenge'});
    link.fileResume = challenge['fileResume'] == true;
    if (link.fileResume && challenge['maxBlockSize'] == fastBlockSize) {
      link.maxBlockSize = fastBlockSize;
    }
    if (expectedDiscoveryId != null &&
        challenge['discoveryId'] != expectedDiscoveryId) {
      throw const NearbySelectionChanged();
    }
    final peer = PeerIdentity(_alias(challenge), server.fingerprint);
    final serverNonce = _nonce(challenge);
    final known =
        !requirePairing &&
        (intent == SessionIntent.pair ||
            expectedDiscoveryId == null ||
            expectedFingerprint != null) &&
        isPaired(peer.fingerprint);
    final transcript = _transcript(
      transcriptBase,
      peer.name,
      nonce,
      serverNonce,
      known,
    );
    await link.send('proof', {
      'nonce': nonce,
      'known': known,
      'signature': identity.sign(transcript),
    });
    final state = await link.receive({'pairing', 'ready'});
    final needsConfirmation = state['type'] == 'pairing';
    if (needsConfirmation) {
      if (!intent.allowsConfirmation) {
        throw const TransferException('对方未通过配对确认');
      }
      await _confirm(link, peer, transcript, waitForReady: true);
    }
    if ((!needsConfirmation && !known) || !isPaired(peer.fingerprint)) {
      throw const TransferException('对方没有完成配对确认');
    }
    return peer;
  }

  Future<(PeerIdentity, SessionIntent)> accept(
    SecureLink link,
    Map<String, Object?> hello, {
    required bool Function() canReceive,
    required String discoveryId,
    bool fileResume = false,
  }) async {
    if (hello['version'] != protocolVersion) {
      throw const FormatException('协议版本不一致');
    }
    final intent = switch (hello['intent']) {
      'offer' => SessionIntent.offer,
      'query' => SessionIntent.query,
      'probe' => SessionIntent.probe,
      'pair' => SessionIntent.pair,
      'chat' => SessionIntent.chat,
      _ => throw const FormatException('无效的连接用途'),
    };
    final client = DeviceKey.fromWire(jsonString(hello, 'key'));
    if (client.fingerprint == identity.key.fingerprint) {
      throw const TransferException('该连接来自本机');
    }
    final peer = PeerIdentity(_alias(hello), client.fingerprint);
    final commitment = jsonString(hello, 'commitment');
    if (!fingerprintPattern.hasMatch(commitment)) {
      throw const FormatException('无效的配对承诺');
    }
    final nonce = base64Url.encode(randomBytes(32));
    final localName = name();
    if (intent == SessionIntent.offer && fileResume) {
      link.maxBlockSize = fastBlockSize;
    }
    await link.send('challenge', {
      'name': localName,
      'nonce': nonce,
      if (intent == SessionIntent.offer && fileResume) 'fileResume': true,
      if (intent == SessionIntent.offer && fileResume)
        'maxBlockSize': fastBlockSize,
      if (intent.allowsConfirmation) 'discoveryId': discoveryId,
    });
    final proof = await link.receive({'proof'});
    final clientNonce = _nonce(proof);
    final transcriptBase = [
      intent.name,
      client.fingerprint,
      identity.key.fingerprint,
      identity.certificateHash,
      peer.name,
    ];
    final known = jsonBool(proof, 'known');
    final transcript = _transcript(
      transcriptBase,
      localName,
      clientNonce,
      nonce,
      known,
    );
    if (commitment != _commit(transcriptBase, clientNonce) ||
        !client.verify(transcript, jsonString(proof, 'signature'))) {
      throw const FormatException('设备身份验证失败');
    }
    if (intent != SessionIntent.query && !canReceive()) {
      await link.send('error', {'code': 'disabled'});
      throw const TransferException('当前关闭接收或不在前台');
    }
    if (!known || !isPaired(peer.fingerprint)) {
      if (!intent.allowsConfirmation) {
        await link.send('error', {'code': 'pairing'});
        throw const TransferException('对方未通过配对确认');
      }
      await link.send('pairing');
      await _confirm(link, peer, transcript);
    }
    if (!isPaired(peer.fingerprint)) {
      await link.send('error', {'code': 'pairing'});
      throw const TransferException('对方未通过配对确认');
    }
    await link.send('ready');
    return (peer, intent);
  }

  Future<void> _confirm(
    SecureLink link,
    PeerIdentity peer,
    Uint8List transcript, {
    bool waitForReady = false,
  }) async {
    const cancelled = TransferException('配对连接已取消');
    if (_clearTrust != null || _revocations.containsKey(peer.fingerprint)) {
      throw cancelled;
    }
    final digest = sha256.convert(transcript).toString().toUpperCase();
    final code = List.generate(
      5,
      (i) => digest.substring(i * 4, i * 4 + 4),
    ).join(' ');
    _confirmations[link] = peer.fingerprint;
    UserDecision? pending;
    try {
      final decision = pending = ask(peer, code);
      await Future.any([
        Future.wait([
          _sendConfirmation(link, decision),
          _readConfirmation(link),
        ], eagerError: true),
        link.whenClosing.then((_) => throw cancelled),
      ]);
      // The receiver must persist its pairing record before confirming readiness.
      if (waitForReady) await link.receive({'ready'});
      if (link.isClosed ||
          _clearTrust != null ||
          _revocations.containsKey(peer.fingerprint)) {
        throw cancelled;
      }
      await remember(peer);
      if (link.isClosed) throw cancelled;
    } finally {
      _confirmations.remove(link);
      pending?.resolve(false);
      pending?.dismiss();
    }
  }
}

Future<void> _sendConfirmation(SecureLink link, UserDecision decision) async {
  final accepted = await decision.answer.timeout(
    decisionTimeout,
    onTimeout: () => false,
  );
  await link.send('confirmation', {'accepted': accepted});
  if (!accepted) throw const TransferException('本机取消配对或确认超时');
}

Future<void> _readConfirmation(SecureLink link) async {
  final reply = await link.receive({
    'confirmation',
  }, headerTimeout: decisionReadTimeout);
  if (!jsonBool(reply, 'accepted')) {
    throw const TransferException('对方取消配对或确认超时');
  }
  link.watchForPeerClose();
}

String _alias(Map<String, Object?> fields) {
  final value = jsonString(fields, 'name');
  if (!validAlias(value)) throw const FormatException('无效的设备名称');
  return value;
}

String _nonce(Map<String, Object?> fields) {
  final value = jsonString(fields, 'nonce');
  readBase64(value, 32);
  return value;
}

String _commit(List<String> base, String clientNonce) => sha256
    .convert(
      utf8.encode(
        jsonEncode(['zero-inner-chat/commit/1', ...base, clientNonce]),
      ),
    )
    .toString();

Uint8List _transcript(
  List<String> base,
  String serverName,
  String clientNonce,
  String serverNonce,
  bool clientKnowsServer,
) => utf8.encode(
  jsonEncode([
    'zero-inner-chat/authenticate/1',
    ...base,
    serverName,
    clientNonce,
    serverNonce,
    clientKnowsServer,
  ]),
);
