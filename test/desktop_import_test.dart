import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:archive/archive.dart';
import 'package:flutter/material.dart'
    show MaterialApp, SelectableText, TextFormField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// Write an existing Windows profile with the previous storage backend.
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_windows/flutter_secure_storage_windows.dart';
import 'package:flutter_test/flutter_test.dart';
// Replace the preferences backend so the model can start with an isolated profile.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:zero_fish_inner_transfer/app/appearance.dart';
import 'package:zero_fish_inner_transfer/app/platform_bridge.dart';
import 'package:zero_fish_inner_transfer/app/contact_email.dart';
import 'package:zero_fish_inner_transfer/app/chat_history.dart';
import 'package:zero_fish_inner_transfer/app/profile.dart';
import 'package:zero_fish_inner_transfer/app/transfer_model.dart';
import 'package:zero_fish_inner_transfer/core/identity.dart';
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/core/pairing.dart';
import 'package:zero_fish_inner_transfer/core/receipt_journal.dart';
import 'package:zero_fish_inner_transfer/core/receive_partials.dart';
import 'package:zero_fish_inner_transfer/core/received_files.dart';
import 'package:zero_fish_inner_transfer/core/send_history.dart';
import 'package:zero_fish_inner_transfer/core/transfer_service.dart';
import 'package:zero_fish_inner_transfer/core/windows_receive_io.dart'
    show prepareWindowsSourceMetadata;
import 'package:zero_fish_inner_transfer/ui/chat_page.dart';
import 'package:zero_fish_inner_transfer/ui/conversation_thread.dart';
import 'package:zero_fish_inner_transfer/ui/conversation_timeline.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const platform = MethodChannel('zero_inner_chat/platform');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  late Directory root;
  TransferModel? model;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zero-desktop-input');
    model = null;
    final previousPreferences = SharedPreferencesAsyncPlatform.instance;
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.withData({
          'deviceName': '测试电脑',
          'receiveEnabled': false,
          'receiveDirectory': '${root.path}/received',
        });
    FlutterSecureStorage.setMockInitialValues({});
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() async {
      model?.dispose();
      messenger.setMockMethodCallHandler(paths, null);
      messenger.setMockMethodCallHandler(platform, null);
      SharedPreferencesAsyncPlatform.instance = previousPreferences;
      for (var attempt = 0; ; attempt++) {
        try {
          await root.delete(recursive: true);
          break;
        } on FileSystemException {
          if (attempt == 20) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
    });
  });

  Future<void> drop(
    List<String> paths, {
    int skipped = 0,
    Offset? position,
  }) async {
    final reply = await messenger.handlePlatformMessage(
      platform.name,
      platform.codec.encodeMethodCall(
        MethodCall('desktopFiles', {
          'paths': paths,
          'unreadable': skipped,
          'limited': 0,
          if (position != null) 'x': position.dx.round(),
          if (position != null) 'y': position.dy.round(),
        }),
      ),
      null,
    );
    expect(platform.codec.decodeEnvelope(reply!), isNull);
  }

  test('文件夹打包保留根目录、空目录和中文文件名', () async {
    final source = Directory('${root.path}/项目');
    await Directory('${source.path}/空目录').create(recursive: true);
    final nested = File('${source.path}/子文件夹/记录.txt');
    await nested.create(recursive: true);
    await nested.writeAsString('文件夹内容');
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'pickDirectory');
      return [source.path];
    });
    final bridge = PlatformBridge();
    addTearDown(bridge.dispose);
    final result = await bridge.pickSendFolder(
      Directory('${root.path}/outgoing'),
    );
    final archive = result.files.single;
    expect(archive.offer.name, '项目.zip');
    expect(archive.offer.resumeKey, isNotNull);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in archive.openRead()) {
      bytes.add(chunk);
    }
    final entries = ZipDecoder().decodeBytes(bytes.takeBytes());
    expect(
      entries
          .where((entry) => entry.isDirectory)
          .map((entry) => entry.name.replaceFirst(RegExp(r'/$'), '')),
      contains('项目/空目录'),
    );
    final document = entries.singleWhere((entry) => entry.isFile);
    expect(document.name, '项目/子文件夹/记录.txt');
    expect(utf8.decode(document.content), '文件夹内容');
  }, skip: !Platform.isWindows);

  test('外观偏好和壁纸重启后保留，重置会清理壁纸', () async {
    final bridge = PlatformBridge();
    addTearDown(bridge.dispose);
    final first = await Profile.load(bridge);
    const appearance = Appearance(
      accent: 0xff264b80,
      background: 0xffefdca4,
      style: BackdropStyle.photo,
      intensity: .48,
    );
    try {
      await first.setAppearance(appearance, photo: [1, 3, 5]);
    } finally {
      await first.close();
    }
    final restored = await Profile.load(bridge);
    try {
      expect(restored.appearance.accent, appearance.accent);
      expect(restored.appearance.background, appearance.background);
      expect(restored.appearance.style, appearance.style);
      expect(restored.appearance.intensity, appearance.intensity);
      final wallpaper = restored.wallpaper!;
      expect(await wallpaper.readAsBytes(), [1, 3, 5]);
      await restored.setAppearance(const Appearance());
      expect(restored.wallpaper, isNull);
      expect(await wallpaper.exists(), isFalse);
    } finally {
      await restored.close();
    }
  });

  test('请求弹窗设置重启后保留', () async {
    final bridge = PlatformBridge();
    addTearDown(bridge.dispose);
    final first = await Profile.load(bridge);
    expect(first.requestPopups, isTrue);
    await first.setRequestPopups(false);
    await first.close();
    final restored = await Profile.load(bridge);
    try {
      expect(restored.requestPopups, isFalse);
    } finally {
      await restored.close();
    }
  });

  testWidgets('新配对申请弹窗可直接确认，也可关闭提醒', (tester) async {
    final app = await tester.runAsync(() async {
      return model = await TransferModel.initialize(
        listInterfaces: () async => [],
      );
    });
    await tester.pumpWidget(MaterialApp(home: ChatWorkspace(model: app!)));
    await tester.pumpAndSettle();
    late PairApproval approval;
    final decision = UserDecision(
      dismiss: () {
        app.approvals.remove(approval);
        app.notifyListeners();
      },
    );
    approval = PairApproval(
      decision,
      PeerIdentity('测试手机', 'a' * 64),
      '12345 23456 34567 45678 56789',
    );
    app.approvals.add(approval);
    app.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('收到待确认请求'), findsOneWidget);
    expect(find.text('12345 23456 34567 45678 56789'), findsOneWidget);
    await tester.tap(find.text('代码一致'));
    await tester.pumpAndSettle();
    expect(await decision.answer, isTrue);
    expect(app.approvals, isEmpty);
    await tester.runAsync(() => app.setRequestPopups(false));
    late PairApproval second;
    final nextDecision = UserDecision(
      dismiss: () {
        app.approvals.remove(second);
        app.notifyListeners();
      },
    );
    second = PairApproval(
      nextDecision,
      PeerIdentity('另一台手机', 'b' * 64),
      '11111 22222 33333 44444 55555',
    );
    app.approvals.add(second);
    app.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('收到待确认请求'), findsNothing);
    expect(find.text('处理 1 项'), findsOneWidget);
    app.respond(second, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('设备别名可清除，备注在同一身份重新配对后仍保留', () async {
    final bridge = PlatformBridge();
    addTearDown(bridge.dispose);
    final first = await Profile.load(bridge);
    final fingerprint = 'a' * 64;
    try {
      expect(first.name, '测试电脑');
      await first.rename('');
      expect(first.name, first.deviceName);
      await first.remember(PeerIdentity('原名', fingerprint));
      await first.setAutoAccept(fingerprint, true);
      await first.setContact(fingerprint, '办公室手机', email: 'a+b@example.com');
      await first.rememberEndpoint(
        fingerprint,
        Endpoint.parse('192.168.1.21:47591')!,
      );
      await first.remember(PeerIdentity('新名', fingerprint));
    } finally {
      await first.close();
    }
    final restored = await Profile.load(bridge);
    try {
      expect(restored.alias, isEmpty);
      expect(restored.name, restored.deviceName);
      final peer = restored.paired[fingerprint]!;
      expect(peer.identity.name, '新名');
      expect(peer.note, '办公室手机');
      expect(peer.email, 'a+b@example.com');
      expect(peer.autoAccept, isTrue);
      expect(peer.lastEndpoint, Endpoint.parse('192.168.1.21:47591'));
    } finally {
      await restored.close();
    }
  });

  test('清空会话后仅保留新消息，恢复时仍隐藏旧的附件', () async {
    final app = model = await TransferModel.initialize(
      listInterfaces: () async => [],
    );
    final first = 'a' * 64;
    final other = 'b' * 64;
    await app.profile.remember(PeerIdentity('甲', first));
    await app.profile.remember(PeerIdentity('乙', other));
    await app.chat.send({first, other}, '旧消息');
    final old = app.chat.history.forPeer(first).single;
    await app.clearConversation(fingerprint: first);
    expect(await app.chat.history.save(old), isFalse);
    final recovered = ChatHistory(app.chat.history.file);
    await recovered.load();
    expect(recovered.forPeer(first), isEmpty);
    expect(recovered.forPeer(other).single.message.text, '旧消息');
    expect(recovered.showsActivity(first, old.at), isFalse);
    expect(recovered.showsActivity(other, old.at), isTrue);
    await app.chat.send({first}, '新消息');
    expect(app.chat.history.forPeer(first).single.message.text, '新消息');
    await app.forgetAllContacts();
    expect(app.profile.paired, isEmpty);
    expect(app.profile.identity.key.fingerprint, hasLength(64));
  });

  test('邮件参数独立编码并拒绝多收件人与换行主题', () {
    final uri = Uri.parse(
      composeEmailUri(
        'a+b@example.com',
        '测试 & 问题',
        '第一行\n第二行?bcc=other@example.com',
      ),
    );
    expect(uri.scheme, 'mailto');
    expect(uri.path, 'a%2Bb@example.com');
    expect(uri.queryParameters, {
      'subject': '测试 & 问题',
      'body': '第一行\r\n第二行?bcc=other@example.com',
    });
    expect(
      () => composeEmailUri('a@example.com,b@example.com', '', ''),
      throwsA(isA<TransferException>()),
    );
    expect(
      () => composeEmailUri('a@example.com', '主题\nCc: b@example.com', ''),
      throwsA(isA<TransferException>()),
    );
  });

  test('会话图片和视频通过原文件回执发送并保留传输中心草稿', () async {
    final app = model = await TransferModel.initialize(
      listInterfaces: () async => [],
    );
    final targetRoot = Directory('${root.path}/media-peer');
    final target = _Peer(targetRoot, '媒体测试设备');
    addTearDown(target.service.close);
    final endpoint = await target.start();
    await app.profile.remember(PeerIdentity('媒体测试设备', target.fingerprint));
    target._trusted.add(app.profile.identity.key.fingerprint);
    await app.pairAt(endpoint, fingerprint: target.fingerprint);
    app.setText('传输中心已有草稿');
    final png = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
    final video = Uint8List.fromList(List.generate(100000, (i) => i % 251));
    final first = await app.sendConversationFiles(target.fingerprint, [
      SendItem(
        ItemOffer(ItemKind.file, '截图.png', png.length),
        () => Stream.value(png),
      ),
    ]);
    final second = await app.sendConversationFiles(target.fingerprint, [
      SendItem(
        ItemOffer(ItemKind.file, '录屏.mp4', video.length),
        () => Stream.value(video),
      ),
    ]);
    expect(first.results.single.saved, isTrue);
    expect(second.results.single.saved, isTrue);
    expect(app.draftText, '传输中心已有草稿');
    expect(await File('${targetRoot.path}/received/截图.png').readAsBytes(), png);
    expect(
      await File('${targetRoot.path}/received/录屏.mp4').readAsBytes(),
      video,
    );
    final recent = await target.service.receipts.recoverRecent();
    expect(recent.map((record) => record.receipt.id), [second.id, first.id]);
  });

  testWidgets('通讯录选择联系人并在会话内交给系统邮件应用', (tester) async {
    var mailto = '';
    messenger.setMockMethodCallHandler(platform, (call) async {
      if (call.method == 'composeEmail') mailto = call.arguments as String;
      return null;
    });
    final app = await tester.runAsync(() async {
      final app = model = await TransferModel.initialize(
        listInterfaces: () async => [],
      );
      final fingerprint = 'b' * 64;
      await app.profile.remember(PeerIdentity('测试手机', fingerprint));
      await app.profile.setContact(
        fingerprint,
        '测试同事',
        email: 'qa@example.com',
      );
      return app;
    });
    await tester.pumpWidget(MaterialApp(home: ChatWorkspace(model: app!)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('联系人'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('编辑联系人'), findsOneWidget);
    await tester.tap(find.text('测试同事'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('发送消息'), findsOneWidget);
    expect(find.byTooltip('选择图片或视频'), findsOneWidget);
    await tester.tap(find.byTooltip('写邮件'));
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(TextFormField, 'qa@example.com'),
      findsOneWidget,
    );
    await tester.tap(find.text('在邮件应用中打开'));
    await tester.pumpAndSettle();
    expect(mailto, 'mailto:qa@example.com');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows 会话落点加入当前附件，Ctrl+Enter 发送文字', (tester) async {
    const peer = 'c';
    final fingerprint = peer * 64;
    late File source;
    final app = await tester.runAsync(() async {
      final app = model = await TransferModel.initialize(
        listInterfaces: () async => [],
      );
      await app.profile.remember(PeerIdentity('拖放联系人', fingerprint));
      source = await File('${root.path}/drop.txt').writeAsString('attachment');
      return app;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ChatWorkspace(model: app!, initialPeer: fingerprint),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> waitFor(bool Function() completed) async {
      for (var attempt = 0; attempt < 250 && !completed(); attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(completed(), isTrue);
    }

    final at =
        tester.getCenter(find.byTooltip('发送消息')) * tester.view.devicePixelRatio;
    await tester.runAsync(() async {
      await drop([source.path], position: at);
      final thread = tester.widget<ConversationThread>(
        find.byType(ConversationThread),
      );
      await waitFor(() => thread.draft.pendingDrops == 0);
    });
    await tester.pumpAndSettle();
    expect(find.text('drop.txt'), findsOneWidget);
    expect(app.files, isEmpty);
    final field = find.byType(EditableText).last;
    final copied = await tester.runAsync(
      () => File('${root.path}/copy.txt').writeAsString('copied file'),
    );
    messenger.setMockMethodCallHandler(platform, (call) async {
      if (call.method == 'clipboardFiles') {
        return {
          'paths': [copied!.path],
          'unreadable': 0,
          'limited': 0,
        };
      }
      return null;
    });
    await tester.tap(field);
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await waitFor(
        () => tester
            .widget<ConversationThread>(find.byType(ConversationThread))
            .draft
            .attachments
            .any((item) => item.file.offer.name == 'copy.txt'),
      );
    });
    await tester.pumpAndSettle();
    expect(find.text('copy.txt'), findsOneWidget);
    await tester.enterText(field, '快捷回复');
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await waitFor(
        () =>
            app.chat.history.forPeer(fingerprint).isNotEmpty &&
            !app.chat.sending,
      );
    });
    await tester.pumpAndSettle();
    expect(app.chat.history.forPeer(fingerprint).single.message.text, '快捷回复');
    final message = find.byWidgetPredicate(
      (widget) => widget is SelectableText && widget.data == '快捷回复',
    );
    expect(find.byTooltip('复制消息'), findsOneWidget);
    app.outgoing.add(
      OutgoingTransfer(
        endpoint: Endpoint(InternetAddress.loopbackIPv4, 47591),
        items: [
          SendItem(
            const ItemOffer(ItemKind.file, '最新附件.png', 1),
            () => Stream.value([0]),
          ),
        ],
        expectedFingerprint: fingerprint,
      ),
    );
    app.dismissNotice();
    await tester.pumpAndSettle();
    expect(
      tester
          .getCenter(
            find.descendant(
              of: find.byType(ConversationTimeline),
              matching: find.text('最新附件.png'),
            ),
          )
          .dy,
      greaterThan(tester.getCenter(message).dy),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('Windows 保留无法解密的安全存储并可恢复原身份和配对', () async {
    final legacy = FlutterSecureStorageWindows();
    const options = {'useBackwardCompatibility': 'false'};
    final bridge = PlatformBridge();
    addTearDown(bridge.dispose);
    final identity = DeviceIdentity.generate();
    final fingerprint = '0' * 64;
    final peers = jsonEncode({
      fingerprint: {'name': '已有配对', 'auto': false},
    });
    await legacy.write(
      key: 'paired-devices-v1',
      value: peers,
      options: options,
    );
    final file = File('${root.path}/flutter_secure_storage.dat');
    final pairingOnly = await file.readAsBytes();
    await expectLater(
      Profile.load(bridge),
      throwsA(
        isA<TransferException>().having(
          (error) => error.message,
          'message',
          contains('设备身份记录缺失'),
        ),
      ),
    );
    expect(await file.readAsBytes(), pairingOnly);
    await legacy.write(
      key: 'device-identity-v1',
      value: jsonEncode({
        'certificate': identity.certificate,
        'private': identity.privateKeyPem,
      }),
      options: options,
    );
    final stored = await Profile.load(bridge);
    final corrupt = <int>[11, 21, 31, 41];
    late final List<int> valid;
    try {
      expect(stored.identity.key.fingerprint, identity.key.fingerprint);
      expect(stored.paired[fingerprint]?.autoAccept, false);
      await stored.setAutoAccept(fingerprint, true);
      final updated = await legacy.read(
        key: 'paired-devices-v1',
        options: options,
      );
      expect(jsonDecode(updated!)[fingerprint]['auto'], true);
      valid = await file.readAsBytes();
      await file.writeAsBytes(corrupt);
      await expectLater(
        stored.setAutoAccept(fingerprint, false),
        throwsA(isA<TransferException>()),
      );
      expect(stored.paired[fingerprint]?.autoAccept, true);
      expect(await file.readAsBytes(), corrupt);
    } finally {
      await stored.close();
    }
    await expectLater(Profile.load(bridge), throwsA(isA<TransferException>()));
    expect(await file.readAsBytes(), corrupt);
    await file.writeAsBytes(valid);
    final recovered = await Profile.load(bridge);
    try {
      expect(recovered.identity.key.fingerprint, identity.key.fingerprint);
      expect(recovered.paired[fingerprint]?.autoAccept, true);
    } finally {
      await recovered.close();
    }
  }, skip: !Platform.isWindows);

  test('Windows 确认重建身份后保留空存储备份，新身份可重启', () async {
    final bridge = PlatformBridge();
    final file = await File('${root.path}/flutter_secure_storage.dat').create();
    await expectLater(
      Profile.load(bridge),
      throwsA(isA<ProfileRecoveryRequired>()),
    );
    expect(await file.length(), 0);
    final recovered = await Profile.load(bridge, recoverIdentity: true);
    final fingerprint = recovered.identity.key.fingerprint;
    try {
      expect(recovered.paired, isEmpty);
      expect(recovered.recoveryNotice, contains('需要重新配对'));
      final backup = await root
          .list()
          .where((entry) => entry.path.endsWith('.bak'))
          .single;
      expect(await (backup as File).length(), 0);
    } finally {
      await recovered.close();
    }
    final restarted = await Profile.load(bridge);
    try {
      expect(restarted.identity.key.fingerprint, fingerprint);
    } finally {
      await restarted.close();
    }
  }, skip: !Platform.isWindows);

  test('配对记录单行损坏时仍能读取同一身份和有效联系人', () async {
    final bridge = PlatformBridge();
    final initial = await Profile.load(bridge);
    final fingerprint = initial.identity.key.fingerprint;
    await initial.close();
    final valid = '2' * 64;
    await FlutterSecureStorageWindows().write(
      key: 'paired-devices-v1',
      value: jsonEncode({
        valid: {'name': '有效联系人', 'auto': true},
        '1' * 64: {'name': '损坏联系人', 'auto': 'invalid'},
      }),
      options: {'useBackwardCompatibility': 'false'},
    );
    final restored = await Profile.load(bridge);
    try {
      expect(restored.identity.key.fingerprint, fingerprint);
      expect(restored.paired.keys, [valid]);
      expect(restored.paired[valid]?.autoAccept, isTrue);
      expect(restored.recoveryNotice, contains('1 条损坏'));
    } finally {
      await restored.close();
    }
  }, skip: !Platform.isWindows);

  test('整个配对列表不可读时说明损坏范围并保留身份和原文件', () async {
    final bridge = PlatformBridge();
    addTearDown(bridge.dispose);
    final profile = await Profile.load(bridge);
    final id = profile.identity.key.fingerprint;
    await profile.close();
    await FlutterSecureStorageWindows().write(
      key: 'paired-devices-v1',
      value: '[]',
      options: const {'useBackwardCompatibility': 'false'},
    );
    final file = File('${root.path}/flutter_secure_storage.dat');
    final before = await file.readAsBytes();
    final restored = await Profile.load(bridge);
    addTearDown(restored.close);
    expect(restored.recoveryNotice, contains('整个配对列表'));
    expect(restored.identity.key.fingerprint, id);
    expect(restored.paired, isEmpty);
    expect(await file.readAsBytes(), before);
  }, skip: !Platform.isWindows);

  test('销毁模型可立即取消历史任务的回执查询', () async {
    final active = model = await TransferModel.initialize();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final endpoint = Endpoint(InternetAddress.loopbackIPv4, server.port);
    final peer = server.first;
    final queried =
        OutgoingTransfer(endpoint: endpoint, items: [SendItem.text('待确认')])
          ..ended = true
          ..needsReceipt = true
          ..peer = PeerIdentity('接收设备', 'b' * 64);
    final latest = OutgoingTransfer(
      endpoint: endpoint,
      items: [SendItem.text('另一项')],
    );
    active.outgoing.addAll([latest, queried]);
    final completed = expectLater(
      active.query(queried, endpoint),
      throwsA(isA<Exception>()),
    );
    final socket = await peer.timeout(const Duration(seconds: 3));
    addTearDown(socket.destroy);
    active.dispose();
    await completed.timeout(const Duration(seconds: 2));
    expect(queried.needsReceipt, isTrue);
    expect(latest.cancellation.cancelled, isFalse);
  }, skip: !Platform.isWindows);

  test('启动 TCP 后发现服务初始化失败，重试沿用原监听端口', () async {
    final failure = StateError('测试发现服务启动失败');
    final realIo = Zone.current;
    int? listenerPort;
    await IOOverrides.runZoned(
      () async {
        await expectLater(
          runZoned(
            TransferModel.initialize,
            zoneSpecification: ZoneSpecification(
              createPeriodicTimer: (self, parent, zone, duration, callback) {
                if (duration == const Duration(seconds: 2)) throw failure;
                return parent.createPeriodicTimer(zone, duration, callback);
              },
            ),
          ),
          throwsA(same(failure)),
        );
        expect(listenerPort, isNotNull);
        model = await TransferModel.initialize(listInterfaces: () async => []);
        expect(model!.port, listenerPort);
      },
      serverSocketBind:
          (address, port, {backlog = 0, v6Only = false, shared = false}) async {
            // Exercise rebinding without reserving the running app's default port.
            final listener = await realIo.run(
              () => ServerSocket.bind(
                address,
                port == defaultTransferPort ? listenerPort ?? 0 : port,
                backlog: backlog,
                v6Only: v6Only,
                shared: shared,
              ),
            );
            if (port == defaultTransferPort) listenerPort ??= listener.port;
            return listener;
          },
    );
  }, skip: !Platform.isWindows);

  test('Windows 启动文件先于后续拖放，合并导入并汇总未添加数量', () async {
    final launched = await File(
      '${root.path}/启动时打开的 文件.txt',
    ).writeAsString('zero');
    final first = await File('${root.path}/启动第一项.txt').create();
    final second = await File('${root.path}/启动空文件.bin').create();
    final remainder = await File('${root.path}/启动追加.txt').create();
    final profilePath = Completer<String>();
    messenger.setMockMethodCallHandler(paths, (_) => profilePath.future);
    final starting = TransferModel.initialize(launchPaths: [launched.path]);
    // Native Windows messages arrive on a separate event-loop turn.
    await Future<void>.delayed(Duration.zero);

    Future<void> nativeDrop(List<String> files, int skipped) {
      final drained = Completer<void>();
      ServicesBinding.instance.channelBuffers.push(
        platform.name,
        platform.codec.encodeMethodCall(
          MethodCall('desktopFiles', {
            'paths': files,
            'unreadable': skipped,
            'limited': 0,
          }),
        ),
        (_) => drained.complete(),
      );
      return drained.future;
    }

    final deliveries = Future.wait([
      nativeDrop([first.path], 2),
      nativeDrop([second.path, '${root.path}/已移走.txt'], 1),
      nativeDrop(List.filled(maxBatchItems, remainder.path), 4),
    ]);
    profilePath.complete(root.path);
    final active = model = await starting;
    await deliveries.timeout(const Duration(seconds: 3));
    if (active.importing) {
      final finished = Completer<void>();
      active.addListener(() {
        if (!active.importing && !finished.isCompleted) finished.complete();
      });
      // This is the whole import, whose batch deadline is 12 seconds.
      await finished.future.timeout(const Duration(seconds: 13));
    }

    expect(active.files.take(3).map((file) => file.offer.name), [
      '启动时打开的 文件.txt',
      '启动第一项.txt',
      '启动空文件.bin',
    ], reason: active.notice);
    expect(active.files.first.offer.size, 4);
    expect(active.files, hasLength(maxBatchItems));
    expect(active.canSendDraft, isTrue);
    expect(active.notice, startsWith('11 项未添加'));
    expect(active.notice, contains('7 项未取得文件路径'));
    expect(active.notice, contains('3 项超出本次导入的数量上限'));
    expect(active.outgoing, isEmpty);

    active.clearDraft();
    await drop([second.path]);
    expect(active.files.single.offer.name, '启动空文件.bin');
  }, skip: !Platform.isWindows);

  test('Windows 原生绑定准备只计入批次期限', () async {
    await prepareWindowsSourceMetadata();
    final source = _DelayedStatFile(
      await File('${root.path}/等待绑定.txt').create(),
    );
    final ready = Completer<void>();
    final bridge = PlatformBridge(prepareDesktopMetadata: () => ready.future);
    addTearDown(bridge.dispose);
    final timeouts = <Duration>[];
    await runZoned(
      () => IOOverrides.runWithIOOverrides(() async {
        final importing = bridge.fromPaths([source.path]);
        try {
          expect(timeouts, [const Duration(seconds: 12)]);
          expect(source.calls, 0);

          ready.complete();
          await source.started.future;
          expect(timeouts, hasLength(2));
          expect(timeouts.last, lessThanOrEqualTo(const Duration(seconds: 3)));
          expect(timeouts.last, greaterThan(const Duration(seconds: 2)));
        } finally {
          if (!ready.isCompleted) ready.complete();
          source.release.complete();
          final content = await importing;
          expect(content.files.single.offer.name, '等待绑定.txt');
          expect(content.issues, isEmpty);
        }
      }, _FileStatOverride([source])),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          timeouts.add(duration);
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );
  }, skip: !Platform.isWindows);

  test('Windows 启动文件读取较慢时仍排在后续拖放之前', () async {
    final startup = _DelayedStatFile(
      await File('${root.path}/启动文件.txt').writeAsString('launch'),
    );
    final later = await File('${root.path}/随后拖入.txt').create();
    await IOOverrides.runWithIOOverrides(() async {
      final active = model = await TransferModel.initialize(
        launchPaths: [startup.path],
      );
      try {
        await startup.started.future.timeout(const Duration(seconds: 2));
        final finished = Completer<void>();
        active.addListener(() {
          if (!active.importing && !finished.isCompleted) finished.complete();
        });
        final incoming = drop([later.path]);
        await Future.any([
          incoming,
          Future<void>.delayed(const Duration(milliseconds: 900)),
        ]);
        startup.release.complete();
        await incoming.timeout(const Duration(seconds: 3));
        await finished.future.timeout(const Duration(seconds: 3));
        expect(active.files.map((file) => file.offer.name), [
          '启动文件.txt',
          '随后拖入.txt',
        ], reason: active.notice);
      } finally {
        if (!startup.release.isCompleted) startup.release.complete();
      }
    }, _FileStatOverride([startup]));
  }, skip: !Platform.isWindows);

  test('Windows 清空草稿后新拖放不等待已作废的读取', () async {
    final stale = _DelayedStatFile(
      await File('${root.path}/已清空的文件.txt').create(),
    );
    final fresh = await File('${root.path}/清空后拖入.txt').create();
    await IOOverrides.runWithIOOverrides(() async {
      final active = model = await TransferModel.initialize();
      final pending = drop([stale.path]);
      try {
        await stale.started.future.timeout(const Duration(seconds: 2));
        active.clearDraft();
        await drop([fresh.path]).timeout(const Duration(seconds: 2));
        expect(stale.release.isCompleted, isFalse);
        expect(active.files.single.offer.name, '清空后拖入.txt');
      } finally {
        stale.release.complete();
        await pending;
      }
      expect(active.files.single.offer.name, '清空后拖入.txt');
      expect(active.importing, isFalse);
    }, _FileStatOverride([stale]));
  }, skip: !Platform.isWindows);

  test('Windows 清空草稿会把腾出的查询名额留给新拖放', () async {
    final busy = [
      for (var index = 0; index < 4; index++)
        _DelayedStatFile(await File('${root.path}/旧文件-$index.txt').create()),
    ];
    final queued = _DelayedStatFile(
      await File('${root.path}/旧批次待查询.txt').create(),
    );
    final waiting = _DelayedStatFile(
      await File('${root.path}/等待名额的旧批次.txt').create(),
    );
    final fresh = _DelayedStatFile(
      await File('${root.path}/清空后新文件.txt').create(),
    );
    final oldFiles = [...busy, queued, waiting];
    await IOOverrides.runWithIOOverrides(() async {
      final active = model = await TransferModel.initialize();
      final pending = [
        drop([...busy.map((file) => file.path), queued.path]),
      ];
      try {
        await Future.wait(
          busy.map((file) => file.started.future),
        ).timeout(const Duration(seconds: 2));
        pending.add(drop([waiting.path]));
        await Future<void>.delayed(Duration.zero);
        active.clearDraft();
        pending.add(drop([fresh.path]));
        await Future<void>.delayed(Duration.zero);
        expect(fresh.calls, 0);

        busy.first.release.complete();
        await fresh.started.future.timeout(const Duration(seconds: 2));
        expect(queued.calls, 0);
        expect(waiting.calls, 0);
        expect(busy.skip(1).every((file) => !file.release.isCompleted), isTrue);
        fresh.release.complete();
        await pending.last.timeout(const Duration(seconds: 4));
        expect(active.files.single.offer.name, '清空后新文件.txt');
      } finally {
        for (final file in [...oldFiles, fresh]) {
          if (!file.release.isCompleted) file.release.complete();
        }
        await Future.wait(pending);
      }
      expect(active.files.single.offer.name, '清空后新文件.txt');
    }, _FileStatOverride([...oldFiles, fresh]));
  }, skip: !Platform.isWindows);

  test('Windows 清空草稿后跳过旧文件选择器返回的路径', () async {
    final stale = _DelayedStatFile(
      await File('${root.path}/旧文件选择.txt').create(),
    );
    final pickerOpened = Completer<void>();
    final picked = Completer<Map<String, Object>?>();
    messenger.setMockMethodCallHandler(platform, (call) {
      expect(call.method, 'pickFiles');
      pickerOpened.complete();
      return picked.future;
    });
    await IOOverrides.runWithIOOverrides(() async {
      final active = model = await TransferModel.initialize();
      final selecting = active.chooseFiles();
      try {
        await pickerOpened.future.timeout(const Duration(seconds: 2));
        active.clearDraft();
        picked.complete({
          'paths': [stale.path],
          'unreadable': 0,
          'limited': 0,
        });
        await selecting.timeout(const Duration(seconds: 2));
        expect(stale.calls, 0);
        expect(active.hasDraft, isFalse);
      } finally {
        if (!picked.isCompleted) picked.complete(null);
        stale.release.complete();
        await selecting;
      }
    }, _FileStatOverride([stale]));
  }, skip: !Platform.isWindows);

  test('文件导入期间不发送草稿，清空后旧导入不会重新加入', () async {
    final fixture = await File('${root.path}/构建.txt').writeAsString('测试内容');
    final empty = await File('${root.path}/空文件.txt').create();
    final picked = Completer<Map<String, Object>>();
    messenger.setMockMethodCallHandler(platform, (call) {
      expect(call.method, 'pickFiles');
      return picked.future;
    });
    final active = model = await TransferModel.initialize();
    active.setText('待发送');
    final selecting = active.chooseFiles();
    final dropped = drop([fixture.path]);
    expect(active.importing, isTrue);
    expect(active.canSendDraft, isFalse);
    await active.sendTo(Endpoint(InternetAddress.loopbackIPv4, 1));
    expect(active.outgoing, isEmpty);
    await dropped;
    expect(active.files.single.offer.name, '构建.txt');
    expect(active.importing, isTrue);

    final obsolete = drop([fixture.path]);
    active.clearDraft();
    expect(active.importing, isFalse);
    expect(active.hasDraft, isFalse);
    await drop([empty.path]);
    expect(active.canSendDraft, isTrue);
    await obsolete;
    picked.complete({
      'paths': [fixture.path],
      'unreadable': 0,
      'limited': 0,
    });
    await selecting;

    expect(active.draftText, isEmpty);
    expect(active.files.single.offer.name, '空文件.txt');
    expect(active.files.single.offer.size, 0);
    expect(active.importing, isFalse);
    expect(active.canSendDraft, isTrue);
  }, skip: !Platform.isWindows);

  test('系统分享读取期间禁止发送，清空后只保留新分享', () async {
    final previous = Completer<Map<String, Object?>>();
    final started = Completer<void>();
    final active = model = await TransferModel.initialize();
    final pending = <FutureOr<Map<String, Object?>?>>[
      previous.future,
      {
        'files': [
          {'source': 'content://fixture/current', 'name': '新分享.bin', 'size': 4},
        ],
        'unreadable': 0,
        'limited': 0,
      },
    ];
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'takeShare');
      if (!started.isCompleted) started.complete();
      return pending.isEmpty ? null : await pending.removeAt(0);
    });

    Future<void> announceShare() async {
      final reply = await messenger.handlePlatformMessage(
        platform.name,
        platform.codec.encodeMethodCall(const MethodCall('shareReady')),
        null,
      );
      expect(platform.codec.decodeEnvelope(reply!), isNull);
    }

    active.setText('原草稿');
    final oldImport = announceShare();
    try {
      await Future<void>.delayed(Duration.zero);
      expect(active.importing, isTrue);
      expect(started.isCompleted, isTrue);
      expect(active.canSendDraft, isFalse);
      await active.sendTo(Endpoint(InternetAddress.loopbackIPv4, 1));
      expect(active.outgoing, isEmpty);

      active.clearDraft();
      expect(active.importing, isFalse);
      await announceShare();
      expect(active.files.single.offer.name, '新分享.bin');
      expect(active.canSendDraft, isTrue);
    } finally {
      previous.complete({
        'files': [],
        'text': '旧分享',
        'unreadable': 1,
        'limited': 0,
      });
      await oldImport;
    }
    expect(active.draftText, isEmpty);
    expect(active.files.single.offer.name, '新分享.bin');
    expect(active.notice, isNull);
    expect(active.importing, isFalse);
  }, skip: !Platform.isWindows);

  test('系统分享不同文本时保留原草稿，等待明确选择', () async {
    final active = model = await TransferModel.initialize();
    const original = '原草稿\n原样保留';
    const incoming = '外部分享\n保留换行';
    active.setText(original);
    final reviewed = active.draftSnapshot;
    Future<void> share(String text) async {
      var pending = true;
      messenger.setMockMethodCallHandler(platform, (call) async {
        expect(call.method, 'takeShare');
        if (!pending) return null;
        pending = false;
        return {'files': [], 'unreadable': 0, 'limited': 0, 'text': text};
      });
      final reply = await messenger.handlePlatformMessage(
        platform.name,
        platform.codec.encodeMethodCall(const MethodCall('shareReady')),
        null,
      );
      expect(platform.codec.decodeEnvelope(reply!), isNull);
    }

    await share(incoming);
    expect(active.draftText, original);
    expect(active.pendingSharedText, incoming);
    expect(active.draftCount, 1);
    expect(active.canSendDraft, isFalse);
    await active.sendTo(
      Endpoint(InternetAddress.loopbackIPv4, 1),
      reviewedDraft: reviewed,
    );
    expect(active.outgoing, isEmpty);
    expect(active.notice, contains('请先处理待确认的分享文本'));

    await share('又一份分享');
    expect(active.draftText, original);
    expect(active.pendingSharedText, incoming);
    expect(active.notice, contains('重新分享未添加的内容'));
    active.resolveSharedText(incoming, replace: false);
    expect(active.pendingSharedText, isNull);
    expect(active.draftText, original);
    expect(active.canSendDraft, isTrue);

    await share(incoming);
    await active.sendTo(Endpoint(InternetAddress.loopbackIPv4, 1));
    active.resolveSharedText(incoming, replace: true);
    expect(active.pendingSharedText, isNull);
    expect(active.draftText, incoming);
    expect(active.canSendDraft, isTrue);
    expect(active.notice, isNull);
    await share(original);
    active.clearDraft();
    active.resolveSharedText(original, replace: true);
    expect(active.hasDraft, isFalse);
    expect(active.pendingSharedText, isNull);
  }, skip: !Platform.isWindows);

  test('草稿读取中或已变化时拒绝旧的发送确认，核对后可发送', () async {
    final active = model = await TransferModel.initialize();
    final peerRoot = Directory('${root.path}/draft-peer');
    final peer = _Peer(peerRoot, '接收设备');
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final file = await File('${root.path}/核对后发送.bin').writeAsBytes([17, 31]);
    final selection = Completer<Map<String, Object>>();
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'pickFiles');
      return selection.future;
    });

    active.setText('已核对的文本');
    final reviewed = active.draftSnapshot;
    final importing = active.chooseFiles();
    try {
      await active.sendTo(endpoint, reviewedDraft: reviewed);
      expect(active.notice, contains('正在读取新内容'));
      expect(active.outgoing, isEmpty);
      expect(peer.codes, isEmpty);
    } finally {
      selection.complete({
        'paths': [file.path],
        'unreadable': 0,
        'limited': 0,
      });
      await importing;
    }

    await active.sendTo(endpoint, reviewedDraft: reviewed);
    expect(active.notice, contains('发送内容已变化'));
    expect(active.outgoing, isEmpty);
    expect(active.draftText, '已核对的文本');
    expect(active.files.single.offer.name, '核对后发送.bin');
    expect(peer.codes, isEmpty);

    await active.sendTo(endpoint, reviewedDraft: active.draftSnapshot);
    final job = active.outgoing.single;
    expect(job.results.map((receipt) => receipt.savedName), [
      '核对后发送.bin',
      '文本',
    ]);
    expect(job.results.every((receipt) => receipt.saved), isTrue);
    expect(await File('${peerRoot.path}/received/核对后发送.bin').readAsBytes(), [
      17,
      31,
    ]);
    expect(active.hasDraft, isFalse);
  }, skip: !Platform.isWindows);

  test('网络变化后旧确认不会向接用地址的已配对设备发送', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final original = _Peer(Directory('${root.path}/network-first'), '原设备');
    final replacement = _Peer(Directory('${root.path}/network-second'), '另一设备');
    addTearDown(original.service.close);
    addTearDown(replacement.service.close);
    final endpoint = await original.start();
    final otherEndpoint = await replacement.start();

    active.setText('发给原设备');
    await active.sendTo(endpoint);
    active.setText('先配对另一设备');
    await active.sendTo(otherEndpoint);
    expect(
      active.profile.paired.keys,
      containsAll([original.fingerprint, replacement.fingerprint]),
    );
    expect(original.bodies, ['发给原设备']);
    expect(replacement.bodies, ['先配对另一设备']);

    active.setText('切换时仍在草稿');
    final beforeSwitch = active.draftSnapshot;
    active.discovery.resetNetwork();
    await original.service.close();
    await replacement.service.close();
    expect(await replacement.start(port: endpoint.port), endpoint);
    await active.sendTo(endpoint, reviewedDraft: beforeSwitch);
    expect(active.notice, contains('网络状态已更新'));
    expect(active.outgoing, hasLength(2));
    expect(active.draftText, '切换时仍在草稿');
    expect(replacement.bodies, ['先配对另一设备']);

    await active.sendTo(endpoint, reviewedDraft: active.draftSnapshot);
    expect(active.outgoing.first.results.single.saved, isTrue);
    expect(active.outgoing.first.peer?.fingerprint, replacement.fingerprint);
    expect(replacement.bodies, ['先配对另一设备', '切换时仍在草稿']);
    expect(replacement.codes, hasLength(1));
  }, skip: !Platform.isWindows);

  test('首次发送记录写入失败保留草稿，恢复后仅移交已核对内容', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final peerRoot = Directory('${root.path}/initial-history-peer');
    final peer = _Peer(peerRoot, '接收设备');
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    final first = await File('${root.path}/首批.bin').writeAsBytes([5, 8]);
    final next = await File('${root.path}/下批.bin').writeAsBytes([13]);
    final history = Directory('${active.profile.support.path}\\sent');
    final obstruction = await File(history.path).writeAsString('保留');
    await drop([first.path]);
    active.setText('原草稿');
    final reviewed = active.draftSnapshot;

    await active.sendTo(endpoint, reviewedDraft: reviewed);
    expect(active.draftSnapshot.items, reviewed.items);
    expect(active.draftText, '原草稿');
    expect(active.canSendDraft, isTrue);
    expect(active.notice, contains('无法保存发送记录'));
    expect(active.outgoing, isEmpty);
    expect(peer.codes, isEmpty);
    expect(await obstruction.readAsString(), '保留');
    await obstruction.delete();

    final gate = _GatedDirectory(history);
    final selection = Completer<Map<String, Object>>();
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'pickFiles');
      return selection.future;
    });
    final sending = IOOverrides.runWithIOOverrides(
      () => active.sendTo(endpoint, reviewedDraft: reviewed),
      _DirectoryOverride(gate),
    );
    Future<void>? importing;
    try {
      await gate.started.future.timeout(const Duration(seconds: 5));
      expect(active.draftSnapshot.items, reviewed.items);
      expect(active.canSendDraft, isFalse);
      active.setText('下批文本');
      importing = active.chooseFiles();
      gate.release.complete();
      await sending;
      expect(active.importing, isTrue);
      expect(active.files, isEmpty);
      expect(active.draftText, '下批文本');
    } finally {
      if (!gate.release.isCompleted) gate.release.complete();
      selection.complete({
        'paths': [next.path],
        'unreadable': 0,
        'limited': 0,
      });
      await sending;
      await importing;
    }

    final saved = active.outgoing.single;
    expect(saved.items, reviewed.items);
    expect(saved.results.map((receipt) => receipt.savedName), ['首批.bin', '文本']);
    expect(await File('${peerRoot.path}/received/首批.bin').readAsBytes(), [
      5,
      8,
    ]);
    expect(await File('${peerRoot.path}/received/下批.bin').exists(), isFalse);
    expect(active.files.single.offer.name, '下批.bin');
    expect(active.draftText, '下批文本');
    expect(active.notice, isNull);
    expect(active.canSendDraft, isTrue);
    expect((await SendHistory(history).load()).jobs.single.id, saved.id);
  }, skip: !Platform.isWindows);

  test('写入初始发送记录期间换网会在连接前停止，核对后可重试', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final original = _Peer(
      Directory('${root.path}/history-route-first'),
      '原设备',
    );
    final replacement = _Peer(
      Directory('${root.path}/history-route-second'),
      '另一设备',
    );
    addTearDown(original.service.close);
    addTearDown(replacement.service.close);
    final endpoint = await original.start();
    final other = await replacement.start();
    active.setText('先与另一设备配对');
    await active.sendTo(other);
    expect(replacement.bodies, ['先与另一设备配对']);

    final history = Directory('${active.profile.support.path}\\sent');
    final gate = _GatedDirectory(history);
    const body = '这项内容不可沿用旧地址';
    active.setText(body);
    final sending = IOOverrides.runWithIOOverrides(
      () => active.sendTo(endpoint, reviewedDraft: active.draftSnapshot),
      _DirectoryOverride(gate),
    );
    try {
      await gate.started.future.timeout(const Duration(seconds: 5));
      expect(active.outgoing.first.peer, isNull);
      active.discovery.resetNetwork();
      await original.service.close();
      await replacement.service.close();
      expect(await replacement.start(port: endpoint.port), endpoint);
    } finally {
      gate.release.complete();
      await sending;
    }

    final interrupted = active.outgoing.first;
    expect(replacement.bodies, ['先与另一设备配对']);
    expect(interrupted.failure, contains('网络状态已更新'));
    expect(interrupted.peer, isNull);
    expect(interrupted.ended, isTrue);
    expect(interrupted.results, isEmpty);
    expect(interrupted.needsReceipt, isFalse);
    expect(interrupted.retryableItems.single.offer.kind, ItemKind.text);
    final restored = (await SendHistory(history).load()).jobs.first;
    expect(restored.id, interrupted.id);
    expect(restored.failure, interrupted.failure);
    expect(restored.needsReceipt, isFalse);

    await active.retry(interrupted, endpoint);
    expect(active.outgoing.first.results.single.saved, isTrue);
    expect(replacement.bodies, ['先与另一设备配对', body]);
    expect(replacement.codes, hasLength(1));
  }, skip: !Platform.isWindows);

  test('换网结束尚未核对的出站连接，已核对的重试仍能完成', () async {
    final active = model = await TransferModel.initialize();
    final waiting = Completer<PairApproval>();
    var confirmRetry = false;
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        if (confirmRetry) {
          active.respond(approval, true);
        } else if (!waiting.isCompleted) {
          waiting.complete(approval);
        }
      }
    });
    final peerRoot = Directory('${root.path}/switch-during-pairing');
    final journal = _PauseReceipt(Directory('${peerRoot.path}/receipts'), 1);
    final peer = _Peer(peerRoot, '接收设备', receiptJournal: journal);
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    const body = '重新核对后才能送达';
    active.setText(body);
    final sending = active.sendTo(endpoint);
    try {
      await waiting.future.timeout(const Duration(seconds: 5));
      expect(active.outgoing.first.peer, isNull);
      active.discovery.resetNetwork();
      await sending.timeout(const Duration(seconds: 3));
    } finally {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, false);
      }
      await sending;
    }

    final interrupted = active.outgoing.single;
    expect(interrupted.failure, contains('网络状态已更新'));
    expect(interrupted.peer, isNull);
    expect(interrupted.needsReceipt, isFalse);
    expect(active.profile.paired, isEmpty);
    expect(active.approvals, isEmpty);
    expect(peer.bodies, isEmpty);

    confirmRetry = true;
    final retrying = active.retry(interrupted, endpoint);
    try {
      await journal.paused.future.timeout(const Duration(seconds: 5));
      final retry = active.outgoing.first;
      expect(retry.peer?.fingerprint, peer.fingerprint);
      active.discovery.resetNetwork();
      expect(retry.cancellation.cancelled, isFalse);
    } finally {
      journal.release.complete();
      await retrying;
    }
    expect(peer.codes, hasLength(2));
    expect(peer.bodies, [body]);
    expect(active.outgoing.first.results.single.saved, isTrue);
  }, skip: !Platform.isWindows);

  test('Windows 打开当前接收目录并报告目录及资源管理器错误', () async {
    final folder = Directory('${root.path}\\接收目录, 空格');
    final active = model = await TransferModel.initialize();
    await folder.create();
    await active.profile.setDestination(folder);
    var denied = false;
    final openedPaths = <String>[];
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'openDirectory');
      openedPaths.add(call.arguments as String);
      if (denied) throw PlatformException(code: 'open_directory_failed');
      return null;
    });
    Future<void> open() =>
        active.platform.openDesktopDirectory(active.profile.destination);
    await open();
    expect(openedPaths, [folder.path]);

    denied = true;
    await expectLater(
      open(),
      throwsA(
        isA<TransferException>().having(
          (error) => error.message,
          'message',
          '无法在资源管理器打开接收目录',
        ),
      ),
    );
    await folder.rename('${folder.path}-旧目录');
    final occupant = await File(folder.path).writeAsString('保留');
    await expectLater(
      open(),
      throwsA(
        isA<TransferException>().having(
          (error) => error.message,
          'message',
          '接收目录不可访问，请检查保存位置',
        ),
      ),
    );
    expect(openedPaths, [folder.path, folder.path]);
    expect(await occupant.readAsString(), '保留');
  }, skip: !Platform.isWindows);

  test('Windows 查看接收文件时报告原文件已移动或被目录替换', () async {
    final folder = await Directory('${root.path}/接收, 目录').create();
    const name = '构建, 日志.txt';
    final original = await File('${folder.path}/$name').writeAsString('收到');
    final received = ReceivedFile(name, original.path);
    final bridge = PlatformBridge();
    final missing = throwsA(
      isA<TransferException>().having(
        (error) => error.message,
        'message',
        '接收文件已移动或删除',
      ),
    );

    await original.rename('${original.path}.moved');
    await expectLater(bridge.viewFile(received), missing);
    await Directory(received.source).create();
    await expectLater(bridge.viewFile(received), missing);
    await expectLater(
      bridge.viewFile(ReceivedFile(name, '${received.source}\u0000.txt')),
      throwsA(
        isA<TransferException>().having(
          (error) => error.message,
          'message',
          '无法在资源管理器定位接收文件',
        ),
      ),
    );
  }, skip: !Platform.isWindows);

  test('Windows 导入汇总原生省略、不可读和草稿超限的文件数', () async {
    final file = await File('${root.path}/构建.txt').writeAsString('内容');
    final longName = await File('${root.path}/${'长' * 74}.bin').create();
    final missing = '${root.path}/不存在.txt';
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'pickFiles');
      return {
        'paths': [file.path, longName.path, missing],
        'unreadable': 9,
        'limited': 12,
      };
    });
    final active = model = await TransferModel.initialize();
    await active.chooseFiles();
    expect(active.files.single.offer.name, '构建.txt');
    expect(active.notice, startsWith('23 项未添加'));
    expect(active.notice, contains('9 项未取得文件路径'));
    expect(active.notice, contains('1 项无法读取'));
    expect(active.notice, contains('1 项文件名不受支持'));
    expect(active.notice, contains('12 项超出本次导入的数量上限'));

    active.clearDraft();
    active.setText('本批文本');
    await drop([
      ...List<String>.filled(maxBatchItems, file.path),
      missing,
    ], skipped: 22);
    expect(active.draftCount, maxBatchItems);
    expect(active.files, hasLength(maxBatchItems - 1));
    expect(active.notice, startsWith('24 项未添加'));
    expect(active.notice, contains('1 项超出草稿的 128 项上限'));
  }, skip: !Platform.isWindows);

  test('Android 分享分别统计来源、文件名和容量限制', () async {
    final active = model = await TransferModel.initialize();
    var pending = true;
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'takeShare');
      if (!pending) return null;
      pending = false;
      return {
        'files': [
          {
            'source': 'content://fixture/capacity',
            'name': '上限.bin',
            'size': maxBatchBytes,
          },
          {
            'source': 'content://fixture/additional',
            'name': '额外.bin',
            'size': 1,
          },
          {
            'source': 'content://fixture/large',
            'name': '过大.bin',
            'size': maxBatchBytes + 1,
          },
          {
            'source': 'content://fixture/long-name',
            'name': '${'长' * 74}.bin',
            'size': 0,
          },
          {
            'source': 'content://fixture/no-size',
            'name': '不可读.bin',
            'size': -1,
          },
        ],
        'text': '一起分享的文本',
        'unreadable': 2,
        'limited': 3,
      };
    });
    await messenger.handlePlatformMessage(
      platform.name,
      platform.codec.encodeMethodCall(const MethodCall('shareReady')),
      null,
    );
    expect(active.files.single.offer.name, '上限.bin');
    expect(active.draftSize, maxBatchBytes);
    expect(active.draftText, isEmpty);
    expect(active.notice, startsWith('10 项未添加'));
    expect(active.notice, contains('3 项无法读取'));
    expect(active.notice, contains('3 项超出本次导入的数量上限'));
    expect(active.notice, contains('1 项文件名不受支持'));
    expect(active.notice, contains('1 项单个文件超过 64 GiB'));
    expect(active.notice, contains('2 项加入后会超过草稿的 64 GiB 上限'));
  }, skip: !Platform.isWindows);

  test('Windows 路径在正文打开时被替换又恢复，接收端仍保存选中版本', () async {
    final chosen = await Directory('${root.path}/选中目录').create();
    final alternate = await Directory('${root.path}/替换目录').create();
    final original = await File('${chosen.path}/构建.apk').writeAsString('old');
    await File('${alternate.path}/构建.apk').writeAsString('new');
    final source = _SwapPathOnOpen(original, alternate);
    final active = await IOOverrides.runWithIOOverrides(() async {
      final active = model = await TransferModel.initialize();
      await drop([source.path]);
      return active;
    }, _FileStatOverride([source]));
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final peerRoot = Directory('${root.path}/source-path-peer');
    final peer = _Peer(peerRoot, '接收设备');
    addTearDown(peer.service.close);
    await active.sendTo(await peer.start());
    expect(active.outgoing.single.results.single.saved, true);
    expect(
      await File('${peerRoot.path}/received/构建.apk').readAsString(),
      'old',
    );
  }, skip: !Platform.isWindows);

  test('Windows 源文件等长改写并恢复修改时间后仍只拒绝受影响条目', () async {
    final replaced = await File('${root.path}/构建.apk').writeAsString('old');
    final changedWhileReading = await File(
      '${root.path}/日志.log',
    ).writeAsString('old');
    final stable = await File('${root.path}/保留.bin').writeAsString('keep');
    final empty = await File('${root.path}/空.bin').create();
    final originalModified = DateTime.utc(2024, 1, 2, 3, 4, 5);
    await replaced.setLastModified(originalModified);
    await changedWhileReading.setLastModified(originalModified);
    final selectedBuild = await replaced.stat();
    final selectedLog = await changedWhileReading.stat();
    final bridge = PlatformBridge();
    final selection = await bridge.fromPaths([
      replaced.path,
      changedWhileReading.path,
      stable.path,
      empty.path,
    ]);
    final reading = selection.files[1];
    var edited = false;
    final editWhileReading = SendItem(reading.offer, () async* {
      await for (final bytes in reading.openRead()) {
        yield bytes;
        if (edited) continue;
        edited = true;
        await changedWhileReading.writeAsString('new');
        await changedWhileReading.setLastModified(originalModified);
      }
    });
    final sender = _Peer(
      Directory('${root.path}/source-change-sender'),
      '发送设备',
    );
    addTearDown(sender.service.close);
    final peerRoot = Directory('${root.path}/source-change-peer');
    final received = Directory('${peerRoot.path}/received');
    final peer = _Peer(peerRoot, '接收设备');
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    await replaced.writeAsString('new');
    await replaced.setLastModified(originalModified);

    Future<OutgoingTransfer> send(List<SendItem> items) async {
      final job = OutgoingTransfer(endpoint: endpoint, items: items);
      await sender.service.send(job, update: () {});
      return job;
    }

    final job = await send([
      selection.files.first,
      editWhileReading,
      ...selection.files.skip(2),
    ]);
    expect(await changedWhileReading.readAsString(), 'new');
    for (final (file, selected) in [
      (replaced, selectedBuild),
      (changedWhileReading, selectedLog),
    ]) {
      final current = await file.stat();
      expect(current.size, selected.size);
      expect(current.modified, selected.modified);
      expect(current.changed, selected.changed);
    }
    expect(job.results.map((item) => item.outcome), [
      ItemOutcome.source,
      ItemOutcome.source,
      ItemOutcome.saved,
      ItemOutcome.saved,
    ]);
    expect(await File('${received.path}/保留.bin').readAsString(), 'keep');
    expect(await File('${received.path}/空.bin').length(), 0);
    expect(await received.list().length, 2);

    final retry = job.prepareRetry(endpoint)!;
    await sender.service.send(retry, update: () {});
    expect(retry.results.map((item) => item.outcome), [
      ItemOutcome.source,
      ItemOutcome.source,
    ]);
    expect(await received.list().length, 2);

    final updated = await bridge.fromPaths([
      replaced.path,
      changedWhileReading.path,
    ]);
    final resent = await send(updated.files);
    expect(resent.results, hasLength(2));
    expect(resent.results.every((item) => item.saved), isTrue);
    expect(await File('${received.path}/构建.apk').readAsString(), 'new');
    expect(await File('${received.path}/日志.log').readAsString(), 'new');
    expect(await received.list().length, 4);
  }, skip: !Platform.isWindows);

  test('Windows 取消已暂停的读取会释放来源名额', () async {
    final file = await File('${root.path}/来源.bin').writeAsString('payload');
    final bridge = PlatformBridge();
    final imported = await bridge.fromPaths([file.path]);
    final source = imported.files.single;
    final first = StreamIterator(source.openRead());
    final second = StreamIterator(source.openRead());
    const limit = Duration(seconds: 5);
    try {
      expect(await first.moveNext().timeout(limit), true);
      expect(await second.moveNext().timeout(limit), true);
      await expectLater(
        source.openRead().first.timeout(limit),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'message',
            contains('仍在读取其他来源'),
          ),
        ),
      );

      await first.cancel().timeout(limit);
      final bytes = await source
          .openRead()
          .expand((chunk) => chunk)
          .toList()
          .timeout(limit);
      expect(utf8.decode(bytes), 'payload');
    } finally {
      await Future.wait([first.cancel(), second.cancel()]).timeout(limit);
    }
  }, skip: !Platform.isWindows);

  test('Windows 同批拖放可并行读取文件，结果仍按路径顺序加入', () async {
    final first = _DelayedStatFile(
      await File('${root.path}/第一份.txt').writeAsString('first'),
    );
    final middle = [
      for (var index = 1; index <= 3; index++)
        await File('${root.path}/中间 $index.txt').create(),
    ];
    final last = _DelayedStatFile(
      await File('${root.path}/最后一份.txt').writeAsString('last'),
    );
    await IOOverrides.runWithIOOverrides(() async {
      final active = model = await TransferModel.initialize();
      final importing = drop([
        first.path,
        for (final file in middle) file.path,
        last.path,
      ]);
      try {
        await first.started.future.timeout(const Duration(seconds: 2));
        await last.started.future.timeout(const Duration(seconds: 2));
        expect(first.release.isCompleted, isFalse);
        last.release.complete();
      } finally {
        first.release.complete();
        if (!last.release.isCompleted) last.release.complete();
        await importing;
      }
      expect(active.files.map((file) => file.offer.name), [
        '第一份.txt',
        '中间 1.txt',
        '中间 2.txt',
        '中间 3.txt',
        '最后一份.txt',
      ]);
      expect(active.importing, isFalse);
    }, _FileStatOverride([first, last]));
  }, skip: !Platform.isWindows);

  test('Windows 拖放跳过卡住的路径并限制未完成的文件查询', () async {
    final local = await File('${root.path}/本地构建.bin').writeAsBytes([17, 29]);
    final slow = _DelayedStatFile(
      await File('${root.path}/迟滞来源.bin').writeAsBytes([42]),
    );
    await runZoned(
      () => IOOverrides.runWithIOOverrides(() async {
        final active = model = await TransferModel.initialize();
        final importing = drop([slow.path, local.path]);
        try {
          await slow.started.future.timeout(const Duration(seconds: 4));
          await importing.timeout(const Duration(milliseconds: 750));
          expect(active.importing, isFalse);
          expect(active.canSendDraft, isTrue);
          expect(active.files.single.offer.name, '本地构建.bin');
          expect(active.notice, startsWith('1 项未添加'));
          expect(active.notice, contains('1 项读取超时'));
          expect(slow.release.isCompleted, isFalse);

          await drop(List.filled(5, slow.path));
          expect(slow.calls, 4);
          expect(active.notice, startsWith('5 项未添加'));
          expect(active.files, hasLength(1));
        } finally {
          slow.release.complete();
          await importing;
        }
        expect(active.files.single.offer.name, '本地构建.bin');

        active.clearDraft();
        await drop([...List.filled(maxBatchItems, local.path), slow.path]);
        expect(active.files, hasLength(maxBatchItems));
        expect(active.notice, startsWith('1 项未添加'));
        expect(slow.calls, 4);
      }, _FileStatOverride([slow])),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration >= const Duration(seconds: 2) &&
                      duration <= const Duration(seconds: 3)
                  ? const Duration(milliseconds: 100)
                  : duration,
              callback,
            ),
      ),
    );
  }, skip: !Platform.isWindows);

  test('热点地址按接口区分，快速重建时不会把旧快照当作常驻地址', () async {
    final gateway = InternetAddress('192.168.43.1');
    final existing = _NetworkInterface('ethernet', 3, [gateway]);
    final hotspot = _NetworkInterface('wlan0', 9, [gateway]);
    var interfaces = <NetworkInterface>[existing];
    final firstQuery = Completer<List<NetworkInterface>>();
    Completer<List<NetworkInterface>>? pending = firstQuery;
    final active = model = await TransferModel.initialize(
      listInterfaces: () => pending?.future ?? Future.value(interfaces),
    );
    addTearDown(() {
      if (pending case final query? when !query.isCompleted) {
        query.complete(interfaces);
      }
    });
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'startHotspot');
      return null;
    });
    Future<void> status(String state) async {
      final reply = await messenger.handlePlatformMessage(
        platform.name,
        platform.codec.encodeMethodCall(
          MethodCall('hotspot', {'state': state}),
        ),
        null,
      );
      expect(platform.codec.decodeEnvelope(reply!), isNull);
    }

    Future<void> waitForAddresses(int count) async {
      for (var attempt = 0; attempt < 100; attempt++) {
        if (active.discovery.addresses.length == count) return;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(active.discovery.addresses, hasLength(count));
    }

    await active.startHotspot();
    await status('starting');
    await status('ready');
    firstQuery.complete(interfaces);
    pending = null;
    await waitForAddresses(1);
    expect(active.hotspotAddresses, isEmpty);
    await status('idle');
    await waitForAddresses(1);

    await active.startHotspot();
    await status('starting');
    await status('stopping');
    interfaces = [existing, hotspot];
    await active.startHotspot();
    await status('queued');
    expect(active.hotspotAddresses, isEmpty);
    await status('starting');
    final readyQuery = Completer<List<NetworkInterface>>();
    pending = readyQuery;
    await status('ready');
    expect(active.discovery.addresses, isEmpty);
    expect(active.hotspotAddresses, isEmpty);
    readyQuery.complete(interfaces);
    pending = null;
    await waitForAddresses(2);
    expect(active.hotspotAddresses.single.interface, hotspot);
    expect(active.hotspotAddresses.single.endpoint.address, gateway);

    final restartQuery = Completer<List<NetworkInterface>>();
    pending = restartQuery;
    await status('idle');
    expect(active.discovery.addresses, isEmpty);
    expect(active.hotspotAddresses, isEmpty);
    await active.startHotspot();
    await status('starting');
    await status('ready');
    expect(active.hotspotAddresses, isEmpty);
    restartQuery.complete(interfaces);
    pending = null;
    await waitForAddresses(2);
    expect(active.hotspotAddresses.single.interface, hotspot);
  }, skip: !Platform.isWindows);

  test('热点地址消失或变得不唯一时清除最近连接设备', () async {
    final gateway = InternetAddress.loopbackIPv4;
    final ordinary = _NetworkInterface('ethernet', 3, [
      InternetAddress('192.168.1.5'),
    ]);
    final hotspot = _NetworkInterface('wlan0', 9, [gateway]);
    final duplicate = _NetworkInterface('ethernet2', 10, [gateway]);
    var interfaces = <NetworkInterface>[ordinary];
    final active = model = await TransferModel.initialize(
      listInterfaces: () async => interfaces,
    );
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'startHotspot');
      return null;
    });
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    Future<void> waitForAddresses(int count) async {
      for (var attempt = 0; attempt < 100; attempt++) {
        if (active.discovery.addresses.length == count) return;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(active.discovery.addresses, hasLength(count));
    }

    await waitForAddresses(1);
    await active.startHotspot();
    interfaces = [ordinary, hotspot];
    final response = await messenger.handlePlatformMessage(
      platform.name,
      platform.codec.encodeMethodCall(
        const MethodCall('hotspot', {'state': 'ready'}),
      ),
      null,
    );
    expect(platform.codec.decodeEnvelope(response!), isNull);
    await waitForAddresses(2);

    final peer = _Peer(Directory('${root.path}/hotspot-peer'), '测试电脑');
    final endpoint = await peer.start();
    addTearDown(peer.service.close);
    Future<void> sendOverHotspot(String text) async {
      active.setText(text);
      await active.sendTo(endpoint);
      expect(active.outgoing.first.results.single.saved, isTrue);
      expect(active.hotspotPeer, '测试电脑');
    }

    await sendOverHotspot('热点发出这份文本');
    interfaces = [ordinary];
    await active.discovery.refresh();
    await waitForAddresses(1);
    expect(active.hotspotPeer, isNull);

    interfaces = [ordinary, hotspot];
    await active.discovery.refresh();
    await waitForAddresses(2);
    expect(active.hotspotPeer, isNull);
    await sendOverHotspot('设备重新经过热点连接');
    interfaces = [ordinary, hotspot, duplicate];
    await active.discovery.refresh();
    await waitForAddresses(3);
    expect(active.hotspotPeer, isNull);
  }, skip: !Platform.isWindows);

  test('启动清理挂起时可收发，恢复后只清理启动前的暂存', () async {
    final destination = Directory('${root.path}/received');
    final registry = Directory('${root.path}/receive-partials');
    final partials = ReceivePartials(registry);
    final stale = await partials.create(destination);
    expect(await partials.cleanupCandidates(), hasLength(1));
    final unrelated = await File(
      '${destination.path}/.zero-${newJobId()}.part',
    ).writeAsString('不属于此应用的文件');
    final cleanup = _GatedDirectory(destination);
    final initialized = IOOverrides.runWithIOOverrides(
      TransferModel.initialize,
      _DirectoryOverride(cleanup),
    );
    final resumeFile = Completer<void>();
    Future<void>? sending;
    try {
      await cleanup.started.future.timeout(const Duration(seconds: 5));
      final active = model = await initialized.timeout(
        const Duration(seconds: 2),
      );
      expect(active.profile.support.path, root.path);
      await active.setReceive(true);
      active.addListener(() {
        for (final approval in active.approvals.toList()) {
          active.respond(approval, true);
        }
      });
      final peer = _Peer(Directory('${root.path}/cleanup-peer'), '验证设备');
      addTearDown(peer.service.close);
      final remote = await peer.start();
      final local = Endpoint(InternetAddress.loopbackIPv4, active.port);
      active.setText('清理期间从本机发送的文本');
      await active.sendTo(remote);
      expect(active.outgoing.single.results.single.saved, isTrue);
      final text = OutgoingTransfer(
        endpoint: local,
        items: [SendItem.text('清理期间接收的文本')],
      );
      await peer.service.send(text, update: () {});
      expect(text.results.single.saved, isTrue);
      expect(active.incoming?.received.single.text, '清理期间接收的文本');

      final sourceStarted = Completer<void>();
      final file = OutgoingTransfer(
        endpoint: local,
        items: [
          SendItem(const ItemOffer(ItemKind.file, '正在接收.bin', 1), () async* {
            sourceStarted.complete();
            await resumeFile.future;
            yield [89];
          }),
        ],
      );
      sending = peer.service.send(file, update: () {});
      await sourceStarted.future.timeout(const Duration(seconds: 3));
      File? activeStage;
      for (var attempt = 0; attempt < 100 && activeStage == null; attempt++) {
        final files = await destination.list().toList();
        activeStage = files
            .whereType<File>()
            .where(
              (file) =>
                  partialFilePattern.hasMatch(file.uri.pathSegments.last) &&
                  file.uri.pathSegments.last != stale.uri.pathSegments.last &&
                  file.uri.pathSegments.last != unrelated.uri.pathSegments.last,
            )
            .firstOrNull;
        if (activeStage == null) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(activeStage, isNotNull);
      expect(cleanup.release.isCompleted, isFalse);
      final cleaned = Completer<void>();
      active.addListener(() {
        if (!cleaned.isCompleted &&
            (active.notice?.startsWith('上次接收已中断') ?? false)) {
          cleaned.complete();
        }
      });
      cleanup.release.complete();
      await cleaned.future.timeout(const Duration(seconds: 3));
      expect(await stale.exists(), isFalse);
      expect(await activeStage!.exists(), isTrue);
      expect(
        await File(
          '${registry.path}/${activeStage.uri.pathSegments.last}.json',
        ).exists(),
        isTrue,
      );
      expect(await unrelated.readAsString(), '不属于此应用的文件');
      resumeFile.complete();
      await sending;
      expect(file.results.single.saved, isTrue);
      expect(await File('${destination.path}/正在接收.bin').readAsBytes(), [89]);
      expect(await registry.list().isEmpty, isTrue);
    } finally {
      if (!cleanup.release.isCompleted) cleanup.release.complete();
      if (!resumeFile.isCompleted) resumeFile.complete();
      model ??= await initialized;
      await sending;
    }
  }, skip: !Platform.isWindows);

  test('Windows 窗口失焦并隐藏后仍能接收新传输', () async {
    final active = model = await TransferModel.initialize();
    await active.setReceive(true);
    active.addListener(() {
      for (final approval in active.approvals.toList()) {
        active.respond(approval, true);
      }
    });
    final peer = _Peer(Directory('${root.path}/sender'), '发送设备');
    addTearDown(peer.service.close);
    active.didChangeAppLifecycleState(AppLifecycleState.inactive);
    active.didChangeAppLifecycleState(AppLifecycleState.hidden);

    const text = 'Windows 窗口隐藏后接收';
    final job = OutgoingTransfer(
      endpoint: Endpoint(InternetAddress.loopbackIPv4, active.port),
      items: [SendItem.text(text)],
    );
    await peer.service.send(job, update: () {});
    expect(job.failure, isNull);
    expect(job.results.single.saved, isTrue);
    expect(active.incoming?.received.single.text, text);
  }, skip: !Platform.isWindows);

  test('解除配对立即拒绝该设备正在等待的接收申请', () async {
    final active = model = await TransferModel.initialize();
    await active.setReceive(true);
    final revoked = _Peer(Directory('${root.path}/revoked'), '待解除设备');
    final remaining = _Peer(Directory('${root.path}/remaining'), '保留设备');
    addTearDown(revoked.service.close);
    addTearDown(remaining.service.close);
    final endpoint = Endpoint(InternetAddress.loopbackIPv4, active.port);
    final waiting = Completer<ReceiveApproval>();
    var hold = false;
    active.addListener(() {
      for (final approval in active.approvals.toList()) {
        if (hold &&
            approval is ReceiveApproval &&
            approval.job.peer.fingerprint == revoked.fingerprint) {
          if (!waiting.isCompleted) waiting.complete(approval);
        } else {
          active.respond(approval, true);
        }
      }
    });

    Future<void> sendText(_Peer peer, String body) async {
      final job = OutgoingTransfer(
        endpoint: endpoint,
        items: [SendItem.text(body)],
      );
      await peer.service.send(job, update: () {});
      expect(job.results.single.saved, isTrue);
    }

    await sendText(revoked, '先配对待解除设备');
    await sendText(remaining, '保留另一个已配对设备');
    hold = true;
    var opens = 0;
    final job = OutgoingTransfer(
      endpoint: endpoint,
      items: [
        SendItem(const ItemOffer(ItemKind.file, '等待批准.bin', 1), () {
          opens++;
          return Stream.value([19]);
        }),
      ],
    );
    final sending = revoked.service.send(job, update: () {});
    try {
      final pending = await waiting.future.timeout(const Duration(seconds: 3));
      expect(active.approvals, contains(pending));
      await active.forget(revoked.fingerprint);
      await sending.timeout(const Duration(seconds: 2));
      expect(active.approvals, isEmpty);
      expect(job.failure, '对方拒绝了本批传输');
      expect(opens, 0);
      expect(active.profile.paired.keys, [remaining.fingerprint]);
      final receipts = ReceiptJournal(Directory('${root.path}/receipts'));
      expect(await receipts.find(revoked.fingerprint, job.id), isNull);
      expect(await File('${root.path}/received/等待批准.bin').exists(), isFalse);

      await sendText(remaining, '解除其他设备后立即接收');
      expect(remaining.codes, hasLength(1));
      expect(active.incoming?.received.single.text, '解除其他设备后立即接收');
    } finally {
      for (final approval in active.approvals.toList()) {
        active.respond(approval, false);
      }
      await sending;
    }
  }, skip: !Platform.isWindows);

  test('关闭接收会取消等待核对的入站配对，恢复后必须重新核对', () async {
    final active = model = await TransferModel.initialize();
    await active.setReceive(true);
    final peer = _Peer(Directory('${root.path}/pair-paused'), '首次连接设备');
    addTearDown(peer.service.close);
    final endpoint = Endpoint(InternetAddress.loopbackIPv4, active.port);
    final waiting = Completer<void>();
    var allow = false;
    active.addListener(() {
      for (final approval in active.approvals.toList()) {
        if (allow) {
          active.respond(approval, true);
        } else if (approval is PairApproval && !waiting.isCompleted) {
          waiting.complete();
        }
      }
    });

    final first = OutgoingTransfer(
      endpoint: endpoint,
      items: [SendItem.text('停用时不接收')],
    );
    final sending = peer.service.send(first, update: () {});
    try {
      await waiting.future.timeout(const Duration(seconds: 3));
      await active.setReceive(false);
      await sending.timeout(const Duration(seconds: 2));
      expect(first.failure, anyOf('连接中断', '配对连接已取消'));
      expect(active.approvals, isEmpty);
      expect(active.profile.paired, isEmpty);
      expect(active.incoming, isNull);

      allow = true;
      await active.setReceive(true);
      final retry = OutgoingTransfer(
        endpoint: endpoint,
        items: [SendItem.text('重新核对后接收')],
      );
      await peer.service.send(retry, update: () {});
      expect(peer.codes, hasLength(2));
      expect(retry.results.single.saved, isTrue);
      expect(active.incoming?.received.single.text, '重新核对后接收');
    } finally {
      for (final approval in active.approvals.toList()) {
        active.respond(approval, false);
      }
      await sending;
    }
  }, skip: !Platform.isWindows);

  test('暂停接收会结束正在预检的批次，底层查询期间恢复接收文本', () async {
    final directory = Directory('${root.path}/received');
    final gate = _GatedDirectory(directory, hold: false);
    final active = await IOOverrides.runWithIOOverrides(
      TransferModel.initialize,
      _DirectoryOverride(gate),
    );
    model = active;
    await active.setReceive(true);
    active.addListener(() {
      for (final approval in active.approvals.toList()) {
        active.respond(approval, true);
      }
    });
    final peer = _Peer(Directory('${root.path}/preflight-paused'), '文件发送端');
    addTearDown(peer.service.close);
    final endpoint = Endpoint(InternetAddress.loopbackIPv4, active.port);
    var sourceOpens = 0;
    final file = SendItem(const ItemOffer(ItemKind.file, '预检恢复.bin', 1), () {
      sourceOpens++;
      return Stream.value([53]);
    });

    Future<OutgoingTransfer> send(SendItem item) async {
      final job = OutgoingTransfer(endpoint: endpoint, items: [item]);
      await peer.service.send(job, update: () {});
      return job;
    }

    gate.hold = true;
    final sending = send(file);
    try {
      await gate.started.future.timeout(const Duration(seconds: 3));
      expect(active.incoming?.phase, '正在检查接收目录');
      final id = active.incoming!.id;
      await active.setReceive(false);
      final cancelled = await sending.timeout(const Duration(seconds: 2));
      expect(cancelled.failure, '对方取消了传输');
      expect(sourceOpens, 0);
      expect(active.approvals, isEmpty);
      final receipts = ReceiptJournal(Directory('${root.path}/receipts'));
      expect(await receipts.find(peer.fingerprint, id), isNull);

      await active.setReceive(true);
      final busy = await send(file);
      expect(busy.failure, '对方接收目录仍在检查，请稍后重试');
      const body = '底层预检挂起时仍可接收纯文本';
      expect((await send(SendItem.text(body))).results.single.saved, isTrue);
      expect(active.incoming?.received.single.text, body);
      expect(sourceOpens, 0);

      gate.release.complete();
      for (var attempt = 0; ; attempt++) {
        final recovered = await send(file);
        if (recovered.failure == null || attempt == 15) {
          expect(recovered.failure, isNull);
          expect(recovered.results.single.saved, isTrue);
          break;
        }
        expect(recovered.failure, '对方接收目录仍在检查，请稍后重试');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(sourceOpens, 1);
      expect(await File('${directory.path}/预检恢复.bin').readAsBytes(), [53]);
    } finally {
      if (!gate.release.isCompleted) gate.release.complete();
      await sending;
    }
  }, skip: !Platform.isWindows);

  test('接收回执目录失效时仍可启动和发送，恢复目录后可再次接收', () async {
    final obstruction = await File('${root.path}/receipts').writeAsString('保留');
    final active = model = await TransferModel.initialize();
    expect(active.notice, contains('无法读取接收回执'));
    expect(active.recoveredIncoming, isNull);
    active.addListener(() {
      for (final approval in active.approvals.toList()) {
        active.respond(approval, true);
      }
    });

    final peer = _Peer(Directory('${root.path}/journal-peer'), '测试设备');
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    active.setText('接收记录异常时仍可发送');
    await active.sendTo(endpoint);
    expect(active.outgoing.single.results.single.saved, isTrue);
    expect(peer.bodies, ['接收记录异常时仍可发送']);

    await active.setReceive(true);
    var opened = 0;
    final source = SendItem(const ItemOffer(ItemKind.file, '测试.bin', 2), () {
      opened++;
      return Stream.value([11, 17]);
    });
    Future<OutgoingTransfer> sendFile() async {
      final job = OutgoingTransfer(
        endpoint: Endpoint(InternetAddress.loopbackIPv4, active.port),
        items: [source],
      );
      await peer.service.send(job, update: () {});
      return job;
    }

    final rejected = await sendFile();
    expect(rejected.failure, '对方无法写入接收位置');
    expect(opened, 0);
    final saved = File('${root.path}/received/测试.bin');
    expect(await saved.exists(), isFalse);
    final retained = await obstruction.rename('${root.path}/saved-obstruction');
    await Directory(obstruction.path).create();
    final accepted = await sendFile();
    expect(opened, 1);
    expect(accepted.results.single.saved, isTrue);
    expect(await saved.readAsBytes(), [11, 17]);
    expect(await retained.readAsString(), '保留');
  }, skip: !Platform.isWindows);

  test('下一项等待回执时，重新读取发送历史保留已确认的首项', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final peerRoot = Directory('${root.path}/checkpoint-peer');
    final journal = _PauseReceipt(Directory('${peerRoot.path}/receipts'), 2);
    final peer = _Peer(peerRoot, '接收设备', receiptJournal: journal);
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    final file = await File('${root.path}/已确认.bin').writeAsBytes([11, 29]);
    await drop([file.path]);
    active.setText('当前仍在等待回执的正文');
    final sending = active.sendTo(endpoint);
    final history = SendHistory(
      Directory('${active.profile.support.path}/sent'),
    );
    try {
      await journal.paused.future.timeout(const Duration(seconds: 5));
      final current = active.outgoing.single;
      final restored = (await history.load()).jobs.single;
      expect(current.ended, isFalse);
      expect(restored.id, current.id);
      expect(restored.peer?.fingerprint, peer.fingerprint);
      expect(restored.needsReceipt, isTrue);
      expect(restored.results.map((item) => item.savedName), ['已确认.bin']);
      expect(restored.onlyNextUnconfirmed, isTrue);
      expect(restored.results.single.digest, current.results.single.digest);
      expect(restored.items, isEmpty);
    } finally {
      journal.release.complete();
      await sending;
    }
    final completed = (await history.load()).jobs.single;
    expect(completed.needsReceipt, isFalse);
    expect(completed.failure, isNull);
    expect(completed.results.map((item) => item.savedName), ['已确认.bin', '文本']);
  }, skip: !Platform.isWindows);

  test('本机回执写入失败时停止批次，恢复存储后仅重试未送达项', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final peerRoot = Directory('${root.path}/write-failure-peer');
    final journal = _PauseReceipt(Directory('${peerRoot.path}/receipts'), 1);
    final peer = _Peer(peerRoot, '接收设备', receiptJournal: journal);
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    final first = await File('${root.path}/首项.bin').writeAsBytes([11, 29]);
    final second = await File('${root.path}/次项.bin').writeAsBytes([42]);
    await drop([first.path, second.path]);
    final sending = active.sendTo(endpoint);
    final sentPath = '${active.profile.support.path}/sent';
    Directory? savedHistory;
    final obstruction = File(sentPath);
    try {
      await journal.paused.future.timeout(const Duration(seconds: 5));
      savedHistory = await Directory(sentPath).rename('$sentPath-backup');
      await obstruction.writeAsString('回执目录故障测试');
      journal.release.complete();
      await sending;
      final job = active.outgoing.single;
      expect(job.results.map((item) => item.savedName), ['首项.bin']);
      expect(job.failure, contains('无法保存发送记录'));
      expect(job.needsReceipt, isFalse);
      expect(job.retryableItems.single.offer.name, '次项.bin');
      final recovered = (await SendHistory(savedHistory).load()).jobs.single;
      expect(recovered.needsReceipt, isTrue);
      expect(recovered.onlyNextUnconfirmed, isTrue);
      expect(recovered.results, isEmpty);

      await active.retry(job, endpoint);
      expect(active.outgoing, [job]);
      expect(active.notice, contains('无法保存发送记录'));
      expect(job.retriedCount, 0);
      expect(job.retryableItems.single.offer.name, '次项.bin');
      expect((await SendHistory(savedHistory).load()).jobs.single.id, job.id);
    } finally {
      if (!journal.release.isCompleted) journal.release.complete();
      await sending;
      if (savedHistory != null) {
        if (await obstruction.exists()) await obstruction.delete();
        await savedHistory.rename(sentPath);
      }
    }
    final received = Directory('${peerRoot.path}/received');
    expect(await File('${received.path}/次项.bin').exists(), isFalse);
    final interrupted = active.outgoing.single;
    await active.retry(interrupted, endpoint);
    final retry = active.outgoing.first;
    expect(retry.results.single.savedName, '次项.bin');
    expect(active.notice, isNull);
    expect(interrupted.wasRetried(0), isFalse);
    expect(interrupted.wasRetried(1), isTrue);
    expect(interrupted.retryableItems, isEmpty);
    final restored = (await SendHistory(Directory(sentPath)).load()).jobs;
    expect(restored.map((job) => job.id), [retry.id, interrupted.id]);
    expect(restored.last.wasRetried(1), isTrue);
    expect(await received.list().length, 2);
    expect(await File('${received.path}/首项.bin').readAsBytes(), [11, 29]);
    expect(await File('${received.path}/次项.bin').readAsBytes(), [42]);
  }, skip: !Platform.isWindows);

  test('查询回执写入历史失败时保留待核对状态，恢复后可重新查询', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final peerRoot = Directory('${root.path}/query-peer');
    final journal = _PauseReceipt(Directory('${peerRoot.path}/receipts'), 2);
    final peer = _Peer(peerRoot, '接收设备', receiptJournal: journal);
    addTearDown(peer.service.close);
    final endpoint = await peer.start();
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final queryPort = reservation.port;
    await reservation.close();

    final file = await File('${root.path}/已收到.bin').writeAsBytes([11, 29]);
    await drop([file.path]);
    active.setText('接收端保存但发送端尚无回执');
    final sending = active.sendTo(endpoint);
    try {
      await journal.paused.future.timeout(const Duration(seconds: 5));
      active.outgoing.single.cancellation.cancel();
      await sending;
    } finally {
      journal.release.complete();
      await sending;
    }
    await peer.service.close();
    final job = active.outgoing.single;
    expect(job.needsReceipt, isTrue);
    expect(job.onlyNextUnconfirmed, isTrue);
    expect(job.results.single.savedName, '已收到.bin');
    expect(
      (await journal.find(
        active.profile.identity.key.fingerprint,
        job.id,
      ))?.complete,
      isTrue,
    );
    final failure = job.failure;
    final newEndpoint = await peer.start(port: queryPort);

    final sentPath = '${active.profile.support.path}/sent';
    final backup = await Directory(sentPath).rename('$sentPath-backup');
    final obstruction = File(sentPath);
    try {
      await obstruction.writeAsString('模拟回执历史不可写');
      await expectLater(
        active.query(job, newEndpoint),
        throwsA(
          isA<TransferException>().having(
            (error) => error.message,
            'message',
            contains('无法保存发送记录'),
          ),
        ),
      );
      expect(job.endpoint, endpoint);
      expect(job.needsReceipt, isTrue);
      expect(job.onlyNextUnconfirmed, isTrue);
      expect(job.results.single.savedName, '已收到.bin');
      expect(job.failure, failure);
      final onDisk = (await SendHistory(backup).load()).jobs.single;
      expect(onDisk.needsReceipt, isTrue);
      expect(onDisk.endpoint, endpoint);
      expect(onDisk.results.single.digest, job.results.single.digest);
    } finally {
      if (await obstruction.exists()) {
        await obstruction.rename('$sentPath-obstruction');
      }
      await backup.rename(sentPath);
    }

    await active.query(job, newEndpoint);
    expect(job.endpoint, newEndpoint);
    expect(job.needsReceipt, isFalse);
    expect(job.onlyNextUnconfirmed, isFalse);
    expect(job.failure, isNull);
    final recovered = (await SendHistory(
      Directory(sentPath),
    ).load()).jobs.single;
    expect(recovered.endpoint, newEndpoint);
    expect(recovered.needsReceipt, isFalse);
    expect(
      recovered.results.map((item) => item.digest),
      job.results.map((item) => item.digest),
    );
    expect(recovered.results.map((item) => item.savedName), ['已收到.bin', '文本']);
    expect(await Directory('${peerRoot.path}/received').list().length, 1);
  }, skip: !Platform.isWindows);

  test('已离线的附近卡片保留文件和文本草稿', () async {
    final active = model = await TransferModel.initialize();
    final fixture = await File('${root.path}/待发送.bin').writeAsBytes([1, 2]);
    await drop([fixture.path]);
    active.setText('等待选择接收设备');
    final reviewed = active.draftSnapshot;
    await active.sendTo(
      Endpoint(InternetAddress.loopbackIPv4, 47591),
      nearbyId: newJobId(),
      reviewedDraft: reviewed,
    );
    expect(active.outgoing, isEmpty);
    expect(active.files.single.offer.name, '待发送.bin');
    expect(active.draftText, '等待选择接收设备');
    expect(active.notice, contains('无法核对所选附近设备'));
  }, skip: !Platform.isWindows);

  test('通过新地址查到回执后，手动发送仍校验该地址的原设备', () async {
    final active = model = await TransferModel.initialize();
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        active.respond(approval, true);
      }
    });
    final peerRoot = Directory('${root.path}/moved-receipt-peer');
    final journal = _PauseReceipt(Directory('${peerRoot.path}/receipts'), 1);
    final original = _Peer(peerRoot, '原接收设备', receiptJournal: journal);
    final replacement = _Peer(
      Directory('${root.path}/query-replacement'),
      '接用地址的设备',
    );
    addTearDown(original.service.close);
    addTearDown(replacement.service.close);
    final previous = await original.start();
    final other = await replacement.start();
    active.setText('另一设备此前已配对');
    await active.sendTo(other);
    expect(replacement.bodies, ['另一设备此前已配对']);

    const body = '原接收设备已保存，等待查询核对';
    active.setText(body);
    final sending = active.sendTo(previous);
    try {
      await journal.paused.future.timeout(const Duration(seconds: 5));
      active.outgoing.first.cancellation.cancel();
      await sending;
    } finally {
      journal.release.complete();
      await sending;
    }
    final interrupted = active.outgoing.first;
    expect(interrupted.needsReceipt, isTrue);
    expect(interrupted.results, isEmpty);
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final newPort = reservation.port;
    await reservation.close();
    await original.service.close();
    expect(original.bodies, [body]);
    final moved = await original.start(port: newPort);
    await active.query(interrupted, moved);
    expect(interrupted.endpoint, moved);
    expect(interrupted.results.single.saved, isTrue);
    expect(interrupted.needsReceipt, isFalse);

    await original.service.close();
    await replacement.service.close();
    expect(await replacement.start(port: moved.port), moved);
    active.setText('这段文字只能发给查询回执的设备');
    await active.sendTo(moved);
    final blocked = active.outgoing.first;
    expect(replacement.bodies, ['另一设备此前已配对']);
    expect(blocked.expectedFingerprint, original.fingerprint);
    expect(blocked.peerIdentityChanged, isTrue);
    expect(blocked.results, isEmpty);
    expect(original.bodies, [body]);
  }, skip: !Platform.isWindows);

  test('地址换了已配对的设备，新任务需双端核对，旧任务仍固定原身份', () async {
    final active = model = await TransferModel.initialize();
    final codes = <String>[];
    var accept = true;
    active.addListener(() {
      for (final approval
          in active.approvals.whereType<PairApproval>().toList()) {
        codes.add(approval.code);
        active.respond(approval, accept);
      }
    });
    final original = _Peer(Directory('${root.path}/original'), '原设备');
    final replacement = _Peer(Directory('${root.path}/replacement'), '接用地址的设备');
    addTearDown(original.service.close);
    addTearDown(replacement.service.close);
    final oldAddress = await original.start();
    final otherAddress = await replacement.start();

    Future<OutgoingTransfer> send(Endpoint endpoint, String body) async {
      active.setText(body);
      await active.sendTo(endpoint);
      return active.outgoing.first;
    }

    expect((await send(oldAddress, '原设备收到')).results.single.saved, true);
    expect((await send(otherAddress, '接用地址的设备已配对')).results.single.saved, true);
    expect(codes, [original.codes.single, replacement.codes.single]);
    await original.service.close();
    await replacement.service.close();
    expect(await replacement.start(port: oldAddress.port), oldAddress);

    const originalText = '原任务禁止换目标\n保留原文';
    final file = await File('${root.path}/原文件.bin').writeAsBytes([5, 9, 11]);
    await drop([file.path]);
    final mismatch = await send(oldAddress, originalText);
    expect(
      mismatch.expectedFingerprint,
      original.fingerprint,
      reason: mismatch.failure,
    );
    expect(mismatch.peerIdentityChanged, true, reason: mismatch.failure);
    expect(mismatch.results, isEmpty);
    active.setText('另一份草稿的文字');
    expect(
      () => active.addToDraft(mismatch),
      throwsA(isA<TransferException>()),
    );
    expect(active.draftText, '另一份草稿的文字');
    expect(active.files, isEmpty);
    active.clearDraft();

    await active.retry(mismatch, oldAddress);
    final pinned = active.outgoing.first;
    expect(pinned.expectedFingerprint, original.fingerprint);
    expect(pinned.results, isEmpty);
    expect(replacement.bodies, ['接用地址的设备已配对']);
    expect(codes, hasLength(2));

    accept = false;
    final declined = await send(oldAddress, '取消重新核对');
    expect(declined.requirePairing, true);
    expect(declined.results, isEmpty);
    expect(replacement.bodies, hasLength(1));
    expect(codes.last, replacement.codes.last);
    expect(replacement.codes, hasLength(2));

    accept = true;
    active.addToDraft(pinned);
    active.addToDraft(pinned);
    expect(active.files.single, same(pinned.items.first));
    expect(active.draftText, originalText);
    expect(codes, hasLength(3));
    await active.sendTo(oldAddress, reviewedDraft: active.draftSnapshot);
    final fresh = active.outgoing.first;
    expect(fresh.results.map((item) => item.savedName), ['原文件.bin', '文本']);
    expect(
      await File('${root.path}/replacement/received/原文件.bin').readAsBytes(),
      [5, 9, 11],
    );
    expect(fresh.peer?.fingerprint, replacement.fingerprint);
    expect(codes.last, replacement.codes.last);
    expect(replacement.codes, hasLength(3));
    expect((await send(oldAddress, '后续继续使用新身份')).results.single.saved, true);
    expect(replacement.codes, hasLength(3));
    expect(replacement.bodies, ['接用地址的设备已配对', originalText, '后续继续使用新身份']);
  }, skip: !Platform.isWindows);
}

final class _FileStatOverride extends IOOverrides {
  _FileStatOverride(List<File> targets)
    : _targets = {for (final target in targets) target.path: target};

  final Map<String, File> _targets;

  @override
  File createFile(String path) => _targets[path] ?? super.createFile(path);
}

class _SwapPathOnOpen implements File {
  _SwapPathOnOpen(this.selected, this.alternate);

  final File selected;
  final Directory alternate;

  @override
  String get path => selected.path;

  @override
  Future<FileStat> stat() => selected.stat();

  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    final parent = selected.parent;
    final original = await parent.rename('${parent.path}.original');
    try {
      final replacement = await alternate.rename(parent.path);
      try {
        yield* selected.openRead(start, end);
      } finally {
        await replacement.rename(alternate.path);
      }
    } finally {
      await original.rename(parent.path);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedStatFile implements File {
  _DelayedStatFile(this.real);

  final File real;
  final started = Completer<void>();
  final release = Completer<void>();
  int calls = 0;

  @override
  String get path => real.path;

  @override
  Future<FileStat> stat() async {
    calls++;
    if (!started.isCompleted) started.complete();
    await release.future;
    return real.stat();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _DirectoryOverride extends IOOverrides {
  _DirectoryOverride(this.target);

  final _GatedDirectory target;
  final _originalZone = Zone.current;

  @override
  Directory createDirectory(String path) =>
      path == target.path ? target : super.createDirectory(path);

  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      _originalZone.run(
        () => FileSystemEntity.type(path, followLinks: followLinks),
      );
}

class _GatedDirectory implements Directory {
  _GatedDirectory(this.real, {this.hold = true});

  final Directory real;
  final started = Completer<void>();
  final release = Completer<void>();
  bool hold;

  @override
  String get path => real.path;

  @override
  Future<Directory> create({bool recursive = false}) async {
    if (hold && !started.isCompleted) {
      started.complete();
      await release.future;
    }
    return real.create(recursive: recursive);
  }

  @override
  Future<String> resolveSymbolicLinks() => real.resolveSymbolicLinks();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PauseReceipt extends ReceiptJournal {
  _PauseReceipt(super.directory, this.itemCount);

  final int itemCount;
  final paused = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> save(
    String fingerprint,
    BatchReceipt receipt, {
    List<ItemOffer> offers = const [],
    Map<int, String> savedLocations = const {},
    String? publishingLocation,
    bool preserveHistoryOrder = false,
  }) async {
    if (!paused.isCompleted &&
        receipt.items.length == itemCount &&
        receipt.publishing != true) {
      paused.complete();
      await release.future;
    }
    await super.save(
      fingerprint,
      receipt,
      offers: offers,
      savedLocations: savedLocations,
      publishingLocation: publishingLocation,
      preserveHistoryOrder: preserveHistoryOrder,
    );
  }
}

class _Peer {
  _Peer(Directory root, String name, {ReceiptJournal? receiptJournal}) {
    final destination = ReceivedFiles(
      Directory('${root.path}/received'),
      (_) => maxBatchBytes,
      ReceivePartials(Directory('${root.path}/partials')),
    );
    service = TransferService(
      PairingProtocol(
        identity: _identity,
        name: () => name,
        isPaired: _trusted.contains,
        remember: (peer) async {
          _trusted.add(peer.fingerprint);
        },
        ask: (_, code) {
          codes.add(code);
          return UserDecision(dismiss: () {})..resolve(true);
        },
      ),
      Receiver(
        available: () => true,
        autoAccept: _trusted.contains,
        destination: () => destination,
        ask: (_) =>
            throw StateError('Paired fixture should receive automatically'),
        update: (job) {
          if (!job.ended) return;
          for (final item in job.received) {
            if (item.text case final String body) bodies.add(body);
          }
        },
        onAuthenticated: (_, _) {},
      ),
      receiptJournal ?? ReceiptJournal(Directory('${root.path}/receipts')),
    );
  }

  final _identity = DeviceIdentity.generate();
  final _trusted = <String>{};
  final codes = <String>[];
  final bodies = <String>[];
  late final TransferService service;

  String get fingerprint => _identity.key.fingerprint;

  Future<Endpoint> start({int port = 0}) async {
    final address = InternetAddress.loopbackIPv4;
    await service.start(address: address, port: port);
    return Endpoint(address, service.port!);
  }
}

class _NetworkInterface implements NetworkInterface {
  const _NetworkInterface(this.name, this.index, this.addresses);

  @override
  final String name;
  @override
  final int index;
  @override
  final List<InternetAddress> addresses;
}
