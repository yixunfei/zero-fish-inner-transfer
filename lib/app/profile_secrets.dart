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
    : _windowsFile = File(p.join(support.path, 'flutter_secure_storage.dat'));

  static const _portable = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: false),
  );

  final File _windowsFile;

  Future<(String?, String?)> read() async {
    final String? identity;
    final String? pairing;
    if (Platform.isWindows) {
      final saved = await _readWindows();
      identity = saved[identityRecord];
      pairing = saved[pairingRecord];
    } else {
      identity = await _portable.read(key: identityRecord);
      pairing = await _portable.read(key: pairingRecord);
    }
    if (identity == null && pairing != null) throw _missingIdentity;
    return (identity, pairing);
  }

  Future<void> write(String key, String value) async {
    if (!Platform.isWindows) {
      await _portable.write(key: key, value: value);
      return;
    }
    final saved = await _readWindows();
    if (key == pairingRecord && !saved.containsKey(identityRecord)) {
      throw _missingIdentity;
    }
    saved[key] = value;
    final encrypted = _crypt(utf8.encode(jsonEncode(saved)), protect: true);
    await replaceJournalBytes(_windowsFile, encrypted);
  }

  Future<Map<String, String>> _readWindows() async {
    final List<int> encrypted;
    try {
      encrypted = await _windowsFile.readAsBytes();
    } on PathNotFoundException {
      return {};
    }
    final plaintext = _crypt(encrypted, protect: false);
    final saved = jsonObject(jsonDecode(utf8.decode(plaintext)));
    return saved.map((key, value) {
      if (value is! String) throw const FormatException('本机安全存储记录无法读取');
      return MapEntry(key, value);
    });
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
