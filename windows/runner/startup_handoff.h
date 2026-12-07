#ifndef RUNNER_STARTUP_HANDOFF_H_
#define RUNNER_STARTUP_HANDOFF_H_

#include <windows.h>

#include <array>
#include <optional>
#include <string>
#include <vector>

inline constexpr wchar_t kZeroWindowClass[] = L"ZERO_INNER_CHAT_WINDOW";
inline constexpr unsigned kMaxInspectedPaths = 129;

class StartupHandoff {
 public:
  enum class Result { start, forwarded, unavailable };
  struct Files {
    std::vector<std::string> paths;
    unsigned count = 0;
  };

  StartupHandoff() = default;
  ~StartupHandoff();
  StartupHandoff(const StartupHandoff&) = delete;
  StartupHandoff& operator=(const StartupHandoff&) = delete;
  Result StartOrForward(bool background, const std::vector<std::wstring>& paths);
  bool MarkReady(HWND window) const;
  void ClearReady(HWND window) const;
  std::optional<Files> Read(const COPYDATASTRUCT* message) const;

 private:
  HANDLE mapping_ = nullptr;
  std::array<BYTE, 16> token_{};
};

#endif
