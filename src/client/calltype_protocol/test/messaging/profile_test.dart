import 'dart:convert';
import 'dart:typed_data';
import 'package:calltype_protocol/crypto/profile_crypto.dart';
import 'package:calltype_protocol/messaging/profile.dart';
import 'package:test/test.dart';

void main() {
  const owner = '00000000-0000-4000-8000-000000000001';
  const avatar = '00000000-0000-4000-8000-000000000002';
  test(
    'profile framing round trips and binds owner and immutable object id',
    () async {
      final key = await ProfileCipher.newKey();
      final jpeg = Uint8List.fromList([0xff, 0xd8, 1, 2, 0xff, 0xd9]);
      final blob = await ProfileCipher.encrypt(
        owner: owner,
        avatarId: avatar,
        key: key,
        jpeg: jpeg,
      );
      expect(blob.length, jpeg.length + 29);
      expect(blob.first, 1);
      expect(
        await ProfileCipher.decrypt(
          owner: owner,
          avatarId: avatar,
          key: key,
          blob: blob,
        ),
        jpeg,
      );
      await expectLater(
        ProfileCipher.decrypt(
          owner: avatar,
          avatarId: avatar,
          key: key,
          blob: blob,
        ),
        throwsA(anything),
      );
      await expectLater(
        ProfileCipher.decrypt(
          owner: owner,
          avatarId: owner,
          key: key,
          blob: blob,
        ),
        throwsA(anything),
      );
      final changed = Uint8List.fromList(blob)..[14] ^= 1;
      await expectLater(
        ProfileCipher.decrypt(
          owner: owner,
          avatarId: avatar,
          key: key,
          blob: changed,
        ),
        throwsA(anything),
      );
      final again = await ProfileCipher.encrypt(
        owner: owner,
        avatarId: avatar,
        key: key,
        jpeg: jpeg,
      );
      expect(
        again,
        isNot(blob),
        reason: 'Each object encryption gets a fresh nonce',
      );
    },
  );
  test(
    'cipher rejects empty, oversized and invalid identities before publishing',
    () async {
      final key = await ProfileCipher.newKey();
      for (final n in [0, ProfileCipher.maxPlainBytes + 1]) {
        await expectLater(
          ProfileCipher.encrypt(
            owner: owner,
            avatarId: avatar,
            key: key,
            jpeg: Uint8List(n),
          ),
          throwsArgumentError,
        );
      }
      await expectLater(
        ProfileCipher.encrypt(
          owner: 'not-an-identity',
          avatarId: avatar,
          key: key,
          jpeg: Uint8List(4),
        ),
        throwsArgumentError,
      );
      await expectLater(
        ProfileCipher.decrypt(
          owner: owner,
          avatarId: avatar,
          key: key,
          blob: Uint8List(29),
        ),
        throwsFormatException,
      );
    },
  );
  test('set and removed grants round trip and invalid input never throws', () {
    final grant = ProfileGrant(
      version: 12,
      key: Uint8List(32),
      avatarId: avatar,
      size: 100,
      digest: Uint8List(32),
    );
    final decoded = ProfileGrant.decode(grant.encode())!;
    expect(decoded.avatarId, avatar);
    expect(decoded.key, Uint8List(32));
    expect(
      ProfileGrant.decode(const ProfileGrant(version: 13).encode())!.removed,
      isTrue,
    );
    for (final body in [
      'bad json',
      '{}',
      '[]',
      'x' * 1025,
      jsonEncode({'v': 1, 'version': -1, 'avatar': null}),
      jsonEncode({
        'v': 1,
        'version': 1,
        'avatar': null,
        'key': base64Encode(Uint8List(32)),
      }),
      jsonEncode({...grant.toJson(), 'key': 'bad'}),
      jsonEncode({...grant.toJson(), 'version': 1.5}),
    ]) {
      expect(
        ProfileGrant.decode(body),
        isNull,
        reason: body.substring(0, body.length > 50 ? 50 : body.length),
      );
    }
    expect(() => const ProfileGrant(version: 0).encode(), throwsArgumentError);
  });
}
