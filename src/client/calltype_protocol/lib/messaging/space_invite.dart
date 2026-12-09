/// Space invite links
/// (docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md 5.3).
///
/// `https://app.jaychat.app/join/<inviteId>#<secret>` (and
/// `calltype://space/<inviteId>#<secret>` in QR codes).
///
/// WHY the secret is in the URL fragment: browsers never send a fragment to
/// a server, so neither the web host nor the API ever sees it. The API gets
/// only `authToken` (derived, one way) and stores only its hash; the key
/// wrap key is derived from the same secret and never leaves the device.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../crypto/space_crypto.dart' show spaceInviteSecretLength;
import 'space_state.dart' show isCanonicalSpaceId;

export '../crypto/space_crypto.dart'
    show
        deriveInviteAuthToken,
        deriveInviteWrapKey,
        inviteAuthTokenHash,
        wrapInviteGrant,
        unwrapInviteGrant,
        SpaceInviteGrant;

/// Host of the web app that serves `/join/*`.
const spaceInviteHost = 'app.jaychat.app';

/// Older alias of the same web app; links on it are accepted, never made.
const _legacyHosts = {'jay.zcloud.cz'};

class SpaceInviteLink {
  SpaceInviteLink({required this.inviteId, required List<int> secret})
    : secret = Uint8List.fromList(secret) {
    if (!isCanonicalSpaceId(inviteId)) {
      throw ArgumentError.value(inviteId, 'inviteId', 'not a canonical UUID');
    }
    if (secret.length != spaceInviteSecretLength) {
      throw ArgumentError.value(secret.length, 'secret', 'must be 32 bytes');
    }
  }

  /// A new invite: random v4 UUID and 32 random secret bytes.
  factory SpaceInviteLink.generate([Random? random]) {
    final rng = random ?? Random.secure();
    final b = [for (var i = 0; i < 16; i++) rng.nextInt(256)];
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final hex = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    final id =
        '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
    return SpaceInviteLink(
      inviteId: id,
      secret: [for (var i = 0; i < 32; i++) rng.nextInt(256)],
    );
  }

  final String inviteId;
  final Uint8List secret;

  /// base64url of the secret, no padding.
  String get encodedSecret => base64Url.encode(secret).replaceAll('=', '');

  /// The web link (shared as text).
  String toUri() => 'https://$spaceInviteHost/join/$inviteId#$encodedSecret';

  /// The app link (QR codes).
  String toAppUri() => 'calltype://space/$inviteId#$encodedSecret';

  /// Parses a pasted or scanned link; null when it is not a space invite.
  /// Accepts both forms, surrounding whitespace and an upper-case invite id
  /// (normalized to lower case: ids have one spelling on the wire).
  static SpaceInviteLink? parse(String text) {
    final Uri uri;
    try {
      uri = Uri.parse(text.trim());
    } on FormatException {
      return null;
    }
    final String id;
    if (uri.scheme == 'https' &&
        (uri.host == spaceInviteHost || _legacyHosts.contains(uri.host)) &&
        !uri.hasPort &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments.first == 'join' &&
        !uri.hasQuery) {
      id = uri.pathSegments[1];
    } else if (uri.scheme == 'calltype' &&
        uri.host == 'space' &&
        uri.pathSegments.length == 1 &&
        !uri.hasQuery) {
      id = uri.pathSegments.first;
    } else {
      return null;
    }
    final inviteId = id.toLowerCase();
    if (!isCanonicalSpaceId(inviteId) || !uri.hasFragment) return null;
    final fragment = uri.fragment;
    // Exactly the unpadded base64url form of 32 bytes (43 characters).
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(fragment)) return null;
    final List<int> secret;
    try {
      secret = base64Url.decode('$fragment=');
    } on FormatException {
      return null;
    }
    if (secret.length != spaceInviteSecretLength) return null;
    // 43 characters carry 258 bits; the last two must be zero, or two
    // different links would name the same secret.
    final link = SpaceInviteLink(inviteId: inviteId, secret: secret);
    if (link.encodedSecret != fragment) return null;
    return link;
  }

  @override
  String toString() => 'SpaceInviteLink($inviteId)';
}
