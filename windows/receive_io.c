#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <string.h>

typedef struct {
  LONGLONG created;
  LONGLONG written;
  LONGLONG changed;
  ULONGLONG volume;
  ULONGLONG file_id[2];
} SourceMetadata;

// Read the thread-local error before returning across the Dart FFI boundary.
static DWORD FailureCode(void) {
  const DWORD code = GetLastError();
  return code == ERROR_SUCCESS ? ERROR_GEN_FAILURE : code;
}

__declspec(dllexport) DWORD ZeroMoveFile(const wchar_t* source,
                                         const wchar_t* destination) {
  if (!MoveFileW(source, destination)) return FailureCode();
  return ERROR_SUCCESS;
}

__declspec(dllexport) DWORD ZeroGetAvailableBytes(const wchar_t* directory,
                                                  ULONGLONG* bytes) {
  ULARGE_INTEGER available;
  if (!GetDiskFreeSpaceExW(directory, &available, NULL, NULL)) {
    return FailureCode();
  }
  *bytes = available.QuadPart;
  return ERROR_SUCCESS;
}

static LONGLONG FileTimeValue(FILETIME time) {
  return (LONGLONG)(((ULONGLONG)time.dwHighDateTime << 32) | time.dwLowDateTime);
}

static BOOL DescribeSourceMetadata(HANDLE file, SourceMetadata* metadata) {
  memset(metadata, 0, sizeof(*metadata));
  FILE_BASIC_INFO basic;
  if (!GetFileInformationByHandleEx(file, FileBasicInfo, &basic, sizeof(basic))) {
    FILETIME created, written;
    if (!GetFileTime(file, &created, NULL, &written)) return FALSE;
    metadata->created = FileTimeValue(created);
    metadata->written = FileTimeValue(written);
    return TRUE;
  }

  metadata->created = basic.CreationTime.QuadPart;
  metadata->written = basic.LastWriteTime.QuadPart;
  FILE_ID_INFO identity;
  if (GetFileInformationByHandleEx(file, FileIdInfo, &identity, sizeof(identity))) {
    memcpy(metadata->file_id, identity.FileId.Identifier, sizeof(metadata->file_id));
    if (metadata->file_id[0] != 0 || metadata->file_id[1] != 0) {
      metadata->changed = basic.ChangeTime.QuadPart;
      metadata->volume = identity.VolumeSerialNumber;
    }
  }
  return TRUE;
}

__declspec(dllexport) BOOL ZeroReadSourceMetadata(const wchar_t* path,
                                                  SourceMetadata* metadata) {
  HANDLE file = CreateFileW(path, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
  if (file == INVALID_HANDLE_VALUE) return FALSE;
  const BOOL described = DescribeSourceMetadata(file, metadata);
  CloseHandle(file);
  return described;
}

__declspec(dllexport) DWORD ZeroOpenSourceFile(const wchar_t* path, HANDLE* opened) {
  HANDLE file = CreateFileW(path, GENERIC_READ,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, NULL);
  if (file == INVALID_HANDLE_VALUE) return FailureCode();
  if (GetFileType(file) != FILE_TYPE_DISK) {
    CloseHandle(file);
    return ERROR_INVALID_HANDLE;
  }
  *opened = file;
  return ERROR_SUCCESS;
}

__declspec(dllexport) DWORD ZeroDescribeSourceFile(HANDLE file, LONGLONG* size,
                                                   SourceMetadata* metadata) {
  LARGE_INTEGER length;
  if (!GetFileSizeEx(file, &length)) return FailureCode();
  *size = length.QuadPart;
  DescribeSourceMetadata(file, metadata);
  return ERROR_SUCCESS;
}

__declspec(dllexport) DWORD ZeroReadSourceFile(HANDLE file, BYTE* buffer,
                                               DWORD capacity, DWORD* count) {
  if (!ReadFile(file, buffer, capacity, count, NULL)) {
    const DWORD error = FailureCode();
    if (error != ERROR_HANDLE_EOF) return error;
    *count = 0;
  }
  return ERROR_SUCCESS;
}

__declspec(dllexport) void ZeroCloseSourceFile(HANDLE file) {
  CloseHandle(file);
}
