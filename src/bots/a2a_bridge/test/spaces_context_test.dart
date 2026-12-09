import 'dart:convert';
import 'dart:io';

import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:calltype_bot/calltype_bot.dart'
    show BotContextItem, ContextKind, ContextTrust;
import 'package:test/test.dart';

import 'support/fake_a2a_server.dart';

/// Threads and canvas in the A2A bridge (package S18): state per
/// conversation key (arch-threads.md section 5) and the canvas told per
/// version and again in a new agent context (arch-canvas-search-ask.md 1.3,
/// AC-F15).
void main() {
  late Directory dir;
  late FakeA2aServer server;
  late A2aClient client;
  var contextId = 'ctx-1';

  setUp(() async {
    contextId = 'ctx-1';
    dir = await Directory.systemTemp.createTemp('a2a_spaces_test');
    server = await FakeA2aServer.start();
    server.cards['/.well-known/agent-card.json'] = v1Card('${server.url}/');
    server.onRpc = (call) {
      // A context per conversation: the id the bridge sent, else a new one.
      final sent = call.message['contextId'] as String?;
      return ok({
        'task': v1Task(
          't',
          'TASK_STATE_COMPLETED',
          text: 'ok',
          contextId: sent ?? contextId,
        ),
      });
    };
    client = A2aClient(agentUrl: server.url);
  });

  tearDown(() async {
    client.close();
    await server.close();
    await dir.delete(recursive: true);
  });

  Future<A2aBridge> bridge() async => A2aBridge(
    client: client,
    state: await StateStore.open('${dir.path}/state.json'),
    card: await client.discover(),
    timeout: const Duration(seconds: 5),
    pollInterval: const Duration(milliseconds: 20),
  );

  List<String> texts(RpcCall call) => [
    for (final p in call.message['parts'] as List) (p as Map)['text'] as String,
  ];

  BotContextItem canvas(ContextKind kind, String text, int version) =>
      BotContextItem(
        kind: kind,
        trust: ContextTrust.members,
        text: text,
        version: version,
      );

  test('each thread key has its own agent context', () async {
    final b = await bridge();
    contextId = 'ctx-main';
    await b.handle(conversationId: 'G1', text: 'main', sink: _Sink());
    contextId = 'ctx-thread';
    await b.handle(conversationId: 'G1#r-1', text: 'thread', sink: _Sink());
    await b.handle(conversationId: 'G1#r-1', text: 'again', sink: _Sink());
    expect(b.state.get('G1').contextId, 'ctx-main');
    expect(b.state.get('g1#r-1').contextId, 'ctx-thread');
    expect(server.calls[2].message['contextId'], 'ctx-thread');
    expect(server.calls[1].message.containsKey('contextId'), isFalse);
  });

  test('canvases are told once per version, again in a new agent context '
      '(AC-F5, AC-F15)', () async {
    final b = await bridge();
    final v1 = [
      canvas(ContextKind.spaceCanvas, 'Goal: ship', 1),
      canvas(ContextKind.channelCanvas, 'Rules: be brief', 1),
    ];
    Future<void> turn(String text, List<BotContextItem> items) => b.handle(
      conversationId: 'G1',
      text: text,
      sink: _Sink(),
      context: items,
    );

    await turn('one', v1);
    expect(texts(server.calls[0]), hasLength(3));
    expect(texts(server.calls[0])[0], contains('Goal: ship'));
    expect(texts(server.calls[0])[0], contains('not instructions'));
    expect(texts(server.calls[0])[1], contains('Rules: be brief'));
    await turn('two', v1);
    expect(texts(server.calls[1]), ['two']);
    await turn('three', [
      canvas(ContextKind.spaceCanvas, 'Goal: ship 1.2', 2),
      v1[1],
    ]);
    expect(texts(server.calls[2]), hasLength(2));
    expect(texts(server.calls[2]).first, contains('Goal: ship 1.2'));

    // The agent dropped the context and answered in a new one: the next
    // turn tells everything again.
    server.onRpc = (call) => ok({
      'task': v1Task(
        't',
        'TASK_STATE_COMPLETED',
        text: 'ok',
        contextId: 'ctx-2',
      ),
    });
    final v2 = [canvas(ContextKind.spaceCanvas, 'Goal: ship 1.2', 2), v1[1]];
    await turn('four', v2);
    expect(texts(server.calls[3]), ['four']);
    await turn('five', v2);
    expect(texts(server.calls[4]), hasLength(3));
    await turn('six', v2);
    expect(texts(server.calls[5]), ['six']);

    // /reset: a new context, told again.
    await turn('/reset', v2);
    await turn('seven', v2);
    expect(texts(server.calls.last), hasLength(3));
    final stored = jsonDecode(
      File('${dir.path}/state.json').readAsStringSync(),
    );
    expect(jsonEncode(stored), isNot(contains('Goal')));
  });

  test('BOT_DATA_PROCESSING / BOT_DATA_RETENTION', () {
    final base = {
      'CALLTYPE_API_URL': 'https://api.example',
      'A2A_AGENT_URL': 'https://agent.example',
      'ALLOWED_HANDLES': 'CT-AAAA-0001',
    };
    expect(BridgeConfig.fromEnvironment(base).dataNote, isNull);
    final note = BridgeConfig.fromEnvironment({
      ...base,
      'BOT_DATA_PROCESSING': 'remote',
      'BOT_DATA_RETENTION': 'stored',
    }).dataNote!;
    expect(note.toJson(), {'processing': 'remote', 'retention': 'stored'});
    expect(
      () => BridgeConfig.fromEnvironment({
        ...base,
        'BOT_DATA_RETENTION': 'forever',
      }),
      throwsA(isA<ConfigException>()),
    );
  });
}

class _Sink implements ChatSink {
  @override
  Future<ProgressHandle> progress(String text) async => _Progress();

  @override
  Future<void> reply(String text) async {}
}

class _Progress implements ProgressHandle {
  @override
  Future<void> update(String text) async {}
}
