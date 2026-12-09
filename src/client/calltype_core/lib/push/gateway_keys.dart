// Private push trust anchor (arch-private-push.md section 3.1).
//
// The app seals its push tokens ONLY to a gateway public key that is pinned
// in the build. `GET /push/gateway-key` merely names the active key; an
// offered key that is not pinned is "no gateway" and the client registers
// the legacy way. WHY: the API server knows identities; if it could hand out
// a key, it could hand out one it can open and the sealing would protect
// nothing (AC-H11).

import 'dart:math';
import 'dart:typed_data';

import 'package:calltype_protocol/crypto/push_seal.dart';

/// One gateway public key the build accepts.
class PinnedGatewayKey {
  PinnedGatewayKey._(this.keyId, this.publicKey);

  /// 16 lower-case hex characters, `pushGatewayKeyId(publicKey)`.
  final String keyId;

  /// The X25519 public key, 32 bytes.
  final Uint8List publicKey;

  /// Builds a pinned key from its wire form. Null when the key is not 32
  /// bytes of base64url or [keyId] is not the key id of that key: a typo in
  /// a build define must never pin something else.
  static PinnedGatewayKey? tryParse(String keyId, String publicKey) {
    try {
      final bytes = decodeBase64UrlLenient(publicKey.trim());
      if (bytes.length != pushKeyLength) return null;
      final id = keyId.trim().toLowerCase();
      if (pushGatewayKeyId(bytes) != id) return null;
      return PinnedGatewayKey._(id, bytes);
    } on FormatException {
      return null;
    } on PushSealException {
      return null;
    }
  }
}

/// Gateway keys pinned per API base URL (normalized: lower case, no trailing
/// slash). EMPTY on purpose until the owner's ops agent has created the
/// production gateway key: then its `keyId:publicKey` goes here, and the
/// next key is added BEFORE the gateway switches to it (rotation ships in a
/// release first). Without an entry the app keeps the legacy registration.
const builtInPinnedGatewayKeys = <String, List<String>>{
  // 'https://api.jaychat.app': ['<keyId>:<base64url public key>'],
};

/// `--dart-define=JAY_PUSH_GATEWAY_KEYS=<keyId>:<base64url key>,...` for
/// self-hosted builds (and test builds against a local gateway).
const _definedGatewayKeys = String.fromEnvironment('JAY_PUSH_GATEWAY_KEYS');

/// Parses `keyId:key,keyId:key`; malformed or mismatching entries are
/// dropped.
List<PinnedGatewayKey> parsePinnedGatewayKeys(String spec) => [
  for (final entry in spec.split(','))
    if (entry.contains(':'))
      ?PinnedGatewayKey.tryParse(
        entry.substring(0, entry.indexOf(':')),
        entry.substring(entry.indexOf(':') + 1),
      ),
];

/// The keys this build accepts for [apiBaseUrl]. A non-empty build define
/// replaces the built-in list entirely (a self-hosted build must not trust
/// the production gateway key for its own server, nor the other way round).
List<PinnedGatewayKey> pinnedGatewayKeysFor(
  String apiBaseUrl, {
  String define = _definedGatewayKeys,
}) {
  if (define.trim().isNotEmpty) return parsePinnedGatewayKeys(define);
  var base = apiBaseUrl.trim().toLowerCase();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  return parsePinnedGatewayKeys(
    (builtInPinnedGatewayKeys[base] ?? const []).join(','),
  );
}

/// The answer of `GET /push/gateway-key`.
class PushGatewayOffer {
  const PushGatewayOffer({
    required this.keyId,
    required this.publicKey,
    required this.platforms,
  });

  final String keyId;

  /// base64url, as the server sent it. Never used for sealing directly.
  final String publicKey;

  /// Sealed platforms the server routes: `fcm`, `apns`, `apns-voip`,
  /// `webpush`.
  final List<String> platforms;

  /// Null when the body is not the documented shape.
  static PushGatewayOffer? fromJson(Object? json) {
    if (json is! Map) return null;
    final keyId = json['keyId'];
    final publicKey = json['publicKey'];
    final platforms = json['platforms'];
    if (keyId is! String || publicKey is! String || platforms is! List) {
      return null;
    }
    return PushGatewayOffer(
      keyId: keyId,
      publicKey: publicKey,
      platforms: [
        for (final p in platforms)
          if (p is String) p,
      ],
    );
  }
}

/// Why [selectPinnedGatewayKey] refused (for a log line; never shown).
enum GatewayKeyRefusal {
  /// The server has no gateway (404) or the build pins nothing.
  noGateway,

  /// The offered key id is not pinned in this build.
  notPinned,

  /// The key id is pinned but the offered key bytes differ from the pinned
  /// ones: the server lies or is misconfigured. Never sealed to.
  keyMismatch,

  /// The server does not route sealed pushes of this platform.
  platformNotOffered,
}

/// The pinned key to seal a [platform] token to, or the reason there is
/// none. The returned key is ALWAYS the pinned copy, never the server's
/// bytes (AC-H11).
({PinnedGatewayKey? key, GatewayKeyRefusal? refusal}) selectPinnedGatewayKey(
  PushGatewayOffer? offer,
  List<PinnedGatewayKey> pinned, {
  required PushSealPlatform platform,
}) {
  if (offer == null || pinned.isEmpty) {
    return (key: null, refusal: GatewayKeyRefusal.noGateway);
  }
  final id = offer.keyId.trim().toLowerCase();
  PinnedGatewayKey? match;
  for (final key in pinned) {
    if (key.keyId == id) match = key;
  }
  if (match == null) return (key: null, refusal: GatewayKeyRefusal.notPinned);
  Uint8List offered;
  try {
    offered = decodeBase64UrlLenient(offer.publicKey.trim());
  } on FormatException {
    return (key: null, refusal: GatewayKeyRefusal.keyMismatch);
  }
  if (!_sameBytes(offered, match.publicKey)) {
    return (key: null, refusal: GatewayKeyRefusal.keyMismatch);
  }
  if (!offer.platforms.contains(platform.wire)) {
    return (key: null, refusal: GatewayKeyRefusal.platformNotOffered);
  }
  return (key: match, refusal: null);
}

/// A fresh 32-byte push key (arch-private-push.md 3.2): generated once per
/// install, shared by the alert and the VoIP registration.
Uint8List newPushKey([Random? random]) {
  final rng = random ?? Random.secure();
  return Uint8List.fromList(
    List.generate(pushKeyLength, (_) => rng.nextInt(256)),
  );
}

/// Seals [token] for [key]. A thin wrapper so callers cannot pass an
/// unpinned key by accident: the type only exists for pinned keys.
Future<String> sealToPinnedGateway({
  required PinnedGatewayKey key,
  required PushSealPlatform platform,
  required String token,
  required PushSealEnvironment environment,
  required String app,
}) => sealPushToken(
  gatewayPublicKey: key.publicKey,
  token: PushSealedToken(
    platform: platform,
    token: token,
    environment: environment,
    app: app,
  ),
);

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
