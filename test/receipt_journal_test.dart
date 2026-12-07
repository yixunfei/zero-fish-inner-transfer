import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:zero_fish_inner_transfer/app/transfer_model.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/core/receipt_journal.dart';
import 'package:zero_fish_inner_transfer/core/receive_partials.dart';
import 'package:zero_fish_inner_transfer/core/received_files.dart';
import 'package:zero_fish_inner_transfer/core/send_history.dart';
import 'package:zero_fish_inner_transfer/core/transfer_service.dart';
import 'package:zero_fish_inner_transfer/ui/job_cards.dart';

void main() {
  final fingerprint = 'a' * 64;
  final saved = ItemReceipt(
    index: 0,
    outcome: ItemOutcome.saved,
    savedName: '报告.txt',
    digest: 'd' * 64,
  );

  testWidgets('设备密钥变化后可以从失败任务把原内容加入草稿', (tester) async {
    final job =
        OutgoingTransfer(
            endpoint: Endpoint(InternetAddress.loopbackIPv4, 47591),
            items: [SendItem.text('原内容')],
          )
          ..ended = true
          ..failure = '对方的设备密钥已变化'
          ..peerIdentityChanged = true;
    final model = _IdleTransferModel();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OutgoingCard(model: model, job: job),
        ),
      ),
    );

    expect(find.text('加入草稿'), findsOneWidget);
    expect(find.text('重试未送达项'), findsOneWidget);
    await tester.tap(find.text('加入草稿'));
    await tester.pumpAndSettle();
    expect(model.addedJob, same(job));
  });

  test('恢复最近的有效接收回执，保留损坏记录并清理过期和暂存文件', () async {
    final root = await Directory.systemTemp.createTemp('zero-receipts-');
    addTearDown(() => root.delete(recursive: true));
    final journal = ReceiptJournal(root);
    final now = DateTime.now();
    File at(String id) => File(p.join(root.path, '$fingerprint-$id.json'));
    Future<void> write(String id, DateTime modified) async {
      final receipt = BatchReceipt(
        id: id,
        itemCount: 1,
        complete: true,
        items: [saved],
      );
      await at(id).writeAsString(jsonEncode(receipt.toJson()));
      await at(id).setLastModified(modified);
    }

    final expiredId = '1' * 32;
    final olderId = '2' * 32;
    final latestId = '3' * 32;
    final mismatchId = '4' * 32;
    final corruptId = '5' * 32;
    final oversizedId = '7' * 32;
    await write(expiredId, now.subtract(const Duration(days: 8)));
    await write(olderId, now.subtract(const Duration(minutes: 2)));
    await write(latestId, now.subtract(const Duration(minutes: 1)));
    await at(mismatchId).writeAsBytes(await at(latestId).readAsBytes());
    await at(corruptId).writeAsString('{');
    final oversized = jsonObject(jsonDecode(await at(latestId).readAsString()))
      ..['id'] = oversizedId;
    await at(
      oversizedId,
    ).writeAsString('${' ' * (256 * 1024)}${jsonEncode(oversized)}');
    final staged = await File(
      p.join(root.path, '.zero-${'6' * 32}.part'),
    ).create();

    final latest = await journal.recoverLatest();
    expect(latest?.fingerprint, fingerprint);
    expect(latest?.receipt.id, latestId);
    expect(latest?.receipt.items.single.savedName, '报告.txt');
    expect(latest?.offers, isEmpty);
    expect(latest?.savedLocations, isEmpty);
    expect(await journal.find(fingerprint, olderId), isNotNull);
    expect(await at(expiredId).exists(), isFalse);
    expect(await staged.exists(), isFalse);
    expect(await at(mismatchId).exists(), isTrue);
    expect(await at(corruptId).exists(), isTrue);
    expect(await at(oversizedId).length(), greaterThan(256 * 1024));
    await expectLater(
      journal.find(fingerprint, oversizedId),
      throwsA(isA<ReceiptReadException>()),
    );
  });

  test('接收记录保存清单，清单损坏时仍能读取原回执', () async {
    final root = await Directory.systemTemp.createTemp('zero-receipt-offers-');
    addTearDown(() => root.delete(recursive: true));
    final journal = ReceiptJournal(root);
    final id = 'a' * 32;
    final receipt = BatchReceipt(
      id: id,
      itemCount: 3,
      complete: false,
      items: [saved],
      publishing: true,
    );
    const offers = [
      ItemOffer(ItemKind.file, '原报告.txt', 13),
      ItemOffer(ItemKind.file, '需核对.bin', 15),
      ItemOffer(ItemKind.text, '文本', 27),
    ];
    const location = '内部共享存储 / Download/原目录';
    const publishingLocation = '内部共享存储 / Download/核对目录';
    await journal.save(
      fingerprint,
      receipt,
      offers: offers,
      savedLocations: const {0: location},
      publishingLocation: publishingLocation,
    );
    final recent = (await journal.recoverLatest())!;
    expect(
      recent.offers.map((offer) => offer.toJson()),
      offers.map((offer) => offer.toJson()),
    );
    expect(recent.savedLocations, {0: location});
    expect(recent.publishingLocation, publishingLocation);
    expect((await journal.find(fingerprint, id))?.toJson(), receipt.toJson());

    final file = File(p.join(root.path, '$fingerprint-$id.json'));
    final raw = jsonObject(jsonDecode(await file.readAsString()));
    expect(raw['savedLocations'], {
      location: [0],
    });
    expect(raw['publishingLocation'], publishingLocation);
    raw.remove('publishingLocation');
    await file.writeAsString(jsonEncode(raw));
    expect((await journal.recoverLatest())?.publishingLocation, isNull);

    raw['publishingLocation'] = publishingLocation;
    raw['publishing'] = false;
    await file.writeAsString(jsonEncode(raw));
    expect((await journal.recoverLatest())?.publishingLocation, isNull);

    raw['publishing'] = true;
    raw['savedLocations'] = {
      location: [0, 1, -1, '0'],
      '坏元数据': 3,
    };
    await file.writeAsString(jsonEncode(raw));
    expect((await journal.recoverLatest())?.savedLocations, {0: location});
    raw['offers'] = [
      offers[0].toJson(),
      {'kind': 'file', 'name': '../失效.txt', 'size': 27},
      offers[2].toJson(),
    ];
    await file.writeAsString(jsonEncode(raw));
    final damaged = (await journal.recoverLatest())!;
    expect(damaged.offers, isEmpty);
    expect(damaged.savedLocations, isEmpty);
    expect(damaged.publishingLocation, isNull);
    expect(damaged.receipt.toJson(), receipt.toJson());
    expect((await journal.find(fingerprint, id))?.toJson(), receipt.toJson());
  });

  test('旧完成标志和发布标志不妨碍读取逐项回执', () {
    final fields = {
      'id': newJobId(),
      'count': 2,
      'complete': true,
      'publishing': true,
      'items': [saved.toJson()],
    };
    final incomplete = BatchReceipt.fromJson(fields);
    expect(incomplete.complete, isFalse);
    expect(incomplete.publishing, isTrue);
    final complete = BatchReceipt.fromJson({...fields, 'count': 1});
    expect(complete.complete, isTrue);
    expect(complete.publishing, isNull);
    expect(complete.items.single.savedName, saved.savedName);
  });

  test('发布收尾可重建被移除的回执', () async {
    final root = await Directory.systemTemp.createTemp('zero-receipt-settle-');
    addTearDown(() => root.delete(recursive: true));
    final journal = ReceiptJournal(root);
    final receipt = BatchReceipt(
      id: newJobId(),
      itemCount: 1,
      complete: true,
      items: [saved],
    );
    await journal.save(fingerprint, receipt, preserveHistoryOrder: true);
    expect(
      (await journal.find(fingerprint, receipt.id))?.items.single.saved,
      isTrue,
    );
  });

  test('完整批次的历史可读取，超大记录独立跳过', () async {
    final root = await Directory.systemTemp.createTemp('zero-full-history-');
    addTearDown(() => root.delete(recursive: true));
    final journal = ReceiptJournal(Directory(p.join(root.path, 'receipts')));
    final history = SendHistory(Directory(p.join(root.path, 'sent')));
    final offers = List.filled(
      maxBatchItems,
      ItemOffer(ItemKind.file, '${'名' * 73}a', 0),
    );
    final results = [
      for (var index = 0; index < offers.length; index++)
        ItemReceipt(
          index: index,
          outcome: ItemOutcome.saved,
          savedName: '存' * 80,
          digest: 'd' * 64,
        ),
    ];
    final id = newJobId();
    final receipt = BatchReceipt(
      id: id,
      itemCount: offers.length,
      complete: true,
      items: results,
    );
    await journal.save(fingerprint, receipt, offers: offers);
    final recovered = (await journal.recoverLatest())!;
    expect(recovered.offers, hasLength(maxBatchItems));
    expect(recovered.receipt.toJson(), receipt.toJson());
    await journal.save(
      fingerprint,
      receipt,
      offers: offers,
      savedLocations: {
        for (var index = 0; index < maxBatchItems; index++)
          index: 'C:/超长目录/${'名' * 1024}/$index',
      },
    );
    final recoveredWithoutLocations = (await journal.recoverLatest())!;
    expect(recoveredWithoutLocations.savedLocations, isEmpty);
    expect(recoveredWithoutLocations.receipt.toJson(), receipt.toJson());
    expect(recoveredWithoutLocations.offers, hasLength(maxBatchItems));
    await history.save(
      OutgoingTransfer.restored(
        endpoint: Endpoint(InternetAddress.loopbackIPv4, 47591),
        offers: offers,
        id: id,
        createdAt: DateTime.now(),
        peer: PeerIdentity('接收设备', fingerprint),
        failure: null,
        needsReceipt: false,
        results: results,
      ),
    );
    final valid = File(p.join(history.directory.path, '$id.json'));
    final oversizedId = newJobId();
    final extra = jsonObject(jsonDecode(await valid.readAsString()));
    jsonObject(extra['receipt'])['id'] = oversizedId;
    final oversized = File(p.join(history.directory.path, '$oversizedId.json'));
    await oversized.writeAsString('${' ' * (256 * 1024)}${jsonEncode(extra)}');
    final restored = await history.load();
    expect(restored.jobs.single.id, id);
    expect(restored.jobs.single.results, hasLength(maxBatchItems));
    expect(restored.unreadable, 1);
    expect(await oversized.exists(), isTrue);
  });

  testWidgets('恢复卡片区分完成、中断和发布结果待核对', (tester) async {
    Future<void> show({
      bool complete = false,
      bool allRecorded = false,
      bool? publishing,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecoveredIncomingCard(
              onViewFile: (_) => fail('缺少文件类型的旧回执不能定位文件'),
              record: RecordedIncoming(
                fingerprint,
                DateTime(2026, 12, 1),
                BatchReceipt.fromJson({
                  'id': '9' * 32,
                  'count': complete || allRecorded ? 1 : 3,
                  'complete': complete,
                  'items': [saved.toJson()],
                  'publishing': ?publishing,
                }),
                savedLocations: complete ? const {0: '原接收目录'} : const {},
              ),
            ),
          ),
        ),
      );
    }

    await show(complete: true);
    expect(find.text('已接收 1 项'), findsOneWidget);
    expect(find.text('保存位置  原接收目录'), findsOneWidget);
    expect(find.text('接收已中断'), findsNothing);
    await tester.tap(find.text('逐项结果'));
    await tester.pumpAndSettle();
    expect(find.text('报告.txt'), findsOneWidget);
    expect(find.text('打开位置'), findsNothing);
    await show(allRecorded: true);
    expect(find.text('接收已中断'), findsNothing);
    expect(find.text('任务 288'), findsNothing);
    await show(publishing: false);
    expect(find.text('保存位置  原接收目录'), findsNothing);
    expect(find.text('接收已中断'), findsOneWidget);
    expect(find.text('其余 2 项未保存'), findsOneWidget);
    await show(publishing: true);
    expect(find.text('第 2 项需核对，其余 1 项未保存'), findsOneWidget);
    await show();
    expect(find.text('其余 2 项需核对'), findsOneWidget);
  });

  testWidgets('上次接收逐项显示实际保存名、失败原因和保存状态', (tester) async {
    const firstDirectory = r'C:\接收, 文件';
    const secondDirectory = r'D:\更改后的目录';
    final opened = <ReceivedFile>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecoveredIncomingCard(
              onViewFile: opened.add,
              record: RecordedIncoming(
                fingerprint,
                DateTime(2026, 12, 1),
                BatchReceipt(
                  id: 'b' * 32,
                  itemCount: 6,
                  complete: false,
                  publishing: true,
                  items: [
                    saved,
                    const ItemReceipt(index: 1, outcome: ItemOutcome.source),
                    ItemReceipt(
                      index: 2,
                      outcome: ItemOutcome.saved,
                      savedName: '文本',
                      digest: 'e' * 64,
                    ),
                    ItemReceipt(
                      index: 3,
                      outcome: ItemOutcome.saved,
                      savedName: '下一个文件.bin',
                      digest: 'f' * 64,
                    ),
                  ],
                ),
                offers: const [
                  ItemOffer(ItemKind.file, '原报告.txt', 13),
                  ItemOffer(ItemKind.file, '读取失败.bin', 16),
                  ItemOffer(ItemKind.text, '文本', 27),
                  ItemOffer(ItemKind.file, '下一个文件.bin', 13),
                  ItemOffer(ItemKind.file, '需核对.bin', 1),
                  ItemOffer(ItemKind.file, '尚未保存.bin', 2),
                ],
                savedLocations: const {0: firstDirectory, 3: secondDirectory},
                publishingLocation: '原核对目录',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('逐项结果'));
    await tester.pumpAndSettle();
    Finder status(String name, String label) => find.descendant(
      of: find.widgetWithText(ListTile, name),
      matching: find.text(label),
    );
    expect(status('原报告.txt', '已保存 · 保存为 报告.txt'), findsOneWidget);
    expect(status('原报告.txt', '保存位置  $firstDirectory'), findsOneWidget);
    expect(status('下一个文件.bin', '保存位置  $secondDirectory'), findsOneWidget);
    expect(status('读取失败.bin', ItemOutcome.source.label), findsOneWidget);
    expect(status('文本', '已接收文本'), findsOneWidget);
    expect(status('需核对.bin', '保存结果待核对'), findsOneWidget);
    expect(status('需核对.bin', '核对位置  原核对目录'), findsOneWidget);
    expect(status('尚未保存.bin', '未保存'), findsOneWidget);
    expect(find.text('打开位置'), findsNWidgets(2));
    for (final name in ['原报告.txt', '下一个文件.bin']) {
      final action = status(name, '打开位置');
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
    }
    expect(opened.map((file) => file.name), ['报告.txt', '下一个文件.bin']);
    expect(opened.map((file) => file.source), [
      '$firstDirectory\\报告.txt',
      '$secondDirectory\\下一个文件.bin',
    ]);
  });

  testWidgets('当前接收结束后指出待核对的文件和原目录', (tester) async {
    final job = IncomingTransfer(
      peer: PeerIdentity('测试设备', fingerprint),
      id: newJobId(),
      items: const [
        ItemOffer(ItemKind.file, '需核对.bin', 13),
        ItemOffer(ItemKind.file, '未保存.bin', 16),
      ],
      destination: ReceivedFiles(
        Directory('当前接收目录'),
        (_) => 0,
        ReceivePartials(Directory('测试暂存目录')),
      ),
      cancellation: TransferCancellation(),
    )..publishingLocation = '发生中断时的目标目录';
    final app = MaterialApp(
      home: Scaffold(
        body: IncomingCard(model: _IdleTransferModel(), job: job),
      ),
    );
    await tester.pumpWidget(app);
    expect(find.text('核对位置  发生中断时的目标目录'), findsNothing);

    job.ended = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: IncomingCard(model: _IdleTransferModel(), job: job),
        ),
      ),
    );
    final item = find.widgetWithText(ListTile, '需核对.bin');
    expect(
      find.descendant(of: item, matching: find.text('保存结果待核对')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: item, matching: find.text('核对位置  发生中断时的目标目录')),
      findsOneWidget,
    );
    expect(find.text('未保存.bin'), findsNothing);
  });

  testWidgets('发送历史按原文件名显示确认、待核对和未送达项', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    Future<void> show({
      required bool pending,
      bool onlyNext = false,
      bool retried = false,
    }) async {
      final job = OutgoingTransfer.restored(
        endpoint: Endpoint(InternetAddress.loopbackIPv4, 47591),
        id: '8' * 32,
        createdAt: DateTime(2026, 12, 1),
        peer: PeerIdentity('接收设备', fingerprint),
        offers: const [
          ItemOffer(ItemKind.file, '原文件.txt', 1),
          ItemOffer(ItemKind.file, '读取失败.bin', 1),
          ItemOffer(ItemKind.file, '待查文件.bin', 1),
          ItemOffer(ItemKind.file, '后续文件.bin', 1),
        ],
        failure: '发送中断',
        needsReceipt: pending,
        onlyNextUnconfirmed: onlyNext,
        results: [
          saved,
          const ItemReceipt(index: 1, outcome: ItemOutcome.source),
        ],
      );
      if (retried) {
        job.registerRetry(
          OutgoingTransfer.restored(
            endpoint: job.endpoint,
            offers: [job.offers[1], job.offers[3]],
            id: '7' * 32,
            createdAt: job.createdAt,
            peer: job.peer,
            failure: null,
            needsReceipt: false,
            results: [],
            retrySource: (jobId: job.id, itemIndices: [1, 3]),
          ),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: OutgoingCard(model: _IdleTransferModel(), job: job),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Finder status(String name, String label) => find.descendant(
      of: find.widgetWithText(ListTile, name),
      matching: find.text(label),
    );
    await show(pending: true, onlyNext: true);
    await tester.tap(find.text('逐项结果'));
    await tester.pumpAndSettle();
    expect(status('原文件.txt', '已送达 · 保存为 报告.txt'), findsOneWidget);
    expect(status('读取失败.bin', ItemOutcome.source.label), findsOneWidget);
    expect(status('待查文件.bin', '待核对回执'), findsOneWidget);
    expect(status('后续文件.bin', '未送达'), findsOneWidget);
    expect(find.text('查询回执'), findsOneWidget);
    expect(find.text('重试未送达项'), findsNothing);

    await show(pending: true);
    expect(status('待查文件.bin', '待核对回执'), findsOneWidget);
    expect(status('后续文件.bin', '待核对回执'), findsOneWidget);

    await show(pending: false);
    expect(status('待查文件.bin', '未送达'), findsOneWidget);
    expect(status('后续文件.bin', '未送达'), findsOneWidget);
    expect(find.text('查询回执'), findsNothing);

    await show(pending: true, onlyNext: true, retried: true);
    expect(find.text('2 项已转入重试任务'), findsOneWidget);
    expect(status('原文件.txt', '已送达 · 保存为 报告.txt'), findsOneWidget);
    expect(
      status('读取失败.bin', '${ItemOutcome.source.label} · 已转入重试'),
      findsOneWidget,
    );
    expect(status('待查文件.bin', '待核对回执'), findsOneWidget);
    expect(status('后续文件.bin', '未送达 · 已转入重试'), findsOneWidget);
  });
}

class _IdleTransferModel implements TransferModel {
  OutgoingTransfer? addedJob;

  @override
  void addToDraft(OutgoingTransfer job) => addedJob = job;

  @override
  bool get querying => false;

  @override
  bool get sending => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
