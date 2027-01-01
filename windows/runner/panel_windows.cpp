#include "panel_windows.h"

#include <flutter_windows.h>
#include <windowsx.h>

#include <algorithm>
#include <cstring>
#include <string>

#include "win32_window.h"

namespace {
using Value = flutter::EncodableValue;
using List = flutter::EncodableList;
using Channel = flutter::MethodChannel<Value>;

// Flutter 3.47 exports these non-owning view APIs in flutter_windows_internal.h.
// Resolve just these two at runtime: an engine without them can still run
// Penna. FlutterDesktopViewControllerCreate would OWN the main engine.
struct ViewSize {
  int width;
  int height;
};
using EngineForId = FlutterDesktopEngineRef (*)(int64_t);
using AddView = FlutterDesktopViewControllerRef (*)(FlutterDesktopEngineRef,
                                                   const ViewSize*);

template <typename Function>
Function FlutterExport(const char* name) {
  const auto address =
      GetProcAddress(GetModuleHandleW(L"flutter_windows.dll"), name);
  Function function;
  static_assert(sizeof(function) == sizeof(address));
  std::memcpy(&function, &address, sizeof(function));
  return function;
}

bool Available() {
#ifdef PENNA_VERIFIED_PANEL_ENGINE
  return FlutterExport<EngineForId>("FlutterDesktopEngineForId") &&
         FlutterExport<AddView>("FlutterDesktopEngineCreateViewController");
#else
  return false;
#endif
}

std::wstring WideTitle(const std::string& text) {
  int length = MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, nullptr, 0);
  if (!length) return L"Penna";
  std::wstring title(length, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, title.data(), length);
  title.pop_back();
  return title;
}

void Activate(HWND hwnd) {
  if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  }
  SetForegroundWindow(hwnd);
}
}  // namespace

class PanelWindow final : public Win32Window {
 public:
  PanelWindow(HWND owner, Channel& channel, int64_t engine_id, Size minimum)
      : owner_(owner),
        channel_(channel),
        engine_id_(engine_id),
        minimum_(minimum) {}

  ~PanelWindow() override { Destroy(); }

  int64_t id() const { return view_id_; }

  bool Open(const std::wstring& title, Size size) {
    if (!Create(title, Point(0, 0), size)) return false;
    HWND window = GetHandle();
    SetWindowLongPtr(window, GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(owner_));
    const HMONITOR monitor = MonitorFromWindow(owner_, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info = {};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfo(monitor, &info)) return false;
    RECT area = info.rcWork;
    const int dpi = FlutterDesktopGetDpiForMonitor(monitor);
    const int width = std::min<int>(area.right - area.left,
                                    MulDiv(size.width, dpi, 96));
    const int height = std::min<int>(area.bottom - area.top,
                                     MulDiv(size.height, dpi, 96));
    SetWindowPos(window, nullptr, (area.left + area.right - width) / 2,
                 (area.top + area.bottom - height) / 2, width, height,
                 SWP_NOZORDER | SWP_NOACTIVATE);
    return true;
  }

 protected:
  bool OnCreate() override {
    const auto lock = FlutterExport<EngineForId>("FlutterDesktopEngineForId");
    const auto attach = FlutterExport<AddView>(
        "FlutterDesktopEngineCreateViewController");
    if (!lock || !attach) return false;
    const auto engine = lock(engine_id_);
    if (!engine) return false;
    const RECT rect = GetClientArea();
    const ViewSize size = {static_cast<int>(rect.right),
                           static_cast<int>(rect.bottom)};
    controller_ = attach(engine, &size);
    if (!controller_) return false;
    view_id_ = FlutterDesktopViewControllerGetViewId(controller_);
    const auto view = FlutterDesktopViewControllerGetView(controller_);
    if (!view || view_id_ <= 0) return false;
    const HWND child = FlutterDesktopViewGetHWND(view);
    if (!child) return false;
    SetChildContent(child);
    return true;
  }

  void OnDestroy() override {
    if (controller_) {
      auto controller = controller_;
      controller_ = nullptr;
      FlutterDesktopViewControllerDestroy(controller);
    }
  }

  LRESULT MessageHandler(HWND hwnd, UINT message, WPARAM wparam,
                         LPARAM lparam) noexcept override {
    switch (message) {
      case WM_GETMINMAXINFO: {
        const UINT dpi = FlutterDesktopGetDpiForMonitor(
            MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST));
        RECT rect = {0, 0, MulDiv(minimum_.width, dpi, 96),
                     MulDiv(minimum_.height, dpi, 96)};
        AdjustWindowRectExForDpi(&rect, WS_OVERLAPPEDWINDOW, FALSE, 0, dpi);
        auto info = reinterpret_cast<MINMAXINFO*>(lparam);
        info->ptMinTrackSize = {rect.right - rect.left, rect.bottom - rect.top};
        return 0;
      }
      case WM_NCRBUTTONDOWN:
        if (wparam == HTCAPTION) return 0;
        break;
      case WM_NCRBUTTONUP:
        if (wparam == HTCAPTION) {
          POINT point = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
          ScreenToClient(hwnd, &point);
          const double width = std::max<LONG>(1, GetClientArea().right);
          channel_.InvokeMethod("menu", std::make_unique<Value>(
              List{Value(view_id_), Value(point.x / width)}));
          return 0;
        }
        break;
      case WM_CLOSE:
        // Remove the Flutter subtree before releasing the native view.
        channel_.InvokeMethod("close", std::make_unique<Value>(view_id_));
        return 0;
    }
    return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  }

 private:
  HWND owner_;
  Channel& channel_;
  int64_t engine_id_;
  Size minimum_;
  int64_t view_id_ = -1;
  FlutterDesktopViewControllerRef controller_ = nullptr;
};

PanelWindows::PanelWindows(HWND owner, flutter::BinaryMessenger* messenger)
    : owner_(owner),
      channel_(messenger, "penna/panels",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler([this](const auto& call, auto reply) {
    Handle(call, std::move(reply));
  });
}

PanelWindows::~PanelWindows() {
  channel_.SetMethodCallHandler(nullptr);
  windows_.clear();
}

void PanelWindows::Handle(
    const flutter::MethodCall<Value>& call,
    std::unique_ptr<flutter::MethodResult<Value>> result) {
  const auto& name = call.method_name();
  const auto* args = call.arguments();
  if (name == "reset") {
    windows_.clear();
    return result->Success();
  }
  if (name == "available") return result->Success(Value(Available()));
  if (name == "create") {
    if (!Available()) return result->Error("unsupported-engine");
    // [engine id, title, width, height, minimum width, minimum height]
    const auto* list = args ? std::get_if<List>(args) : nullptr;
    if (!list || list->size() != 6 ||
        !std::holds_alternative<std::string>((*list)[1]) ||
        !(*list)[0].TryGetLongValue()) {
      return result->Error("invalid-view");
    }
    const auto& data = *list;
    auto extent = [&](int i) {
      return static_cast<unsigned int>(
          std::clamp<int64_t>(data[i].TryGetLongValue().value_or(0), 1, 16384));
    };
    auto window = std::make_unique<PanelWindow>(
        owner_, channel_, data[0].LongValue(),
        Win32Window::Size(extent(4), extent(5)));
    if (!window->Open(WideTitle(std::get<std::string>(data[1])),
                      Win32Window::Size(extent(2), extent(3)))) {
      return result->Error("cannot-create-view");
    }
    const int64_t id = window->id();
    if (!windows_.emplace(id, std::move(window)).second) {
      return result->Error("duplicate-view");
    }
    return result->Success(Value(id));
  }
  const int64_t id = args ? args->TryGetLongValue().value_or(-1) : -1;
  if (name == "destroy") {
    windows_.erase(id);
    return result->Success();
  }
  const auto it = windows_.find(id);
  if (it == windows_.end() && id != 0) return result->Error("unknown-view");
  HWND window = id == 0 ? owner_ : it->second->GetHandle();
  if (name == "activate") {
    if (IsWindowVisible(owner_)) Activate(window);
  } else {
    return result->NotImplemented();
  }
  result->Success();
}
