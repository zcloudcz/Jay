import 'dart:async';
import 'dart:convert';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/memory_protocol_store.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:test/test.dart';

/// Delegation in the bot runtime (arch-delegation.md 2, 2.1, 4, 6): the
/// decision matrix in both modes, the relay projection and its validation,
/// enrollment, and the apply / reject / replay / relay paths of
/// [BotDelegation] against a scripted server.
const botId = '77f00000-0000-4000-8000-0000000000b0';
const root = '8a1d0000-0000-4000-8000-000000000001';
const x = 'c3d40000-0000-4000-8000-000000000002';
const y = 'c3d40000-0000-4000-8000-000000000003';
const peerBot = 'c3d40000-0000-4000-8000-0000000000b9';
const staticOwner = 'c3d40000-0000-4000-8000-000000000004';
const space = '6d0c0000-0000-4000-8000-000000000001';
const openCh = '91aa0000-0000-4000-8000-000000000001';
const privCh = '91aa0000-0000-4000-8000-000000000002';
const grp = '91aa0000-0000-4000-8000-000000000009';
const otherGroup = '91aa0000-0000-4000-8000-00000000000a';

final now = DateTime.fromMillisecondsSinceEpoch(1765270800000);
final nowMs = now.millisecondsSinceEpoch;

BotGrant grant(
  GranteeKind kind,
  String id,
  Set<BotScope> scopes, {
  List<String>? models,
  List<String>? inConversations,
  bool direct = false,
  int? expiresAt,
}) => BotGrant(
  kind: kind,
  granteeId: id,
  scopes: scopes,
  models: models,
  inConversations: inConversations,
  direct: direct,
  expiresAt: expiresAt,
);

BotDelegationList listOf(
  List<BotGrant> grants, {
  int version = 1,
  bool groupMembers = false,
  bool publicDm = false,
  int? issuedAt,
}) => BotDelegationList(
  botId: botId,
  ownerId: root,
  version: version,
  issuedAt: issuedAt ?? nowMs,
  policy: BotDelegationPolicy(groupMembers: groupMembers, publicDm: publicDm),
  grants: grants,
);

DelegationPolicy signedPolicy(
  List<BotGrant> grants, {
  bool groupMembers = false,
  bool publicDm = false,
  OperatorAccess operator = const OperatorAccess(),
}) => DelegationPolicy(
  mode: BotDelegationMode.signed,
  rootOwnerId: root,
  operator: operator,
  list: listOf(grants, groupMembers: groupMembers, publicDm: publicDm),
);

class MemoryStore extends SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class FakeServer implements DelegationServer {
  final handles = <String, String>{};
  final bundles = <String, Map<String, dynamic>>{};
  final spaces = <String, DelegationSpaceView>{};
  final groups = <String, Set<String>>{};
  final published = <RelayProjection>[];

  /// Next publish outcomes: null = ok, a [RelayRefused], or another error.
  final publishOutcomes = <Object?>[];
  var bundleFetches = 0;

  @override
  Future<String?> identityOfHandle(String handle) async => handles[handle];

  @override
  Future<Map<String, dynamic>?> keyBundle(String deviceId) async {
    bundleFetches++;
    return bundles[deviceId];
  }

  @override
  Future<void> publishRelay(RelayProjection projection) async {
    if (publishOutcomes.isNotEmpty) {
      final outcome = publishOutcomes.removeAt(0);
      if (outcome != null) throw outcome;
    }
    published.add(projection);
  }

  @override
  Future<DelegationSpaceView?> space(String spaceId) async => spaces[spaceId];

  @override
  Future<bool> botInGroup(String groupId) async =>
      groups[groupId]?.contains(botId) ?? false;

  @override
  Future<Set<String>> groupMembers(String groupId) async =>
      groups[groupId] ?? const {};
}

void main() {
  group('DelegationPolicy matrix', () {
    test('legacy: root and static owners have every scope; others nothing', () {
      final p = DelegationPolicy(
        mode: BotDelegationMode.legacy,
        rootOwnerId: root,
        operator: const OperatorAccess(staticOwners: {staticOwner: 'CT-S'}),
      );
      expect(
        p.scopes(const SenderContext(senderId: root), now: now),
        BotScope.values.toSet(),
      );
      expect(
        p.scopes(
          const SenderContext(senderId: staticOwner, groupId: grp),
          now: now,
        ),
        BotScope.values.toSet(),
      );
      expect(p.scopes(const SenderContext(senderId: x), now: now), isEmpty);
      expect(p.groupOwnerIds, {root, staticOwner});
    });

    test('signed: ALLOWED_HANDLES beyond the root owner grant nothing '
        '(AC-C11)', () {
      final p = signedPolicy(
        const [],
        operator: const OperatorAccess(staticOwners: {staticOwner: 'CT-S'}),
      );
      expect(
        p.scopes(const SenderContext(senderId: staticOwner), now: now),
        isEmpty,
      );
      expect(p.isRoot(root), isTrue);
      expect(
        p.scopes(const SenderContext(senderId: root), now: now),
        BotScope.values.toSet(),
      );
      expect(p.groupOwnerIds, {root});
    });

    test('GROUP_REPLIES and PUBLIC_DM narrow only, in both modes', () {
      const member = SenderContext(
        senderId: x,
        groupId: grp,
        ownerInGroup: true,
      );
      const stranger = SenderContext(senderId: y);
      const on = OperatorAccess(groupMembers: true, publicDm: true);
      final legacy = DelegationPolicy(
        mode: BotDelegationMode.legacy,
        rootOwnerId: root,
        operator: on,
      );
      expect(legacy.scopes(member, now: now), {BotScope.chat});
      final public = legacy.evaluate(stranger, now: now);
      expect(public.scopes, {BotScope.chat});
      expect(public.publicOnly, isTrue);

      // Signed with both switches on: kept.
      final kept = signedPolicy(
        const [],
        groupMembers: true,
        publicDm: true,
        operator: on,
      );
      expect(kept.scopes(member, now: now), {BotScope.chat});
      expect(kept.evaluate(stranger, now: now).publicOnly, isTrue);
      // Switched off in the list: gone without a restart (AC-C11).
      final off = signedPolicy(const [], operator: on);
      expect(off.scopes(member, now: now), isEmpty);
      expect(off.scopes(stranger, now: now), isEmpty);
      // `true` in the list with the operator setting off changes nothing.
      final narrowOnly = signedPolicy(
        const [],
        groupMembers: true,
        publicDm: true,
      );
      expect(narrowOnly.scopes(member, now: now), isEmpty);
      expect(narrowOnly.scopes(stranger, now: now), isEmpty);
      // Bots never get chat from GROUP_REPLIES.
      expect(
        kept.scopes(
          const SenderContext(
            senderId: peerBot,
            groupId: grp,
            ownerInGroup: true,
            senderIsBot: true,
          ),
          now: now,
        ),
        isEmpty,
      );
    });

    test('identity grant without `in`: 1:1 and every shared group; with '
        '`in`: only the listed groups', () {
      final open = signedPolicy([
        grant(GranteeKind.identity, x, {BotScope.chat, BotScope.steer}),
      ]);
      expect(open.scopes(const SenderContext(senderId: x), now: now), {
        BotScope.chat,
        BotScope.steer,
      });
      expect(
        open.allows(
          const SenderContext(senderId: x, groupId: grp),
          BotScope.chat,
          now: now,
        ),
        isTrue,
      );
      final narrowed = signedPolicy([
        grant(GranteeKind.identity, x, {BotScope.chat}, inConversations: [grp]),
      ]);
      expect(
        narrowed.scopes(const SenderContext(senderId: x), now: now),
        isEmpty,
      );
      expect(
        narrowed.scopes(
          const SenderContext(senderId: x, groupId: otherGroup),
          now: now,
        ),
        isEmpty,
      );
      expect(
        narrowed.scopes(
          const SenderContext(senderId: x, groupId: grp),
          now: now,
        ),
        {BotScope.chat},
      );
    });

    test('group grant: that group only, never 1:1', () {
      final p = signedPolicy([
        grant(GranteeKind.group, grp, {BotScope.chat}),
      ]);
      expect(
        p.scopes(
          const SenderContext(senderId: y, groupId: grp),
          now: now,
        ),
        {BotScope.chat},
      );
      expect(
        p.scopes(
          const SenderContext(senderId: y, groupId: otherGroup),
          now: now,
        ),
        isEmpty,
      );
      expect(p.scopes(const SenderContext(senderId: y), now: now), isEmpty);
    });

    test('space grant: open channels of the space for its members; not '
        'private channels, not 1:1 unless direct (AC-C8)', () {
      final p = signedPolicy([
        grant(GranteeKind.space, space, {BotScope.chat}),
      ]);
      SenderContext inChannel(String ch, bool open, {bool member = true}) =>
          SenderContext(
            senderId: y,
            groupId: ch,
            spaceId: space,
            groupIsOpenChannel: open,
            senderSpaces: member ? const {space} : const {},
          );
      expect(p.scopes(inChannel(openCh, true), now: now), {BotScope.chat});
      expect(p.scopes(inChannel(privCh, false), now: now), isEmpty);
      // A member removed from the space: nothing.
      expect(
        p.scopes(inChannel(openCh, true, member: false), now: now),
        isEmpty,
      );
      // 1:1 without direct: nothing; standalone grp: nothing.
      expect(
        p.scopes(
          const SenderContext(senderId: y, senderSpaces: {space}),
          now: now,
        ),
        isEmpty,
      );
      expect(
        p.scopes(
          const SenderContext(senderId: y, groupId: grp, senderSpaces: {space}),
          now: now,
        ),
        isEmpty,
      );
      final direct = signedPolicy([
        grant(GranteeKind.space, space, {BotScope.chat}, direct: true),
      ]);
      expect(
        direct.scopes(
          const SenderContext(senderId: y, senderSpaces: {space}),
          now: now,
        ),
        {BotScope.chat},
      );
      final listed = signedPolicy([
        grant(
          GranteeKind.space,
          space,
          {BotScope.chat},
          inConversations: [privCh],
        ),
      ]);
      expect(listed.scopes(inChannel(privCh, false), now: now), {
        BotScope.chat,
      });
      expect(listed.scopes(inChannel(openCh, true), now: now), isEmpty);
    });

    test('expired grants decide nothing; overlapping grants are a union', () {
      final p = signedPolicy([
        grant(GranteeKind.identity, x, {BotScope.chat}),
        grant(GranteeKind.identity, x, {
          BotScope.approve,
        }, expiresAt: nowMs - 1),
        grant(GranteeKind.group, grp, {BotScope.model}, models: ['opus']),
        grant(
          GranteeKind.identity,
          x,
          {BotScope.model},
          models: ['sonnet'],
          inConversations: [grp],
        ),
      ]);
      final inGroup = const SenderContext(senderId: x, groupId: grp);
      expect(p.scopes(inGroup, now: now), {BotScope.chat, BotScope.model});
      expect(p.modelsFor(inGroup, now: now), ['opus', 'sonnet']);
      expect(p.modelsFor(const SenderContext(senderId: x), now: now), isEmpty);
      expect(
        p.modelsFor(const SenderContext(senderId: root), now: now),
        isNull,
      );
      // AC-C3: chat alone allows no action, approval, steering or model.
      final chatOnly = p.scopes(const SenderContext(senderId: x), now: now);
      for (final s in [
        BotScope.actions,
        BotScope.approve,
        BotScope.steer,
        BotScope.model,
      ]) {
        expect(chatOnly.contains(s), isFalse, reason: s.name);
      }
    });

    test('bots get at most chat, and only from an identity grant', () {
      final p = signedPolicy([
        grant(GranteeKind.identity, peerBot, {BotScope.chat, BotScope.approve}),
        grant(GranteeKind.group, grp, {BotScope.chat}),
      ]);
      expect(
        p.scopes(
          const SenderContext(
            senderId: peerBot,
            groupId: grp,
            senderIsBot: true,
          ),
          now: now,
        ),
        {BotScope.chat},
      );
      expect(
        p.scopes(
          const SenderContext(senderId: y, groupId: grp, senderIsBot: true),
          now: now,
        ),
        isEmpty,
      );
    });
  });

  group('relay projection', () {
    test('derive: owners, spaces, direct spaces, groups; expired left out', () {
      final p = deriveRelayProjection(
        rootOwnerId: root,
        list: listOf([
          grant(GranteeKind.identity, x, {BotScope.chat}),
          grant(GranteeKind.identity, y, {BotScope.chat}, expiresAt: nowMs),
          grant(GranteeKind.space, space, {BotScope.chat}, direct: true),
          grant(
            GranteeKind.space,
            '6d0c0000-0000-4000-8000-000000000002',
            {BotScope.chat},
            inConversations: [privCh],
          ),
          grant(GranteeKind.group, grp, {BotScope.chat}),
        ]),
        operatorPublicDm: false,
        nowMs: nowMs,
      );
      expect(p.mode, 'owners');
      expect(p.ownerIds, [root, x]..sort());
      expect(p.spaceIds, [space]);
      expect(p.directSpaceIds, [space]);
      expect(p.groupIds, [privCh, grp]..sort());
    });

    test('open only with PUBLIC_DM=on AND policy.publicDm', () {
      RelayProjection p({required bool op, required bool list}) =>
          deriveRelayProjection(
            rootOwnerId: root,
            list: listOf(const [], publicDm: list),
            operatorPublicDm: op,
            nowMs: nowMs,
          );
      expect(p(op: true, list: true).mode, 'open');
      expect(p(op: true, list: false).mode, 'owners');
      expect(p(op: false, list: true).mode, 'owners');
    });

    test('validate: not_a_member, bad_in, overflow (AC-C12)', () {
      final memberships = BotMemberships(
        spaces: {
          space: const DelegationSpaceView(
            members: {botId, y},
            channels: {openCh: true, privCh: false},
          ),
        },
        groups: {openCh, privCh, grp},
      );
      BotDelegationException? check(List<BotGrant> grants) {
        final list = listOf(grants);
        return validateDelegation(
          list,
          deriveRelayProjection(
            rootOwnerId: root,
            list: list,
            operatorPublicDm: false,
            nowMs: nowMs,
          ),
          memberships,
        );
      }

      expect(
        check([
          grant(GranteeKind.space, space, {BotScope.chat}),
        ]),
        isNull,
      );
      expect(
        check([
          grant(GranteeKind.space, '6d0c0000-0000-4000-8000-000000000009', {
            BotScope.chat,
          }),
        ])?.detail,
        BotDelegationDetail.notAMember,
      );
      expect(
        check([
          grant(GranteeKind.group, otherGroup, {BotScope.chat}),
        ])?.detail,
        BotDelegationDetail.notAMember,
      );
      expect(
        check([
          grant(
            GranteeKind.space,
            space,
            {BotScope.chat},
            inConversations: [grp],
          ),
        ])?.detail,
        BotDelegationDetail.badIn,
      );
      expect(
        check([
          grant(
            GranteeKind.identity,
            x,
            {BotScope.chat},
            inConversations: [otherGroup],
          ),
        ])?.detail,
        BotDelegationDetail.badIn,
      );
      final many = [
        for (var i = 0; i < 50; i++)
          grant(
            GranteeKind.identity,
            'c3d40000-0000-4000-8000-${(1000 + i).toString().padLeft(12, '0')}',
            {BotScope.chat},
          ),
      ];
      final overflow = check(many);
      expect(overflow?.reason, BotDelegationReason.invalidGrant);
      expect(overflow?.detail, BotDelegationDetail.limit);
    });
  });

  group('BotDelegation', () {
    late MemoryStore store;
    late FakeServer server;
    late MemoryProtocolStore identities;
    late KeyManager ownerKeys;
    late String fp;
    late DateTime clock;
    late List<String> logs;

    BotDelegation controller({List<Duration>? retry}) => BotDelegation(
      store: store,
      botId: botId,
      server: server,
      identities: identities,
      log: logs.add,
      now: () => clock,
      relayRetryDelays: retry ?? const [Duration(milliseconds: 20)],
    );

    Future<String> signed(BotDelegationList list, {KeyManager? by}) async {
      final s = await signBotDelegation(
        list,
        await (by ?? ownerKeys).getSigningKeyPair(),
      );
      return BotDelegationMessage(s).encode();
    }

    setUp(() async {
      store = MemoryStore();
      server = FakeServer();
      identities = MemoryProtocolStore();
      ownerKeys = KeyManager(secureStorage: MemoryStore());
      server.handles['CT-ROOT-0001'] = root;
      server.bundles[root] = await ownerKeys.getSignedIdentityBundle();
      fp = ownerKeyFingerprint(
        (await (await ownerKeys.getSigningKeyPair()).extractPublicKey()).bytes,
      );
      clock = now;
      logs = [];
    });

    test('verified enrollment pins the key; trusted first contact', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp.toUpperCase());
      expect(d.root?.verified, isTrue);
      expect(d.root?.keyFp, fp);
      expect(await d.trusts(root), isTrue);
      expect(await d.trusts(x), isFalse);
      final state = d.state(
        status: BotDelegationStatus.current,
        requestId: 'r',
      );
      expect(state?.root.ownerId, root);
      expect(state?.mode, BotDelegationMode.legacy);
      expect(state?.version, 0);
      // A second start does not fetch the bundle again.
      final again = controller();
      await again.load();
      await again.enroll(ownerHandle: 'CT-ROOT-0001');
      expect(server.bundleFetches, 1);
      expect(again.root?.verified, isTrue);
    });

    test('mismatched BOT_OWNER_KEY refuses with both fingerprints, pins '
        'nothing (AC-C14)', () async {
      final d = controller();
      const other = '0000 1111 2222 3333 4444 5555 6666 7777';
      await expectLater(
        d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: other),
        throwsA(
          isA<DelegationConfigException>()
              .having((e) => e.exitCode, 'exitCode', 78)
              .having((e) => e.message, 'message', contains(fp))
              .having((e) => e.message, 'message', contains(other)),
        ),
      );
      expect(d.root, isNull);
      expect(store.values[delegationStoreKey], isNull);
    });

    test('unverified enrollment, --owner-confirm, and the root_unverified '
        'limit (AC-C14)', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001');
      expect(d.root?.verified, isFalse);
      // A third party with `agent` is refused while unverified.
      final answer = await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.identity, x, {BotScope.agent}),
          ]),
        ),
      );
      expect(answer?.status, BotDelegationStatus.rejected);
      expect(answer?.detail, BotDelegationDetail.rootUnverified);
      expect(d.signed, isFalse);
      await expectLater(
        confirmOwnerKey(store, '0000 1111 2222 3333 4444 5555 6666 7777'),
        throwsA(isA<DelegationConfigException>()),
      );
      expect(
        await confirmOwnerKey(store, fp.replaceAll(' ', '')),
        contains('verified'),
      );
      final restarted = controller();
      await restarted.load();
      expect(restarted.root?.verified, isTrue);
    });

    test('apply: identity grant, relay published, survives a restart; the '
        'bot identity is untouched (AC-C2, AC-C6)', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
      final answer = await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.identity, x, {BotScope.chat}),
          ]),
        ),
      );
      expect(answer?.status, BotDelegationStatus.applied);
      expect(answer?.relay, BotRelayState.published);
      expect(answer?.version, 1);
      expect(answer?.list, isNotNull);
      expect(server.published.single.ownerIds, [root, x]..sort());
      expect(
        d.policy.allows(
          const SenderContext(senderId: x),
          BotScope.chat,
          now: clock,
        ),
        isTrue,
      );
      final restarted = controller();
      await restarted.load();
      expect(restarted.signed, isTrue);
      expect(restarted.list?.version, 1);
      expect(
        restarted.state(status: BotDelegationStatus.current)?.deviceId,
        botId,
      );
      // Revocation = a new version without the grant.
      final revoked = await d.applyList(
        await signed(listOf(const [], version: 2)),
      );
      expect(revoked?.status, BotDelegationStatus.applied);
      expect(
        d.policy.allows(
          const SenderContext(senderId: x),
          BotScope.chat,
          now: clock,
        ),
        isFalse,
      );
    });

    test(
      'replay of the same bytes answers applied without change; the same '
      'version with other bytes and a lower version are stale (AC-C9)',
      () async {
        final d = controller();
        await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
        final body = await signed(
          listOf([
            grant(GranteeKind.identity, x, {BotScope.chat}),
          ], version: 3),
        );
        await d.applyList(body);
        final appliedAt = d
            .state(status: BotDelegationStatus.current)
            ?.appliedAt;
        clock = clock.add(const Duration(minutes: 1));
        final replay = await d.applyList(body);
        expect(replay?.status, BotDelegationStatus.applied);
        expect(replay?.appliedAt, appliedAt);
        expect(server.published, hasLength(1));
        final other = await d.applyList(
          await signed(listOf(const [], version: 3)),
        );
        expect(other?.reason, BotDelegationReason.staleVersion);
        expect(other?.version, 3);
        final lower = await d.applyList(
          await signed(listOf(const [], version: 2)),
        );
        expect(lower?.reason, BotDelegationReason.staleVersion);
      },
    );

    test('reject reasons: bad signature, clock skew with botTime (AC-C4), '
        'not a member stores nothing (AC-C12)', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
      final stranger = KeyManager(secureStorage: MemoryStore());
      final forged = await d.applyList(
        await signed(listOf(const []), by: stranger),
      );
      expect(forged?.reason, BotDelegationReason.badSignature);
      final skew = await d.applyList(
        await signed(listOf(const [], issuedAt: nowMs + 11 * 60 * 1000)),
      );
      expect(skew?.reason, BotDelegationReason.clockSkew);
      expect(skew?.botTime, nowMs);
      final notMember = await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.group, grp, {BotScope.chat}),
          ]),
        ),
      );
      expect(notMember?.reason, BotDelegationReason.invalidGrant);
      expect(notMember?.detail, BotDelegationDetail.notAMember);
      expect(d.signed, isFalse);
      expect(server.published, isEmpty);
      // Joined later: the same list applies.
      server.groups[grp] = {botId, y};
      final ok = await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.group, grp, {BotScope.chat}),
          ]),
        ),
      );
      expect(ok?.status, BotDelegationStatus.applied);
      expect(server.published.single.groupIds, [grp]);
    });

    test('relay refused = failed with the code; transient = pending and '
        'retried; crash between store and publish republishes at start '
        '(AC-C13)', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
      server.publishOutcomes.add(const RelayRefused('unknown_owner'));
      final failed = await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.identity, x, {BotScope.chat}),
          ]),
        ),
      );
      expect(failed?.relay, BotRelayState.failed);
      expect(failed?.relayError, 'unknown_owner');
      // The grant is in force although the relay failed.
      expect(
        d.policy.allows(
          const SenderContext(senderId: x),
          BotScope.chat,
          now: clock,
        ),
        isTrue,
      );

      final changes = <BotDelegationState>[];
      d.onRelayChanged = changes.add;
      server.publishOutcomes.add(StateError('offline'));
      final pending = await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.identity, y, {BotScope.chat}),
          ], version: 2),
        ),
      );
      expect(pending?.relay, BotRelayState.pending);
      // The retry publishes and tells the owner.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(changes.single.relay, BotRelayState.published);
      await d.close();

      // Crash: stored with the pending marker, publish never happened.
      final crashed = controller(retry: const []);
      server.publishOutcomes.add(StateError('offline'));
      await crashed.load();
      await crashed.applyList(await signed(listOf(const [], version: 3)));
      expect(crashed.relay, BotRelayState.pending);
      final count = server.published.length;
      final restarted = controller();
      await restarted.load();
      expect(restarted.relay, BotRelayState.pending);
      await restarted.resume();
      expect(server.published.length, count + 1);
      expect(restarted.relay, BotRelayState.published);
      await restarted.close();
    });

    test(
      'expiry republishes the projection without the expired grant',
      () async {
        final d = controller();
        await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
        clock = DateTime.now();
        await d.applyList(
          await signed(
            listOf([
              grant(GranteeKind.identity, x, {
                BotScope.chat,
              }, expiresAt: clock.millisecondsSinceEpoch + 50),
            ], issuedAt: clock.millisecondsSinceEpoch),
          ),
        );
        expect(server.published.single.ownerIds, contains(x));
        clock = clock.add(const Duration(seconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(server.published.last.ownerIds, [root]);
        await d.close();
      },
    );

    test('reset clears pin and list but keeps the version floor', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
      await d.applyList(await signed(listOf(const [], version: 5)));
      final r = controller();
      await r.load();
      await r.enroll(ownerHandle: 'CT-ROOT-0001', reset: true);
      expect(r.mode, BotDelegationMode.legacy);
      expect(r.root?.verified, isFalse); // re-pinned without a key
      final stale = await r.applyList(
        await signed(listOf(const [], version: 5)),
      );
      expect(stale?.reason, BotDelegationReason.staleVersion);
      final ok = await r.applyList(await signed(listOf(const [], version: 6)));
      expect(ok?.status, BotDelegationStatus.applied);
    });

    test('state carries legacy config and isolation (AC-D13)', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
      d.operator = const OperatorAccess(
        staticOwners: {root: 'CT-ROOT-0001', x: 'CT-XXXX-0002'},
        groupMembers: true,
      );
      d.isolation = () => const BotIsolationStatus(
        mode: BotIsolationMode.verified,
        backend: 'bwrap',
        checkedAt: 1,
      );
      final body = d
          .answerRequest(
            jsonEncode({
              'v': 1,
              'requestId': '11111111-1111-4111-8111-111111111111',
            }),
          )!
          .encode();
      final decoded = BotDelegationState.decode(body)!;
      expect(decoded.requestId, '11111111-1111-4111-8111-111111111111');
      expect(decoded.legacy?.staticHandles, ['CT-ROOT-0001', 'CT-XXXX-0002']);
      expect(decoded.legacy?.groupMembers, isTrue);
      expect(decoded.isolation?.mode, BotIsolationMode.verified);
    });

    test('admits mirrors the relay projection before decryption', () async {
      final d = controller();
      await d.enroll(ownerHandle: 'CT-ROOT-0001', ownerKey: fp);
      server.spaces[space] = const DelegationSpaceView(
        members: {botId, y},
        channels: {openCh: true, privCh: false},
      );
      server.groups[openCh] = {botId, y};
      server.groups[privCh] = {botId, y};
      server.groups[grp] = {botId, x};
      await d.applyList(
        await signed(
          listOf([
            grant(GranteeKind.identity, x, {BotScope.chat}),
            grant(GranteeKind.space, space, {BotScope.chat}, direct: true),
          ]),
        ),
      );
      expect(await d.admits(x, null), isTrue);
      expect(await d.admits(y, null), isTrue); // direct space member
      expect(await d.admits(staticOwner, null), isFalse);
      expect(await d.admits(y, openCh), isTrue);
      expect(await d.admits(y, privCh), isFalse);
      expect(await d.admits(peerBot, grp), isTrue); // x is a member
    });
  });
}
