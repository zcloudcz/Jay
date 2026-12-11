import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

import 'support/fakes.dart';

/// A named action is a mutation of its run (arch-steering-model.md 3.6):
/// the process launch is the boundary. These tests drive the real bridge,
/// the real [ActionRunner] and the real [RunCoordinator] with its durable
/// queue file; only the process and the model are fakes.

/// A process whose pipes and exit the test controls.
class _FakeProcess implements Process {
  final out = StreamController<List<int>>();
  final err = StreamController<List<int>>();
  final exit = Completer<int>();
  final kills = <ProcessSignal>[];

  @override
  Stream<List<int>> get stdout => out.stream;
  @override
  Stream<List<int>> get stderr => err.stream;
  @override
  IOSink get stdin =>
      IOSink(StreamController<List<int>>()..stream.drain<void>());
  @override
  Future<int> get exitCode => exit.future;
  @override
  int get pid => 4242;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    return true;
  }

  /// Ends like a command that printed [text] and exited with [code].
  void finish(int code, [String text = '']) {
    if (text.isNotEmpty) out.add(utf8.encode(text));
    out.close();
    err.close();
    exit.complete(code);
  }
}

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
  late FakeProvider provider;
  late HistoryStore history;

  /// What the launcher was asked to start, and what it answers with.
  final launches = <String>[];
  late Future<Process> Function() onLaunch;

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
    text: 'restart it',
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

  ActionRunner runner() => ActionRunner(
    parseActions('restart=systemctl --user restart hermes-gateway'),
    timeout: const Duration(seconds: 5),
    workDir: '${dir.path}/work',
    launcher: ModelLauncher(
      starter:
          (
            executable,
            arguments, {
            workingDirectory,
            environment,
            includeParentEnvironment = true,
          }) {
            launches.add([executable, ...arguments].join(' '));
            return onLaunch();
          },
    ),
  );

  LlmBridge bridge() => LlmBridge(
    provider: provider,
    history: history,
    displayName: 'Pepa',
    systemPrompt: 'You are Pepa.',
    timeout: const Duration(seconds: 5),
    progressAfter: const Duration(seconds: 5),
    editInterval: const Duration(milliseconds: 10),
    actions: runner(),
    sleep: (_) async {},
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

  /// The model's turn of [run]: it asks for the action.
  Future<TurnOutcome> turn(RunHandle run) => bridge().handle(
    conversationId: _conv,
    text: 'restart it',
    sink: FakeSink(),
    actionsAllowed: true,
    control: TurnControl(mutating: run.mutating),
  );

  /// The process dies; a new one reads the queue file.
  Future<void> crashAndRecover() async {
    await c.close();
    host = _Host();
    c = await coordinator();
    await c.replay();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('action_mutation_test');
    host = _Host();
    c = await coordinator();
    provider = FakeProvider();
    history = await HistoryStore.open(
      '${dir.path}/bot.store.llm',
      Uint8List.fromList(List.filled(32, 1)),
      cap: 20,
    );
    launches.clear();
  });
  tearDown(() async {
    await c.close();
    await dir.delete(recursive: true);
  });

  test('launched, output collection throws, crash: recovery never runs the '
      'command again and reports the unknown outcome', () async {
    final process = _FakeProcess();
    onLaunch = () async {
      // The pipe breaks while the command is still running.
      scheduleMicrotask(
        () => process.out.addError(const FileSystemException('broken pipe')),
      );
      return process;
    };
    provider.scripts.add(() => answer(['[action: restart]']));
    final run = await durableRun();

    await turn(run).then<void>((_) {}, onError: (Object _) {});
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(launches, hasLength(1));
    // Nobody saw the exit: the step is open, the marker stays.
    expect(run.inFlight, 'restart');
    expect(run.sideEffects, BotRunSideEffects.unknown);
    expect(run.ambiguousMethod, 'restart');
    expect(process.kills, isNotEmpty, reason: 'not left running');

    await crashAndRecover();
    expect(host.dispatched, isEmpty, reason: 'the turn is not run again');
    expect(launches, hasLength(1), reason: 'the command ran once');
    expect(host.reactions, contains('q1:❌'));
    expect(
      host.notices.single,
      'q1:${RunTexts.restartFailed} ${RunTexts.ambiguous('restart')}',
    );
  });

  test('crash while the launched command is still running: never run '
      'again', () async {
    final process = _FakeProcess();
    onLaunch = () async => process;
    provider.scripts.add(() => answer(['[action: restart]']));
    final run = await durableRun();

    unawaited(turn(run).then<void>((_) {}, onError: (Object _) {}));
    while (launches.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(run.inFlight, 'restart');

    await crashAndRecover();
    expect(host.dispatched, isEmpty);
    expect(launches, hasLength(1));
    expect(host.notices.single, contains(RunTexts.ambiguous('restart')));
    process.finish(0);
  });

  test('a command that failed to launch leaves no mark: the recovered turn '
      'runs and may launch it', () async {
    onLaunch = () =>
        throw const ProcessException('systemctl', [], 'No such file', 2);
    provider.scripts
      ..add(() => answer(['[action: restart]']))
      ..add(() async* {
        // The process dies before the turn finishes.
        await Completer<void>().future;
      });
    final run = await durableRun();

    unawaited(turn(run).then<void>((_) {}, onError: (Object _) {}));
    while (provider.calls.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(launches, hasLength(1));
    // The model was told that nothing ran.
    expect(
      provider.calls[1].conversation.last.text,
      contains('[action: restart] not run: cannot start systemctl'),
    );
    expect(run.inFlight, isNull);
    expect(run.sideEffects, BotRunSideEffects.none);

    await crashAndRecover();
    expect(host.notices, isEmpty);
    expect(host.dispatched.single.id, 'q1', reason: 'the turn is retried');
    final again = begin(host.dispatched.single);
    final process = _FakeProcess();
    onLaunch = () async {
      scheduleMicrotask(() => process.finish(0, 'restarted'));
      return process;
    };
    provider.scripts
      ..add(() => answer(['[action: restart]']))
      ..add(() => answer(['Done.']));
    final outcome = await turn(again);
    expect(outcome.failed, isFalse);
    expect(launches, hasLength(2));
    expect(again.inFlight, isNull);
    expect(again.sideEffects, BotRunSideEffects.some);
  });

  test('an observed exit settles the step: a side effect, no open '
      'question; a crash later in the turn does not run it again', () async {
    final process = _FakeProcess();
    onLaunch = () async {
      scheduleMicrotask(() => process.finish(3, 'failed to restart'));
      return process;
    };
    provider.scripts
      ..add(() => answer(['[action: restart]']))
      ..add(() async* {
        await Completer<void>().future;
      });
    final run = await durableRun();

    unawaited(turn(run).then<void>((_) {}, onError: (Object _) {}));
    while (provider.calls.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
      provider.calls[1].conversation.last.text,
      contains('[action: restart] exit code 3\nfailed to restart'),
    );
    expect(run.inFlight, isNull);
    expect(run.sideEffects, BotRunSideEffects.some);
    expect(process.kills, isEmpty);

    await crashAndRecover();
    expect(host.dispatched, isEmpty);
    expect(launches, hasLength(1));
    expect(
      host.notices.single,
      'q1:${RunTexts.restartFailed} ${RunTexts.sideEffects}',
    );
  });
}
