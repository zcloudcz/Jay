import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/crypto/profile_crypto.dart';
import 'package:calltype_core/messaging/profile.dart';
import 'package:crypto/crypto.dart';

export 'package:calltype_core/crypto/profile_crypto.dart';
export 'package:calltype_core/messaging/profile.dart';

class ProfileRecord {
  const ProfileRecord(this.grant, {this.ciphertext});
  final ProfileGrant grant;
  final Uint8List? ciphertext;

  Map<String, Object?> toJson() => {
    'grant': grant.toJson(),
    if (ciphertext != null) 'ciphertext': base64Encode(ciphertext!),
  };

  static ProfileRecord? parse(Object? value) {
    if (value is! Map) return null;
    final grant = ProfileGrant.decode(jsonEncode(value['grant']));
    if (grant == null) return null;
    final raw = value['ciphertext'];
    if (raw != null && (raw is! String || raw.length > 174764)) return null;
    try {
      return ProfileRecord(
        grant,
        ciphertext: raw == null ? null : base64Decode(raw as String),
      );
    } on FormatException {
      return null;
    }
  }

  Future<bool> valid() async {
    if (!grant.isValid) return false;
    final bytes = ciphertext;
    if (bytes == null) return true;
    return !grant.removed &&
        bytes.length == grant.size &&
        base64Encode(sha256.convert(bytes).bytes) ==
            base64Encode(grant.digest!);
  }

  Future<Uint8List?> decrypt(String owner) async {
    if (grant.removed || ciphertext == null || !await valid()) return null;
    return ProfileCipher.decrypt(
      owner: owner,
      avatarId: grant.avatarId!,
      key: grant.key!,
      blob: ciphertext!,
    );
  }
}
