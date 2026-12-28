#include "flutter_window.h"

#include <shellapi.h>

#include <algorithm>
#include <cctype>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr char kPlatformChannelName[] = "dev.ovp/platform_adapter";

std::string TrimAscii(const std::string& input) {
  const auto is_space = [](unsigned char ch) {
    return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';
  };
  size_t start = 0;
  while (start < input.size() &&
         is_space(static_cast<unsigned char>(input[start]))) {
    ++start;
  }
  size_t end = input.size();
  while (end > start && is_space(static_cast<unsigned char>(input[end - 1]))) {
    --end;
  }
  return input.substr(start, end - start);
}

bool IsAllowedExternalScheme(const std::string& url) {
  const size_t colon = url.find(':');
  if (colon == std::string::npos || colon == 0) {
    return false;
  }
  std::string scheme = url.substr(0, colon);
  std::transform(scheme.begin(), scheme.end(), scheme.begin(),
                 [](unsigned char ch) {
                   return static_cast<char>(std::tolower(ch));
                 });
  return scheme == "http" || scheme == "https" || scheme == "magnet" ||
         scheme == "ed2k" || scheme == "rtsp" || scheme == "rtmp";
}

std::wstring Utf8ToWide(const std::string& input) {
  if (input.empty()) {
    return std::wstring();
  }
  const int src_len = static_cast<int>(input.size());
  const int wide_len =
      ::MultiByteToWideChar(CP_UTF8, 0, input.c_str(), src_len, nullptr, 0);
  if (wide_len <= 0) {
    return std::wstring();
  }
  std::wstring out(static_cast<size_t>(wide_len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, input.c_str(), src_len, out.data(),
                        wide_len);
  return out;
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
  RegisterPlatformAdapter();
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

void FlutterWindow::RegisterPlatformAdapter() {
  platform_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kPlatformChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  platform_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        const std::string& method = call.method_name();
        if (method == "isTvDevice") {
          result->Success(flutter::EncodableValue(false));
          return;
        }
        if (method == "openExternalUrl") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          std::string raw_url;
          if (args != nullptr) {
            const auto it = args->find(flutter::EncodableValue("url"));
            if (it != args->end()) {
              if (const auto* s = std::get_if<std::string>(&it->second)) {
                raw_url = *s;
              }
            }
          }
          const std::string trimmed = TrimAscii(raw_url);
          if (!IsAllowedExternalScheme(trimmed)) {
            result->Error("INVALID_SCHEME", "Disallowed URL scheme");
            return;
          }
          const std::wstring wide = Utf8ToWide(trimmed);
          if (wide.empty()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const HINSTANCE rc = ::ShellExecuteW(
              nullptr, L"open", wide.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
          result->Success(
              flutter::EncodableValue(reinterpret_cast<INT_PTR>(rc) > 32));
          return;
        }
        if (method == "setImmersive" || method == "setOrientation" ||
            method == "setSystemBarColor") {
          result->Success();
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::OnDestroy() {
  platform_channel_.reset();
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
