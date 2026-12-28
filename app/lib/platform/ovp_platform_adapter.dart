import 'package:flutter/services.dart';

/// Unified native platform capability contract across Android, iOS, Windows,
/// macOS, Linux, and HarmonyOS (OHOS).
///
/// Covers:
/// - Isolated first-party HTTPS WebView login (`WebLoginProvider`)
/// - File & directory SAF / DocumentViewPicker authorization (`DocumentReader`)
/// - Screen orientation & immersive system bar synchronization
/// - Confirmed external media / link launching
class OvpPlatformAdapter {
  const OvpPlatformAdapter._();

  static const _channel = MethodChannel('dev.ovp/platform_adapter');

  static const Set<String> allowedExternalSchemes = {
    'http',
    'https',
    'magnet',
    'ed2k',
    'rtsp',
    'rtmp',
  };

  static bool isAllowedExternalUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme.isEmpty) return false;
    return allowedExternalSchemes.contains(uri.scheme.toLowerCase());
  }

  static Future<bool> isTvDevice() async {
    try {
      final res = await _channel.invokeMethod<bool>('isTvDevice');
      return res ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<void> setImmersive(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setImmersive', {'enabled': enabled});
    } catch (_) {}
  }

  static Future<void> setOrientation(String mode) async {
    try {
      await _channel.invokeMethod<void>('setOrientation', {'mode': mode});
    } catch (_) {}
  }

  static Future<void> setSystemBarColor(String hexColor) async {
    try {
      await _channel.invokeMethod<void>('setSystemBarColor', {
        'color': hexColor,
      });
    } catch (_) {}
  }

  static Future<Map<String, Object?>?> openIsolatedWebLogin({
    required String url,
    String? title,
    String? urlPrefix,
    List<String> cookieNames = const [],
    int timeoutSec = 300,
  }) async {
    final res = await _channel.invokeMapMethod<String, Object?>(
      'openIsolatedWebLogin',
      {
        'url': url,
        'title': title,
        'urlPrefix': urlPrefix,
        'cookieNames': cookieNames,
        'timeoutSec': timeoutSec,
      },
    );
    return res;
  }

  static Future<List<String>> pickPluginFiles() async {
    final res = await _channel.invokeListMethod<String>('pickPluginFiles');
    return res ?? const [];
  }

  static Future<String?> pickPluginDirectory() async {
    return _channel.invokeMethod<String>('pickPluginDirectory');
  }

  static Future<bool> openExternalUrl(String url) async {
    if (!isAllowedExternalUrl(url)) {
      throw ArgumentError.value(url, 'url', 'Disallowed external URL scheme');
    }
    try {
      final res = await _channel.invokeMethod<bool>('openExternalUrl', {
        'url': url,
      });
      return res ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
