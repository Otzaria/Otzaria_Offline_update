#include "startup_log.h"

#include <windows.h>

#include <cstdio>

#include "utils.h"

namespace {

std::wstring ExecutableDir() {
  std::wstring path(32768, L'\0');
  const DWORD length = ::GetModuleFileNameW(
      nullptr, &path[0], static_cast<DWORD>(path.size()));
  if (length == 0 || length >= path.size()) {
    return std::wstring();
  }
  path.resize(length);
  const size_t separator = path.find_last_of(L'\\');
  return separator == std::wstring::npos ? std::wstring()
                                         : path.substr(0, separator);
}

std::wstring LocalAppData() {
  wchar_t buffer[MAX_PATH];
  const DWORD length =
      ::GetEnvironmentVariableW(L"LOCALAPPDATA", buffer, MAX_PATH);
  return length == 0 || length >= MAX_PATH ? std::wstring()
                                           : std::wstring(buffer, length);
}

// GetVersionEx answers from the manifest; RtlGetVersion reports the real build.
std::string WindowsVersion() {
  using RtlGetVersionFn = LONG(WINAPI*)(OSVERSIONINFOW*);
  const HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll");
  const auto query = ntdll == nullptr
                         ? nullptr
                         : reinterpret_cast<RtlGetVersionFn>(
                               ::GetProcAddress(ntdll, "RtlGetVersion"));
  OSVERSIONINFOW info = {sizeof(info)};
  if (query == nullptr || query(&info) != 0) {
    return "?";
  }
  return std::to_string(info.dwMajorVersion) + "." +
         std::to_string(info.dwMinorVersion) + "." +
         std::to_string(info.dwBuildNumber);
}

std::string DisplayAdapter() {
  DISPLAY_DEVICEW device = {sizeof(device)};
  for (DWORD i = 0; ::EnumDisplayDevicesW(nullptr, i, &device, 0); i++) {
    if ((device.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0) {
      return Utf8FromUtf16(device.DeviceString);
    }
  }
  return "?";
}

// Appends `line` to `<root>\<folder>\logs\launcher.log`.
std::wstring Append(const std::wstring& root, const wchar_t* folder,
                    const std::string& line) {
  if (root.empty()) {
    return std::wstring();
  }
  std::wstring path = root + L"\\" + folder;
  ::CreateDirectoryW(path.c_str(), nullptr);
  path += L"\\logs";
  ::CreateDirectoryW(path.c_str(), nullptr);
  path += L"\\launcher.log";
  const HANDLE file = ::CreateFileW(path.c_str(), FILE_APPEND_DATA,
                                    FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                                    OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return std::wstring();
  }
  DWORD written = 0;
  const BOOL ok = ::WriteFile(file, line.data(),
                              static_cast<DWORD>(line.size()), &written,
                              nullptr);
  ::CloseHandle(file);
  return ok && written == line.size() ? path : std::wstring();
}

}  // namespace

namespace startup_log {

std::wstring RecordEngineFailure() {
  SYSTEMTIME now;
  ::GetLocalTime(&now);
  char timestamp[32];
  sprintf_s(timestamp, "%04u-%02u-%02uT%02u:%02u:%02u.%03u", now.wYear,
            now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond,
            now.wMilliseconds);
  // The layout `parseLauncherLog` reads.
  const std::string line =
      std::string(timestamp) +
      " [ERROR] Startup failure: the Flutter engine or window could not be "
      "created | version " FLUTTER_VERSION " | windows " +
      WindowsVersion() + " | display " + DisplayAdapter() + "\n";

  // Same folders as `AppPaths`: next to the exe, else this user's machine.
  const std::wstring written = Append(ExecutableDir(), L"OtzariaData", line);
  if (!written.empty()) {
    return written;
  }
  return Append(LocalAppData(), L"OtzariaOfflineUpdate", line);
}

}  // namespace startup_log
