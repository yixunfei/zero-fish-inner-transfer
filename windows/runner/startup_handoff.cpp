#include "startup_handoff.h"

#include <bcrypt.h>
#include <sddl.h>
#include <shellapi.h>

#include <algorithm>
#include <cstring>
#include <memory>
#include <string_view>

#include "utils.h"

namespace {

constexpr wchar_t kReady[] = L"ZeroInnerChat.LaunchReady.v1";
constexpr ULONG_PTR kLaunchMessage = 0x5A45524F;
constexpr unsigned kPathLimit = 32767;
constexpr unsigned kHeaderWords = 16 / sizeof(wchar_t) + 1;
constexpr unsigned kMessageWords =
    kHeaderWords + kMaxInspectedPaths * (kPathLimit + 1);

struct SharedSession {
  DWORD process_id;
  std::array<BYTE, 16> token;
};

using Handle = std::unique_ptr<void, decltype(&::CloseHandle)>;

std::wstring UserSid(HANDLE process) {
  HANDLE raw = nullptr;
  if (!::OpenProcessToken(process, TOKEN_QUERY, &raw)) return {};
  Handle token(raw, ::CloseHandle);
  DWORD size = 0;
  ::GetTokenInformation(token.get(), TokenUser, nullptr, 0, &size);
  if (size == 0) return {};
  std::vector<BYTE> info(size);
  if (!::GetTokenInformation(token.get(), TokenUser, info.data(), size, &size)) {
    return {};
  }
  wchar_t* sid = nullptr;
  if (!::ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(info.data())->User.Sid,
                                &sid)) {
    return {};
  }
  std::wstring result(sid);
  ::LocalFree(sid);
  return result;
}

bool IsSameApplication(DWORD pid, const std::wstring& sid) {
  Handle process(::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid),
                 ::CloseHandle);
  if (!process || UserSid(process.get()) != sid) return false;
  std::wstring running(kPathLimit + 1, L'\0');
  DWORD running_size = static_cast<DWORD>(running.size());
  if (!::QueryFullProcessImageNameW(process.get(), 0, running.data(),
                                    &running_size)) {
    return false;
  }
  std::wstring current(kPathLimit + 1, L'\0');
  const DWORD current_size = ::GetModuleFileNameW(
      nullptr, current.data(), static_cast<DWORD>(current.size()));
  return current_size > 0 && current_size < current.size() &&
      ::CompareStringOrdinal(running.data(), static_cast<int>(running_size),
                             current.data(), static_cast<int>(current_size),
                             TRUE) == CSTR_EQUAL;
}

std::wstring AbsolutePath(const wchar_t* value) {
  if (!value || *value == L'\0') return {};
  const DWORD required = ::GetFullPathNameW(value, 0, nullptr, nullptr);
  if (required == 0 || required > kPathLimit + 1) return {};
  std::wstring path(required, L'\0');
  const DWORD length = ::GetFullPathNameW(value, required, path.data(), nullptr);
  if (length == 0 || length >= required) return {};
  path.resize(length);
  return path;
}

bool ForwardFiles(HWND window, const SharedSession& session) {
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (!argv || argc == 0) return false;
  const auto count = static_cast<unsigned>(argc - 1);
  const auto inspected = std::min(count, kMaxInspectedPaths);
  std::wstring payload(kHeaderWords, L'\0');
  std::memcpy(payload.data(), session.token.data(), session.token.size());
  payload[kHeaderWords - 1] = static_cast<wchar_t>(count - inspected);
  for (unsigned index = 0; index < inspected; ++index) {
    payload += AbsolutePath(argv[index + 1]);
    payload.push_back(L'\0');
  }
  ::LocalFree(argv);
  COPYDATASTRUCT message{kLaunchMessage,
                         static_cast<DWORD>(payload.size() * sizeof(wchar_t)),
                         payload.data()};
  ::AllowSetForegroundWindow(session.process_id);
  DWORD_PTR accepted = 0;
  return ::SendMessageTimeoutW(window, WM_COPYDATA, 0,
      reinterpret_cast<LPARAM>(&message), SMTO_ABORTIFHUNG | SMTO_BLOCK | SMTO_ERRORONEXIT,
      2000, &accepted) != 0 && accepted == TRUE;
}

}  // namespace

StartupHandoff::~StartupHandoff() {
  if (mapping_) ::CloseHandle(mapping_);
}

StartupHandoff::Result StartupHandoff::StartOrForward(bool background) {
  const auto sid = UserSid(::GetCurrentProcess());
  if (sid.empty()) return Result::unavailable;
  const auto name = L"Local\\ZeroInnerChat.Launch.v1." + sid;
  const auto access = L"D:P(A;;GA;;;SY)(A;;GA;;;" + sid + L")";
  PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (!::ConvertStringSecurityDescriptorToSecurityDescriptorW(
          access.c_str(), SDDL_REVISION_1, &descriptor, nullptr)) {
    return Result::unavailable;
  }
  SECURITY_ATTRIBUTES security{sizeof(security), descriptor, FALSE};
  ::SetLastError(ERROR_SUCCESS);
  HANDLE handle = ::CreateFileMappingW(INVALID_HANDLE_VALUE, &security,
                                      PAGE_READWRITE, 0, sizeof(SharedSession),
                                      name.c_str());
  const bool existing = ::GetLastError() == ERROR_ALREADY_EXISTS;
  ::LocalFree(descriptor);
  Handle mapping(handle, ::CloseHandle);
  if (!mapping) return Result::unavailable;

  if (!existing) {
    if (::BCryptGenRandom(nullptr, token_.data(), static_cast<ULONG>(token_.size()),
                          BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
      return Result::unavailable;
    }
    auto* view = ::MapViewOfFile(mapping.get(), FILE_MAP_WRITE, 0, 0,
                                sizeof(SharedSession));
    if (!view) return Result::unavailable;
    const SharedSession session{::GetCurrentProcessId(), token_};
    std::memcpy(view, &session, sizeof(session));
    ::UnmapViewOfFile(view);
    mapping_ = mapping.release();
    return Result::start;
  }

  // The ready marker is published after the existing window can accept paths.
  const auto deadline = ::GetTickCount64() + 8000;
  do {
    HWND window = nullptr;
    while ((window = ::FindWindowExW(nullptr, window, kZeroWindowClass,
                                     nullptr)) != nullptr) {
      if (::GetPropW(window, kReady) == nullptr) continue;
      auto* view = ::MapViewOfFile(mapping.get(), FILE_MAP_READ, 0, 0,
                                  sizeof(SharedSession));
      if (!view) return Result::unavailable;
      SharedSession session{};
      std::memcpy(&session, view, sizeof(session));
      ::UnmapViewOfFile(view);
      DWORD pid = 0;
      ::GetWindowThreadProcessId(window, &pid);
      if (pid == session.process_id && IsSameApplication(pid, sid)) {
        if (background) return Result::forwarded;
        return ForwardFiles(window, session)
            ? Result::forwarded : Result::unavailable;
      }
    }
    ::Sleep(40);
  } while (::GetTickCount64() < deadline);
  return Result::unavailable;
}

bool StartupHandoff::MarkReady(HWND window) const {
  return ::SetPropW(window, kReady, reinterpret_cast<HANDLE>(1)) != FALSE;
}

void StartupHandoff::ClearReady(HWND window) const {
  ::RemovePropW(window, kReady);
}

std::optional<StartupHandoff::Files> StartupHandoff::Read(
    const COPYDATASTRUCT* message) const {
  if (!message || message->dwData != kLaunchMessage || !message->lpData ||
      message->cbData % sizeof(wchar_t) != 0 ||
      message->cbData / sizeof(wchar_t) < kHeaderWords ||
      message->cbData / sizeof(wchar_t) > kMessageWords ||
      std::memcmp(message->lpData, token_.data(), token_.size()) != 0) {
    return std::nullopt;
  }
  const auto* data = static_cast<const wchar_t*>(message->lpData);
  const std::wstring_view raw(data, message->cbData / sizeof(wchar_t));
  const auto limited = static_cast<unsigned>(raw[kHeaderWords - 1]);
  Files files;
  unsigned inspected = 0;
  for (size_t start = kHeaderWords; start < raw.size();) {
    const size_t end = raw.find(L'\0', start);
    if (end == std::wstring_view::npos || end - start > kPathLimit ||
        ++inspected > kMaxInspectedPaths) {
      return std::nullopt;
    }
    auto path = Utf8FromUtf16(data + start);
    if (!path.empty()) files.paths.push_back(std::move(path));
    start = end + 1;
  }
  if (limited != 0 && inspected != kMaxInspectedPaths) return std::nullopt;
  files.count = inspected + limited;
  return files;
}
