import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/theme/cupo_theme.dart';

/// Lightweight runtime device capability probe for distinguishing Android TV /
/// set-top boxes (including Chinese OEM Android 9 TVs such as Hisense that may
/// run at dense logical widths) from phones, tablets, and macOS/Windows desktops.
abstract final class CupoDeviceProfile {
  static const MethodChannel _channel = MethodChannel('com.cupo.x/device');

  static bool? _nativeIsAndroidTv;
  static bool _initialized = false;

  @visibleForTesting
  static bool? debugOverrideIsTv;

  @visibleForTesting
  static bool? debugOverrideIsMobileTouch;

  /// Queries Android's `UiModeManager` / `PackageManager` once on startup.
  /// No-op on non-Android platforms and gracefully silent if the channel is absent.
  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    if (kIsWeb || !Platform.isAndroid) {
      _nativeIsAndroidTv = false;
      return;
    }
    try {
      final result = await _channel.invokeMethod<bool>('isAndroidTv');
      if (result != null) {
        _nativeIsAndroidTv = result;
      }
    } catch (_) {
      // Fall back to viewport heuristic when channel is unavailable.
    }
  }

  /// Returns `true` ONLY on Android TV / TV boxes (never on iOS, macOS, Windows,
  /// Linux, or Android phones).
  static bool isTvMode(BuildContext context) {
    final override = debugOverrideIsTv;
    if (override != null) return override;
    if (kIsWeb || !Platform.isAndroid) return false;
    if (_nativeIsAndroidTv != null) return _nativeIsAndroidTv!;
    final size = MediaQuery.sizeOf(context);
    return size.width >= CupoBreakpoints.wide && size.width > size.height;
  }

  /// Returns `true` ONLY on iOS / Android phones & tablets (never on macOS,
  /// Windows, Linux, web, or Android TV / TV boxes).
  static bool isMobileTouch(BuildContext context) {
    final override = debugOverrideIsMobileTouch;
    if (override != null) return override;
    if (isTvMode(context)) return false;
    if (kIsWeb) return false;
    return Platform.isIOS || Platform.isAndroid;
  }

  @visibleForTesting
  static void resetForTesting() {
    debugOverrideIsTv = null;
    debugOverrideIsMobileTouch = null;
    _nativeIsAndroidTv = null;
    _initialized = false;
  }
}
