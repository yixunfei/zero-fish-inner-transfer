#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <algorithm>

#include "flutter_window.h"
#include "startup_handoff.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  auto args = GetCommandLineArguments();
  const bool has_arguments = !args.empty();
  args.erase(std::remove(args.begin(), args.end(), L"--background"), args.end());
  const bool background = has_arguments && args.empty();
  StartupHandoff handoff;
  const auto launch = handoff.StartOrForward(background, args);
  if (launch == StartupHandoff::Result::forwarded) return EXIT_SUCCESS;
  if (launch == StartupHandoff::Result::unavailable) {
    ::MessageBoxW(nullptr,
                  L"\u65e0\u6cd5\u542f\u52a8\u6216\u8054\u7cfb\u6b63\u5728\u8fd0\u884c\u7684 zero fish inner transfer\u3002"
                  L"\u8bf7\u7a0d\u540e\u91cd\u8bd5\uff0c\u6216\u5728\u5df2\u6253\u5f00\u7684\u7a97\u53e3\u4e2d\u9009\u62e9\u6587\u4ef6\u3002",
                  L"zero fish inner transfer", MB_OK | MB_ICONWARNING);
    return EXIT_FAILURE;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> paths;
  for (const auto& path : args) paths.push_back(Utf8FromUtf16(path.c_str()));
  project.set_dart_entrypoint_arguments(std::move(paths));

  FlutterWindow window(project, handoff, background);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1100, 780);
  if (!window.Create(L"zero fish inner transfer", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  BOOL status;
  while ((status = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return status == -1 ? EXIT_FAILURE : static_cast<int>(msg.wParam);
}
