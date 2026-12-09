// Deterministic space crypto test vectors (docs/protocol/vectors.md,
// space_v1.json; byte layout in docs/protocol/crypto.md "Spaces").
//
// TEST SUPPORT, not protocol code (see session_vector_scenario.dart). Keys,
// seeds and nonces come from fixed labels and Ed25519 is deterministic
// (RFC 8032), so the file is reproducible byte for byte:
// tool/generate_vectors.dart writes test/vectors/space_v1.json and
// test/vectors/space_vectors_test.dart requires the code to reproduce it and
// to open everything in it.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';

import '../crypto/space_crypto.dart';
import '../messaging/canvas.dart';
import '../messaging/space_invite.dart';
import '../messaging/space_key.dart';
import '../messaging/space_state.dart';

/// Relative to the calltype_protocol package root.
const spaceVectorFile = 'test/vectors/space_v1.json';

const spaceVectorIds = (
  space: '00000000-0000-4000-8000-0000000000c0',
  openChannel: '00000000-0000-4000-8000-0000000000c1',
  privateChannel: '00000000-0000-4000-8000-0000000000c2',
  owner: '00000000-0000-4000-8000-0000000000d0',
  invite: '00000000-0000-4000-8000-0000000000e0',
);

List<int> _seed(String label) =>
    sha256.convert(utf8.encode('jay-vector-v1|space|$label')).bytes;

List<int> _nonce(String label) => _seed('nonce|$label').sublist(0, 12);

String _b64(List<int> bytes) => base64Encode(bytes);

Future<Map<String, dynamic>> buildSpaceVectors() async {
  final ids = spaceVectorIds;
  final spaceKey = _seed('space-key');
  const spaceEpoch = 2;
  final privateKey = _seed('private-key');
  const privateEpoch = 1;
  final signingSeed = _seed('owner|signing');
  final signing = await Ed25519().newKeyPairFromSeed(signingSeed);
  final signingPub = (await signing.extractPublicKey()).bytes;
  Future<List<int>?> keyOf(String id) async =>
      id == ids.owner ? signingPub : null;

  final openKey = await deriveOpenChannelKey(
    spaceKey: spaceKey,
    groupId: ids.openChannel,
  );

  final spaceProof = await commitSpaceKey(
    scopeKey: spaceKey,
    spaceId: ids.space,
    scopeId: ids.space,
    epoch: spaceEpoch,
    signingKey: signing,
  );
  final privateProof = await commitSpaceKey(
    scopeKey: privateKey,
    spaceId: ids.space,
    scopeId: ids.privateChannel,
    epoch: privateEpoch,
    signingKey: signing,
  );

  Future<Map<String, dynamic>> blob({
    required String label,
    required List<int> scopeKey,
    required SpaceBlobAad aad,
    required Map<String, dynamic> content,
    required String authorRole,
  }) async {
    final nonce = _nonce(label);
    final ciphertext = await sealSpaceBlob(
      scopeKey: scopeKey,
      aad: aad,
      content: content,
      authorDeviceId: ids.owner,
      signingKey: signing,
      nonceForVectors: nonce,
    );
    // Fails loudly if the generated blob does not open.
    final opened = await openSpaceBlob(
      scopeKey: scopeKey,
      aad: aad,
      ciphertext: ciphertext,
      signingKeyOf: keyOf,
      expectedAuthor: ids.owner,
      authorRole: authorRole,
    );
    if (opened == null) throw StateError('vector blob $label does not open');
    return {
      'aad': {
        'spaceId': aad.spaceId,
        'scopeId': aad.scopeId,
        'kind': aad.kind,
        'keyKind': aad.keyKind,
        'keyEpoch': aad.keyEpoch,
        'version': aad.version,
      },
      'aadText': utf8.decode(aad.bytes()),
      'authorRole': authorRole,
      'blobKey': _b64(
        await deriveSpaceBlobKey(scopeKey: scopeKey, kind: aad.kind),
      ),
      'canonicalContent': jsonEncode(content),
      'nonce': _b64(nonce),
      'ciphertext': _b64(ciphertext),
    };
  }

  final spaceState = SpaceState(
    name: 'Jay vývoj',
    description: 'Release work and bots',
    emoji: '\u{1F680}',
    categories: const [
      SpaceCategory(id: 'c1', name: 'Engineering'),
      SpaceCategory(id: 'c2', name: 'Boti'),
    ],
    order: [
      SpaceOrderEntry(id: ids.openChannel),
      SpaceOrderEntry(id: ids.privateChannel, category: 'c1'),
    ],
  );
  const channelState = ChannelState(
    name: 'obecné "chat"',
    description: 'Tab\there, backslash \\ and newline\nend',
  );
  final canvas = CanvasContent(
    text:
        '# Cíl\nVydat 1.1 v pátek.\n\n# Pravidla\n- Boti odpovídají ve vláknech.\n- "uvozovky" a \\ zpětné lomítko\u0001',
    editedAt: 1765270800000,
    editor: ids.owner,
    summary: 'Přidána pravidla',
  );

  final blobs = {
    'spaceState': await blob(
      label: 'space-state',
      scopeKey: spaceKey,
      aad: SpaceBlobAad(
        spaceId: ids.space,
        scopeId: ids.space,
        kind: SpaceBlobKind.state,
        keyKind: SpaceKeyKind.space,
        keyEpoch: spaceEpoch,
        version: 5,
      ),
      content: spaceState.toJson(),
      authorRole: 'owner',
    ),
    'openChannelState': await blob(
      label: 'open-channel-state',
      scopeKey: openKey,
      aad: SpaceBlobAad(
        spaceId: ids.space,
        scopeId: ids.openChannel,
        kind: SpaceBlobKind.state,
        keyKind: SpaceKeyKind.open,
        keyEpoch: spaceEpoch,
        version: 3,
      ),
      content: channelState.toJson(),
      authorRole: 'manager',
    ),
    'privateChannelCanvas': await blob(
      label: 'private-channel-canvas',
      scopeKey: privateKey,
      aad: SpaceBlobAad(
        spaceId: ids.space,
        scopeId: ids.privateChannel,
        kind: SpaceBlobKind.canvas,
        keyKind: SpaceKeyKind.private,
        keyEpoch: privateEpoch,
        version: 12,
      ),
      content: canvas.toJson(),
      authorRole: 'admin',
    ),
  };

  final secret = _seed('invite-secret');
  final link = SpaceInviteLink(inviteId: ids.invite, secret: secret);
  final authToken = await deriveInviteAuthToken(secret);
  final grantNonce = _nonce('invite-grant');
  final wrapped = await wrapInviteGrant(
    secret: secret,
    spaceId: ids.space,
    keyEpoch: spaceEpoch,
    grant: SpaceInviteGrant(
      spaceKey: Uint8List.fromList(spaceKey),
      inviterId: ids.owner,
      inviterSigningKey: Uint8List.fromList(signingPub),
    ),
    nonceForVectors: grantNonce,
  );

  final keyMessage = SpaceKeyPayload(
    spaceId: ids.space,
    keys: [
      SpaceKeyEntry(
        scopeId: ids.space,
        epoch: spaceEpoch,
        key: Uint8List.fromList(spaceKey),
        commitment: spaceProof.commitment,
      ),
      SpaceKeyEntry(
        scopeId: ids.privateChannel,
        epoch: privateEpoch,
        key: Uint8List.fromList(privateKey),
        commitment: privateProof.commitment,
      ),
    ],
  ).encode();
  final keyRequest = SpaceKeyRequestPayload(
    spaceId: ids.space,
    want: [
      SpaceKeyWant(scopeId: ids.space, epoch: spaceEpoch),
      SpaceKeyWant(scopeId: ids.privateChannel, epoch: privateEpoch),
    ],
  ).encode();

  return {
    'description':
        'CallType space crypto v1 test vectors. Generated by '
        'tool/generate_vectors.dart (calltype_protocol). See '
        'docs/protocol/crypto.md (section Spaces) for the byte layout.',
    'version': 1,
    'ids': {
      'space': ids.space,
      'openChannel': ids.openChannel,
      'privateChannel': ids.privateChannel,
      'owner': ids.owner,
      'invite': ids.invite,
    },
    'owner': {'signingSeed': _b64(signingSeed), 'signingKey': _b64(signingPub)},
    'keys': {
      'space': {
        'epoch': spaceEpoch,
        'key': _b64(spaceKey),
        'commitment': _b64(spaceProof.commitment),
        'signature': _b64(spaceProof.signature),
        'signerRole': 'owner',
      },
      'privateChannel': {
        'epoch': privateEpoch,
        'key': _b64(privateKey),
        'commitment': _b64(privateProof.commitment),
        'signature': _b64(privateProof.signature),
        'signerRole': 'manager',
      },
      'openChannel': {'derivedKey': _b64(openKey)},
    },
    'blobs': blobs,
    'invite': {
      'secret': _b64(secret),
      'link': link.toUri(),
      'appLink': link.toAppUri(),
      'authToken': _b64(authToken),
      'authTokenHash': _b64(inviteAuthTokenHash(authToken)),
      'wrapKey': _b64(await deriveInviteWrapKey(secret)),
      'keyEpoch': spaceEpoch,
      'nonce': _b64(grantNonce),
      'wrappedKey': _b64(wrapped),
    },
    'messages': {spaceKeyType: keyMessage, spaceKeyRequestType: keyRequest},
  };
}

Map<String, dynamic> loadSpaceVectors([String path = spaceVectorFile]) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
