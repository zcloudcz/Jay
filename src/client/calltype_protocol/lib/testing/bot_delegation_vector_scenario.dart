// Deterministic bot delegation test vectors (docs/protocol/vectors.md,
// bot_delegation_v1.json; layout in docs/protocol/crypto.md "Bot
// delegation").
//
// TEST SUPPORT, not protocol code. The owner key comes from a fixed seed and
// Ed25519 is deterministic (RFC 8032), so the file is reproducible byte for
// byte: tool/generate_vectors.dart writes it and
// test/vectors/bot_delegation_vectors_test.dart requires the code to
// reproduce it, to verify the list and to reject every rejection case with
// its reason.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';

import '../crypto/bot_delegation.dart';
import '../messaging/bot_delegation.dart';

/// Relative to the calltype_protocol package root.
const botDelegationVectorFile = 'test/vectors/bot_delegation_v1.json';

const botDelegationVectorIds = (
  bot: '77f00000-0000-4000-8000-000000000001',
  botDevice: '77f00000-0000-4000-8000-000000000002',
  owner: '8a1d0000-0000-4000-8000-000000000003',
  grantee: 'c3d40000-0000-4000-8000-000000000004',
  space: '6d0c0000-0000-4000-8000-000000000005',
  channel: '91aa0000-0000-4000-8000-000000000006',
  request: '0e0e0000-0000-4000-8000-000000000007',
);

/// The `nowMs` every vector is verified at.
const botDelegationVectorNow = 1765270805000;

List<int> _seed(String label) =>
    sha256.convert(utf8.encode('jay-vector-v1|bot-delegation|$label')).bytes;

/// The signing key pair of the vector owner.
Future<SimpleKeyPair> botDelegationVectorOwner() =>
    Ed25519().newKeyPairFromSeed(_seed('owner|signing'));

BotDelegationList botDelegationVectorList() {
  final ids = botDelegationVectorIds;
  return BotDelegationList(
    botId: ids.bot,
    ownerId: ids.owner,
    version: 4,
    issuedAt: 1765270800000,
    policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
    grants: [
      BotGrant(
        kind: GranteeKind.identity,
        granteeId: ids.grantee,
        scopes: {BotScope.model, BotScope.chat, BotScope.steer},
        models: const ['sonnet'],
        inConversations: [ids.channel],
        expiresAt: 1767862800000,
        label: 'Jana Nováková',
      ),
      BotGrant(
        kind: GranteeKind.space,
        granteeId: ids.space,
        scopes: {BotScope.chat},
        direct: true,
      ),
    ],
  );
}

String _id(int prefix, int i) =>
    '${prefix.toRadixString(16).padLeft(8, '0')}-0000-4000-8000-'
    '${i.toRadixString(16).padLeft(12, '0')}';

Future<Map<String, dynamic>> _signRaw(
  SimpleKeyPair owner,
  String payloadText,
) async {
  final bytes = utf8.encode(payloadText);
  final sig = await Ed25519().sign([
    ...utf8.encode('CallType-BotDelegation-v1'),
    0,
    ...bytes,
  ], keyPair: owner);
  return {'payload': base64Encode(bytes), 'signature': base64Encode(sig.bytes)};
}

Future<Map<String, dynamic>> buildBotDelegationVectors() async {
  final ids = botDelegationVectorIds;
  final owner = await botDelegationVectorOwner();
  final ownerPub = (await owner.extractPublicKey()).bytes;
  final list = botDelegationVectorList();
  final signed = await signBotDelegation(list, owner);
  final payloadText = utf8.decode(base64Decode(signed.payload));

  // Rejections are signed with the real owner key, so each one fails for
  // its stated reason and not for the signature.
  final spaced = payloadText.replaceFirst('"v":1,', '"v": 1,');
  final tooMany = BotDelegationList(
    botId: ids.bot,
    ownerId: ids.owner,
    version: 5,
    issuedAt: 1765270800000,
    policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
    grants: [
      for (var i = 0; i <= maxIdentityGrantees; i++)
        BotGrant(
          kind: GranteeKind.identity,
          granteeId: _id(0xc3d40000, i + 1),
          scopes: {BotScope.chat},
        ),
    ],
  ).toJson();
  final unverifiedAgent = BotDelegationList(
    botId: ids.bot,
    ownerId: ids.owner,
    version: 5,
    issuedAt: 1765270800000,
    policy: const BotDelegationPolicy(groupMembers: true, publicDm: false),
    grants: [
      BotGrant(
        kind: GranteeKind.identity,
        granteeId: ids.grantee,
        scopes: {BotScope.chat, BotScope.agent},
      ),
    ],
  ).toJson();
  final rejections = [
    {
      'name': 'whitespace',
      'list': await _signRaw(owner, spaced),
      'rootVerified': true,
      'reason': BotDelegationReason.notCanonical,
      'detail': null,
    },
    {
      'name': 'fifty identity grantees',
      'list': await _signRaw(owner, jsonEncode(tooMany)),
      'rootVerified': true,
      'reason': BotDelegationReason.invalidGrant,
      'detail': BotDelegationDetail.limit,
    },
    {
      'name': 'agent for a third party while the root is unverified',
      'list': await _signRaw(owner, jsonEncode(unverifiedAgent)),
      'rootVerified': false,
      'reason': BotDelegationReason.invalidGrant,
      'detail': BotDelegationDetail.rootUnverified,
    },
  ];

  final state = BotDelegationState(
    deviceId: ids.botDevice,
    status: BotDelegationStatus.applied,
    mode: BotDelegationMode.signed,
    version: list.version,
    payloadHash: botDelegationPayloadHash(signed),
    appliedAt: botDelegationVectorNow,
    relay: BotRelayState.published,
    root: BotRootOwner(
      ownerId: ids.owner,
      keyFp: ownerKeyFingerprint(ownerPub),
      verified: true,
    ),
    list: signed,
    legacy: const BotLegacyConfig(
      staticHandles: ['CT-AB12-CD34'],
      groupMembers: true,
      publicDm: false,
    ),
    isolation: const BotIsolationStatus(
      mode: BotIsolationMode.verified,
      backend: 'bwrap',
      checkedAt: 1765270000000,
    ),
    botTime: botDelegationVectorNow,
  );

  return {
    'description':
        'CallType bot delegation v1 test vectors. Generated by '
        'tool/generate_vectors.dart (calltype_protocol). See '
        'docs/protocol/crypto.md (section Bot delegation).',
    'version': 1,
    'ids': {
      'bot': ids.bot,
      'botDevice': ids.botDevice,
      'owner': ids.owner,
      'grantee': ids.grantee,
      'space': ids.space,
      'channel': ids.channel,
      'request': ids.request,
    },
    'nowMs': botDelegationVectorNow,
    'owner': {
      'signingSeed': base64Encode(_seed('owner|signing')),
      'signingKey': base64Encode(ownerPub),
      'keyFp': ownerKeyFingerprint(ownerPub),
    },
    'list': {
      'payloadText': payloadText,
      'payload': signed.payload,
      'signature': signed.signature,
      'payloadHash': botDelegationPayloadHash(signed),
    },
    'rejections': rejections,
    'messages': {
      botDelegationType: BotDelegationMessage(signed).encode(),
      botDelegationRequestType: BotDelegationRequest(ids.request).encode(),
      botDelegationStateType: state.encode(),
    },
  };
}

Map<String, dynamic> loadBotDelegationVectors([
  String path = botDelegationVectorFile,
]) => jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
