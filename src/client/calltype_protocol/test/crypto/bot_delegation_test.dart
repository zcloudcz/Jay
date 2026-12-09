import 'dart:convert';

import 'package:calltype_protocol/crypto/bot_delegation.dart';
import 'package:calltype_protocol/testing/bot_delegation_vector_scenario.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

const botId = '77f00000-0000-4000-8000-000000000001';
const ownerId = '8a1d0000-0000-4000-8000-000000000003';
const now = 1765270805000;

String uid(int prefix, int i) =>
    '${prefix.toRadixString(16).padLeft(8, '0')}-0000-4000-8000-'
    '${i.toRadixString(16).padLeft(12, '0')}';

BotDelegationList listOf(
  List<BotGrant> grants, {
  int version = 1,
  int issuedAt = now,
  String bot = botId,
  String owner = ownerId,
}) => BotDelegationList(
  botId: bot,
  ownerId: owner,
  version: version,
  issuedAt: issuedAt,
  policy: const BotDelegationPolicy(groupMembers: true, publicDm: false),
  grants: grants,
);

BotGrant identity(String id, Set<BotScope> scopes) =>
    BotGrant(kind: GranteeKind.identity, granteeId: id, scopes: scopes);

Future<SignedBotDelegation> signText(SimpleKeyPair key, String text) async {
  final bytes = utf8.encode(text);
  final sig = await Ed25519().sign([
    ...utf8.encode('CallType-BotDelegation-v1'),
    0,
    ...bytes,
  ], keyPair: key);
  return SignedBotDelegation(
    payload: base64Encode(bytes),
    signature: base64Encode(sig.bytes),
  );
}

void main() {
  late SimpleKeyPair owner;
  late List<int> ownerPub;

  setUpAll(() async {
    owner = await botDelegationVectorOwner();
    ownerPub = (await owner.extractPublicKey()).bytes;
  });

  Future<BotDelegationList> verify(
    SignedBotDelegation signed, {
    int minVersion = 1,
    List<int>? stored,
    bool rootVerified = true,
    List<int>? key,
  }) => verifyBotDelegation(
    signed,
    ownerSigningKey: key ?? ownerPub,
    expectedBotId: botId,
    expectedOwnerId: ownerId,
    minVersion: minVersion,
    nowMs: now,
    storedPayload: stored,
    rootVerified: rootVerified,
  );

  Matcher rejects(String reason, [String? detail]) => throwsA(
    isA<BotDelegationException>()
        .having((e) => e.reason, 'reason', reason)
        .having((e) => e.detail, 'detail', detail),
  );

  test('sign and verify round trip keeps every field', () async {
    final list = botDelegationVectorList();
    final signed = await signBotDelegation(list, owner);
    final v = await verify(signed);
    expect(v.version, 4);
    expect(v.policy.groupMembers, isFalse);
    expect(v.grants, hasLength(2));
    final jana = v.grants.first;
    expect(jana.kind, GranteeKind.identity);
    expect(jana.scopes, {BotScope.chat, BotScope.steer, BotScope.model});
    expect(jana.models, ['sonnet']);
    expect(jana.inConversations, hasLength(1));
    expect(jana.expiresAt, 1767862800000);
    expect(jana.label, 'Jana Nováková');
    expect(jana.isExpired(1767862800000), isTrue);
    expect(jana.isExpired(1767862799999), isFalse);
    expect(v.grants.last.direct, isTrue);
    expect(v.canonicalBytes(), list.canonicalBytes());
    expect(parseBotDelegationPayload(signed.payload)!.version, 4);
  });

  group('canonical bytes', () {
    test('key order, optional keys omitted, scopes in enum order', () {
      final list = listOf([
        BotGrant(
          kind: GranteeKind.space,
          granteeId: uid(0x6d0c0000, 1),
          scopes: {BotScope.secrets, BotScope.chat, BotScope.agent},
        ),
      ]);
      expect(
        utf8.decode(list.canonicalBytes()),
        '{"v":1,"botId":"$botId","ownerId":"$ownerId","version":1,'
        '"issuedAt":$now,"policy":{"groupMembers":true,"publicDm":false},'
        '"grants":[{"grantee":{"kind":"space","id":"${uid(0x6d0c0000, 1)}"},'
        '"scopes":["chat","agent","secrets"]}]}',
      );
    });

    test('direct comes after in and before expiresAt and label', () {
      final grant = BotGrant(
        kind: GranteeKind.space,
        granteeId: uid(1, 1),
        scopes: {BotScope.chat},
        inConversations: [uid(2, 2)],
        direct: true,
        expiresAt: 5,
        label: 'x',
      );
      expect(grant.toJson().keys.toList(), [
        'grantee',
        'scopes',
        'in',
        'direct',
        'expiresAt',
        'label',
      ]);
    });

    test('policy is required', () async {
      final text = utf8
          .decode(listOf(const []).canonicalBytes())
          .replaceFirst('"policy":{"groupMembers":true,"publicDm":false},', '');
      expect(
        verify(await signText(owner, text)),
        rejects(BotDelegationReason.notCanonical),
      );
    });

    test('every non-canonical spelling is rejected', () async {
      final good = utf8.decode(
        listOf([
          identity(uid(3, 1), {BotScope.chat, BotScope.steer}),
        ]).canonicalBytes(),
      );
      for (final text in [
        good.replaceFirst('{"v":1', '{ "v":1'),
        good.replaceFirst(
          '"scopes":["chat","steer"]',
          '"scopes":["steer","chat"]',
        ),
        good.replaceFirst('"grants":[{', '"grants":[{"direct":false,'),
        good.replaceFirst('}]}', ',"extra":1}]}'),
        good.replaceFirst('"version":1', '"version":1.0'),
        '$good ',
      ]) {
        expect(
          verify(await signText(owner, text)),
          rejects(BotDelegationReason.notCanonical),
          reason: text,
        );
      }
    });
  });

  group('every reject reason', () {
    test(
      'bad_signature: other key, flipped byte, malformed signature',
      () async {
        final signed = await signBotDelegation(listOf(const []), owner);
        final other = await Ed25519().newKeyPairFromSeed(List.filled(32, 9));
        final otherPub = (await other.extractPublicKey()).bytes;
        expect(
          verify(signed, key: otherPub),
          rejects(BotDelegationReason.badSignature),
        );
        final bytes = base64Decode(signed.payload);
        bytes[10] ^= 1;
        expect(
          verify(
            SignedBotDelegation(
              payload: base64Encode(bytes),
              signature: signed.signature,
            ),
          ),
          rejects(BotDelegationReason.badSignature),
        );
        for (final sig in [
          '',
          'not base64!',
          base64Encode(List.filled(63, 0)),
        ]) {
          expect(
            verify(
              SignedBotDelegation(payload: signed.payload, signature: sig),
            ),
            rejects(BotDelegationReason.badSignature),
          );
        }
      },
    );

    test('wrong_bot and wrong_owner', () async {
      expect(
        verify(
          await signBotDelegation(listOf(const [], bot: uid(9, 9)), owner),
        ),
        rejects(BotDelegationReason.wrongBot),
      );
      expect(
        verify(
          await signBotDelegation(listOf(const [], owner: uid(9, 9)), owner),
        ),
        rejects(BotDelegationReason.wrongOwner),
      );
    });

    test('not_canonical: base64, size, not JSON, other v', () async {
      expect(
        verify(
          SignedBotDelegation(
            payload: '***',
            signature: base64Encode(List.filled(64, 0)),
          ),
        ),
        rejects(BotDelegationReason.notCanonical),
      );
      expect(
        verify(
          SignedBotDelegation(
            payload: base64Encode(
              List.filled(maxBotDelegationPayloadBytes + 1, 32),
            ),
            signature: base64Encode(List.filled(64, 0)),
          ),
        ),
        rejects(BotDelegationReason.notCanonical),
      );
      expect(
        verify(await signText(owner, 'not json')),
        rejects(BotDelegationReason.notCanonical),
      );
      final v2 = utf8
          .decode(listOf(const []).canonicalBytes())
          .replaceFirst('"v":1', '"v":2');
      expect(
        verify(await signText(owner, v2)),
        rejects(BotDelegationReason.notCanonical),
      );
    });

    test(
      'stale_version (AC-C9): lower, equal with other bytes; same bytes ok',
      () async {
        final stored = await signBotDelegation(
          listOf(const [], version: 4),
          owner,
        );
        final storedBytes = base64Decode(stored.payload);
        // Same bytes again: verifies; the caller recognises the replay.
        final replay = await verify(stored, minVersion: 4, stored: storedBytes);
        expect(replay.version, 4);
        // Lower version.
        expect(
          verify(
            await signBotDelegation(listOf(const [], version: 3), owner),
            minVersion: 4,
            stored: storedBytes,
          ),
          rejects(BotDelegationReason.staleVersion),
        );
        // Equal version, other bytes.
        expect(
          verify(
            await signBotDelegation(
              listOf([
                identity(uid(3, 1), {BotScope.chat}),
              ], version: 4),
              owner,
            ),
            minVersion: 4,
            stored: storedBytes,
          ),
          rejects(BotDelegationReason.staleVersion),
        );
        // Higher version passes.
        expect(
          (await verify(
            await signBotDelegation(listOf(const [], version: 5), owner),
            minVersion: 4,
            stored: storedBytes,
          )).version,
          5,
        );
        // After an owner reset: no stored list, the floor alone decides.
        expect(
          verify(
            await signBotDelegation(listOf(const [], version: 4), owner),
            minVersion: 5,
          ),
          rejects(BotDelegationReason.staleVersion),
        );
      },
    );

    test('clock_skew beyond 10 minutes only', () async {
      expect(
        (await verify(
          await signBotDelegation(
            listOf(const [], issuedAt: now + botDelegationMaxSkewMs),
            owner,
          ),
        )).issuedAt,
        now + botDelegationMaxSkewMs,
      );
      expect(
        verify(
          await signBotDelegation(
            listOf(const [], issuedAt: now + botDelegationMaxSkewMs + 1),
            owner,
          ),
        ),
        rejects(BotDelegationReason.clockSkew),
      );
    });

    test('invalid_grant / malformed: each shape rule', () async {
      final base = listOf(const []).toJson();
      Future<void> check(Map<String, dynamic> grant) async {
        final text = jsonEncode({
          ...base,
          'grants': [grant],
        });
        await expectLater(
          verify(await signText(owner, text)),
          rejects(
            BotDelegationReason.invalidGrant,
            BotDelegationDetail.malformed,
          ),
          reason: jsonEncode(grant),
        );
      }

      final id = uid(0xc3d40000, 1);
      Map<String, dynamic> g(Map<String, dynamic> extra) => {
        'grantee': {'kind': 'identity', 'id': id},
        'scopes': ['chat'],
        ...extra,
      };
      await check({
        'scopes': ['chat'],
      });
      await check(
        g({
          'grantee': {'kind': 'robot', 'id': id},
        }),
      );
      await check(
        g({
          'grantee': {'kind': 'identity', 'id': id.toUpperCase()},
        }),
      );
      await check(g({'scopes': []}));
      await check(
        g({
          'scopes': ['delegate'],
        }),
      );
      await check(
        g({
          'scopes': ['chat', 'chat'],
        }),
      );
      await check(
        g({
          'scopes': ['fly'],
        }),
      );
      await check(g({'models': []}));
      await check(
        g({
          'models': ['bad model'],
        }),
      );
      await check(
        g({
          'models': ['a', 'a'],
        }),
      );
      await check(
        g({
          'models': [for (var i = 0; i < 21; i++) 'm$i'],
        }),
      );
      await check(
        g({
          'in': ['x'],
        }),
      );
      await check(
        g({
          'in': [for (var i = 0; i < 21; i++) uid(4, i)],
        }),
      );
      await check(g({'direct': true}));
      await check(g({'direct': 'yes'}));
      await check(g({'expiresAt': -1}));
      await check(g({'expiresAt': 'soon'}));
      await check(g({'label': ''}));
      await check(g({'label': 'x' * 41}));
      await check(g({'label': 5}));
    });

    test('sign refuses a list that every bot would reject', () async {
      expect(
        signBotDelegation(
          listOf([
            BotGrant(
              kind: GranteeKind.identity,
              granteeId: uid(3, 1),
              scopes: {BotScope.chat},
              direct: true,
            ),
          ]),
          owner,
        ),
        rejects(
          BotDelegationReason.invalidGrant,
          BotDelegationDetail.malformed,
        ),
      );
      expect(
        signBotDelegation(listOf([identity(uid(3, 1), const {})]), owner),
        rejects(
          BotDelegationReason.invalidGrant,
          BotDelegationDetail.malformed,
        ),
      );
    });
  });

  group('grantee limits in the verifier (AC-C12)', () {
    Future<void> ok(List<BotGrant> grants) async => expect(
      (await verify(await signBotDelegation(listOf(grants), owner))).grants,
      hasLength(grants.length),
    );

    Future<void> tooMany(List<BotGrant> grants) async => expect(
      signBotDelegation(listOf(grants), owner),
      rejects(BotDelegationReason.invalidGrant, BotDelegationDetail.limit),
    );

    BotGrant space(int i) => BotGrant(
      kind: GranteeKind.space,
      granteeId: uid(0x6d0c0000, i),
      scopes: {BotScope.chat},
    );
    BotGrant groupGrant(int i, {List<String>? inIds}) => BotGrant(
      kind: GranteeKind.group,
      granteeId: uid(0x91aa0000, i),
      scopes: {BotScope.chat},
      inConversations: inIds,
    );

    test('49 identities pass, 50 fail; the owner is not counted', () async {
      final ids = [
        for (var i = 0; i < 49; i++) identity(uid(3, i), {BotScope.chat}),
      ];
      await ok(ids);
      await ok([
        ...ids,
        identity(ownerId, {BotScope.chat}),
      ]);
      // Repeating a grantee does not count twice.
      await ok([
        ...ids,
        identity(uid(3, 0), {BotScope.steer}),
      ]);
      await tooMany([
        ...ids,
        identity(uid(3, 49), {BotScope.chat}),
      ]);
    });

    test('20 spaces and 20 groups pass, 21 fail', () async {
      await ok([for (var i = 0; i < 20; i++) space(i)]);
      await tooMany([for (var i = 0; i < 21; i++) space(i)]);
      await ok([for (var i = 0; i < 20; i++) groupGrant(i)]);
      await tooMany([for (var i = 0; i < 21; i++) groupGrant(i)]);
    });

    test('group ids together with every in id are at most 40', () async {
      final inIds = [for (var i = 0; i < 20; i++) uid(0x1aaa0000, i)];
      final more = [for (var i = 20; i < 40; i++) uid(0x1aaa0000, i)];
      // 20 in ids + 20 more in ids = 40: fits.
      await ok([
        identity(uid(3, 1), {BotScope.chat}).withIn(inIds),
        identity(uid(3, 2), {BotScope.chat}).withIn(more),
      ]);
      // + one group grantee = 41.
      await tooMany([
        identity(uid(3, 1), {BotScope.chat}).withIn(inIds),
        identity(uid(3, 2), {BotScope.chat}).withIn(more),
        groupGrant(1),
      ]);
    });

    test('101 grants fail', () async {
      await tooMany([
        for (var i = 0; i < 101; i++) identity(uid(3, i % 10), {BotScope.chat}),
      ]);
    });

    test('a list at the limits fits 16 KiB', () async {
      final grants = [
        for (var i = 0; i < 49; i++)
          BotGrant(
            kind: GranteeKind.identity,
            granteeId: uid(3, i),
            scopes: {BotScope.chat, BotScope.steer},
            expiresAt: 1767862800000,
            label: 'Person $i',
          ),
        for (var i = 0; i < 20; i++) space(i),
        for (var i = 0; i < 20; i++) groupGrant(i),
      ];
      final bytes = listOf(grants).canonicalBytes();
      expect(bytes.length, lessThan(maxBotDelegationPayloadBytes));
      await ok(grants);
    });
  });

  group('root_unverified', () {
    test('privileged scopes only for the root owner', () async {
      for (final scope in BotScope.privileged) {
        final signed = await signBotDelegation(
          listOf([
            identity(uid(3, 1), {BotScope.chat, scope}),
          ]),
          owner,
        );
        expect(
          verify(signed, rootVerified: false),
          rejects(
            BotDelegationReason.invalidGrant,
            BotDelegationDetail.rootUnverified,
          ),
          reason: scope.name,
        );
        expect(await verify(signed), isA<BotDelegationList>());
      }
      final ownerOnly = await signBotDelegation(
        listOf([
          identity(ownerId, BotScope.values.toSet()),
          identity(uid(3, 1), {BotScope.chat, BotScope.steer, BotScope.model}),
        ]),
        owner,
      );
      expect(
        (await verify(ownerOnly, rootVerified: false)).grants,
        hasLength(2),
      );
    });
  });

  test('fingerprint format', () {
    final fp = ownerKeyFingerprint(List.generate(32, (i) => i));
    expect(isOwnerKeyFingerprint(fp), isTrue);
    expect(RegExp(r'^([0-9a-f]{4} ){7}[0-9a-f]{4}$').hasMatch(fp), isTrue);
    expect(fp, isNot(ownerKeyFingerprint(List.generate(32, (i) => i + 1))));
    expect(() => ownerKeyFingerprint(List.filled(31, 0)), throwsArgumentError);
    for (final bad in [
      fp.toUpperCase(),
      fp.replaceAll(' ', ''),
      '$fp ',
      fp.substring(5),
      null,
    ]) {
      expect(isOwnerKeyFingerprint(bad), isFalse, reason: '$bad');
    }
  });

  test('SignedBotDelegation.fromJson never throws', () {
    for (final c in <Object?>[
      null,
      1,
      'x',
      {},
      {'payload': 1, 'signature': 'a'},
      {'payload': '', 'signature': 'a'},
      {'payload': 'a', 'signature': 'b' * 129},
      {'payload': 'a' * 30000, 'signature': 'b'},
    ]) {
      expect(SignedBotDelegation.fromJson(c), isNull, reason: '$c');
    }
    expect(
      SignedBotDelegation.fromJson({'payload': 'a', 'signature': 'b'}),
      const SignedBotDelegation(payload: 'a', signature: 'b'),
    );
  });
}

extension on BotGrant {
  BotGrant withIn(List<String> ids) => BotGrant(
    kind: kind,
    granteeId: granteeId,
    scopes: scopes,
    inConversations: ids,
  );
}
