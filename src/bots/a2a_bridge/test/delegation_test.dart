import 'dart:io';

import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:a2a_bridge/src/jay_glue.dart';
import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';
import 'support/fake_a2a_server.dart';

/// a2a_bridge in delegation mode `signed` (arch-delegation.md 4.2): a
/// grantee with `chat` gets a turn (with 👀 / ✅), the second allowlisted
/// handle has none (AC-C11), and a revocation stops the next message.
void main() {
  late Directory dir;
  late FakeA2aServer server;
  late A2aClient client;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner;
  late FakeUser second;
  late FakeUser x;
  late CallTypeBot bot;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('a2a_delegation_test');
    server = await FakeA2aServer.start();
    server.cards['/.well-known/agent-card.json'] = v1Card('${server.url}/');
    server.onRpc = (_) =>
        ok({'task': v1Task('t', 'TASK_STATE_COMPLETED', text: 'Hello')});
    client = A2aClient(agentUrl: server.url);
    api = await FakeApi.start();
    hub = FakeHub();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    second = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    x = await FakeUser.create('00000000-0000-4000-8000-00000000000c');
    for (final u in [owner, second, x]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
    api.profiles[x.id] = {
      'deviceId': x.id,
      'userHandle': 'CT-XXXX-0003',
      'isBot': false,
    };
    api.handles['CT-AAAA-0001'] = owner.id;
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: (_) {},
      sendRetryDelay: Duration.zero,
    );
    final allowed = {
      owner.id.toLowerCase(): 'CT-AAAA-0001',
      second.id.toLowerCase(): 'CT-BBBB-0002',
    };
    bot.delegation.operator = OperatorAccess(staticOwners: allowed);
    await enrollOwner(bot.delegation, owner, 'CT-AAAA-0001');
    await runJayGlue(
      bot,
      bridge: A2aBridge(
        client: client,
        state: await StateStore.open('${dir.path}/state.json'),
        card: await client.discover(),
        timeout: const Duration(seconds: 5),
        pollInterval: const Duration(milliseconds: 20),
      ),
      allowedIds: allowed,
      log: (_) {},
    );
  });

  tearDown(() async {
    await bot.close();
    for (final u in [owner, second, x]) {
      await u.close();
    }
    await api.close();
    client.close();
    await server.close();
    await dir.delete(recursive: true);
  });

  Future<String> say(FakeUser from, String text) async {
    final before = hub.calls('AcknowledgeMessage').length;
    final m = await from.messageTo(bot.deviceId, api.botBundle, text);
    hub.deliver(m);
    await until(() => hub.calls('AcknowledgeMessage').length == before + 1);
    return m['messageId'] as String;
  }

  Future<List<String>> transcript(FakeUser user) async => [
    for (final call in hub.calls('SendReliableDirectFanout'))
      if ((call[3] as Map<String, String>)[user.id] case final body?)
        switch (await user.readPayload(bot.deviceId, body)) {
          final p when p['type'] == reactionType =>
            'react:${ReactionPayload.decode(p['body'])!.emoji}',
          final p => p['body'] as String,
        },
  ];

  test('legacy: the second allowed handle is answered (AC-C5)', () async {
    await say(second, 'hi');
    expect(server.calls, hasLength(1));
  });

  test('signed: grantee answered with reactions, second handle refused, '
      'revocation stops the grantee', () async {
    await applySignedList(bot.delegation, owner, [
      identityGrant(x.id, {BotScope.chat}),
    ], version: 1);
    await say(x, 'hi');
    expect(server.calls, hasLength(1));
    expect(await transcript(x), ['react:👀', 'Hello', 'react:✅']);

    await say(second, 'me?');
    expect(server.calls, hasLength(1));

    await applySignedList(bot.delegation, owner, const [], version: 2);
    await say(x, 'again');
    expect(server.calls, hasLength(1));
  });
}
