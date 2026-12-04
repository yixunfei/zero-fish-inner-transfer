import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import '../core/journal_file.dart';
import '../core/models.dart';

const folderArchiveDirectory = 'outgoing-folders';
const _maxFolderEntries = 10000;
final _ownedArchive = RegExp(r'^[0-9a-f]{32}\.(zip|part)$');

Future<({File file, String name})> archiveDesktopFolder(
  String folder,
  Directory working,
) async {
  await working.create(recursive: true);
  final root = Directory(p.normalize(Directory(folder).absolute.path));
  final name = '${p.basename(root.path)}.zip';
  if (!validFilename(name, maxBytes: maxOfferedFilenameBytes)) {
    throw const TransferException('文件夹名称不能用于发送');
  }
  final cache = await working.resolveSymbolicLinks();
  final source = await root.resolveSymbolicLinks();
  if (p.equals(source, cache) || p.isWithin(source, cache)) {
    throw const TransferException('请选择独立的文件夹，发送目录不能包含应用缓存');
  }
  final target = p.join(cache, '${newJobId()}.zip');
  await Isolate.run(() => _writeArchive(source, p.basename(root.path), target));
  return (file: File(target), name: name);
}

Future<void> _writeArchive(String source, String name, String target) async {
  final temporary = File(p.setExtension(target, '.part'));
  final output = OutputFileStream(temporary.path);
  final zip = ZipEncoder(streamed: true)..startEncode(output, level: 1);
  try {
    zip.add(ArchiveFile.directory(name));
    var count = 1;
    var size = 0;
    await for (final item in Directory(
      source,
    ).list(recursive: true, followLinks: false)) {
      if (++count > _maxFolderEntries) {
        throw const TransferException('一个文件夹最多包含 10,000 个文件和子文件夹');
      }
      final parts = p.split(p.relative(item.path, from: source));
      if (parts.length > 64 || parts.any((part) => !validFilename(part))) {
        throw const TransferException('文件夹包含不受支持的文件名或层级');
      }
      final entry = [name, ...parts].join('/');
      if (item is Link) {
        throw const TransferException('文件夹包含链接，请选择原文件所在的目录');
      }
      final real = await item.resolveSymbolicLinks();
      if (!p.isWithin(source, real)) {
        throw const TransferException('文件夹包含指向外部位置的文件');
      }
      if (item is Directory) {
        zip.add(ArchiveFile.directory(entry));
      } else if (item is File) {
        final file = File(real);
        final before = await file.stat();
        if (before.type != FileSystemEntityType.file ||
            (size += before.size) > maxBatchBytes) {
          throw const TransferException('文件夹超过 64 GiB 或包含不可读取的文件');
        }
        final stream = InputFileStream(file.path);
        try {
          zip.add(ArchiveFile.stream(entry, stream));
        } finally {
          stream.closeSync();
        }
        final after = await file.stat();
        if (before.size != after.size || before.modified != after.modified) {
          throw const TransferException('打包时文件发生变化，请重新选择');
        }
      }
    }
    zip.endEncode();
    await output.close();
    if (await temporary.length() > maxBatchBytes) {
      throw const TransferException('打包后超过 64 GiB');
    }
    await temporary.rename(target);
  } finally {
    await output.close();
    await removePartial(temporary);
  }
}

Future<void> cleanFolderArchives(Directory directory) async {
  if (!await directory.exists()) return;
  final cutoff = DateTime.now().subtract(historyRetention);
  await for (final item in directory.list(followLinks: false)) {
    if (item is File &&
        _ownedArchive.hasMatch(p.basename(item.path)) &&
        (await item.lastModified()).isBefore(cutoff)) {
      await removePartial(item);
    }
  }
}
