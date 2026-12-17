import 'dart:async';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Delegation end to end in the runtime (arch-delegation.md 4.1, 4.2): an
/// owner device with the real calltype_core crypto (the app's stack) asks
/// for the state, publishes a list, revokes it; a stranger's list changes
/// nothing; the runtime's pre-decrypt admission follows the list.
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner; // root owner, in ALLOWED_HANDLES
  late FakeUser staticOwner; // only in ALLOWED_HANDLES
  late FakeUser x; // granted later
  late FakeUser stranger;
  late CallTypeBot bot;
  late List<BotMessage> seen;
  late String fp;
  final logs = <String>[];

  Future<CallTypeBot> startBot() async {
    final b = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Bot',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    b.delegation.operator = OperatorAccess(
      staticOwners: {owner.id: 'CT-ROOT-0001', staticOwner.id: 'CT-STAT-0001'},
    );
    await enrollFromSettings(
      b.delegation,
      {botOwnerKeySetting: fp},
      allowedHandles: const ['CT-ROOT-0001', 'CT-STAT-0001'],
    );
    await publishInboundPolicy(
      b,
      owners: const ['CT-ROOT-0001'],
      log: logs.add,
    );
    await b.onMessage(
      (m) async => seen.add(m),
      allowSender: (id) => id == owner.id || id == staticOwner.id,
    );
    await b.spacesIdle;
    return b;
  }

  setUp(() async {
    logs.clear();
    seen = [];
    dir = await Directory.systemTemp.createTemp('calltype_bot_delegation');
    api = await FakeApi.start();
    hub = FakeHub();
    owner = await FakeUser.create('8a1d0000-0000-4000-8000-000000000001');
    staticOwner = await FakeUser.create('c3d40000-0000-4000-8000-000000000004');
    x = await FakeUser.create('c3d40000-0000-4000-8000-000000000002');
    stranger = await FakeUser.create('c3d40000-0000-4000-8000-000000000009');
    for (final u in [owner, staticOwner, x, stranger]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
    api.handles['CT-ROOT-0001'] = owner.id;
    api.handles['CT-STAT-0001'] = staticOwner.id;
    fp = ownerKeyFingerprint(
      (await (await owner.keys.getSigningKeyPair()).extractPublicKey()).bytes,
    );
    bot = await startBot();
  });

  tearDown(() async {
    await bot.close();
    for (final u in [owner, staticOwner, x, stranger]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  int acks() => hub.calls('AcknowledgeMessage').length;

  Future<void> deliver(Map<String, dynamic> message) async {
    final before = acks();
    hub.deliver(message);
    await until(() => acks() == before + 1);
  }

  // Delegation state leaves only through the identity-bound relay
  // (arguments: identity, device, message id, envelope).
  const bound = 'SendReliableIdentityDeviceMessage';

  /// State answers the owner device received so far, decoded.
  Future<List<BotDelegationState>> answers(int from) async {
    final out = <BotDelegationState>[];
    for (final call in hub.calls(bound).skip(from)) {
      if (call[1] != owner.id) continue;
      expect(call[0], owner.id, reason: 'bound to the owner identity');
      final payload = await owner.readPayload(bot.deviceId, call[3] as String);
      if (payload['type'] != botDelegationStateType) continue;
      out.add(BotDelegationState.decode(payload['body'])!);
    }
    return out;
  }

  Future<BotDelegationState> exchange(
    FakeUser from,
    String type,
    String body,
  ) async {
    final before = hub.calls(bound).length;
    await deliver(
      await from.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        to: bot.deviceId,
        extra: {'type': type},
      ),
    );
    await until(() => hub.calls(bound).length > before);
    return (await answers(before)).single;
  }

  Future<String> listBody(
    List<BotGrant> grants,
    int version, {
    FakeUser? by,
  }) async {
    final list = BotDelegationList(
      botId: bot.deviceId,
      ownerId: owner.id,
      version: version,
      issuedAt: DateTime.now().millisecondsSinceEpoch,
      policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
      grants: grants,
    );
    final signed = await signBotDelegation(
      list,
      await (by ?? owner).keys.getSigningKeyPair(),
    );
    return BotDelegationMessage(signed).encode();
  }

  Future<void> say(FakeUser from, String text) async =>
      deliver(await from.messageTo(bot.deviceId, api.botBundle, text));

  test('request, grant, revoke without a restart; a stranger changes '
      'nothing (AC-C1, AC-C2, AC-C6, AC-C11, AC-C15)', () async {
    expect(api.capabilities[bot.deviceId], contains('delegation1'));
    final current = await exchange(
      owner,
      botDelegationRequestType,
      const BotDelegationRequest(
        '11111111-1111-4111-8111-111111111111',
      ).encode(),
    );
    expect(current.status, BotDelegationStatus.current);
    expect(current.requestId, '11111111-1111-4111-8111-111111111111');
    expect(current.mode, BotDelegationMode.legacy);
    expect(current.root.ownerId, owner.id);
    expect(current.root.keyFp, fp);
    expect(current.root.verified, isTrue);
    expect(current.legacy?.staticHandles, ['CT-ROOT-0001', 'CT-STAT-0001']);
    expect(current.deviceId, bot.deviceId);

    // Legacy: X is nobody.
    await say(x, 'hello');
    expect(seen, isEmpty);

    final applied = await exchange(
      owner,
      botDelegationType,
      await listBody([
        BotGrant(
          kind: GranteeKind.identity,
          granteeId: x.id,
          scopes: {BotScope.chat},
        ),
      ], 1),
    );
    expect(applied.status, BotDelegationStatus.applied);
    expect(applied.relay, BotRelayState.published);
    expect(
      api.botPolicies[bot.deviceId]?['ownerIds'],
      [x.id, owner.id]..sort(),
    );
    expect(api.botPolicies[bot.deviceId]?['owners'], isEmpty);

    await say(x, 'now?');
    expect(seen.map((m) => m.text), ['now?']);
    // A handle only in ALLOWED_HANDLES has no access in mode signed.
    await say(staticOwner, 'me too');
    expect(seen.map((m) => m.text), ['now?']);
    // The root owner always.
    await say(owner, 'root');
    expect(seen.map((m) => m.text), ['now?', 'root']);

    // AC-C1: a list signed by somebody else gets no answer, changes nothing.
    final sendsBefore = hub.calls(bound).length;
    await deliver(
      await stranger.messageTo(
        bot.deviceId,
        api.botBundle,
        await listBody(const [], 2, by: stranger),
        to: bot.deviceId,
        extra: {'type': botDelegationType},
      ),
    );
    await bot.spacesIdle;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(hub.calls(bound).length, sendsBefore);
    expect(hub.calls('SendReliableMessage'), isEmpty);
    expect(bot.delegation.list?.version, 1);

    final revoked = await exchange(
      owner,
      botDelegationType,
      await listBody(const [], 2),
    );
    expect(revoked.version, 2);
    await say(x, 'still?');
    expect(seen.map((m) => m.text), ['now?', 'root']);

    // AC-C6: the identity is unchanged, and the list survives a restart;
    // the relay projection is published again at start.
    final handle = bot.handle, id = bot.deviceId;
    await bot.close();
    api.botPolicies.clear();
    hub = FakeHub();
    bot = await startBot();
    expect(bot.handle, handle);
    expect(bot.deviceId, id);
    expect(bot.delegation.list?.version, 2);
    expect(api.botPolicies[bot.deviceId]?['ownerIds'], [owner.id]);
  });

  test('a wrong-key owner list is rejected with bad_signature', () async {
    final answer = await exchange(
      owner,
      botDelegationType,
      await listBody(const [], 1, by: stranger),
    );
    expect(answer.status, BotDelegationStatus.rejected);
    expect(answer.reason, 'bad_signature');
    expect(answer.mode, BotDelegationMode.legacy);
  });

  test('the state reaches the owner\'s devices only through the '
      'identity-bound relay: a companion the server no longer lists gets '
      'nothing, an old server serves the primary only (review 9)', () async {
    final web = await FakeUser.create('8a1d0000-0000-4000-8000-0000000000aa');
    addTearDown(web.close);
    api.keyBundles[web.id] = await web.keyBundle();
    final list = await signedDeviceList(owner, [web], version: 1);
    api.deviceLists[owner.id] = list;
    api.deviceLists[web.id] = list;
    api.capabilities[web.id] = const ['delegation1'];
    api.capabilities[owner.id] = const ['delegation1'];

    Future<void> request(String id) async {
      final before = hub.calls(bound).length;
      await deliver(
        await owner.messageTo(
          bot.deviceId,
          api.botBundle,
          BotDelegationRequest(id).encode(),
          to: bot.deviceId,
          extra: {'type': botDelegationRequestType},
        ),
      );
      // One call per target, refused or not.
      await until(() => hub.calls(bound).length >= before + 2);
      await bot.spacesIdle;
    }

    // Listed companion: both devices, each bound to the owner identity.
    await request('11111111-1111-4111-8111-111111111111');
    final first = hub.calls(bound);
    expect({for (final c in first) c[1]}, {owner.id, web.id});
    expect({for (final c in first) c[0]}, {owner.id});
    expect(hub.silentFlags(bound), everyElement(isTrue));
    final webCall = first.singleWhere((c) => c[1] == web.id);
    final payload = await web.readPayload(bot.deviceId, webCall[3] as String);
    expect(payload['type'], botDelegationStateType);
    expect(hub.calls('SendReliableMessage'), isEmpty);

    // The owner revoked the web; the bot's stored list still names it.
    // The server refuses, and nothing takes the unchecked relay instead.
    hub.failures['${bound}Silent'] = [
      () => Exception('HubException: not_identity_device'),
      () => Exception('HubException: not_identity_device'),
    ];
    await request('22222222-2222-4222-8222-222222222222');
    expect(hub.calls(bound), hasLength(4));
    expect(hub.calls('SendReliableMessage'), isEmpty);
    expect(logs.join('\n'), contains('no longer a device of the owner'));

    // An old server without the method: the primary (it IS the identity)
    // through the plain silent relay, the companion nothing.
    hub.failures['${bound}Silent'] = [
      () => Exception(
        "Failed to invoke '${bound}Silent' due to an error on the server.",
      ),
    ];
    final before = acks();
    hub.deliver(
      await owner.messageTo(
        bot.deviceId,
        api.botBundle,
        const BotDelegationRequest(
          '33333333-3333-4333-8333-333333333333',
        ).encode(),
        to: bot.deviceId,
        extra: {'type': botDelegationRequestType},
      ),
    );
    await until(
      () => acks() == before + 1 && hub.calls('SendReliableMessage').isNotEmpty,
    );
    await bot.spacesIdle;
    expect(hub.calls('SendReliableMessage').single[0], owner.id);
    expect(hub.silentFlags('SendReliableMessage').single, isTrue);
  });
}
