#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  // |activate_message| is the message another start of the app sends to bring
  // this one forward (0 = none).
  // |instance_mutex| is the app's one-instance mutex, closed early on "release".
  FlutterWindow(const flutter::DartProject& project, UINT activate_message,
                HANDLE* instance_mutex);
  virtual ~FlutterWindow();

  // Whether the app was started again while it was closing, so it must start
  // once more after it has ended.
  bool restart_requested() const { return restart_; }

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // "closing" from the app: its window is hidden and it is cleaning up before
  // it ends.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      instance_channel_;
  UINT activate_message_;
  HANDLE* instance_mutex_;
  bool closing_ = false;
  bool released_ = false;
  bool restart_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
