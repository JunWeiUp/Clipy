#include <windows.h>
#include <gdiplus.h>
#include <iostream>
#include "runner/screenshot_capture.h"

namespace {
int Fail(const char* label, HWND candidate, HWND owner, ULONG_PTR token) {
  std::cerr << "FAIL: " << label << '\n';
  if (candidate) DestroyWindow(candidate);
  if (owner) DestroyWindow(owner);
  if (token) Gdiplus::GdiplusShutdown(token);
  return 1;
}
}  // namespace

#define CHECK(expr, label) \
  do { \
    if (!(expr)) return Fail((label), candidate, owner, token); \
  } while (false)

int main() {
  Gdiplus::GdiplusStartupInput input;
  ULONG_PTR token = 0;
  HWND owner = nullptr;
  HWND candidate = nullptr;
  CHECK(Gdiplus::GdiplusStartup(&token, &input, nullptr) == Gdiplus::Ok, "GDI startup");
  owner = CreateWindowW(L"STATIC", L"Clipy capture test owner", WS_OVERLAPPEDWINDOW,
                        0, 0, 100, 100, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  candidate = CreateWindowW(L"STATIC", L"Clipy capture test target", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                            200, 200, 360, 240, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  CHECK(owner != nullptr && candidate != nullptr, "create test windows");

  for (const auto mode : {ScreenshotMode::kRegion, ScreenshotMode::kWindow, ScreenshotMode::kFullscreen}) {
    for (const bool cancel : {true, false}) {
      int callbacks = 0;
      bool valid_result = false;
      int png_width = 0, png_height = 0;
      ScreenshotCapture capture(owner, [&](std::vector<uint8_t> png, std::string error) {
        ++callbacks;
        if (png.size() > 24) {
          auto integer = [&](size_t offset) {
            return static_cast<int>((static_cast<uint32_t>(png[offset]) << 24) |
                (static_cast<uint32_t>(png[offset + 1]) << 16) |
                (static_cast<uint32_t>(png[offset + 2]) << 8) | png[offset + 3]);
          };
          png_width = integer(16); png_height = integer(20);
        }
        valid_result = error.empty() && (cancel ? png.empty() :
            png.size() > 8 && png[0] == 137 && png[1] == 80 && png[2] == 78);
      });
      CHECK(capture.Start(mode), "start capture");
      HWND overlay = FindWindowW(L"ClipyCloneScreenshotOverlay", nullptr);
      CHECK(overlay != nullptr, "overlay exists");
      const ULONGLONG paint_start = GetTickCount64();
      UpdateWindow(overlay);  // cover the real paint path, not only window creation
      CHECK(GetTickCount64() - paint_start < 5000, "overlay paint blocked input");
      if (cancel) {
        SendMessageW(overlay, WM_KEYDOWN, VK_ESCAPE, 0);
        capture.Cancel();  // idempotence, including after the HWND is destroyed
      } else {
        POINT point{300, 300};
        ScreenToClient(overlay, &point);
        SendMessageW(overlay, WM_MOUSEMOVE, 0, MAKELPARAM(point.x, point.y));
        SendMessageW(overlay, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(point.x, point.y));
        if (mode == ScreenshotMode::kRegion) { point.x += 120; point.y += 80; }
        SendMessageW(overlay, WM_LBUTTONUP, 0, MAKELPARAM(point.x, point.y));
        if (mode == ScreenshotMode::kRegion) {
          CHECK(callbacks == 0 && capture.active(), "region remains adjustable after release");
          // Move from inside, then extend the bottom-right handle.
          POINT inside{point.x - 60, point.y - 40};
          SendMessageW(overlay, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(inside.x, inside.y));
          SendMessageW(overlay, WM_MOUSEMOVE, MK_LBUTTON, MAKELPARAM(inside.x + 20, inside.y + 20));
          SendMessageW(overlay, WM_LBUTTONUP, 0, MAKELPARAM(inside.x + 20, inside.y + 20));
          point.x += 20; point.y += 20;
          SendMessageW(overlay, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(point.x, point.y));
          SendMessageW(overlay, WM_MOUSEMOVE, MK_LBUTTON, MAKELPARAM(point.x + 20, point.y + 10));
          SendMessageW(overlay, WM_LBUTTONUP, 0, MAKELPARAM(point.x + 20, point.y + 10));
          SendMessageW(overlay, WM_KEYDOWN, VK_RETURN, 0);
          CHECK(png_width == 140 && png_height == 90, "moved and resized region dimensions");
        }
      }
      CHECK(valid_result, "PNG result or cancellation mismatch");
      CHECK(callbacks == 1 && !capture.active(), "single completion and overlay released");
    }
  }
  for (int i = 0; i < 10; ++i) {
    ScreenshotCapture capture(owner, [](auto, auto) {});
    CHECK(capture.Start(ScreenshotMode::kRegion), "repeat start");
    capture.Cancel();
  }
  std::cout << "PASS: adjustable region/window/display PNG, Enter/Esc/cancel, single completion, 10 repeated sessions\n";
  DestroyWindow(candidate);
  DestroyWindow(owner);
  Gdiplus::GdiplusShutdown(token);
  return 0;
}
