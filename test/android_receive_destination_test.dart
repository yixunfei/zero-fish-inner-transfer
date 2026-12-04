import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zero_fish_inner_transfer/app/android_receive_destination.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tests/receive-tree');
  const tree = 'content://test/tree/selected';
  final destination = AndroidReceiveDestination(channel, {
    'tree': tree,
    'label': '接收目录',
  });

  tearDown(
    () =>
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
  );

  test('Android 分批写入临时文件，发布前刷新末尾，清理错误保留原结果', () async {
    final operations = <String>[];
    final chunks = <Uint8List>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      operations.add(call.method);
      final arguments = call.arguments as Map;
      expect(arguments['tree'], tree);
      if (call.method != 'receiveTreeStage') {
        expect(arguments['id'], 'stage-id');
      }
      switch (call.method) {
        case 'receiveTreeStage':
          return 'stage-id';
        case 'receiveTreeWrite':
          chunks.add(arguments['bytes'] as Uint8List);
          return null;
        case 'receiveTreePublish':
          expect(arguments['name'], '构建.txt');
          return {
            'name': '构建 (2).txt',
            'source': 'content://test/document/result',
          };
        case 'receiveTreeDiscard':
          throw PlatformException(code: 'receive_tree_io');
        default:
          return null;
      }
    });

    final stage = await destination.stage();
    final input = Uint8List(128 * 1024)..fillRange(0, 128 * 1024, 42);
    await stage.write(input);
    expect(operations, ['receiveTreeStage']);
    await stage.write(input);
    await stage.write(Uint8List.fromList([3, 8]));
    await stage.finish();
    final saved = await stage.publish('构建.txt');
    await stage.discard();
    expect(saved.name, '构建 (2).txt');
    expect(chunks.map((chunk) => chunk.length), [256 * 1024, 2]);
    expect(chunks.first.every((byte) => byte == 42), true);
    expect(chunks.last, [3, 8]);
    expect(operations, [
      'receiveTreeStage',
      'receiveTreeWrite',
      'receiveTreeWrite',
      'receiveTreeFinish',
      'receiveTreePublish',
      'receiveTreeDiscard',
    ]);
  });

  test('Android 区分目录权限错误与空间不足', () async {
    final reported = <AndroidReceiveDestination>[];
    final tracked = AndroidReceiveDestination(channel, {
      'tree': tree,
      'label': '接收目录',
    }, onPermissionLost: reported.add);
    var error = 'disk_full';
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: error);
    });
    expect(await tracked.hasSpace(1), false);
    expect(await tracked.hasSpace(0), false);
    error = 'receive_tree_io';
    await expectLater(tracked.hasSpace(1), throwsA(isA<FileSystemException>()));
    await expectLater(tracked.hasSpace(0), throwsA(isA<FileSystemException>()));
    expect(tracked.permissionLost, isFalse);
    expect(reported, isEmpty);
    error = 'receive_tree_permission';
    await expectLater(
      tracked.listFiles(),
      throwsA(isA<AndroidReceivePermissionLost>()),
    );
    await expectLater(
      tracked.hasSpace(0),
      throwsA(isA<AndroidReceivePermissionLost>()),
    );
    expect(tracked.permissionLost, isTrue);
    expect(reported, [tracked]);
    expect(destination.permissionLost, isFalse);
  });
}
