import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zero_fish_inner_transfer/core/connection.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';

class _FailingCleanupSocket extends Fake implements SecureSocket {
  final input = StreamController<Uint8List>(
    onCancel: () async => throw const SocketException('测试关闭失败'),
  );
  bool destroyed = false;

  @override
  Future<void> get done => Future.value();

  @override
  Future<void> close() async {}

  @override
  void destroy() => destroyed = true;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => input.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

void main() {
  for (final abort in [false, true]) {
    test('关闭订阅失败时仍能结束连接（主动取消 $abort）', () async {
      final socket = _FailingCleanupSocket();
      final link = SecureLink(socket);
      final reading = expectLater(
        link.receive({'receipt'}),
        throwsA(isA<TransferException>()),
      );
      if (abort) link.abort();
      await link.finish();
      await reading;
      await link.finish();
      expect(socket.destroyed, isTrue);
      await socket.input.close();
    });
  }
}
