import 'dart:ffi';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win32;

// DWM window attributes of Windows 11 (build 22000 and later). Older
// Windows rejects them and the call does nothing.
const _kDwmwaWindowCornerPreference = 33;
const _kDwmwaBorderColor = 34;
const _kDwmwcpDefault = 0;
const _kDwmwcpDoNotRound = 1;
const _kDwmwaColorNone = 0xFFFFFFFE;
const _kDwmwaColorDefault = 0xFFFFFFFF;

/// The main window of this process: the runner's Flutter window.
int _mainWindow() {
  final cls = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
  final pid = calloc<Uint32>();
  try {
    final self = win32.GetCurrentProcessId();
    var hwnd = 0;
    while (true) {
      hwnd = win32.FindWindowEx(0, hwnd, cls, nullptr);
      if (hwnd == 0) return 0;
      win32.GetWindowThreadProcessId(hwnd, pid);
      if (pid.value == self) return hwnd;
    }
  } finally {
    calloc.free(cls);
    calloc.free(pid);
  }
}

void _setDword(int hwnd, int attribute, int value) {
  final p = calloc<Uint32>()..value = value;
  try {
    win32.DwmSetWindowAttribute(hwnd, attribute, p, sizeOf<Uint32>());
  } finally {
    calloc.free(p);
  }
}

/// Turns the border and the rounded corners that Windows 11 draws around
/// the main window off ([plain]) or back on.
///
/// A window that shows only a floating card on a transparent background,
/// like the quick support bar, otherwise gets a thin rounded outline around
/// its whole transparent area.
void setMainWindowPlain(bool plain) {
  if (!Platform.isWindows) return;
  try {
    final hwnd = _mainWindow();
    if (hwnd == 0) return;
    _setDword(hwnd, _kDwmwaBorderColor,
        plain ? _kDwmwaColorNone : _kDwmwaColorDefault);
    _setDword(hwnd, _kDwmwaWindowCornerPreference,
        plain ? _kDwmwcpDoNotRound : _kDwmwcpDefault);
  } catch (_) {}
}

// Region combine mode (wingdi.h) and GDI32 region functions not exposed by
// package:win32.
const _kRgnOr = 2;

final DynamicLibrary _gdi32 = DynamicLibrary.open('gdi32.dll');

final int Function(int x1, int y1, int x2, int y2, int w, int h)
    _createRoundRectRgn = _gdi32.lookupFunction<
        IntPtr Function(
            Int32 x1, Int32 y1, Int32 x2, Int32 y2, Int32 w, Int32 h),
        int Function(int x1, int y1, int x2, int y2, int w, int h)>(
      'CreateRoundRectRgn',
    );

final int Function(int hrgnDst, int hrgnSrc1, int hrgnSrc2, int iMode)
    _combineRgn = _gdi32.lookupFunction<
        Int32 Function(
            IntPtr hrgnDst, IntPtr hrgnSrc1, IntPtr hrgnSrc2, Int32 iMode),
        int Function(int hrgnDst, int hrgnSrc1, int hrgnSrc2, int iMode)>(
      'CombineRgn',
    );

/// Limits the main window on Windows to the rounded rectangles in [parts]
/// (logical coordinates scaled by [devicePixelRatio]), or restores the full
/// window when [parts] is empty.
///
/// This lets clicks in the transparent area around the floating session bar
/// pass through to windows behind it.
void setMainWindowCut(
  List<Rect> parts, {
  required double radius,
  double devicePixelRatio = 1.0,
}) {
  if (!Platform.isWindows) return;
  try {
    final hwnd = _mainWindow();
    if (hwnd == 0) return;
    if (parts.isEmpty) {
      win32.SetWindowRgn(hwnd, 0, win32.TRUE);
      return;
    }
    final dpr = devicePixelRatio <= 0 ? 1.0 : devicePixelRatio;
    final diameter = (radius * dpr * 2).round();
    int combined = 0;
    for (final part in parts) {
      final left = (part.left * dpr).floor();
      final top = (part.top * dpr).floor();
      final right = (part.right * dpr).ceil() + 1;
      final bottom = (part.bottom * dpr).ceil() + 1;
      final rgn =
          _createRoundRectRgn(left, top, right, bottom, diameter, diameter);
      if (rgn == 0) continue;
      if (combined == 0) {
        combined = rgn;
      } else {
        _combineRgn(combined, combined, rgn, _kRgnOr);
        win32.DeleteObject(rgn);
      }
    }
    if (combined == 0) return;
    // SetWindowRgn takes ownership of the region handle on success.
    if (win32.SetWindowRgn(hwnd, combined, win32.TRUE) == 0) {
      win32.DeleteObject(combined);
    }
  } catch (_) {}
}
