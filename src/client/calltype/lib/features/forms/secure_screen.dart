import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Turns the platform's "secure window" on and off (Android `FLAG_SECURE`:
/// no screenshot, no screen recording, blank recent-apps thumbnail). Used
/// while a form that asks for a secret is open (spec 2026-12-08-bot-forms).
///
/// WHY only Android: iOS and the web have no equivalent switch a Flutter
/// app may flip per screen; the app lock overlay already hides the content
/// when iOS takes its app-switcher snapshot. A missing channel (tests,
/// desktop) is a no-op, never an error.
class SecureScreen {
  const SecureScreen();

  static const _channel = MethodChannel('jay/secure_screen');

  Future<void> set(bool on) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('set', on);
    } on MissingPluginException {
      // No native side (widget tests): nothing to switch.
    } on PlatformException {
      // Best effort: the form still works without the flag.
    }
  }
}
