import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/models.dart';
import '../core/received_files.dart';
import '../core/windows_receive_io.dart';
import 'android_receive_destination.dart';
import 'folder_archive.dart';
import 'windows_file_reveal.dart';

const _desktopStatTimeout = Duration(seconds: 3);
const _desktopImportTimeout = Duration(seconds: 12);
const _maxDesktopStats = 4;
const _maxWindowsSources = 2;

typedef _DesktopFileMetadata = ({FileStat stat, WindowsSourceMetadata? native});

class ImportedContent {
  const ImportedContent(this.files, {this.text, this.issues = const {}});

  final List<SendItem> files;
  final String? text;
  final Map<ImportIssue, int> issues;
}

enum ImportIssue {
  missingPath('未取得文件路径'),
  unreadable('无法读取'),
  timedOut('读取超时'),
  filename('文件名不受支持（最多 $maxOfferedFilenameBytes 字节）'),
  fileSize('单个文件超过 64 GiB'),
  selectionLimit('超出本次导入的数量上限'),
  draftItems('超出草稿的 $maxBatchItems 项上限'),
  draftSize('加入后会超过草稿的 64 GiB 上限'),
  textSize('文本超过 256 KiB'),
  pendingText('因已有待确认的分享文本而跳过');

  const ImportIssue(this.label);
  final String label;
}

extension ImportIssueCounts on Map<ImportIssue, int> {
  void addIssue(ImportIssue issue, [int count = 1]) {
    if (count > 0) {
      update(issue, (current) => current + count, ifAbsent: () => count);
    }
  }
}

enum HotspotRecovery { permissions, location, network }

class HotspotStatus {
  const HotspotStatus({
    this.state = 'idle',
    this.ssid,
    this.password,
    this.message,
    this.recovery,
  });

  factory HotspotStatus.fromMap(Map<Object?, Object?> fields) => HotspotStatus(
    state: fields['state'] as String,
    ssid: fields['ssid'] as String?,
    password: fields['password'] as String?,
    message: fields['message'] as String?,
    recovery: switch (fields['recovery']) {
      'permissions' => HotspotRecovery.permissions,
      'location' => HotspotRecovery.location,
      'network' => HotspotRecovery.network,
      _ => null,
    },
  );

  final String state;
  final String? ssid;
  final String? password;
  final String? message;
  final HotspotRecovery? recovery;
}

class PlatformBridge {
  PlatformBridge({Future<void> Function()? prepareDesktopMetadata})
    : _prepareDesktopMetadata =
          prepareDesktopMetadata ?? prepareWindowsSourceMetadata;

  static const _channel = MethodChannel('zero_inner_chat/platform');
  static const _desktopLaunch = MethodChannel('zero_inner_chat/desktop_launch');
  final Future<void> Function() _prepareDesktopMetadata;
  final _desktopStats = <Future<void>>{};
  int _desktopImportGeneration = 0;
  int _windowsSources = 0;
  final _startupDesktopPaths = <String>[];
  int _startupDesktopUnreadable = 0;
  int _startupDesktopLimited = 0;
  bool _handlingMethods = false;
  void Function(HotspotStatus)? _onHotspot;
  Future<void> Function()? _onShare;
  Future<void> Function(List<String>, int, int, Offset?)? _onDesktopFiles;

  void bufferDesktopDrops(List<String> launchPaths) {
    if (!Platform.isWindows) return;
    _bufferDesktopFiles(launchPaths, 0, 0);
    _registerMethodHandler();
  }

  void _registerMethodHandler() {
    if (_handlingMethods) return;
    _channel.setMethodCallHandler(_handleMethodCall);
    _handlingMethods = true;
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'hotspot':
        _onHotspot?.call(HotspotStatus.fromMap(call.arguments as Map));
      case 'shareReady':
        await _onShare?.call();
      case 'desktopFiles':
        final fields = call.arguments as Map;
        final selection = _desktopSelection(fields);
        if (_onDesktopFiles case final deliver?) {
          await deliver(
            selection.paths,
            selection.unreadable,
            selection.limited,
            switch ((fields['x'], fields['y'])) {
              (final int x, final int y) => Offset(x.toDouble(), y.toDouble()),
              _ => null,
            },
          );
        } else {
          _bufferDesktopFiles(
            selection.paths,
            selection.unreadable,
            selection.limited,
          );
        }
    }
  }

  void _bufferDesktopFiles(List<String> paths, int unreadable, int limited) {
    final capacity = maxBatchItems + 1 - _startupDesktopPaths.length;
    final retained = paths.take(capacity).toList();
    _startupDesktopPaths.addAll(retained);
    _startupDesktopUnreadable += unreadable;
    _startupDesktopLimited += limited + paths.length - retained.length;
  }

  void listen({
    required void Function(HotspotStatus) onHotspot,
    required Future<void> Function() onShare,
    required Future<void> Function(List<String>, int, int, Offset?)
    onDesktopFiles,
  }) {
    _onHotspot = onHotspot;
    _onShare = onShare;
    _onDesktopFiles = onDesktopFiles;
    _registerMethodHandler();
    if (_startupDesktopPaths.isNotEmpty ||
        _startupDesktopUnreadable > 0 ||
        _startupDesktopLimited > 0) {
      final paths = _startupDesktopPaths.toList(growable: false);
      final unreadable = _startupDesktopUnreadable;
      final limited = _startupDesktopLimited;
      _startupDesktopPaths.clear();
      _startupDesktopUnreadable = 0;
      _startupDesktopLimited = 0;
      unawaited(onDesktopFiles(paths, unreadable, limited, null));
    }
    if (Platform.isWindows) {
      unawaited(
        _desktopLaunch.invokeMethod<void>('ready').catchError((Object _) {}),
      );
    }
  }

  void dispose() {
    discardDesktopImports();
    if (_handlingMethods) {
      _channel.setMethodCallHandler(null);
      _handlingMethods = false;
    }
    _onHotspot = null;
    _onShare = null;
    _onDesktopFiles = null;
  }

  void discardDesktopImports() {
    _desktopImportGeneration++;
  }

  Future<void> exitApplication() =>
      _channel.invokeMethod<void>('exitApplication');

  Future<void> showIncomingRequest() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('showIncomingRequest');
    } on PlatformException {
      // The approval remains available inside the app.
    } on MissingPluginException {
      // The approval remains available inside the app.
    }
  }

  Future<DeviceDescription> deviceDescription() async {
    String? displayName(String? value) {
      final name = value?.trim();
      return name != null && validAlias(name) ? name : null;
    }

    if (!Platform.isAndroid) {
      return DeviceDescription(
        'Windows',
        displayName(Platform.localHostname) ?? 'Windows 电脑',
      );
    }
    final info = await _channel.invokeMapMethod<String, String>(
      'deviceDescription',
    );
    final model = displayName(info?['model']);
    final name = displayName(info?['name']) ?? model ?? 'Android 设备';
    return DeviceDescription('Android', name, model: model);
  }

  Future<HotspotStatus> hotspotStatus() async {
    if (!Platform.isAndroid) return const HotspotStatus();
    final status = await _channel.invokeMapMethod<Object?, Object?>(
      'hotspotStatus',
    );
    return status == null
        ? const HotspotStatus()
        : HotspotStatus.fromMap(status);
  }

  Future<void> startHotspot() => _channel.invokeMethod<void>('startHotspot');
  Future<void> stopHotspot() => _channel.invokeMethod<void>('stopHotspot');
  Future<void> openAppSettings() => _channel.invokeMethod<void>('appSettings');
  Future<void> openLocationSettings() =>
      _channel.invokeMethod<void>('locationSettings');
  Future<void> openNetworkSettings() =>
      _channel.invokeMethod<void>('networkSettings');

  Future<void> multicast(bool enabled) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('multicast', enabled);
    }
  }

  Future<int> availableBytes(String path) async {
    if (Platform.isWindows) return windowsAvailableBytes(path);
    try {
      return await _channel.invokeMethod<int>('availableBytes', path) ??
          (throw FileSystemException('无法读取磁盘可用空间', path));
    } on PlatformException {
      throw FileSystemException('无法读取磁盘可用空间', path);
    }
  }

  Future<ImportedContent> pickFiles({bool mediaOnly = false}) =>
      _pickFiles(mediaOnly ? 'pickMedia' : 'pickFiles');

  Future<ImportedContent> pickWallpaper() =>
      _pickFiles(Platform.isAndroid ? 'pickWallpaper' : 'pickMedia');

  Future<ImportedContent> _pickFiles(String method) async {
    final generation = _desktopImportGeneration;
    final result = await _channel.invokeMapMethod<Object?, Object?>(method);
    if (result == null) return const ImportedContent([]);
    if (!Platform.isWindows) return _fromAndroid(result);
    if (generation != _desktopImportGeneration) {
      return const ImportedContent([]);
    }
    final selection = _desktopSelection(result);
    return fromPaths(
      selection.paths,
      nativeUnreadable: selection.unreadable,
      nativeLimited: selection.limited,
    );
  }

  Future<ImportedContent> pickSendFolder(Directory work) async {
    final ({File file, String name}) archive;
    if (Platform.isWindows) {
      final path = await pickDirectory();
      if (path == null) return const ImportedContent([]);
      archive = await archiveDesktopFolder(path, work);
    } else {
      final result = await _channel.invokeMapMethod<String, String>(
        'pickSendFolder',
      );
      if (result == null) return const ImportedContent([]);
      archive = (file: File(result['path']!), name: result['name']!);
    }
    final issues = <ImportIssue, int>{};
    final stat = await archive.file.stat();
    final offer = _offer(archive.name, stat.size, issues);
    if (offer == null) return ImportedContent(const [], issues: issues);
    return ImportedContent([
      SendItem(
        offer,
        () => _readDesktopSource(archive.file, (stat: stat, native: null)),
      ),
    ]);
  }

  Future<ImportedContent> recordVideo() async {
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      'recordVideo',
    );
    return result == null ? const ImportedContent([]) : _fromAndroid(result);
  }

  Future<void> openEmail(String mailto) =>
      _channel.invokeMethod<void>('composeEmail', mailto);

  Future<int> startScreenshot() async =>
      await _channel.invokeMethod<int>('startScreenshot') ??
      (throw const TransferException('截图工具未返回状态，请重试'));

  Future<Uint8List> clipboardImage({int? after}) async {
    final bytes = await _channel.invokeMethod<Uint8List>(
      'clipboardImage',
      after,
    );
    if (bytes == null || bytes.isEmpty) {
      throw const TransferException('剪贴板中没有新的截图');
    }
    return bytes;
  }

  Future<ImportedContent> clipboardFiles() async {
    if (!Platform.isWindows) return const ImportedContent([]);
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      'clipboardFiles',
    );
    if (result == null) return const ImportedContent([]);
    final selection = _desktopSelection(result);
    return fromPaths(
      selection.paths,
      nativeUnreadable: selection.unreadable,
      nativeLimited: selection.limited,
    );
  }

  Future<ImportedContent?> takeShare() async {
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      'takeShare',
    );
    return result == null ? null : _fromAndroid(result);
  }

  Future<void> discardPendingAndroidImports() =>
      _channel.invokeMethod<void>('discardPendingImports');

  Future<String?> pickDirectory() async =>
      (await _channel.invokeListMethod<String>('pickDirectory'))?.firstOrNull;

  Future<AndroidReceiveDestination?> receiveTree({
    bool pick = false,
    required void Function(AndroidReceiveDestination) onPermissionLost,
  }) async {
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      pick ? 'receiveTreePick' : 'receiveTreeGet',
    );
    return result == null
        ? null
        : AndroidReceiveDestination(
            _channel,
            result,
            onPermissionLost: onPermissionLost,
          );
  }

  Future<void> useDefaultReceiveTree() =>
      _channel.invokeMethod<void>('receiveTreeDefault');

  ({List<String> paths, int unreadable, int limited}) _desktopSelection(
    Map<Object?, Object?> fields,
  ) => (
    paths: (fields['paths'] as List).cast<String>(),
    unreadable: fields['unreadable'] as int,
    limited: fields['limited'] as int,
  );

  Future<ImportedContent> fromPaths(
    Iterable<String> input, {
    int nativeUnreadable = 0,
    int nativeLimited = 0,
  }) async {
    final generation = _desktopImportGeneration;
    bool isCurrent() => generation == _desktopImportGeneration;
    final paths = input.toList(growable: false);
    final files = <int, SendItem>{};
    final issues = <ImportIssue, int>{}
      ..addIssue(ImportIssue.missingPath, nativeUnreadable)
      ..addIssue(ImportIssue.selectionLimit, nativeLimited);
    final clock = Stopwatch()..start();
    if (Platform.isWindows && paths.isNotEmpty) {
      // Resolving the native binding can outlast a single file query.
      ImportIssue? failed;
      try {
        await _prepareDesktopMetadata().timeout(_desktopImportTimeout);
      } on TimeoutException {
        failed = ImportIssue.timedOut;
      } on Object {
        failed = ImportIssue.unreadable;
      }
      if (!isCurrent()) return const ImportedContent([]);
      if (failed != null) {
        issues.addIssue(failed, paths.length);
        return ImportedContent(const [], issues: issues);
      }
    }
    var nextPath = 0;
    var pending = 0;

    Future<void> readPaths() async {
      // Reserve a place for each pending result to avoid probing beyond capacity.
      while (isCurrent() &&
          nextPath < paths.length &&
          files.length + pending < maxBatchItems) {
        final remaining = _desktopImportTimeout - clock.elapsed;
        if (remaining <= Duration.zero) return;
        final timeout = remaining < _desktopStatTimeout
            ? remaining
            : _desktopStatTimeout;
        final index = nextPath++;
        final path = paths[index];
        pending++;
        try {
          final file = File(path);
          final metadata = await _statDesktopFile(
            file,
            timeout,
            isCurrent: isCurrent,
          );
          if (metadata == null || !isCurrent()) return;
          final stat = metadata.stat;
          if (stat.type != FileSystemEntityType.file) {
            issues.addIssue(ImportIssue.unreadable);
            continue;
          }
          final offer = _offer(p.basename(path), stat.size, issues);
          if (offer != null) {
            files[index] = SendItem(
              offer,
              () => _readDesktopSource(file, metadata),
            );
          }
        } on TimeoutException {
          issues.addIssue(ImportIssue.timedOut);
        } on Exception {
          issues.addIssue(ImportIssue.unreadable);
        } finally {
          pending--;
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _maxDesktopStats && i < paths.length; i++)
        readPaths(),
    ]);
    if (!isCurrent()) return const ImportedContent([]);
    if (nextPath < paths.length) {
      issues.addIssue(
        files.length == maxBatchItems
            ? ImportIssue.selectionLimit
            : ImportIssue.timedOut,
        paths.length - nextPath,
      );
    }
    final ordered = files.keys.toList()..sort();
    return ImportedContent([
      for (final index in ordered) files[index]!,
    ], issues: issues);
  }

  Stream<List<int>> _readDesktopSource(
    File file,
    _DesktopFileMetadata selected,
  ) async* {
    final windows = Platform.isWindows;
    if (windows) {
      if (_windowsSources >= _maxWindowsSources) {
        throw FileSystemException('仍在读取其他来源，请稍后重试', file.path);
      }
      _windowsSources++;
    }
    try {
      await _verifyDesktopSource(file, selected);
      yield* windows
          ? readWindowsSource(file.path, selected.stat.size, selected.native)
          : file.openRead();
      await _verifyDesktopSource(file, selected);
    } finally {
      if (windows) _windowsSources--;
    }
  }

  Future<void> _verifyDesktopSource(
    File file,
    _DesktopFileMetadata selected,
  ) async {
    final current = await _statDesktopFile(file, _desktopStatTimeout);
    if (current == null ||
        current.stat.type != FileSystemEntityType.file ||
        current.stat.size != selected.stat.size ||
        current.stat.modified != selected.stat.modified ||
        current.stat.changed != selected.stat.changed ||
        (selected.native != null && current.native != selected.native)) {
      throw FileSystemException('来源文件已变化，请重新选择', file.path);
    }
  }

  Future<_DesktopFileMetadata?> _statDesktopFile(
    File file,
    Duration timeout, {
    bool Function()? isCurrent,
  }) async {
    final clock = Stopwatch()..start();
    Duration remaining() {
      final time = timeout - clock.elapsed;
      if (time <= Duration.zero) throw TimeoutException('读取文件信息超时');
      return time;
    }

    while (_desktopStats.length >= _maxDesktopStats &&
        isCurrent?.call() != false) {
      await Future.any(_desktopStats).timeout(remaining());
    }
    if (isCurrent?.call() == false) return null;
    final wait = remaining();
    final metadata = file.stat().then<_DesktopFileMetadata?>((stat) async {
      if (isCurrent?.call() == false) return null;
      final native =
          Platform.isWindows && stat.type == FileSystemEntityType.file
          ? await readWindowsSourceMetadata(file.path)
          : null;
      return (stat: stat, native: native);
    });
    final settled = metadata.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _desktopStats.add(settled);
    // A caller timeout does not end the filesystem operation.
    unawaited(
      settled.then<void>((_) {
        _desktopStats.remove(settled);
      }),
    );
    return metadata.timeout(wait);
  }

  ImportedContent _fromAndroid(Map<Object?, Object?> result) {
    final files = <SendItem>[];
    final issues = <ImportIssue, int>{}
      ..addIssue(ImportIssue.unreadable, result['unreadable'] as int)
      ..addIssue(ImportIssue.selectionLimit, result['limited'] as int);
    for (final record in result['files'] as List) {
      final fields = record as Map;
      final offer = _offer(
        fields['name'] as String,
        fields['size'] as int,
        issues,
      );
      if (offer == null) continue;
      final source = fields['source'] as String;
      final lastModified = fields['lastModified'] as int?;
      files.add(
        SendItem(offer, () => _readAndroidSource(source, lastModified)),
      );
    }
    return ImportedContent(
      files,
      text: result['text'] as String?,
      issues: issues,
    );
  }

  ItemOffer? _offer(String name, int size, Map<ImportIssue, int> issues) {
    final issue = switch (size) {
      < 0 => ImportIssue.unreadable,
      > maxBatchBytes => ImportIssue.fileSize,
      _ when !validFilename(name, maxBytes: maxOfferedFilenameBytes) =>
        ImportIssue.filename,
      _ => null,
    };
    if (issue == null) {
      return ItemOffer(ItemKind.file, name, size, resumeKey: newJobId());
    }
    issues.addIssue(issue);
    return null;
  }

  Stream<List<int>> _readAndroidSource(
    String source,
    int? lastModified,
  ) async* {
    int? handle;
    try {
      handle = await _channel.invokeMethod<int>('openSource', {
        'source': source,
        'lastModified': ?lastModified,
      });
      while (true) {
        final bytes = await _channel.invokeMethod<Uint8List>(
          'readSource',
          handle,
        );
        if (bytes == null) throw const FileSystemException('无法读取来源');
        if (bytes.isEmpty) return;
        yield bytes;
      }
    } on PlatformException {
      throw const FileSystemException('无法读取来源');
    } finally {
      if (handle != null) {
        try {
          await _channel.invokeMethod<void>('closeSource', handle);
        } on PlatformException {
          // The source can already have disappeared.
        }
      }
    }
  }

  Future<void> viewFile(ReceivedFile received, {int? lookupId}) async {
    if (Platform.isWindows) {
      await revealWindowsFile(received.source);
    } else {
      await _channel.invokeMethod<void>('viewFile', {
        'source': received.source,
        'lookupId': ?lookupId,
      });
    }
  }

  Future<({String? name})?> saveFileAs(
    ReceivedFile file, {
    required int lookupId,
  }) async {
    final result = await _channel.invokeMapMethod<String, String?>(
      'saveFileAs',
      {'source': file.source, 'lookupId': lookupId},
    );
    return result == null ? null : (name: result['name']);
  }

  Future<void> cancelReceivedFileLookup(int id) =>
      _channel.invokeMethod<void>('cancelReceivedFileLookup', id);

  Future<void> openDesktopDirectory(Directory directory) async {
    final folder = directory.absolute;
    if (!await folder.exists()) {
      throw const TransferException('接收目录不可访问，请检查保存位置');
    }
    try {
      await _channel.invokeMethod<void>(
        'openDirectory',
        p.normalize(folder.path),
      );
    } on PlatformException {
      throw const TransferException('无法在资源管理器打开接收目录');
    }
  }
}
