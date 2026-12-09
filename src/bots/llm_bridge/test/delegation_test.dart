import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:llm_bridge/src/jay_glue.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';
import 'support/fakes.dart';

/// The LLM bridge in delegation mode `signed` (arch-delegation.md 4.2):
/// scopes replace the owner checks for turns, actions and forms, revocation
/// needs no restart, ALLOWED_HANDLES beyond the root owner grant nothing,
/// and the public 1:1 mode follows `policy.publicDm`.
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner; // root owner
  late FakeUser second; // second ALLOWED_HANDLES entry
  late FakeUser x; // grantee
  late CallTypeBot bot;
  late FakeProvider provider;
  late HistoryStore store;
  late _Runner runner;
  final logs = <String>[];

  Future<void> start({bool publicDm = false}) async {
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Pepa',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    store = await HistoryStore.open(
      '${dir.path}/bot.store.llm',
      base64Decode(testStoreKey),
      cap: 20,
    );
    final allowed = await resolveAllowedHandles({
      'CT-AAAA-0001',
      'CT-SSSS-0002',
    }, bot.deviceIdForHandle);
    bot.delegation.operator = OperatorAccess(
      staticOwners: allowed,
      groupMembers: true,
      publicDm: publicDm,
    );
    await enrollOwner(bot.delegation, owner, 'CT-AAAA-0001');
    await runJayGlue(
      bot,
      bridge: LlmBridge(
        provider: provider,
        history: store,
        displayName: 'Pepa',
        systemPrompt: 's',
        progressAfter: Duration.zero,
        mediaDir: '${dir.path}/bot.store.media',
        actions: runner,
      ),
      allowedIds: allowed,
      ackReactions: false,
      publicDm: publicDm
          ? PublicDmLimiter(rate: 5, daily: 50, botRate: 1)
          : null,
      log: logs.add,
    );
  }

  setUp(() async {
    logs.clear();
    dir = await Directory.systemTemp.createTemp('llm_delegation_test');
    api = await FakeApi.start();
    hub = FakeHub();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    second = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    x = await FakeUser.create('00000000-0000-4000-8000-00000000000c');
    for (final u in [owner, second, x]) {
      api.keyBundles[u.id] = await u.keyBundle();
      api.profiles[u.id] = {
        'deviceId': u.id,
        'userHandle': 'CT-${u.id.substring(u.id.length - 4)}-0000',
        'isBot': false,
      };
    }
    api.handles['CT-AAAA-0001'] = owner.id;
    api.handles['CT-SSSS-0002'] = second.id;
    provider = FakeProvider();
    runner = _Runner();
  });

  tearDown(() async {
    await bot.close();
    for (final u in [owner, second, x]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  int acks() => hub.calls('AcknowledgeMessage').length;

  Future<void> say(FakeUser from, String text) async {
    final before = acks();
    hub.deliver(await from.messageTo(bot.deviceId, api.botBundle, text));
    await until(() => acks() == before + 1);
  }

  Future<List<String>> repliesTo(FakeUser user) async => [
    for (final call in hub.calls('SendReliableDirectFanout'))
      if ((call[3] as Map<String, String>)[user.id] case final body?)
        await user.read(bot.deviceId, body),
  ];

  test(
    'legacy: the second allowed handle is an owner, X is nobody (AC-C5)',
    () async {
      await start();
      provider.scripts.add(() => answer(['hi']));
      await say(second, 'hello');
      expect(provider.calls, hasLength(1));
      await say(x, 'me?');
      expect(provider.calls, hasLength(1));
    },
  );

  test('signed: chat for X starts turns without a restart, but no action; '
      'the second allowed handle has no access; revocation stops X '
      '(AC-C2, AC-C3, AC-C11)', () async {
    await start();
    await applySignedList(bot.delegation, owner, [
      identityGrant(x.id, {BotScope.chat}),
    ], version: 1);
    provider.scripts.add(() => answer(['[action: status]']));
    await say(x, 'stav?');
    expect(provider.calls, hasLength(1));
    expect(provider.calls.single.system, isNot(contains('Actions:')));
    expect(runner.ran, isEmpty);

    await say(second, 'me?');
    expect(provider.calls, hasLength(1));

    // `actions` granted: the same person may now trigger one.
    await applySignedList(bot.delegation, owner, [
      identityGrant(x.id, {BotScope.chat, BotScope.actions}),
    ], version: 2);
    provider.scripts
      ..add(() => answer(['[action: status]']))
      ..add(() => answer(['done']));
    await say(x, 'again');
    await until(() => runner.ran.isNotEmpty);
    expect(runner.ran, ['status']);

    await applySignedList(bot.delegation, owner, const [], version: 3);
    final calls = provider.calls.length;
    await say(x, 'still?');
    expect(provider.calls.length, calls);
  });

  test(
    'signed: a grantee without chat gets the notice once, no turn',
    () async {
      await start();
      await applySignedList(bot.delegation, owner, [
        identityGrant(x.id, {BotScope.steer}),
      ], version: 1);
      await say(x, 'one');
      await say(x, 'two');
      expect(provider.calls, isEmpty);
      expect(await repliesTo(x), [notAllowedNotice]);
    },
  );

  test('public bot: strangers only while policy.publicDm is on', () async {
    await start(publicDm: true);
    await applySignedList(bot.delegation, owner, const [], version: 1);
    await say(x, 'hi');
    expect(provider.calls, isEmpty);
    await applySignedList(
      bot.delegation,
      owner,
      const [],
      version: 2,
      publicDm: true,
    );
    provider.scripts.add(() => answer(['hello stranger']));
    await say(x, 'hi again');
    expect(provider.calls, hasLength(1));
    expect(api.botPolicies[bot.deviceId]?['mode'], 'open');
  });
}

class _Runner extends ActionRunner {
  _Runner() : super(parseActions('status=fake-status'));

  final ran = <String>[];

  @override
  Future<ActionResult> run(String name) async {
    ran.add(name);
    return ActionResult(name: name, exitCode: 0, output: 'active');
  }
}
