import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:zero_fish_inner_transfer/app/android_receive_destination.dart';
import 'package:zero_fish_inner_transfer/app/chat_controller.dart';
import 'package:zero_fish_inner_transfer/app/chat_history.dart';
import 'package:zero_fish_inner_transfer/core/chat_message.dart';
import 'package:zero_fish_inner_transfer/core/connection.dart';
import 'package:zero_fish_inner_transfer/core/discovery.dart';
import 'package:zero_fish_inner_transfer/core/identity.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/core/nearby_verification.dart';
import 'package:zero_fish_inner_transfer/core/pairing.dart';
import 'package:zero_fish_inner_transfer/core/receipt_journal.dart';
import 'package:zero_fish_inner_transfer/core/receive_partials.dart';
import 'package:zero_fish_inner_transfer/core/received_files.dart';
import 'package:zero_fish_inner_transfer/core/resume_store.dart';
import 'package:zero_fish_inner_transfer/core/send_history.dart';
import 'package:zero_fish_inner_transfer/core/transfer_service.dart';

part 'transfer_test_support.dart';

void main() {
  late Directory sandbox;
  late _Device windows;
  late _Device phone;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('zero-transfer-test-');
    addTearDown(() => sandbox.delete(recursive: true));
    windows = _Device('开发电脑', Directory(p.join(sandbox.path, 'windows')));
    phone = _Device('测试手机', Directory(p.join(sandbox.path, 'phone')));
    await windows.start();
    addTearDown(windows.service.close);
    await phone.start();
    addTearDown(phone.service.close);
  });

  test('读取超时会关闭 TLS 链路，后续读取返回连接错误', () async {
    final raw = await Socket.connect(
      phone.endpoint.address,
      phone.endpoint.port,
    );
    final link = await connectLink(raw);
    addTearDown(link.finish);
    await expectLater(
      link.receive({'hello'}, headerTimeout: const Duration(milliseconds: 40)),
      throwsA(isA<TimeoutException>()),
    );
    expect(link.isClosed, isTrue);
    await expectLater(
      link.receive({'hello'}),
      throwsA(
        isA<TransferException>().having(
          (error) => error.message,
          'message',
          contains('超时'),
        ),
      ),
    );
  });

  test('入站回调抛出 Error 后服务仍可接收并正常关闭', () async {
    await phone.service.close();
    var calls = 0;
    final failed = Completer<void>();
    await phone.start(
      incomingRoute: (_) async {
        if (++calls == 1) {
          failed.complete();
          throw StateError('入站测试回调失败');
        }
        return (address: InternetAddress.loopbackIPv4, isCurrent: () => true);
      },
    );
    addTearDown(phone.service.close);
    final raw = await Socket.connect(
      phone.endpoint.address,
      phone.endpoint.port,
    );
    addTearDown(raw.destroy);
    await failed.future.timeout(const Duration(seconds: 2));
    final job = await windows.send(phone, [SendItem.text('下一条入站连接')]);
    expect(job.failure, isNull);
    expect(job.results.single.saved, isTrue);
    await phone.service.close();
  });

  test('接收端重启后续传仅补齐剩余字节并校验完整文件', () async {
    final checkpoints = Directory(p.join(sandbox.path, 'checkpoints'));
    await phone.service.close();
    await phone.start(resumeStore: ResumeStore(checkpoints));
    addTearDown(phone.service.close);
    final data = Uint8List.fromList(List.generate(640 * 1024, (i) => i % 251));
    final release = Completer<void>();
    var openings = 0;
    final item = SendItem(
      ItemOffer(ItemKind.file, '续传.bin', data.length, resumeKey: newJobId()),
      () async* {
        if (openings++ == 0) {
          yield Uint8List.sublistView(data, 0, 512 * 1024);
          await release.future;
        } else {
          yield data;
        }
      },
    );
    final job = OutgoingTransfer(endpoint: phone.endpoint, items: [item]);
    final sending = windows.service.send(job, update: () {});
    var offset = 0;
    try {
      final watch = Stopwatch()..start();
      while (offset < 64 * 1024 && watch.elapsed < const Duration(seconds: 8)) {
        if (await checkpoints.exists()) {
          final files = await checkpoints
              .list()
              .where((f) => f is File)
              .toList();
          if (files.isNotEmpty) offset = await (files.single as File).length();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(offset, greaterThanOrEqualTo(64 * 1024));
    } finally {
      job.cancellation.cancel();
      release.complete();
      await sending;
    }
    expect(job.canContinue, isTrue);

    await phone.service.close();
    final checkpoint = await checkpoints.list().single as File;
    final stored = await checkpoint.length();
    expect(stored, inInclusiveRange(offset, 512 * 1024));
    await phone.start(resumeStore: ResumeStore(checkpoints));
    addTearDown(phone.service.close);
    await windows.service.query(job, phone.endpoint);
    final retry = job.prepareRetry(phone.endpoint)!;
    await windows.service.send(retry, update: () {});

    expect(retry.failure, isNull);
    expect(retry.resumedBytes, stored);
    expect(retry.results.single.digest, sha256.convert(data).toString());
    final saved = await phone.destination.directory.list().single as File;
    expect(await saved.readAsBytes(), data);
    expect(await checkpoints.list().isEmpty, isTrue);
  });

  test('带有续传标识的文件可以发送给旧接收端', () async {
    const bytes = [2, 4, 6, 8];
    final job = await windows.send(phone, [
      SendItem(
        ItemOffer(ItemKind.file, '旧端.bin', bytes.length, resumeKey: newJobId()),
        () => Stream.value(bytes),
      ),
    ]);
    expect(job.failure, isNull);
    expect(job.resumeNegotiated, isFalse);
    expect(job.results.single.saved, isTrue);
  });

  test('续传前缀不匹配会记录明确结果，再次发送可从零开始', () async {
    final directory = Directory(p.join(sandbox.path, 'checkpoints'));
    final store = ResumeStore(directory);
    await phone.service.close();
    await phone.start(resumeStore: store);
    addTearDown(phone.service.close);

    final item = SendItem(
      ItemOffer(ItemKind.file, '前缀.bin', 3, resumeKey: newJobId()),
      () => Stream.value([1, 2, 3]),
    );
    final staged = await store.open(
      windows.identity.key.fingerprint,
      item.offer,
      phone.destination,
      () => false,
    );
    await staged.write(Uint8List.fromList([8, 9]));
    await staged.preserve();

    final mismatch = await windows.send(phone, [item]);
    expect(mismatch.failure, isNull);
    expect(mismatch.results.single.outcome, ItemOutcome.resume);
    expect(phone.incoming?.received.single.receipt.outcome, ItemOutcome.resume);
    expect(await directory.list().isEmpty, isTrue);
    final retried = await windows.send(phone, [item]);
    expect(retried.results.single.saved, isTrue);
    expect(retried.resumedBytes, 0);
    expect(
      await File(
        p.join(phone.destination.directory.path, '前缀.bin'),
      ).readAsBytes(),
      [1, 2, 3],
    );
  });

  test('续传逐项回执超时后断开连接并结束接收等待', () async {
    await phone.service.close();
    final release = Completer<void>();
    final finishing = Completer<void>();
    final ended = Completer<void>();
    final discarded = Completer<void>();
    final destination = _StageHooksDestination(
      phone.destination,
      beforeFinish: () {
        finishing.complete();
        return release.future;
      },
      onDiscard: discarded.complete,
    );
    await phone.start(
      receiveDestination: destination,
      resumeStore: ResumeStore(Directory(p.join(sandbox.path, 'checkpoints'))),
    );
    addTearDown(phone.service.close);
    phone.onUpdate = (job) {
      if (job.ended && !ended.isCompleted) ended.complete();
    };
    final item = SendItem(
      ItemOffer(ItemKind.file, '延迟回执.bin', 3, resumeKey: newJobId()),
      () => Stream.value([1, 2, 3]),
    );
    final sending = runZoned(
      () => windows.send(phone, [item]),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration == const Duration(seconds: 60)
                  ? const Duration(milliseconds: 500)
                  : duration,
              callback,
            ),
      ),
    );
    try {
      await finishing.future.timeout(const Duration(seconds: 3));
      final job = await sending.timeout(const Duration(seconds: 3));
      expect(job.resumeNegotiated, isTrue);
      expect(job.failure, '等待接收回执超时，保存结果待核对');
      expect(job.needsReceipt, isTrue);
      await ended.future.timeout(const Duration(seconds: 3));
      expect(phone.incoming?.failure, '连接中断');
    } finally {
      release.complete();
      if (finishing.isCompleted) {
        await discarded.future.timeout(const Duration(seconds: 3));
      }
    }
  });

  test('首次发现核验设备资料，独立配对后发送草稿', () async {
    final contacts = <Endpoint>[];
    final target = _Device('应用内手机名', Directory(p.join(sandbox.path, 'new')));
    await target.start(
      deviceDescription: const DeviceDescription('Android', '手机型号'),
      onContact: (_, endpoint) => contacts.add(endpoint),
    );
    addTearDown(target.service.close);
    final source = windows.service;
    final id = target.service.discoveryId;

    final peer = await source.identifyNearby(
      target.endpoint,
      id,
      TransferCancellation(),
    );
    expect(peer?.name, '应用内手机名');
    expect(peer?.device?.deviceName, '手机型号');
    expect(peer?.fingerprint, target.identity.key.fingerprint);
    expect(windows.trusted, isEmpty);
    expect(target.trusted, isEmpty);
    expect(
      await source.identifyNearby(
        target.endpoint,
        newJobId(),
        TransferCancellation(),
      ),
      isNull,
    );
    await expectLater(
      source.pairAt(
        target.endpoint,
        TransferCancellation(),
        expectedDiscoveryId: id,
        expectedFingerprint: phone.identity.key.fingerprint,
      ),
      throwsA(isA<PeerIdentityChanged>()),
    );
    expect(target.codes, isEmpty);
    await source.pairAt(
      target.endpoint,
      TransferCancellation(),
      expectedDiscoveryId: id,
      expectedFingerprint: peer!.fingerprint,
    );
    expect(windows.codes.single, target.codes.single);
    expect(contacts, [windows.endpoint]);
    expect(target.approvals, 0);
    final sent = await windows.send(target, [SendItem.text('先配对再发送')]);
    expect(sent.failure, isNull);
    expect(target.incoming?.received.single.text, '先配对再发送');
    expect(target.codes, hasLength(1));
    await target.service.close();
    await target.start();
    addTearDown(target.service.close);
    expect(target.service.discoveryId, isNot(id));
    final reconnected = await source.pairAt(
      target.endpoint,
      TransferCancellation(),
      expectedDiscoveryId: target.service.discoveryId,
    );
    expect(reconnected.fingerprint, peer.fingerprint);
    expect(windows.codes, hasLength(1));
    expect(target.codes, hasLength(1));
  });

  test('聊天写入占满名额时仍可核验和传输，完成后名额恢复', () async {
    final target = _Device(
      '聊天设备',
      Directory(p.join(sandbox.path, 'chat-slots')),
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    var count = 0;
    await target.start(
      deviceDescription: const DeviceDescription('Android', '手机'),
      onChat: (_, _) async {
        if (++count == 2) entered.complete();
        await release.future;
      },
    );
    addTearDown(target.service.close);
    await windows.service.pairAt(target.endpoint, TransferCancellation());
    final id = target.identity.key.fingerprint;
    Future<void> chat() => windows.service.sendChat(
      target.endpoint,
      id,
      ChatMessage(newJobId(), '聊天'),
      TransferCancellation(),
    );
    final writing = Future.wait([chat(), chat()]);
    try {
      await entered.future.timeout(const Duration(seconds: 5));
      await expectLater(
        chat(),
        throwsA(
          isA<TransferException>().having(
            (e) => e.message,
            'message',
            '对方正在处理其他传输',
          ),
        ),
      );
      final peer = await windows.service.identifyNearby(
        target.endpoint,
        target.service.discoveryId,
        TransferCancellation(),
      );
      expect(peer?.fingerprint, id);
      expect(
        (await windows.send(target, [SendItem.text('文件通道')])).failure,
        isNull,
      );
    } finally {
      release.complete();
      await writing;
    }
    await chat();
    expect(count, 3);
  });

  test('群发分别处理登记和结果写入失败，保留实际送达状态', () async {
    final first = 'a' * 64;
    final other = 'b' * 64;
    final delivered = <String>[];
    final target = _Device(
      '聊天设备',
      Directory(p.join(sandbox.path, 'chat-result')),
    );
    await target.start(
      onChat: (_, message) async => delivered.add(message.text),
    );
    addTearDown(target.service.close);
    await windows.service.pairAt(target.endpoint, TransferCancellation());
    final id = target.identity.key.fingerprint;
    final history = _SelectiveChatHistory(
      File(p.join(sandbox.path, 'history.json')),
      (entry) {
        if (entry.peer == first || entry.delivered) {
          throw const FileSystemException('测试写入失败');
        }
      },
    );
    final lookedUp = <String>[];
    final controller = ChatController(
      history: history,
      service: windows.service,
      endpointFor: (peer) {
        lookedUp.add(peer);
        return peer == id ? target.endpoint : null;
      },
      update: () {},
    );
    final results = await controller.send({first, id, other}, '一次群发');
    expect(lookedUp, [id, other]);
    expect(delivered, ['一次群发']);
    expect(results.map((r) => r.delivered), [false, true, false]);
    expect(results[0].failure, contains('未发送'));
    expect(results[1].failure, contains('已送达，但无法更新'));
    expect(results[2].failure, contains('离线'));
    expect(history.forPeer(first), isEmpty);
    expect(history.forPeer(id).single.delivered, isFalse);
    await expectLater(
      controller.send({first}, '保留草稿'),
      throwsA(isA<TransferException>()),
    );
    expect(lookedUp, [id, other]);
  });

  test('群发逐一确认，重新配对后重试并从本机恢复聊天', () async {
    final sentHistory = ChatHistory(
      File(p.join(sandbox.path, 'sent-chat.json')),
    );
    final receivedHistory = ChatHistory(
      File(p.join(sandbox.path, 'incoming-chat.json')),
    );
    final target = _Device('聊天设备', Directory(p.join(sandbox.path, 'chat')));
    late final ChatController incomingChat;
    await target.start(
      onChat: (peer, message) => incomingChat.receive(peer, message),
    );
    addTearDown(target.service.close);
    final targetId = target.identity.key.fingerprint;
    final delayed = _Device(
      '稍后上线的设备',
      Directory(p.join(sandbox.path, 'later')),
    );
    final offlineId = delayed.identity.key.fingerprint;
    final endpoints = {targetId: target.endpoint};
    incomingChat = ChatController(
      history: receivedHistory,
      service: target.service,
      endpointFor: (_) => windows.endpoint,
      update: () {},
    );
    final outgoingChat = ChatController(
      history: sentHistory,
      service: windows.service,
      endpointFor: (peer) => endpoints[peer],
      update: () {},
    );
    await expectLater(
      outgoingChat.send({}, '文字'),
      throwsA(isA<TransferException>()),
    );
    await expectLater(
      windows.service.sendChat(
        target.endpoint,
        targetId,
        ChatMessage(newJobId(), '未配对'),
        TransferCancellation(),
      ),
      throwsA(isA<TransferException>()),
    );
    expect(receivedHistory.forPeer(windows.identity.key.fingerprint), isEmpty);
    await windows.service.pairAt(target.endpoint, TransferCancellation());
    final results = await outgoingChat.send({
      targetId,
      offlineId,
    }, '你好\nZero Fish');
    expect(results.map((entry) => entry.delivered), [true, false]);
    expect(results.last.failure, contains('设备离线'));
    expect(incomingChat.unread[windows.identity.key.fingerprint], 1);
    await windows.service.sendChat(
      target.endpoint,
      targetId,
      results.first.message,
      TransferCancellation(),
    );
    final incoming = ChatHistory(receivedHistory.file);
    await incoming.load();
    expect(
      incoming.forPeer(windows.identity.key.fingerprint).single.message.text,
      '你好\nZero Fish',
    );

    // The same message can be retried once the failed recipient is available.
    endpoints[offlineId] = target.endpoint;
    final retry = await outgoingChat.retry(results.last);
    expect(retry.single.failure, contains('密钥已变化'));
    final later = <ChatMessage>[];
    await delayed.start(onChat: (_, message) async => later.add(message));
    addTearDown(delayed.service.close);
    await windows.service.pairAt(delayed.endpoint, TransferCancellation());
    endpoints[offlineId] = delayed.endpoint;
    final delivered = await outgoingChat.retry(retry.single);
    expect(delivered.single.delivered, isTrue);
    expect(later.single.id, results.first.message.id);
    final restored = ChatHistory(sentHistory.file);
    await restored.load();
    expect(restored.forPeer(targetId).single.delivered, isTrue);
    expect(restored.forPeer(offlineId).single.delivered, isTrue);
    expect(
      restored.forPeer(offlineId).single.message.id,
      results.first.message.id,
    );
  });

  test('TLS 配对、批次确认、重名保存与 Unicode 原样回传', () async {
    final payload = Uint8List.fromList(
      List.generate(1024 * 1024 + 3, (index) => index % 251),
    );
    final send = await windows.send(phone, [
      _file('测试构建.apk', payload),
      _file('空.txt', const []),
    ]);
    expect(send.failure, isNull);
    expect(send.results.map((item) => item.savedName), ['测试构建.apk', '空.txt']);
    expect(windows.codes.single, phone.codes.single);
    expect(windows.codes.single, matches(r'^(?:[A-F0-9]{4} ){4}[A-F0-9]{4}$'));
    expect(phone.approvals, 1);
    final received = File(p.join(phone.destination.directory.path, '测试构建.apk'));
    expect(
      sha256.convert(await received.readAsBytes()),
      sha256.convert(payload),
    );
    expect(
      await File(p.join(phone.destination.directory.path, '空.txt')).length(),
      0,
    );
    final savedLocation = await phone.destination.directory
        .resolveSymbolicLinks();
    final recorded = (await phone.journal.recoverLatest())!;
    expect(recorded.savedLocations, {0: savedLocation, 1: savedLocation});

    phone.auto.add(windows.identity.key.fingerprint);
    final second = await windows.send(phone, [
      _file('测试构建.apk', [39, 84]),
    ]);
    expect(second.failure, isNull);
    expect(second.results.single.savedName, '测试构建 (2).apk');
    expect(phone.approvals, 1);
    expect(phone.codes, hasLength(1));
    expect(
      sha256.convert(await received.readAsBytes()),
      sha256.convert(payload),
    );

    const text = '校验通过 ✅\r\n第二行  \n  link https://example.test/日志  ';
    final reverse = await phone.send(windows, [SendItem.text(text)]);
    expect(reverse.failure, isNull);
    expect(windows.incoming!.received.single.text, text);
    expect(windows.approvals, 1);
    final recovered = (await windows.journal.recoverLatest())!;
    expect(recovered.receipt.id, reverse.id);
    expect(recovered.savedLocations, isEmpty);
    expect(recovered.offers.single.toJson(), reverse.offers.single.toJson());
    final record = File(
      p.join(
        windows.journal.directory.path,
        '${phone.identity.key.fingerprint}-${reverse.id}.json',
      ),
    );
    expect(await record.readAsString(), isNot(contains('第二行')));
  });

  test('同名发布保留达到传输上限的 Unicode 文件名和扩展名', () async {
    final stem = '构' * 72;
    final name = '$stem.apk';
    expect(utf8.encode(name).length, 220);
    await phone.destination.prepare();
    final folder = phone.destination.directory.path;
    final original = await File(p.join(folder, name)).writeAsBytes([17]);
    final occupied = await Directory(p.join(folder, '$stem (2).apk')).create();
    final batch = await windows.send(phone, [
      _file(name, [23]),
      _file(name, [31, 41]),
    ]);

    expect(batch.failure, isNull);
    expect(batch.results.map((item) => item.savedName), [
      '$stem (3).apk',
      '$stem (4).apk',
    ]);
    for (final receipt in batch.results) {
      final bytes = await File(
        p.join(folder, receipt.savedName!),
      ).readAsBytes();
      expect(receipt.digest, sha256.convert(bytes).toString());
    }
    expect(await original.readAsBytes(), [17]);
    expect(await occupied.exists(), isTrue);
    expect(await phone.destination.partials.directory.list().isEmpty, isTrue);
  });

  test('保存结果可按任务查询，重发同一标识不会重复写入', () async {
    final job = await windows.send(phone, [
      _file('log.txt', [1, 2, 3]),
    ]);
    expect(job.results.single.saved, true);
    job.results.clear();
    job.needsReceipt = true;
    await windows.service.query(job, phone.endpoint);
    expect(job.needsReceipt, false);
    expect(job.results.single.savedName, 'log.txt');
    final repeated = await windows.send(phone, job.items, id: job.id);
    expect(repeated.results.single.savedName, 'log.txt');
    expect(phone.approvals, 1);
    expect(await phone.destination.directory.list().length, 1);
  });

  test('无法读取旧回执时明确反馈，拒绝同标识申请并保留已保存文件', () async {
    const name = '已保存的文件.bin';
    const bytes = [11, 29];
    final first = await windows.send(phone, [_file(name, bytes)]);
    final restored = OutgoingTransfer.restored(
      endpoint: first.endpoint,
      offers: first.offers,
      id: first.id,
      createdAt: first.createdAt,
      peer: first.peer,
      failure: null,
      needsReceipt: true,
      results: const [],
    );
    final fingerprint = windows.identity.key.fingerprint;
    final record = File(
      p.join(phone.journal.directory.path, '$fingerprint-${first.id}.json'),
    );
    final valid = await record.readAsBytes();
    const error = '对方无法读取接收回执，请在接收设备核对';
    var opened = 0;
    final replayItem = SendItem(const ItemOffer(ItemKind.file, name, 2), () {
      opened++;
      return Stream.value(bytes);
    });

    Future<void> checkUnreadable() async {
      await expectLater(
        windows.service.query(restored, phone.endpoint),
        throwsA(
          isA<TransferException>().having(
            (failure) => failure.message,
            'message',
            error,
          ),
        ),
      );
      expect(restored.needsReceipt, isTrue);
      expect(restored.results, isEmpty);
      final replay = await windows.send(phone, [replayItem], id: first.id);
      expect(replay.failure, error);
      expect(opened, 0);
      expect(phone.approvals, 1);
      expect(await phone.destination.directory.list().length, 1);
    }

    await record.writeAsString('{');
    await checkUnreadable();
    expect(await record.readAsString(), '{');
    final damaged = await record.rename('${record.path}.damaged');
    final otherId = jsonObject(jsonDecode(utf8.decode(valid)))
      ..['id'] = newJobId();
    await record.writeAsString(jsonEncode(otherId));
    await checkUnreadable();
    expect(jsonObject(jsonDecode(await record.readAsString())), otherId);
    await record.rename('${record.path}.wrong-id');
    final obstruction = await Directory(record.path).create();
    await checkUnreadable();
    expect(await obstruction.exists(), isTrue);
    await obstruction.rename('${record.path}.obstruction');
    await record.writeAsString('${' ' * (256 * 1024)}${utf8.decode(valid)}');
    await checkUnreadable();
    expect(await record.length(), greaterThan(256 * 1024));
    await record.writeAsBytes(valid);
    expect(await damaged.readAsString(), '{');

    await windows.service.query(restored, phone.endpoint);
    expect(restored.needsReceipt, isFalse);
    expect(restored.results.single.digest, first.results.single.digest);
    final replay = await windows.send(phone, [replayItem], id: first.id);
    expect(replay.results.single.digest, first.results.single.digest);
    expect(opened, 0);
    expect(phone.approvals, 1);
    expect(
      await File(p.join(phone.destination.directory.path, name)).readAsBytes(),
      bytes,
    );
    expect(await phone.destination.directory.list().length, 1);
  });

  test('重试任务接管条目，旧任务无法再次发送同一份内容', () async {
    var readable = false;
    final missing = SendItem(
      const ItemOffer(ItemKind.file, '可重试.bin', 1),
      () => readable
          ? Stream.value([23])
          : Stream.error(const FileSystemException('fixture: unavailable')),
    );
    final initial = await windows.send(phone, [
      _file('已送达.bin', [42]),
      missing,
    ]);
    expect(initial.results.map((receipt) => receipt.outcome), [
      ItemOutcome.saved,
      ItemOutcome.source,
    ]);

    final firstRetry = initial.prepareRetry(phone.endpoint)!;
    expect(firstRetry.items, [missing]);
    expect(firstRetry.expectedFingerprint, phone.identity.key.fingerprint);
    expect(initial.retriedCount, 0);
    initial.registerRetry(firstRetry);
    expect(initial.retriedCount, 1);
    expect(initial.prepareRetry(phone.endpoint), isNull);
    expect(firstRetry.prepareRetry(phone.endpoint), isNull);

    phone.acceptOffer = false;
    await windows.service.send(firstRetry, update: () {});
    expect(firstRetry.failure, contains('拒绝'));
    expect(firstRetry.retryableItems, [missing]);

    phone.acceptOffer = true;
    readable = true;
    final nextRetry = firstRetry.prepareRetry(phone.endpoint)!;
    firstRetry.registerRetry(nextRetry);
    await windows.service.send(nextRetry, update: () {});
    expect(nextRetry.results.single.savedName, '可重试.bin');
    expect(nextRetry.retryableItems, isEmpty);
    expect(firstRetry.prepareRetry(phone.endpoint), isNull);
    await windows.service.query(initial, phone.endpoint);
    expect(initial.prepareRetry(phone.endpoint), isNull);

    final history = SendHistory(
      Directory(p.join(sandbox.path, 'retry-history')),
    );
    for (final job in [initial, firstRetry, nextRetry]) {
      await history.save(job);
    }
    await windows.service.query(
      nextRetry,
      phone.endpoint,
      record: history.save,
    );
    final restored = {
      for (final job in (await history.load()).jobs) job.id: job,
    };
    expect(restored[initial.id]!.retriedCount, 1);
    expect(restored[initial.id]!.wasRetried(0), isFalse);
    expect(restored[initial.id]!.wasRetried(1), isTrue);
    expect(restored[firstRetry.id]!.retriedCount, 1);
    expect(restored[firstRetry.id]!.wasRetried(0), isTrue);
    expect(restored[nextRetry.id]!.retriedCount, 0);
    expect(restored[nextRetry.id]!.results.single.saved, isTrue);

    final retryRecord = File(
      p.join(history.directory.path, '${firstRetry.id}.json'),
    );
    final invalid = jsonObject(jsonDecode(await retryRecord.readAsString()));
    invalid['retryOf'] = {
      'id': initial.id,
      'indices': [0],
    };
    await retryRecord.writeAsString(jsonEncode(invalid));
    final reread = await history.load();
    expect(reread.unreadable, 0);
    expect(
      reread.jobs.singleWhere((job) => job.id == initial.id).retriedCount,
      0,
    );
    expect(
      reread.jobs.singleWhere((job) => job.id == firstRetry.id).retriedCount,
      1,
    );

    final directory = phone.destination.directory;
    expect(await File(p.join(directory.path, '可重试.bin')).readAsBytes(), [23]);
    expect(await File(p.join(directory.path, '已送达.bin')).readAsBytes(), [42]);
    expect(await directory.list().length, 2);
  });

  test('入站连接使用解析的本地地址，只在通过身份核验后报告设备', () async {
    await phone.service.close();
    final reported = <(String, InternetAddress)>[];
    final hotspotAddress = InternetAddress('192.168.43.1');
    InternetAddress? resolved = hotspotAddress;
    var generation = 0;
    Completer<void>? captured;
    await phone.start(
      bindAddress: InternetAddress.anyIPv4,
      incomingRoute: (socket) async {
        expect(socket.address, InternetAddress.anyIPv4);
        final started = generation;
        captured?.complete();
        return (address: resolved, isCurrent: () => started == generation);
      },
      onAuthenticated: (peer, address) =>
          reported.add((peer.fingerprint, address)),
    );
    addTearDown(phone.service.close);

    phone.acceptPair = false;
    final declined = await windows.send(phone, [SendItem.text('取消配对')]);
    expect(declined.failure, isNotNull);
    expect(reported, isEmpty);

    phone.acceptPair = true;
    final arrived = await windows.send(phone, [SendItem.text('使用指定地址')]);
    expect(arrived.results.single.saved, true);
    final fingerprint = windows.identity.key.fingerprint;
    expect(reported, [(fingerprint, hotspotAddress)]);

    resolved = null;
    final fallback = await windows.send(phone, [SendItem.text('地址未知时仍可收件')]);
    expect(fallback.results.single.saved, true);
    expect(reported.last, (fingerprint, InternetAddress.anyIPv4));

    resolved = hotspotAddress;
    captured = Completer<void>();
    final raw = await Socket.connect(
      phone.endpoint.address,
      phone.endpoint.port,
    );
    try {
      await captured.future.timeout(const Duration(seconds: 5));
      generation++;
      final link = await connectLink(raw);
      try {
        await windows.service.pairing.connect(link, SessionIntent.query);
        await link.send('query', {'id': arrived.id});
        final reply = await link.receive({'receipt'});
        final receipt = BatchReceipt.fromJson(reply['receipt']);
        expect(receipt.id, arrived.id);
        expect(receipt.items.single.saved, isTrue);
      } finally {
        await link.finish();
      }
    } finally {
      raw.destroy();
    }
    expect(reported, [
      (fingerprint, hotspotAddress),
      (fingerprint, InternetAddress.anyIPv4),
    ]);
  });

  test('自动核验要求双向配对、可接收和当前发现标识，不触发新申请', () async {
    final id = phone.service.discoveryId;
    Future<PeerIdentity?> verify([String? advertisedId]) =>
        windows.service.verifyNearby(
          phone.endpoint,
          advertisedId ?? id,
          TransferCancellation(),
        );

    expect(await verify(), isNull);
    expect(windows.codes, isEmpty);
    expect(phone.codes, isEmpty);

    final job = await windows.send(phone, [SendItem.text('核验测试')]);
    expect(job.results.single.saved, true);
    final identity = await verify();
    expect(identity?.fingerprint, phone.identity.key.fingerprint);
    expect(identity?.name, phone.name);
    expect(await verify(newJobId()), isNull);

    final pending = OutgoingTransfer(
      endpoint: phone.endpoint,
      items: [SendItem.text('并发核验')],
    );
    final approved = Completer<void>();
    final release = Completer<void>();
    final sending = windows.service.send(
      pending,
      update: () {},
      beforePayload: () {
        approved.complete();
        return release.future;
      },
    );
    try {
      await approved.future.timeout(const Duration(seconds: 5));
      expect((await verify())?.fingerprint, identity?.fingerprint);
    } finally {
      release.complete();
      await sending;
    }
    expect(pending.results.single.saved, true);

    phone.receiveEnabled = false;
    expect(await verify(), isNull);
    await windows.service.query(job, phone.endpoint);
    expect(job.results.single.saved, true);
    phone.receiveEnabled = true;
    phone.trusted.clear();
    expect(await verify(), isNull);
    expect(windows.codes, hasLength(1));
    expect(phone.codes, hasLength(1));
    expect(phone.approvals, 2);
    expect(phone.incoming?.id, pending.id);
  });

  test('附近发送在接收进程重启后先核对所选标识，再交付内容', () async {
    final first = await windows.send(phone, [SendItem.text('已有双端配对')]);
    expect(first.results.single.saved, isTrue);
    final oldEndpoint = phone.endpoint;
    final oldId = phone.service.discoveryId;
    final fingerprint = phone.identity.key.fingerprint;
    await phone.service.close();
    await phone.start(port: oldEndpoint.port);
    addTearDown(phone.service.close);
    expect(phone.endpoint, oldEndpoint);
    final newId = phone.service.discoveryId;
    expect(newId, isNot(oldId));

    Future<OutgoingTransfer> submit(String id, {String? expectedKey}) async {
      final job = OutgoingTransfer(
        endpoint: phone.endpoint,
        items: [SendItem.text('选中的附近设备')],
        expectedFingerprint: expectedKey,
        expectedDiscoveryId: id,
      );
      await windows.service.send(job, update: () {});
      return job;
    }

    final stale = await submit(oldId, expectedKey: fingerprint);
    expect(stale.nearbySelectionChanged, isTrue);
    expect(stale.peer, isNull);
    expect(stale.results, isEmpty);
    expect(stale.canReselectDestination, isTrue);
    expect(stale.prepareRetry(oldEndpoint), isNull);
    expect(
      await phone.journal.find(windows.identity.key.fingerprint, stale.id),
      isNull,
    );
    expect(phone.approvals, 1);
    expect(phone.codes, hasLength(1));

    expect(
      (await submit(newId, expectedKey: fingerprint)).results.single.saved,
      isTrue,
    );
    expect(phone.codes, hasLength(1));
    expect((await submit(newId)).results.single.saved, isTrue);
    expect(windows.codes, phone.codes);
    expect(phone.codes, hasLength(2));
  });

  test('发现核验绑定当前公告，网络清空后忽略迟到的结果', () async {
    final sameEndpoint = phone.endpoint;
    final trusted = NearbyDevice(
      newJobId(),
      phone.name,
      sameEndpoint,
      Duration.zero,
    );
    final other = NearbyDevice(
      newJobId(),
      '新设备',
      windows.endpoint,
      Duration.zero,
    );
    final identity = PeerIdentity(phone.name, phone.identity.key.fingerprint);
    final replies = <Completer<PeerIdentity?>>[];
    final requests = <String>[];
    final cancellations = <TransferCancellation>[];
    var updates = 0;
    final verification = NearbyVerification(
      probe: (_, id, cancellation) {
        requests.add(id);
        cancellations.add(cancellation);
        final reply = Completer<PeerIdentity?>();
        replies.add(reply);
        return reply.future;
      },
      update: () => updates++,
    );
    void refresh(List<NearbyDevice> devices) =>
        verification.refresh(devices, enabled: true, pairedNames: {phone.name});

    refresh([other, trusted]);
    refresh([other, trusted]);
    expect(requests, [trusted.id]);
    replies.single.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(trusted), same(identity));
    final restarted = NearbyDevice(
      newJobId(),
      phone.name,
      sameEndpoint,
      Duration.zero,
    );
    refresh([other, restarted]);
    expect(verification.peer(restarted), isNull);
    expect(verification.peer(trusted), isNull);

    verification.reset();
    refresh([restarted]);
    verification.reset();
    expect(cancellations.last.cancelled, true);
    replies.last.complete(identity);
    await Future<void>.delayed(Duration.zero);
    expect(verification.peer(restarted), isNull);
    expect(updates, 1);
  });

  test('已核验附近设备的首选地址无法连接时，备用地址只交付一次', () async {
    expect(
      (await windows.send(phone, [
        SendItem.text('先完成配对'),
      ])).results.single.saved,
      isTrue,
    );
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final first = Endpoint(InternetAddress.loopbackIPv4, reservation.port);
    await reservation.close();
    const body = '从同一设备的备用地址交付';
    final job = OutgoingTransfer(
      endpoint: first,
      items: [SendItem.text(body)],
      expectedFingerprint: phone.identity.key.fingerprint,
      expectedDiscoveryId: phone.service.discoveryId,
    );
    final phases = <String>[];
    await windows.service.send(
      job,
      update: () => phases.add(job.phase),
      availableAlternates: () => [phone.endpoint, phone.endpoint],
    );
    expect(job.failure, isNull);
    expect(job.endpoint, phone.endpoint);
    expect(phases.where((phase) => phase == '正在尝试备用地址'), hasLength(1));
    expect(phone.approvals, 2);
    expect(phone.codes, hasLength(1));
    expect(phone.incoming!.received.single.text, body);
    expect(
      job.results.single.digest,
      sha256.convert(utf8.encode(body)).toString(),
    );
  });

  test('附近发送跳过过期备用地址，身份核对失败时停止', () async {
    expect(
      (await windows.send(phone, [
        SendItem.text('先完成配对'),
      ])).results.single.saved,
      isTrue,
    );
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final absent = Endpoint(InternetAddress.loopbackIPv4, reservation.port);
    await reservation.close();
    OutgoingTransfer offer(Endpoint endpoint, {String? id}) => OutgoingTransfer(
      endpoint: endpoint,
      items: [SendItem.text('等待安全选路')],
      expectedFingerprint: phone.identity.key.fingerprint,
      expectedDiscoveryId: id,
    );
    final id = phone.service.discoveryId;

    var availabilityChecks = 0;
    final expired = offer(absent, id: id);
    await windows.service.send(
      expired,
      update: () {},
      availableAlternates: () =>
          ++availabilityChecks == 1 ? [phone.endpoint] : [],
    );
    expect(availabilityChecks, 2);
    expect(expired.endpoint, absent);
    expect(expired.failure, isNotNull);
    expect(expired.results, isEmpty);

    final changed = offer(windows.endpoint, id: id);
    availabilityChecks = 0;
    await windows.service.send(
      changed,
      update: () {},
      availableAlternates: () {
        availabilityChecks++;
        return [phone.endpoint];
      },
    );
    expect(availabilityChecks, 1);
    expect(changed.peerIdentityChanged, isTrue);
    expect(changed.results, isEmpty);

    final manual = offer(absent);
    await windows.service.send(
      manual,
      update: () {},
      availableAlternates: () => throw StateError('手动发送不应查找备用地址'),
    );
    expect(manual.failure, isNotNull);
    expect(manual.results, isEmpty);
    expect(phone.approvals, 1);
  });

  test('发送端重启后按原设备身份查询回执并更新历史', () async {
    const text = '重启后不应从历史读取这段正文';
    final history = SendHistory(Directory(p.join(sandbox.path, 'sent')));
    final job = OutgoingTransfer(
      endpoint: phone.endpoint,
      items: [
        _file('报告.txt', [42]),
        SendItem.text(text),
      ],
    );
    await history.save(job);
    final initial = (await history.load()).jobs.single;
    expect(initial.needsReceipt, false);
    expect(initial.failure, contains('传输内容前中断'));
    await windows.service.send(
      job,
      update: () {},
      beforePayload: () => history.save(job, payloadStarted: true),
    );
    expect(job.results.every((item) => item.saved), true);
    expect(job.results, hasLength(2));

    // An older sender could continue after an unsuccessful checkpoint.
    final record = File(p.join(history.directory.path, '${job.id}.json'));
    final legacy = jsonObject(jsonDecode(await record.readAsString()));
    expect(legacy['onlyNextUnconfirmed'], true);
    legacy.remove('checkpointRequired');
    await record.writeAsString(jsonEncode(legacy));
    final restarted = SendHistory(history.directory);
    final restored = (await restarted.load()).jobs.single;
    expect(restored.id, job.id);
    expect(restored.ended, true);
    expect(restored.needsReceipt, true);
    expect(restored.onlyNextUnconfirmed, false);
    expect(restored.items, isEmpty);
    expect(restored.offers.map((item) => item.name), ['报告.txt', '文本']);
    expect(await record.readAsString(), isNot(contains(text)));
    await expectLater(
      windows.service.query(restored, windows.endpoint),
      throwsA(isA<TransferException>()),
    );
    expect(restored.needsReceipt, true);
    await windows.service.query(restored, phone.endpoint);
    await restarted.save(restored);
    final completed = (await history.load()).jobs.single;
    expect(completed.needsReceipt, false);
    expect(completed.failure, isNull);
    expect(completed.results.map((item) => item.savedName), ['报告.txt', '文本']);
    expect(await phone.destination.directory.list().length, 1);

    final expired = jsonObject(jsonDecode(await record.readAsString()));
    expired['createdAt'] = DateTime.now()
        .subtract(const Duration(days: 8))
        .toIso8601String();
    await record.writeAsString(jsonEncode(expired));
    final corrupt = File(p.join(history.directory.path, '${newJobId()}.json'));
    await corrupt.writeAsString('{');
    final partial = File(
      p.join(history.directory.path, '.zero-${newJobId()}.part'),
    );
    await partial.create();
    final cleaned = await history.load();
    expect(cleaned.jobs, isEmpty);
    expect(cleaned.unreadable, 1);
    expect(await record.exists(), false);
    expect(await partial.exists(), false);
    expect(await corrupt.exists(), true);
  });

  test('传输期间可查询旧回执，正在接收的任务仍需等待', () async {
    final earlier = await windows.send(phone, [
      _file('先前文件.bin', [41, 59]),
    ]);
    expect(earlier.results.single.saved, isTrue);
    final started = Completer<void>();
    final release = Completer<void>();
    final active = OutgoingTransfer(
      endpoint: phone.endpoint,
      items: [
        SendItem(const ItemOffer(ItemKind.file, '在途文件.bin', 1), () async* {
          started.complete();
          await release.future;
          yield [67];
        }),
      ],
    );
    OutgoingTransfer pendingReceipt(OutgoingTransfer job) =>
        OutgoingTransfer.restored(
          endpoint: job.endpoint,
          offers: job.offers,
          id: job.id,
          createdAt: job.createdAt,
          peer: job.peer,
          failure: null,
          needsReceipt: true,
          results: const [],
        );

    final sending = windows.service.send(active, update: () {});
    try {
      await started.future.timeout(const Duration(seconds: 3));
      final old = pendingReceipt(earlier);
      await windows.service
          .query(old, phone.endpoint)
          .timeout(const Duration(seconds: 2));
      expect(old.needsReceipt, isFalse);
      expect(old.results.single.digest, earlier.results.single.digest);

      final pending = pendingReceipt(active);
      await expectLater(
        windows.service.query(pending, phone.endpoint),
        throwsA(
          isA<TransferException>().having(
            (error) => error.message,
            'message',
            '对方正在处理其他传输',
          ),
        ),
      );
      expect(pending.needsReceipt, isTrue);
      expect(pending.results, isEmpty);
      expect(active.ended, isFalse);

      phone.trusted.remove(windows.identity.key.fingerprint);
      await expectLater(
        windows.service.query(old, phone.endpoint),
        throwsA(
          isA<TransferException>().having(
            (error) => error.message,
            'message',
            '对方未通过配对确认',
          ),
        ),
      );
      phone.trusted.add(windows.identity.key.fingerprint);

      release.complete();
      await sending;
      await windows.service.query(pending, phone.endpoint);
      expect(pending.results.single.digest, active.results.single.digest);
      expect(pending.needsReceipt, isFalse);
      expect(phone.approvals, 2);
      expect(await phone.destination.directory.list().length, 2);
    } finally {
      if (!release.isCompleted) release.complete();
      await sending;
    }
  });

  test('旧回执列齐全部结果时，查询和发送历史都结束待确认状态', () async {
    final completed = await windows.send(phone, [
      _file('已保存.bin', [27, 42]),
      SendItem(const ItemOffer(ItemKind.file, '不可读.bin', 1), () {
        throw const FileSystemException('测试来源不可读');
      }),
    ]);
    final outcomes = [ItemOutcome.saved, ItemOutcome.source];
    expect(completed.results.map((item) => item.outcome), outcomes);
    await phone.journal.save(
      windows.identity.key.fingerprint,
      BatchReceipt(
        id: completed.id,
        itemCount: completed.offers.length,
        complete: false,
        items: completed.results,
      ),
      offers: completed.offers,
    );
    final pending = OutgoingTransfer.restored(
      endpoint: completed.endpoint,
      offers: completed.offers,
      id: completed.id,
      createdAt: completed.createdAt,
      peer: completed.peer,
      failure: null,
      needsReceipt: true,
      results: completed.results.take(1).toList(),
    );
    final history = SendHistory(Directory(p.join(sandbox.path, 'legacy-sent')));
    await windows.service.query(pending, phone.endpoint, record: history.save);
    expect(pending.needsReceipt, isFalse);
    expect(pending.failure, isNull);
    expect(pending.results.map((item) => item.outcome), outcomes);
    final savedQuery = await history.load();
    expect(savedQuery.unreadable, 0);
    expect(savedQuery.jobs.single.needsReceipt, isFalse);
    expect(
      savedQuery.jobs.single.results.map((item) => item.outcome),
      outcomes,
    );

    final legacy = OutgoingTransfer.restored(
      endpoint: completed.endpoint,
      offers: completed.offers,
      id: completed.id,
      createdAt: completed.createdAt,
      peer: completed.peer,
      failure: '对端保留了已确认的条目，其余条目需核对',
      needsReceipt: true,
      results: completed.results,
      onlyNextUnconfirmed: true,
    );
    await history.save(legacy);
    final recovered = await history.load();
    expect(recovered.unreadable, 0);
    expect(recovered.jobs.single.needsReceipt, isFalse);
    expect(recovered.jobs.single.failure, isNull);
    expect(recovered.jobs.single.onlyNextUnconfirmed, isFalse);
    expect(recovered.jobs.single.results.map((item) => item.outcome), outcomes);
    expect(
      await File(
        p.join(phone.destination.directory.path, '已保存.bin'),
      ).readAsBytes(),
      [27, 42],
    );
  });

  test('回执读取期间拦截同一任务的申请，回复前复查配对', () async {
    final earlier = await windows.send(phone, [
      _file('旧文件.bin', [17]),
    ]);
    final journal = _PauseReceiptRead(phone.journal.directory, earlier.id);
    final restored = OutgoingTransfer.restored(
      endpoint: earlier.endpoint,
      offers: earlier.offers,
      id: earlier.id,
      createdAt: earlier.createdAt,
      peer: earlier.peer,
      failure: null,
      needsReceipt: true,
      results: const [],
    );
    await phone.service.close();
    await phone.start(receiptJournal: journal);
    addTearDown(phone.service.close);

    final query = expectLater(
      windows.service.query(restored, phone.endpoint),
      throwsA(
        isA<TransferException>().having(
          (error) => error.message,
          'message',
          '对方未通过配对确认',
        ),
      ),
    );
    try {
      await journal.started.future.timeout(const Duration(seconds: 3));
      final replay = await windows.send(phone, earlier.items, id: earlier.id);
      expect(replay.failure, '对方正在处理其他传输');
      final other = await windows.send(phone, [
        _file('新文件.bin', [19]),
      ]);
      expect(other.results.single.saved, isTrue);
      expect(phone.approvals, 2);
    } finally {
      phone.trusted.remove(windows.identity.key.fingerprint);
      journal.resume.complete();
      await query;
      phone.trusted.add(windows.identity.key.fingerprint);
    }
    expect(restored.needsReceipt, isTrue);
    expect(restored.results, isEmpty);
    await windows.service.query(restored, phone.endpoint);
    expect(restored.results.single.digest, earlier.results.single.digest);
    expect(await phone.destination.directory.list().length, 2);
  });

  test('拒绝、密钥变化和撤销配对都不会接收正文', () async {
    phone.acceptOffer = false;
    final file = _file('拒绝.bin', [1, 2, 3]);
    final rejected = await windows.send(phone, [file]);
    expect(rejected.failure, contains('拒绝'));
    expect(rejected.results, isEmpty);
    expect(await phone.destination.directory.list().isEmpty, true);

    final mismatch = await windows.send(phone, [
      file,
    ], expectedFingerprint: '0' * 64);
    expect(mismatch.failure, contains('密钥已变化'));
    expect(phone.approvals, 1);

    phone.trusted.clear();
    phone.acceptPair = false;
    phone.acceptOffer = true;
    final revoked = await windows.send(phone, [file]);
    expect(revoked.failure, contains('配对'));
    expect(phone.approvals, 1);
    expect(await phone.destination.directory.list().isEmpty, true);
  });

  for (final change in ['关闭接收', '解除配对', '关闭自动接收']) {
    test('记录初始回执期间$change，尚未批准的批次不会获得授权', () async {
      await phone.service.close();
      final journal = _PauseInitialReceipt(phone.journal.directory);
      await phone.start(receiptJournal: journal);
      addTearDown(phone.service.close);
      final sender = windows.identity.key.fingerprint;
      phone.trusted.add(sender);
      phone.auto.add(sender);
      windows.trusted.add(phone.identity.key.fingerprint);

      var sourceOpened = false;
      final sending = windows.send(phone, [
        SendItem(const ItemOffer(ItemKind.file, '待批准.bin', 1), () {
          sourceOpened = true;
          return Stream.value([17]);
        }),
      ]);
      try {
        await journal.saved.future.timeout(const Duration(seconds: 5));
        switch (change) {
          case '关闭接收':
            phone.receiveEnabled = false;
          case '解除配对':
            phone.trusted.remove(sender);
          case '关闭自动接收':
            phone.auto.remove(sender);
        }
      } finally {
        journal.resume.complete();
      }

      final job = await sending;
      expect(job.failure, contains('拒绝'));
      expect(job.results, isEmpty);
      expect(sourceOpened, isFalse);
      expect(phone.approvals, 0);
      expect(await phone.destination.directory.list().isEmpty, isTrue);
    });
  }

  for (final cancelBySender in [true, false]) {
    final side = cancelBySender ? '发送端断开' : '接收端取消';
    test('初始回执写入期间$side，释放收件通道并保护旧任务回执', () async {
      await phone.service.close();
      final journal = _PauseInitialReceipt(phone.journal.directory);
      await phone.start(receiptJournal: journal);
      addTearDown(phone.service.close);
      final sender = windows.identity.key.fingerprint;
      phone.trusted.add(sender);
      windows.trusted.add(phone.identity.key.fingerprint);
      if (cancelBySender) phone.auto.add(sender);

      var sourceOpened = false;
      final job = OutgoingTransfer(
        endpoint: phone.endpoint,
        items: [
          SendItem(const ItemOffer(ItemKind.file, '尚未批准.bin', 1), () {
            sourceOpened = true;
            return Stream.value([17]);
          }),
        ],
      );
      final ended = Completer<void>();
      phone.onUpdate = (incoming) {
        if (incoming.id == job.id && incoming.ended && !ended.isCompleted) {
          ended.complete();
        }
      };
      final sending = windows.service.send(job, update: () {});
      late final OutgoingTransfer next;
      try {
        await journal.saved.future.timeout(const Duration(seconds: 5));
        if (cancelBySender) {
          job.cancellation.cancel();
        } else {
          phone.incoming!.cancellation.cancel();
        }
        await sending.timeout(const Duration(seconds: 5));
        await ended.future.timeout(const Duration(seconds: 3));
        expect(job.failure, cancelBySender ? '已取消传输' : '对方取消了传输');
        expect(sourceOpened, isFalse);

        await expectLater(
          windows.service.query(job, phone.endpoint),
          throwsA(
            isA<TransferException>().having(
              (error) => error.message,
              'message',
              contains('正在处理其他传输'),
            ),
          ),
        );
        final repeated = await windows.send(phone, job.items, id: job.id);
        expect(repeated.failure, contains('正在处理其他传输'));
        next = await windows.send(phone, [SendItem.text('后续任务仍可接收')]);
        expect(next.results.single.saved, isTrue);
      } finally {
        journal.resume.complete();
        await sending;
      }

      await windows.service.query(job, phone.endpoint);
      expect(job.results, isEmpty);
      expect(job.needsReceipt, isFalse);
      expect(job.retryableItems, job.items);
      expect(sourceOpened, isFalse);
      expect(await phone.destination.directory.list().isEmpty, isTrue);
      expect((await journal.recoverLatest())?.receipt.id, next.id);
    });
  }

  for (final disconnect in ['本机取消', '对端断开', '对端暂停接收']) {
    test('对端已确认后$disconnect，立即退出且不保存配对', () async {
      final raw = await Socket.connect(
        phone.endpoint.address,
        phone.endpoint.port,
      );
      final socket = await SecureSocket.secure(
        raw,
        context: tlsContext(),
        supportedProtocols: [transferAlpn],
        onBadCertificate: (cert) =>
            DeviceKey.fromCertificate(cert.pem).fingerprint ==
            phone.identity.key.fingerprint,
      );
      final link = _ObservedPairingLink(socket);
      addTearDown(link.finish);
      var dismissed = false;
      final decision = UserDecision(dismiss: () => dismissed = true);
      final pairing = PairingProtocol(
        identity: windows.identity,
        name: () => windows.name,
        isPaired: windows.trusted.contains,
        remember: (peer) async => windows.trusted.add(peer.fingerprint),
        ask: (_, _) => decision,
      );
      final attempt = expectLater(
        pairing.connect(link, SessionIntent.offer),
        throwsA(isA<TransferException>()),
      );
      try {
        await link.peerConfirmed.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(Duration.zero);
        switch (disconnect) {
          case '本机取消':
            link.abort();
          case '对端断开':
            await phone.service.close();
          case '对端暂停接收':
            phone.service.cancelIncomingChecks();
        }
        await attempt.timeout(const Duration(seconds: 3));
        expect(dismissed, true);
        decision.resolve(true);
        expect(windows.trusted, isEmpty);
        expect(phone.trusted, isEmpty);
        expect(phone.approvals, 0);
      } finally {
        decision.resolve(false);
        await attempt;
      }
    });
  }

  test('接收端写配对记录失败时，发送端可重新配对且不保留旧信任', () async {
    final peerSaving = Completer<void>();
    final releasePeer = Completer<void>();
    final localSaving = Completer<void>();
    phone.beforeRemember = () async {
      peerSaving.complete();
      await releasePeer.future;
      throw const FileSystemException('测试安全存储不可写');
    };
    windows.beforeRemember = () async => localSaving.complete();
    var sourceOpens = 0;
    final file = SendItem(const ItemOffer(ItemKind.file, '配对核对.bin', 1), () {
      sourceOpens++;
      return Stream.value([42]);
    });
    final sending = windows.send(phone, [file]);
    late final OutgoingTransfer stopped;
    try {
      await peerSaving.future.timeout(const Duration(seconds: 5));
      await Future.any([
        localSaving.future,
        Future<void>.delayed(const Duration(milliseconds: 500)),
      ]);
    } finally {
      releasePeer.complete();
      stopped = await sending.timeout(const Duration(seconds: 5));
      windows.beforeRemember = null;
      phone.beforeRemember = null;
    }
    expect(stopped.failure, isNotNull);
    expect(stopped.results, isEmpty);
    expect(sourceOpens, 0);
    expect(windows.trusted, isEmpty);
    expect(phone.trusted, isEmpty);
    expect(phone.approvals, 0);

    final retried = await windows.send(phone, [file]);
    expect(retried.results.single.saved, isTrue);
    expect(sourceOpens, 1);
    expect(windows.codes, hasLength(2));
    expect(phone.codes, windows.codes);
    expect(windows.trusted, {phone.identity.key.fingerprint});
    expect(phone.trusted, {windows.identity.key.fingerprint});
    expect(
      await File(
        p.join(phone.destination.directory.path, file.offer.name),
      ).readAsBytes(),
      [42],
    );
  });

  for (final savingPeerTrust in [false, true]) {
    final stage = savingPeerTrust ? '等待对端就绪' : '等待对端确认';
    test('重新配对$stage 时撤销信任，旧连接不能发送', () async {
      final fingerprint = phone.identity.key.fingerprint;
      windows.trusted.add(fingerprint);
      final reached = Completer<void>();
      final locallyApproved = Completer<void>();
      final release = Completer<void>();
      final decision = Completer<UserDecision>();
      windows.onPair = (pending) {
        pending.resolve(true);
        locallyApproved.complete();
      };
      if (savingPeerTrust) {
        phone.afterRemember = () {
          reached.complete();
          return release.future;
        };
      } else {
        phone.onPair = (pending) {
          decision.complete(pending);
          reached.complete();
        };
      }
      var sourceOpened = false;
      final file = SendItem(const ItemOffer(ItemKind.file, '重新配对.bin', 1), () {
        sourceOpened = true;
        return Stream.value([42]);
      });
      final sending = windows.send(phone, [file]);
      final removed = Completer<void>();
      final pairing = windows.service.pairing;
      Future<void>? revoking;
      try {
        await Future.wait([
          reached.future,
          locallyApproved.future,
        ]).timeout(const Duration(seconds: 5));
        revoking = pairing.revoke(fingerprint, () async {
          await removed.future;
          windows.trusted.remove(fingerprint);
        });
        expect(pairing.isPaired(fingerprint), false);
        final stopped = await sending.timeout(const Duration(seconds: 5));
        expect(stopped.failure, isNotNull);
        expect(stopped.results, isEmpty);
        expect(sourceOpened, false);
        expect(phone.approvals, 0);
        expect(
          await File(
            p.join(phone.destination.directory.path, file.offer.name),
          ).exists(),
          false,
        );
      } finally {
        removed.complete();
        if (decision.isCompleted) (await decision.future).resolve(true);
        release.complete();
        await revoking;
        await sending;
      }

      expect(windows.trusted, isEmpty);
      windows.onPair = null;
      phone.onPair = null;
      phone.afterRemember = null;
      final delivered = await windows.send(phone, [file]);
      expect(delivered.failure, isNull);
      expect(delivered.results.single.saved, true);
      expect(windows.codes.length, 2);
    });
  }

  test('单项读取失败后继续下一项，清理临时文件并拒绝非法路径', () async {
    final failing = SendItem(
      const ItemOffer(ItemKind.file, '缺失.bin', 2),
      () => Stream.error(const FileSystemException('fixture')),
    );
    final job = await windows.send(phone, [
      failing,
      _file('保留.bin', [42]),
    ]);
    expect(job.failure, isNull);
    expect(job.results.map((item) => item.outcome), [
      ItemOutcome.source,
      ItemOutcome.saved,
    ]);
    expect(
      await phone.destination.directory
          .list()
          .map((entry) => p.basename(entry.path))
          .toList(),
      ['保留.bin'],
    );
    for (final name in [
      '../leak',
      r'folder\file',
      'CON.txt',
      'report.txt:extra',
      'file.',
    ]) {
      expect(
        () => ItemOffer.fromJson({'kind': 'file', 'name': name, 'size': 0}),
        throwsFormatException,
      );
    }
  });

  test('来源停滞后回执标记单项读取失败，同批后续文件仍保存', () async {
    await phone.service.close();
    final releaseSource = Completer<void>();
    final sourceClosed = Completer<void>();
    const prefixSize = 8 * blockSize;
    final stalled = SendItem(
      const ItemOffer(ItemKind.file, '读取停滞.bin', prefixSize + 1),
      () async* {
        try {
          yield Uint8List(prefixSize);
          await Future<void>.delayed(const Duration(milliseconds: 300));
          yield const <int>[];
          await releaseSource.future;
          yield [17];
        } finally {
          sourceClosed.complete();
        }
      },
    );
    final next = _file('后续文件.bin', [42]);
    try {
      await runZoned(
        () async {
          await phone.start();
          addTearDown(phone.service.close);
          final job = await windows.send(phone, [stalled, next]);
          expect(job.failure, isNull);
          expect(job.results.map((item) => item.outcome), [
            ItemOutcome.source,
            ItemOutcome.saved,
          ]);
          expect(job.retryableItems, [stalled]);
          expect(sourceClosed.isCompleted, isFalse);
          final saved =
              (await phone.destination.directory.list().single) as File;
          expect(p.basename(saved.path), '后续文件.bin');
          expect(await saved.readAsBytes(), [42]);
          expect(
            await phone.destination.partials.directory.list().isEmpty,
            true,
          );
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            // Shorten the real TCP/source timers while retaining their ordering.
            final scaled =
                duration >= const Duration(seconds: 20) &&
                duration <= idleTimeout;
            return parent.createTimer(
              zone,
              scaled ? duration ~/ 20 : duration,
              callback,
            );
          },
        ),
      );
    } finally {
      releaseSource.complete();
      await sourceClosed.future.timeout(const Duration(seconds: 5));
    }
  });

  test('接收端刷盘超过网络空闲时限后仍能回复回执并接收下一项', () async {
    await phone.service.close();
    final destination = _StageHooksDestination(
      phone.destination,
      beforeFinish: () =>
          Future<void>.delayed(const Duration(milliseconds: 1750)),
    );
    await runZoned(
      () async {
        await phone.start(receiveDestination: destination);
        addTearDown(phone.service.close);
        final job = OutgoingTransfer(
          endpoint: phone.endpoint,
          items: [
            _file('慢速保存.bin', [1, 2, 3]),
            _file('后续文件.bin', [42]),
          ],
        );
        final stages = <(String, int, int)>{};
        final awaiting = <(int, double, int)>{};
        await windows.service.send(
          job,
          update: () {
            final progress = job.progress;
            if (job.ended || progress == null) return;
            stages.add((job.phase, progress.itemNumber, job.results.length));
            if (job.phase == '等待接收回执') {
              awaiting.add((
                progress.bytes,
                progress.bytesPerSecond,
                job.results.length,
              ));
            }
          },
        );
        expect(job.failure, isNull);
        expect(job.needsReceipt, isFalse);
        expect(
          stages,
          containsAllInOrder([
            ('正在发送', 1, 0),
            ('等待接收回执', 1, 0),
            ('正在发送', 2, 1),
            ('等待接收回执', 2, 1),
          ]),
        );
        expect(awaiting, {(3, 0.0, 0), (4, 0.0, 1)});
        expect(job.results.map((item) => item.outcome), [
          ItemOutcome.saved,
          ItemOutcome.saved,
        ]);
        final directory = destination.directory.path;
        expect(await File(p.join(directory, '慢速保存.bin')).readAsBytes(), [
          1,
          2,
          3,
        ]);
        expect(await File(p.join(directory, '后续文件.bin')).readAsBytes(), [42]);
        expect(await destination.partials.directory.list().isEmpty, isTrue);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          // Keep the storage delay between the scaled network and receipt limits.
          return parent.createTimer(
            zone,
            duration >= idleTimeout ? duration ~/ 20 : duration,
            callback,
          );
        },
      ),
    );
  });

  test('预检区分空间不足与目录不可访问，发送方不读取正文', () async {
    await phone.service.close();
    FileSystemException? probeError;
    final destination = ReceivedFiles(phone.destination.directory, (_) {
      if (probeError case final error?) throw error;
      return 3;
    }, phone.destination.partials);
    await phone.start(receiveDestination: destination);
    addTearDown(phone.service.close);
    var opened = 0;
    final file = SendItem(const ItemOffer(ItemKind.file, '四字节.bin', 4), () {
      opened++;
      return Stream.value([0, 1, 2, 3]);
    });
    final diskFull = FileSystemException(
      'fixture: disk full',
      destination.directory.path,
      OSError('disk full', Platform.isWindows ? 112 : 28),
    );
    const inaccessible = FileSystemException('fixture: directory inaccessible');
    for (final (error, senderMessage, receiverMessage) in [
      (null, '空间不足', '空间不足'),
      (diskFull, '空间不足', '空间不足'),
      (inaccessible, '无法写入接收位置', '无法访问接收目录'),
    ]) {
      probeError = error;
      final rejected = await windows.send(phone, [file]);
      expect(rejected.failure, contains(senderMessage));
      expect(phone.incoming?.failure, contains(receiverMessage));
      expect(rejected.results, isEmpty);
      expect(
        await phone.journal.find(windows.identity.key.fingerprint, rejected.id),
        isNull,
      );
    }
    expect(phone.approvals, 0);
    expect(opened, 0);
    expect(await destination.directory.list().isEmpty, true);
  });

  test('目录失效时预检拒绝空文件，纯文本仍可接收', () async {
    final directory = phone.destination.directory;
    await directory.parent.create(recursive: true);
    final obstruction = await File(directory.path).writeAsString('保留原文件');
    var opened = 0;
    final empty = SendItem(const ItemOffer(ItemKind.file, '空文件.txt', 0), () {
      opened++;
      return const Stream.empty();
    });

    final blocked = await windows.send(phone, [empty]);
    expect(blocked.failure, contains('无法写入接收位置'));
    expect(blocked.results, isEmpty);
    expect(phone.incoming?.failure, '无法访问接收目录');
    expect(phone.approvals, 0);
    expect(opened, 0);
    expect(await obstruction.readAsString(), '保留原文件');
    expect(
      await phone.journal.find(windows.identity.key.fingerprint, blocked.id),
      isNull,
    );

    const body = '目录失效时仍可接收文本 ✅\n 第二行 ';
    final text = await windows.send(phone, [SendItem.text(body)]);
    expect(text.failure, isNull);
    expect(
      text.results.single.digest,
      sha256.convert(utf8.encode(body)).toString(),
    );
    expect(phone.incoming?.received.single.text, body);
    expect(phone.approvals, 1);

    await obstruction.delete();
    final restored = await windows.send(phone, [empty]);
    expect(restored.failure, isNull);
    expect(restored.results.single.saved, isTrue);
    expect(phone.approvals, 2);
    expect(opened, 1);
    final saved = (await directory.list().single) as File;
    expect(p.basename(saved.path), '空文件.txt');
    expect(await saved.length(), 0);
    expect(await phone.destination.partials.directory.list().isEmpty, true);
  });

  test('写入时空间耗尽，立即清理暂存并保留前后条目的回执', () async {
    await phone.service.close();
    final destination = _DiskFullDestination(phone.destination);
    await phone.start(receiveDestination: destination);
    addTearDown(phone.service.close);

    const firstPart = 8 * blockSize;
    final continueSending = Completer<void>();
    final interrupted = SendItem(
      const ItemOffer(ItemKind.file, '空间耗尽.bin', firstPart + 1),
      () async* {
        yield Uint8List(firstPart);
        await continueSending.future;
        yield [17];
      },
    );
    final job = OutgoingTransfer(
      endpoint: phone.endpoint,
      items: [
        _file('先保存.bin', [1]),
        interrupted,
        _file('继续保存.bin', [3]),
      ],
    );
    final sending = windows.service.send(job, update: () {});
    try {
      final partial = await destination.writeFailed.future.timeout(
        const Duration(seconds: 5),
      );
      await destination.discarded.future.timeout(const Duration(seconds: 3));
      expect(await partial.exists(), false);
      expect(await destination.partials.directory.list().isEmpty, true);
      expect(job.results.single.savedName, '先保存.bin');
    } finally {
      continueSending.complete();
      await sending;
    }

    expect(job.failure, isNull);
    expect(job.results.map((item) => item.outcome), [
      ItemOutcome.saved,
      ItemOutcome.diskFull,
      ItemOutcome.saved,
    ]);
    expect(job.retryableItems, [interrupted]);
    expect(
      await File(p.join(destination.directory.path, '先保存.bin')).readAsBytes(),
      [1],
    );
    expect(
      await File(p.join(destination.directory.path, '继续保存.bin')).readAsBytes(),
      [3],
    );
    expect(await destination.directory.list().length, 2);
    await windows.service.query(job, phone.endpoint);
    expect(job.results[1].outcome, ItemOutcome.diskFull);
  });

  for (final (phase, cancelByPeer) in [
    ('创建暂存', false),
    ('创建暂存', true),
    ('写入', false),
    ('刷盘', true),
    ('清理暂存', true),
  ]) {
    final actor = cancelByPeer ? '发送方' : '接收方';
    test('$phase挂起时，$actor取消后释放收件通道并安全清理暂存', () async {
      await phone.service.close();
      final started = Completer<void>();
      final release = Completer<void>();
      final discarded = Completer<void>();
      final ended = Completer<void>();
      Future<void> stall() {
        started.complete();
        return release.future;
      }

      final original = _StageHooksDestination(
        phone.destination,
        afterStage: phase == '创建暂存' ? stall : null,
        beforeWrite: phase == '写入' ? stall : null,
        beforeFinish: phase == '刷盘' ? stall : null,
        beforeDiscard: phase == '清理暂存' ? stall : null,
        onDiscard: discarded.complete,
      );
      final alternate = ReceivedFiles(
        Directory(p.join(sandbox.path, 'receive-after-cancel')),
        (_) => maxBatchBytes,
        phone.destination.partials,
      );
      ReceivedFiles selected = original;
      await phone.start(currentReceiveDestination: () => selected);
      addTearDown(phone.service.close);
      phone.onUpdate = (job) {
        if (job.ended && !ended.isCompleted) ended.complete();
      };
      final file = _file('待重试.bin', [4, 27]);
      final source = switch (phase) {
        '创建暂存' when cancelByPeer => SendItem(file.offer, () async* {
          // The receiver can observe the end of the socket before a body.
          await release.future;
          yield [4, 27];
        }),
        '清理暂存' => SendItem(
          file.offer,
          () =>
              Stream.error(const FileSystemException('fixture: source error')),
        ),
        _ => file,
      };
      final cancelled = OutgoingTransfer(
        endpoint: phone.endpoint,
        items: [source],
      );
      final sending = windows.service.send(cancelled, update: () {});
      try {
        await started.future.timeout(const Duration(seconds: 5));
        if (cancelByPeer) {
          cancelled.cancellation.cancel();
        } else {
          phone.incoming!.cancellation.cancel();
        }
        await sending.timeout(const Duration(seconds: 5));
        expect(cancelled.failure, cancelByPeer ? '已取消传输' : '对方取消了传输');
        await ended.future.timeout(const Duration(seconds: 2));
        expect(discarded.isCompleted, isFalse);
        expect(phone.incoming!.failure, cancelByPeer ? '连接中断' : '本机已取消传输');
        await windows.service.query(cancelled, phone.endpoint);
        expect(cancelled.needsReceipt, isFalse);
        expect(cancelled.retryableItems, [source]);

        final blocked = await windows.send(phone, [file]);
        expect(blocked.failure, contains('对方接收目录仍在检查'));
        final text = await windows.send(phone, [SendItem.text('仍可接收文本')]);
        expect(text.results.single.saved, isTrue);

        if (phase != '写入') {
          selected = alternate;
          final delivered = await windows.send(phone, [file]);
          expect(delivered.failure, isNull);
          expect(delivered.results.single.saved, isTrue);
          expect(discarded.isCompleted, isFalse);
          expect(
            await File(
              p.join(alternate.directory.path, file.offer.name),
            ).readAsBytes(),
            [4, 27],
          );
          selected = ReceivedFiles(
            Directory(p.join(original.directory.path, '.')),
            original.availableBytes,
            original.partials,
          );
          final returned = await windows.send(phone, [file]);
          expect(returned.failure, contains('对方接收目录仍在检查'));
        }

        final current = phone.incoming;
        release.complete();
        await discarded.future.timeout(const Duration(seconds: 5));
        expect(phone.incoming, same(current));
        expect(await original.directory.list().isEmpty, isTrue);
        expect(await original.partials.directory.list().isEmpty, isTrue);
        final delivered = await windows.send(phone, [file]);
        expect(delivered.results.single.saved, isTrue);
      } finally {
        if (!release.isCompleted) release.complete();
        await sending;
        if (started.isCompleted) {
          await discarded.future.timeout(const Duration(seconds: 5));
        }
      }
    });
  }

  test('接收方取消时将挂起的暂存清理留在后台并保留完成项', () async {
    await phone.service.close();
    final cleanupStarted = Completer<void>();
    final releaseCleanup = Completer<void>();
    final discarded = Completer<void>();
    await phone.start(
      receiveDestination: _StageHooksDestination(
        phone.destination,
        hookStage: 2,
        beforeDiscard: () {
          cleanupStarted.complete();
          return releaseCleanup.future;
        },
        onDiscard: discarded.complete,
      ),
    );
    addTearDown(phone.service.close);
    const block = 64 * 1024;
    final receiverEnded = Completer<void>();
    phone.onUpdate = (job) {
      final progress = job.progress;
      if (job.ended) {
        receiverEnded.complete();
      } else if (progress?.itemNumber == 2 && progress!.bytes > 1) {
        job.cancellation.cancel();
      }
    };
    final interrupted = SendItem(
      const ItemOffer(ItemKind.file, '中断.bin', block * 4),
      () async* {
        for (var i = 0; i < 4; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 230));
          yield Uint8List(block);
        }
      },
    );
    final sending = windows.send(phone, [
      _file('完成.bin', [1]),
      interrupted,
    ]);
    try {
      await cleanupStarted.future.timeout(const Duration(seconds: 5));
      final job = await sending.timeout(const Duration(seconds: 5));
      expect(job.needsReceipt, true);
      expect(job.retryableItems, isEmpty);
      expect(job.results.single.savedName, '完成.bin');
      expect(job.failure, matches('取消|中断'));
      await receiverEnded.future.timeout(const Duration(seconds: 2));
      expect(phone.incoming!.failure, contains('取消'));
      expect(discarded.isCompleted, false);
      await windows.service.query(job, phone.endpoint);
      expect(job.needsReceipt, false);
      expect(job.results.single.saved, true);
      expect(job.retryableItems.single.offer.name, '中断.bin');
    } finally {
      releaseCleanup.complete();
      await sending;
      if (cleanupStarted.isCompleted) {
        await discarded.future.timeout(const Duration(seconds: 5));
      }
    }
    expect(
      await phone.destination.directory
          .list()
          .map((file) => p.basename(file.path))
          .toList(),
      ['完成.bin'],
    );
  });

  for (final remote in [false, true]) {
    final side = remote ? '接收方' : '发送方';
    test('$side取消时发送端立即结束等待中的文件读取', () async {
      await phone.service.close();
      final stageCreated = Completer<void>();
      final discarded = Completer<void>();
      final destination = _StageHooksDestination(
        phone.destination,
        hookStage: 2,
        afterStage: () async => stageCreated.complete(),
        onDiscard: discarded.complete,
      );
      await phone.start(receiveDestination: destination);
      addTearDown(phone.service.close);
      final reading = Completer<void>();
      final releaseRead = Completer<void>();
      final sourceClosed = Completer<void>();
      final receiverEnded = Completer<void>();
      phone.onUpdate = (job) {
        if (job.ended) receiverEnded.complete();
      };
      final stalled = SendItem(
        const ItemOffer(ItemKind.file, '等待来源.bin', 1),
        () async* {
          try {
            reading.complete();
            await releaseRead.future;
            yield [2];
          } finally {
            sourceClosed.complete();
          }
        },
      );
      final later = _file('未发送.bin', [3]);
      final job = OutgoingTransfer(
        endpoint: phone.endpoint,
        items: [
          _file('已保存.bin', [1]),
          stalled,
          later,
        ],
      );
      final sending = windows.service.send(job, update: () {});
      try {
        await Future.wait([
          reading.future,
          stageCreated.future,
        ]).timeout(const Duration(seconds: 5));
        (remote ? phone.incoming!.cancellation : job.cancellation).cancel();
        await sending.timeout(const Duration(seconds: 5));
        expect(job.ended, true);
        expect(job.failure, remote ? '对方取消了传输' : '已取消传输');
        expect(job.results.single.savedName, '已保存.bin');
        expect(sourceClosed.isCompleted, false);
      } finally {
        releaseRead.complete();
        await sending;
      }
      await sourceClosed.future.timeout(const Duration(seconds: 5));
      await receiverEnded.future.timeout(const Duration(seconds: 5));
      await discarded.future.timeout(const Duration(seconds: 5));
      expect(
        await phone.destination.directory
            .list()
            .map((file) => p.basename(file.path))
            .toList(),
        ['已保存.bin'],
      );
      expect(await phone.destination.partials.directory.list().isEmpty, true);

      phone.onUpdate = null;
      await phone.service.close();
      await phone.start();
      addTearDown(phone.service.close);
      await windows.service.query(job, phone.endpoint);
      expect(job.needsReceipt, false);
      expect(job.retryableItems, [stalled, later]);
    });
  }

  test('接收方在目录预检期间取消，不再创建接收申请', () async {
    await phone.service.close();
    final ended = Completer<void>();
    final destination = _GatedPreflight(phone.destination);
    await phone.start(receiveDestination: destination);
    addTearDown(phone.service.close);
    phone.onUpdate = (job) {
      if (job.ended) ended.complete();
    };
    var opened = 0;
    final sending = windows.send(phone, [
      SendItem(const ItemOffer(ItemKind.file, '取消.bin', 1), () {
        opened++;
        return Stream.value([1]);
      }),
    ]);
    try {
      await destination.started.future.timeout(const Duration(seconds: 5));
      final incoming = phone.incoming!;
      incoming.cancellation.cancel();
      final job = await sending.timeout(const Duration(seconds: 5));
      expect(job.failure, contains('对方取消了传输'));
      expect(job.results, isEmpty);
      await ended.future.timeout(const Duration(milliseconds: 750));
      expect(incoming.failure, '本机已取消传输');
      expect(phone.approvals, 0);
      expect(opened, 0);
      expect(
        await phone.journal.find(windows.identity.key.fingerprint, incoming.id),
        isNull,
      );
      expect(destination.finished.isCompleted, isFalse);
    } finally {
      destination.release.complete();
      await sending;
      await destination.finished.future;
    }
    expect(await destination.directory.list().isEmpty, true);
    expect(await destination.partials.directory.list().isEmpty, true);
  });

  test('目录预检超时后可收纯文本并在首次检查仍挂起时重试文件', () async {
    await phone.service.close();
    final destination = _GatedPreflight(phone.destination);
    await runZoned(
      () async {
        await phone.start(receiveDestination: destination);
        addTearDown(phone.service.close);
        var opened = 0;
        final file = SendItem(const ItemOffer(ItemKind.file, '恢复.bin', 1), () {
          opened++;
          return Stream.value([41]);
        });
        try {
          final timedOut = await windows
              .send(phone, [file])
              .timeout(const Duration(seconds: 4));
          expect(timedOut.failure, contains('对方接收目录检查超时'));
          expect(phone.incoming?.failure, contains('接收目录检查超时'));
          expect(phone.approvals, 0);
          expect(opened, 0);
          const text = '目录检查仍在等待时可以接收文本';
          final sent = await windows.send(phone, [SendItem.text(text)]);
          expect(sent.failure, isNull);
          expect(sent.results.single.saved, isTrue);
          expect(phone.incoming?.received.single.text, text);
          final recovered = await windows.send(phone, [file]);
          expect(recovered.failure, isNull);
          expect(recovered.results.single.saved, isTrue);
          expect(opened, 1);
          expect(destination.finished.isCompleted, isFalse);
        } finally {
          destination.release.complete();
          await destination.finished.future;
        }

        expect(
          await File(
            p.join(destination.directory.path, '恢复.bin'),
          ).readAsBytes(),
          [41],
        );
        expect(await destination.partials.directory.list().isEmpty, isTrue);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration == const Duration(seconds: 15)
                  ? duration ~/ 50
                  : duration,
              callback,
            ),
      ),
    );
  });

  test('目录最多两次预检在途，旧预检结束后释放对应名额', () async {
    await phone.service.close();
    final old = _GatedPreflight(phone.destination);
    final next = _GatedPreflight(
      ReceivedFiles(
        Directory(p.join(old.directory.path, '.')),
        (_) => maxBatchBytes,
        phone.destination.partials,
      ),
    );
    for (final gate in [old, next]) {
      addTearDown(() async {
        if (!gate.release.isCompleted) gate.release.complete();
        if (gate.started.isCompleted) await gate.finished.future;
      });
    }
    ReceivedFiles selected = old;
    final item = _file('切换后保存.bin', [7, 11]);
    await runZoned(
      () async {
        await phone.start(currentReceiveDestination: () => selected);
        addTearDown(phone.service.close);
        final first = await windows.send(phone, [item]);
        expect(first.failure, contains('对方接收目录检查超时'));
        expect(old.finished.isCompleted, isFalse);

        selected = next;
        final second = await windows.send(phone, [item]);
        expect(second.failure, contains('对方接收目录检查超时'));
        expect(next.started.isCompleted, isTrue);

        final returned = await windows.send(phone, [item]);
        expect(returned.failure, contains('对方接收目录仍在检查'));

        old.release.complete();
        await old.finished.future;
        expect(next.finished.isCompleted, isFalse);

        final recovered = await windows.send(phone, [item]);
        expect(recovered.failure, isNull);
        expect(recovered.results.single.saved, isTrue);
        expect(
          await File(
            p.join(next.directory.path, item.offer.name),
          ).readAsBytes(),
          [7, 11],
        );
        expect(next.finished.isCompleted, isFalse);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration == const Duration(seconds: 15)
                  ? duration ~/ 50
                  : duration,
              callback,
            ),
      ),
    );
  });

  test('文件目录预检耗时计入发送端等待，接收方仍可在确认时限内批准', () async {
    await phone.service.close();
    final destination = ReceivedFiles(phone.destination.directory, (_) async {
      await Future<void>.delayed(const Duration(seconds: 12));
      return maxBatchBytes;
    }, phone.destination.partials);
    phone.onOffer = (decision) => unawaited(
      Future<void>.delayed(
        const Duration(seconds: 73),
        () => decision.resolve(true),
      ),
    );
    await runZoned(
      () async {
        await phone.start(receiveDestination: destination);
        addTearDown(phone.service.close);
        final sent = await windows.send(phone, [
          _file('慢确认.bin', [23]),
        ]);
        expect(sent.failure, isNull);
        expect(sent.results.single.saved, isTrue);
        expect(phone.approvals, 1);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration >= const Duration(seconds: 12)
                  ? duration ~/ 20
                  : duration,
              callback,
            ),
      ),
    );
  });

  test('标记发布后取消且尚未发布，重启可确认该文件能重试', () async {
    await phone.service.close();
    final paused = _PauseBeforePublish(phone.journal.directory);
    await phone.start(receiptJournal: paused);
    addTearDown(phone.service.close);
    final ended = Completer<void>();
    phone.onUpdate = (job) {
      if (job.ended) ended.complete();
    };
    final first = _file('首项.bin', [1]);
    final cancelled = _file('取消.bin', [2]);
    final later = _file('未发送.bin', [3]);
    final job = OutgoingTransfer(
      endpoint: phone.endpoint,
      items: [first, cancelled, later],
    );
    final sending = windows.service.send(job, update: () {});
    final saved = File(
      p.join(phone.destination.directory.path, cancelled.offer.name),
    );
    final fingerprint = windows.identity.key.fingerprint;
    try {
      await paused.marked.future.timeout(const Duration(seconds: 5));
      expect((await phone.journal.find(fingerprint, job.id))?.publishing, true);
      expect(await saved.exists(), false);
      phone.incoming!.cancellation.cancel();
      await sending.timeout(const Duration(seconds: 5));
      expect(job.failure, contains('对方取消了传输'));
      expect(job.results.single.savedName, first.offer.name);
    } finally {
      paused.resume.complete();
      await sending;
    }
    await ended.future.timeout(const Duration(seconds: 5));
    expect(phone.incoming!.failure, '本机已取消传输');
    expect((await phone.journal.find(fingerprint, job.id))?.publishing, false);
    expect((await phone.journal.recoverLatest())?.publishingLocation, isNull);
    expect(phone.incoming!.publishingLocation, isNull);
    expect(await saved.exists(), false);
    expect(await phone.destination.partials.directory.list().isEmpty, true);

    phone.onUpdate = null;
    await phone.service.close();
    await phone.start();
    addTearDown(phone.service.close);
    await windows.service.query(job, phone.endpoint);
    expect(job.needsReceipt, false);
    expect(job.retryableItems, [cancelled, later]);

    final retry = job.prepareRetry(phone.endpoint)!;
    job.registerRetry(retry);
    await windows.service.send(retry, update: () {});
    expect(retry.failure, isNull);
    expect(retry.results.map((item) => item.savedName), ['取消.bin', '未发送.bin']);
    expect(await saved.readAsBytes(), [2]);
    expect(await phone.destination.directory.list().length, 3);
  });

  test('文件已发布时无需查询旧暂存路径即可记录回执并继续接收', () async {
    await phone.service.close();
    final first = _file('已保存.bin', [21, 34]);
    final second = _file('下一项.bin', [55]);
    final folder = phone.destination.directory;
    final saved = File(p.join(folder.path, first.offer.name));
    final queried = Completer<void>();
    final resume = Completer<void>();
    final testZone = Zone.current;
    await IOOverrides.runZoned(
      () => phone.start(),
      fseGetType: (path, followLinks) async {
        if (p.equals(p.dirname(path), folder.path) &&
            partialFilePattern.hasMatch(p.basename(path)) &&
            await saved.exists() &&
            !await File(path).exists()) {
          if (!queried.isCompleted) queried.complete();
          await resume.future;
        }
        return testZone.run(
          () => FileSystemEntity.type(path, followLinks: followLinks),
        );
      },
    );
    addTearDown(phone.service.close);
    final sending = windows.send(phone, [first, second]);
    try {
      final completed = await Future.any([
        sending.then((_) => true),
        queried.future.then((_) => false),
      ]).timeout(const Duration(seconds: 5));
      expect(completed, isTrue, reason: '查询已移动的暂存路径会阻塞回执');
      final job = await sending;
      expect(job.failure, isNull);
      expect(job.results.map((item) => item.savedName), [
        first.offer.name,
        second.offer.name,
      ]);
      expect(await saved.readAsBytes(), [21, 34]);
      expect(await File(p.join(folder.path, second.offer.name)).readAsBytes(), [
        55,
      ]);
      final receipt = await phone.journal.find(
        windows.identity.key.fingerprint,
        job.id,
      );
      expect(receipt?.complete, isTrue);
      expect(await phone.destination.partials.directory.list().isEmpty, isTrue);
    } finally {
      resume.complete();
      await sending;
    }
  });

  test('发布失败后的清理挂起时取消，暂存清理后才确认失败回执', () async {
    await phone.service.close();
    final cleanupStarted = Completer<void>();
    final release = Completer<void>();
    final discarded = Completer<void>();
    final ended = Completer<void>();
    final destination = _StageHooksDestination(
      phone.destination,
      beforePublish: () async => throw const FileSystemException('fixture'),
      beforeDiscard: () {
        cleanupStarted.complete();
        return release.future;
      },
      onDiscard: discarded.complete,
    );
    await phone.start(receiveDestination: destination);
    addTearDown(phone.service.close);
    phone.onUpdate = (job) {
      if (job.ended && !ended.isCompleted) ended.complete();
    };

    final file = _file('发布失败.bin', [4, 27]);
    final job = OutgoingTransfer(endpoint: phone.endpoint, items: [file]);
    final fingerprint = windows.identity.key.fingerprint;
    final sending = windows.service.send(job, update: () {});
    try {
      await cleanupStarted.future.timeout(const Duration(seconds: 5));
      phone.incoming!.cancellation.cancel();
      await sending.timeout(const Duration(seconds: 5));
      await ended.future.timeout(const Duration(seconds: 2));
      expect((await phone.journal.find(fingerprint, job.id))?.publishing, true);
      await windows.service.query(job, phone.endpoint);
      expect(job.needsReceipt, true);
      expect(job.retryableItems, isEmpty);

      release.complete();
      await discarded.future.timeout(const Duration(seconds: 5));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      do {
        await windows.service.query(job, phone.endpoint);
        if (!job.needsReceipt) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      } while (DateTime.now().isBefore(deadline));
      expect(job.needsReceipt, false);
      expect(job.results.single.outcome, ItemOutcome.write);
      expect(job.retryableItems, [file]);
      expect(await destination.directory.list().isEmpty, true);
      expect(await destination.partials.directory.list().isEmpty, true);
    } finally {
      if (!release.isCompleted) release.complete();
      await sending;
      if (cleanupStarted.isCompleted) {
        await discarded.future.timeout(const Duration(seconds: 5));
      }
    }
  });

  test('取消等待发布后可继续收件，迟到回执保留接收历史顺序', () async {
    await phone.service.close();
    final published = Completer<void>();
    final release = Completer<void>();
    final ended = Completer<void>();
    final destination = _StageHooksDestination(
      phone.destination,
      afterPublish: () {
        published.complete();
        return release.future;
      },
    );
    await phone.start(receiveDestination: destination);
    addTearDown(phone.service.close);
    phone.onUpdate = (job) {
      if (job.ended && !ended.isCompleted) ended.complete();
    };

    final payload = [4, 27];
    final saved = _file('已发布.bin', payload);
    final later = _file('未发送.bin', [7]);
    final job = OutgoingTransfer(
      endpoint: phone.endpoint,
      items: [saved, later],
    );
    final fingerprint = windows.identity.key.fingerprint;
    final sending = windows.service.send(job, update: () {});
    try {
      await published.future.timeout(const Duration(seconds: 5));
      phone.incoming!.cancellation.cancel();
      await sending.timeout(const Duration(seconds: 5));
      await ended.future.timeout(const Duration(seconds: 2));
      expect(job.failure, '对方取消了传输');
      expect((await phone.journal.find(fingerprint, job.id))?.publishing, true);
      await windows.service.query(job, phone.endpoint);
      expect(job.onlyNextUnconfirmed, true);
      expect(job.retryableItems, [later]);

      final replayed = await windows.send(phone, job.items, id: job.id);
      expect(replayed.onlyNextUnconfirmed, true);
      expect(replayed.retryableItems, [later]);
      expect(phone.approvals, 1);
      final blocked = await windows.send(phone, [saved]);
      expect(blocked.failure, contains('对方接收目录仍在检查'));
      final text = await windows.send(phone, [SendItem.text('发布等待期间的新收件')]);
      expect(text.results.single.saved, isTrue);
      final latest = phone.incoming;

      release.complete();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      do {
        await windows.service.query(job, phone.endpoint);
        if (!job.needsReceipt) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      } while (DateTime.now().isBefore(deadline));
      expect(job.needsReceipt, false);
      final receipt = await phone.journal.find(fingerprint, job.id);
      expect(receipt?.publishing, false);
      expect(receipt?.items.single.savedName, saved.offer.name);
      expect(receipt?.items.single.digest, sha256.convert(payload).toString());
      expect(phone.incoming, same(latest));
      await File(
        p.join(phone.journal.directory.path, '$fingerprint-${job.id}.json'),
      ).setLastModified(DateTime.now().add(const Duration(minutes: 1)));
      expect((await phone.journal.recoverLatest())?.receipt.id, text.id);

      expect(job.results.single.savedName, saved.offer.name);
      expect(job.retryableItems, [later]);
      final retry = job.prepareRetry(phone.endpoint)!;
      await windows.service.send(retry, update: () {});
      expect(retry.results.single.savedName, later.offer.name);
      expect(
        await File(
          p.join(destination.directory.path, saved.offer.name),
        ).readAsBytes(),
        payload,
      );
      expect(await destination.directory.list().length, 2);
    } finally {
      if (!release.isCompleted) release.complete();
      await sending;
    }
  });

  test('Android 文档发布结果丢失后保留待核对，只允许重试未发送条目', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('test/android-receive-tree');
    final destination = AndroidReceiveDestination(channel, {
      'tree': 'test-tree',
      'label': '测试接收目录',
    });
    StagedFile? staged;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'receiveTreeSpace':
          return 1024;
        case 'receiveTreeStage':
          staged = await phone.destination.stage();
          return 'test-stage';
        case 'receiveTreeWrite':
          await staged!.write(call.arguments['bytes'] as Uint8List);
          return null;
        case 'receiveTreeFinish':
          await staged!.finish();
          return null;
        case 'receiveTreePublish':
          await staged!.publish(call.arguments['name'] as String);
          throw PlatformException(code: 'receive_tree_publish_unconfirmed');
        case 'receiveTreeDiscard':
          await staged?.discard();
          return null;
        default:
          throw StateError('Unexpected method ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await phone.service.close();
    await phone.start(receiveDestination: destination);
    addTearDown(phone.service.close);
    final uncertain = _file('已移动.bin', [2, 34]);
    final later = _file('未发送.bin', [3]);
    final job = await windows.send(phone, [uncertain, later]);

    expect(job.needsReceipt, true);
    expect(job.results, isEmpty);
    expect(phone.incoming!.failure, contains('保存结果待核对'));
    expect(phone.incoming!.publishingLocation, '测试接收目录');
    final receipt = await phone.journal.find(
      windows.identity.key.fingerprint,
      job.id,
    );
    expect(receipt?.publishing, true);
    expect(receipt?.items, isEmpty);
    final folder = phone.destination.directory.path;
    expect(await File(p.join(folder, uncertain.offer.name)).readAsBytes(), [
      2,
      34,
    ]);
    expect(await File(p.join(folder, later.offer.name)).exists(), false);

    await phone.service.close();
    await phone.start();
    addTearDown(phone.service.close);
    final recovered = (await phone.journal.recoverLatest())!;
    expect(recovered.offers.first.name, uncertain.offer.name);
    expect(recovered.publishingLocation, '测试接收目录');
    await windows.service.query(job, phone.endpoint);
    expect(job.onlyNextUnconfirmed, true);
    expect(job.retryableItems, [later]);
    final repeated = await windows.send(phone, job.items, id: job.id);
    expect(repeated.onlyNextUnconfirmed, true);
    expect(phone.approvals, 1);

    final retry = job.prepareRetry(phone.endpoint)!;
    await windows.service.send(retry, update: () {});
    expect(retry.results.single.savedName, later.offer.name);
    expect(await phone.destination.directory.list().length, 2);
    expect(await phone.destination.partials.directory.list().isEmpty, true);
  });

  test('文件发布后回执写入失败，重启查询只允许重试未发送条目', () async {
    await phone.service.close();
    await phone.start(
      receiptJournal: _FailAfterPublish(phone.journal.directory),
    );
    addTearDown(phone.service.close);
    final first = _file('首项.bin', [1]);
    final uncertain = _file('待确认.bin', [2]);
    final later = _file('未发送.bin', [3]);
    final job = await windows.send(phone, [first, uncertain, later]);

    expect(job.needsReceipt, true);
    expect(job.results.single.savedName, first.offer.name);
    final durable = await phone.journal.find(
      windows.identity.key.fingerprint,
      job.id,
    );
    expect(durable?.publishing, true);
    expect(durable?.items.single.savedName, first.offer.name);
    expect(
      (await phone.journal.recoverLatest())?.publishingLocation,
      await phone.destination.directory.resolveSymbolicLinks(),
    );
    final saved = File(
      p.join(phone.destination.directory.path, uncertain.offer.name),
    );
    expect(await saved.readAsBytes(), [2]);

    await phone.service.close();
    await phone.start();
    addTearDown(phone.service.close);
    await windows.service.query(job, phone.endpoint);
    expect(job.needsReceipt, true);
    expect(job.onlyNextUnconfirmed, true);
    expect(job.retryableItems, [later]);
    final history = SendHistory(
      Directory(p.join(sandbox.path, 'state-after-query')),
    );
    await history.save(job);
    final restored = (await history.load()).jobs.single;
    expect(restored.onlyNextUnconfirmed, true);
    expect(restored.offers[restored.results.length].name, uncertain.offer.name);
    expect(restored.retryableItems, isEmpty);

    final repeated = await windows.send(phone, job.items, id: job.id);
    expect(repeated.needsReceipt, true);
    expect(repeated.retryableItems, [later]);
    expect(phone.approvals, 1);

    final retry = job.prepareRetry(phone.endpoint)!;
    job.registerRetry(retry);
    await windows.service.send(retry, update: () {});
    expect(retry.results.single.savedName, later.offer.name);
    await windows.service.query(job, phone.endpoint);
    expect(job.needsReceipt, true);
    expect(job.prepareRetry(phone.endpoint), isNull);
    expect(
      await phone.destination.directory
          .list()
          .map((file) => p.basename(file.path))
          .toList(),
      unorderedEquals([
        first.offer.name,
        uncertain.offer.name,
        later.offer.name,
      ]),
    );
  });
}
