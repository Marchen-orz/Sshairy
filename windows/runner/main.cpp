#include <dwmapi.h>
#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shellapi.h>
#include <shlobj.h>
#include <windows.h>

#include <algorithm>
#include <cwchar>
#include <fstream>
#include <memory>
#include <optional>
#include <regex>
#include <sstream>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "resource.h"
#include "utils.h"

// Skia unless the user chose Impeller (docs/DESIGN.md ADR-11). The engine takes the renderer only at startup,
// so this reads the settings file the app writes. The default data folder is what path_provider derives from
// Runner.rc (CompanyName\ProductName under the roaming app data folder), or `sshairy-data` beside the portable
// launcher. When the data lives elsewhere, the app mirrors the choice into that folder's data-location.json
// (docs/DATA_DIRECTORY.md §2).
static std::optional<bool> ReadRenderer(const std::wstring &path) {
  std::ifstream file(path);
  if (!file) return std::nullopt;
  std::stringstream text;
  text << file.rdbuf();
  std::smatch match;
  const std::string contents = text.str();
  if (!std::regex_search(contents, match, std::regex(R"json("renderer"\s*:\s*"(skia|impeller)")json"))) {
    return std::nullopt;
  }
  return match[1] != "skia";
}

static bool UseImpeller() {
  // Integration tests inject temporary Dart data; skip the native preference read as well. They run Skia unless
  // SSHAIRY_TEST_IMPELLER=1, which the frame-timing probe uses to compare both.
  wchar_t isolated[2] = {};
  if (::GetEnvironmentVariableW(L"SSHAIRY_TEST_ISOLATED", isolated, 2) == 1 &&
      isolated[0] == L'1') {
    wchar_t impeller[2] = {};
    return ::GetEnvironmentVariableW(L"SSHAIRY_TEST_IMPELLER", impeller, 2) == 1 && impeller[0] == L'1';
  }
  std::wstring folder;
  wchar_t portable[MAX_PATH] = {};
  const DWORD length = ::GetEnvironmentVariableW(L"SSHAIRY_PORTABLE_ROOT", portable, MAX_PATH);
  if (length > 0 && length < MAX_PATH) {
    folder = std::wstring(portable) + L"\\sshairy-data";
  } else {
    wchar_t *app_data = nullptr;
    if (FAILED(::SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr, &app_data))) {
      ::CoTaskMemFree(app_data);
      return false;
    }
    folder = std::wstring(app_data) + L"\\dev.sshairy\\sshairy";
    ::CoTaskMemFree(app_data);
  }
  if (const auto mirrored = ReadRenderer(folder + L"\\data-location.json")) return *mirrored;
  return ReadRenderer(folder + L"\\settings.json").value_or(false);
}

// Waits for the process named by |pid_text| to exit; one that is already gone counts as exited.
static bool WaitForParent(const wchar_t* pid_text, void (*tick)(void*) = nullptr, void* context = nullptr) {
  wchar_t* end = nullptr;
  const DWORD pid = std::wcstoul(pid_text, &end, 10);
  if (end == pid_text || *end != L'\0' || pid == 0 || pid == ::GetCurrentProcessId()) {
    return false;
  }
  const HANDLE parent = ::OpenProcess(SYNCHRONIZE, FALSE, pid);
  if (parent != nullptr) {
    const ULONGLONG start = ::GetTickCount64();
    bool exited = false;
    while (::GetTickCount64() - start < 120 * 1000) {
      const DWORD result = ::WaitForSingleObject(parent, tick ? 50 : 120 * 1000);
      if (result == WAIT_OBJECT_0) {
        exited = true;
        break;
      }
      if (result != WAIT_TIMEOUT) break;
      if (tick) tick(context);
    }
    ::CloseHandle(parent);
    return exited;
  }
  return ::GetLastError() == ERROR_INVALID_PARAMETER;
}

// Updating a running installation would keep its executable and DLLs locked.
// A detached copy of the runner waits for the old process, without starting Flutter.
static std::optional<int> FinishUpdate() {
  int count = 0;
  std::unique_ptr<wchar_t*, decltype(&::LocalFree)> args(
      ::CommandLineToArgvW(::GetCommandLineW(), &count), ::LocalFree);
  if (!args || count < 2 || std::wcscmp(args.get()[1], L"--finish-update") != 0) {
    return std::nullopt;
  }
  if (count != 4) return EXIT_FAILURE;
  if (!WaitForParent(args.get()[2])) return EXIT_FAILURE;

  SHELLEXECUTEINFOW launch = {};
  launch.cbSize = sizeof(launch);
  launch.fMask = SEE_MASK_NOASYNC | SEE_MASK_NOCLOSEPROCESS;
  launch.lpVerb = L"open";
  launch.lpFile = args.get()[3];
  launch.nShow = SW_SHOWNORMAL;
  if (!::ShellExecuteExW(&launch)) return EXIT_FAILURE;
  if (launch.hProcess != nullptr) {
    ::AllowSetForegroundWindow(::GetProcessId(launch.hProcess));
    ::CloseHandle(launch.hProcess);
  }
  return EXIT_SUCCESS;
}

// The in-app updater unpacks a release beside the installation (docs/DESKTOP_PLATFORMS.md) and quits. This copy of the
// new runner runs from the unpacked folder, so it locks nothing it replaces: it waits for the old process, sets every
// file it replaces aside as `.sshairy-old`, copies the new ones in and deletes the old ones. Any failure puts all of
// them back and records the version in apply-failed.txt beside the unpacked folders, so the app falls back to the
// installer next time. It never starts Flutter.
static constexpr wchar_t kOldSuffix[] = L".sshairy-old";
static constexpr wchar_t kStagedMarker[] = L".sshairy-staged";

static bool IsFile(const std::wstring& path) {
  const DWORD attributes = ::GetFileAttributesW(path.c_str());
  return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static bool IsAbsolutePath(const std::wstring& path) {
  if (path.rfind(L"\\\\", 0) == 0) return true;
  const wchar_t drive = path.empty() ? L'\0' : path[0];
  return path.size() > 3 && ((drive >= L'A' && drive <= L'Z') || (drive >= L'a' && drive <= L'z')) &&
         path[1] == L':' && path[2] == L'\\';
}

static std::wstring TrimBackslashes(std::wstring path) {
  while (path.size() > 3 && path.back() == L'\\') path.pop_back();
  return path;
}

// Every file below |root| as a path relative to it. A link or an unreadable folder fails the whole listing.
static bool ListFiles(const std::wstring& root, const std::wstring& relative, std::vector<std::wstring>& files) {
  const std::wstring folder = relative.empty() ? root : root + L"\\" + relative;
  WIN32_FIND_DATAW entry;
  const HANDLE find = ::FindFirstFileW((folder + L"\\*").c_str(), &entry);
  if (find == INVALID_HANDLE_VALUE) return false;
  bool ok = true;
  do {
    const std::wstring name = entry.cFileName;
    if (name == L"." || name == L"..") continue;
    if ((entry.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      ok = false;
      break;
    }
    const std::wstring child = relative.empty() ? name : relative + L"\\" + name;
    if ((entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      if (!ListFiles(root, child, files)) {
        ok = false;
        break;
      }
    } else if (child != kStagedMarker) {
      files.push_back(child);
    }
  } while (::FindNextFileW(find, &entry));
  ::FindClose(find);
  return ok;
}

static bool EnsureFolder(const std::wstring& folder) {
  const int result = ::SHCreateDirectoryExW(nullptr, folder.c_str(), nullptr);
  return result == ERROR_SUCCESS || result == ERROR_ALREADY_EXISTS || result == ERROR_FILE_EXISTS;
}

// Antivirus and the shell may hold a file for a moment after the old process exits.
static bool SetAside(const std::wstring& target) {
  const std::wstring old = target + kOldSuffix;
  for (int attempt = 0; attempt < 20; ++attempt) {
    if (::MoveFileExW(target.c_str(), old.c_str(), MOVEFILE_REPLACE_EXISTING)) return true;
    ::Sleep(250);
  }
  return false;
}

// Compact borderless progress card shown only during an explicit "Restart and update".
class UpdateProgressWindow {
 public:
  UpdateProgressWindow() = default;
  ~UpdateProgressWindow() { Close(); }

  void Show(HINSTANCE instance) {
    dark_ = IsDarkMode();
    label_ = PRIMARYLANGID(::GetUserDefaultUILanguage()) == LANG_CHINESE
                 ? L"\u6b63\u5728\u66f4\u65b0 Sshairy\u2026"
                 : L"Updating Sshairy\u2026";
    const WNDCLASSEXW wc = {
        sizeof(WNDCLASSEXW), CS_HREDRAW | CS_VREDRAW, WndProc, 0, 0, instance, nullptr,
        ::LoadCursorW(nullptr, IDC_ARROW), nullptr, nullptr, kClassName, nullptr,
    };
    ::RegisterClassExW(&wc);
    const HMONITOR monitor = ::MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
    MONITORINFO info = {sizeof(info)};
    ::GetMonitorInfoW(monitor, &info);
    const UINT dpi = ::GetDpiForSystem();
    dpi_ = dpi > 0 ? dpi : 96;
    const int width = Scale(340);
    const int height = Scale(88);
    const int x = info.rcWork.left + (info.rcWork.right - info.rcWork.left - width) / 2;
    const int y = info.rcWork.top + (info.rcWork.bottom - info.rcWork.top - height) / 2;
    icon_ = static_cast<HICON>(
        ::LoadImageW(instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON, Scale(20), Scale(20), LR_DEFAULTCOLOR));
    font_ = ::CreateFontW(-Scale(14), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                          CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
    sub_font_ = ::CreateFontW(-Scale(12), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                              CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
    hwnd_ = ::CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, kClassName, label_.c_str(), WS_POPUP, x, y, width,
                              height, nullptr, nullptr, instance, this);
    if (hwnd_ == nullptr) return;
    // Windows 11 rounded corners when available; older builds silently ignore the attribute.
    const DWORD corner = 2;  // DWMWCP_ROUND
    ::DwmSetWindowAttribute(hwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, &corner, sizeof(corner));
    ::ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
    ::UpdateWindow(hwnd_);
    shown_at_ = ::GetTickCount64();
    Pump();
  }

  // Keeps the card up until it has been visible for [ms], so a fast replace is not just a flicker.
  void HoldFor(ULONGLONG ms) {
    if (hwnd_ == nullptr) return;
    while (::GetTickCount64() - shown_at_ < ms) {
      Pump();
      ::Sleep(16);
    }
  }

  void SetProgress(int done, int total) {
    if (hwnd_ == nullptr) return;
    const int pct = total > 0 ? std::clamp((done * 100) / total, 0, 100) : 0;
    const ULONGLONG now = ::GetTickCount64();
    if (pct != percent_ && (pct == 100 || now - last_paint_ >= 33)) {
      percent_ = pct;
      last_paint_ = now;
      ::InvalidateRect(hwnd_, nullptr, FALSE);
      ::UpdateWindow(hwnd_);
    }
    Pump();
  }

  void Pump() {
    if (hwnd_ == nullptr) return;
    MSG msg;
    while (::PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      ::TranslateMessage(&msg);
      ::DispatchMessageW(&msg);
    }
  }

  void Close() {
    if (hwnd_ != nullptr) {
      ::DestroyWindow(hwnd_);
      hwnd_ = nullptr;
    }
    if (icon_ != nullptr) {
      ::DestroyIcon(icon_);
      icon_ = nullptr;
    }
    if (font_ != nullptr) {
      ::DeleteObject(font_);
      font_ = nullptr;
    }
    if (sub_font_ != nullptr) {
      ::DeleteObject(sub_font_);
      sub_font_ = nullptr;
    }
  }

 private:
  static constexpr wchar_t kClassName[] = L"SSHAIRY_UPDATE_PROGRESS";
  ULONGLONG shown_at_ = 0;

  int Scale(int logical) const { return ::MulDiv(logical, static_cast<int>(dpi_), 96); }

  static bool IsDarkMode() {
    DWORD value = 1;
    DWORD size = sizeof(value);
    const LSTATUS status = ::RegGetValueW(
        HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
        L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size);
    return status == ERROR_SUCCESS && value == 0;
  }

  void Paint(HDC dc, const RECT& rect) const {
    const COLORREF bg = dark_ ? RGB(30, 32, 38) : RGB(250, 251, 253);
    const COLORREF border = dark_ ? RGB(58, 63, 74) : RGB(214, 220, 230);
    const COLORREF fg = dark_ ? RGB(236, 240, 246) : RGB(24, 28, 36);
    const COLORREF muted = dark_ ? RGB(156, 166, 182) : RGB(96, 106, 122);
    const COLORREF track = dark_ ? RGB(52, 57, 68) : RGB(224, 230, 238);
    const COLORREF accent = dark_ ? RGB(96, 165, 250) : RGB(37, 99, 235);

    const HBRUSH bg_brush = ::CreateSolidBrush(bg);
    ::FillRect(dc, &rect, bg_brush);
    ::DeleteObject(bg_brush);

    const HBRUSH border_brush = ::CreateSolidBrush(border);
    ::FrameRect(dc, &rect, border_brush);
    ::DeleteObject(border_brush);

    const int pad_x = Scale(20);
    const int pad_y = Scale(18);
    const int icon_size = Scale(20);
    if (icon_ != nullptr) {
      ::DrawIconEx(dc, pad_x, pad_y, icon_, icon_size, icon_size, 0, nullptr, DI_NORMAL);
    }

    ::SetBkMode(dc, TRANSPARENT);
    const HGDIOBJ old_font = ::SelectObject(dc, font_);
    ::SetTextColor(dc, fg);
    RECT title_rect = {pad_x + icon_size + Scale(10), pad_y - Scale(1), rect.right - pad_x - Scale(46),
                       pad_y + icon_size + Scale(2)};
    ::DrawTextW(dc, label_.c_str(), -1, &title_rect, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

    ::SelectObject(dc, sub_font_);
    ::SetTextColor(dc, muted);
    const std::wstring pct_text = std::to_wstring(percent_) + L"%";
    RECT pct_rect = {rect.right - pad_x - Scale(44), pad_y - Scale(1), rect.right - pad_x,
                     pad_y + icon_size + Scale(2)};
    ::DrawTextW(dc, pct_text.c_str(), -1, &pct_rect, DT_RIGHT | DT_VCENTER | DT_SINGLELINE);
    ::SelectObject(dc, old_font);

    const int bar_h = std::max(Scale(5), 4);
    const int bar_y = rect.bottom - pad_y - bar_h;
    const int bar_w = rect.right - pad_x * 2;
    const int radius = bar_h;
    const HPEN null_pen = static_cast<HPEN>(::GetStockObject(NULL_PEN));
    const HGDIOBJ old_pen = ::SelectObject(dc, null_pen);
    const HBRUSH track_brush = ::CreateSolidBrush(track);
    const HGDIOBJ old_brush = ::SelectObject(dc, track_brush);
    ::RoundRect(dc, pad_x, bar_y, pad_x + bar_w + 1, bar_y + bar_h + 1, radius, radius);
    ::SelectObject(dc, old_brush);
    ::DeleteObject(track_brush);

    const int fill_w = (bar_w * percent_) / 100;
    if (fill_w > 0) {
      const HBRUSH accent_brush = ::CreateSolidBrush(accent);
      ::SelectObject(dc, accent_brush);
      ::RoundRect(dc, pad_x, bar_y, pad_x + std::max(fill_w, bar_h) + 1, bar_y + bar_h + 1, radius, radius);
      ::SelectObject(dc, old_brush);
      ::DeleteObject(accent_brush);
    }
    ::SelectObject(dc, old_pen);
  }

  static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    if (msg == WM_NCCREATE) {
      const auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
      ::SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
      return TRUE;
    }
    auto* self = reinterpret_cast<UpdateProgressWindow*>(::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (msg == WM_PAINT && self != nullptr) {
      PAINTSTRUCT ps;
      const HDC dc = ::BeginPaint(hwnd, &ps);
      RECT client;
      ::GetClientRect(hwnd, &client);
      const HDC mem = ::CreateCompatibleDC(dc);
      const HBITMAP bmp = ::CreateCompatibleBitmap(dc, client.right, client.bottom);
      const HGDIOBJ old_bmp = ::SelectObject(mem, bmp);
      self->Paint(mem, client);
      ::BitBlt(dc, 0, 0, client.right, client.bottom, mem, 0, 0, SRCCOPY);
      ::SelectObject(mem, old_bmp);
      ::DeleteObject(bmp);
      ::DeleteDC(mem);
      ::EndPaint(hwnd, &ps);
      return 0;
    }
    return ::DefWindowProcW(hwnd, msg, wparam, lparam);
  }

  HWND hwnd_ = nullptr;
  HICON icon_ = nullptr;
  HFONT font_ = nullptr;
  HFONT sub_font_ = nullptr;
  UINT dpi_ = 96;
  bool dark_ = false;
  int percent_ = 0;
  ULONGLONG last_paint_ = 0;
  std::wstring label_;
};

static bool ReplaceFiles(const std::wstring& staged, const std::wstring& install,
                         UpdateProgressWindow* progress = nullptr) {
  std::vector<std::wstring> files;
  if (!ListFiles(staged, L"", files) || files.empty()) return false;
  std::vector<std::wstring> set_aside;
  std::vector<std::wstring> written;
  const int total = static_cast<int>(files.size());
  int done = 0;
  bool ok = true;
  for (const std::wstring& relative : files) {
    const std::wstring target = install + L"\\" + relative;
    if (!EnsureFolder(target.substr(0, target.find_last_of(L'\\')))) {
      ok = false;
      break;
    }
    const DWORD attributes = ::GetFileAttributesW(target.c_str());
    if (attributes != INVALID_FILE_ATTRIBUTES) {
      if ((attributes & FILE_ATTRIBUTE_DIRECTORY) != 0 || !SetAside(target)) {
        ok = false;
        break;
      }
      set_aside.push_back(target);
    }
    // Recorded before the copy, so a half-written file is removed again on failure.
    written.push_back(target);
    if (!::CopyFileW((staged + L"\\" + relative).c_str(), target.c_str(), FALSE)) {
      ok = false;
      break;
    }
    ++done;
    if (progress != nullptr) progress->SetProgress(done, total);
  }
  if (ok) {
    for (const std::wstring& target : set_aside) ::DeleteFileW((target + kOldSuffix).c_str());
    return true;
  }
  for (const std::wstring& target : written) ::DeleteFileW(target.c_str());
  for (const std::wstring& target : set_aside) {
    ::MoveFileExW((target + kOldSuffix).c_str(), target.c_str(), MOVEFILE_REPLACE_EXISTING);
  }
  return false;
}

// The version the unpacked folder holds, written beside the unpacked folders where the app looks for it.
static void RecordFailure(const std::wstring& staged) {
  std::ifstream marker(staged + L"\\" + kStagedMarker);
  std::string version;
  std::getline(marker, version);
  while (!version.empty() && (version.back() == '\r' || version.back() == ' ')) version.pop_back();
  const size_t slash = staged.find_last_of(L'\\');
  if (version.empty() || slash == std::wstring::npos) return;
  std::ofstream out(staged.substr(0, slash) + L"\\apply-failed.txt", std::ios::binary | std::ios::trunc);
  out << version;
}

static void StartApp(const std::wstring& install) {
  const std::wstring executable = install + L"\\sshairy.exe";
  std::wstring command = L"\"" + executable + L"\" --relaunch";
  STARTUPINFOW startup = {};
  startup.cb = sizeof(startup);
  startup.dwFlags = STARTF_USESHOWWINDOW;
  startup.wShowWindow = SW_SHOWNORMAL;
  PROCESS_INFORMATION info = {};
  if (::CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr, FALSE, 0, nullptr, install.c_str(),
                       &startup, &info)) {
    ::AllowSetForegroundWindow(info.dwProcessId);
    ::CloseHandle(info.hThread);
    ::CloseHandle(info.hProcess);
    return;
  }
  SHELLEXECUTEINFOW launch = {};
  launch.cbSize = sizeof(launch);
  launch.fMask = SEE_MASK_NOASYNC | SEE_MASK_NOCLOSEPROCESS;
  launch.lpVerb = L"open";
  launch.lpFile = executable.c_str();
  launch.lpParameters = L"--relaunch";
  launch.lpDirectory = install.c_str();
  launch.nShow = SW_SHOWNORMAL;
  if (::ShellExecuteExW(&launch) && launch.hProcess != nullptr) {
    ::AllowSetForegroundWindow(::GetProcessId(launch.hProcess));
    ::CloseHandle(launch.hProcess);
  }
}

// sshairy.exe --apply-update <pid of the old process> <unpacked folder> <install folder> <1 to start the app again>
static std::optional<int> ApplyUpdate(HINSTANCE instance) {
  int count = 0;
  std::unique_ptr<wchar_t*, decltype(&::LocalFree)> args(
      ::CommandLineToArgvW(::GetCommandLineW(), &count), ::LocalFree);
  if (!args || count < 2 || std::wcscmp(args.get()[1], L"--apply-update") != 0) {
    return std::nullopt;
  }
  if (count != 6) return EXIT_FAILURE;
  const std::wstring staged = TrimBackslashes(args.get()[3]);
  const std::wstring install = TrimBackslashes(args.get()[4]);
  const bool relaunch = std::wcscmp(args.get()[5], L"1") == 0;
  // Only an installation (it has sshairy.exe) and a finished unpack (it carries the marker) are touched.
  if (!IsAbsolutePath(staged) || !IsAbsolutePath(install) || _wcsicmp(staged.c_str(), install.c_str()) == 0 ||
      !IsFile(install + L"\\sshairy.exe") || !IsFile(staged + L"\\sshairy.exe") ||
      !IsFile(staged + L"\\" + kStagedMarker)) {
    return EXIT_FAILURE;
  }
  UpdateProgressWindow progress;
  if (relaunch) progress.Show(instance);
  auto pump = [](void* data) { static_cast<UpdateProgressWindow*>(data)->Pump(); };
  if (!WaitForParent(args.get()[2], relaunch ? +pump : nullptr, &progress)) return EXIT_FAILURE;
  const bool replaced = ReplaceFiles(staged, install, relaunch ? &progress : nullptr);
  if (!replaced) RecordFailure(staged);
  // The new window takes a moment to appear; starting it before the card goes leaves no blank gap.
  if (relaunch) StartApp(install);
  progress.HoldFor(1500);
  progress.Close();
  return replaced ? EXIT_SUCCESS : EXIT_FAILURE;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  if (const auto update = FinishUpdate()) {
    ::CoUninitialize();
    return *update;
  }
  if (const auto update = ApplyUpdate(instance)) {
    ::CoUninitialize();
    return *update;
  }

  // An ID no shortcut carries: under the implicit one the taskbar button takes the icon of the Start menu shortcut
  // that targets this exe and ignores the window icons switched with the theme.
  ::SetCurrentProcessExplicitAppUserModelID(L"dev.sshairy.sshairy");

  flutter::DartProject project(L"data");

  bool impeller = UseImpeller();
  project.set_impeller_switch(impeller ? flutter::ImpellerSwitch::Enabled
                                       : flutter::ImpellerSwitch::Disabled);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  const auto relaunch_arg = std::remove(command_line_arguments.begin(),
                                        command_line_arguments.end(),
                                        "--relaunch");
  const bool relaunch = relaunch_arg != command_line_arguments.end();
  command_line_arguments.erase(relaunch_arg, command_line_arguments.end());
  command_line_arguments.push_back(impeller ? "--renderer=impeller"
                                            : "--renderer=skia");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, relaunch);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Sshairy", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }
  window.PrepareExit();
  ::CoUninitialize();
  // Dart's ShutdownGuard has already flushed every store, closed connections/PTYs and removed the tray icon;
  // FlutterEngineShutdown on Windows otherwise stalls ~7 seconds tearing down worker/ANGLE threads.
  if (!::IsDebuggerPresent()) {
    ::ExitProcess(EXIT_SUCCESS);
  }
  return EXIT_SUCCESS;
}
