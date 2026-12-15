// Integrated gate (package S31): the whole spaces story in ONE flow over
// FakeMultiDeviceServer, with every epic wired the way main.dart wires it:
// real databases, ratchets, inboxes, key-message queues, SpaceControllers,
// ThreadService, CanvasService, AskController, BotDelegationService and
// BotRunStore. Only the hub and the HTTP API are in memory.
//
// The bot is an app-shaped device registered with the bot flag. Its inbox
// processes everything (keys, threads) and its RecordingSessionManager
// keeps every decrypted payload, so the test reads the exact wire objects
// the real bot runtime would get (`thread`, `ask`, `run`, delegation
// lists) and answers with the protocol codecs. The bot runtime's own
// handling of them (enforcement, queues, per-thread sessions) is tested in
// src/bots and in the live run (jay_agent/test/e2e).
//
// Story: create a space, invite by link (the joiner sees real names with
// every peer offline, AC-A2/AC-A15), add a bot visible to every member
// (AC-A9, Buzz "bots not visible to all"), a member creates a channel, a
// thread with the bot (AC-B8 at app level), a canvas edit the bot reads
// (AC-F5 at app level), removal with key rotation and the canvas after it,
// `ask:` with a source switched on (AC-F8), delegation grant and revoke
// (AC-C2 at app level), steer, queue and stop (AC-E2 at app level).

import 'dart:convert';

import 'package:calltype/features/bots/bot_delegation_service.dart';
import 'package:calltype/features/chat/bot_runs.dart';
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/devices/own_device_sender.dart';
import 'package:calltype/features/search/ask_controller.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/threads/thread_roster.dart';
import 'package:calltype/features/threads/thread_service.dart';
import 'package:calltype/features/threads/thread_store.dart';
import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/messaging/ask.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';
import 'space_node.dart';

const ownerId = 'a0000000-0000-4000-8000-000000000001';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const carolId = 'c0000000-0000-4000-8000-000000000001';
const botId = 'd0000000-0000-4000-8000-000000000001';
const botHandle = 'CT-B0T0-0001';

/// `ask:` boundaries from the server's channel membership.
class _ChannelRoster implements AskRoster {
  _ChannelRoster(this.server);
  final FakeMultiDeviceServer server;

  @override
  Future<AskMembership> botMembership(String conversationId, String bot) async {
    try {
      return server.groupMembers(conversationId).contains(bot)
          ? AskMembership(member: true, joinedAt: DateTime.utc(2000))
          : AskMembership.none;
    } on StateError {
      return AskMembership.none;
    }
  }
}

void main() {
  late FakeMultiDeviceServer server;
  final nodes = <SpaceNode>[];
  final rosters = <ThreadRoster>[];

  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  setUp(() => server = FakeMultiDeviceServer());

  tearDown(() async {
    final all = [...nodes];
    nodes.clear();
    for (final r in rosters) {
      r.dispose();
    }
    rosters.clear();
    for (final n in all) {
      await n.close();
    }
    await server.close();
    for (final n in all) {
      await n.device.close();
    }
  });

  Future<SpaceNode> node(String id, {bool bot = false}) async {
    final n = await SpaceNode.create(
      server,
      id,
      handle: bot ? botHandle : 'CT-${id.substring(0, 4).toUpperCase()}-0000',
      isBot: bot,
      recordPlaintext: bot,
    );
    nodes.add(n);
    return n;
  }

  ThreadRoster roster() {
    final r = ThreadRoster(
      fetch: (groupId) async => [
        for (final m in server.groupMembers(groupId))
          GroupMemberInfo(
            deviceId: m,
            role: m == ownerId ? 'admin' : 'member',
            isBot: m == botId,
          ),
      ],
    );
    rosters.add(r);
    return r;
  }

  ThreadService threadsOf(SpaceNode n, ThreadRoster r) => ThreadService(
    database: n.db,
    sender: () => MessageSender(
      database: n.db,
      signalRClient: n.hub,
      sessionManager: n.device.sessions,
      apiClient: FakeDeviceApi(server),
      directory: n.directory,
    ),
    directory: () => n.directory,
    language: () => 'en',
    roster: r,
    ownDevices: OwnDeviceSender(
      database: n.db,
      signalRClient: n.hub,
      sessionManager: n.device.sessions,
      apiClient: FakeDeviceApi(server),
      directory: () => n.directory,
    ),
  );

  /// Single-device control sends exactly like main.dart (through the
  /// inbox's processing queue, shared ratchet).
  SpaceControlSender controlSender(SpaceNode n) => QueuedSpaceControlSender(
    n.db,
    HubSpaceControlSender(
      fanout: FanoutSender(
        directory: n.directory,
        sessions: n.device.sessions,
        apiClient: FakeDeviceApi(server),
      ),
      hub: n.hub,
    ),
  );

  test('the whole story: space, link join with peers offline, bot visible '
      'to all, member channel, thread with the bot, canvas seen by the bot, '
      'removal and rotation, ask: with a source switched on, delegation '
      'grant and revoke, steer, queue and stop', () async {
    final owner = await node(ownerId);
    final bob = await node(bobId);
    final carol = await node(carolId);
    final bot = await node(botId, bot: true);
    final recorder = bot.device.sessions as RecordingSessionManager;
    List<Map<String, dynamic>> botGot(String type) => [
      for (final (_, p) in recorder.decrypted)
        if (p['type'] == type) p,
    ];

    final runs = BotRunStore();
    final delegationStates = BotDelegationStateQueue(database: owner.db);
    final ownerRoster = roster();
    final botRoster = roster();
    final bobRoster = roster();
    await owner.start(
      threadRoster: ownerRoster,
      botRuns: runs,
      botDelegations: delegationStates,
    );
    await bot.start(threadRoster: botRoster);
    final ownerThreads = threadsOf(owner, ownerRoster);
    final botThreads = threadsOf(bot, botRoster);
    // The bot publishes its capabilities, so the space key reaches it.
    await bot.spaces.sync();

    Future<void> settle() => settleAll(nodes.where((n) => n.inbox != null));

    // 1. Space, bot, invite.
    final spaceId = await owner.spaces.createSpace(
      name: 'Release',
      description: 'Ship 1.1',
      defaultChannelName: 'general',
    );
    await owner.spaces.addMember(spaceId, botId);
    final link = await owner.spaces.createInvite(spaceId);

    // 2. Bob joins by the link while NOTHING else runs (no settle, no
    // inbox of a peer processes anything): real names at once (AC-A2,
    // AC-A15, Buzz "invited member ends up with no channels").
    await bob.start(threadRoster: bobRoster);
    expect(await bob.db.select(bob.db.contacts).get(), isEmpty);
    final joined = await bob.spaces.joinByLink(link);
    expect([for (final c in joined.channels) c.name], ['general']);
    expect(bob.spaces.spaces.single.name, 'Release');
    final generalId = joined.channels.single.groupId;
    // Carol joins later, after the bot (a late joiner).
    await carol.start();
    await carol.spaces.joinByLink(link);
    for (final n in [bob, carol]) {
      await n.spaces.sync();
    }

    // 3. Every member sees the same roster with the bot (AC-A9).
    for (final n in [owner, bob, carol, bot]) {
      await n.spaces.sync();
      final d = (await n.spaces.loadDetail(spaceId))!;
      expect(
        {for (final p in d.people) p.identityId},
        {ownerId, bobId, carolId},
        reason: n.id,
      );
      expect(
        [for (final b in d.bots) (b.identityId, b.userHandle, b.isBot)],
        [(botId, botHandle, true)],
        reason: n.id,
      );
    }
    // The space row alone puts a bot into no channel (D11, like the real
    // server: SpaceMembersTests); the owner adds it to #general (spec
    // 2026-12-15-mentions-and-channel-members section 5).
    expect(server.groupMembers(generalId), isNot(contains(botId)));
    final before = (await owner.spaces.channelRoster(spaceId, generalId))!;
    expect(before.canManage, isTrue);
    expect([for (final b in before.addableBots) b.identityId], [botId]);
    expect(before.addablePeople, isEmpty, reason: 'an open channel');
    await owner.spaces.addChannelMember(spaceId, generalId, botId);
    expect(server.groupMembers(generalId), contains(botId));
    final withBot = (await owner.spaces.channelRoster(spaceId, generalId))!;
    expect(withBot.addableBots, isEmpty);
    expect(withBot.members.where((m) => m.isBot).map((m) => m.identityId), [
      botId,
    ]);
    await bot.spaces.sync();

    // 4. A plain member creates a channel; everybody lists it, the bot is
    // not in it (bots are added per channel, D11).
    final notesId = await bob.spaces.createChannel(spaceId, name: 'notes');
    for (final n in [owner, carol]) {
      await n.spaces.sync();
      final d = (await n.spaces.loadDetail(spaceId))!;
      expect({for (final c in d.channels) c.name}, {'general', 'notes'});
    }
    expect(server.groupMembers(notesId), isNot(contains(botId)));
    await settle();

    // 5. A thread with the bot in #general (AC-B8 at app level): the root
    // addresses the bot, the owner starts a thread, the bot answers INSIDE
    // it, and the members see the reply in the thread, not in the timeline.
    final general = owner.chat(generalId, threads: ownerThreads, botRuns: runs);
    addTearDown(general.dispose);
    await general.sendMessage('@Builder plan the release', mentions: [botId]);
    await settle();
    final root = (await (owner.db.select(
      owner.db.messages,
    )..where((m) => m.conversationId.equals(generalId))).get()).single.id;
    final started = await ownerThreads.start(generalId, root, 'Release plan');
    expect(started.ok, isTrue);
    await settle();
    final rootOnBot = botGot('text').firstWhere((p) => p['id'] == root);
    expect(rootOnBot['mentions'], isNotEmpty);
    expect((await threadRow(bot.db, generalId, root))!.title, 'Release plan');

    final inThread = bot.chat(
      generalId,
      threadRootId: root,
      threads: botThreads,
    );
    addTearDown(inThread.dispose);
    await inThread.sendMessage('Plan: Android Monday, iOS Tuesday');
    await settle();
    for (final n in [owner, bob]) {
      final reply = await (n.db.select(
        n.db.messages,
      )..where((m) => m.senderId.equals(botId))).getSingle();
      expect(reply.threadRootId, root, reason: n.id);
      expect(reply.conversationId, generalId);
      expect((await threadRow(n.db, generalId, root))!.replyCount, 1);
    }
    expect(general.messages.map((m) => m.senderId), isNot(contains(botId)));

    // 6. Canvas of #general, published by the owner, read by the bot
    // through the shared reader (AC-F5 at app level).
    final ownerCanvas = owner.spaces.canvas!;
    final botCanvas = bot.spaces.canvas!;
    await ownerCanvas.saveDraft(generalId, '# Goal\nShip 1.1');
    expect(await ownerCanvas.publish(generalId), CanvasSaveResult.saved);
    await botCanvas.refresh(spaceId, generalId);
    expect((await botCanvas.view(generalId)).text, '# Goal\nShip 1.1');

    // 7. Removal and rotation: Carol leaves the space by the owner's hand,
    // the key rotates at once, the bot and Bob get the new key, and a canvas
    // edit after the rotation still reaches the bot (no restart, new epoch).
    await owner.spaces.removeMember(spaceId, carolId);
    expect(server.spaceServer.spaces[spaceId]!.keyEpoch, 2);
    expect(server.spaceServer.spaces[spaceId]!.rekeyPending, isFalse);
    await settle();
    for (final n in [bob, bot]) {
      await n.spaces.sync();
      expect(n.spaces.spaces.single.keyState, SpaceKeyState.ready);
    }
    // The rotation re-sealed every blob under epoch 2 (a new version), so
    // the editor reads the current version before it edits.
    await ownerCanvas.refresh(spaceId, generalId);
    await ownerCanvas.saveDraft(generalId, '# Goal\nShip 1.2');
    expect(await ownerCanvas.publish(generalId), CanvasSaveResult.saved);
    await botCanvas.refresh(spaceId, generalId);
    expect((await botCanvas.view(generalId)).text, '# Goal\nShip 1.2');
    await carol.spaces.sync();
    expect(carol.spaces.spaces, isEmpty);
    expect(carol.spaces.removedSpaces.single.spaceId, spaceId);
    expect(await carol.db.select(carol.db.spaceKeys).get(), isEmpty);
    expect(server.groupMembers(generalId), isNot(contains(carolId)));

    // 8. `ask:` (AC-F8): #notes is a source where the bot is NOT a member,
    // so it is off by default and goes out only after the user switches it
    // on; nothing leaves before the confirmation.
    final notes = bob.chat(notesId);
    addTearDown(notes.dispose);
    await notes.sendMessage('pricing stays at 9 EUR');
    await settle();
    await owner.db
        .into(owner.db.contacts)
        .insertOnConflictUpdate(
          ContactsCompanion.insert(
            deviceId: botId,
            userHandle: botHandle,
            displayName: const Value('Builder'),
            identityKey: base64Decode(
              await bot.device.keys.getPublicIdentityKey(),
            ),
            addedAt: DateTime.utc(2026),
            isBot: const Value(true),
          ),
        );
    final botChat = owner.chat(botId, botRuns: runs);
    addTearDown(botChat.dispose);
    final ask = AskController(
      database: owner.db,
      selfIdentityId: ownerId,
      roster: _ChannelRoster(server),
      send: botChat.sendAsk,
    );
    addTearDown(ask.dispose);
    await ask.prepare('ask:@Builder pricing');
    expect(ask.status, AskStatus.review);
    final notesSource = ask.preview!.sources.singleWhere(
      (s) => s.conversationId == notesId,
    );
    expect(notesSource.boundary, AskBoundary.botNotMember);
    expect(notesSource.included, isFalse);
    expect(ask.preview!.selectedItems, isEmpty);
    expect(botGot('text').where((p) => p.containsKey(askKey)), isEmpty);
    ask.setSourceIncluded(notesSource.key, true);
    expect(ask.preview!.selectedItems.single.conversationId, notesId);
    expect(ask.needsDisclosure, isTrue);
    final out = (await ask.confirm())!;
    await settle();
    final asked = botGot('text').singleWhere((p) => p.containsKey(askKey));
    expect(asked['body'], out.body);
    expect(asked['body'], contains('pricing stays at 9 EUR'));
    final request = parseAskRequest(asked[askKey], body: asked['body'])!;
    expect(request.question, 'pricing');
    expect(request.sources.single.conversationId, notesId);

    // 9. Delegation grant and revoke (AC-C2 at app level): the owner is the
    // enrolled root, signs a grant for Bob, the bot verifies the signature
    // and applies it; a revoke is a new signed version without the grant.
    final delegation = BotDelegationService(
      database: owner.db,
      directory: () => owner.directory,
      keyManager: owner.device.keys,
      sender: () => controlSender(owner),
      requestTimeout: const Duration(seconds: 5),
    );
    addTearDown(delegation.close);
    delegationStates.handler = delegation.handleState;
    final ownerKey =
        (await (await owner.device.keys.getSigningKeyPair()).extractPublicKey())
            .bytes;
    final root0 = BotRootOwner(
      ownerId: ownerId,
      keyFp: ownerKeyFingerprint(ownerKey),
      verified: true,
    );
    final botSender = controlSender(bot);
    Future<void> botState(
      BotDelegationStatus status, {
      String? requestId,
      SignedBotDelegation? list,
      int version = 0,
    }) async {
      await botSender.send(
        deviceId: ownerId,
        toIdentity: ownerId,
        type: botDelegationStateType,
        body: BotDelegationState(
          deviceId: botId,
          status: status,
          requestId: requestId,
          mode: list == null
              ? BotDelegationMode.legacy
              : BotDelegationMode.signed,
          version: version,
          payloadHash: list == null ? null : botDelegationPayloadHash(list),
          appliedAt: list == null
              ? null
              : DateTime.now().millisecondsSinceEpoch,
          relay: list == null ? null : BotRelayState.published,
          root: root0,
          list: list,
          legacy: const BotLegacyConfig(
            staticHandles: ['CT-A000-0000'],
            groupMembers: true,
            publicDm: false,
          ),
          isolation: const BotIsolationStatus(
            mode: BotIsolationMode.verified,
            backend: 'bwrap',
          ),
          botTime: DateTime.now().millisecondsSinceEpoch,
        ).encode(),
      );
      await settle();
      await delegationStates.drain();
    }

    Future<BotDelegationList> botApplies(int version) async {
      await settle();
      final signed = BotDelegationMessage.decode(
        botGot(botDelegationType).last['body'] as String,
      )!.list;
      final list = await verifyBotDelegation(
        signed,
        ownerSigningKey: ownerKey,
        expectedBotId: botId,
        expectedOwnerId: ownerId,
        minVersion: version,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      await botState(
        BotDelegationStatus.applied,
        list: signed,
        version: version,
      );
      return list;
    }

    final loading = delegation.load(botId);
    await settle();
    final req = BotDelegationRequest.decode(
      botGot(botDelegationRequestType).single['body'] as String,
    )!;
    await botState(BotDelegationStatus.current, requestId: req.requestId);
    var snap = await loading;
    expect(snap.isMine, isTrue);
    expect(snap.mode, BotDelegationMode.legacy);

    snap = await delegation.publish(
      botId,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: [
        BotGrant(
          kind: GranteeKind.identity,
          granteeId: bobId,
          scopes: {BotScope.chat, BotScope.steer},
        ),
      ],
    );
    expect(snap.status, BotDelegationProgress.pending);
    final v1 = await botApplies(1);
    expect(v1.grants.single.granteeId, bobId);
    expect(v1.grants.single.scopes, {BotScope.chat, BotScope.steer});
    snap = await delegation.snapshot(botId);
    expect(snap.status, BotDelegationProgress.applied);
    expect(snap.inForce?.version, 1);

    snap = await delegation.revoke(botId, snap.inForce!.grants.single);
    expect(snap.sent?.version, 2);
    final v2 = await botApplies(2);
    expect(v2.grants, isEmpty);
    snap = await delegation.snapshot(botId);
    expect(snap.status, BotDelegationProgress.applied);
    expect(snap.inForce?.version, 2);
    expect(snap.inForce?.grants, isEmpty);

    // 10. Steer, queue and stop (AC-E2 at app level) in the bot's 1:1.
    // The run state names the owner's identity as conversation (1:1).
    var seq = 0;
    Future<void> runState(
      BotRunInfo? run, {
      int queued = 0,
      List<BotRunResult> results = const [],
    }) async {
      await botSender.send(
        deviceId: ownerId,
        toIdentity: ownerId,
        type: botRunStateType,
        body: BotRunState(
          bot: botId,
          conversation: ownerId,
          seq: ++seq,
          at: DateTime.now().millisecondsSinceEpoch,
          run: run,
          queued: queued,
          results: results,
          you: const BotRunRights(
            chat: true,
            steer: true,
            stop: true,
            model: true,
          ),
        ).encode(),
      );
      await settle();
    }

    BotRunInfo running(String id) => BotRunInfo(
      id: id,
      phase: BotRunPhase.running,
      initiator: ownerId,
      startedAt: DateTime.now().millisecondsSinceEpoch,
      steer: SteerSupport.native,
    );
    BotBusyState busy() => runs.busyState(
      botId: botId,
      conversation: ownerId,
      myIdentityId: ownerId,
    );
    Future<Map<String, dynamic>> lastToBot(String body) async {
      await settle();
      return botGot('text').lastWhere((p) => p['body'] == body);
    }

    Future<String> ownId(String body) async => (await (owner.db.select(
      owner.db.messages,
    )..where((m) => m.body.equals(body))).getSingle()).id;

    await botChat.sendMessage(
      'Draft the release notes',
      run: const RunRequest(bot: botId, model: 'deep'),
    );
    final first = parseRunRequest(
      (await lastToBot('Draft the release notes'))[runKey],
    )!;
    expect(first.model, 'deep');
    expect(first.runId, isNull);
    await runState(running('runone001'));
    expect(busy().busy, isTrue);
    expect(busy().canStop, isTrue);
    expect(busy().runId, 'runone001');

    // A steer while busy carries the run id (steer is the default mode).
    await botChat.sendMessage(
      'Also mention Android',
      run: const RunRequest(bot: botId),
    );
    final steer = parseRunRequest(
      (await lastToBot('Also mention Android'))[runKey],
    )!;
    expect(steer.runId, 'runone001');
    expect(steer.effectiveMode, RunMode.steer);

    // A queued message carries no run id; the bot reports it queued.
    await botChat.sendMessage(
      'Then the changelog',
      run: const RunRequest(bot: botId, mode: RunMode.queue),
    );
    final queued = parseRunRequest(
      (await lastToBot('Then the changelog'))[runKey],
    )!;
    expect(queued.runId, isNull);
    expect(queued.effectiveMode, RunMode.queue);
    final queuedId = await ownId('Then the changelog');
    await runState(
      running('runone001'),
      queued: 1,
      results: [
        BotRunResult(
          messageId: queuedId,
          outcome: BotMessageOutcome.queued,
          position: 1,
        ),
      ],
    );
    expect(busy().queuedCount, 1);
    expect(busy().myResults.single.outcome, BotMessageOutcome.queued);

    // /stop names the running run; the bot ends it and starts the queued
    // message as the next run (nothing dropped).
    await botChat.sendMessage('/stop', run: const RunRequest(bot: botId));
    expect(
      parseRunRequest((await lastToBot('/stop'))[runKey])!.runId,
      'runone001',
    );
    await runState(
      BotRunInfo(
        id: 'runone001',
        phase: BotRunPhase.ended,
        initiator: ownerId,
        startedAt: DateTime.now().millisecondsSinceEpoch,
        steer: SteerSupport.native,
        outcome: BotRunOutcome.stopped,
        sideEffects: BotRunSideEffects.none,
      ),
      queued: 1,
    );
    expect(busy().busy, isFalse);
    expect(busy().outcome, BotRunOutcome.stopped);
    expect(busy().sideEffects, BotRunSideEffects.none);
    await runState(
      running('runtwo002'),
      results: [
        BotRunResult(messageId: queuedId, outcome: BotMessageOutcome.started),
      ],
    );
    expect(busy().busy, isTrue);
    expect(busy().runId, 'runtwo002');
    expect(busy().queuedCount, 0);
    expect(busy().myResults.single.outcome, BotMessageOutcome.started);
    // Run states are control messages: no chat row on the owner.
    expect(
      await (owner.db.select(
        owner.db.messages,
      )..where((m) => m.type.equals(botRunStateType))).get(),
      isEmpty,
    );
  });
}
