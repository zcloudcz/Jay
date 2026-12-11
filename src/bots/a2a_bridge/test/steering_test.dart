import 'dart:async';
import 'dart:io';

import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:a2a_bridge/src/jay_glue.dart';
import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';
import 'support/fake_a2a_server.dart';

/// Queue mode and the CancelTask stop path through the real runtime
/// (arch-steering-model.md 3.3, 3.4, 6): queue, `stopped`, `stop_failed`
/// for an agent that cannot cancel, `detached` while the send is in flight.
void main() {
  late Directory dir;
  late FakeA2aServer server;
  late A2aClient client;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner;
  late CallTypeBot bot;
  late List<String> logs;

  // The agent: SendMessage answers a working task per text ("t1", "t2"...)
  // unless [blockSend] holds it; GetTask reports working until [done] holds
  // the id; CancelTask cancels unless [notCancelable].
  late Set<String> done;
  late Set<String> canceled;
  late bool notCancelable;
  Completer<void>? blockSend;
  late List<String> sent;

  String textOf(RpcCall c) =>
      ((c.message['parts'] as List).last as Map)['text'] as String;

  setUp(() async {
    logs = [];
    done = {};
    canceled = {};
    notCancelable = false;
    blockSend = null;
    sent = [];
    dir = await Directory.systemTemp.createTemp('a2a_steering_test');
    server = await FakeA2aServer.start();
    server.cards['/.well-known/agent-card.json'] = v1Card('${server.url}/');
    server.onRpc = (call) async {
      switch (call.method) {
        case 'SendMessage':
          sent.add(textOf(call));
          final id = 't${sent.length}';
          await blockSend?.future;
          return ok({'task': v1Task(id, 'TASK_STATE_WORKING')});
        case 'GetTask':
          final id = call.params['id'] as String;
          if (canceled.contains(id)) {
            return ok(v1Task(id, 'TASK_STATE_CANCELED'));
          }
          return ok(
            done.contains(id)
                ? v1Task(id, 'TASK_STATE_COMPLETED', text: 'answer $id')
                : v1Task(id, 'TASK_STATE_WORKING'),
          );
        case 'CancelTask':
          final id = call.params['id'] as String;
          if (notCancelable) return rpcError(-32002, 'Task not cancelable');
          canceled.add(id);
          return ok(v1Task(id, 'TASK_STATE_CANCELED'));
      }
      return rpcError(-32601);
    };
    client = A2aClient(agentUrl: server.url);
    api = await FakeApi.start();
    hub = FakeHub();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.keyBundles[owner.id] = await owner.keyBundle();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      preKeyCheckInterval: Duration.zero,
    );
    final bridge = A2aBridge(
      client: client,
      state: await StateStore.open('${dir.path}/state.json'),
      card: await client.discover(),
      timeout: const Duration(seconds: 20),
      pollInterval: const Duration(milliseconds: 20),
      log: logs.add,
    );
    await runJayGlue(
      bot,
      bridge: bridge,
      allowedIds: {owner.id.toLowerCase(): 'CT-AAAA-0001'},
      ackReactions: false,
      runTimings: const RunTimings(
        killTimeout: Duration(milliseconds: 300),
        detachAfter: Duration(milliseconds: 600),
        coalesce: Duration.zero,
      ),
      log: logs.add,
    );
  });

  tearDown(() async {
    if (blockSend != null && !blockSend!.isCompleted) blockSend!.complete();
    done.addAll(['t1', 't2', 't3']);
    await bot.close();
    await owner.close();
    await api.close();
    client.close();
    await server.close();
    await dir.delete(recursive: true);
  });

  Future<void> say(String text) async {
    hub.deliver(await owner.messageTo(bot.deviceId, api.botBundle, text));
  }

  // WHY not `sent.length == 1`: the fake agent counts the message before
  // its HTTP answer reaches the bridge, and a `/stop` in that window is the
  // in-flight case (`detached`, no CancelTask). The first GetTask proves the
  // bridge holds the task id, so the stop is a real cancel.
  Future<void> taskKnown() =>
      until(() => server.calls.any((c) => c.method == 'GetTask'));

  var read = 0;
  final texts = <String>[];
  Future<List<String>> inbox() async {
    final calls = hub.calls('SendReliableDirectFanout');
    for (; read < calls.length; read++) {
      final p = await owner.readPayload(
        bot.deviceId,
        (calls[read][3] as Map<String, String>)[owner.id]!,
      );
      if (p['type'] == 'text') texts.add(p['body'] as String);
    }
    return texts;
  }

  setUp(() {
    read = 0;
    texts.clear();
  });

  test('publishes /stop in the menu and queue + stop as run options', () {
    final menu = api.botCommands[bot.deviceId] as Map;
    expect([
      for (final c in menu['commands'] as List) (c as Map)['command'],
    ], contains('stop'));
    final options = api.botRunOptions[bot.deviceId]!;
    expect(options['steer'], 'queue');
    expect(options['stop'], isTrue);
    expect(options['models'] ?? const [], isEmpty);
  });

  test(
    'queue: a message during a task waits and becomes the next task',
    () async {
      await say('long job');
      await until(() => sent.length == 1);
      await say('second');
      await until(() => bot.runs.queued(owner.id) == 1);
      expect(sent, hasLength(1), reason: 'the agent gets nothing meanwhile');
      done.add('t1');
      await until(() => sent.length == 2);
      expect(sent.last, 'second');
      done.add('t2');
      await until(
        () => logs.where((l) => l.contains('ended: done')).length == 2,
      );
    },
  );

  test('/stop: CancelTask, the run ends stopped, no answer, marked', () async {
    await say('long job');
    await taskKnown();
    await say('/stop');
    await until(() => logs.any((l) => l.contains('ended: stopped')));
    expect(
      server.calls.where((c) => c.method == 'CancelTask').single.params['id'],
      't1',
    );
    final all = await inbox();
    expect(all.where((t) => t.startsWith('answer')), isEmpty);
    // The agent had accepted the instruction before the stop: the send is
    // a side effect of the run (3.6), and the stop says so.
    expect(all, contains('${RunTexts.stopped} ${RunTexts.sideEffects}'));
    expect(sent, hasLength(1), reason: '/stop is no agent turn');
  });

  test(
    'an agent that cannot cancel: stop_failed, the task keeps running',
    () async {
      notCancelable = true;
      await say('long job');
      await taskKnown();
      await say('/stop');
      await until(() => logs.any((l) => l.contains('cannot be cancelled')));
      await untilAsync(
        () async => (await inbox()).contains(
          '${RunTexts.stopFailed} ${RunTexts.sideEffects}',
        ),
      );
      done.add('t1');
      await until(() => logs.any((l) => l.contains(' ended: ')));
      expect(logs.any((l) => l.contains('ended: done')), isFalse);
    },
  );

  test('stop while the send is still in flight: detached, the late task is '
      'dropped', () async {
    blockSend = Completer<void>();
    await say('long job');
    await until(() => sent.length == 1);
    await say('/stop');
    await until(() => logs.any((l) => l.contains('ended: detached')));
    blockSend!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.calls.where((c) => c.method == 'CancelTask'), isEmpty);
    expect(server.calls.where((c) => c.method == 'GetTask'), isEmpty);
  });
}

Future<void> untilAsync(Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition never held');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
