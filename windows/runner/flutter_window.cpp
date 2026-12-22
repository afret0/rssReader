#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  video_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "rssreader/video_window_native",
          &flutter::StandardMethodCodec::GetInstance());
  video_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "configure") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args) {
            ConfigureVideoWindow(*args);
          }
          result->Success();
          return;
        }
        if (call.method_name() == "close") {
          HWND target = video_hwnd_;
          if (!target || !IsWindow(target)) {
            target = FindVideoHwnd();
          }
          if (target) {
            PostMessage(target, WM_CLOSE, 0, 0);
          }
          video_hwnd_ = nullptr;
          result->Success();
          return;
        }
        result->NotImplemented();
      });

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
  video_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

namespace {

struct VideoEnumContext {
  DWORD process_id;
  HWND result;
};

BOOL CALLBACK CollectVideoWindow(HWND hwnd, LPARAM lparam) {
  auto* context = reinterpret_cast<VideoEnumContext*>(lparam);
  DWORD pid = 0;
  GetWindowThreadProcessId(hwnd, &pid);
  if (pid != context->process_id) {
    return TRUE;
  }
  wchar_t class_name[64];
  if (GetClassNameW(hwnd, class_name, 64) &&
      wcscmp(class_name, L"FLUTTER_MULTI_WINDOW_WIN32_WINDOW") == 0) {
    context->result = hwnd;
    return FALSE;
  }
  return TRUE;
}

void ApplyVideoFrame(HWND hwnd, int width, int height) {
  RECT work{0, 0, 1280, 800};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  DWORD style = static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_STYLE));
  DWORD ex_style = static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
  RECT probe{0, 0, width, height};
  AdjustWindowRectEx(&probe, style, FALSE, ex_style);
  int chrome_w = (probe.right - probe.left) - width;
  int chrome_h = (probe.bottom - probe.top) - height;
  int work_w = work.right - work.left;
  int work_h = work.bottom - work.top;
  if (width > work_w - chrome_w) {
    width = work_w - chrome_w;
  }
  if (height > work_h - chrome_h) {
    height = work_h - chrome_h;
  }
  if (width < 1) {
    width = 1;
  }
  if (height < 1) {
    height = 1;
  }
  int outer_w = width + chrome_w;
  int outer_h = height + chrome_h;
  int x = work.left + (work_w - outer_w) / 2;
  int y = work.top + (work_h - outer_h) / 2;
  SetWindowPos(hwnd, nullptr, x, y, outer_w, outer_h,
               SWP_NOZORDER | SWP_NOACTIVATE);
}

int VideoIntArg(const flutter::EncodableMap& args, const char* key,
                int fallback) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) {
    return fallback;
  }
  if (const auto* v = std::get_if<int32_t>(&it->second)) {
    return *v;
  }
  if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
    return static_cast<int>(*v64);
  }
  return fallback;
}

}  // namespace

HWND FlutterWindow::FindVideoHwnd() {
  if (video_hwnd_ && IsWindow(video_hwnd_)) {
    return video_hwnd_;
  }
  VideoEnumContext context{GetCurrentProcessId(), nullptr};
  EnumWindows(CollectVideoWindow, reinterpret_cast<LPARAM>(&context));
  video_hwnd_ = context.result;
  return video_hwnd_;
}

void FlutterWindow::ConfigureVideoWindow(const flutter::EncodableMap& args) {
  HWND hwnd = FindVideoHwnd();
  if (!hwnd) {
    return;
  }
  auto title_it = args.find(flutter::EncodableValue("title"));
  if (title_it != args.end()) {
    if (const auto* title = std::get_if<std::string>(&title_it->second)) {
      int len = MultiByteToWideChar(CP_UTF8, 0, title->c_str(), -1, nullptr, 0);
      if (len > 0) {
        std::wstring wide(len, L'\0');
        MultiByteToWideChar(CP_UTF8, 0, title->c_str(), -1, wide.data(), len);
        SetWindowTextW(hwnd, wide.c_str());
      }
    }
  }
  ApplyVideoFrame(hwnd, VideoIntArg(args, "width", 640),
                  VideoIntArg(args, "height", 480));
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
