import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/push/gateway_keys.dart';
import 'package:flutter/foundation.dart';

import 'package:calltype_core/network/api_client.dart';
import '../calls/callkit_ring_platform.dart' show ringPushBackgroundHandler;
import '../../core/network/push_service.dart';
import '../../core/storage/secure_storage.dart';
import 'local_notifier.dart';
import 'notification_service.dart';
import 'plugin_local_notifier.dart';
import 'web_local_notifier.dart';
import 'web_platform.dart';
import 'web_push_provider.dart';

/// The local notifier of the running platform (spec section 2): the browser
/// API on the web, flutter_local_notifications on mobile and desktop.
LocalNotifier createLocalNotifier() {
  if (kIsWeb) return WebLocalNotifier();
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
    case TargetPlatform.iOS:
    case TargetPlatform.macOS:
    case TargetPlatform.windows:
    case TargetPlatform.linux:
      return PluginLocalNotifier();
    case TargetPlatform.fuchsia:
      return NoopLocalNotifier();
  }
}

/// The server push channel of the running platform, or null where there is
/// none (desktop: no OS push channel without a store app, spec N7).
///
/// [onBackgroundPush] (iOS): runs the background sync for a
/// `content-available` alert and answers `newData`, `noData` or `failed`
/// (spec 2026-12-19-background-sync B2).
PushProvider? createPushProvider(
  ApiClient apiClient, {
  Future<String> Function()? onBackgroundPush,
}) {
  if (kIsWeb) {
    return WebPlatform.instance.pushSupported
        ? WebPushProvider(apiClient: apiClient)
        : null;
  }
  return switch (defaultTargetPlatform) {
    // The background handler shows the full-screen call of a ring push
    // (call ringing spec, section 2, Android).
    TargetPlatform.android => FcmPushProvider(
      backgroundHandler: ringPushBackgroundHandler,
    ),
    // Native APNs token, not Firebase (spec section 2, iOS).
    TargetPlatform.iOS => ApnsPushProvider(onBackgroundPush: onBackgroundPush),
    _ => null,
  };
}

/// Private push configuration of this build (arch-private-push.md 3.1,
/// 6.1), null where there is no server push channel. The pinned gateway
/// keys come from the build (`gateway_keys.dart` or the
/// `JAY_PUSH_GATEWAY_KEYS` define), NEVER from the server; with none pinned
/// the app registers the legacy way, as before this epic.
PushSealing? createPushSealing(String apiBaseUrl) {
  final String app;
  if (kIsWeb) {
    // The gateway allowlists Web Push by the origin host (`webpush /
    // app.jaychat.app / prod`).
    app = Uri.base.host;
  } else if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    app = _pushAppId;
  } else {
    return null;
  }
  return PushSealing(
    keyStore: SecurePushKeyStore(),
    pinnedKeys: pinnedGatewayKeysFor(apiBaseUrl),
    app: app,
    environment: pushEnvironment(
      ios: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS,
      release: kReleaseMode,
    ),
  );
}

/// Bundle id (iOS) and package name (Android) are both `cz.zcloud.jay`;
/// a fork with its own ids sets `--dart-define=JAY_PUSH_APP_ID=...`.
const _pushAppId = String.fromEnvironment(
  'JAY_PUSH_APP_ID',
  defaultValue: 'cz.zcloud.jay',
);

/// `--dart-define=JAY_PUSH_ENV=sandbox|prod` overrides the default.
const _pushEnvDefine = String.fromEnvironment('JAY_PUSH_ENV');

/// The APNs environment the token belongs to: a debug or profile build run
/// from Xcode gets development (`sandbox`) tokens, TestFlight and the App
/// Store production ones. FCM and Web Push have only `prod`.
@visibleForTesting
PushSealEnvironment pushEnvironment({
  required bool ios,
  required bool release,
  String define = _pushEnvDefine,
}) {
  final defined = PushSealEnvironment.fromWire(define);
  if (defined != null) return defined;
  if (!ios) return PushSealEnvironment.prod;
  return release ? PushSealEnvironment.prod : PushSealEnvironment.sandbox;
}

/// Notification settings live next to the other device-local settings.
class SecureStoragePrefs implements NotificationPrefsStore {
  SecureStoragePrefs(this._storage);
  final SecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key);

  @override
  Future<void> write(String key, String value) => _storage.write(key, value);
}

/// Web: the tab is visible and focused. Elsewhere Flutter's lifecycle is
/// the whole truth (see the caller in main.dart).
bool get webDocumentFocused => !kIsWeb || WebPlatform.instance.documentFocused;
