#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdint>
#include <cwchar>
#include <string>

#include "flutter_window.h"
#include "utils.h"

// The name that makes one running app per data folder: the default data folder
// gets a fixed name, a data folder set by RUNMYAI_DATA_DIR one of its own (so a
// copy of the app with its own data runs beside the usual one).
static std::wstring InstanceName() {
  std::wstring name = L"com.runmyai.runmyai";
  DWORD size = ::GetEnvironmentVariableW(L"RUNMYAI_DATA_DIR", nullptr, 0);
  if (size == 0) return name;
  std::wstring dir(size, L'\0');
  dir.resize(::GetEnvironmentVariableW(L"RUNMYAI_DATA_DIR", dir.data(), size));
  DWORD full_size = ::GetFullPathNameW(dir.c_str(), 0, nullptr, nullptr);
  if (full_size > 0) {
    std::wstring full(full_size, L'\0');
    full.resize(::GetFullPathNameW(dir.c_str(), full_size, full.data(), nullptr));
    if (!full.empty()) dir = full;
  }
  while (dir.size() > 3 && (dir.back() == L'\\' || dir.back() == L'/')) {
    dir.pop_back();
  }
  // Paths are the same in any case on Windows.
  ::CharLowerBuffW(dir.data(), static_cast<DWORD>(dir.size()));
  uint64_t hash = 14695981039346656037ull;  // FNV-1a
  for (wchar_t c : dir) {
    hash = (hash ^ static_cast<uint64_t>(c)) * 1099511628211ull;
  }
  wchar_t hex[17];
  swprintf(hex, 17, L"%016llx", static_cast<unsigned long long>(hash));
  return name + L".d" + hex;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // One running app per data folder. A second start asks the running one to
  // come forward (and lets it take the foreground) and ends.
  const std::wstring instance_name = InstanceName();
  const UINT activate_message =
      ::RegisterWindowMessageW((instance_name + L".activate").c_str());
  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, FALSE, (L"Local\\" + instance_name).c_str());
  if (instance_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ::CloseHandle(instance_mutex);
    ::AllowSetForegroundWindow(ASFW_ANY);
    if (activate_message != 0) {
      ::PostMessageW(HWND_BROADCAST, activate_message, 0, 0);
    }
    return EXIT_SUCCESS;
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

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, activate_message, &instance_mutex);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Run My AI", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();

  const bool restart = window.restart_requested();
  if (instance_mutex != nullptr) ::CloseHandle(instance_mutex);
  if (restart) {
    // The app was started again while it was closing: now that this one has
    // ended (and its name is free), start it once more with the same command
    // line and environment.
    wchar_t path[MAX_PATH];
    DWORD length = ::GetModuleFileNameW(nullptr, path, MAX_PATH);
    if (length > 0 && length < MAX_PATH) {
      std::wstring line = ::GetCommandLineW();
      STARTUPINFOW startup = {sizeof(startup)};
      PROCESS_INFORMATION process = {};
      if (::CreateProcessW(path, line.data(), nullptr, nullptr, FALSE, 0,
                           nullptr, nullptr, &startup, &process)) {
        ::CloseHandle(process.hThread);
        ::CloseHandle(process.hProcess);
      }
    }
  }
  return EXIT_SUCCESS;
}
