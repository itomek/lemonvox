#pragma once

#include <windows.h>
#include <cstdio>
#include <string>

namespace lemonvox::win {

// Opt in by creating the file. Never log audio, text, endpoints or device names.
inline void recording_log(const wchar_t *event, double seconds = -1,
    const wchar_t *error = L"none", int status = 0) {
    wchar_t root[MAX_PATH];
    const auto length = GetEnvironmentVariableW(L"LOCALAPPDATA", root, MAX_PATH);
    if (!length || length >= MAX_PATH) return;
    const auto path = std::wstring(root) + L"\\LemonVox\\recording.log";
    HANDLE file = CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
        nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    LARGE_INTEGER size{};
    if (GetFileSizeEx(file, &size) && size.QuadPart < 4 * 1024 * 1024) {
        SYSTEMTIME t{};
        GetSystemTime(&t);
        char line[256];
        const int count = sprintf_s(line, "%04u-%02u-%02uT%02u:%02u:%02u.%03uZ pid=%lu %ls ",
            t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, t.wMilliseconds,
            GetCurrentProcessId(), event);
        const int tail = seconds >= 0
            ? sprintf_s(line + count, sizeof(line) - count, "audio_min=%.3f audio_sec=%.3f\r\n", seconds / 60, seconds)
            : sprintf_s(line + count, sizeof(line) - count, "error=%ls http=%d\r\n", error, status);
        DWORD written{};
        WriteFile(file, line, static_cast<DWORD>(count + tail), &written, nullptr);
    }
    CloseHandle(file);
}

} // namespace lemonvox::win
