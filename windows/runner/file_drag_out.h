#ifndef RUNNER_FILE_DRAG_OUT_H_
#define RUNNER_FILE_DRAG_OUT_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <cstdint>
#include <map>
#include <memory>
#include <string>

class FileDragOut {
 public:
  // Posted to the runner window whenever a background COM stream thread needs the UI thread to invoke Dart.
  static constexpr UINT kTaskMessage = WM_APP + 0x42;

  FileDragOut(flutter::BinaryMessenger* messenger, HWND owner_window, HWND content_window);
  ~FileDragOut();

  FileDragOut(const FileDragOut&) = delete;
  FileDragOut& operator=(const FileDragOut&) = delete;

  // Runs queued Dart channel callbacks posted from COM worker threads. Call on the UI thread for kTaskMessage.
  void DrainTasks();

  // Cancels any active virtual streams so background Explorer copy threads exit cleanly before window destruction.
  void Shutdown();

  struct UiBridge;
  struct VirtualDragSession;

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void StartLocal(
      const flutter::EncodableValue* arguments,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void StartVirtual(
      const flutter::EncodableValue* arguments,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleStreamChunk(
      const flutter::EncodableValue* arguments,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleStreamError(
      const flutter::EncodableValue* arguments,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND owner_window_ = nullptr;
  HWND content_window_ = nullptr;
  bool ole_initialized_ = false;
  bool dragging_ = false;
  std::shared_ptr<UiBridge> bridge_;
  std::map<int64_t, std::shared_ptr<VirtualDragSession>> sessions_;
};

#endif  // RUNNER_FILE_DRAG_OUT_H_
