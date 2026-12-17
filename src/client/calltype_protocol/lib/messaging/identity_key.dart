/// Identity signing key for an own device (`type: identity-key`): a control
/// message that copies the IDENTITY signing key (the primary's Ed25519 key)
/// to another device of the same identity, so that device can sign what the
/// identity signs: bot delegations (docs/superpowers/specs/
/// 2026-12-17-any-device-management.md C2, arch-delegation.md 2.6).
///
/// Sent only through the hub's checked own-device relay
/// (`SendReliableOwnDeviceMessageSilent`) and only to devices that published
/// `idkey1`; never by fan-out, never exported, never forwarded.
///
/// WHY decode is strict and returns null: the body carries a private key.
/// Anything that is not exactly the format is acknowledged and dropped.
/// Decoding never makes the key usable: the receiver stores it only when the
/// public key derived from [IdentityKeyPayload.seed] equals the signing key
/// it pinned for its primary at linking, so neither a server nor a wrong
/// sender can plant a different key.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'space_state.dart' show isCanonicalSpaceId;

/// Payload `type` carrying the identity signing key.
const identityKeyType = 'identity-key';

/// Longest accepted `body` in UTF-8 bytes (a valid body is about 120).
const maxIdentityKeyBodyBytes = 512;

class IdentityKeyPayload {
  IdentityKeyPayload({required this.identityId, required List<int> seed})
    : seed = Uint8List.fromList(seed);

  /// The identity (primary device id, canonical lower-case UUID) the key
  /// belongs to. The receiver drops a message for another identity.
  final String identityId;

  /// The 32-byte Ed25519 seed of the identity signing key.
  final Uint8List seed;

  /// Throws [ArgumentError] on what a receiver would drop.
  String encode() {
    if (!isCanonicalSpaceId(identityId)) {
      throw ArgumentError.value(identityId, 'identityId');
    }
    if (seed.length != 32) throw ArgumentError.value(seed.length, 'seed');
    return jsonEncode({
      'v': 1,
      'identityId': identityId,
      'seed': base64Encode(seed),
    });
  }

  /// Null for anything that is not a valid body (never throws).
  static IdentityKeyPayload? decode(Object? body) {
    if (body is! String ||
        body.length > maxIdentityKeyBodyBytes ||
        utf8.encode(body).length > maxIdentityKeyBodyBytes) {
      return null;
    }
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (json is! Map || json['v'] != 1) return null;
    final identityId = json['identityId'];
    final seed = json['seed'];
    if (!isCanonicalSpaceId(identityId) || seed is! String) return null;
    final Uint8List bytes;
    try {
      bytes = base64Decode(seed);
    } on FormatException {
      return null;
    }
    if (bytes.length != 32) return null;
    return IdentityKeyPayload(identityId: identityId as String, seed: bytes);
  }
}
