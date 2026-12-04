import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import '../core/models.dart';

const _missingFile = TransferException('接收文件已移动或删除');
const _revealFailed = TransferException('无法在资源管理器定位接收文件');

final _shell = DynamicLibrary.open('shell32.dll');
final _parseShellItem = _shell
    .lookupFunction<
      Int32 Function(
        Pointer<Utf16>,
        Pointer<Void>,
        Pointer<Pointer<Void>>,
        Uint32,
        Pointer<Uint32>,
      ),
      int Function(
        Pointer<Utf16>,
        Pointer<Void>,
        Pointer<Pointer<Void>>,
        int,
        Pointer<Uint32>,
      )
    >('SHParseDisplayName');
final _selectShellItem = _shell
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Pointer<Void>>, Uint32),
      int Function(Pointer<Void>, int, Pointer<Pointer<Void>>, int)
    >('SHOpenFolderAndSelectItems');

Future<void> revealWindowsFile(String path) async {
  if (path.isEmpty || path.contains('\u0000')) throw _revealFailed;
  final file = File(path).absolute;
  if (!await file.exists()) throw _missingFile;
  final absolutePath = file.path;
  await Isolate.run(() => _reveal(absolutePath));
}

void _reveal(String path) {
  if (CoInitializeEx(COINIT_APARTMENTTHREADED).isError) throw _revealFailed;
  try {
    using((arena) {
      final name = path.toNativeUtf16(allocator: arena);
      final item = arena<Pointer<Void>>();
      try {
        final status = _parseShellItem(name, nullptr, item, 0, nullptr);
        if (status < 0 || item.value == nullptr) {
          if (!File(path).existsSync()) throw _missingFile;
          throw _revealFailed;
        }
        if (_selectShellItem(item.value, 0, nullptr, 0) < 0) {
          throw _revealFailed;
        }
      } finally {
        CoTaskMemFree(item.value);
      }
    });
  } finally {
    CoUninitialize();
  }
}
