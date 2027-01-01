#include "flutter_window.h"

#include <commctrl.h>
#include <flutter/standard_method_codec.h>
#include <propkey.h>
#include <propsys.h>
#include <propvarutil.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <windowsx.h>

#include <algorithm>
#include <cmath>
#include <iterator>
#include <map>
#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

// Persisted accent names in the order of the IDI_BRAND_* ids, each with a light and a dark icon.
constexpr const char* kBrandThemes[] = {"blue", "green", "violet", "orange", "deepSea", "pink"};
constexpr int kBrandThemeCount = static_cast<int>(std::size(kBrandThemes));
static_assert(IDI_BRAND_PINK_DARK == IDI_BRAND_BLUE_LIGHT + 2 * kBrandThemeCount - 1,
              "brand icon ids must be contiguous");

// The icon resource for {'theme': name, 'dark': bool}, or nothing for anything outside the allowlist.
std::optional<int> BrandIconResource(const flutter::EncodableValue* arguments) {
  const auto* map = arguments ? std::get_if<flutter::EncodableMap>(arguments) : nullptr;
  if (map == nullptr) return std::nullopt;
  const auto theme = map->find(flutter::EncodableValue("theme"));
  const auto dark = map->find(flutter::EncodableValue("dark"));
  if (theme == map->end() || dark == map->end()) return std::nullopt;
  const auto* name = std::get_if<std::string>(&theme->second);
  const auto* is_dark = std::get_if<bool>(&dark->second);
  if (name == nullptr || is_dark == nullptr) return std::nullopt;
  for (int i = 0; i < kBrandThemeCount; ++i) {
    if (*name == kBrandThemes[i]) return IDI_BRAND_BLUE_LIGHT + i * 2 + (*is_dark ? 1 : 0);
  }
  return std::nullopt;
}

std::string Utf8(const std::wstring& text) {
  const int size = WideCharToMultiByte(CP_UTF8, 0, text.c_str(), static_cast<int>(text.size()),
                                       nullptr, 0, nullptr, nullptr);
  std::string out(size, '\0');
  WideCharToMultiByte(CP_UTF8, 0, text.c_str(), static_cast<int>(text.size()), out.data(), size,
                      nullptr, nullptr);
  return out;
}

std::wstring Wide(const std::string& text) {
  if (text.empty()) return {};
  const int size = MultiByteToWideChar(CP_UTF8, 0, text.c_str(), static_cast<int>(text.size()), nullptr, 0);
  std::wstring out(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.c_str(), static_cast<int>(text.size()), out.data(), size);
  return out;
}

// Callback message, icon id and menu commands of the tray icon.
constexpr UINT kTrayMessage = WM_APP + 0x43;
constexpr UINT kTrayIconId = 1;
constexpr int kTrayShowCommand = 1;
constexpr int kTrayQuitCommand = 2;

int CALLBACK CollectFont(const LOGFONTW* font, const TEXTMETRICW* metric, DWORD, LPARAM data) {
  // Names starting with '@' are the vertical-writing variants of CJK fonts.
  if (font->lfFaceName[0] == L'@') return 1;
  auto& fonts = *reinterpret_cast<std::map<std::wstring, bool>*>(data);
  // The TMPF_FIXED_PITCH bit is set for variable-pitch fonts, despite its name.
  const bool mono = (metric->tmPitchAndFamily & TMPF_FIXED_PITCH) == 0;
  fonts.emplace(font->lfFaceName, mono);
  return 1;
}

// Installed font families as [name, monospaced] pairs.
flutter::EncodableList SystemFonts() {
  std::map<std::wstring, bool> fonts;
  LOGFONTW query = {};
  query.lfCharSet = DEFAULT_CHARSET;
  const HDC dc = GetDC(nullptr);
  EnumFontFamiliesExW(dc, &query, CollectFont, reinterpret_cast<LPARAM>(&fonts), 0);
  ReleaseDC(nullptr, dc);
  flutter::EncodableList list;
  for (const auto& [name, mono] : fonts) {
    list.push_back(flutter::EncodableValue(
        flutter::EncodableList{flutter::EncodableValue(Utf8(name)), flutter::EncodableValue(mono)}));
  }
  return list;
}

constexpr wchar_t kPlacementKey[] = L"Software\\Sshairy";
constexpr wchar_t kPlacementValue[] = L"WindowPlacement";

// Integration tests inject temporary data and must neither read nor overwrite the user's window placement.
bool IsolatedTest() {
  wchar_t isolated[2] = {};
  return ::GetEnvironmentVariableW(L"SSHAIRY_TEST_ISOLATED", isolated, 2) == 1 && isolated[0] == L'1';
}

// Shows the window where it was last closed, unless that frame no longer touches any monitor.
bool RestorePlacement(HWND window) {
  if (IsolatedTest()) return false;
  WINDOWPLACEMENT placement = {};
  DWORD size = sizeof(placement);
  if (RegGetValueW(HKEY_CURRENT_USER, kPlacementKey, kPlacementValue, RRF_RT_REG_BINARY, nullptr, &placement,
                   &size) != ERROR_SUCCESS ||
      size != sizeof(placement) || placement.length != sizeof(placement) ||
      MonitorFromRect(&placement.rcNormalPosition, MONITOR_DEFAULTTONULL) == nullptr) {
    return false;
  }
  const bool maximized = placement.showCmd == SW_SHOWMAXIMIZED ||
                         (placement.showCmd == SW_SHOWMINIMIZED && (placement.flags & WPF_RESTORETOMAXIMIZED));
  placement.flags = 0;
  // Moving onto a monitor with another DPI rescales the frame once; the second call applies the saved size.
  placement.showCmd = SW_HIDE;
  SetWindowPlacement(window, &placement);
  placement.showCmd = maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
  return SetWindowPlacement(window, &placement) != FALSE;
}

void CenterOnMonitor(HWND window) {
  RECT frame;
  MONITORINFO monitor = {sizeof(monitor)};
  if (!GetWindowRect(window, &frame) ||
      !GetMonitorInfo(MonitorFromWindow(window, MONITOR_DEFAULTTOPRIMARY), &monitor)) {
    return;
  }
  const RECT& work = monitor.rcWork;
  const LONG x = work.left + (std::max)(0L, ((work.right - work.left) - (frame.right - frame.left)) / 2);
  const LONG y = work.top + (std::max)(0L, ((work.bottom - work.top) - (frame.bottom - frame.top)) / 2);
  SetWindowPos(window, nullptr, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

// Windows pins the exe the window belongs to. A portable copy asks the taskbar to relaunch through its
// launcher instead, the only process that supplies the portable root (docs/DATA_DIRECTORY.md §4).
constexpr wchar_t kPortableAppUserModelId[] = L"dev.sshairy.sshairy.portable";

std::optional<std::wstring> PortableLauncher() {
  wchar_t buffer[MAX_PATH] = {};
  const DWORD length = ::GetEnvironmentVariableW(L"SSHAIRY_PORTABLE_EXE", buffer, MAX_PATH);
  if (length == 0 || length >= MAX_PATH) return std::nullopt;
  return std::wstring(buffer, length);
}

void SetWindowProperty(IPropertyStore& store, REFPROPERTYKEY key, const std::wstring& text) {
  PROPVARIANT value;
  ::PropVariantInit(&value);
  if (SUCCEEDED(::InitPropVariantFromString(text.c_str(), &value))) {
    store.SetValue(key, value);
    ::PropVariantClear(&value);
  }
}

void ClearWindowProperty(IPropertyStore& store, REFPROPERTYKEY key) {
  PROPVARIANT empty;
  ::PropVariantInit(&empty);
  store.SetValue(key, empty);
}

// Pinning and grouping then follow the launcher, so a pinned portable copy still receives its root.
void ApplyPortableIdentity(HWND window, const std::wstring& launcher) {
  IPropertyStore* store = nullptr;
  if (FAILED(::SHGetPropertyStoreForWindow(window, IID_PPV_ARGS(&store)))) return;
  const std::wstring quoted = L"\"" + launcher + L"\"";
  SetWindowProperty(*store, PKEY_AppUserModel_ID, kPortableAppUserModelId);
  SetWindowProperty(*store, PKEY_AppUserModel_RelaunchCommand, quoted);
  SetWindowProperty(*store, PKEY_AppUserModel_RelaunchDisplayNameResource, L"Sshairy");
  SetWindowProperty(*store, PKEY_AppUserModel_RelaunchIconResource, launcher + L",0");
  store->Commit();
  store->Release();
}

void ClearPortableIdentity(HWND window) {
  IPropertyStore* store = nullptr;
  if (FAILED(::SHGetPropertyStoreForWindow(window, IID_PPV_ARGS(&store)))) return;
  ClearWindowProperty(*store, PKEY_AppUserModel_ID);
  ClearWindowProperty(*store, PKEY_AppUserModel_RelaunchCommand);
  ClearWindowProperty(*store, PKEY_AppUserModel_RelaunchDisplayNameResource);
  ClearWindowProperty(*store, PKEY_AppUserModel_RelaunchIconResource);
  store->Commit();
  store->Release();
}

}  // namespace

void FlutterWindow::SavePlacement() {
  const HWND window = GetHandle();
  WINDOWPLACEMENT placement = {sizeof(placement)};
  if (IsolatedTest() || window == nullptr || !IsWindowVisible(window) || !GetWindowPlacement(window, &placement)) {
    return;
  }
  RegSetKeyValueW(HKEY_CURRENT_USER, kPlacementKey, kPlacementValue, REG_BINARY, &placement, sizeof(placement));
}

FlutterWindow::FlutterWindow(const flutter::DartProject& project, bool relaunch)
    : relaunch_(relaunch), project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }
  taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");

  RECT frame = GetClientArea();
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  if (const auto launcher = PortableLauncher()) {
    ApplyPortableIdentity(GetHandle(), *launcher);
    portable_identity_ = true;
  }
  HWND content = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(content);
  // The Flutter child covers the client area, including its invisible resize border.
  if (!SetWindowSubclass(content, ChildSubclassProc, 1,
                         reinterpret_cast<DWORD_PTR>(this))) {
    return false;
  }
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "sshairy/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleWindowMethod(call, std::move(result));
      });
  file_drag_out_ = std::make_unique<FileDragOut>(
      flutter_controller_->engine()->messenger(), GetHandle(), content);

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (!RestorePlacement(GetHandle())) {
      CenterOnMonitor(GetHandle());
      this->Show();
    }
    if (relaunch_ && !IsolatedTest()) {
      BringToFront(/*raise_if_denied=*/true);
    }
  });
  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::PrepareExit() {
  SavePlacement();
  RemoveTrayIcon();
  if (portable_identity_) {
    ClearPortableIdentity(GetHandle());
    portable_identity_ = false;
  }
  if (file_drag_out_) {
    file_drag_out_->Shutdown();
    file_drag_out_.reset();
  }
  if (const HWND window = GetHandle(); window != nullptr) {
    ShowWindow(window, SW_HIDE);
  }
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  if (portable_identity_) {
    ClearPortableIdentity(GetHandle());
    portable_identity_ = false;
  }
  if (file_drag_out_) {
    file_drag_out_->Shutdown();
    file_drag_out_.reset();
  }
  window_channel_.reset();
  if (flutter_controller_) {
    RemoveWindowSubclass(flutter_controller_->view()->GetNativeWindow(),
                         ChildSubclassProc, 1);
    flutter_controller_ = nullptr;
  }
  Win32Window::OnDestroy();
}

flutter::EncodableMap FlutterWindow::WindowState() const {
  return {
      {flutter::EncodableValue("maximized"),
       flutter::EncodableValue(IsZoomed(GetHandle()) != FALSE)},
      {flutter::EncodableValue("active"),
       flutter::EncodableValue(GetForegroundWindow() == GetHandle())},
      {flutter::EncodableValue("maximizeHovered"),
       flutter::EncodableValue(maximize_hovered_)},
  };
}

void FlutterWindow::BringToFront(bool raise_if_denied) {
  const HWND window = GetHandle();
  RemoveTrayIcon();
  if (!IsWindowVisible(window) || IsIconic(window)) {
    ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
  }
  if (GetForegroundWindow() != window && !SetForegroundWindow(window)) {
    if (raise_if_denied) {
      SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
      SetWindowPos(window, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    } else {
      SetWindowPos(window, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
    FLASHWINFO flash = {sizeof(flash), window, FLASHW_TRAY | FLASHW_TIMERNOFG, 0, 0};
    FlashWindowEx(&flash);
  }
}

void FlutterWindow::AddTrayIcon() {
  const HWND window = GetHandle();
  // The window's own small icon follows the chosen theme.
  HICON icon = reinterpret_cast<HICON>(SendMessage(window, WM_GETICON, ICON_SMALL, 0));
  if (icon == nullptr) icon = LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = kTrayIconId;
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  data.uCallbackMessage = kTrayMessage;
  data.hIcon = icon;
  lstrcpynW(data.szTip, L"Sshairy", ARRAYSIZE(data.szTip));
  tray_visible_ = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_visible_) return;
  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = GetHandle();
  data.uID = kTrayIconId;
  Shell_NotifyIconW(NIM_DELETE, &data);
  tray_visible_ = false;
}

void FlutterWindow::ShowTrayMenu() {
  const HWND window = GetHandle();
  POINT point;
  GetCursorPos(&point);
  const HMENU menu = CreatePopupMenu();
  if (menu == nullptr) return;
  AppendMenuW(menu, MF_STRING, kTrayShowCommand, tray_show_label_.c_str());
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayQuitCommand, tray_quit_label_.c_str());
  SetMenuDefaultItem(menu, kTrayShowCommand, FALSE);
  // The menu only closes on an outside click when its owner is the foreground window.
  SetForegroundWindow(window);
  const int command = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, point.x, point.y, 0,
                                     window, nullptr);
  PostMessage(window, WM_NULL, 0, 0);
  DestroyMenu(menu);
  if (command == kTrayShowCommand) {
    BringToFront();
  } else if (command == kTrayQuitCommand && window_channel_) {
    window_channel_->InvokeMethod("trayQuit", nullptr);
  }
}

void FlutterWindow::NotifyWindowState() {
  if (window_channel_) {
    window_channel_->InvokeMethod(
        "state", std::make_unique<flutter::EncodableValue>(WindowState()));
  }
}

void FlutterWindow::HandleWindowMethod(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  const HWND window = GetHandle();
  if (method == "initialize") {
    dart_handles_close_ = true;
    result->Success(flutter::EncodableValue(WindowState()));
    return;
  }
  if (method == "fonts") {
    result->Success(flutter::EncodableValue(SystemFonts()));
    return;
  }
  if (method == "clipboardFiles") {
    if (!IsClipboardFormatAvailable(CF_HDROP)) {
      result->Success(flutter::EncodableValue(flutter::EncodableList{}));
      return;
    }
    if (!OpenClipboard(window)) {
      result->Error("attachmentUnreadable", "Clipboard is unavailable");
      return;
    }
    struct ClipboardGuard {
      ~ClipboardGuard() { CloseClipboard(); }
    } clipboard_guard;
    const HDROP drop = static_cast<HDROP>(GetClipboardData(CF_HDROP));
    if (drop == nullptr) {
      result->Error("attachmentUnreadable", "File clipboard is unavailable");
      return;
    }
    const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
    if (count > 64) {
      result->Error("attachmentTooMany", "Too many attachments");
      return;
    }
    flutter::EncodableList files;
    for (UINT i = 0; i < count; ++i) {
      const UINT length = DragQueryFileW(drop, i, nullptr, 0);
      if (length == 0 || length > 32767) {
        result->Error("attachmentUnreadable", "Invalid file clipboard entry");
        return;
      }
      std::wstring path(length + 1, L'\0');
      if (DragQueryFileW(drop, i, path.data(), length + 1) != length) {
        result->Error("attachmentUnreadable", "File clipboard changed");
        return;
      }
      path.resize(length);
      files.emplace_back(Utf8(path));
    }
    result->Success(flutter::EncodableValue(files));
    return;
  }
  if (method == "brandIcon") {
    const auto icon = BrandIconResource(call.arguments());
    if (!icon) {
      result->Error("invalid_icon", "Expected a known theme and a dark flag");
    } else if (!SetIcon(*icon)) {
      result->Error("icon_unavailable", "The window icon could not be loaded");
    } else {
      result->Success();
    }
    return;
  }
  if (method == "minimize") {
    ShowWindow(window, SW_MINIMIZE);
  } else if (method == "toggleMaximize") {
    ShowWindow(window, IsZoomed(window) ? SW_RESTORE : SW_MAXIMIZE);
  } else if (method == "drag") {
    ReleaseCapture();
    SendMessage(window, WM_NCLBUTTONDOWN, HTCAPTION, 0);
  } else if (method == "hide") {
    // Quitting hides the window first, while its frame is still the one the user left.
    SavePlacement();
    ShowWindow(window, SW_HIDE);
  } else if (method == "allowForeground") {
    if (call.arguments() == nullptr ||
        std::holds_alternative<std::monostate>(*call.arguments())) {
      AllowSetForegroundWindow(ASFW_ANY);
    } else if (const auto* pid = std::get_if<int32_t>(call.arguments()); pid != nullptr && *pid > 0) {
      AllowSetForegroundWindow(static_cast<DWORD>(*pid));
    }
  } else if (method == "show") {
    BringToFront();
  } else if (method == "hideToTray") {
    const auto* labels = call.arguments() ? std::get_if<flutter::EncodableMap>(call.arguments()) : nullptr;
    if (labels != nullptr) {
      for (const auto& [key, value] : *labels) {
        const auto* name = std::get_if<std::string>(&key);
        const auto* text = std::get_if<std::string>(&value);
        if (name == nullptr || text == nullptr || text->empty() || text->size() > 128) continue;
        if (*name == "show") tray_show_label_ = Wide(*text);
        if (*name == "quit") tray_quit_label_ = Wide(*text);
      }
    }
    if (!tray_visible_) AddTrayIcon();
    if (!tray_visible_) {
      // Without a notification area the window stays where it is instead of vanishing.
      result->Error("tray_unavailable", "The notification area is unavailable");
      return;
    }
    SavePlacement();
    ShowWindow(window, SW_HIDE);
  } else if (method == "alwaysOnTop") {
    const auto* on = call.arguments() ? std::get_if<bool>(call.arguments()) : nullptr;
    SetWindowPos(window, (on != nullptr && *on) ? HWND_TOPMOST : HWND_NOTOPMOST,
                 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
  } else if (method == "systemMenu") {
    POINT point;
    GetCursorPos(&point);
    const HMENU menu = GetSystemMenu(window, FALSE);
    const bool maximized = IsZoomed(window) != FALSE;
    EnableMenuItem(menu, SC_RESTORE, MF_BYCOMMAND | (maximized ? MF_ENABLED : MF_GRAYED));
    EnableMenuItem(menu, SC_MAXIMIZE, MF_BYCOMMAND | (maximized ? MF_GRAYED : MF_ENABLED));
    const UINT command = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON,
                                       point.x, point.y, 0, window, nullptr);
    if (command != 0) PostMessage(window, WM_SYSCOMMAND, command, 0);
  } else if (method == "maximizeRect") {
    if (call.arguments() == nullptr ||
        std::holds_alternative<std::monostate>(*call.arguments())) {
      maximize_button_.reset();
    } else {
      const auto* bounds = std::get_if<flutter::EncodableList>(call.arguments());
      if (bounds == nullptr || bounds->size() != 4) {
        result->Error("invalid_bounds", "Expected four coordinates");
        return;
      }
      LONG coordinates[4];
      for (int i = 0; i < 4; ++i) {
        const auto* number = std::get_if<double>(&(*bounds)[i]);
        if (number == nullptr || !std::isfinite(*number) || *number < 0 || *number > 100000) {
          result->Error("invalid_bounds", "Invalid coordinate");
          return;
        }
        coordinates[i] = static_cast<LONG>(std::lround(*number));
      }
      maximize_button_ = RECT{coordinates[0], coordinates[1], coordinates[2], coordinates[3]};
    }
  } else {
    result->NotImplemented();
    return;
  }
  result->Success();
}

LRESULT FlutterWindow::HitTest(POINT point) const {
  const LRESULT edge = Win32Window::HitTest(point);
  if (edge != HTCLIENT) return edge;
  if (maximize_button_) {
    ScreenToClient(GetHandle(), &point);
    if (PtInRect(&*maximize_button_, point)) return HTMAXBUTTON;
  }
  return HTCLIENT;
}

LRESULT CALLBACK FlutterWindow::ChildSubclassProc(
    HWND window, UINT message, WPARAM wparam, LPARAM lparam,
    UINT_PTR id, DWORD_PTR data) {
  auto* self = reinterpret_cast<FlutterWindow*>(data);
  if (message == WM_NCHITTEST &&
      self->HitTest({GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)}) != HTCLIENT) {
    // Hit testing continues in the parent on the same thread, retaining native Snap behaviour.
    return HTTRANSPARENT;
  }
  if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(window, ChildSubclassProc, id);
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

LRESULT FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                                     WPARAM const wparam,
                                     LPARAM const lparam) noexcept {
  // Client-frame geometry must be applied before the engine's default non-client handling.
  if (message == WM_NCCALCSIZE || message == WM_NCHITTEST ||
      message == WM_GETMINMAXINFO) {
    return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  }
  // Without a system frame DefWindowProc neither draws nor acts on the maximize button, so the click reported
  // over Flutter's button (HTMAXBUTTON keeps Snap Layouts) is carried out here.
  if (wparam == HTMAXBUTTON) {
    if (message == WM_NCLBUTTONDOWN || message == WM_NCLBUTTONDBLCLK) return 0;
    if (message == WM_NCLBUTTONUP) {
      ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
      return 0;
    }
  }
  // Alt+F4, the taskbar and the system menu ask Dart, which confirms and shuts down as the close button does and
  // quits the message loop itself. The engine's own close handling let the window go without asking.
  if (message == FileDragOut::kTaskMessage) {
    if (file_drag_out_) file_drag_out_->DrainTasks();
    return 0;
  }
  if (message == kTrayMessage) {
    if (lparam == WM_LBUTTONUP || lparam == WM_LBUTTONDBLCLK) {
      BringToFront();
    } else if (lparam == WM_RBUTTONUP || lparam == WM_CONTEXTMENU) {
      ShowTrayMenu();
    }
    return 0;
  }
  if (taskbar_created_ != 0 && message == taskbar_created_) {
    if (tray_visible_) {
      tray_visible_ = false;
      AddTrayIcon();
    }
    return 0;
  }
  if (message == WM_CLOSE && dart_handles_close_ && window_channel_) {
    window_channel_->InvokeMethod("closeRequested", nullptr);
    return 0;
  }
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam, lparam);
    if (result) return *result;
  }
  switch (message) {
    case WM_NCMOUSEMOVE: {
      const bool hovering = wparam == HTMAXBUTTON;
      if (hovering != maximize_hovered_) {
        maximize_hovered_ = hovering;
        NotifyWindowState();
      }
      TRACKMOUSEEVENT tracking = {sizeof(TRACKMOUSEEVENT), TME_LEAVE | TME_NONCLIENT, hwnd, 0};
      TrackMouseEvent(&tracking);
      break;
    }
    case WM_NCMOUSELEAVE:
      maximize_hovered_ = false;
      NotifyWindowState();
      break;
    case WM_SIZE:
    case WM_ACTIVATE: {
      const auto response = Win32Window::MessageHandler(hwnd, message, wparam, lparam);
      NotifyWindowState();
      return response;
    }
    case WM_FONTCHANGE:
      if (flutter_controller_) flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }
  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
