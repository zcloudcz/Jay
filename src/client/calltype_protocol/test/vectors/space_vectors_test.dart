import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:calltype_protocol/messaging/space_invite.dart';
import 'package:calltype_protocol/messaging/space_key.dart';
import 'package:calltype_protocol/messaging/space_state.dart';
import 'package:calltype_protocol/testing/session_vector_scenario.dart'
    show encodeVectors;
import 'package:calltype_protocol/testing/space_vector_scenario.dart';
import 'package:crypto/crypto.dart' as hash;
import 'package:test/test.dart';

/// RFC 5869 HKDF-SHA256 with an empty salt and one output block, written
/// from the RFC on top of package:crypto, so the vectors are checked against
/// a second implementation and not only against themselves.
List<int> hkdf(List<int> ikm, List<int> info) {
  final prk = hash.Hmac(hash.sha256, List.filled(32, 0)).convert(ikm).bytes;
  return hash.Hmac(hash.sha256, prk).convert([...info, 1]).bytes;
}

List<int> uuidBytes(String id) {
  final hex = id.replaceAll('-', '');
  return [
    for (var i = 0; i < 32; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ];
}

void main() {
  final v = loadSpaceVectors();
  final ids = v['ids'] as Map<String, dynamic>;
  List<int> b(Object? s) => base64Decode(s as String);
  final ownerKey = b(v['owner']['signingKey']);

  test('regenerating from the code gives the committed file exactly', () async {
    expect(encodeVectors(await buildSpaceVectors()), encodeVectors(v));
  });

  test('derivations match an independent HKDF / HMAC / SHA-256', () {
    final spaceKey = b(v['keys']['space']['key']);
    expect(
      b(v['keys']['openChannel']['derivedKey']),
      hkdf(spaceKey, [
        ...utf8.encode('CallType-SpaceChannel-v1'),
        0,
        ...uuidBytes(ids['openChannel']),
      ]),
    );
    expect(
      b(v['blobs']['spaceState']['blobKey']),
      hkdf(spaceKey, [
        ...utf8.encode('CallType-SpaceBlob-v1'),
        0,
        ...utf8.encode('state'),
      ]),
    );
    expect(
      b(v['keys']['space']['commitment']),
      hash.Hmac(hash.sha256, spaceKey).convert([
        ...utf8.encode('CallType-SpaceKeyCommit-v1'),
        0,
        ...uuidBytes(ids['space']),
        ...uuidBytes(ids['space']),
        0,
        0,
        0,
        2,
      ]).bytes,
    );
    final secret = b(v['invite']['secret']);
    final auth = hkdf(secret, [
      ...utf8.encode('CallType-SpaceInvite-v1'),
      0,
      ...utf8.encode('auth'),
    ]);
    expect(b(v['invite']['authToken']), auth);
    expect(
      b(v['invite']['wrapKey']),
      hkdf(secret, [
        ...utf8.encode('CallType-SpaceInvite-v1'),
        0,
        ...utf8.encode('wrap'),
      ]),
    );
    expect(
      b(v['invite']['authTokenHash']),
      hash.sha256.convert([
        ...utf8.encode('CallType-SpaceInvite-v1'),
        0,
        ...auth,
      ]).bytes,
    );
  });

  test('both random keys verify against their signed commitments', () async {
    for (final (name, scope) in [
      ('space', ids['space'] as String),
      ('privateChannel', ids['privateChannel'] as String),
    ]) {
      final k = v['keys'][name] as Map<String, dynamic>;
      expect(
        await verifySpaceKey(
          scopeKey: b(k['key']),
          spaceId: ids['space'],
          scopeId: scope,
          epoch: k['epoch'],
          commitment: b(k['commitment']),
          signature: b(k['signature']),
          signerSigningKey: ownerKey,
          signerRole: k['signerRole'],
        ),
        isTrue,
        reason: name,
      );
    }
  });

  test('every committed blob opens with its key, slot and author', () async {
    final keys = {
      'spaceState': b(v['keys']['space']['key']),
      'openChannelState': b(v['keys']['openChannel']['derivedKey']),
      'privateChannelCanvas': b(v['keys']['privateChannel']['key']),
    };
    for (final MapEntry(:key, value: blob) in (v['blobs'] as Map).entries) {
      final a = blob['aad'] as Map<String, dynamic>;
      final aad = SpaceBlobAad(
        spaceId: a['spaceId'],
        scopeId: a['scopeId'],
        kind: a['kind'],
        keyKind: a['keyKind'],
        keyEpoch: a['keyEpoch'],
        version: a['version'],
      );
      expect(utf8.decode(aad.bytes()), blob['aadText']);
      final ciphertext = Uint8List.fromList(b(blob['ciphertext']));
      expect(ciphertext.sublist(0, 12), b(blob['nonce']));
      final opened = await openSpaceBlob(
        scopeKey: keys[key]!,
        aad: aad,
        ciphertext: ciphertext,
        signingKeyOf: (id) async => id == ids['owner'] ? ownerKey : null,
        expectedAuthor: ids['owner'],
        authorRole: blob['authorRole'],
      );
      expect(opened, isNotNull, reason: key);
      expect(jsonEncode(opened!.content), blob['canonicalContent']);
      // A blob of one slot never opens with another slot's key.
      for (final other in keys.entries.where((e) => e.key != key)) {
        expect(
          await openSpaceBlob(
            scopeKey: other.value,
            aad: aad,
            ciphertext: ciphertext,
            signingKeyOf: (_) async => ownerKey,
          ),
          isNull,
        );
      }
    }
    final space = SpaceState.fromJson(
      jsonDecode(v['blobs']['spaceState']['canonicalContent']),
    )!;
    expect(space.name, 'Jay vývoj');
    final canvas = CanvasContent.fromJson(
      jsonDecode(v['blobs']['privateChannelCanvas']['canonicalContent']),
    )!;
    expect(canvas.text, contains('\u0001'));
    expect(
      v['blobs']['openChannelState']['canonicalContent'],
      contains(r'obecné \"chat\"'),
    );
  });

  test('the invite link parses and its grant unwraps', () async {
    final link = SpaceInviteLink.parse(v['invite']['link'])!;
    expect(link.inviteId, ids['invite']);
    expect(link.secret, b(v['invite']['secret']));
    expect(SpaceInviteLink.parse(v['invite']['appLink'])!.secret, link.secret);
    final grant = await unwrapInviteGrant(
      secret: link.secret,
      spaceId: ids['space'],
      keyEpoch: v['invite']['keyEpoch'],
      wrappedKey: b(v['invite']['wrappedKey']),
    );
    expect(grant!.spaceKey, b(v['keys']['space']['key']));
    expect(grant.inviterId, ids['owner']);
    expect(grant.inviterSigningKey, ownerKey);
  });

  test('key messages decode', () {
    final keys = SpaceKeyPayload.decode(v['messages'][spaceKeyType])!;
    expect(keys.keys.map((k) => base64Encode(k.commitment)), [
      v['keys']['space']['commitment'],
      v['keys']['privateChannel']['commitment'],
    ]);
    final request = SpaceKeyRequestPayload.decode(
      v['messages'][spaceKeyRequestType],
    )!;
    expect(request.want, hasLength(2));
  });
}
