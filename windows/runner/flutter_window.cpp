#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <optional>
#include <string>
#include <utility>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr char kWindowChromeChannelName[] = "mewhub/window_chrome";

std::optional<COLORREF> ExtractColorRef(const flutter::EncodableValue& value) {
  int64_t argb = 0;
  if (const auto* val64 = std::get_if<int64_t>(&value)) {
    argb = *val64;
  } else if (const auto* val32 = std::get_if<int32_t>(&value)) {
    argb = static_cast<int64_t>(*val32);
  } else {
    return std::nullopt;
  }
  const BYTE r = static_cast<BYTE>((argb >> 16) & 0xFF);
  const BYTE g = static_cast<BYTE>((argb >> 8) & 0xFF);
  const BYTE b = static_cast<BYTE>(argb & 0xFF);
  return RGB(r, g, b);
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
  SetupWindowChromeChannel();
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
  if (window_chrome_channel_) {
    window_chrome_channel_->SetMethodCallHandler(nullptr);
    window_chrome_channel_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetupWindowChromeChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) {
    return;
  }

  window_chrome_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kWindowChromeChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  window_chrome_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();
        HWND hwnd = GetHandle();

        if (method == "startDrag") {
          result->Success();
          const int primary_button =
              GetSystemMetrics(SM_SWAPBUTTON) != 0 ? VK_RBUTTON : VK_LBUTTON;
          if (hwnd != nullptr &&
              (GetAsyncKeyState(primary_button) & 0x8000) != 0) {
            POINT cursor = {};
            GetCursorPos(&cursor);
            ReleaseCapture();
            SendMessage(hwnd, WM_NCLBUTTONDOWN, HTCAPTION,
                        MAKELPARAM(cursor.x, cursor.y));
          }
          return;
        }

        if (method == "minimize") {
          if (hwnd != nullptr) {
            ShowWindow(hwnd, SW_MINIMIZE);
          }
          result->Success();
          return;
        }

        if (method == "toggleMaximize") {
          if (hwnd != nullptr) {
            ShowWindow(hwnd, IsZoomed(hwnd) != FALSE ? SW_RESTORE : SW_MAXIMIZE);
            result->Success(flutter::EncodableValue(IsWindowMaximized()));
          } else {
            result->Success(flutter::EncodableValue(false));
          }
          return;
        }

        if (method == "close") {
          result->Success();
          if (hwnd != nullptr) {
            PostMessage(hwnd, WM_CLOSE, 0, 0);
          }
          return;
        }

        if (method == "isMaximized") {
          result->Success(flutter::EncodableValue(IsWindowMaximized()));
          return;
        }

        if (method == "setDarkMode") {
          bool is_dark = false;
          std::optional<COLORREF> bg_color;
          if (const auto* args = call.arguments()) {
            if (const auto* bool_val = std::get_if<bool>(args)) {
              is_dark = *bool_val;
            } else if (const auto* map_val =
                           std::get_if<flutter::EncodableMap>(args)) {
              auto dark_it = map_val->find(flutter::EncodableValue("dark"));
              if (dark_it != map_val->end()) {
                if (const auto* dark_bool =
                        std::get_if<bool>(&dark_it->second)) {
                  is_dark = *dark_bool;
                }
              }
              auto bg_it =
                  map_val->find(flutter::EncodableValue("backgroundColor"));
              if (bg_it != map_val->end()) {
                bg_color = ExtractColorRef(bg_it->second);
              }
            }
          }
          SetDarkMode(is_dark, bg_color);
          result->Success();
          return;
        }

        result->NotImplemented();
      });
}

void FlutterWindow::NotifyWindowStateChanged(bool maximized) {
  if (!window_chrome_channel_) {
    return;
  }
  if (has_notified_maximized_ && last_notified_maximized_ == maximized) {
    return;
  }
  has_notified_maximized_ = true;
  last_notified_maximized_ = maximized;

  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("maximized")] =
      flutter::EncodableValue(maximized);
  window_chrome_channel_->InvokeMethod(
      "onWindowStateChanged",
      std::make_unique<flutter::EncodableValue>(std::move(payload)));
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
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    case WM_SIZE:
      if (wparam == SIZE_MAXIMIZED) {
        NotifyWindowStateChanged(true);
      } else if (wparam == SIZE_RESTORED) {
        NotifyWindowStateChanged(false);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
