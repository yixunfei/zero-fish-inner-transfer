import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zero_fish_inner_transfer/app/platform_bridge.dart';
import 'package:zero_fish_inner_transfer/app/transfer_model.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/core/received_files.dart';
import 'package:zero_fish_inner_transfer/ui/received_files_dialog.dart';

void main() {
  testWidgets('接收目录读取超时后可重试，迟到的列表不会替换新结果', (tester) async {
    final stalled = Completer<List<ReceivedFile>>();
    var requests = 0;
    final model = _FileModel(
      () async => switch (++requests) {
        1 => stalled.future,
        2 => throw const TransferException('接收目录仍在读取，请稍后重试'),
        _ => const [ReceivedFile('新列表.bin', '/fixture/new.bin')],
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ReceivedFilesDialog(model: model)),
      ),
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('读取接收目录超时，请稍后重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('接收目录仍在读取，请稍后重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('新列表.bin'), findsOneWidget);
    expect(requests, 3);
    stalled.complete(const [ReceivedFile('旧列表.bin', '/fixture/old.bin')]);
    await tester.pumpAndSettle();
    expect(find.text('新列表.bin'), findsOneWidget);
    expect(find.text('旧列表.bin'), findsNothing);
  });

  testWidgets('另存显示目标文件名、取消和残留提示', (tester) async {
    const platform = MethodChannel('zero_inner_chat/platform');
    Object? result;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'saveFileAs');
      expect(call.arguments, containsPair('source', '/fixture/原文件.bin'));
      expect(call.arguments['lookupId'], isA<int>());
      if (result case final PlatformException error) throw error;
      return result;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ReceivedFilesDialog(model: _FileModel())),
      ),
    );
    await tester.pumpAndSettle();

    final saveAs = find.text('另存为');
    Future<void> save(Object? reply) async {
      result = reply;
      await tester.tap(saveAs);
      await tester.pumpAndSettle();
    }

    await save({'name': '另存目标 (1).bin'});
    expect(find.text('已另存 另存目标 (1).bin'), findsOneWidget);
    await save({'name': null});
    expect(find.text('已另存文件'), findsOneWidget);
    await save(null);
    expect(find.textContaining('已另存'), findsNothing);
    const unfocused = '操作已中断，请回到应用后重试';
    await save(
      PlatformException(code: 'received_file_unfocused', message: unfocused),
    );
    expect(find.text(unfocused), findsOneWidget);
    const remaining = '另存失败，目标目录可能留有未写完的文件，请检查';
    await save(PlatformException(code: 'export_cleanup', message: remaining));
    expect(find.text(remaining), findsOneWidget);
    expect(find.text('原文件.bin'), findsOneWidget);
  });

  testWidgets('关闭接收文件窗口撤回旧查询，重开后独立处理新查询', (tester) async {
    const platform = MethodChannel('zero_inner_chat/platform');
    final oldReply = Completer<Object?>();
    final newReply = Completer<Object?>();
    final opened = <int>[];
    final cancelled = <int>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(platform, (call) async {
      switch (call.method) {
        case 'saveFileAs':
          opened.add(call.arguments['lookupId'] as int);
          return opened.length == 1 ? oldReply.future : newReply.future;
        case 'cancelReceivedFileLookup':
          cancelled.add(call.arguments as int);
          return null;
        default:
          fail('Unexpected method ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => ReceivedFilesDialog(model: _FileModel()),
            ),
            child: const Text('查看'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('另存为'));
    await tester.pump();
    expect(opened, hasLength(1));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(cancelled, opened);
    expect(find.byType(ReceivedFilesDialog), findsNothing);

    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('另存为'));
    await tester.pump();
    expect(opened, hasLength(2));
    expect(opened[1], isNot(opened[0]));
    oldReply.complete({'name': '旧查询.bin'});
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('已另存 旧查询.bin'), findsNothing);

    newReply.complete({'name': '新查询.bin'});
    await tester.pumpAndSettle();
    expect(find.text('已另存 新查询.bin'), findsOneWidget);
    expect(cancelled, [opened[0]]);
  });
}

class _FileModel implements TransferModel {
  _FileModel([this.list]);

  final Future<List<ReceivedFile>> Function()? list;

  @override
  final platform = PlatformBridge();

  @override
  bool get usesCustomAndroidDirectory => false;

  @override
  Future<List<ReceivedFile>> savedFiles() =>
      list?.call() ??
      Future.value(const [ReceivedFile('原文件.bin', '/fixture/原文件.bin')]);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
