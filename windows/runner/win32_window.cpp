#include "win32_window.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <flutter_windows.h>
#include <shellapi.h>
#include <windowsx.h>

#include <algorithm>

#include "resource.h"

namespace {

/// Window attributes guarded for Windows SDKs older than 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1
#define DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1 19
#endif

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

#ifndef ABM_GETAUTOHIDEBAREX
#define ABM_GETAUTOHIDEBAREX 0x0000000b
#endif

// Windows 11 DWM_WINDOW_CORNER_PREFERENCE::DWMWCP_ROUND = 2.
constexpr DWORD kDwmWindowCornerRound = 2;

// Subclass identifier for top-edge WM_NCHITTEST forwarding on child FlutterView.
constexpr UINT_PTR kChildContentSubclassId = 1;

// Warm cream canvas (#FBF7F1) and espresso night canvas (#16130F) matching MewHub.
constexpr COLORREF kLightWindowBackgroundColor = RGB(251, 247, 241);
constexpr COLORREF kDarkWindowBackgroundColor = RGB(22, 19, 15);

// Minimum logical window bounds so custom titlebar controls never collide.
constexpr int kMinWindowWidthLogical = 400;
constexpr int kMinWindowHeightLogical = 320;

// Logical thickness of the top resize border when the window is restored.
constexpr int kTopResizeBorderLogical = 6;

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);
using GetDpiForWindowProc = UINT(WINAPI*)(HWND hwnd);
using GetSystemMetricsForDpiProc = int(WINAPI*)(int index, UINT dpi);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor.
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

// Dynamically loads |EnableNonClientDpiScaling| from User32.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

UINT GetDpiForWindowCompat(HWND hwnd) {
  static const auto get_dpi_for_window = []() -> GetDpiForWindowProc {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32) {
      return nullptr;
    }
    return reinterpret_cast<GetDpiForWindowProc>(
        GetProcAddress(user32, "GetDpiForWindow"));
  }();

  if (get_dpi_for_window != nullptr && hwnd != nullptr) {
    const UINT dpi = get_dpi_for_window(hwnd);
    if (dpi > 0) {
      return dpi;
    }
  }
  if (hwnd != nullptr) {
    HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
    if (monitor != nullptr) {
      const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
      if (dpi > 0) {
        return dpi;
      }
    }
  }
  return 96;
}

int GetSystemMetricsForDpiCompat(int index, UINT dpi) {
  const UINT safe_dpi = dpi > 0 ? dpi : 96;
  static const auto get_metrics_for_dpi = []() -> GetSystemMetricsForDpiProc {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32) {
      return nullptr;
    }
    return reinterpret_cast<GetSystemMetricsForDpiProc>(
        GetProcAddress(user32, "GetSystemMetricsForDpi"));
  }();

  if (get_metrics_for_dpi != nullptr) {
    return get_metrics_for_dpi(index, safe_dpi);
  }
  return Scale(GetSystemMetrics(index), safe_dpi / 96.0);
}

bool IsDwmCompositionActive() {
  BOOL enabled = FALSE;
  return SUCCEEDED(DwmIsCompositionEnabled(&enabled)) && enabled != FALSE;
}

bool IsSystemDarkModePreferred() {
  DWORD light_mode = 1;
  DWORD light_mode_size = sizeof(light_mode);
  const LSTATUS result = RegGetValue(
      HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
      kGetPreferredBrightnessRegValue, RRF_RT_REG_DWORD, nullptr, &light_mode,
      &light_mode_size);
  return result == ERROR_SUCCESS && light_mode == 0;
}

bool IsAutoHideTaskbarOnEdge(UINT edge, const RECT& monitor_rect) {
  APPBARDATA appbar = {};
  appbar.cbSize = sizeof(appbar);
  appbar.uEdge = edge;
  appbar.rc = monitor_rect;
  return SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &appbar) != 0;
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
  HBRUSH background_brush_ = nullptr;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    if (background_brush_ == nullptr) {
      background_brush_ = CreateSolidBrush(kLightWindowBackgroundColor);
    }
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = background_brush_;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  if (background_brush_ != nullptr) {
    DeleteObject(background_brush_);
    background_brush_ = nullptr;
  }
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW,
      Scale(static_cast<int>(origin.x), scale_factor),
      Scale(static_cast<int>(origin.y), scale_factor),
      Scale(static_cast<int>(size.width), scale_factor),
      Scale(static_cast<int>(size.height), scale_factor), nullptr, nullptr,
      GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  ApplyThemeToFrame();
  ConfigureDwmFrame();

  // Trigger WM_NCCALCSIZE recalculation so the custom frameless chrome takes
  // effect cleanly before the window is first presented.
  SetWindowPos(window, nullptr, 0, 0, 0, 0,
               SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_NOOWNERZORDER);

  return OnCreate();
}

bool Win32Window::Show() {
  return ShowWindow(window_handle_, SW_SHOWNORMAL) != FALSE;
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

// static
LRESULT CALLBACK Win32Window::ChildContentSubclassProc(
    HWND hwnd,
    UINT message,
    WPARAM wparam,
    LPARAM lparam,
    UINT_PTR subclass_id,
    DWORD_PTR ref_data) noexcept {
  if (message == WM_NCHITTEST) {
    auto* parent = reinterpret_cast<Win32Window*>(ref_data);
    if (parent != nullptr && parent->HitTestResizeBorder(lparam) != HTCLIENT) {
      return HTTRANSPARENT;
    }
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, ChildContentSubclassProc, subclass_id);
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_NCCALCSIZE: {
      if (lparam == 0) {
        break;
      }
      RECT* target_rect =
          wparam == TRUE
              ? &reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam)->rgrc[0]
              : reinterpret_cast<RECT*>(lparam);
      const LONG original_top = target_rect->top;
      const LONG original_bottom = target_rect->bottom;

      // Preserve Windows' standard left/right/bottom resize frames and
      // maximized work-area bounds, then remove the native top caption bar.
      DefWindowProc(hwnd, message, wparam, lparam);
      AdjustClientRectForCustomFrame(hwnd, target_rect, original_top,
                                     original_bottom);
      return 0;
    }

    case WM_NCHITTEST:
      return HitTestResizeBorder(lparam);

    case WM_NCACTIVATE:
      // Prevent DefWindowProc from painting legacy Win32 caption chrome on
      // activation changes when DWM composition is active.
      return DefWindowProc(
          hwnd, message, wparam,
          IsDwmCompositionActive() ? static_cast<LPARAM>(-1) : lparam);

    case WM_GETMINMAXINFO: {
      LRESULT result = DefWindowProc(hwnd, message, wparam, lparam);
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      if (mmi != nullptr) {
        const UINT dpi = GetDpiForWindowCompat(hwnd);
        const double scale = dpi / 96.0;
        mmi->ptMinTrackSize.x =
            std::max<LONG>(mmi->ptMinTrackSize.x,
                           static_cast<LONG>(Scale(kMinWindowWidthLogical, scale)));
        mmi->ptMinTrackSize.y =
            std::max<LONG>(mmi->ptMinTrackSize.y,
                           static_cast<LONG>(Scale(kMinWindowHeightLogical, scale)));
      }
      return result;
    }

    case WM_ERASEBKGND: {
      HDC hdc = reinterpret_cast<HDC>(wparam);
      if (hdc != nullptr) {
        RECT client_rect = {};
        GetClientRect(hwnd, &client_rect);
        const COLORREF bg_color = custom_background_color_.value_or(
            is_dark_mode_ ? kDarkWindowBackgroundColor
                          : kLightWindowBackgroundColor);
        SetDCBrushColor(hdc, bg_color);
        FillRect(hdc, &client_rect,
                 static_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
        return 1;
      }
      break;
    }

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }

    case WM_SIZE: {
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child window.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOMPOSITIONCHANGED:
      ConfigureDwmFrame();
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      ApplyThemeToFrame();
      return 0;

    case WM_SETTINGCHANGE:
      if (!dark_mode_override_.has_value()) {
        ApplyThemeToFrame();
      }
      break;
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (child_content_ != nullptr) {
    RemoveWindowSubclass(child_content_, ChildContentSubclassProc,
                         kChildContentSubclassId);
    child_content_ = nullptr;
  }

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  if (child_content_ != nullptr && child_content_ != content) {
    RemoveWindowSubclass(child_content_, ChildContentSubclassProc,
                         kChildContentSubclassId);
  }
  child_content_ = content;
  SetParent(content, window_handle_);
  SetWindowSubclass(content, ChildContentSubclassProc, kChildContentSubclassId,
                    reinterpret_cast<DWORD_PTR>(this));
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, TRUE);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame = {};
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

void Win32Window::SetDarkMode(bool is_dark,
                              std::optional<COLORREF> background_color) {
  dark_mode_override_ = is_dark;
  custom_background_color_ = background_color;
  ApplyThemeToFrame();
}

bool Win32Window::IsWindowMaximized() const {
  return window_handle_ != nullptr && IsZoomed(window_handle_) != FALSE;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

LRESULT Win32Window::HitTestResizeBorder(LPARAM lparam) const {
  if (!window_handle_ || IsZoomed(window_handle_) != FALSE) {
    return HTCLIENT;
  }

  RECT window_rect = {};
  if (GetWindowRect(window_handle_, &window_rect) == FALSE) {
    return HTCLIENT;
  }

  const POINT cursor = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
  const UINT dpi = GetDpiForWindowCompat(window_handle_);
  const double scale = dpi / 96.0;
  const int frame_x = GetSystemMetricsForDpiCompat(SM_CXSIZEFRAME, dpi) +
                      GetSystemMetricsForDpiCompat(SM_CXPADDEDBORDER, dpi);
  const int frame_y = GetSystemMetricsForDpiCompat(SM_CYSIZEFRAME, dpi) +
                      GetSystemMetricsForDpiCompat(SM_CXPADDEDBORDER, dpi);
  const int top_border = std::max(4, Scale(kTopResizeBorderLogical, scale));

  const bool on_left = cursor.x >= window_rect.left &&
                       cursor.x < window_rect.left + frame_x;
  const bool on_right = cursor.x < window_rect.right &&
                        cursor.x >= window_rect.right - frame_x;
  const bool on_bottom = cursor.y < window_rect.bottom &&
                         cursor.y >= window_rect.bottom - frame_y;
  const bool on_top = cursor.y >= window_rect.top &&
                      cursor.y < window_rect.top + top_border;

  if (on_top) {
    const int corner_x = frame_x + top_border;
    if (cursor.x < window_rect.left + corner_x) {
      return HTTOPLEFT;
    }
    if (cursor.x >= window_rect.right - corner_x) {
      return HTTOPRIGHT;
    }
    return HTTOP;
  }
  if (on_bottom) {
    const int corner_x = frame_x + top_border;
    if (on_left || cursor.x < window_rect.left + corner_x) {
      return HTBOTTOMLEFT;
    }
    if (on_right || cursor.x >= window_rect.right - corner_x) {
      return HTBOTTOMRIGHT;
    }
    return HTBOTTOM;
  }
  if (on_left) {
    return HTLEFT;
  }
  if (on_right) {
    return HTRIGHT;
  }

  return HTCLIENT;
}

void Win32Window::ConfigureDwmFrame() {
  if (!window_handle_) {
    return;
  }

  // Request Windows 11 rounded corners (graceful no-op on Windows 10).
  const DWORD corner_preference = kDwmWindowCornerRound;
  DwmSetWindowAttribute(window_handle_, DWMWA_WINDOW_CORNER_PREFERENCE,
                        &corner_preference, sizeof(corner_preference));

  // Keep a 1px DWM glass extension at the top edge so native drop shadows and
  // Windows 11 rounded frame borders remain crisp without the native caption.
  if (IsDwmCompositionActive()) {
    const MARGINS margins = {0, 0, 1, 0};
    DwmExtendFrameIntoClientArea(window_handle_, &margins);
  }
}

void Win32Window::ApplyThemeToFrame() {
  if (!window_handle_) {
    return;
  }

  const bool dark = dark_mode_override_.has_value()
                        ? *dark_mode_override_
                        : IsSystemDarkModePreferred();
  is_dark_mode_ = dark;

  BOOL enable_dark_mode = dark ? TRUE : FALSE;
  HRESULT hr = DwmSetWindowAttribute(
      window_handle_, DWMWA_USE_IMMERSIVE_DARK_MODE, &enable_dark_mode,
      sizeof(enable_dark_mode));
  if (FAILED(hr)) {
    DwmSetWindowAttribute(window_handle_,
                          DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1,
                          &enable_dark_mode, sizeof(enable_dark_mode));
  }
}

void Win32Window::AdjustClientRectForCustomFrame(HWND hwnd,
                                                 RECT* rect,
                                                 LONG original_top,
                                                 LONG original_bottom) const {
  if (rect == nullptr) {
    return;
  }

  if (IsZoomed(hwnd) != FALSE) {
    // When maximized, Windows inflates the outer frame beyond the monitor work
    // area. Match DefWindowProc's vertical inset at the top edge so the custom
    // title bar aligns flush with the monitor work area without clipping.
    LONG top_inset = original_bottom - rect->bottom;
    if (top_inset <= 0) {
      HMONITOR monitor = MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST);
      const UINT dpi = monitor != nullptr
                           ? FlutterDesktopGetDpiForMonitor(monitor)
                           : GetDpiForWindowCompat(hwnd);
      top_inset = static_cast<LONG>(
          GetSystemMetricsForDpiCompat(SM_CYSIZEFRAME, dpi) +
          GetSystemMetricsForDpiCompat(SM_CXPADDEDBORDER, dpi));
    }
    rect->top = original_top + top_inset;

    // Preserve a 2px hover reveal strip if the taskbar is set to auto-hide.
    HMONITOR monitor = MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST);
    if (monitor != nullptr) {
      MONITORINFO monitor_info = {};
      monitor_info.cbSize = sizeof(monitor_info);
      if (GetMonitorInfo(monitor, &monitor_info) != FALSE &&
          EqualRect(&monitor_info.rcMonitor, &monitor_info.rcWork) != FALSE) {
        constexpr LONG kAutoHideInset = 2;
        if (IsAutoHideTaskbarOnEdge(ABE_BOTTOM, monitor_info.rcMonitor)) {
          rect->bottom -= kAutoHideInset;
        } else if (IsAutoHideTaskbarOnEdge(ABE_TOP, monitor_info.rcMonitor)) {
          rect->top += kAutoHideInset;
        } else if (IsAutoHideTaskbarOnEdge(ABE_LEFT, monitor_info.rcMonitor)) {
          rect->left += kAutoHideInset;
        } else if (IsAutoHideTaskbarOnEdge(ABE_RIGHT, monitor_info.rcMonitor)) {
          rect->right -= kAutoHideInset;
        }
      }
    }
  } else {
    // When restored, remove only the native top caption bar while preserving
    // the OS-native invisible left/right/bottom resize borders.
    rect->top = original_top;
  }
}
