import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:zero_fish_inner_transfer/core/models.dart';
import 'package:zero_fish_inner_transfer/core/receive_partials.dart';
import 'package:zero_fish_inner_transfer/core/received_files.dart';

void main() {
  late Directory sandbox;
  late Directory registry;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('zero-receive-partials-');
    addTearDown(() => sandbox.delete(recursive: true));
    registry = Directory(p.join(sandbox.path, 'owned'));
  });

  ReceivedFiles destination(String name) => ReceivedFiles(
    Directory(p.join(sandbox.path, name)),
    (_) => maxBatchBytes,
    ReceivePartials(registry),
  );

  test('恢复接收目录时只清理该目录已登记的暂存文件', () async {
    final first = destination('接收目录');
    final second = destination('其他目录');
    for (final folder in [first, second]) {
      final stage = await folder.stage();
      await stage.write(Uint8List.fromList([42]));
      await stage.finish();
    }
    final firstStage = (await first.directory.list().single) as File;
    final secondStage = (await second.directory.list().single) as File;
    final unrelated = await File(
      p.join(first.directory.path, p.basename(secondStage.path)),
    ).writeAsString('保留我');
    final samePattern = await File(
      p.join(first.directory.path, '.zero-${newJobId()}.part'),
    ).writeAsString('未登记');
    final uncertain = await first.partials.create(first.directory);
    await uncertain.writeAsString('登记待核对');
    final record = File(
      p.join(registry.path, '${p.basename(uncertain.path)}.json'),
    );
    final validRecord = await record.readAsString();
    await record.writeAsString('${' ' * (256 * 1024)}$validRecord');

    final reopened = destination('接收目录');
    expect(await reopened.removePartials(), 1);
    expect(await firstStage.exists(), false);
    expect(await unrelated.readAsString(), '保留我');
    expect(await samePattern.readAsString(), '未登记');
    expect(await uncertain.readAsString(), '登记待核对');
    expect(await record.length(), greaterThan(256 * 1024));
    expect(await secondStage.readAsBytes(), [42]);
    expect(await reopened.removePartials(), 0);
    await record.writeAsString(validRecord);
    expect(await reopened.removePartials(), 1);
    expect(await destination('其他目录').removePartials(), 1);
    expect(await registry.list().isEmpty, true);
  });

  test('取消、发布和目录探测均释放暂存登记', () async {
    final folder = destination('接收目录');
    await folder.verifyWritable();
    expect(await registry.list().isEmpty, true);
    final cancelled = await folder.stage();
    await cancelled.discard();
    expect(await folder.directory.list().isEmpty, true);
    expect(await registry.list().isEmpty, true);

    final complete = await folder.stage();
    await complete.write(Uint8List.fromList([1, 2, 3]));
    await complete.finish();
    final file = await complete.publish('已保存.bin');
    await complete.discard();
    expect(await registry.list().isEmpty, true);
    expect(await destination('接收目录').removePartials(), 0);
    expect(await File(file.source).readAsBytes(), [1, 2, 3]);
  });

  test('重选接收目录时只清理已结束的暂存和登记', () async {
    final previous = destination('接收目录');
    final leftover = await previous.partials.create(previous.directory);
    final current = destination('接收目录');
    final staged = await current.stage();
    await staged.write(Uint8List.fromList([7, 11]));
    await staged.finish();
    final reselected = ReceivedFiles(
      Directory(p.join(current.directory.path, '.')),
      current.availableBytes,
      current.partials,
    );
    final waitingJournal = await File(
      p.join(registry.path, '.zero-${newJobId()}.part'),
    ).writeAsString('尚未提交');
    try {
      expect(await reselected.removePartials(), 1);
      expect(await leftover.exists(), false);
      expect(await waitingJournal.exists(), true);
      final result = await staged.publish('接收完成.bin');
      expect(await File(result.source).readAsBytes(), [7, 11]);
    } finally {
      await staged.discard();
    }
    final nextProcess = destination('接收目录');
    await nextProcess.removePartials(
      candidates: await nextProcess.partials.cleanupCandidates(),
    );
    expect(await waitingJournal.exists(), false);
    expect(await registry.list().isEmpty, true);
  });

  test('Windows 并发发布同名文件时保留已有文件和目录', () async {
    final folder = destination('接收目录');
    await folder.prepare();
    final original = await File(
      p.join(folder.directory.path, '构建.bin'),
    ).writeAsBytes([255]);
    final occupied = await Directory(
      p.join(folder.directory.path, '构建 (2).bin'),
    ).create();
    const count = 32;
    final stages = await Future.wait([
      for (var index = 0; index < count; index++) folder.stage(),
    ]);
    try {
      await Future.wait([
        for (final (index, stage) in stages.indexed)
          () async {
            await stage.write(Uint8List.fromList([index]));
            await stage.finish();
          }(),
      ]);
      final saved = await Future.wait([
        for (final stage in stages) stage.publish('构建.bin'),
      ]);
      expect(saved.map((file) => file.name).toSet(), {
        for (var number = 3; number < count + 3; number++) '构建 ($number).bin',
      });
      for (final (index, file) in saved.indexed) {
        expect(await File(file.source).readAsBytes(), [index]);
      }
    } finally {
      await Future.wait(stages.map((stage) => stage.discard()));
    }
    expect(await original.readAsBytes(), [255]);
    expect(await occupied.exists(), isTrue);
    expect(await folder.directory.list().length, count + 2);
    expect(await registry.list().isEmpty, isTrue);
  }, skip: !Platform.isWindows);

  test('Windows 磁盘空间查询返回操作系统错误码', () async {
    expect(await windowsAvailableBytes(sandbox.path), greaterThan(0));
    await expectLater(
      windowsAvailableBytes(p.join(sandbox.path, '不存在')),
      throwsA(
        isA<FileSystemException>().having(
          (error) => error.osError?.errorCode,
          'Win32 error code',
          greaterThan(0),
        ),
      ),
    );
  }, skip: !Platform.isWindows);

  test('一个暂存文件被占用时继续清理其余登记', () async {
    final folder = destination('接收目录');
    final locked = await folder.partials.create(folder.directory);
    final available = await folder.partials.create(folder.directory);
    final recovery = destination('接收目录');
    final unrelated = await File(
      p.join(folder.directory.path, '.zero-${newJobId()}.part'),
    ).writeAsBytes([31, 47]);
    File registration(File partial) =>
        File(p.join(registry.path, '${p.basename(partial.path)}.json'));
    final release = File(p.join(sandbox.path, 'release-lock'));
    final locker = await Process.start(
      'powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'''
$ErrorActionPreference = 'Stop'
$stream = [IO.File]::Open($env:ZERO_LOCKED_PARTIAL, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
try {
  [Console]::WriteLine('LOCKED')
  [Console]::Out.Flush()
  while (-not [IO.File]::Exists($env:ZERO_RELEASE_PARTIAL)) {
    Start-Sleep -Milliseconds 30
  }
} finally {
  $stream.Dispose()
}
''',
      ],
      environment: {
        'ZERO_LOCKED_PARTIAL': locked.path,
        'ZERO_RELEASE_PARTIAL': release.path,
      },
    );
    try {
      final ready = locker.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      expect(await ready.timeout(const Duration(seconds: 5)), 'LOCKED');
      final removed = await recovery.removePartials(
        candidates: [registration(locked), registration(available)],
      );
      expect(removed, 1);
      expect(await locked.exists(), isTrue);
      expect(await registration(locked).exists(), isTrue);
      expect(await available.exists(), isFalse);
      expect(await registration(available).exists(), isFalse);
    } finally {
      await release.create();
      final code = await locker.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          locker.kill();
          throw StateError('测试文件锁未释放');
        },
      );
      expect(code, 0);
    }
    expect(await recovery.removePartials(), 1);
    expect(await locked.exists(), isFalse);
    expect(await registry.list().isEmpty, isTrue);
    expect(await unrelated.readAsBytes(), [31, 47]);
  }, skip: !Platform.isWindows);

  test('Windows 空间查询与同名避让期间事件循环仍能响应', () async {
    final folder = destination('接收目录');
    await folder.directory.create();
    final probeStarted = Future<void>.delayed(Duration.zero);
    final probeCompleted = Future<int>.sync(
      () => windowsAvailableBytes(folder.directory.path),
    );
    final probeOrder = await Future.any([
      probeStarted.then((_) => 'event'),
      probeCompleted.then((_) => 'disk'),
    ]);
    expect(await probeCompleted, greaterThan(0));

    final occupied = await File(
      p.join(folder.directory.path, '构建.apk'),
    ).writeAsBytes([7]);
    final staged = await folder.stage();
    try {
      await staged.write(Uint8List.fromList([19, 23]));
      await staged.finish();
      final publishStarted = Future<void>.delayed(Duration.zero);
      final publishCompleted = staged.publish('构建.apk');
      final publishOrder = await Future.any([
        publishStarted.then((_) => 'event'),
        publishCompleted.then((_) => 'disk'),
      ]);
      final saved = await publishCompleted;
      expect(saved.name, '构建 (2).apk');
      expect(await File(saved.source).readAsBytes(), [19, 23]);
      expect(await occupied.readAsBytes(), [7]);
      expect([probeOrder, publishOrder], ['event', 'event']);
    } finally {
      await staged.discard();
    }
    expect(await registry.list().isEmpty, isTrue);
  }, skip: !Platform.isWindows);

  test('接收目录链接改变后，已写入的暂存仍在原目录避让同名发布', () async {
    final original = await Directory(p.join(sandbox.path, '原目录')).create();
    final redirected = await Directory(p.join(sandbox.path, '新目录')).create();
    final occupied = await Directory(p.join(original.path, '构建.apk')).create();
    final oldFile = await File(
      p.join(original.path, '构建 (2).apk'),
    ).writeAsString('保留原文件');
    final otherFile = await File(
      p.join(redirected.path, '构建.apk'),
    ).writeAsString('保留新目录文件');
    final folder = destination('接收目录');
    final selected = Link(folder.directory.path);
    await _linkDirectory(selected, original);

    final stage = await folder.stage();
    try {
      await stage.write(Uint8List.fromList([31, 39]));
      await stage.finish();
      await selected.delete();
      await _linkDirectory(selected, redirected);

      final saved = await stage.publish('构建.apk');
      expect(saved.name, '构建 (3).apk');
      final file = File(saved.source);
      expect(
        await file.parent.resolveSymbolicLinks(),
        await original.resolveSymbolicLinks(),
      );
      expect(await file.readAsBytes(), [31, 39]);
      expect(await occupied.exists(), isTrue);
      expect(await oldFile.readAsString(), '保留原文件');
      expect(await otherFile.readAsString(), '保留新目录文件');
      expect(await redirected.list().length, 1);
    } finally {
      await stage.discard();
    }
    expect(await registry.list().isEmpty, isTrue);
  });

  test('原接收目录被换成链接时，保留暂存登记和链接目标的文件', () async {
    final folder = destination('接收目录');
    final replacement = await Directory(p.join(sandbox.path, '新目录')).create();
    final stage = await folder.stage();
    await stage.write(Uint8List.fromList([42, 67]));
    await stage.finish();
    final original = (await folder.directory.list().single) as File;
    final name = p.basename(original.path);
    final moved = await folder.directory.rename(p.join(sandbox.path, '改名目录'));
    final unrelated = await File(
      p.join(replacement.path, name),
    ).writeAsBytes([89, 90]);
    final redirected = Link(folder.directory.path);
    await _linkDirectory(redirected, replacement);
    try {
      await expectLater(
        stage.publish('成品.bin'),
        throwsA(isA<FileSystemException>()),
      );
      await stage.discard();
      expect(await unrelated.readAsBytes(), [89, 90]);
      expect(await File(p.join(replacement.path, '成品.bin')).exists(), isFalse);
      expect(await File(p.join(moved.path, name)).readAsBytes(), [42, 67]);
      expect(await registry.list().length, 1);
    } finally {
      await redirected.delete();
      await moved.rename(folder.directory.path);
    }
    expect(await folder.removePartials(), 1);
    expect(await original.exists(), isFalse);
    expect(await unrelated.readAsBytes(), [89, 90]);
    expect(await registry.list().isEmpty, isTrue);
  });
}

Future<void> _linkDirectory(Link link, Directory target) async {
  if (!Platform.isWindows) {
    await link.create(target.path);
    return;
  }
  // Junctions let the Windows regression run without Developer Mode.
  final result = await Process.run(
    'powershell.exe',
    [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r"$ErrorActionPreference = 'Stop'; New-Item -ItemType Junction -Path $env:ZERO_TEST_JUNCTION -Target $env:ZERO_TEST_TARGET | Out-Null",
    ],
    environment: {
      'ZERO_TEST_JUNCTION': link.path,
      'ZERO_TEST_TARGET': target.path,
    },
  );
  expect(result.exitCode, 0, reason: result.stderr.toString());
}
