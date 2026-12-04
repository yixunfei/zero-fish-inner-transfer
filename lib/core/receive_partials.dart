import 'dart:io';

import 'package:path/path.dart' as p;

import 'journal_file.dart';
import 'models.dart';

class ReceivePartials {
  ReceivePartials(this.directory);

  final Directory directory;
  final _active = <String>{};

  Future<File> create(Directory destination) async {
    await destination.create(recursive: true);
    final path = await destination.resolveSymbolicLinks();
    final name = '.zero-${newJobId()}.part';
    final file = File(p.join(path, name));
    final record = _record(name);
    _active.add(name);
    var registered = false;
    try {
      await replaceJournalFile(record, path);
      registered = true;
      return await file.create(exclusive: true);
    } on Object {
      if (registered) await removePartial(record);
      _active.remove(name);
      rethrow;
    }
  }

  Future<bool> discard(File file) async {
    final name = p.basename(file.path);
    try {
      final parent = file.parent;
      checkStagingDirectory(parent.path, await parent.resolveSymbolicLinks());
      final removed = await _deleteFile(file);
      await _deleteFile(_record(name));
      return removed;
    } finally {
      _active.remove(name);
    }
  }

  Future<void> releaseRegistration(File file) async {
    final name = p.basename(file.path);
    try {
      await _deleteFile(_record(name));
    } finally {
      _active.remove(name);
    }
  }

  Future<List<File>> cleanupCandidates() async {
    if (!await directory.exists()) return const [];
    return directory
        .list(followLinks: false)
        .where((entry) => entry is File)
        .cast<File>()
        .toList();
  }

  Future<int> cleanup(Directory destination, {List<File>? candidates}) async {
    await destination.create(recursive: true);
    final path = await destination.resolveSymbolicLinks();
    var removed = 0;
    for (final entity in candidates ?? await cleanupCandidates()) {
      final filename = p.basename(entity.path);
      if (partialFilePattern.hasMatch(filename)) {
        // Only a startup snapshot can identify abandoned registration writes.
        if (candidates != null) await removePartial(entity);
        continue;
      }
      final name = p.basenameWithoutExtension(filename);
      if (filename != '$name.json' ||
          !partialFilePattern.hasMatch(name) ||
          _active.contains(name)) {
        continue;
      }
      try {
        final recordedPath = await readJournalFile(entity);
        if (recordedPath is String &&
            p.equals(path, recordedPath) &&
            await discard(File(p.join(path, name)))) {
          removed++;
        }
      } on FormatException {
        // Keep malformed registrations without acting on them.
      } on FileSystemException {
        // A locked file or inaccessible registration can be retried later.
      }
    }
    return removed;
  }

  File _record(String name) => File(p.join(directory.path, '$name.json'));
}

void checkStagingDirectory(String path, String resolvedPath) {
  if (!p.equals(path, resolvedPath)) {
    throw FileSystemException('接收目录已变更', path);
  }
}

Future<bool> _deleteFile(File file) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }
  try {
    await file.delete();
    return true;
  } on PathNotFoundException {
    return false;
  }
}
