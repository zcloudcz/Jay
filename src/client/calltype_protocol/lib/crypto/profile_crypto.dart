import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Independent identity profile key and per-object nonce. Profile bytes are
/// never encrypted with a Signal ratchet key or the device storage key.
class ProfileCipher {
  static const maxPlainBytes = 96 * 1024;
  static const maxCipherBytes = 131072;
  static final _aes = AesGcm.with256bits();
  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );

  static bool validId(String id) => _uuid.hasMatch(id);

  static Future<Uint8List> newKey() async =>
      Uint8List.fromList(await (await _aes.newSecretKey()).extractBytes());

  static List<int> _aad(String owner, String avatarId) {
    if (!validId(owner) || !validId(avatarId)) {
      throw ArgumentError(
        'Expected canonical profile identity and avatar UUIDs',
      );
    }
    return utf8.encode('jay-profile-avatar-v1|$owner|$avatarId');
  }

  static Future<Uint8List> encrypt({
    required String owner,
    required String avatarId,
    required List<int> key,
    required Uint8List jpeg,
  }) async {
    if (key.length != 32 || jpeg.isEmpty || jpeg.length > maxPlainBytes) {
      throw ArgumentError('Invalid profile key or photo size');
    }
    final box = await _aes.encrypt(
      jpeg,
      secretKey: SecretKey(key),
      aad: _aad(owner, avatarId),
    );
    return Uint8List.fromList([
      1,
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
  }

  static Future<Uint8List> decrypt({
    required String owner,
    required String avatarId,
    required List<int> key,
    required Uint8List blob,
  }) async {
    if (key.length != 32 ||
        blob.length < 30 ||
        blob.length > maxCipherBytes ||
        blob[0] != 1) {
      throw const FormatException('Invalid profile blob');
    }
    final box = SecretBox(
      blob.sublist(13, blob.length - 16),
      nonce: blob.sublist(1, 13),
      mac: Mac(blob.sublist(blob.length - 16)),
    );
    final bytes = await _aes.decrypt(
      box,
      secretKey: SecretKey(key),
      aad: _aad(owner, avatarId),
    );
    if (bytes.length > maxPlainBytes) {
      throw const FormatException('Profile photo exceeds plaintext bound');
    }
    return Uint8List.fromList(bytes);
  }
}
