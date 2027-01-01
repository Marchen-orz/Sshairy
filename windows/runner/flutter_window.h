#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <optional>
#include <string>

#include "file_drag_out.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project, bool relaunch = false);
  virtual ~FlutterWindow();

  // Remembers the frame and maximized state of a visible window for the next launch.
  void SavePlacement();
  // Releases runner-owned UI handles (tray icon, placement, drag-out) right before process exit.
  void PrepareExit();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;
  LRESULT HitTest(POINT screen_point) const override;

 private:
  void HandleWindowMethod(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void NotifyWindowState();
  // Restores a hidden or minimized window above the others and takes the tray icon away.
  // When |raise_if_denied| is true and Windows blocks SetForegroundWindow, performs a one-shot
  // topmost/notopmost pulse so a relaunched window still surfaces above other normal windows.
  void BringToFront(bool raise_if_denied = false);
  void AddTrayIcon();
  void RemoveTrayIcon();
  void ShowTrayMenu();
  flutter::EncodableMap WindowState() const;
  static LRESULT CALLBACK ChildSubclassProc(HWND window, UINT message,
                                            WPARAM wparam, LPARAM lparam,
                                            UINT_PTR id, DWORD_PTR data);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  std::unique_ptr<FileDragOut> file_drag_out_;
  std::optional<RECT> maximize_button_;
  bool maximize_hovered_ = false;
  // True once this window asked the taskbar to relaunch through the portable launcher.
  bool portable_identity_ = false;
  // Set once Dart listens on the window channel; from then on Dart decides whether a close request quits.
  bool dart_handles_close_ = false;
  // The notification-area icon stands in for the window while "minimize to tray" keeps it hidden.
  bool tray_visible_ = false;
  std::wstring tray_show_label_ = L"Show";
  std::wstring tray_quit_label_ = L"Quit";
  // Sent to every top-level window when Explorer restarts, which drops all tray icons.
  UINT taskbar_created_ = 0;
  // True when started by an in-app restart or update so the first frame raises the window back to the front.
  bool relaunch_ = false;

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
