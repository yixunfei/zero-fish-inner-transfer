import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:shared_preferences_windows/shared_preferences_windows.dart';

import '../core/identity.dart';
import '../core/journal_file.dart';
import '../core/models.dart';
import 'appearance.dart';
import 'contact_email.dart';
import 'platform_bridge.dart';
import 'profile_secrets.dart';

class PairedDevice {
  const PairedDevice(
    this.identity,
    this.autoAccept, {
    this.note = '',
    this.email = '',
    this.lastEndpoint,
  });

  final PeerIdentity identity;
  final bool autoAccept;
  final String note;
  final String email;
  final Endpoint? lastEndpoint;

  PairedDevice copyWith({
    PeerIdentity? identity,
    bool? autoAccept,
    String? note,
    String? email,
    Endpoint? lastEndpoint,
  }) => PairedDevice(
    identity ?? this.identity,
    autoAccept ?? this.autoAccept,
    note: note ?? this.note,
    email: email ?? this.email,
    lastEndpoint: lastEndpoint ?? this.lastEndpoint,
  );
}

class Profile {
  Profile._(
    this._lock,
    this._prefs,
    this._secrets, {
    required this.support,
    required this.identity,
    required this.device,
    required this.alias,
    required this.themeMode,
    required this.appearance,
    required this.receiveEnabled,
    required this.destination,
    required this.paired,
  });

  final Directory support;
  final DeviceIdentity identity;
  final RandomAccessFile _lock;
  final SharedPreferencesAsync _prefs;
  final ProfileSecrets _secrets;
  final DeviceDescription device;
  String get deviceName => device.deviceName;
  String alias;
  String get name => alias.isEmpty ? deviceName : alias;
  ThemeMode themeMode;
  Appearance appearance;
  File? get wallpaper => switch (appearance.wallpaper) {
    final String name when wallpaperNamePattern.hasMatch(name) => File(
      p.join(support.path, name),
    ),
    _ => null,
  };
  bool receiveEnabled;
  Directory destination;
  Map<String, PairedDevice> paired;
  Future<void> _trustUpdates = Future.value();

  static Future<Profile> load(PlatformBridge platform) async {
    final customRoot = Platform.isWindows ? await _installedDataRoot() : null;
    final support = customRoot == null
        ? await getApplicationSupportDirectory()
        : Directory(p.join(customRoot, 'profile'));
    await support.create(recursive: true);
    final lock = await File(
      p.join(support.path, 'session.lock'),
    ).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
    } on FileSystemException {
      await lock.close();
      throw const TransferException('应用已在另一个窗口运行，或无法锁定数据目录');
    }
    try {
      final prefs = customRoot == null
          ? SharedPreferencesAsync()
          : SharedPreferencesAsync(
              options: SharedPreferencesWindowsOptions(
                fileName: p.join(support.path, 'shared_preferences'),
              ),
            );
      final secrets = ProfileSecrets(support);
      final (storedIdentity, storedPaired) = await secrets.read();
      final identity = storedIdentity == null
          ? await _createIdentity(secrets)
          : _readIdentity(storedIdentity);
      final storedName = await prefs.getString('deviceName');
      return Profile._(
        lock,
        prefs,
        secrets,
        support: support,
        identity: identity,
        device: await platform.deviceDescription(),
        alias: storedName != null && validAlias(storedName) ? storedName : '',
        themeMode: switch (await prefs.getString('themeMode')) {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        },
        appearance: Appearance.parse(await prefs.getString('appearance')),
        receiveEnabled: await prefs.getBool('receiveEnabled') ?? true,
        destination: await _destination(support, prefs, customRoot),
        paired: _readPaired(storedPaired),
      );
    } on Object {
      await lock.close();
      rethrow;
    }
  }

  // The per-install pointer is UTF-16LE with a BOM, written by the installer.
  static Future<String?> _installedDataRoot() async {
    final pointer = File(
      p.join(p.dirname(Platform.resolvedExecutable), 'data-root.txt'),
    );
    final List<int> bytes;
    try {
      bytes = await pointer.readAsBytes();
    } on PathNotFoundException {
      return null;
    }
    if (bytes.length >= 4 &&
        bytes.length.isEven &&
        bytes[0] == 255 &&
        bytes[1] == 254) {
      final root = String.fromCharCodes([
        for (var i = 2; i < bytes.length; i += 2) bytes[i] | bytes[i + 1] << 8,
      ]);
      if (p.isAbsolute(root) && !root.contains('\x00')) return root;
    }
    throw const TransferException('安装数据路径无效，请重新运行安装程序选择目录');
  }

  static Future<Directory> _destination(
    Directory support,
    SharedPreferencesAsync prefs,
    String? customRoot,
  ) async {
    if (Platform.isAndroid) return Directory(p.join(support.path, 'received'));
    final configured = await prefs.getString('receiveDirectory');
    if (configured != null) return Directory(configured);
    if (customRoot != null) return Directory(p.join(customRoot, 'received'));
    final base =
        await getDownloadsDirectory() ??
        await getApplicationDocumentsDirectory();
    return Directory(p.join(base.path, 'Zero 接收'));
  }

  static Future<DeviceIdentity> _createIdentity(ProfileSecrets store) async {
    // Only PEM strings cross the isolate boundary.
    final pem = await Isolate.run(() {
      final identity = DeviceIdentity.generate();
      return (identity.certificate, identity.privateKeyPem);
    });
    await store.write(
      identityRecord,
      jsonEncode({'certificate': pem.$1, 'private': pem.$2}),
    );
    return DeviceIdentity.fromPem(pem.$1, pem.$2);
  }

  static DeviceIdentity _readIdentity(String stored) {
    final fields = jsonObject(jsonDecode(stored));
    return DeviceIdentity.fromPem(
      jsonString(fields, 'certificate'),
      jsonString(fields, 'private'),
    );
  }

  static Map<String, PairedDevice> _readPaired(String? stored) {
    if (stored == null) return {};
    final fields = jsonObject(jsonDecode(stored));
    return fields.map((id, value) {
      final row = jsonObject(value);
      final name = jsonString(row, 'name');
      if (!fingerprintPattern.hasMatch(id) || !validAlias(name)) {
        throw const FormatException('本机配对记录无法读取');
      }
      return MapEntry(
        id,
        PairedDevice(
          PeerIdentity(name, id),
          jsonBool(row, 'auto'),
          note: switch (row['note']) {
            final String note when validAlias(note) => note,
            _ => '',
          },
          email: switch (row['email']) {
            final String email when validContactEmail(email) => email,
            _ => '',
          },
          lastEndpoint: switch (row['endpoint']) {
            final String endpoint => Endpoint.parse(endpoint),
            _ => null,
          },
        ),
      );
    });
  }

  Future<void> rename(String value) async {
    if (value.isNotEmpty && !validAlias(value)) {
      throw const TransferException('设备名最多 48 个字符，且不能包含控制字符');
    }
    await _prefs.setString('deviceName', value);
    alias = value;
  }

  Future<void> setTheme(ThemeMode mode) async {
    await _prefs.setString('themeMode', mode.name);
    themeMode = mode;
  }

  Future<void> setAppearance(Appearance next, {List<int>? photo}) async {
    final previous = wallpaper;
    final image = photo == null
        ? null
        : File(p.join(support.path, 'wallpaper-${newJobId()}.image'));
    if (image != null) next = next.withWallpaper(p.basename(image.path));
    try {
      if (image != null) await replaceJournalBytes(image, photo!);
      await _prefs.setString('appearance', next.encode());
      appearance = next;
    } on Object {
      if (image != null) await removePartial(image);
      rethrow;
    }
    if (previous != null && previous.path != wallpaper?.path) {
      await removePartial(previous);
    }
  }

  Future<void> setReceiveEnabled(bool value) async {
    await _prefs.setBool('receiveEnabled', value);
    receiveEnabled = value;
  }

  Future<void> setDestination(Directory directory) async {
    await _prefs.setString('receiveDirectory', directory.path);
    destination = directory;
  }

  Future<void> remember(PeerIdentity peer) => _changeTrust((devices) {
    devices[peer.fingerprint] =
        devices[peer.fingerprint]?.copyWith(identity: peer) ??
        PairedDevice(peer, false);
  });

  Future<void> setAutoAccept(String id, bool value) => _changeTrust((devices) {
    final peer = devices[id];
    if (peer != null) {
      devices[id] = peer.copyWith(autoAccept: value);
    }
  });

  Future<void> setNote(String id, String note) => setContact(id, note);

  Future<void> setContact(String id, String note, {String? email}) =>
      _changeTrust((devices) {
        if (note.isNotEmpty && !validAlias(note)) {
          throw const TransferException('备注最多 48 个字符，且不能包含控制字符');
        }
        final peer = devices[id];
        if (peer == null) throw const TransferException('请先与设备配对');
        if (email != null && email.isNotEmpty && !validContactEmail(email)) {
          throw const TransferException('请输入有效的邮箱地址');
        }
        devices[id] = peer.copyWith(note: note, email: email);
      });

  Future<void> forget(String id) =>
      _changeTrust((devices) => devices.remove(id));

  Future<void> forgetAll() => _changeTrust((devices) => devices.clear());

  Future<void> rememberEndpoint(String id, Endpoint endpoint) =>
      _changeTrust((devices) {
        final device = devices[id];
        if (device != null && device.lastEndpoint != endpoint) {
          devices[id] = device.copyWith(lastEndpoint: endpoint);
        }
      });

  Future<void> _changeTrust(void Function(Map<String, PairedDevice>) change) {
    final result = _trustUpdates.then((_) async {
      final next = Map<String, PairedDevice>.of(paired);
      change(next);
      if (next.length == paired.length &&
          next.entries.every(
            (entry) => identical(entry.value, paired[entry.key]),
          )) {
        return;
      }
      await _secrets.write(
        pairingRecord,
        jsonEncode(
          next.map(
            (id, peer) => MapEntry(id, {
              'name': peer.identity.name,
              'auto': peer.autoAccept,
              if (peer.note.isNotEmpty) 'note': peer.note,
              if (peer.email.isNotEmpty) 'email': peer.email,
              if (peer.lastEndpoint case final endpoint?)
                'endpoint': endpoint.toString(),
            }),
          ),
        ),
      );
      paired = next;
    });
    _trustUpdates = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }

  Future<void> close() async {
    await _trustUpdates;
    await _lock.close();
  }
}
