import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// An HTTP adapter that answers from a script (or throws like a socket).
class _Scripted implements HttpClientAdapter {
  _Scripted(this._answer);
  final ResponseBody Function(RequestOptions) _answer;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => _answer(options);

  @override
  void close({bool force = false}) {}
}

/// The steering state machine of arch-steering-model.md 3.2-3.6 without
/// crypto: a fake host records reactions, notices, dispatches and states.
class FakeHost implements RunHost {
  final scopes = <String, Set<BotScope>>{};
  final denied = <String, String>{};
  final reactions = <String>[];
  final notices = <String>[];
  final dispatched = <({RunSubject s, List<RunSubject> merged})>[];
  final acks = <String>[];
  final states = <({String to, BotRunState state, String? device})>[];
  final logs = <String>[];
  final subjects = <String, RunSubject>{};

  @override
  String get botId => '77f00000-0000-4000-8000-000000000077';

  @override
  void log(String line) => logs.add(line);

  /// When set, scopesOf waits for it (a slow lookup racing a run's end).
  Completer<void>? scopesGate;

  @override
  Future<Set<BotScope>> scopesOf(String identity, RunSubject s) async {
    await scopesGate?.future;
    return scopes[identity] ?? const {};
  }

  /// When set, reauthorize waits for it (a slow membership lookup).
  Completer<void>? reauthGate;
  final reauthorized = <String>[];

  @override
  Future<String?> reauthorize(RunSubject s) async {
    reauthorized.add(s.id);
    await reauthGate?.future;
    return denied[s.senderId];
  }

  @override
  void dispatch(RunSubject s, {List<RunSubject> merged = const []}) =>
      dispatched.add((s: s, merged: merged));

  @override
  Future<void> react(RunSubject s, String emoji) async =>
      reactions.add('${s.id}:$emoji');

  @override
  Future<void> notice(RunSubject s, String text) async =>
      notices.add('${s.id}:$text');

  @override
  Future<void> ack(RunSubject s) async => acks.add(s.id);

  @override
  Future<void> sendState(
    String identity,
    BotRunState state, {
    String? device,
  }) async => states.add((to: identity, state: state, device: device));

  @override
  Future<BotRunRights> rightsOf(
    String identity,
    RunSubject s,
    RunHandle? run,
  ) async {
    final sc = scopes[identity] ?? const {};
    return BotRunRights(
      chat: sc.contains(BotScope.chat),
      steer: sc.contains(BotScope.steer),
      stop: run?.initiatorId == identity || sc.contains(BotScope.steer),
      model: sc.contains(BotScope.model),
    );
  }

  @override
  Map<String, dynamic>? serialize(RunSubject s) => {
    'id': s.id,
    'from': s.senderId,
    'key': s.conversationKey,
    // Like the runtime: an `ask:` is stored without its content.
    'text': s.ask ? '' : s.text,
    if (s.ask) 'askLost': true,
  };

  @override
  Future<RunSubject?> restore(Map<String, dynamic> json) async {
    final s = RunSubject(
      id: json['id'] as String,
      senderId: json['from'] as String,
      conversationKey: json['key'] as String,
      conversationId: (json['key'] as String).split('#').first,
      text: json['text'] as String,
      redacted: json['askLost'] == true,
    );
    subjects[s.id] = s;
    return s;
  }

  /// The newest state [identity] got.
  BotRunState? lastFor(String identity) {
    for (final e in states.reversed) {
      if (e.to == identity) return e.state;
    }
    return null;
  }
}

const conv = '91aa0000-0000-4000-8000-000000000091';
const alice = '8a1d0000-0000-4000-8000-00000000000a';
const bob = '8a1d0000-0000-4000-8000-00000000000b';
const carol = '8a1d0000-0000-4000-8000-00000000000c';

var _n = 0;
RunSubject msg(
  String from, {
  String key = conv,
  RunRequest? run,
  DateTime? createdAt,
  String? id,
  bool ask = false,
  String text = '',
}) => RunSubject(
  id: id ?? 'm${_n++}',
  senderId: from,
  conversationKey: key,
  conversationId: key.split('#').first,
  groupId: conv,
  threadRoot: key.contains('#') ? key.split('#').last : null,
  request: run,
  createdAt: createdAt,
  ask: ask,
  text: text,
);

/// A queue file whose writes fail (disk full).
class FailingQueueFile extends RunQueueFile {
  FailingQueueFile(super.store);
  var fail = true;
  @override
  Future<void> write(Map<String, dynamic> value) async {
    if (fail) throw const FileSystemException('disk full');
    return super.write(value);
  }
}

RunRequest req({RunMode? mode, String? runId}) => RunRequest(
  bot: '77f00000-0000-4000-8000-000000000077',
  mode: mode,
  runId: runId,
);

/// A provider stand-in: cancel ends the turn (or not), inject records.
class FakeTurn {
  FakeTurn(
    this.c,
    this.s, {
    this.support = SteerSupport.queue,
    this.stops = true,
    this.cancelable = true,
    this.accept = true,
  });
  final RunCoordinator c;
  final RunSubject s;
  final SteerSupport support;
  final bool stops;
  final bool cancelable;
  final bool accept;
  final injected = <String>[];
  late RunHandle run;
  final _done = Completer<void>();

  RunHandle begin({
    Set<BotScope> scopes = const {BotScope.chat},
    List<RunSubject> merged = const [],
  }) => run = c.begin(
    s,
    RunControl(
      support: support,
      inject: (m) async {
        injected.add(m.id);
        return accept;
      },
      cancel: () async {
        if (!cancelable) throw const RunNotCancelable('no');
        if (stops) Future<void>.delayed(Duration.zero, complete);
      },
    ),
    RunAuthority(
      initiatorId: s.senderId,
      scopes: scopes,
      conversationKey: s.conversationKey,
    ),
    merged: merged,
  );

  /// The handler returns.
  void complete({bool failed = false}) {
    if (_done.isCompleted) return;
    _done.complete();
    c.finish(s, run, failed: failed);
  }
}

void main() {
  late FakeHost host;
  late RunCoordinator c;

  RunCoordinator make({
    int maxQueued = 10,
    Duration kill = const Duration(milliseconds: 50),
    Duration detach = const Duration(milliseconds: 100),
    Duration coalesce = Duration.zero,
    RunQueueFile? file,
  }) => RunCoordinator(
    host: host,
    policy: BusyPolicy(maxQueued: maxQueued),
    killTimeout: kill,
    detachAfter: detach,
    coalesce: coalesce,
    file: file,
  );

  setUp(() {
    host = FakeHost();
    host.scopes[alice] = {BotScope.chat, BotScope.steer, BotScope.model};
    host.scopes[bob] = {BotScope.chat};
    c = make();
  });

  tearDown(() => c.close());

  Future<FakeTurn> started(
    String from, {
    SteerSupport support = SteerSupport.queue,
    bool stops = true,
    bool cancelable = true,
    bool accept = true,
    String key = conv,
    Set<BotScope> scopes = const {BotScope.chat},
  }) async {
    final s = msg(from, key: key);
    expect(await c.admit(s), AdmitDecision.start);
    final t = FakeTurn(
      c,
      s,
      support: support,
      stops: stops,
      cancelable: cancelable,
      accept: accept,
    );
    t.begin(scopes: scopes);
    return t;
  }

  group('ask: turns stay standalone and read-only', () {
    test('an ask: is never steered into a native run', () async {
      final t = await started(alice, support: SteerSupport.native);
      final a = msg(alice, ask: true, text: 'q\n---\nexcerpt');
      expect(await c.admit(a), AdmitDecision.handled);
      expect(t.injected, isEmpty);
      expect(host.reactions, ['${a.id}:⏳']);
      t.complete();
      await Future<void>.delayed(Duration.zero);
      expect(host.dispatched.single.s, a);
      expect(host.dispatched.single.merged, isEmpty);
    });

    test('an ask: never restarts a run as a merged turn', () async {
      final t = await started(alice, support: SteerSupport.restart);
      await c.admit(msg(alice, ask: true));
      expect(t.run.phase, BotRunPhase.running);
      expect(host.reactions.single, endsWith('⏳'));
    });

    test('an ordinary message never merges into a running ask:', () async {
      final a = msg(alice, ask: true);
      expect(await c.admit(a), AdmitDecision.start);
      final t = FakeTurn(c, a, support: SteerSupport.restart)..begin();
      final m2 = msg(alice);
      await c.admit(m2);
      expect(t.run.phase, BotRunPhase.running);
      expect(host.reactions, ['${m2.id}:⏳']);
      final n = FakeTurn(c, a, support: SteerSupport.native)..begin();
      await c.admit(msg(alice));
      expect(n.injected, isEmpty);
    });
  });

  group('busy decision (3.2)', () {
    test('idle key: the message starts; unaffected by other keys', () async {
      await started(alice);
      expect(await c.admit(msg(bob, key: '$conv#root1')), AdmitDecision.start);
    });

    test('native: the initiator steers, 🧭, no second run (AC-E1)', () async {
      final t = await started(alice, support: SteerSupport.native);
      final m2 = msg(alice);
      expect(await c.admit(m2), AdmitDecision.handled);
      expect(t.injected, [m2.id]);
      expect(host.reactions, ['${m2.id}:🧭']);
      expect(t.run.steered, [m2]);
      expect(host.dispatched, isEmpty);
      t.complete();
      await c.flush();
      final r = host.lastFor(alice)!.results;
      expect(r.map((e) => e.outcome), everyElement(BotMessageOutcome.done));
    });

    test('native refused by the provider: queued instead', () async {
      final t = await started(
        alice,
        support: SteerSupport.native,
        accept: false,
      );
      final m2 = msg(alice);
      await c.admit(m2);
      expect(host.reactions, ['${m2.id}:⏳']);
      t.complete();
      await Future<void>.delayed(Duration.zero);
      expect(host.dispatched.single.s, m2);
    });

    test(
      'queue provider: ⏳, runs after the first, nothing dropped (AC-E2)',
      () async {
        final t = await started(alice);
        final m2 = msg(alice), m3 = msg(alice);
        await c.admit(m2);
        await c.admit(m3);
        expect(host.reactions, ['${m2.id}:⏳', '${m3.id}:⏳']);
        expect(host.acks, [m2.id, m3.id]);
        await c.flush();
        final q = host.lastFor(alice)!;
        expect(q.queued, 2);
        expect(q.results.map((r) => r.position), [null, 1, 2]);
        t.complete();
        await Future<void>.delayed(Duration.zero);
        expect(host.dispatched.map((d) => d.s), [m2]);
        // m3 waits until m2's turn ends.
        final t2 = FakeTurn(c, m2)..begin();
        t2.complete();
        await Future<void>.delayed(Duration.zero);
        expect(host.dispatched.map((d) => d.s), [m2, m3]);
      },
    );

    test(
      'restart: the initiator without side effects merges M1 + M2',
      () async {
        final t = await started(alice, support: SteerSupport.restart);
        final m2 = msg(alice);
        await c.admit(m2);
        expect(host.reactions, ['${m2.id}:🧭']);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(t.run.cancelReason, CancelReason.restart);
        expect(host.dispatched.single.s, m2);
        expect(host.dispatched.single.merged, [t.s]);
      },
    );

    test('restart while a mutation is in flight: queued, and no mutation '
        'starts once a restart was reserved', () async {
      final t = await started(alice, support: SteerSupport.restart);
      final call = Completer<void>();
      final action = t.run.mutating('send', () => call.future);
      final m2 = msg(alice);
      await c.admit(m2);
      // The call may still commit: the prompt must not be answered again.
      expect(t.run.cancelReason, isNull);
      expect(c.queued(conv), 1);
      call.complete();
      await action;
      t.complete();

      // Without anything in flight the restart is reserved at once: the
      // run refuses a mutation that starts while the queue is written.
      await c.close();
      c = make();
      final t2 = FakeTurn(c, msg(alice), support: SteerSupport.restart)
        ..begin();
      final admitting = c.admit(msg(alice));
      expect(
        () => t2.run.mutating('send', () async {}),
        throwsA(isA<BotRunStopped>()),
      );
      await admitting;
      expect(t2.run.cancelReason, CancelReason.restart);
    });

    test('restart after a side effect: queued', () async {
      final t = await started(alice, support: SteerSupport.restart);
      t.run.markSideEffect();
      await c.admit(msg(alice));
      expect(host.reactions.single, endsWith('⏳'));
      expect(t.run.phase, BotRunPhase.running);
    });

    test(
      'restart by somebody else with steer: queued (initiator only)',
      () async {
        final t = await started(bob, support: SteerSupport.restart);
        await c.admit(msg(alice));
        expect(host.reactions.single, endsWith('⏳'));
        expect(t.run.phase, BotRunPhase.running);
      },
    );

    test('no steer scope: queued, also with mode interrupt (AC-E3)', () async {
      final t = await started(alice, support: SteerSupport.native);
      final m2 = msg(bob, run: req(mode: RunMode.interrupt));
      await c.admit(m2);
      expect(t.injected, isEmpty);
      expect(host.reactions, ['${m2.id}:⏳']);
      expect(t.run.phase, BotRunPhase.running);
    });

    test('steer scope covering the run: injected', () async {
      final t = await started(bob, support: SteerSupport.native);
      final m2 = msg(alice);
      await c.admit(m2);
      expect(t.injected, [m2.id]);
    });

    test(
      'authority rule: fewer privileged scopes = own turn (AC-E12)',
      () async {
        final t = await started(
          bob,
          support: SteerSupport.native,
          scopes: {BotScope.chat, BotScope.actions},
        );
        await c.admit(msg(alice));
        expect(t.injected, isEmpty);
        expect(host.reactions.single, endsWith('⏳'));
        host.scopes[alice] = {...host.scopes[alice]!, BotScope.actions};
        final m3 = msg(alice);
        await c.admit(m3);
        expect(t.injected, [m3.id]);
      },
    );

    test(
      'interrupt by the initiator: R ends, M2 next, ahead of the queue',
      () async {
        final t = await started(alice);
        final waiting = msg(bob);
        await c.admit(waiting);
        final m2 = msg(alice, run: req(mode: RunMode.interrupt));
        await c.admit(m2);
        await t.run.ended;
        expect(t.run.outcome, BotRunOutcome.stopped);
        expect(t.run.cancelReason, CancelReason.interrupt);
        await Future<void>.delayed(Duration.zero);
        expect(host.dispatched.first.s, m2);
      },
    );

    test('mode queue while steerable: queued', () async {
      final t = await started(alice, support: SteerSupport.native);
      await c.admit(msg(alice, run: req(mode: RunMode.queue)));
      expect(t.injected, isEmpty);
    });

    test('queue full: refused with the notice', () async {
      await c.close();
      c = make(maxQueued: 1);
      await started(alice);
      await c.admit(msg(bob));
      final m3 = msg(bob);
      await c.admit(m3);
      expect(host.reactions.last, '${m3.id}:❌');
      expect(host.notices.single, '${m3.id}:${RunTexts.queueFull}');
      await c.flush();
      final r = host.lastFor(bob)!.results.last;
      expect(r.outcome, BotMessageOutcome.refused);
      expect(r.reason, BotRunReason.queueFull);
    });
  });

  group('run ids (AC-E11)', () {
    test(
      'a steer for an ended run is an ordinary message (stale_run)',
      () async {
        final t = await started(alice, support: SteerSupport.native);
        final m2 = msg(alice, run: req(runId: 'aaaaaaaa1111'));
        await c.admit(m2);
        expect(t.injected, isEmpty);
        await c.flush();
        final r = host.lastFor(alice)!.results.last;
        expect(r.outcome, BotMessageOutcome.queued);
        expect(r.reason, BotRunReason.staleRun);
      },
    );

    test(
      'an interrupt naming an ended run never cancels the successor',
      () async {
        final t = await started(alice);
        await c.admit(
          msg(
            alice,
            run: req(mode: RunMode.interrupt, runId: 'oldrun000001'),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(t.run.phase, BotRunPhase.running);
      },
    );

    test(
      '/stop with an old run id: already_ended, successor untouched',
      () async {
        final t = await started(alice);
        final r = await c.stop(msg(alice), runId: 'oldrun000001');
        expect(r.result, StopResult.alreadyEnded);
        expect(t.run.phase, BotRunPhase.running);
      },
    );

    test(
      'a typed /stop older than the start minus 2 minutes is late',
      () async {
        final t = await started(alice);
        final late = await c.stop(
          msg(
            alice,
            createdAt: DateTime.now().subtract(const Duration(minutes: 3)),
          ),
        );
        expect(late.result, StopResult.alreadyEnded);
        expect(t.run.phase, BotRunPhase.running);
        final fresh = await c.stop(msg(alice, createdAt: DateTime.now()));
        expect(fresh.result, StopResult.stopped);
      },
    );
  });

  group('stop (3.4, AC-E4)', () {
    test('stopped within the kill timeout; queue kept; next starts', () async {
      final t = await started(alice);
      final m2 = msg(bob);
      await c.admit(m2);
      final r = await c.stop(msg(alice), runId: t.run.id);
      expect(r.result, StopResult.stopped);
      expect(t.run.outcome, BotRunOutcome.stopped);
      await Future<void>.delayed(Duration.zero);
      expect(host.dispatched.single.s, m2);
    });

    test('/stop all also drops the queue', () async {
      final t = await started(alice);
      final m2 = msg(bob);
      await c.admit(m2);
      final r = await c.stop(msg(alice), all: true, runId: t.run.id);
      expect(r.result, StopResult.stopped);
      expect(c.queued(conv), 0);
      await Future<void>.delayed(Duration.zero);
      expect(host.dispatched, isEmpty);
      await c.flush();
      expect(host.lastFor(bob)!.results.last.reason, BotRunReason.stopAll);
    });

    test('a late /stop all never clears a successor\'s queue', () async {
      host.scopes[bob] = {BotScope.chat, BotScope.steer};
      final t = await started(alice);
      final waiting = msg(carol, id: 'next');
      host.scopes[carol] = {BotScope.chat};
      await c.admit(waiting);
      host.scopesGate = Completer<void>();
      final stopping = c.stop(msg(bob), all: true);
      // The run ends while bob's scopes are read.
      t.complete();
      await Future<void>.delayed(Duration.zero);
      host.scopesGate!.complete();
      final r = await stopping;
      expect(r.result, StopResult.alreadyEnded);
      expect(host.dispatched.single.s, waiting);
      expect(host.reactions, isNot(contains('next:❌')));
    });

    test('a backend that does not stop: stop_failed, then detached', () async {
      final t = await started(alice, stops: false);
      final r = await c.stop(msg(alice), runId: t.run.id);
      expect(r.result, StopResult.stopFailed);
      expect(t.run.outcome, BotRunOutcome.stopFailed);
      expect(c.current(conv), same(t.run));
      await t.run.detached;
      expect(t.run.outcome, BotRunOutcome.detached);
    });

    test('a backend that ends late stays stop_failed, never stopped', () async {
      final t = await started(alice, stops: false);
      expect(
        (await c.stop(msg(alice), runId: t.run.id)).result,
        StopResult.stopFailed,
      );
      t.complete();
      expect(t.run.outcome, BotRunOutcome.stopFailed);
    });

    test('not cancelable (A2A): stop_failed at once', () async {
      final t = await started(alice, cancelable: false);
      final r = await c.stop(msg(alice), runId: t.run.id);
      expect(r.result, StopResult.stopFailed);
    });

    test('detachOnCancel (Hermes without stop): detached', () async {
      final s = msg(alice);
      await c.admit(s);
      late RunHandle run;
      run = c.begin(
        s,
        RunControl(
          support: SteerSupport.queue,
          detachOnCancel: true,
          cancel: () async => Future<void>.delayed(
            Duration.zero,
            () => c.finish(s, run, failed: false),
          ),
        ),
        RunAuthority(
          initiatorId: alice,
          scopes: const {},
          conversationKey: conv,
        ),
      );
      final r = await c.stop(msg(alice), runId: run.id);
      expect(r.result, StopResult.detached);
    });

    test('permission: initiator or steer scope; others not allowed', () async {
      final t = await started(alice);
      final r = await c.stop(msg(bob), runId: t.run.id);
      expect(r.result, StopResult.notAllowed);
      expect(t.run.phase, BotRunPhase.running);
      final t2 = await started(bob, key: '$conv#t2');
      final r2 = await c.stop(msg(alice, key: '$conv#t2'), runId: t2.run.id);
      expect(r2.result, StopResult.stopped);
    });

    test(
      'race: completion first -> already_ended, run reported done',
      () async {
        final t = await started(alice);
        t.complete();
        final r = await c.stop(msg(alice), runId: t.run.id);
        expect(r.result, StopResult.alreadyEnded);
        expect(t.run.outcome, BotRunOutcome.done);
      },
    );

    test(
      'race: cancel first -> stopped, a later completion changes nothing',
      () async {
        final t = await started(alice, stops: false);
        final pending = c.stop(msg(alice), runId: t.run.id);
        expect(t.run.phase, BotRunPhase.stopping);
        t.complete();
        expect((await pending).result, StopResult.stopped);
        expect(t.run.outcome, BotRunOutcome.stopped);
        expect(t.run.acceptsOutput, isFalse);
      },
    );

    test('ambiguous tool outcome: unknown with the method (AC-E15)', () async {
      final t = await started(alice, stops: false);
      final call = Completer<void>();
      final action = t.run.mutating('restart_service', () => call.future);
      final r = c.stop(msg(alice), runId: t.run.id);
      await Future<void>.delayed(Duration.zero);
      t.complete();
      await r;
      expect(t.run.sideEffects, BotRunSideEffects.unknown);
      expect(t.run.ambiguousMethod, 'restart_service');
      expect(
        () => t.run.mutating('second', () async {}),
        throwsA(isA<BotRunStopped>()),
      );
      call.complete();
      await action;
    });

    test('side effects some / none', () async {
      final t = await started(alice);
      expect(t.run.sideEffects, BotRunSideEffects.none);
      await t.run.mutating('send', () async {});
      expect(t.run.sideEffects, BotRunSideEffects.some);
    });
  });

  group('dequeue re-authorization (3.6, AC-E13)', () {
    test(
      'sender left while queued: dropped with the reason, next starts',
      () async {
        final t = await started(alice);
        final b = msg(bob), a = msg(alice);
        await c.admit(b);
        await c.admit(a);
        host.denied[bob] = BotRunReason.leftConversation;
        t.complete();
        await Future<void>.delayed(Duration.zero);
        expect(host.dispatched.single.s, a);
        expect(host.reactions, contains('${b.id}:❌'));
        expect(host.notices.single, '${b.id}:${RunTexts.dropped}');
        await c.flush();
        final r = host.lastFor(bob)!.results.last;
        expect(r.outcome, BotMessageOutcome.dropped);
        expect(r.reason, BotRunReason.leftConversation);
      },
    );

    test('revoked initiator while running: the run is cancelled', () async {
      final t = await started(bob);
      await c.reevaluate((run) async => false);
      await t.run.ended;
      expect(t.run.cancelReason, CancelReason.revoked);
    });
  });

  group('run state (2.3)', () {
    test('recipients: initiator, queued senders, queriers; bound 20', () async {
      final t = await started(alice);
      await c.admit(msg(bob));
      await c.query(carol, 'dev-c', msg(carol));
      expect(c.recipients(conv), [alice, bob, carol]);
      for (var i = 0; i < 25; i++) {
        await c.query('id-$i', 'd', msg('id-$i'));
      }
      expect(c.recipients(conv), hasLength(maxRunStateRecipients));
      expect(c.recipients(conv).take(3), [alice, bob, carol]);
      t.complete();
    });

    test('results only carry the recipient\'s own messages', () async {
      await started(alice);
      await c.admit(msg(bob));
      await c.flush();
      expect(host.lastFor(alice)!.results.map((r) => r.outcome), [
        BotMessageOutcome.started,
      ]);
      expect(host.lastFor(bob)!.results.map((r) => r.outcome), [
        BotMessageOutcome.queued,
      ]);
      expect(host.lastFor(bob)!.run!.initiator, alice);
    });

    test('coalesced to one state per second per recipient', () async {
      await c.close();
      c = make(coalesce: const Duration(milliseconds: 300));
      await started(alice);
      for (var i = 0; i < 4; i++) {
        await c.admit(msg(alice));
      }
      await c.flush();
      final sent = host.states.where((e) => e.to == alice).toList();
      expect(sent.length, lessThanOrEqualTo(2));
      expect(sent.last.state.queued, 4);
      final seqs = [for (final e in sent) e.state.seq];
      expect(seqs, orderedEquals([...seqs]..sort()));
    });

    test('query: answered when idle (carries you), rate limited', () async {
      expect(await c.query(carol, 'dev-c', msg(carol)), isTrue);
      final s = host.states.single;
      expect(s.device, 'dev-c');
      expect(s.state.run, isNull);
      expect(s.state.you.chat, isFalse);
      for (var i = 0; i < 5; i++) {
        await c.query(carol, 'dev-c', msg(carol));
      }
      expect(await c.query(carol, 'dev-c', msg(carol)), isFalse);
    });

    test('thread keys have independent run states (AC-E10)', () async {
      final a = await started(alice, key: '$conv#r1');
      await c.admit(msg(bob, key: '$conv#r2'));
      expect(c.current('$conv#r2'), isNull);
      expect(c.current('$conv#r1'), same(a.run));
      await c.flush();
      final s = host.lastFor(alice)!;
      expect(s.threadRoot, 'r1');
    });

    test('a state encodes within 4 KiB with 10 results', () async {
      await started(alice);
      for (var i = 0; i < 10; i++) {
        await c.admit(msg(alice));
      }
      await c.flush();
      final s = host.lastFor(alice)!;
      expect(s.results.length, 10);
      expect(BotRunState.decode(s.encode()), isNotNull);
    });
  });

  group('durable queue (5, AC-E7)', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('run_queue_test');
    });
    tearDown(() async {
      // The store may still flush a queue file right after a test ends;
      // retry instead of failing on "Directory not empty".
      for (var i = 0; i < 20; i++) {
        try {
          await dir.delete(recursive: true);
          return;
        } on FileSystemException {
          if (!dir.existsSync()) return;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    });

    Future<RunQueueFile> open() async => RunQueueFile(
      await EncryptedFileStore.open(
        '${dir.path}/bot.store.queue',
        Uint8List(32),
      ),
    );

    test('a queued ask: is acked only after its turn and its excerpt never '
        'reaches the file; a restart asks the sender to ask again', () async {
      await c.close();
      c = make(file: await open());
      await started(alice);
      final a = msg(bob, id: 'ask1', ask: true, text: 'q\n---\nSECRET');
      await c.admit(a);
      expect(host.acks, isNot(contains('ask1')));
      await c.close();
      final raw = await (await open()).read();
      expect(jsonEncode(raw), isNot(contains('SECRET')));

      host = FakeHost();
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(host.dispatched, isEmpty);
      // Nothing is sent before the runtime connected; the coordinator
      // keeps holding the message until its sender was told.
      expect(host.reactions, isEmpty);
      expect(host.notices, isEmpty);
      expect(c.holds('ask1'), isTrue);
      await c.announceLost();
      expect(host.reactions, ['ask1:❌']);
      expect(host.notices, ['ask1:${RunTexts.askLost}']);
      expect(host.acks, ['ask1']);
      expect(c.holds('ask1'), isFalse);
    });

    test('two mutations in flight: the marker survives the cleanup of the '
        'one that fails', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      final never = Completer<void>();
      final began = Completer<void>();
      unawaited(
        q1.run.mutating('spaces.members.remove', () {
          began.complete();
          return never.future;
        }),
      );
      // Durable BEFORE the call runs: it has not started synchronously.
      expect(began.isCompleted, isFalse);
      await began.future;
      expect(jsonEncode(await (await open()).read()), contains('inFlight'));
      await expectLater(
        q1.run.mutating('channels.update', () async => throw StateError('x')),
        throwsStateError,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(q1.run.inFlight, 'spaces.members.remove');
      // The process dies while the first call is still in flight.
      await c.close();
      expect(jsonEncode(await (await open()).read()), contains('inFlight'));

      final h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched, isEmpty);
      expect(h.notices.single, contains(RunTexts.restartFailed));
    });

    test('startup gate: restore dispatches and announces nothing; resume '
        'does, and a new message waits behind the recovered ones', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      await c.admit(msg(bob, id: 'q2'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      await q1.run.mutating('reply', () async {});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // The process dies: q1 running with a side effect, q2 queued.
      await c.close();

      final h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.restore();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // The hub is not connected yet: nothing runs, nothing is sent.
      expect(h.dispatched, isEmpty);
      expect(h.reauthorized, isEmpty);
      expect(h.reactions, isEmpty);
      expect(h.notices, isEmpty);
      expect(c.holds('q2'), isTrue);
      // The key is busy with the recovered turn: a message that arrives
      // right after the connection cannot start ahead of it.
      expect(await c.admit(msg(alice, id: 'new')), AdmitDecision.handled);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(h.dispatched, isEmpty);

      await c.resume();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(h.dispatched.single.s.id, 'q2');
      expect(h.reactions, contains('q1:❌'));
      expect(
        h.notices.where((n) => n.startsWith('q1:${RunTexts.restartFailed}')),
        hasLength(1),
      );
      // Opening the gate twice changes nothing.
      await c.resume();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(h.dispatched, hasLength(1));
    });

    test('a reply that failed after it was submitted stays uncertain: the '
        'marker is kept and a restart never runs the turn again', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      await expectLater(
        q1.run.mutating('reply', () async {
          // The send routine reports the relay boundary, then the hub
          // call fails (a dropped connection: stored or not, unknown).
          MutationFlight.current!.submitted('reply-0');
          throw StateError('connection closed');
        }),
        throwsStateError,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(q1.run.inFlight, 'reply');
      expect(q1.run.ambiguousMethod, 'reply');
      expect(q1.run.sideEffects, BotRunSideEffects.unknown);
      // The process dies before the turn ends.
      await c.close();
      expect(jsonEncode(await (await open()).read()), contains('inFlight'));

      final h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched, isEmpty, reason: 'no second answer');
      expect(h.notices.single, contains(RunTexts.ambiguous('reply')));
    });

    test('an uncertain reply is settled by a later accepted attempt with '
        'the same message id', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      await expectLater(
        q1.run.mutating('reply', () async {
          MutationFlight.current!.submitted('reply-0');
          throw StateError('connection closed');
        }),
        throwsStateError,
      );
      expect(q1.run.sideEffects, BotRunSideEffects.unknown);
      await q1.run.mutating('reply', () async {
        MutationFlight.current!
          ..submitted('reply-0')
          ..accepted('reply-0');
      });
      expect(q1.run.inFlight, isNull);
      expect(q1.run.sideEffects, BotRunSideEffects.some);
      // The process ends in order: the last write is on disk.
      await c.close();
      final raw = jsonEncode(await (await open()).read());
      expect(raw, isNot(contains('inFlight')));
      expect(raw, contains('"sideEffects":true'));
    });

    test('accepted by the relay, then a local step throws: recorded as a '
        'side effect; a failure before the relay leaves none', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      // Never reached the relay (a lookup or the encryption failed).
      await expectLater(
        q1.run.mutating('reply', () async => throw StateError('no session')),
        throwsStateError,
      );
      expect(q1.run.inFlight, isNull);
      expect(q1.run.sideEffects, BotRunSideEffects.none);
      // Stored by the relay, then the bot's own bookkeeping fails.
      await expectLater(
        q1.run.mutating('reply', () async {
          MutationFlight.current!
            ..submitted('reply-0')
            ..accepted('reply-0');
          throw StateError('database is locked');
        }),
        throwsStateError,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(q1.run.inFlight, isNull);
      expect(q1.run.sideEffects, BotRunSideEffects.some);
      await c.close();

      final h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched, isEmpty);
      expect(h.notices.single, startsWith('q1:${RunTexts.restartFailed}'));
    });

    // The API boundary (MutationBoundary on the HTTP client): every
    // changing request of a mutation is a step of its own.
    Dio api(ResponseBody Function(RequestOptions) answer) {
      final dio = Dio(BaseOptions(baseUrl: 'http://api.test'))
        ..httpClientAdapter = _Scripted(answer);
      MutationBoundary.attach(dio);
      return dio;
    }

    ResponseBody status(int code) => ResponseBody.fromString(
      '{}',
      code,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

    test('API steps: a created group followed by a refused step is a side '
        'effect; refused requests and reads alone leave none', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      final dio = api(
        (o) => status(
          o.method == 'GET'
              ? 200
              : o.path == '/groups'
              ? 200
              : 403,
        ),
      );
      // Only a read went through, then the call failed.
      await expectLater(
        q1.run.mutating('topic.set', () async {
          await dio.get<dynamic>('/groups/g');
          throw StateError('not a group');
        }),
        throwsStateError,
      );
      // The server refused the only changing request.
      await expectLater(
        q1.run.mutating('topic.set', () => dio.put<dynamic>('/groups/g/topic')),
        throwsA(isA<DioException>()),
      );
      expect(q1.run.inFlight, isNull);
      expect(q1.run.sideEffects, BotRunSideEffects.none);
      // The group is created, the next request of the same call refused.
      await expectLater(
        q1.run.mutating('groups.create', () async {
          await dio.post<dynamic>('/groups');
          await dio.put<dynamic>('/groups/g/topic');
        }),
        throwsA(isA<DioException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(q1.run.inFlight, isNull);
      expect(q1.run.sideEffects, BotRunSideEffects.some);
      // The process dies later in the turn.
      await c.close();
      final raw = jsonEncode(await (await open()).read());
      expect(raw, isNot(contains('inFlight')));
      expect(raw, contains('"sideEffects":true'));

      final h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched, isEmpty, reason: 'no second groups.create');
      expect(
        h.notices.single,
        'q1:${RunTexts.restartFailed} ${RunTexts.sideEffects}',
      );
    });

    for (final (name, answer)
        in <(String, ResponseBody Function(RequestOptions))>[
          ('a 5xx answer', (o) => status(o.path == '/groups' ? 200 : 502)),
          (
            'a connection lost after the request left',
            (o) => o.path == '/groups'
                ? status(200)
                : throw const SocketException('connection reset'),
          ),
        ]) {
      test('API steps: $name leaves that step uncertain although another '
          'step of the call was accepted; the marker stays and a restart '
          'never runs the turn again', () async {
        await c.close();
        c = make(file: await open());
        final t = await started(alice);
        await c.admit(msg(bob, id: 'q1'));
        t.complete();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
        final dio = api(answer);
        await expectLater(
          q1.run.mutating('groups.create', () async {
            await dio.post<dynamic>('/groups');
            await dio.put<dynamic>('/groups/g/topic');
          }),
          throwsA(isA<DioException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(q1.run.inFlight, 'groups.create');
        expect(q1.run.sideEffects, BotRunSideEffects.unknown);
        await c.close();
        expect(jsonEncode(await (await open()).read()), contains('inFlight'));

        final h = FakeHost();
        host = h;
        c = make(file: await open());
        await c.replay();
        await Future<void>.delayed(Duration.zero);
        expect(h.dispatched, isEmpty);
        expect(h.notices.single, contains(RunTexts.ambiguous('groups.create')));
      });
    }

    test('API steps: a request replayed by another interceptor (the 401 '
        'retry reuses its options) is one step, settled by the final '
        'answer', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      var calls = 0;
      final dio = Dio(
        BaseOptions(baseUrl: 'http://api.test'),
      )..httpClientAdapter = _Scripted((o) => status(calls++ == 0 ? 401 : 200));
      // Like ApiClient's auth interceptor: installed before the boundary.
      dio.interceptors.add(
        InterceptorsWrapper(
          onError: (e, handler) async {
            if (e.response?.statusCode != 401) return handler.next(e);
            handler.resolve(await dio.fetch<dynamic>(e.requestOptions));
          },
        ),
      );
      MutationBoundary.attach(dio);
      await q1.run.mutating('groups.create', () async {
        await dio.post<dynamic>('/groups');
        // A later local step fails: the replayed request must count.
        expect(calls, 2);
      });
      await expectLater(
        q1.run.mutating('groups.leave', () async {
          calls = 0;
          await dio.post<dynamic>('/groups');
          throw StateError('local bookkeeping');
        }),
        throwsStateError,
      );
      expect(q1.run.inFlight, isNull, reason: 'the 401 attempt is not open');
      expect(q1.run.sideEffects, BotRunSideEffects.some);
    });

    test('the head stays in the file while it is re-authorized, although '
        'another conversation writes the file meanwhile', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      host.reauthGate = Completer<void>();
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(host.reauthorized, ['q1']);
      // Another key queues a message: the file is rebuilt from memory.
      const other = '91aa0000-0000-4000-8000-0000000000ff';
      await started(carol, key: other);
      await c.admit(msg(carol, id: 'o1', key: other));
      final raw = jsonEncode(await (await open()).read());
      expect(raw, contains('"q1"'), reason: 'acknowledged, not yet running');
      // Still busy: a new message cannot start ahead of the head.
      expect(await c.admit(msg(alice, id: 'late')), AdmitDecision.handled);
      // A second wake-up does not take the same head twice.
      host.reauthGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(host.dispatched.map((d) => d.s.id), ['q1']);
      expect(host.reauthorized.where((id) => id == 'q1'), hasLength(1));
    });

    test('a restart merge is recovered as separate turns, each '
        're-authorized under its own sender', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(alice, id: 'm1', text: 'first'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // m1 runs as a restart-capable turn and is steered by m2.
      final m1 = FakeTurn(
        c,
        host.dispatched.single.s,
        support: SteerSupport.restart,
        stops: false,
      )..begin();
      expect(m1.s.id, 'm1');
      await c.admit(msg(alice, id: 'm2', text: 'second'));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(m1.run.cancelReason, CancelReason.restart);
      // The process dies: m1 is still `running`, m2 waits with merge [m1].
      await c.close();
      expect(jsonEncode(await (await open()).read()), contains('merge'));

      var h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // m1 once (not twice), alone, re-authorized; m2 after it, alone.
      expect(h.dispatched.map((d) => (d.s.id, d.merged.length)), [('m1', 0)]);
      expect(h.reauthorized, ['m1']);
      await c.close();

      // The sender lost access while the bot was down: nothing runs.
      h = FakeHost()..denied[alice] = BotRunReason.notAllowed;
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(h.dispatched, isEmpty);
      expect(h.reauthorized, containsAll(['m1', 'm2']));
      expect(h.notices, hasLength(2));
    });

    test('a failed queue write is never acknowledged; the message still '
        'runs from memory', () async {
      await c.close();
      final store = await EncryptedFileStore.open(
        '${dir.path}/bot.store.queue',
        Uint8List(32),
      );
      final file = FailingQueueFile(store);
      c = make(file: file);
      final t = await started(alice);
      final m2 = msg(alice, id: 'q1');
      await c.admit(m2);
      expect(host.acks, isEmpty);
      expect(host.logs.join('\n'), contains('kept in memory only'));
      t.complete();
      await Future<void>.delayed(Duration.zero);
      expect(host.dispatched.single.s, m2);
    });

    test('a mutation in flight at a crash is never run again', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      final never = Completer<void>();
      unawaited(q1.run.mutating('spaces.members.remove', () => never.future));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // The process dies while the call is in flight.
      await c.close();

      final h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched, isEmpty);
      expect(h.reactions, contains('q1:❌'));
      expect(h.notices.single, contains('spaces.members.remove'));
    });

    test(
      'restart replays each queued message in order as its own run',
      () async {
        await c.close();
        c = make(file: await open());
        final t = await started(alice);
        await c.admit(msg(bob, id: 'q1'));
        await c.admit(msg(alice, id: 'q2'));
        expect(t.run.phase, BotRunPhase.running);
        // The process dies here: a new coordinator reads the file.
        await c.close();
        host = FakeHost();
        c = make(file: await open());
        await c.replay();
        await Future<void>.delayed(Duration.zero);
        expect(host.dispatched.map((d) => (d.s.id, d.s.senderId)), [
          ('q1', bob),
        ]);
        final t1 = FakeTurn(c, host.dispatched.single.s)..begin();
        expect(t1.run.initiatorId, bob);
        t1.complete();
        await Future<void>.delayed(Duration.zero);
        expect(host.dispatched.last.s.id, 'q2');
        expect(host.dispatched.last.s.senderId, alice);
      },
    );

    test('the run in progress: back to the head without side effects, '
        'failed with them', () async {
      await c.close();
      c = make(file: await open());
      final t = await started(alice);
      await c.admit(msg(bob, id: 'q1'));
      await c.admit(msg(bob, id: 'q2'));
      t.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final q1 = FakeTurn(c, host.dispatched.single.s)..begin();
      expect(q1.s.id, 'q1');
      await c.close();

      // Restart without side effects: q1 runs again, first.
      var h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched.single.s.id, 'q1');
      final again = FakeTurn(c, h.dispatched.single.s)..begin();
      await again.run.mutating('reply', () async {});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await c.close();

      // Restart with side effects: q1 is not run again; its sender learns.
      h = FakeHost();
      host = h;
      c = make(file: await open());
      await c.replay();
      await Future<void>.delayed(Duration.zero);
      expect(h.dispatched.single.s.id, 'q2');
      expect(h.reactions, contains('q1:❌'));
      expect(h.notices.single, startsWith('q1:${RunTexts.restartFailed}'));
      await c.flush();
      final failed = h.states
          .firstWhere((e) => e.to == bob && e.state.run != null)
          .state
          .run!;
      expect(failed.outcome, BotRunOutcome.failed);
      expect(failed.sideEffects, BotRunSideEffects.some);
    });
  });

  group('commands', () {
    test('parseStopCommand', () {
      expect(parseStopCommand('/stop')?.all, isFalse);
      expect(parseStopCommand(' /STOP all ')?.all, isTrue);
      expect(parseStopCommand('/stop@CT-BOT1-0001')?.all, isFalse);
      expect(parseStopCommand('/stopper'), isNull);
      expect(parseStopCommand('please /stop'), isNull);
    });

    test('Stop button ids', () {
      expect(runIdOfStopButton('run:stop:abcd1234efgh'), 'abcd1234efgh');
      expect(runIdOfStopButton('run:stop:BAD'), isNull);
      expect(runIdOfStopButton('other'), isNull);
    });
  });
}
