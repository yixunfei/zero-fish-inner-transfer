import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

part 'windows_source_io.dart';

@Native<Uint32 Function(Pointer<Utf16>, Pointer<Utf16>)>(symbol: 'ZeroMoveFile')
external int _moveFile(Pointer<Utf16> source, Pointer<Utf16> destination);

@Native<Uint32 Function(Pointer<Utf16>, Pointer<Uint64>)>(
  symbol: 'ZeroGetAvailableBytes',
)
external int _getAvailableBytes(
  Pointer<Utf16> directory,
  Pointer<Uint64> bytes,
);

bool moveWindowsFileWithoutReplacing(String source, String destination) {
  return using((arena) {
    final from = _extendedPath(source).toNativeUtf16(allocator: arena);
    final to = _extendedPath(destination).toNativeUtf16(allocator: arena);
    final code = _moveFile(from, to);
    if (code == 0) return true;
    if (code == 80 || code == 183) return false;
    throw FileSystemException(
      '无法发布文件',
      destination,
      OSError('MoveFileW', code),
    );
  });
}

int readWindowsAvailableBytes(String directory) => using((arena) {
  final path = _extendedPath(directory).toNativeUtf16(allocator: arena);
  final available = arena<Uint64>();
  final code = _getAvailableBytes(path, available);
  if (code != 0) {
    throw FileSystemException(
      '无法读取磁盘可用空间',
      directory,
      OSError('GetDiskFreeSpaceExW', code),
    );
  }
  return available.value;
});

String _extendedPath(String value) {
  final absolute = p.normalize(p.absolute(value));
  if (absolute.startsWith(r'\\?\')) return absolute;
  if (absolute.startsWith(r'\\')) return '\\\\?\\UNC\\${absolute.substring(2)}';
  return '\\\\?\\$absolute';
}
