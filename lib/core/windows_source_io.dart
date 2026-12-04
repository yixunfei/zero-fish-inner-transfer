part of 'windows_receive_io.dart';

const _sourceChunkSize = 1024 * 1024;
const _windowsFileAsset =
    'package:zero_fish_inner_transfer/core/windows_receive_io.dart';

typedef WindowsSourceMetadata = ({
  int created,
  int written,
  int changed,
  int volume,
  (int, int) fileId,
});

final class _SourceMetadata extends Struct {
  @Int64()
  external int created;

  @Int64()
  external int written;

  @Int64()
  external int changed;

  @Uint64()
  external int volume;

  @Array(2)
  external Array<Uint64> fileId;

  WindowsSourceMetadata? get value {
    final id = (fileId[0], fileId[1]);
    if (created == 0 && written == 0 && id == (0, 0)) return null;
    return (
      created: created,
      written: written,
      changed: changed,
      volume: volume,
      fileId: id,
    );
  }
}

typedef _ReadSourceMetadata =
    Int32 Function(Pointer<Utf16>, Pointer<_SourceMetadata>);
Future<void>? _sourceMetadataPreparation;

@Native<_ReadSourceMetadata>(
  assetId: _windowsFileAsset,
  symbol: 'ZeroReadSourceMetadata',
)
external int _readSourceMetadata(
  Pointer<Utf16> path,
  Pointer<_SourceMetadata> metadata,
);

Future<void> prepareWindowsSourceMetadata() => _sourceMetadataPreparation ??=
    Isolate.run<void>(() {
      final binding = Native.addressOf<NativeFunction<_ReadSourceMetadata>>(
        _readSourceMetadata,
      );
      if (binding == nullptr) throw StateError('无法绑定 Windows 文件信息查询');
    }).onError((Object error, StackTrace stack) {
      _sourceMetadataPreparation = null;
      Error.throwWithStackTrace(error, stack);
    });

@Native<Uint32 Function(Pointer<Utf16>, Pointer<Pointer<Void>>)>(
  assetId: _windowsFileAsset,
  symbol: 'ZeroOpenSourceFile',
)
external int _openSourceFile(
  Pointer<Utf16> path,
  Pointer<Pointer<Void>> result,
);

@Native<
  Uint32 Function(Pointer<Void>, Pointer<Int64>, Pointer<_SourceMetadata>)
>(assetId: _windowsFileAsset, symbol: 'ZeroDescribeSourceFile')
external int _describeSourceFile(
  Pointer<Void> handle,
  Pointer<Int64> size,
  Pointer<_SourceMetadata> metadata,
);

@Native<
  Uint32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Pointer<Uint32>)
>(assetId: _windowsFileAsset, symbol: 'ZeroReadSourceFile')
external int _readSourceFile(
  Pointer<Void> handle,
  Pointer<Uint8> buffer,
  int capacity,
  Pointer<Uint32> count,
);

@Native<Void Function(Pointer<Void>)>(
  assetId: _windowsFileAsset,
  symbol: 'ZeroCloseSourceFile',
)
external void _closeSourceFile(Pointer<Void> handle);

Future<WindowsSourceMetadata?> readWindowsSourceMetadata(String filename) =>
    Isolate.run(
      () => using((arena) {
        final path = _extendedPath(filename).toNativeUtf16(allocator: arena);
        final metadata = arena<_SourceMetadata>();
        if (_readSourceMetadata(path, metadata) == 0) return null;
        return metadata.ref.value;
      }),
    );

Stream<Uint8List> readWindowsSource(
  String filename,
  int size,
  WindowsSourceMetadata? selected,
) async* {
  final replies = ReceivePort();
  final messages = StreamIterator<Object?>(replies);
  SendPort? requests;
  var started = false;
  var exited = false;

  Future<Object?> receive() async {
    final message = await messages.moveNext() ? messages.current : null;
    if (message == null) exited = true;
    return message;
  }

  try {
    await Isolate.spawn(
      _readWindowsSource,
      (
        filename: filename,
        size: size,
        selected: selected,
        replies: replies.sendPort,
      ),
      errorsAreFatal: true,
      onError: replies.sendPort,
      onExit: replies.sendPort,
    );
    started = true;
    final ready = await receive();
    if (ready is! SendPort) _sourceWorkerFailed(filename, ready);
    requests = ready;
    while (true) {
      requests.send(_SourceMessage.read);
      switch (await receive()) {
        case final TransferableTypedData bytes:
          yield bytes.materialize().asUint8List();
        case _SourceMessage.complete:
          return;
        case final Object? failure:
          _sourceWorkerFailed(filename, failure);
      }
    }
  } finally {
    if (started && !exited) {
      requests?.send(_SourceMessage.close);
      // An in-flight read retains its handle until the worker exits.
      while (await receive() != null) {}
    }
    replies.close();
    await messages.cancel();
  }
}

enum _SourceMessage { read, close, complete }

Future<void> _readWindowsSource(
  ({
    String filename,
    int size,
    WindowsSourceMetadata? selected,
    SendPort replies,
  })
  source,
) async {
  final requests = ReceivePort();
  final messages = StreamIterator<Object?>(requests);
  final arena = Arena();
  Pointer<Void>? opened;
  final filename = source.filename;
  try {
    source.replies.send(requests.sendPort);
    if (!await messages.moveNext() || messages.current != _SourceMessage.read) {
      return;
    }

    final path = _extendedPath(filename).toNativeUtf16(allocator: arena);
    final result = arena<Pointer<Void>>();
    _checkSourceError(_openSourceFile(path, result), filename, 'CreateFileW');
    final handle = opened = result.value;
    final size = arena<Int64>();
    final metadata = arena<_SourceMetadata>();
    final initialVersion = _describeWindowsSource(
      handle,
      size,
      metadata,
      filename,
    );
    if (initialVersion.$1 != source.size ||
        (source.selected != null && initialVersion.$2 != source.selected)) {
      throw FileSystemException('来源文件已变化，请重新选择', filename);
    }

    final buffer = arena<Uint8>(_sourceChunkSize);
    final count = arena<Uint32>();
    do {
      final error = _readSourceFile(handle, buffer, _sourceChunkSize, count);
      _checkSourceError(error, filename, 'ReadFile');
      if (count.value == 0) {
        if (_describeWindowsSource(handle, size, metadata, filename) !=
            initialVersion) {
          throw FileSystemException('来源文件已变化，请重新选择', filename);
        }
        source.replies.send(_SourceMessage.complete);
        return;
      }
      source.replies.send(
        TransferableTypedData.fromList([buffer.asTypedList(count.value)]),
      );
    } while (await messages.moveNext() &&
        messages.current == _SourceMessage.read);
  } on FileSystemException catch (error) {
    source.replies.send(error);
  } finally {
    if (opened != null) _closeSourceFile(opened);
    arena.releaseAll();
    requests.close();
    await messages.cancel();
  }
}

(int, WindowsSourceMetadata?) _describeWindowsSource(
  Pointer<Void> handle,
  Pointer<Int64> size,
  Pointer<_SourceMetadata> metadata,
  String filename,
) {
  final error = _describeSourceFile(handle, size, metadata);
  _checkSourceError(error, filename, 'GetFileSizeEx');
  return (size.value, metadata.ref.value);
}

Never _sourceWorkerFailed(String filename, Object? failure) {
  if (failure is FileSystemException) throw failure;
  final reason = failure is List && failure.isNotEmpty
      ? failure.first.toString()
      : null;
  throw FileSystemException(
    '无法读取来源',
    filename,
    reason == null ? null : OSError(reason),
  );
}

void _checkSourceError(int error, String filename, String operation) {
  if (error != 0) {
    throw FileSystemException('无法读取来源', filename, OSError(operation, error));
  }
}
