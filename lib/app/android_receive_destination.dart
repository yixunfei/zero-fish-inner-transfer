import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/services.dart';

import '../core/models.dart';
import '../core/received_files.dart';

const _publicationUnconfirmed = TransferException('接收文件保存结果待核对，请查看接收目录');

class AndroidReceivePermissionLost extends FileSystemException {
  const AndroidReceivePermissionLost(String label) : super('接收目录授权已失效', label);
}

class AndroidReceiveDestination implements ReceiveDestination {
  AndroidReceiveDestination(
    this._channel,
    Map<Object?, Object?> location, {
    this._onPermissionLost,
  }) : _tree = location['tree'] as String,
       label = location['label'] as String;

  final MethodChannel _channel;
  final String _tree;
  final void Function(AndroidReceiveDestination)? _onPermissionLost;
  bool _permissionLost = false;

  bool get permissionLost => _permissionLost;

  @override
  final String label;

  // All document trees use the same native receive worker.
  @override
  Object get storageKey => AndroidReceiveDestination;

  Future<T?> _call<T>(
    String operation, [
    Map<String, Object?> data = const {},
  ]) async {
    try {
      return await _channel.invokeMethod<T>(operation, {
        'tree': _tree,
        ...data,
      });
    } on PlatformException catch (error) {
      if (error.code == 'receive_tree_publish_unconfirmed') {
        throw _publicationUnconfirmed;
      }
      if (error.code == 'receive_tree_list_busy') {
        throw TransferException(error.message ?? '接收目录仍在读取，请稍后重试');
      }
      if (error.code == 'receive_tree_permission') {
        if (!_permissionLost) {
          _permissionLost = true;
          _onPermissionLost?.call(this);
        }
        throw AndroidReceivePermissionLost(label);
      }
      throw FileSystemException(
        error.message ?? '无法访问所选接收目录',
        label,
        error.code == 'disk_full' ? const OSError('ENOSPC', 28) : null,
      );
    }
  }

  @override
  Future<bool> hasSpace(int bytes) async {
    try {
      return (await _call<int>('receiveTreeSpace'))! >= bytes;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 28) return false;
      rethrow;
    }
  }

  @override
  Future<int> removePartials() async =>
      (await _call<int>('receiveTreeCleanup'))!;

  @override
  Future<StagedFile> stage() async =>
      _AndroidStagedFile(this, (await _call<String>('receiveTreeStage'))!);

  @override
  Future<List<ReceivedFile>> listFiles() async {
    final entries = (await _call<List<Object?>>('receiveTreeList'))!;
    return entries
        .map((entry) => _file(entry as Map))
        .where((file) => validFilename(file.name))
        .toList();
  }
}

ReceivedFile _file(Map<Object?, Object?> data) =>
    ReceivedFile(data['name'] as String, data['source'] as String);

class _AndroidStagedFile implements StagedFile {
  _AndroidStagedFile(this._destination, this._id);

  final AndroidReceiveDestination _destination;
  final String _id;
  final _buffer = BytesBuilder(copy: false);

  @override
  String get location => _destination.label;

  @override
  Future<void> write(Uint8List bytes) async {
    _buffer.add(bytes);
    if (_buffer.length >= 256 * 1024) await _flush();
  }

  Future<void> _flush() async {
    if (_buffer.isEmpty) return;
    await _destination._call<void>('receiveTreeWrite', {
      'id': _id,
      'bytes': _buffer.takeBytes(),
    });
  }

  @override
  Future<void> finish() async {
    await _flush();
    await _destination._call<void>('receiveTreeFinish', {'id': _id});
  }

  @override
  Future<ReceivedFile> publish(String name) async {
    final result = await _destination._call<Map<Object?, Object?>>(
      'receiveTreePublish',
      {'id': _id, 'name': name},
    );
    final file = _file(result!);
    if (!validFilename(file.name)) throw _publicationUnconfirmed;
    return file;
  }

  @override
  Future<void> discard() async {
    _buffer.clear();
    try {
      await _destination._call<void>('receiveTreeDiscard', {'id': _id});
    } on FileSystemException {
      // The native stage remains recorded for cleanup when the folder is accessible.
    }
  }
}
