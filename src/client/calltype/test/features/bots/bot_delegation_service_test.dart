import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/devices/identity_key_sync.dart'
    show identityKeyCopyEnabled;
import 'package:calltype/features/backup/backup_controller.dart'
    show buildBackupData;
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/bots/bot_delegation_service.dart';
import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/network/signalr_client.dart'
    show NotIdentityDevice;
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:drift/drift.dart' show StringExpressionOperators, Value;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

/// BotDelegationService (arch-delegation.md 5, 7): request correlation,
/// first-list proposal, publish, per-device acks and the derived status,
/// verification of returned lists, the companion view and the backup
/// section. The bot side is played by building its state answers.
const botId = '77f00000-0000-4000-8000-0000000000b0';
const bot2 = '77f00000-0000-4000-8000-0000000000b1';
const ownerId = '8a1d0000-0000-4000-8000-000000000001';
const x = 'c3d40000-0000-4000-8000-000000000002';

class RecordingSender implements SpaceControlSender {
  final sent = <({String deviceId, String type, String body})>[];
  void Function(String deviceId, String type, String body)? onSend;
  bool fail = false;

  /// Devices the server says are no longer the bot's.
  final notOfIdentity = <String>{};

  /// Devices whose key bundle is gone: nothing can be encrypted for them.
  final noBundle = <String>{};

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) async {
    if (fail) throw StateError('offline');
    if (notOfIdentity.contains(deviceId)) throw const NotIdentityDevice();
    if (noBundle.contains(deviceId)) throw SpaceControlUndelivered(deviceId);
    sent.add((deviceId: deviceId, type: type, body: body));
    onSend?.call(deviceId, type, body);
  }
}

/// A directory over [device]'s database that records which identities
/// were re-read from the server.
class RefreshRecordingDirectory extends DeviceDirectory {
  RefreshRecordingDirectory(TestDevice device)
    : super(
        database: device.db,
        apiClient: NoDeviceListsApi(),
        selfDeviceId: device.id,
        selfSigningKey: () async =>
            (await device.keys.getSignedIdentityBundle())['signingKey']!,
        selfIdentityKey: device.keys.getPublicIdentityKey,
      );

  final refreshed = <String>[];

  @override
  Future<DeviceListChange?> refresh(
    String deviceId, {
    required Future<void> Function(String primaryDeviceId) ensurePinned,
  }) {
    refreshed.add(deviceId);
    return super.refresh(deviceId, ensurePinned: ensurePinned);
  }
}

void main() {
  late TestDevice owner;
  late RecordingSender sender;
  late BotDelegationService service;
  late String fp;
  var clock = DateTime.fromMillisecondsSinceEpoch(1765270800000);

  // The own device list as a refresh in this very call would return it
  // (a companion signs only after one that succeeded); a test replaces it.
  const companionId = '8a1d0000-0000-4000-8000-0000000000c1';
  Future<List<String>> Function() ownList = () async => [ownerId, companionId];
  setUp(() => ownList = () async => [ownerId, companionId]);

  // [identityKeyCopy]: C2 (the identity key on linked devices), on since
  // 1.6.0; the test of the off mode switches it off.
  BotDelegationService build(
    TestDevice device, {
    bool identityKeyCopy = identityKeyCopyEnabled,
    DeviceDirectory? directory,
    Future<void> Function(String identityId)? refreshDevices,
  }) => BotDelegationService(
    refreshDevices: refreshDevices,
    identityKeyCopy: identityKeyCopy,
    verifiedOwnDevices: () => ownList(),
    database: device.db,
    directory: () => directory ?? device.directory,
    keyManager: device.keys,
    sender: () => sender,
    resolveHandle: (h) async => switch (h) {
      'CT-ROOT-0001' => ownerId,
      'CT-XXXX-0002' => x,
      _ => null,
    },
    now: () => clock,
    requestTimeout: const Duration(milliseconds: 300),
  );

  BotRootOwner root({String? keyFp, bool verified = true}) =>
      BotRootOwner(ownerId: ownerId, keyFp: keyFp ?? fp, verified: verified);

  String stateBody({
    required String device,
    required BotDelegationStatus status,
    String? requestId,
    SignedBotDelegation? list,
    int version = 0,
    BotRelayState? relay,
    String? relayError,
    String? reason,
    String? detail,
    BotRootOwner? rootOwner,
  }) => BotDelegationState(
    deviceId: device,
    status: status,
    requestId: requestId,
    mode: list == null ? BotDelegationMode.legacy : BotDelegationMode.signed,
    version: list == null ? 0 : version,
    payloadHash: list == null ? null : botDelegationPayloadHash(list),
    appliedAt: list == null ? null : clock.millisecondsSinceEpoch,
    relay: list == null ? null : relay ?? BotRelayState.published,
    relayError: relayError,
    reason: reason,
    detail: detail,
    root: rootOwner ?? root(),
    list: list,
    legacy: const BotLegacyConfig(
      staticHandles: ['CT-ROOT-0001', 'CT-XXXX-0002', 'CT-GONE-0003'],
      groupMembers: true,
      publicDm: false,
    ),
    isolation: const BotIsolationStatus(
      mode: BotIsolationMode.unisolated,
      backend: 'none',
    ),
    botTime: clock.millisecondsSinceEpoch,
  ).encode();

  Future<void> answer(String device, String body) => service.handleState(
    body: body,
    senderDeviceId: device,
    senderIdentityId: botId,
  );

  /// load() with the bot answering `current` from [devices].
  Future<BotDelegationSnapshot> loadAnswered(List<String> devices) {
    sender.onSend = (device, type, body) {
      if (type != botDelegationRequestType || !devices.contains(device)) {
        return;
      }
      final requestId = BotDelegationRequest.decode(body)!.requestId;
      scheduleMicrotask(
        () => answer(
          device,
          stateBody(
            device: device,
            status: BotDelegationStatus.current,
            requestId: requestId,
          ),
        ),
      );
    };
    return service.load(botId);
  }

  SignedBotDelegation lastSentList() => BotDelegationMessage.decode(
    sender.sent.lastWhere((s) => s.type == botDelegationType).body,
  )!.list;

  setUp(() async {
    owner = await TestDevice.create(ownerId);
    sender = RecordingSender();
    service = build(owner);
    fp = ownerKeyFingerprint(
      (await (await owner.keys.getSigningKeyPair()).extractPublicKey()).bytes,
    );
  });

  tearDown(() async {
    await owner.db.close();
  });

  test('load: request with a fresh requestId; a stale answer is ignored; '
      'the root and the isolation mode arrive (AC-C15, AC-D13)', () async {
    sender.onSend = (device, type, body) {
      // A stale answer (another requestId) first, then nothing.
      scheduleMicrotask(
        () => answer(
          device,
          stateBody(
            device: device,
            status: BotDelegationStatus.current,
            requestId: '00000000-0000-4000-8000-000000000999',
          ),
        ),
      );
    };
    final stale = await service.load(botId);
    expect(sender.sent.single.type, botDelegationRequestType);
    expect(stale.answered, isFalse);
    expect(stale.isMine, isFalse);

    final s = await loadAnswered([botId]);
    expect(s.answered, isTrue);
    expect(s.isMine, isTrue);
    expect(s.canSign, isTrue);
    expect(s.ownFingerprint, fp);
    expect(s.mode, BotDelegationMode.legacy);
    expect(s.isolation?.mode, BotIsolationMode.unisolated);
    expect(s.status, isNull);
  });

  test('a matching id with another key is a warning, never "mine"', () async {
    sender.onSend = (device, type, body) => scheduleMicrotask(
      () => answer(
        device,
        stateBody(
          device: device,
          status: BotDelegationStatus.current,
          requestId: BotDelegationRequest.decode(body)!.requestId,
          rootOwner: root(keyFp: '0000 1111 2222 3333 4444 5555 6666 7777'),
        ),
      ),
    );
    final s = await service.load(botId);
    expect(s.isMine, isFalse);
    expect(s.keyMismatch, isTrue);
    await expectLater(
      service.publish(
        botId,
        policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
        grants: const [],
      ),
      throwsA(isA<BotDelegationRefused>()),
    );
  });

  test('first-list proposal from the legacy state', () async {
    await loadAnswered([botId]);
    final p = (await service.proposeFirstList(botId))!;
    expect(p.policy.groupMembers, isTrue);
    expect(p.policy.publicDm, isFalse);
    expect(p.grants.single.granteeId, x);
    expect(p.grants.single.scopes, {
      ...BotScope.values.where(
        (scope) => scope != BotScope.agent && scope != BotScope.secrets,
      ),
    });
    expect(p.unresolvedHandles, ['CT-GONE-0003']);
  });

  test('publish: pending, then applied; delivery pending; rejected keeps '
      'the previous list (AC-C13)', () async {
    await loadAnswered([botId]);
    var s = await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: [
        BotGrant(
          kind: GranteeKind.identity,
          granteeId: x,
          scopes: {BotScope.chat},
        ),
      ],
    );
    expect(s.status, BotDelegationProgress.pending);
    expect(s.sent?.version, 1);
    final v1 = lastSentList();
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
        relay: BotRelayState.pending,
      ),
    );
    s = await service.snapshot(botId);
    expect(s.status, BotDelegationProgress.appliedDeliveryPending);
    expect(s.relay, BotRelayState.pending);
    expect(s.inForce?.version, 1);
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
      ),
    );
    expect(
      (await service.snapshot(botId)).status,
      BotDelegationProgress.applied,
    );

    clock = clock.add(const Duration(minutes: 1));
    s = await service.revokeAll(botId);
    expect(s.sent?.version, 2);
    expect(s.sent?.grants, isEmpty);
    clock = clock.add(const Duration(seconds: 1));
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.rejected,
        list: v1,
        version: 1,
        reason: 'invalid_grant',
        detail: 'not_a_member',
      ),
    );
    s = await service.snapshot(botId);
    expect(s.status, BotDelegationProgress.rejected);
    expect(s.reason, 'invalid_grant');
    expect(s.detail, 'not_a_member');
    expect(s.inForce?.version, 1);
    expect(s.acks[botId]?.botTime, clock.millisecondsSinceEpoch);
    sender.onSend = (device, type, body) {
      if (type != botDelegationRequestType) return;
      unawaited(
        answer(
          device,
          stateBody(
            device: device,
            status: BotDelegationStatus.current,
            requestId: BotDelegationRequest.decode(body)!.requestId,
            list: v1,
            version: 1,
          ),
        ),
      );
    };
    final refreshed = await service.load(botId);
    expect(refreshed.status, BotDelegationProgress.rejected);
    expect(refreshed.detail, 'not_a_member');
  });

  test('a list published from another device meanwhile replaces an own '
      'unfinished change: the stale change is not resent and the next edit '
      'does not restore what the other device revoked', () async {
    const y = 'c3d40000-0000-4000-8000-000000000009';
    BotGrant grant(String id) => BotGrant(
      kind: GranteeKind.identity,
      granteeId: id,
      scopes: {BotScope.chat},
    );
    const policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
    // What the user's OTHER device signs (same identity key).
    Future<SignedBotDelegation> elsewhere(int version, List<BotGrant> grants) =>
        owner.keys.getSigningKeyPair().then(
          (key) => signBotDelegation(
            BotDelegationList(
              botId: botId,
              ownerId: ownerId,
              version: version,
              issuedAt: clock.millisecondsSinceEpoch,
              policy: policy,
              grants: grants,
            ),
            key,
          ),
        );

    await loadAnswered([botId]);
    await service.publish(botId, policy: policy, grants: [grant(x)]);
    final v1 = lastSentList();
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
      ),
    );
    // This device adds y; the bot is offline, the change stays pending.
    var s = await service.publish(
      botId,
      policy: policy,
      grants: [grant(x), grant(y)],
    );
    expect(s.sent?.version, 2);
    expect(s.status, BotDelegationProgress.pending);
    expect(s.draftSuperseded, isFalse);

    // Meanwhile the phone revoked x (version 3) and the bot applied it.
    final v3 = await elsewhere(3, const []);
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v3,
        version: 3,
      ),
    );
    s = await service.snapshot(botId);
    expect(s.reported?.version, 3);
    expect(s.trackedList?.grants, isEmpty);
    expect(s.status, BotDelegationProgress.applied);
    expect(s.draftSuperseded, isTrue);

    // The stale version 2 is never sent again.
    sender.sent.clear();
    await service.resend(botId);
    await service.resendPending();
    expect(sender.sent.where((m) => m.type == botDelegationType), isEmpty);

    // The next change starts from the phone's list: x stays revoked.
    s = await service.revoke(botId, grant(y));
    expect(s.sent?.version, 4);
    expect(s.sent?.grants, isEmpty);
    expect(s.draftSuperseded, isFalse);
  });

  test('review 6: a draft with a HIGHER version than the list another '
      'device published is still stale: it is resent only when the bot '
      'confirms a list the draft was built on, never blind', () async {
    const y = 'c3d40000-0000-4000-8000-000000000009';
    BotGrant grant(String id) => BotGrant(
      kind: GranteeKind.identity,
      granteeId: id,
      scopes: {BotScope.chat},
    );
    const policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
    // The bot answers every request with [held] (null = it stays silent).
    SignedBotDelegation? held;
    var online = true;
    void botAnswers() {
      sender.onSend = (device, type, body) {
        if (type != botDelegationRequestType || !online) return;
        final requestId = BotDelegationRequest.decode(body)!.requestId;
        final list = held;
        scheduleMicrotask(
          () => answer(
            device,
            stateBody(
              device: device,
              status: BotDelegationStatus.current,
              requestId: requestId,
              list: list,
              version: list == null
                  ? 0
                  : parseBotDelegationPayload(list.payload)!.version,
            ),
          ),
        );
      };
    }

    Iterable<SignedBotDelegation> lists() => sender.sent
        .where((m) => m.type == botDelegationType)
        .map((m) => BotDelegationMessage.decode(m.body)!.list);

    await loadAnswered([botId]);
    await service.publish(botId, policy: policy, grants: [grant(x)]);
    final v1 = lastSentList();
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
      ),
    );

    // Offline: two edits on top of v1, neither reaches the bot. The
    // second REPLACES the first at the same version (review 7): an
    // unconfirmed draft never raises the version.
    sender.fail = true;
    var s = await service.publish(
      botId,
      policy: policy,
      grants: [grant(x), grant(y)],
      expectedBase: (await service.snapshot(botId)).baseHash,
    );
    expect(s.sent?.version, 2);
    final v2 = (await service.snapshot(botId)).baseHash;
    s = await service.publish(
      botId,
      policy: policy,
      grants: [grant(x), grant(y)],
      expectedBase: v2,
    );
    expect(s.sent?.version, 2);
    expect(s.status, BotDelegationProgress.pending);
    sender.fail = false;
    sender.sent.clear();
    botAnswers();

    // Back online, the bot does not answer: nothing is pushed blind.
    online = false;
    await service.resendPending();
    await service.resend(botId);
    expect(lists(), isEmpty);
    online = true;

    // The bot still holds v1, the list the drafts were built on: resent.
    held = v1;
    await service.resendPending();
    expect(parseBotDelegationPayload(lists().single.payload)!.version, 2);
    sender.sent.clear();

    // Meanwhile the phone revoked x in ITS version 2, and that is what the
    // bot holds now: not an ancestor of the draft.
    final key = await owner.keys.getSigningKeyPair();
    held = await signBotDelegation(
      BotDelegationList(
        botId: botId,
        ownerId: ownerId,
        version: 2,
        issuedAt: clock.millisecondsSinceEpoch + 1,
        policy: policy,
        grants: const [],
      ),
      key,
    );
    await service.resendPending();
    await service.resend(botId);
    expect(lists(), isEmpty, reason: 'it would restore the revoked grant');
    s = await service.snapshot(botId);
    expect(s.trackedList?.version, 2);
    expect(s.trackedList?.grants, isEmpty);
    expect(s.draftSuperseded, isTrue);
    // A list prepared from the dead draft is refused.
    await expectLater(
      service.publish(
        botId,
        policy: policy,
        grants: [grant(x), grant(y)],
        expectedBase: v2,
      ),
      throwsA(isA<BotDelegationRefused>()),
    );

    // The next change starts from the phone's list and follows it.
    s = await service.revoke(botId, grant(y));
    expect(s.sent?.version, 3);
    expect(s.sent?.grants, isEmpty);
    expect(s.draftSuperseded, isFalse);
  });

  test(
    'review 7: an edit on top of an own draft the bot never confirmed '
    'does not outrank what another device published meanwhile: the bot '
    'is asked first, and a silent bot gets a list at the SAME version',
    () async {
      const y = 'c3d40000-0000-4000-8000-000000000009';
      BotGrant grant(String id) => BotGrant(
        kind: GranteeKind.identity,
        granteeId: id,
        scopes: {BotScope.chat},
      );
      const policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
      SignedBotDelegation? held;
      var online = true;
      void botAnswers() {
        sender.onSend = (device, type, body) {
          if (type != botDelegationRequestType || !online) return;
          final requestId = BotDelegationRequest.decode(body)!.requestId;
          final list = held;
          scheduleMicrotask(
            () => answer(
              device,
              stateBody(
                device: device,
                status: BotDelegationStatus.current,
                requestId: requestId,
                list: list,
                version: list == null
                    ? 0
                    : parseBotDelegationPayload(list.payload)!.version,
              ),
            ),
          );
        };
      }

      await loadAnswered([botId]);
      await service.publish(botId, policy: policy, grants: [grant(x)]);
      final v1 = lastSentList();
      await answer(
        botId,
        stateBody(
          device: botId,
          status: BotDelegationStatus.applied,
          list: v1,
          version: 1,
        ),
      );

      // The desktop's v2 (x and y) never leaves.
      sender.fail = true;
      var s = await service.publish(
        botId,
        policy: policy,
        grants: [grant(x), grant(y)],
        expectedBase: (await service.snapshot(botId)).baseHash,
      );
      expect(s.sent?.version, 2);
      sender.fail = false;
      final draftBase = (await service.snapshot(botId)).baseHash;

      // The phone revoked x in ITS v2; the desktop has not heard of it.
      final key = await owner.keys.getSigningKeyPair();
      final phoneV2 = await signBotDelegation(
        BotDelegationList(
          botId: botId,
          ownerId: ownerId,
          version: 2,
          issuedAt: clock.millisecondsSinceEpoch + 1,
          policy: policy,
          grants: const [],
        ),
        key,
      );
      botAnswers();

      // The bot is silent: the edit goes out, but at version 2 again. The
      // bot (holding the phone's v2) refuses it: not higher.
      online = false;
      s = await service.publish(
        botId,
        policy: policy,
        grants: [grant(x), grant(y)],
        expectedBase: draftBase,
      );
      expect(s.sent?.version, 2, reason: 'v3 would beat the revocation');
      final replaced = (await service.snapshot(botId)).baseHash;

      // The bot answers: the edit prepared from the draft is refused before
      // anything is signed, and the tracked list is the phone's.
      online = true;
      held = phoneV2;
      final sentBefore = sender.sent
          .where((m) => m.type == botDelegationType)
          .length;
      await expectLater(
        service.publish(
          botId,
          policy: policy,
          grants: [grant(x), grant(y)],
          expectedBase: replaced,
        ),
        throwsA(
          isA<BotDelegationRefused>().having(
            (e) => e.reason,
            'reason',
            BotDelegationRefusal.staleBase,
          ),
        ),
      );
      expect(
        sender.sent.where((m) => m.type == botDelegationType).length,
        sentBefore,
      );
      s = await service.snapshot(botId);
      expect(s.trackedList?.version, 2);
      expect(s.trackedList?.grants, isEmpty);
      expect(s.draftSuperseded, isTrue);
      // A change made from there follows the phone's list.
      s = await service.publish(
        botId,
        policy: policy,
        grants: [grant(y)],
        expectedBase: s.baseHash,
      );
      expect(s.sent?.version, 3);
      expect(s.sent?.grants.map((g) => g.granteeId), [y]);
    },
  );

  test('review 7: a pending draft from before 1.5.0 (no ancestry) is '
      'unverified: it is not tracked against a different list of the bot '
      'and never resent, whatever its version', () async {
    BotGrant grant(String id) => BotGrant(
      kind: GranteeKind.identity,
      granteeId: id,
      scopes: {BotScope.chat},
    );
    const policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
    await loadAnswered([botId]);
    await service.publish(botId, policy: policy, grants: [grant(x)]);
    final v1 = lastSentList();
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
      ),
    );
    final key = await owner.keys.getSigningKeyPair();
    Future<SignedBotDelegation> sign(int version, List<BotGrant> grants) =>
        signBotDelegation(
          BotDelegationList(
            botId: botId,
            ownerId: ownerId,
            version: version,
            issuedAt: clock.millisecondsSinceEpoch + version,
            policy: policy,
            grants: grants,
          ),
          key,
        );
    // What the old app left: a pending v3 and no `basis`.
    final rowKey = '$botDelegationKeyPrefix$botId';
    final row = await (owner.db.select(
      owner.db.backupState,
    )..where((r) => r.key.equals(rowKey))).getSingle();
    final json = jsonDecode(row.value) as Map<String, dynamic>;
    json.remove('basis');
    json['signed'] = (await sign(3, [grant(x)])).toJson();
    json['status'] = 'pending';
    await (owner.db.update(owner.db.backupState)
          ..where((r) => r.key.equals(rowKey)))
        .write(BackupStateCompanion(value: Value(jsonEncode(json))));

    // A companion's v2 revoked x; the bot holds and reports it.
    final companionV2 = await sign(2, const []);
    sender.sent.clear();
    sender.onSend = (device, type, body) {
      if (type != botDelegationRequestType) return;
      final requestId = BotDelegationRequest.decode(body)!.requestId;
      scheduleMicrotask(
        () => answer(
          device,
          stateBody(
            device: device,
            status: BotDelegationStatus.current,
            requestId: requestId,
            list: companionV2,
            version: 2,
          ),
        ),
      );
    };
    await service.resendPending();
    await service.resend(botId);
    expect(sender.sent.where((m) => m.type == botDelegationType), isEmpty);
    // Already against the list the bot was last known to hold (v1) the
    // draft does not count; the user is told.
    var s = await service.snapshot(botId);
    expect(s.trackedList?.version, 1);
    expect(s.draftSuperseded, isTrue);
    // Opening the screen brings the companion's list, and still no send.
    s = await service.load(botId);
    expect(s.trackedList?.version, 2);
    expect(s.trackedList?.grants, isEmpty);
    expect(s.draftSuperseded, isTrue);
    await service.resendPending();
    expect(sender.sent.where((m) => m.type == botDelegationType), isEmpty);
  });

  test('two devices signed the same version: the list the bot holds wins '
      'over the rejected own one', () async {
    const policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
    await loadAnswered([botId]);
    final mine = await service.publish(
      botId,
      policy: policy,
      grants: [
        BotGrant(
          kind: GranteeKind.identity,
          granteeId: x,
          scopes: {BotScope.chat},
        ),
      ],
    );
    expect(mine.sent?.version, 1);
    final theirs = await signBotDelegation(
      BotDelegationList(
        botId: botId,
        ownerId: ownerId,
        version: 1,
        issuedAt: clock.millisecondsSinceEpoch,
        policy: policy,
        grants: const [],
      ),
      await owner.keys.getSigningKeyPair(),
    );
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.rejected,
        list: theirs,
        version: 1,
        reason: 'stale_version',
      ),
    );
    var s = await service.snapshot(botId);
    expect(s.reported?.grants, isEmpty);
    expect(s.trackedList?.grants, isEmpty);
    expect(s.draftSuperseded, isTrue);
    // Review 2: the rejection of the draft names the list the device
    // HOLDS, which is the replacement: that one is applied, not pending.
    expect(s.status, BotDelegationProgress.applied);
    expect(s.devicesApplied, 1);
    // A refresh after the collision records the bot's `current` answer
    // (it used to be dropped because it differs from the obsolete draft).
    sender.onSend = (device, type, body) {
      if (type != botDelegationRequestType) return;
      final requestId = BotDelegationRequest.decode(body)!.requestId;
      scheduleMicrotask(
        () => answer(
          device,
          stateBody(
            device: device,
            status: BotDelegationStatus.current,
            requestId: requestId,
            list: theirs,
            version: 1,
          ),
        ),
      );
    };
    s = await service.load(botId);
    expect(s.acks[botId]?.status, BotDelegationStatus.current);
    expect(s.status, BotDelegationProgress.applied);
    expect(s.inForce?.grants, isEmpty);
  });

  test('publish refuses a list prepared from another base than the one '
      'tracked now (review 2): a revocation from another device that '
      'arrives before the serialized publish is not undone; revoke reads '
      'the base again', () async {
    const policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
    final grantX = BotGrant(
      kind: GranteeKind.identity,
      granteeId: x,
      scopes: {BotScope.chat},
    );
    await loadAnswered([botId]);
    await service.publish(botId, policy: policy, grants: [grantX]);
    final v1 = lastSentList();
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
      ),
    );
    // The screen prepared an edit from this snapshot (x plus a new grant).
    final shown = await service.snapshot(botId);
    expect(shown.baseHash, botDelegationPayloadHash(v1));
    final prepared = [
      ...shown.trackedList!.grants,
      BotGrant(
        kind: GranteeKind.identity,
        granteeId: ownerId.replaceFirst('8a1d', '8a1e'),
        scopes: {BotScope.chat},
      ),
    ];
    // Another device revokes x; the bot reports that list before the
    // prepared one reaches the record queue.
    final revoked = await signBotDelegation(
      BotDelegationList(
        botId: botId,
        ownerId: ownerId,
        version: 2,
        issuedAt: clock.millisecondsSinceEpoch,
        policy: policy,
        grants: const [],
      ),
      await owner.keys.getSigningKeyPair(),
    );
    final report = answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: revoked,
        version: 2,
      ),
    );
    final lists = sender.sent.where((s) => s.type == botDelegationType).length;
    // Queued right behind the report, like a tap that passed the screen's
    // own check a moment before.
    await expectLater(
      service.publish(
        botId,
        policy: policy,
        grants: prepared,
        expectedBase: shown.baseHash,
      ),
      throwsA(
        isA<BotDelegationRefused>().having(
          (e) => e.reason,
          'reason',
          BotDelegationRefusal.staleBase,
        ),
      ),
    );
    await report;
    expect(
      sender.sent.where((s) => s.type == botDelegationType).length,
      lists,
      reason: 'nothing was signed or sent',
    );
    var s = await service.snapshot(botId);
    expect(s.trackedList?.version, 2);
    expect(s.trackedList?.grants, isEmpty);
    expect(s.baseHash, botDelegationPayloadHash(revoked));
    // From the current snapshot the same call goes through.
    s = await service.publish(
      botId,
      policy: policy,
      grants: [grantX],
      expectedBase: s.baseHash,
    );
    expect(s.sent?.version, 3);
    // revoke works on whatever is tracked when it runs. The bot has not
    // confirmed v3, so the revocation replaces it at the same version.
    s = await service.revoke(botId, grantX);
    expect(s.sent?.version, 3);
    expect(s.sent?.grants, isEmpty);
  });

  test('the identity signing key arriving announces every known bot, so '
      'an open screen reloads (review 2)', () async {
    await loadAnswered([botId]);
    final seen = <String>[];
    final sub = service.changes.listen(seen.add);
    await service.signingKeyChanged();
    await pumpEventQueue();
    expect(seen, [botId]);
    await sub.cancel();
  });

  test(
    'two bot devices, one lagging: partial, never applied (AC-C16)',
    () async {
      await owner.db
          .into(owner.db.knownDeviceListMembers)
          .insert(
            KnownDeviceListMembersCompanion.insert(
              deviceId: bot2,
              primaryDeviceId: botId,
            ),
          );
      await loadAnswered([botId, bot2]);
      await service.publish(
        botId,
        policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
        grants: const [],
      );
      expect(
        sender.sent
            .where((s) => s.type == botDelegationType)
            .map((s) => s.deviceId),
        [botId, bot2],
      );
      final v1 = lastSentList();
      await answer(
        botId,
        stateBody(
          device: botId,
          status: BotDelegationStatus.applied,
          list: v1,
          version: 1,
        ),
      );
      var s = await service.snapshot(botId);
      expect(s.status, BotDelegationProgress.partial);
      expect(s.devicesApplied, 1);
      expect(s.devicesTotal, 2);
      expect(s.inForce, isNull);
      expect(s.deviceProgress, {
        botId: BotDelegationProgress.applied,
        bot2: BotDelegationProgress.pending,
      });
      await answer(
        bot2,
        stateBody(
          device: bot2,
          status: BotDelegationStatus.applied,
          list: v1,
          version: 1,
        ),
      );
      s = await service.snapshot(botId);
      expect(s.status, BotDelegationProgress.applied);
      expect(s.inForce?.version, 1);
    },
  );

  test('a lost answer is repaired by resend with the same bytes', () async {
    await loadAnswered([botId]);
    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: const [],
    );
    final first = sender.sent.last.body;
    await service.resend(botId);
    expect(sender.sent.last.body, first);
    await service.resendPending();
    expect(sender.sent.last.body, first);
  });

  test('a returned list that does not verify with the own key is never '
      'shown (AC-C10); states from other identities are ignored', () async {
    await loadAnswered([botId]);
    final other = await TestDevice.create(x);
    final forged = await signBotDelegation(
      BotDelegationList(
        botId: botId,
        ownerId: ownerId,
        version: 7,
        issuedAt: clock.millisecondsSinceEpoch,
        policy: const BotDelegationPolicy(groupMembers: true, publicDm: true),
        grants: const [],
      ),
      await other.keys.getSigningKeyPair(),
    );
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: forged,
        version: 7,
      ),
    );
    final s = await service.snapshot(botId);
    expect(s.inForce, isNull);
    expect(s.acks[botId]?.version, 0);
    await service.handleState(
      body: stateBody(device: x, status: BotDelegationStatus.applied),
      senderDeviceId: x,
      senderIdentityId: x,
    );
    expect((await service.snapshot(x)).answered, isFalse);
    await other.db.close();
  });

  /// A linked device of the owner as linking leaves it: in the owner's
  /// device list, with the owner's identity pinned.
  Future<TestDevice> linkedCompanion() async {
    final companion = await TestDevice.create(companionId);
    await companion.db
        .into(companion.db.knownDeviceListMembers)
        .insert(
          KnownDeviceListMembersCompanion.insert(
            deviceId: companionId,
            primaryDeviceId: ownerId,
          ),
        );
    final bundle = await owner.keys.getSignedIdentityBundle();
    await DriftProtocolStore(
      companion.db,
    ).pinIdentity(ownerId, '${bundle['identityKey']}|${bundle['signingKey']}');
    await companion.directory.load();
    return companion;
  }

  test('the off mode, as 1.5.0 shipped (C2 off): a companion shows the '
      'list read only and '
      'can neither issue nor revoke, also when a pre-release build left '
      'it a copy of the identity key; nothing is signed or sent', () async {
    expect(identityKeyCopyEnabled, isTrue, reason: 'on since 1.6.0');
    // The primary issued a grant; the bot applied it.
    final grant = BotGrant(
      kind: GranteeKind.identity,
      granteeId: x,
      scopes: {BotScope.chat},
    );
    await loadAnswered([botId]);
    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: [grant],
    );
    final applied = lastSentList();

    final companion = await linkedCompanion();
    // The right key, as a build with C2 stored it.
    await companion.keys.storeSyncedIdentitySigningSeed(
      await owner.keys.exportSigningSeed(),
    );
    service = build(companion, identityKeyCopy: false);
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: applied,
        version: 1,
      ),
    );
    final s = await loadAnswered([botId]);
    expect(s.isMine, isTrue);
    expect(s.ownFingerprint, fp);
    expect(s.canSign, isFalse);
    expect(s.isPrimary, isFalse);

    final before = sender.sent.where((m) => m.type == botDelegationType).length;
    Matcher refused() => throwsA(
      isA<BotDelegationRefused>().having(
        (e) => e.reason,
        'reason',
        BotDelegationRefusal.notPrimary,
      ),
    );
    await expectLater(
      service.publish(
        botId,
        policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
        grants: const [],
      ),
      refused(),
    );
    await expectLater(service.revoke(botId, grant), refused());
    await expectLater(service.revokeAll(botId), refused());
    await service.resend(botId);
    await service.resendPending();
    expect(
      sender.sent.where((m) => m.type == botDelegationType).length,
      before,
    );
    await companion.db.close();
  });

  test('a companion without the identity signing key sees the list read '
      'only and verifies with the primary key; once it was handed the key '
      '(any-device-management C2, switched on here) it issues and revokes, '
      'and the bot verifies its lists with the pinned owner key', () async {
    final companion = await linkedCompanion();
    service = build(companion, identityKeyCopy: true);
    final s = await loadAnswered([botId]);
    expect(s.isMine, isTrue);
    expect(s.canSign, isFalse);
    expect(s.ownFingerprint, fp);
    await expectLater(
      service.publish(
        botId,
        policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
        grants: const [],
      ),
      throwsA(
        isA<BotDelegationRefused>().having(
          (e) => e.reason,
          'reason',
          BotDelegationRefusal.notPrimary,
        ),
      ),
    );

    // The key arrives over the own-device channel (IdentityKeySync stores
    // it after comparing it with the pin).
    await companion.keys.storeSyncedIdentitySigningSeed(
      await owner.keys.exportSigningSeed(),
    );
    final ready = await service.snapshot(botId);
    expect(ready.canSign, isTrue);
    final grant = BotGrant(
      kind: GranteeKind.identity,
      granteeId: x,
      scopes: {BotScope.chat},
    );
    final issued = await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: [grant],
    );
    expect(issued.sent!.version, 1);
    expect(issued.sent!.ownerId, ownerId, reason: 'signed as the identity');
    final ownerKey =
        (await (await owner.keys.getSigningKeyPair()).extractPublicKey()).bytes;
    // The bot's check: the PINNED owner key, not the companion's device key.
    final verified = await verifyBotDelegation(
      lastSentList(),
      ownerSigningKey: ownerKey,
      expectedBotId: botId,
      expectedOwnerId: ownerId,
      minVersion: 1,
      nowMs: clock.millisecondsSinceEpoch,
    );
    expect(verified.grants, hasLength(1));
    // The bot applied it (a later list follows a CONFIRMED one).
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: lastSentList(),
        version: 1,
      ),
    );
    await expectLater(
      verifyBotDelegation(
        lastSentList(),
        ownerSigningKey:
            (await (await companion.keys.getSigningKeyPair())
                    .extractPublicKey())
                .bytes,
        expectedBotId: botId,
        expectedOwnerId: ownerId,
        minVersion: 1,
        nowMs: clock.millisecondsSinceEpoch,
      ),
      throwsA(isA<BotDelegationException>()),
    );

    // Revocation from the same companion: a higher version with no grants.
    final revoked = await service.revoke(botId, grant);
    expect(revoked.sent!.version, 2);
    expect(revoked.sent!.grants, isEmpty);
    await verifyBotDelegation(
      lastSentList(),
      ownerSigningKey: ownerKey,
      expectedBotId: botId,
      expectedOwnerId: ownerId,
      minVersion: 2,
      nowMs: clock.millisecondsSinceEpoch,
    );

    // A copy that is not the identity's key (left from another link) never
    // signs: the companion is read only again and the copy is gone.
    final stranger = await TestDevice.create(x);
    await companion.keys.storeSyncedIdentitySigningSeed(
      await stranger.keys.exportSigningSeed(),
    );
    expect((await service.snapshot(botId)).canSign, isFalse);
    expect(await companion.keys.getSyncedIdentitySigningKeyPair(), isNull);
    await stranger.db.close();
    await companion.db.close();
  });

  // 1.6.0, V1a: the stored state alone must not let a linked device sign
  // for the identity.
  test('a linked device signs only after its own list was confirmed in '
      'that call: offline it is refused (cannotVerify, the key stays); '
      'removed while it was offline it is refused, the copy is deleted and '
      'nothing is signed or sent', () async {
    final grant = BotGrant(
      kind: GranteeKind.identity,
      granteeId: x,
      scopes: {BotScope.chat},
    );
    final companion = await linkedCompanion();
    await companion.keys.storeSyncedIdentitySigningSeed(
      await owner.keys.exportSigningSeed(),
    );
    service = build(companion);
    await loadAnswered([botId]);
    // What the stored state says: a companion with the pinned key.
    expect((await service.snapshot(botId)).canSign, isTrue);
    int lists() => sender.sent.where((m) => m.type == botDelegationType).length;
    Matcher refused(BotDelegationRefusal reason) => throwsA(
      isA<BotDelegationRefused>().having((e) => e.reason, 'reason', reason),
    );
    Future<void> publish() => service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: [grant],
    );

    // Offline, the server has no list, the list does not verify.
    ownList = () async => throw StateError('offline');
    await expectLater(publish(), refused(BotDelegationRefusal.cannotVerify));
    await expectLater(
      service.revokeAll(botId),
      refused(BotDelegationRefusal.cannotVerify),
    );
    expect(lists(), 0);
    expect(await companion.keys.getSyncedIdentitySigningKeyPair(), isNotNull);
    expect((await service.snapshot(botId)).sent, isNull);

    // The phone removed this device while it was offline: the fresh list
    // lacks it, although nothing stored here knows yet.
    ownList = () async => [ownerId];
    await expectLater(publish(), refused(BotDelegationRefusal.notPrimary));
    expect(lists(), 0);
    expect(await companion.keys.getSyncedIdentitySigningKeyPair(), isNull);
    expect((await service.snapshot(botId)).canSign, isFalse);

    // Listed again and handed the key again: it signs.
    ownList = () async => [ownerId, companionId];
    await companion.keys.storeSyncedIdentitySigningSeed(
      await owner.keys.exportSigningSeed(),
    );
    await publish();
    expect(lists(), 1);
    await companion.db.close();
  });

  // 1.6.0, V1b: the sender binds every message to the bot's CURRENT
  // devices; a refusal for one device must not cost the others anything.
  test('a bot device the server no longer lists gets neither the list nor '
      'the request, the others still do, and nothing fails', () async {
    await owner.db
        .into(owner.db.knownDeviceListMembers)
        .insert(
          KnownDeviceListMembersCompanion.insert(
            deviceId: bot2,
            primaryDeviceId: botId,
          ),
        );
    sender.notOfIdentity.add(bot2);
    await loadAnswered([botId]);
    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: const [],
    );
    expect(sender.sent.where((m) => m.deviceId == bot2), isEmpty);
    expect(
      sender.sent
          .where((m) => m.type == botDelegationType)
          .map((m) => m.deviceId),
      [botId],
    );
    expect(
      sender.sent
          .where((m) => m.type == botDelegationRequestType)
          .map((m) => m.deviceId)
          .toSet(),
      {botId},
    );
  });

  test('a bot device without a key bundle makes the service re-read the '
      "bot's device list, like a device the server refused", () async {
    await owner.db
        .into(owner.db.knownDeviceListMembers)
        .insert(
          KnownDeviceListMembersCompanion.insert(
            deviceId: bot2,
            primaryDeviceId: botId,
          ),
        );
    final directory = RefreshRecordingDirectory(owner);
    service = build(owner, directory: directory);
    await loadAnswered([botId]);
    directory.refreshed.clear();
    sender.noBundle.add(bot2);
    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: const [],
    );
    // The server was asked for the bot's list again, so a device that
    // vanished stops counting as one that owes an answer.
    expect(directory.refreshed, isNotEmpty);
    expect(directory.refreshed.toSet(), {botId});
    expect(
      sender.sent
          .where((m) => m.type == botDelegationType)
          .map((m) => m.deviceId),
      [botId],
    );

    // Review 3 of 1.6.0: a linked bot device that deleted itself stays in
    // the bot's signed list, so the re-read changes nothing. It must not
    // keep the revocation partial for good.
    expect(await directory.devicesOf(botId), contains(bot2));
    final v1 = lastSentList();
    await answer(
      botId,
      stateBody(
        device: botId,
        status: BotDelegationStatus.applied,
        list: v1,
        version: 1,
      ),
    );
    var s = await service.snapshot(botId);
    expect(s.status, BotDelegationProgress.applied);
    expect(s.devicesTotal, 1);
    expect(s.devicesApplied, 1);
    expect(s.deviceProgress.keys, [botId]);
    expect(s.inForce?.version, 1);

    // A newer verified list of the bot decides again: it still names the
    // device, so it owes an answer.
    await owner.db
        .into(owner.db.knownDeviceLists)
        .insert(
          KnownDeviceListsCompanion.insert(
            primaryDeviceId: botId,
            version: 2,
            payload: 'x',
            signature: 'x',
          ),
        );
    s = await service.snapshot(botId);
    expect(s.status, BotDelegationProgress.partial);
    expect(s.devicesTotal, 2);
  });

  // Review 4 of 1.6.0: the recipients were read once, before the re-read.
  test('a re-read bot list that replaces a removed device with a new one: '
      'the new device gets the same signed list in this call, through the '
      "app's own list refresh", () async {
    const bot3 = '77f00000-0000-4000-8000-0000000000b2';
    Future<void> member(String device) => owner.db
        .into(owner.db.knownDeviceListMembers)
        .insert(
          KnownDeviceListMembersCompanion.insert(
            deviceId: device,
            primaryDeviceId: botId,
          ),
        );
    final refreshed = <String>[];
    final directory = RefreshRecordingDirectory(owner);
    service = build(
      owner,
      directory: directory,
      // What the queued refresh of the app stores: the bot's newer list.
      refreshDevices: (identityId) async {
        refreshed.add(identityId);
        await (owner.db.delete(
          owner.db.knownDeviceListMembers,
        )..where((m) => m.deviceId.equals(bot2))).go();
        if (refreshed.length == 1) await member(bot3);
      },
    );
    await loadAnswered([botId]);
    await member(bot2);
    sender.notOfIdentity.add(bot2);
    sender.sent.clear();
    directory.refreshed.clear();

    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: const [],
    );

    final lists = sender.sent.where((m) => m.type == botDelegationType);
    expect(lists.map((m) => m.deviceId), [botId, bot3]);
    expect(lists.map((m) => m.body).toSet(), hasLength(1));
    expect(refreshed, [botId]);
    expect(
      directory.refreshed,
      isEmpty,
      reason: 'never the directory directly, outside the queue',
    );
    final s = await service.snapshot(botId);
    expect(s.deviceProgress.keys.toSet(), {botId, bot3});
  });

  test('a bot device that was reported gone and answers after all counts '
      'again', () async {
    await owner.db
        .into(owner.db.knownDeviceListMembers)
        .insert(
          KnownDeviceListMembersCompanion.insert(
            deviceId: bot2,
            primaryDeviceId: botId,
          ),
        );
    await loadAnswered([botId]);
    sender.notOfIdentity.add(bot2);
    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: const [],
    );
    expect((await service.snapshot(botId)).devicesTotal, 1);
    await answer(
      bot2,
      stateBody(
        device: bot2,
        status: BotDelegationStatus.rejected,
        reason: 'stale_version',
      ),
    );
    final s = await service.snapshot(botId);
    expect(s.devicesTotal, 2);
    expect(s.deviceProgress.keys, containsAll([botId, bot2]));
  });

  test('backup round trip of the botDelegations section', () async {
    await loadAnswered([botId]);
    await service.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: const [],
    );
    final data = await buildBackupData(owner.db);
    expect(data[botDelegationsBackupKey], hasLength(1));
    final restored = await TestDevice.create(ownerId);
    await importBackup(restored.db, Map<String, dynamic>.from(data));
    service = build(restored);
    final s = await service.snapshot(botId);
    expect(s.sent?.version, 1);
    expect(s.root?.ownerId, ownerId);
    await restored.db.close();
  });

  test(
    'the state queue hands rows over after commit and keeps failures',
    () async {
      final queue = BotDelegationStateQueue(database: owner.db);
      final seen = <String>[];
      var fail = true;
      queue.handler =
          ({
            required body,
            required senderDeviceId,
            required senderIdentityId,
          }) async {
            if (fail) throw StateError('closed');
            seen.add(body);
          };
      await queue.enqueue(
        messageId: 'm1',
        body: '{}',
        senderDeviceId: botId,
        senderIdentityId: botId,
      );
      await queue.drain();
      expect(seen, isEmpty);
      fail = false;
      await queue.drain();
      expect(seen, ['{}']);
      final left = await (owner.db.select(
        owner.db.backupState,
      )..where((s) => s.key.like('$botDelegationQueuePrefix%'))).get();
      expect(left, isEmpty);
    },
  );
}
