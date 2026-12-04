import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'receive_partials.dart';
import 'windows_receive_io.dart';

bool isDiskFull(FileSystemException error) {
  final code = error.osError?.errorCode;
  return Platform.isWindows ? code == 112 || code == 39 : code == 28;
}

class ReceivedFile {
  const ReceivedFile(this.name, this.source);

  final String name;
  final String source;
}

abstract interface class ReceiveDestination {
  String get label;
  // Paths that share pending storage work must have the same key.
  Object get storageKey;
  // File batches require a writable directory even when their total is zero.
  Future<bool> hasSpace(int bytes);
  Future<int> removePartials();
  Future<StagedFile> stage();
  Future<List<ReceivedFile>> listFiles();
}

abstract interface class StagedFile {
  String get location;
  Future<void> write(Uint8List bytes);
  Future<void> finish();
  // A successful publish consumes the stage and releases its registration.
  Future<ReceivedFile> publish(String name);
  Future<void> discard();
}

class ReceivedFiles implements ReceiveDestination {
  const ReceivedFiles(this.directory, this.availableBytes, this.partials);

  final Directory directory;
  final FutureOr<int> Function(String path) availableBytes;
  final ReceivePartials partials;

  @override
  String get label => Platform.isAndroid ? '应用接收目录' : directory.path;

  @override
  Object get storageKey => p.canonicalize(directory.path);

  Future<void> prepare() async {
    await directory.create(recursive: true);
  }

  @override
  Future<int> removePartials({List<File>? candidates}) =>
      partials.cleanup(directory, candidates: candidates);

  @override
  Future<bool> hasSpace(int bytes) async {
    if (bytes > 0) {
      await prepare();
      if (await availableBytes(directory.path) < bytes) return false;
    }
    await verifyWritable();
    return true;
  }

  Future<void> verifyWritable() async {
    final probe = await partials.create(directory);
    await partials.discard(probe);
  }

  @override
  Future<StagedFile> stage() async {
    final partial = await partials.create(directory);
    try {
      return _LocalStagedFile(
        this,
        partial,
        await partial.open(mode: FileMode.write),
      );
    } on FileSystemException {
      await _discard(partial);
      rethrow;
    }
  }

  Future<void> _discard(File partial) async {
    try {
      await partials.discard(partial);
    } on FileSystemException {
      // Keep the registration for cleanup when the destination is accessible.
    }
  }

  @override
  Future<List<ReceivedFile>> listFiles() async {
    if (!await directory.exists()) return [];
    final files = <ReceivedFile>[];
    await for (final entity in directory.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is File && validFilename(name)) {
        files.add(ReceivedFile(name, entity.path));
      }
    }
    return files;
  }
}

class _LocalStagedFile implements StagedFile {
  _LocalStagedFile(this.destination, File partial, this._writer)
    : _partial = partial,
      location = Platform.isAndroid ? destination.label : partial.parent.path;

  final ReceivedFiles destination;
  File? _partial;
  RandomAccessFile? _writer;

  @override
  final String location;

  @override
  Future<void> write(Uint8List bytes) async {
    await _writer!.writeFrom(bytes);
  }

  @override
  Future<void> finish() async {
    final writer = _writer!;
    await writer.flush();
    await writer.close();
    _writer = null;
  }

  @override
  Future<ReceivedFile> publish(String name) async {
    final partial = _partial!;
    final path = await _publishInWorker(partial.path, name);
    _partial = null;
    try {
      await destination.partials.releaseRegistration(partial);
    } on FileSystemException {
      // Startup cleanup can remove the registration for the moved file.
    }
    return ReceivedFile(p.basename(path), path);
  }

  @override
  Future<void> discard() async {
    final partial = _partial;
    if (partial == null) return;
    try {
      await _writer?.close();
    } on FileSystemException {
      // The item already has an error or its transfer was interrupted.
    } finally {
      _writer = null;
      await destination._discard(partial);
    }
  }
}

Future<String> _publishInWorker(String stagedPath, String filename) =>
    Isolate.run(() => _publishStaged(stagedPath, filename));

String _publishStaged(String stagedPath, String filename) {
  if (!validFilename(filename)) {
    throw const FormatException('无效的接收文件名');
  }
  // The stage already resolved the configured directory, which can be a link.
  final staged = File(stagedPath);
  final parent = staged.parent;
  final directory = parent.path;
  checkStagingDirectory(directory, parent.resolveSymbolicLinksSync());
  final ext = p.extension(filename);
  final stem = p.basenameWithoutExtension(filename);
  for (var number = 1; number <= 10000; number++) {
    final name = number == 1 ? filename : '$stem ($number)$ext';
    final destination = p.join(directory, name);
    if (_publishExclusive(staged, destination)) return destination;
  }
  throw FileSystemException('同名文件过多', directory);
}

bool _publishExclusive(File source, String destination) {
  if (Platform.isWindows) {
    return moveWindowsFileWithoutReplacing(source.path, destination);
  }
  // The Android private receive directory has one writer, protected by the
  // profile lock and the receiver's single active batch.
  if (FileSystemEntity.typeSync(destination, followLinks: false) !=
      FileSystemEntityType.notFound) {
    return false;
  }
  source.renameSync(destination);
  return true;
}

Future<int> windowsAvailableBytes(String directory) =>
    Isolate.run(() => readWindowsAvailableBytes(directory));
