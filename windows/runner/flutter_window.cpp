#include "flutter_window.h"

#include <cstdint>
#include <optional>
#include <shellapi.h>
#include <shobjidl.h>
#include <utility>
#include <variant>
#include <wrl/client.h>

#include <flutter/standard_method_codec.h>

#include "conversation_tools.h"
#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "startup_handoff.h"
#include "utils.h"

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

constexpr UINT kTrayMessage = WM_APP + 31;
constexpr UINT kExitApplication = WM_APP + 32;
constexpr UINT kOpen = 101;
constexpr UINT kExit = 102;
const UINT kTaskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");

struct PathSelection {
  EncodableList paths;
  int64_t count = 0;
};

EncodableValue EncodeFiles(PathSelection selection,
                           std::optional<POINT> position = std::nullopt) {
  const auto inspected = selection.count > kMaxInspectedPaths
                             ? kMaxInspectedPaths
                             : selection.count;
  const auto unreadable =
      inspected - static_cast<int64_t>(selection.paths.size());
  EncodableMap fields{
      {EncodableValue("paths"), EncodableValue(std::move(selection.paths))},
      {EncodableValue("unreadable"), EncodableValue(unreadable)},
      {EncodableValue("limited"), EncodableValue(selection.count - inspected)},
  };
  if (position) {
    fields.emplace(EncodableValue("x"), EncodableValue(static_cast<int32_t>(position->x)));
    fields.emplace(EncodableValue("y"), EncodableValue(static_cast<int32_t>(position->y)));
  }
  return EncodableValue(std::move(fields));
}

std::optional<std::string> FilePath(IShellItem* item) {
  PWSTR path = nullptr;
  if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
    return std::nullopt;
  }
  auto text = Utf8FromUtf16(path);
  CoTaskMemFree(path);
  if (text.empty()) return std::nullopt;
  return text;
}

std::optional<PathSelection> PickPaths(HWND owner, bool directory, bool media) {
  ComPtr<IFileOpenDialog> dialog;
  if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                              CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(dialog.GetAddressOf())))) {
    return std::nullopt;
  }
  FILEOPENDIALOGOPTIONS options = 0;
  if (FAILED(dialog->GetOptions(&options)) ||
      FAILED(dialog->SetOptions(
          options | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST |
          (directory ? FOS_PICKFOLDERS : FOS_ALLOWMULTISELECT)))) {
    return std::nullopt;
  }
  if (media) {
    const COMDLG_FILTERSPEC filter{
        L"\u56fe\u7247\u548c\u89c6\u9891",
        L"*.png;*.jpg;*.jpeg;*.gif;*.webp;*.heic;*.heif;*.avif;*.bmp;"
        L"*.mp4;*.mov;*.webm;*.mkv;*.avi;*.m4v;*.wmv;*.3gp;*.mpeg;*.mpg"};
    if (FAILED(dialog->SetFileTypes(1, &filter))) return std::nullopt;
  }
  const HRESULT status = dialog->Show(owner);
  if (status == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return PathSelection{};
  if (FAILED(status)) return std::nullopt;
  if (directory) {
    ComPtr<IShellItem> item;
    if (FAILED(dialog->GetResult(item.GetAddressOf()))) return std::nullopt;
    const auto path = FilePath(item.Get());
    if (!path) return std::nullopt;
    PathSelection selected;
    selected.count = 1;
    selected.paths.emplace_back(*path);
    return selected;
  }
  ComPtr<IShellItemArray> items;
  DWORD count = 0;
  if (FAILED(dialog->GetResults(items.GetAddressOf())) ||
      FAILED(items->GetCount(&count))) {
    return std::nullopt;
  }
  PathSelection selection;
  selection.count = count;
  for (DWORD number = 0; number < count && number < kMaxInspectedPaths; number++) {
    ComPtr<IShellItem> item;
    if (FAILED(items->GetItemAt(number, item.GetAddressOf()))) continue;
    const auto path = FilePath(item.Get());
    if (path) selection.paths.emplace_back(*path);
  }
  return selection;
}

PathSelection DroppedPaths(HDROP drop, bool release = true) {
  const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  PathSelection selection;
  selection.count = count;
  for (UINT number = 0; number < count && number < kMaxInspectedPaths; number++) {
    const UINT length = DragQueryFileW(drop, number, nullptr, 0);
    std::wstring path(length + 1, L'\0');
    if (DragQueryFileW(drop, number, path.data(), length + 1) != 0) {
      auto text = Utf8FromUtf16(path.c_str());
      if (!text.empty()) selection.paths.emplace_back(std::move(text));
    }
  }
  if (release) DragFinish(drop);
  return selection;
}

std::optional<PathSelection> ClipboardPaths(HWND owner) {
  if (!OpenClipboard(owner)) return std::nullopt;
  const auto drop = static_cast<HDROP>(GetClipboardData(CF_HDROP));
  auto selection = drop ? DroppedPaths(drop, false) : PathSelection{};
  CloseClipboard();
  return selection;
}

bool OpenDirectory(HWND owner, const std::string& path) {
  if (path.empty() || path.find('\0') != std::string::npos) return false;
  const int length = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                           path.c_str(), -1, nullptr, 0);
  if (length == 0) return false;
  std::wstring folder(length, L'\0');
  if (::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.c_str(), -1,
                            folder.data(), length) == 0) {
    return false;
  }
  const DWORD attributes = ::GetFileAttributesW(folder.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES ||
      (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    return false;
  }
  SHELLEXECUTEINFOW request{};
  request.cbSize = sizeof(request);
  request.fMask = SEE_MASK_FLAG_NO_UI;
  request.hwnd = owner;
  request.lpVerb = L"explore";
  request.lpFile = folder.c_str();
  request.nShow = SW_SHOWNORMAL;
  return ::ShellExecuteExW(&request) != FALSE;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             const StartupHandoff& handoff, bool background)
    : project_(project), handoff_(handoff), background_(background) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  platform_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(), "zero_inner_chat/platform",
      &flutter::StandardMethodCodec::GetInstance());
  platform_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        const auto& name = call.method_name();
        if (name == "exitApplication") {
          result->Success();
          PostMessageW(GetHandle(), kExitApplication, 0, 0);
          return;
        }
        if (name == "showIncomingRequest") {
          const HWND window = GetHandle();
          if (!IsWindowVisible(window)) {
            ShowWindow(window, SW_SHOWNOACTIVATE);
          }
          if (GetForegroundWindow() != window) {
            FLASHWINFO flash{sizeof(FLASHWINFO), window, FLASHW_TRAY, 3, 0};
            FlashWindowEx(&flash);
          }
          result->Success();
          return;
        }
        if (name == "openDirectory") {
          const auto* path = std::get_if<std::string>(call.arguments());
          if (path && OpenDirectory(GetHandle(), *path)) {
            result->Success();
          } else {
            result->Error("open_directory_failed");
          }
          return;
        }
        if (name == "composeEmail") {
          const auto* address = std::get_if<std::string>(call.arguments());
          if (address && LaunchEmail(GetHandle(), *address)) {
            result->Success();
          } else {
            result->Error("no_mail_app");
          }
          return;
        }
        if (name == "startScreenshot") {
          if (const auto sequence = StartScreenshot(GetHandle())) {
            result->Success(EncodableValue(static_cast<int64_t>(*sequence)));
          } else {
            result->Error("snipping_unavailable");
          }
          return;
        }
        if (name == "clipboardImage") {
          std::optional<DWORD> after;
          if (const auto* short_sequence = std::get_if<int32_t>(call.arguments())) {
            after = static_cast<DWORD>(*short_sequence);
          } else if (const auto* long_sequence = std::get_if<int64_t>(call.arguments())) {
            after = static_cast<DWORD>(*long_sequence);
          }
          auto bytes = ReadClipboardImage(GetHandle(), after);
          if (bytes) {
            result->Success(EncodableValue(std::move(*bytes)));
          } else {
            result->Success();
          }
          return;
        }
        if (name == "clipboardFiles") {
          auto selection = ClipboardPaths(GetHandle());
          if (selection) {
            result->Success(EncodeFiles(std::move(*selection)));
          } else {
            result->Error("clipboard_unavailable");
          }
          return;
        }
        if (name != "pickFiles" && name != "pickDirectory" && name != "pickMedia") {
          result->NotImplemented();
          return;
        }
        const bool directory = name == "pickDirectory";
        auto selection = PickPaths(GetHandle(), directory, name == "pickMedia");
        if (selection) {
          result->Success(directory ? EncodableValue(std::move(selection->paths))
                                    : EncodeFiles(std::move(*selection)));
        } else {
          result->Error("picker_failed");
        }
      });
  launch_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(), "zero_inner_chat/desktop_launch",
      &flutter::StandardMethodCodec::GetInstance());
  launch_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "ready") {
      result->NotImplemented();
      return;
    }
    ready_for_launch_ = handoff_.MarkReady(GetHandle());
    result->Success();
  });
  DragAcceptFiles(GetHandle(), TRUE);

  tray_added_ = AddTrayIcon(GetHandle());
  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (!background_ || !tray_added_) Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

bool FlutterWindow::AddTrayIcon(HWND hwnd) {
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = hwnd;
  icon.uID = 1;
  icon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  icon.uCallbackMessage = kTrayMessage;
  icon.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(icon.szTip, L"zero fish inner transfer");
  return Shell_NotifyIconW(NIM_ADD, &icon) != FALSE;
}

void FlutterWindow::OpenWindow(HWND hwnd) {
  background_ = false;
  ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  // The first ShowWindow call can be overridden by STARTUPINFO (SW_HIDE).
  if (!IsWindowVisible(hwnd)) ShowWindow(hwnd, SW_SHOW);
  if (!SetForegroundWindow(hwnd)) FlashWindow(hwnd, TRUE);
}

void FlutterWindow::OnDestroy() {
  if (launch_) {
    launch_->SetMethodCallHandler(nullptr);
    launch_.reset();
  }
  if (platform_) {
    platform_->SetMethodCallHandler(nullptr);
    platform_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kTaskbarCreated && kTaskbarCreated != 0) {
    tray_added_ = AddTrayIcon(hwnd);
    if (!tray_added_) OpenWindow(hwnd);
    return 0;
  }
  if (message == kExitApplication) {
    DestroyWindow(hwnd);
    return 0;
  }
  if (message == WM_CLOSE) {
    if (!tray_added_) tray_added_ = AddTrayIcon(hwnd);
    if (tray_added_) {
      background_ = true;
      ShowWindow(hwnd, SW_HIDE);
    } else {
      DestroyWindow(hwnd);
    }
    return 0;
  }
  if (message == kTrayMessage) {
    if (lparam == WM_LBUTTONUP) OpenWindow(hwnd);
    if (lparam == WM_RBUTTONUP) {
      HMENU menu = CreatePopupMenu();
      if (!menu) return 0;
      AppendMenuW(menu, MF_STRING, kOpen, L"\u6253\u5f00");
      AppendMenuW(menu, MF_STRING, kExit, L"\u9000\u51fa");
      POINT point{};
      GetCursorPos(&point);
      SetForegroundWindow(hwnd);
      const auto choice = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON,
                                         point.x, point.y, 0, hwnd, nullptr);
      DestroyMenu(menu);
      PostMessageW(hwnd, WM_NULL, 0, 0);
      if (choice == kOpen) OpenWindow(hwnd);
      if (choice == kExit) DestroyWindow(hwnd);
    }
    return 0;
  }
  if (message == WM_DESTROY) {
    NOTIFYICONDATAW icon{};
    icon.cbSize = sizeof(icon);
    icon.hWnd = hwnd;
    icon.uID = 1;
    if (tray_added_) Shell_NotifyIconW(NIM_DELETE, &icon);
    ready_for_launch_ = false;
    handoff_.ClearReady(hwnd);
  }
  if (message == WM_COPYDATA) {
    if (!ready_for_launch_ || !platform_) return FALSE;
    auto launch = handoff_.Read(reinterpret_cast<const COPYDATASTRUCT*>(lparam));
    if (!launch) return FALSE;
    if (launch->count != 0) {
      PathSelection selection;
      selection.count = launch->count;
      for (auto& path : launch->paths) {
        selection.paths.emplace_back(std::move(path));
      }
      platform_->InvokeMethod(
          "desktopFiles",
          std::make_unique<EncodableValue>(EncodeFiles(std::move(selection))));
    }
    OpenWindow(hwnd);
    return TRUE;
  }
  if (message == WM_DROPFILES) {
    const auto drop = reinterpret_cast<HDROP>(wparam);
    POINT position{};
    const bool inside = DragQueryPoint(drop, &position) != FALSE;
    std::optional<POINT> view_position;
    if (inside && flutter_controller_) {
      // Flutter hit tests use physical pixels relative to its child view.
      HWND view = flutter_controller_->view()->GetNativeWindow();
      MapWindowPoints(hwnd, view, &position, 1);
      view_position = position;
    }
    auto selection = DroppedPaths(drop);
    if (platform_) {
      platform_->InvokeMethod(
          "desktopFiles",
          std::make_unique<EncodableValue>(
              EncodeFiles(std::move(selection), view_position)));
    }
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
