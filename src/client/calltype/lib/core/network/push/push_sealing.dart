// Configuration of sealed (private) push registration
// (arch-private-push.md 3.1, 6.1). Built once per app run by
// `createPushSealing` (notification_platform.dart) and handed to
// PushService.

import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/push/gateway_keys.dart';

import 'push_key_store.dart';

/// How a push channel of this device is registered right now. The settings
/// surface (package S30) shows it; the wording is limited to the threat
/// scope table of arch-private-push.md 2.1.
enum PushTransport {
  /// Not registered (no token, notifications off, not yet tried).
  none,

  /// The raw provider token is registered with the API server (legacy).
  standard,

  /// The token is sealed to a pinned gateway key; the API server holds only
  /// the sealed blob.
  sealed,
}

class PushSealing {
  const PushSealing({
    required this.keyStore,
    required this.pinnedKeys,
    required this.app,
    this.environment = PushSealEnvironment.prod,
  });

  /// The device's push key (shared by the alert and VoIP registration).
  final PushKeyStore keyStore;

  /// Gateway keys this build accepts; empty = always legacy, and the
  /// client does not even ask the server for its gateway key.
  final List<PinnedGatewayKey> pinnedKeys;

  /// The sealed `app`: bundle id / package name, or the web origin host.
  /// The gateway delivers only to allowlisted `(platform, app, env)`.
  final String app;

  /// `sandbox` only for iOS builds run from Xcode (development APNs).
  final PushSealEnvironment environment;
}

/// The sealed platform of a provider's `platform` value.
PushSealPlatform? sealPlatformOf(String providerPlatform) =>
    switch (providerPlatform) {
      'fcm' => PushSealPlatform.fcm,
      'apns' => PushSealPlatform.apns,
      'webpush' => PushSealPlatform.webpush,
      _ => null,
    };
