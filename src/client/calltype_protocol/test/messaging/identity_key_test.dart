// `identity-key` (spec 2026-12-17-any-device-management C2): the codec and
// the second key slot of KeyManager.

import 'dart:convert';

import 'package:calltype_protocol/crypto/key_manager.dart';
import 'package:calltype_protocol/messaging/identity_key.dart';
import 'package:test/test.dart';

import '../helpers/test_device.dart';

const _id = 'a0000000-0000-4000-8000-000000000001';

void main() {
  final seed = List<int>.generate(32, (i) => i + 1);

  test('round trip keeps identity and seed', () {
    final body = IdentityKeyPayload(identityId: _id, seed: seed).encode();
    final back = IdentityKeyPayload.decode(body)!;
    expect(back.identityId, _id);
    expect(back.seed, seed);
    expect(jsonDecode(body), {
      'v': 1,
      'identityId': _id,
      'seed': base64Encode(seed),
    });
  });

  test('encode refuses what a receiver would drop', () {
    expect(
      () => IdentityKeyPayload(
        identityId: _id.toUpperCase(),
        seed: seed,
      ).encode(),
      throwsArgumentError,
    );
    expect(
      () => IdentityKeyPayload(identityId: _id, seed: seed.sublist(1)).encode(),
      throwsArgumentError,
    );
  });

  test('decode returns null and never throws on anything else', () {
    String body(Map<String, Object?> json) => jsonEncode(json);
    final good = {'v': 1, 'identityId': _id, 'seed': base64Encode(seed)};
    expect(IdentityKeyPayload.decode(body(good)), isNotNull);
    for (final bad in <Object?>[
      null,
      42,
      '',
      'not json',
      '[]',
      body({...good, 'v': 2}),
      body({...good, 'identityId': 'CT-AAAA-BBBB'}),
      body({...good, 'identityId': _id.toUpperCase()}),
      body({...good, 'seed': 'not base64 !'}),
      body({...good, 'seed': base64Encode(seed.sublist(1))}),
      body({...good, 'seed': 7}),
      body({...good, 'pad': 'x' * maxIdentityKeyBodyBytes}),
    ]) {
      expect(IdentityKeyPayload.decode(bad), isNull, reason: '$bad');
    }
  });

  test('identity-key-request: the codec is strict and never throws', () {
    const id = 'a0000000-0000-4000-8000-000000000001';
    final body = const IdentityKeyRequest(id).encode();
    expect(IdentityKeyRequest.decode(body)?.identityId, id);
    expect(
      () => const IdentityKeyRequest('PHONE').encode(),
      throwsArgumentError,
    );
    for (final bad in <Object?>[
      null,
      42,
      'not json',
      '[]',
      '{"v":2,"identityId":"$id"}',
      '{"v":1,"identityId":"${id.toUpperCase()}"}',
      '{"v":1}',
      '{"v":1,"identityId":"$id","pad":"${'x' * maxIdentityKeyBodyBytes}"}',
    ]) {
      expect(IdentityKeyRequest.decode(bad), isNull, reason: '$bad');
    }
  });

  test('KeyManager keeps the synced identity key apart from the device key '
      'and forgets it on request', () async {
    final phone = await TestDevice.create('phone');
    final web = await TestDevice.create('web');
    expect(await web.keys.getSyncedIdentitySigningKeyPair(), isNull);

    final exported = await phone.keys.exportSigningSeed();
    await web.keys.storeSyncedIdentitySigningSeed(exported);

    Future<List<int>> public(Future<dynamic> pair) async =>
        ((await (await pair).extractPublicKey()) as dynamic).bytes as List<int>;
    final phoneKey = await public(phone.keys.getSigningKeyPair());
    expect(await public(web.keys.getSyncedIdentitySigningKeyPair()), phoneKey);
    // The web's own device key is untouched: it still signs its bundle.
    expect(await public(web.keys.getSigningKeyPair()), isNot(phoneKey));
    await KeyManager.verifyIdentityBundle({
      ...await web.keys.getSignedIdentityBundle(),
    });

    expect(
      () => web.keys.storeSyncedIdentitySigningSeed(exported.sublist(1)),
      throwsArgumentError,
    );
    await web.keys.clearSyncedIdentitySigningSeed();
    expect(await web.keys.getSyncedIdentitySigningKeyPair(), isNull);
  });
}
