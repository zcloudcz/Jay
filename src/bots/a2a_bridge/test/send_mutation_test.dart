import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'support/fake_a2a_server.dart';

/// The A2A SendMessage is a mutation of its run (arch-steering-model.md
/// 3.6). These tests drive the real bridge, the real client against a fake
/// agent over HTTP, and the real [RunCoordinator] with its durable queue
/// file; a "crash" closes the coordinator and a new one reads the file.

/// The durable queue only needs ids and the route back.
class _Host implements RunHost {
  final dispatched = <RunSubject>[];
  final notices = <String>[];
  final reactions = <String>[];

  @override
  String get botId => '77f00000-0000-4000-8000-000000000077';
  @override
  void log(String line) {}
  @override
  Future<Set<BotScope>> scopesOf(String identity, RunSubject s) async => {
    BotScope.chat,
  };
  @override
  Future<String?> reauthorize(RunSubject s) async => null;
  @override
  void dispatch(RunSubject s, {List<RunSubject> merged = const []}) =>
      dispatched.add(s);
  @override
  Future<void> react(RunSubject s, String emoji) async =>
      reactions.add('${s.id}:$emoji');
  @override
  Future<void> notice(RunSubject s, String text) async =>
      notices.add('${s.id}:$text');
  @override
  Future<void> ack(RunSubject s) async {}
  @override
  Future<void> sendState(
    String identity,
    BotRunState state, {
    String? device,
  }) async {}
  @override
  Future<BotRunRights> rightsOf(
    String identity,
    RunSubject s,
    RunHandle? run,
  ) async =>
      const BotRunRights(chat: true, steer: false, stop: true, model: false);
  @override
  Map<String, dynamic>? serialize(RunSubject s) => {
    'id': s.id,
    'from': s.senderId,
    'key': s.conversationKey,
    'text': s.text,
  };
  @override
  Future<RunSubject?> restore(Map<String, dynamic> json) async => RunSubject(
    id: json['id'] as String,
    senderId: json['from'] as String,
    conversationKey: json['key'] as String,
    conversationId: json['key'] as String,
    text: json['text'] as String,
  );
}

const _conv = '91aa0000-0000-4000-8000-000000000091';
const _owner = '8a1d0000-0000-4000-8000-00000000000a';

void main() {
  late Directory dir;
  late _Host host;
  late RunCoordinator c;
  late FakeA2aServer server;
  late A2aClient client;
  late A2aBridge bridge;

  /// The SendMessage texts the agent received, and its answer to each.
  late List<String> received;
  late FutureOr<FakeReply> Function(RpcCall call) onSend;

  Future<RunQueueFile> openQueue() async => RunQueueFile(
    await EncryptedFileStore.open('${dir.path}/bot.store.queue', Uint8List(32)),
  );

  Future<RunCoordinator> coordinator() async => RunCoordinator(
    host: host,
    policy: BusyPolicy(maxQueued: 10),
    killTimeout: const Duration(milliseconds: 50),
    detachAfter: const Duration(milliseconds: 100),
    coalesce: Duration.zero,
    file: await openQueue(),
  );

  RunSubject msg(String id) => RunSubject(
    id: id,
    senderId: _owner,
    conversationKey: _conv,
    conversationId: _conv,
    text: 'deploy it',
  );

  RunHandle begin(RunSubject s) => c.begin(
    s,
    RunControl(support: SteerSupport.queue, cancel: () async {}),
    RunAuthority(
      initiatorId: s.senderId,
      scopes: const {BotScope.chat},
      conversationKey: s.conversationKey,
    ),
  );

  /// A durable turn in progress: only a message that went through the
  /// queue has a record on disk, so one turn runs ahead of it.
  Future<RunHandle> durableRun() async {
    final first = msg('m0');
    expect(await c.admit(first), AdmitDecision.start);
    final r0 = begin(first);
    await c.admit(msg('q1'));
    c.finish(first, r0, failed: false);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return begin(host.dispatched.single);
  }

  /// The bridge's turn of [run].
  Future<bool> turn(RunHandle run, FakeSink sink) => bridge.handle(
    conversationId: _conv,
    text: 'deploy it',
    sink: sink,
    mutating: run.mutating,
  );

  /// The process dies; a new one reads the queue file.
  Future<void> crashAndRecover() async {
    await c.close();
    host = _Host();
    c = await coordinator();
    await c.replay();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  Future<void> until(bool Function() test) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!test()) {
      if (DateTime.now().isAfter(end)) fail('condition not reached');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('a2a_send_mutation_test');
    host = _Host();
    c = await coordinator();
    received = [];
    server = await FakeA2aServer.start();
    server.cards['/.well-known/agent-card.json'] = v1Card('${server.url}/');
    server.onRpc = (call) async {
      switch (call.method) {
        case 'SendMessage':
          received.add(
            ((call.message['parts'] as List).last as Map)['text'] as String,
          );
          return onSend(call);
        case 'GetTask':
          // The deployment never finishes within a test.
          return ok(v1Task(call.params['id'] as String, 'TASK_STATE_WORKING'));
      }
      return rpcError(-32601);
    };
    client = A2aClient(agentUrl: server.url);
    bridge = A2aBridge(
      client: client,
      state: await StateStore.open('${dir.path}/state.json'),
      card: await client.discover(),
      timeout: const Duration(seconds: 20),
      pollInterval: const Duration(milliseconds: 10),
    );
  });
  tearDown(() async {
    await c.close();
    client.close();
    await server.close();
    await dir.delete(recursive: true);
  });

  test('crash while the agent holds the instruction and has not answered: '
      'the marker was on disk before the RPC, recovery never sends it '
      'again and tells the sender', () async {
    final hold = Completer<void>();
    addTearDown(hold.complete);
    onSend = (_) async {
      await hold.future;
      return ok({'task': v1Task('t1', 'TASK_STATE_WORKING')});
    };
    final run = await durableRun();

    unawaited(turn(run, FakeSink()).then<void>((_) {}, onError: (Object _) {}));
    await until(() => received.isNotEmpty);
    expect(run.inFlight, sendMutation);

    await crashAndRecover();
    expect(host.dispatched, isEmpty, reason: 'the turn is not run again');
    expect(received, hasLength(1), reason: 'the agent got it once');
    expect(host.reactions, contains('q1:❌'));
    expect(
      host.notices.single,
      'q1:${RunTexts.restartFailed} ${RunTexts.ambiguous(sendMutation)}',
    );
  });

  test('the agent accepted (a working task), crash while it is polled: an '
      'accepted send is a side effect, never sent again', () async {
    onSend = (_) => ok({'task': v1Task('t1', 'TASK_STATE_WORKING')});
    final run = await durableRun();

    unawaited(turn(run, FakeSink()).then<void>((_) {}, onError: (Object _) {}));
    await until(() => server.calls.any((c) => c.method == 'GetTask'));
    expect(run.inFlight, isNull, reason: 'the answer settled the step');
    expect(run.sideEffects, BotRunSideEffects.some);

    await crashAndRecover();
    expect(host.dispatched, isEmpty);
    expect(received, hasLength(1));
    expect(
      host.notices.single,
      'q1:${RunTexts.restartFailed} ${RunTexts.sideEffects}',
    );
  });

  test('the send fails after submission (a 502 in front of the agent): the '
      'marker stays as uncertain for the rest of the turn, and a crash '
      'later does not send again', () async {
    onSend = (_) => const FakeReply(502, 'bad gateway');
    final run = await durableRun();
    final sink = FakeSink();

    expect(await turn(run, sink), isTrue);
    expect(sink.events.single, 'reply:${BridgeTexts.unreachable}');
    expect(run.inFlight, sendMutation, reason: 'kept: the outcome is open');
    expect(run.sideEffects, BotRunSideEffects.unknown);
    expect(run.ambiguousMethod, sendMutation);

    await crashAndRecover();
    expect(host.dispatched, isEmpty);
    expect(received, hasLength(1));
    expect(host.notices.single, contains(RunTexts.ambiguous(sendMutation)));
  });

  test('an answer that refuses the message leaves no mark: the recovered '
      'turn runs and sends', () async {
    onSend = (_) => const FakeReply(401, {'error': 'no'});
    final run = await durableRun();

    expect(await turn(run, FakeSink()), isTrue);
    expect(run.inFlight, isNull);
    expect(run.sideEffects, BotRunSideEffects.none);

    await crashAndRecover();
    expect(host.notices, isEmpty);
    expect(host.dispatched.single.id, 'q1', reason: 'the turn is retried');
    onSend = (_) =>
        ok({'task': v1Task('t9', 'TASK_STATE_COMPLETED', text: 'done')});
    final again = begin(host.dispatched.single);
    final sink = FakeSink();
    expect(await turn(again, sink), isFalse);
    expect(received, hasLength(2));
    expect(sink.events.single, 'reply:done');
    expect(again.inFlight, isNull);
    expect(again.sideEffects, BotRunSideEffects.some);
  });

  test('an agent that was never reached leaves no mark', () async {
    onSend = (_) => fail('not reached');
    final run = await durableRun();
    await server.close();

    expect(await turn(run, FakeSink()), isTrue);
    expect(run.inFlight, isNull);
    expect(run.sideEffects, BotRunSideEffects.none);
  });

  test('a refused task id is settled before the message goes out as a new '
      'task; that second send is guarded too', () async {
    await bridge.state.set(
      _conv,
      const ConversationState(contextId: 'c1', taskId: 'old'),
    );
    final hold = Completer<void>();
    addTearDown(hold.complete);
    onSend = (call) async {
      if (call.message['taskId'] == 'old') return rpcError(-32001, 'gone');
      await hold.future;
      return ok({'task': v1Task('t2', 'TASK_STATE_WORKING')});
    };
    final run = await durableRun();

    unawaited(turn(run, FakeSink()).then<void>((_) {}, onError: (Object _) {}));
    await until(() => received.length == 2);
    expect(run.inFlight, sendMutation);

    await crashAndRecover();
    expect(host.dispatched, isEmpty);
    expect(received, hasLength(2));
    expect(host.notices.single, contains(RunTexts.ambiguous(sendMutation)));
  });
}
