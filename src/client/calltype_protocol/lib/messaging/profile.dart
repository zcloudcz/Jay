import 'dart:convert';
import 'dart:typed_data';

import '../crypto/profile_crypto.dart';

const profileType = 'profile';
const profileSyncType = 'profile-sync';
const capabilityProfile = 'profile1';

/// One authenticated sender identity's current profile grant. A removal
/// keeps its version but carries neither a key nor an object descriptor.
class ProfileGrant {
  const ProfileGrant({
    required this.version,
    this.key,
    this.avatarId,
    this.size,
    this.digest,
  });

  final int version;
  final Uint8List? key;
  final String? avatarId;
  final int? size;

  /// SHA-256 of the encrypted object, so downloads must match this grant.
  final Uint8List? digest;
  bool get removed => avatarId == null;

  bool get isValid =>
      version > 0 &&
      version <= 9007199254740991 &&
      (removed
          ? key == null && size == null && digest == null
          : ProfileCipher.validId(avatarId!) &&
                key?.length == 32 &&
                size != null &&
                size! >= 30 &&
                size! <= ProfileCipher.maxCipherBytes &&
                digest?.length == 32);

  Map<String, Object?> toJson() {
    if (!isValid) throw ArgumentError('Invalid profile grant');
    return {
      'v': 1,
      'version': version,
      if (!removed) 'key': base64Encode(key!),
      'avatar': removed
          ? null
          : {'id': avatarId, 'size': size, 'sha256': base64Encode(digest!)},
    };
  }

  String encode() => jsonEncode(toJson());

  static ProfileGrant? decode(String body) {
    if (body.length > 1024) return null;
    try {
      final value = jsonDecode(body);
      if (value is! Map ||
          value['v'] != 1 ||
          value['version'] is! int ||
          !value.containsKey('avatar')) {
        return null;
      }
      final avatar = value['avatar'];
      if (avatar == null) {
        if (value['key'] != null) return null;
        final grant = ProfileGrant(version: value['version'] as int);
        return grant.isValid ? grant : null;
      }
      if (avatar is! Map ||
          avatar['id'] is! String ||
          avatar['size'] is! int ||
          value['key'] is! String ||
          avatar['sha256'] is! String) {
        return null;
      }
      final key = value['key'] as String;
      final digest = avatar['sha256'] as String;
      if (key.length != 44 || digest.length != 44) return null;
      final grant = ProfileGrant(
        version: value['version'] as int,
        avatarId: avatar['id'] as String,
        size: avatar['size'] as int,
        key: base64Decode(key),
        digest: base64Decode(digest),
      );
      return grant.isValid ? grant : null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}
