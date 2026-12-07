import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'journal_file.dart';
import 'models.dart';
import 'received_files.dart';

const resumePreparationTimeout = Duration(minutes: 30);
final _checkpointName = RegExp(r'^[0-9a-f]{64}\.part$');

class ResumeStore {
  ResumeStore(this.directory);

  final Directory directory;
  final _active = <String>{};

  Future<void> cleanExpired() async {
    if (!await directory.exists()) return;
    final cutoff = DateTime.now().subtract(historyRetention);
    await for (final entity in directory.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is File &&
          _checkpointName.hasMatch(name) &&
          !_active.contains(name) &&
          (await entity.lastModified()).isBefore(cutoff)) {
        await removePartial(entity);
      }
    }
  }

  Future<ResumeStagedFile> open(
    String fingerprint,
    ItemOffer item,
    ReceiveDestination destination,
    bool Function() cancelled,
  ) async {
    if (!fingerprintPattern.hasMatch(fingerprint) ||
        !jobIdPattern.hasMatch(item.resumeKey ?? '') ||
        item.kind != ItemKind.file) {
      throw const FormatException('无效的续传标识');
    }
    final key = sha256
        .convert(
          utf8.encode(
            jsonEncode([fingerprint, item.resumeKey, item.name, item.size]),
          ),
        )
        .toString();
    final name = '$key.part';
    if (!_active.add(name)) throw const FileSystemException('续传文件仍在使用');
    try {
      await directory.create(recursive: true);
      final file = File(p.join(directory.path, name));
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        await file.create(exclusive: true);
      } else if (type != FileSystemEntityType.file) {
        throw const FileSystemException('续传文件位置无效');
      }
      var length = await file.length();
      if (length > item.size) {
        await file.delete();
        await file.create(exclusive: true);
        length = 0;
      }
      final handle = await file.open(mode: FileMode.append);
      return ResumeStagedFile._(
        file,
        handle,
        length,
        destination,
        cancelled,
        () => _active.remove(name),
      );
    } on Object {
      _active.remove(name);
      rethrow;
    }
  }
}

class ResumeStagedFile implements StagedFile {
  ResumeStagedFile._(
    this.file,
    this._handle,
    this.offset,
    this._destination,
    this._cancelled,
    this._release,
  );

  final File file;
  RandomAccessFile? _handle;
  final int offset;
  final ReceiveDestination _destination;
  final bool Function() _cancelled;
  final void Function() _release;
  StagedFile? _target;
  Future<void>? _retirement;

  Stream<List<int>> readPrefix() => file.openRead(0, offset);

  @override
  String get location => _target?.location ?? _destination.label;

  @override
  Future<void> write(Uint8List bytes) async {
    await _handle!.writeFrom(bytes);
  }

  Future<void> _close() async {
    final handle = _handle;
    if (handle == null) return;
    _handle = null;
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> finish() async {
    await _close();
    final target = _target = await _destination.stage();
    await for (final bytes in file.openRead()) {
      if (_cancelled()) throw const TransferException('连接中断');
      await target.write(
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      );
    }
    await target.finish();
  }

  @override
  Future<ReceivedFile> publish(String name) async {
    final result = await _target!.publish(name);
    _target = null;
    await discard();
    return result;
  }

  Future<void> preserve() => _retirement ??= _retire(keep: true);

  @override
  Future<void> discard() => _retirement ??= _retire(keep: false);

  Future<void> _retire({required bool keep}) async {
    try {
      await _close();
    } finally {
      try {
        await _target?.discard();
      } finally {
        try {
          if (!keep) await removePartial(file);
        } finally {
          _release();
        }
      }
    }
  }
}
