#ifndef RUNNER_CONVERSATION_TOOLS_H_
#define RUNNER_CONVERSATION_TOOLS_H_

#include <windows.h>

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

bool LaunchEmail(HWND owner, const std::string& address);
std::optional<DWORD> StartScreenshot(HWND owner);
std::optional<std::vector<uint8_t>> ReadClipboardImage(
    HWND owner, std::optional<DWORD> after);

#endif  // RUNNER_CONVERSATION_TOOLS_H_
