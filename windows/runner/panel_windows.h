#ifndef RUNNER_PANEL_WINDOWS_H_
#define RUNNER_PANEL_WINDOWS_H_

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <map>
#include <memory>

class PanelWindow;

// Owns only secondary native views, never the engine or the workspace data.
class PanelWindows {
 public:
  PanelWindows(HWND owner, flutter::BinaryMessenger* messenger);
  ~PanelWindows();

 private:
  using Value = flutter::EncodableValue;
  void Handle(const flutter::MethodCall<Value>& call,
              std::unique_ptr<flutter::MethodResult<Value>> result);

  HWND owner_;
  flutter::MethodChannel<Value> channel_;
  std::map<int64_t, std::unique_ptr<PanelWindow>> windows_;
};

#endif  // RUNNER_PANEL_WINDOWS_H_
