import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'identity.dart';
import 'models.dart';

const transferAlpn = 'zero-inner-chat/1';
const connectTimeout = Duration(seconds: 8);
const idleTimeout = Duration(seconds: 25);
const decisionTimeout = Duration(seconds: 75);
const decisionReadTimeout = Duration(seconds: 82);
const blockSize = 64 * 1024;
const _maxControlSize = 128 * 1024;

class SecureLink {
  bool fileResume = false;
  SecureLink(this.socket) : _iterator = StreamIterator(socket) {
    // The sink can fail while waiting for a read or for a user's decision.
    unawaited(socket.done.then<void>((_) {}, onError: (_, _) {}));
  }

  final SecureSocket socket;
  final StreamIterator<Uint8List> _iterator;
  Future<bool>? _pendingRead;
  Uint8List _buffer = Uint8List(0);
  int _offset = 0;
  int _queued = 0;
  bool _closed = false;
  final _closingSignal = Completer<void>();
  Future<void>? _closing;
  bool get isClosed => _closingSignal.isCompleted;
  Future<void> get whenClosing => _closingSignal.future;

  void watchForPeerClose() {
    if (isClosed || _offset < _buffer.length || _pendingRead != null) return;
    // Keep the next chunk available for the next protocol read if it arrives.
    final next = _pendingRead = _iterator.moveNext();
    unawaited(
      next.then<void>((hasData) {
        if (!hasData) abort();
      }, onError: (Object _, StackTrace _) => abort()),
    );
  }

  Future<Map<String, Object?>> receive(
    Set<String> expected, {
    Duration? headerTimeout = idleTimeout,
  }) async {
    final size = await _readLength(headerTimeout);
    if (size < 1 || size > _maxControlSize) {
      throw const FormatException('控制消息过大或为空');
    }
    final content = BytesBuilder(copy: false);
    await _read(size, content.add, idleTimeout).timeout(idleTimeout);
    final message = jsonObject(jsonDecode(utf8.decode(content.takeBytes())));
    if (message['type'] == 'error') {
      throw TransferException(switch (message['code']) {
        'disabled' => '对方当前关闭接收或不在前台',
        'busy' => '对方正在处理其他传输',
        'space' => '对方接收目录空间不足',
        'storage' => '对方无法写入接收位置',
        'receipt_storage' => '对方无法读取接收回执，请在接收设备核对',
        'storage_busy' => '对方接收目录仍在检查，请稍后重试',
        'storage_timeout' => '对方接收目录检查超时，请稍后重试',
        'pairing' => '对方未通过配对确认',
        'cancelled' => '对方取消了传输',
        _ => '对方无法继续本次操作',
      });
    }
    if (!expected.contains(message['type'])) {
      throw const FormatException('收到意外的协议消息');
    }
    return message;
  }

  Future<void> send(String type, [Map<String, Object?> fields = const {}]) {
    if (isClosed) throw const TransferException('传输连接已关闭');
    _writeControl(type, fields);
    return flush();
  }

  void cancelIncoming() {
    if (isClosed) return;
    _closingSignal.complete();
    _closing ??= _notifyCancellation();
  }

  Future<void> _notifyCancellation() async {
    try {
      _writeControl('error', {'code': 'cancelled'});
      await socket.flush().timeout(const Duration(seconds: 1));
    } on Object {
      // Local cancellation still closes the connection if the sender is gone.
    }
    await _shutdown();
  }

  void _writeControl(String type, Map<String, Object?> fields) {
    final payload = utf8.encode(jsonEncode({'type': type, ...fields}));
    if (payload.length > _maxControlSize) {
      throw const FormatException('控制消息过大');
    }
    _write(payload);
  }

  Future<int> readBlock(
    int remaining,
    FutureOr<void> Function(Uint8List) consume,
  ) async {
    final length = await _readLength(idleTimeout);
    if (length > blockSize || length > remaining) {
      throw const FormatException('条目内容超过申请大小');
    }
    if (length != 0) await _read(length, consume, idleTimeout);
    return length;
  }

  Future<void> writeBlock(List<int> bytes) async {
    _write(bytes);
    if (_queued >= 512 * 1024) await flush();
  }

  Future<void> flush() async {
    if (isClosed) throw const TransferException('传输连接已关闭');
    try {
      await socket.flush().timeout(idleTimeout);
    } on StateError {
      throw const TransferException('连接中断');
    }
    _queued = 0;
  }

  void _write(List<int> bytes) {
    if (_closed) throw const TransferException('传输连接已关闭');
    try {
      socket.add(
        (ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List(),
      );
      if (bytes.isNotEmpty) socket.add(bytes);
    } on StateError {
      throw const TransferException('连接中断');
    }
    _queued += bytes.length + 4;
  }

  Future<int> _readLength(Duration? timeout) async {
    final bytes = BytesBuilder(copy: false);
    final read = _read(4, bytes.add, timeout);
    await (timeout == null ? read : read.timeout(timeout));
    return ByteData.sublistView(bytes.takeBytes()).getUint32(0);
  }

  Future<void> _read(
    int count,
    FutureOr<void> Function(Uint8List) consume,
    Duration? timeout,
  ) async {
    while (count > 0) {
      if (isClosed) throw const TransferException('传输已取消');
      if (_offset == _buffer.length) {
        final next = _pendingRead ?? _iterator.moveNext();
        _pendingRead = null;
        if (!await (timeout == null ? next : next.timeout(timeout))) {
          throw const TransferException('连接中断');
        }
        _buffer = _iterator.current;
        _offset = 0;
      }
      final take = math.min(count, _buffer.length - _offset);
      final chunk = Uint8List.sublistView(_buffer, _offset, _offset + take);
      _offset += take;
      count -= take;
      await consume(chunk);
    }
  }

  void abort() => unawaited(finish());

  Future<void> finish() => _closing ??= _shutdown();

  Future<void> _shutdown() async {
    _closed = true;
    if (!isClosed) _closingSignal.complete();
    try {
      await socket.close().timeout(const Duration(seconds: 2));
    } on Object {
      // Receipt delivery is confirmed by the remote reader or a later query.
    } finally {
      socket.destroy();
      await _iterator.cancel();
    }
  }
}

Future<SecureLink> openLink(Socket raw, Future<SecureSocket> handshake) async {
  try {
    final socket = await handshake.timeout(
      connectTimeout,
      onTimeout: () {
        raw.destroy();
        throw const TransferException('加密连接超时');
      },
    );
    if (socket.selectedProtocol != transferAlpn) {
      socket.destroy();
      throw const TransferException('对方未启用兼容的加密传输协议');
    }
    return SecureLink(socket);
  } on Object {
    raw.destroy();
    rethrow;
  }
}

Future<SecureLink> connectLink(Socket raw) => openLink(
  raw,
  SecureSocket.secure(
    raw,
    context: tlsContext(),
    supportedProtocols: [transferAlpn],
    // Only a candidate enters the handshake. Pairing verifies its actual key
    // before a transfer offer can be exchanged.
    onBadCertificate: (certificate) {
      final now = DateTime.now();
      return !now.isBefore(certificate.startValidity) &&
          !now.isAfter(certificate.endValidity);
    },
  ),
);

Future<SecureLink> acceptLink(Socket raw, SecurityContext context) =>
    openLink(raw, SecureSocket.secureServer(raw, context));
