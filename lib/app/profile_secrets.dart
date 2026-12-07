import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

import '../core/journal_file.dart';
import '../core/models.dart';

const identityRecord = 'device-identity-v1';
const pairingRecord = 'paired-devices-v1';
const _missingIdentity = TransferException('本机设备身份记录缺失，请检查安全存储后重试');

class ProfileSecrets {
  ProfileSecrets(Directory support)
    : _windowsFile = File(p.join(support.path, 'flutter_secure_storage.dat')),
      _androidPointer = File(p.join(support.path, 'secure-storage-profile'));

  static FlutterSecureStorage _portable(String? namespace) =>
      FlutterSecureStorage(
        aOptions: AndroidOptions(
          resetOnError: false,
          storageNamespace: namespace,
        ),
      );

  final File _windowsFile;
  final File _androidPointer;
  String? _namespace;

  Future<(String?, String?)> read() async {
    final String? identity;
    final String? pairing;
    if (Platform.isWindows) {
      final saved = await _readWindows();
      identity = switch (saved[identityRecord]) {
        final String value => value,
        null => null,
        _ => throw const FormatException('本机设备身份记录无法读取'),
      };
      pairing = switch (saved[pairingRecord]) {
        final String value => value,
        null => null,
        _ => '',
      };
    } else {
      try {
        final namespace = await _androidPointer.readAsString();
        if (!jobIdPattern.hasMatch(namespace)) {
          throw const FormatException('本机安全存储配置无法读取');
        }
        _namespace = 'zero-recovery-$namespace';
      } on PathNotFoundException {
        _namespace = null;
      }
      final storage = _portable(_namespace);
      identity = await storage.read(key: identityRecord);
      pairing = await storage.read(key: pairingRecord);
    }
    if (identity == null && pairing != null) throw _missingIdentity;
    return (identity, pairing);
  }

  Future<void> write(String key, String value) async {
    if (!Platform.isWindows) {
      await _portable(_namespace).write(key: key, value: value);
      return;
    }
    final saved = await _readWindows();
    if (key == pairingRecord && !saved.containsKey(identityRecord)) {
      throw _missingIdentity;
    }
    saved[key] = value;
    await _writeWindows(saved);
  }

  Future<void> recoverIdentity(String value) async {
    final recovery = newJobId();
    if (Platform.isWindows) {
      final backup = '${_windowsFile.path}.$recovery.bak';
      await _windowsFile.copy(backup);
      await _writeWindows({identityRecord: value});
    } else {
      final namespace = 'zero-recovery-$recovery';
      final storage = _portable(namespace);
      await storage.write(key: identityRecord, value: value);
      if (await storage.read(key: identityRecord) != value) {
        throw const TransferException('无法验证新设备身份');
      }
      await replaceJournalBytes(_androidPointer, utf8.encode(recovery));
      _namespace = namespace;
    }
  }

  Future<void> _writeWindows(Map<String, Object?> records) =>
      replaceJournalBytes(
        _windowsFile,
        _crypt(utf8.encode(jsonEncode(records)), protect: true),
      );

  Future<Map<String, Object?>> _readWindows() async {
    final List<int> encrypted;
    try {
      encrypted = await _windowsFile.readAsBytes();
    } on PathNotFoundException {
      return {};
    }
    final plaintext = _crypt(encrypted, protect: false);
    return jsonObject(jsonDecode(utf8.decode(plaintext)));
  }
}

List<int> _crypt(List<int> bytes, {required bool protect}) {
  if (bytes.isEmpty) throw const FormatException('本机安全存储文件为空');
  return using((arena) {
    final data = arena<Uint8>(bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    final input = arena<CRYPT_INTEGER_BLOB>();
    input.ref
      ..cbData = bytes.length
      ..pbData = data;
    final output = arena<CRYPT_INTEGER_BLOB>();
    try {
      final result = protect
          ? CryptProtectData(input, null, null, null, 0, output)
          : CryptUnprotectData(input, null, null, null, 0, output);
      if (!result.value || output.ref.pbData == nullptr) {
        throw const TransferException('无法读取或保存本机安全存储，请检查后重试');
      }
      return output.ref.pbData.asTypedList(output.ref.cbData).toList();
    } finally {
      if (output.ref.pbData != nullptr) {
        if (!protect) {
          output.ref.pbData
              .asTypedList(output.ref.cbData)
              .fillRange(0, output.ref.cbData, 0);
        }
        LocalFree(HLOCAL(output.ref.pbData.cast()));
      }
      if (protect) data.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
    }
  });
}
