import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:llm_bridge/src/jay_glue.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';
import 'support/fakes.dart';

/// Threads and `ask:` through the REAL runtime (package S18): two threads of
/// one channel run at the same time with separate histories (AC-B8), the
/// reply stays in its thread, and an `ask` message stores only the question
/// (AC-F9) and runs read only (AC-F14).
void main() {
  const groupId = '00000000-0000-4000-8000-0000000000c0';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner;
  late CallTypeBot bot;
  late FakeProvider provider;
  late HistoryStore store;
  final logs = <String>[];

  setUp(() async {
    logs.clear();
    dir = await Directory.systemTemp.createTemp('llm_runtime_threads_test');
    api = await FakeApi.start();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.keyBundles[owner.id] = await owner.keyBundle();
    api.handles['CT-AAAA-0001'] = owner.id;
    hub = FakeHub();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Pepa',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      maxThreadKeysPerGroup: 2,
    );
    api.groups[groupId] = [owner.id, bot.deviceId];
    api.memberFields[owner.id] = {'userHandle': 'CT-AAAA-0001'};
    provider = FakeProvider();
    store = await HistoryStore.open(
      '${dir.path}/bot.store.llm',
      base64Decode(testStoreKey),
      cap: 20,
    );
    final allowed = await resolveAllowedHandles({
      'CT-AAAA-0001',
    }, bot.deviceIdForHandle);
    await runJayGlue(
      bot,
      bridge: LlmBridge(
        provider: provider,
        history: store,
        displayName: 'Pepa',
        systemPrompt: 's',
        progressAfter: Duration.zero,
        log: logs.add,
      ),
      allowedIds: allowed,
      ackReactions: false,
      log: logs.add,
    );
  });

  tearDown(() async {
    await bot.close();
    await owner.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<Map<String, dynamic>> inThread(String root, String body) =>
      owner.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        groupId: groupId,
        extra: {
          'mentions': [bot.deviceId],
          'replyTo': {
            'id': root,
            'senderId': owner.id,
            'preview': 'Root $root',
          },
          'thread': {'v': 1, 'root': root},
        },
      );

  Future<void> untilAsync(Future<bool> Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!await condition()) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('condition never held');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  List<Map<String, dynamic>> fanouts() => [
    for (final c in hub.calls('SendReliableGroupFanout')) {'call': c},
  ];

  test('two threads of one channel run at the same time with separate '
      'histories; replies stay in their thread (AC-B8)', () async {
    final gate = Completer<void>();
    Stream<String> gated(String text) async* {
      await gate.future;
      yield text;
    }

    provider.scripts
      ..add(() => gated('answer'))
      ..add(() => gated('answer'));
    hub.deliver(await inThread('r-1', '@Pepa first thread'));
    hub.deliver(await inThread('r-2', '@Pepa second thread'));
    // Both turns are with the model before either finished.
    await until(() => provider.calls.length == 2);
    gate.complete();
    await until(() => fanouts().length == 2);

    final h1 = [for (final t in await store.history('$groupId#r-1')) t.text];
    final h2 = [for (final t in await store.history('$groupId#r-2')) t.text];
    expect(h1.first, contains('[Thread "Root r-1"'));
    expect(h1.first, contains('first thread'));
    expect(h1.join(), isNot(contains('second thread')));
    expect(h2.first, contains('second thread'));
    expect(await store.history(groupId), isEmpty);

    final roots = <String>{};
    for (final f in fanouts()) {
      final call = f['call'] as List;
      final payload = await owner.readPayload(
        bot.deviceId,
        (call[3] as Map<String, String>)[owner.id]!,
      );
      roots.add((payload['thread'] as Map)['root'] as String);
    }
    expect(roots, {'r-1', 'r-2'});
  });

  test('an ask message: question in the history, excerpt only in that '
      "turn's block, no actions or forms offered (AC-F9, AC-F14)", () async {
    const question = 'What did we decide about pricing?';
    const body =
        '$question\n---\n[History excerpt: 1 message]\n'
        '[#sales 2026-11-28 14:02] Jana: Standard plan stays at 9 EUR.';
    provider.scripts.add(() => answer(['9 EUR.']));
    hub.deliver(
      await owner.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        extra: {
          'ask': {
            'v': 1,
            'question': question,
            'query': 'in:#sales',
            'count': 1,
            'truncated': false,
            'sources': [
              {
                'conversationId': 'b7e20000-0000-4000-8000-000000000001',
                'title': 'sales',
                'count': 1,
              },
            ],
          },
        },
      ),
    );
    await until(() => hub.calls('AcknowledgeMessage').isNotEmpty);
    await until(() => provider.calls.isNotEmpty);
    final call = provider.calls.single;
    expect(call.conversation.last.text, contains('Jana: Standard plan'));
    expect(call.conversation.last.text, endsWith(question));
    expect(call.system, isNot(contains('[form: {JSON}]')));
    await untilAsync(() async => (await store.history(owner.id)).length == 2);
    expect(
      [for (final t in await store.history(owner.id)) t.text],
      [question, '9 EUR.'],
    );
    expect(logs.join('\n'), isNot(contains('Jana')));
  });

  test('a dropped thread key loses its history', () async {
    final roots = ['A', 'B', 'C'];
    for (final root in roots) {
      provider.scripts.add(() => answer(['ok $root']));
      hub.deliver(await inThread(root, '@Pepa hello $root'));
      // Only an IDLE key is dropped: wait until the turn is acknowledged.
      await until(
        () => hub.calls('AcknowledgeMessage').length == roots.indexOf(root) + 1,
      );
    }
    // BOT_MAX_THREAD_KEYS_PER_GROUP=2: the runtime dropped A and told us.
    await untilAsync(() async => (await store.history('$groupId#a')).isEmpty);
    expect(await store.history('$groupId#b'), hasLength(2));
    expect(await store.history('$groupId#c'), hasLength(2));
  });
}
