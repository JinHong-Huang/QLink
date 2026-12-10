#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "desktop_multi_window/desktop_multi_window_plugin.h"
#include "qlink_win_remote.h"

namespace {

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return L"";
  int len = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                  static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return L"";
  std::wstring out(static_cast<size_t>(len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        &out[0], len);
  return out;
}

double ReadNumericMapValue(const flutter::EncodableMap* map,
                           const char* key,
                           double fallback) {
  if (!map) return fallback;
  auto it = map->find(flutter::EncodableValue(key));
  if (it == map->end()) return fallback;
  if (const auto* d = std::get_if<double>(&it->second)) return *d;
  if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
  if (const auto* l = std::get_if<int64_t>(&it->second)) {
    return static_cast<double>(*l);
  }
  return fallback;
}

void RegisterQlinkWindowChannel(
    flutter::FlutterViewController* flutter_view_controller) {
  HWND hwnd = ::GetAncestor(
      flutter_view_controller->view()->GetNativeWindow(), GA_ROOT);
  auto channel =
      std::make_shared<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_view_controller->engine()->messenger(), "qlink/window",
          &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(
      [hwnd](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (!::IsWindow(hwnd)) {
          result->Success();
          return;
        }
        const auto& method = call.method_name();
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (method == "setTitle") {
          if (args) {
            auto it = args->find(flutter::EncodableValue("title"));
            if (it != args->end()) {
              if (const auto* title = std::get_if<std::string>(&it->second)) {
                ::SetWindowTextW(hwnd, Utf8ToWide(*title).c_str());
              }
            }
          }
          result->Success();
        } else if (method == "setSize") {
          int w = static_cast<int>(ReadNumericMapValue(args, "width", 800.0));
          int h = static_cast<int>(ReadNumericMapValue(args, "height", 600.0));
          bool center = false;
          if (args) {
            auto it = args->find(flutter::EncodableValue("center"));
            if (it != args->end()) {
              if (const auto* b = std::get_if<bool>(&it->second)) {
                center = *b;
              }
            }
          }
          RECT rect{0, 0, w, h};
          DWORD style = static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_STYLE));
          DWORD ex_style =
              static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
          ::AdjustWindowRectEx(&rect, style, FALSE, ex_style);
          int outer_w = rect.right - rect.left;
          int outer_h = rect.bottom - rect.top;
          int x = 0;
          int y = 0;
          UINT flags = SWP_NOZORDER | SWP_NOACTIVATE;
          if (center) {
            MONITORINFO mi{};
            mi.cbSize = sizeof(mi);
            HMONITOR mon =
                ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            if (::GetMonitorInfoW(mon, &mi)) {
              x = mi.rcWork.left +
                  ((mi.rcWork.right - mi.rcWork.left) - outer_w) / 2;
              y = mi.rcWork.top +
                  ((mi.rcWork.bottom - mi.rcWork.top) - outer_h) / 2;
            } else {
              flags |= SWP_NOMOVE;
            }
          } else {
            flags |= SWP_NOMOVE;
          }
          ::SetWindowPos(hwnd, nullptr, x, y, outer_w, outer_h, flags);
          result->Success();
        } else if (method == "focus") {
          if (::IsIconic(hwnd)) {
            ::ShowWindow(hwnd, SW_RESTORE);
          }
          ::ShowWindow(hwnd, SW_SHOW);
          ::SetForegroundWindow(hwnd);
          result->Success();
        } else if (method == "toggleFullscreen") {
          static bool is_fs = false;
          static WINDOWPLACEMENT prev_wp{sizeof(prev_wp)};
          DWORD style = static_cast<DWORD>(::GetWindowLongW(hwnd, GWL_STYLE));
          if (!is_fs) {
            MONITORINFO mi{sizeof(mi)};
            if (::GetWindowPlacement(hwnd, &prev_wp) &&
                ::GetMonitorInfoW(::MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY),
                                  &mi)) {
              ::SetWindowLongW(hwnd, GWL_STYLE, style & ~WS_OVERLAPPEDWINDOW);
              ::SetWindowPos(hwnd, HWND_TOP, mi.rcMonitor.left, mi.rcMonitor.top,
                             mi.rcMonitor.right - mi.rcMonitor.left,
                             mi.rcMonitor.bottom - mi.rcMonitor.top,
                             SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
              is_fs = true;
            }
          } else {
            ::SetWindowLongW(hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
            ::SetWindowPlacement(hwnd, &prev_wp);
            ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                           SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                               SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
            is_fs = false;
          }
          result->Success();
        } else if (method == "close") {
          ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterQlinkWindowChannel(flutter_controller_.get());
  RegisterQlinkDesktopRemote(flutter_controller_.get());
  DesktopMultiWindowSetWindowCreatedCallback([](void* controller) {
    auto* flutter_view_controller =
        reinterpret_cast<flutter::FlutterViewController*>(controller);
    RegisterPlugins(flutter_view_controller->engine());
    RegisterQlinkWindowChannel(flutter_view_controller);
    RegisterQlinkDesktopRemote(flutter_view_controller);
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
