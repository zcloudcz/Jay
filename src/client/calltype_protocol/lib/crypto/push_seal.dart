/// Privacy-preserving push: sealed provider tokens and encrypted push data
/// (docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md section 3;
/// byte layout in docs/protocol/crypto.md "Private push").
///
/// - The device seals its provider token to the push gateway's PINNED X25519
///   key ([sealPushToken]). The API server stores only the sealed blob, so a
///   leak of its database yields no token; the gateway opens it
///   ([openPushToken], mirrored in C#) and never learns who the device is.
/// - The API server encrypts `{type, conversationId, callId?}` under a
///   per-device push key ([PushDataCipher]), so Apple, Google and the gateway
///   see no conversation id, and replaces the conversation id in collapse
///   fields with a per-device HMAC ([pushCollapse]).
///
/// The C# mirror (gateway and API) and the Swift/Kotlin decryptors must
/// reproduce `test/vectors/push_seal_v1.json`.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

/// HKDF info of the token seal. Never rename (sealed blobs stop opening).
const _sealInfo = 'CallType-PushSeal-v1';

/// AES-GCM associated data of the push data. Never rename.
const _dataAad = 'CallType-PushData-v1';

/// HMAC message prefix of the collapse value. Never rename (collapse values
/// would change, which is harmless, but the vectors pin it).
const _collapsePrefix = 'collapse|';

const _keyIdLength = 8;
const _x25519Length = 32;
const _nonceLength = 12;
const _tagLength = 16;

/// Padded plaintext size of a sealed provider token.
const pushSealTokenPadded = 512;

/// Padded plaintext size of a sealed Web Push subscription.
const pushSealWebPushPadded = 2560;

/// Longest sealed token on the wire (base64url characters).
const maxSealedPushTokenLength = 4096;

/// Longest encrypted push data `d` (base64url characters).
const maxPushDataLength = 1024;

/// Length of the per-device push key.
const pushKeyLength = 32;

final _aes = AesGcm.with256bits();

class PushSealException implements Exception {
  const PushSealException(this.reason);

  /// `bad_key`, `bad_format`, `unknown_key`, `decrypt`, `bad_padding`,
  /// `bad_plaintext`, `too_long`.
  final String reason;

  @override
  String toString() => 'PushSealException: $reason';
}

/// Platform inside a sealed token (`p`).
enum PushSealPlatform {
  fcm('fcm'),
  apns('apns'),
  apnsVoip('apns-voip'),
  webpush('webpush');

  const PushSealPlatform(this.wire);
  final String wire;

  /// Padded plaintext size for this platform.
  int get paddedSize =>
      this == webpush ? pushSealWebPushPadded : pushSealTokenPadded;

  static PushSealPlatform? fromWire(Object? value) {
    for (final p in values) {
      if (p.wire == value) return p;
    }
    return null;
  }
}

/// Provider environment inside a sealed token (`env`).
enum PushSealEnvironment {
  prod,
  sandbox;

  static PushSealEnvironment? fromWire(Object? value) {
    for (final e in values) {
      if (e.name == value) return e;
    }
    return null;
  }
}

/// Base64url without padding (the wire form of every value here).
String base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

/// Decodes base64url with or without padding; throws [FormatException].
Uint8List decodeBase64UrlLenient(String value) {
  final pad = (4 - value.length % 4) % 4;
  if (pad == 3) throw const FormatException('bad base64url length');
  return base64Url.decode(value + '=' * pad);
}

/// Key id of a gateway public key: the first 8 bytes of SHA-256(gwPub),
/// lower-case hex (16 characters).
String pushGatewayKeyId(List<int> gatewayPublicKey) {
  if (gatewayPublicKey.length != _x25519Length) {
    throw const PushSealException('bad_key');
  }
  return _hex(hash.sha256.convert(gatewayPublicKey).bytes.sublist(0, 8));
}

String _hex(List<int> bytes) =>
    [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

Uint8List _keyIdBytes(List<int> gatewayPublicKey) => Uint8List.fromList(
  hash.sha256.convert(gatewayPublicKey).bytes.sublist(0, _keyIdLength),
);

Future<SecretKey> _sealKey({
  required List<int> shared,
  required List<int> ephemeralPublic,
  required List<int> gatewayPublic,
}) async {
  // X25519 with a low-order point gives all zeros; such a "shared" secret
  // is known to everybody, so it is refused on both sides.
  if (shared.every((b) => b == 0)) throw const PushSealException('bad_key');
  return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: SecretKey(shared),
    nonce: [...ephemeralPublic, ...gatewayPublic],
    info: utf8.encode(_sealInfo),
  );
}

/// What a sealed token carries (opened by the gateway).
class PushSealedToken {
  const PushSealedToken({
    required this.platform,
    required this.token,
    required this.environment,
    required this.app,
  });

  final PushSealPlatform platform;

  /// FCM token, APNs hex token, VoIP token, or the Web Push subscription
  /// JSON (`PushSubscription.toJSON()` as a string).
  final String token;
  final PushSealEnvironment environment;

  /// Bundle id or package name (`cz.zcloud.jay`), or the web origin host.
  final String app;
}

Uint8List _plaintext(PushSealedToken t) {
  Map<String, dynamic> json(String pad) => {
    'v': 1,
    'p': t.platform.wire,
    't': t.token,
    'env': t.environment.name,
    'app': t.app,
    'pad': pad,
  };
  final base = utf8.encode(jsonEncode(json(''))).length;
  final padLength = t.platform.paddedSize - base;
  if (padLength < 0) throw const PushSealException('too_long');
  final bytes = utf8.encode(jsonEncode(json('0' * padLength)));
  assert(bytes.length == t.platform.paddedSize);
  return bytes;
}

/// Seals [token] to the gateway key [gatewayPublicKey] (32 bytes, which the
/// caller MUST have taken from the keys pinned in the build, never from the
/// server). Returns base64url without padding:
/// `keyId(8) || eph.public(32) || nonce(12) || AES-256-GCM(plaintext) || tag(16)`.
///
/// [ephemeralSeedForVectors] and [nonceForVectors] are ONLY for the
/// deterministic test vectors; production callers never pass them (a fresh
/// ephemeral key per sealing makes two registrations of one token look
/// unrelated to the API server).
Future<String> sealPushToken({
  required List<int> gatewayPublicKey,
  required PushSealedToken token,
  List<int>? ephemeralSeedForVectors,
  List<int>? nonceForVectors,
}) async {
  if (gatewayPublicKey.length != _x25519Length) {
    throw const PushSealException('bad_key');
  }
  final plaintext = _plaintext(token);
  final x25519 = X25519();
  final eph = ephemeralSeedForVectors == null
      ? await x25519.newKeyPair()
      : await x25519.newKeyPairFromSeed(ephemeralSeedForVectors);
  final ephPublic = (await eph.extractPublicKey()).bytes;
  final shared = await (await x25519.sharedSecretKey(
    keyPair: eph,
    remotePublicKey: SimplePublicKey(
      gatewayPublicKey,
      type: KeyPairType.x25519,
    ),
  )).extractBytes();
  final key = await _sealKey(
    shared: shared,
    ephemeralPublic: ephPublic,
    gatewayPublic: gatewayPublicKey,
  );
  final nonce = nonceForVectors ?? _aes.newNonce();
  if (nonce.length != _nonceLength) throw const PushSealException('bad_format');
  final box = await _aes.encrypt(plaintext, secretKey: key, nonce: nonce);
  return base64UrlNoPad([
    ..._keyIdBytes(gatewayPublicKey),
    ...ephPublic,
    ...box.nonce,
    ...box.cipherText,
    ...box.mac.bytes,
  ]);
}

/// Opens a sealed token with the gateway's key pair (the C# gateway mirrors
/// this). [keyPairs] may hold the current and the previous key: the key id
/// in the blob selects one. Throws [PushSealException]; checks the key id,
/// AEAD, the exact padded size for the platform, `v`, known `p` and `env`,
/// a non-empty token and app, and that `pad` is only ASCII `0`.
Future<PushSealedToken> openPushToken({
  required List<SimpleKeyPair> keyPairs,
  required String sealed,
}) async {
  if (sealed.length > maxSealedPushTokenLength) {
    throw const PushSealException('bad_format');
  }
  late final Uint8List bytes;
  try {
    bytes = decodeBase64UrlLenient(sealed);
  } on FormatException {
    throw const PushSealException('bad_format');
  }
  const header = _keyIdLength + _x25519Length + _nonceLength;
  if (bytes.length != header + pushSealTokenPadded + _tagLength &&
      bytes.length != header + pushSealWebPushPadded + _tagLength) {
    throw const PushSealException('bad_format');
  }
  final keyId = bytes.sublist(0, _keyIdLength);
  final ephPublic = bytes.sublist(_keyIdLength, _keyIdLength + _x25519Length);
  final nonce = bytes.sublist(_keyIdLength + _x25519Length, header);
  SimpleKeyPair? pair;
  List<int>? gwPublic;
  for (final candidate in keyPairs) {
    final pub = (await candidate.extractPublicKey()).bytes;
    if (_equal(_keyIdBytes(pub), keyId)) {
      pair = candidate;
      gwPublic = pub;
      break;
    }
  }
  if (pair == null || gwPublic == null) {
    throw const PushSealException('unknown_key');
  }
  final x25519 = X25519();
  final shared = await (await x25519.sharedSecretKey(
    keyPair: pair,
    remotePublicKey: SimplePublicKey(ephPublic, type: KeyPairType.x25519),
  )).extractBytes();
  final key = await _sealKey(
    shared: shared,
    ephemeralPublic: ephPublic,
    gatewayPublic: gwPublic,
  );
  late final List<int> plaintext;
  try {
    plaintext = await _aes.decrypt(
      SecretBox(
        bytes.sublist(header, bytes.length - _tagLength),
        nonce: nonce,
        mac: Mac(bytes.sublist(bytes.length - _tagLength)),
      ),
      secretKey: key,
    );
  } on SecretBoxAuthenticationError {
    throw const PushSealException('decrypt');
  }
  Object? json;
  try {
    json = jsonDecode(utf8.decode(plaintext));
  } on FormatException {
    throw const PushSealException('bad_plaintext');
  }
  if (json is! Map || json['v'] != 1) {
    throw const PushSealException('bad_plaintext');
  }
  final platform = PushSealPlatform.fromWire(json['p']);
  final env = PushSealEnvironment.fromWire(json['env']);
  final token = json['t'];
  final app = json['app'];
  final pad = json['pad'];
  if (platform == null ||
      env == null ||
      token is! String ||
      token.isEmpty ||
      app is! String ||
      app.isEmpty ||
      pad is! String) {
    throw const PushSealException('bad_plaintext');
  }
  if (plaintext.length != platform.paddedSize ||
      pad.codeUnits.any((c) => c != 0x30)) {
    throw const PushSealException('bad_padding');
  }
  return PushSealedToken(
    platform: platform,
    token: token,
    environment: env,
    app: app,
  );
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// The decrypted push data: what the device needs to route a notification.
class PushData {
  const PushData({
    required this.type,
    required this.conversationId,
    this.callId,
  });

  /// `message`, `group_message`, `incoming_call`, `channel_post` (and the
  /// ring kinds); a value this client does not know is still returned.
  final String type;
  final String conversationId;

  /// The random one-time id of a call, for call pushes.
  final String? callId;

  Map<String, dynamic> toJson() => {
    'type': type,
    'conversationId': conversationId,
    if (callId != null) 'callId': callId,
    'v': 1,
  };

  @override
  bool operator ==(Object other) =>
      other is PushData &&
      other.type == type &&
      other.conversationId == conversationId &&
      other.callId == callId;

  @override
  int get hashCode => Object.hash(type, conversationId, callId);
}

final _pushType = RegExp(r'^[a-z_]{1,32}$');

bool _validDataId(Object? value) =>
    value is String && value.isNotEmpty && value.length <= 64;

/// AES-256-GCM of the push data under the device's push key, with the
/// associated data `"CallType-PushData-v1"`:
/// `d = base64url(nonce(12) || ciphertext || tag(16))`, at most 1024
/// characters.
class PushDataCipher {
  PushDataCipher(List<int> pushKey) : _key = Uint8List.fromList(pushKey) {
    if (pushKey.length != pushKeyLength) {
      throw const PushSealException('bad_key');
    }
  }

  final Uint8List _key;

  /// [nonceForVectors] is ONLY for the deterministic test vectors.
  Future<String> encrypt(PushData data, {List<int>? nonceForVectors}) async {
    if (!_pushType.hasMatch(data.type) ||
        !_validDataId(data.conversationId) ||
        (data.callId != null && !_validDataId(data.callId))) {
      throw const PushSealException('bad_plaintext');
    }
    final nonce = nonceForVectors ?? _aes.newNonce();
    if (nonce.length != _nonceLength) {
      throw const PushSealException('bad_format');
    }
    final box = await _aes.encrypt(
      utf8.encode(jsonEncode(data.toJson())),
      secretKey: SecretKey(_key),
      nonce: nonce,
      aad: utf8.encode(_dataAad),
    );
    final d = base64UrlNoPad([
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
    if (d.length > maxPushDataLength) throw const PushSealException('too_long');
    return d;
  }

  /// Null when [d] does not decrypt or is not valid push data (the app then
  /// still shows the notification; a tap opens the chat list). Never throws.
  Future<PushData?> decrypt(String d) async {
    if (d.length > maxPushDataLength) return null;
    try {
      final bytes = decodeBase64UrlLenient(d);
      if (bytes.length < _nonceLength + _tagLength) return null;
      final plaintext = await _aes.decrypt(
        SecretBox(
          bytes.sublist(_nonceLength, bytes.length - _tagLength),
          nonce: bytes.sublist(0, _nonceLength),
          mac: Mac(bytes.sublist(bytes.length - _tagLength)),
        ),
        secretKey: SecretKey(_key),
        aad: utf8.encode(_dataAad),
      );
      final json = jsonDecode(utf8.decode(plaintext));
      if (json is! Map || json['v'] != 1) return null;
      final type = json['type'];
      final conversationId = json['conversationId'];
      final callId = json['callId'];
      if (type is! String || !_pushType.hasMatch(type)) return null;
      if (!_validDataId(conversationId)) return null;
      if (callId != null && !_validDataId(callId)) return null;
      return PushData(
        type: type,
        conversationId: conversationId as String,
        callId: callId as String?,
      );
    } on FormatException {
      return null;
    } on SecretBoxAuthenticationError {
      return null;
    }
  }
}

/// The per-device collapse value of a conversation: lower-case hex of the
/// first 16 bytes of HMAC-SHA256(pushKey, "collapse|" || conversationId).
/// Stable per device and conversation (notifications of one chat replace
/// each other) and different on every device (nobody can link two devices
/// of one conversation by it).
String pushCollapse(List<int> pushKey, String conversationId) {
  if (pushKey.length != pushKeyLength) throw const PushSealException('bad_key');
  final mac = hash.Hmac(
    hash.sha256,
    pushKey,
  ).convert(utf8.encode('$_collapsePrefix$conversationId')).bytes;
  return _hex(mac.sublist(0, 16));
}
