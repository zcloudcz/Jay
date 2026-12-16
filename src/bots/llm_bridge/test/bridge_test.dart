import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart' show ackDirectiveHint;
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

import 'support/fakes.dart';

void main() {
  late Directory dir;
  late FakeProvider provider;
  late HistoryStore store;
  final key = base64Decode(base64Encode(List.filled(32, 1)));
  final sleeps = <Duration>[];

  Future<HistoryStore> openStore({int cap = 20}) =>
      HistoryStore.open('${dir.path}/bot.store.llm', key, cap: cap);

  LlmBridge bridge({
    Duration timeout = const Duration(seconds: 5),
    Duration progressAfter = Duration.zero,
    Duration editInterval = const Duration(milliseconds: 20),
    int maxEdits = 30,
    bool retryRateLimit = true,
    LlmProvider? use,
    ActionRunner? actions,
    int actionSteps = 3,
  }) => LlmBridge(
    provider: use ?? provider,
    retryRateLimit: retryRateLimit,
    actions: actions,
    actionSteps: actionSteps,
    history: store,
    displayName: 'Pepa',
    systemPrompt: 'You are Pepa.',
    timeout: timeout,
    progressAfter: progressAfter,
    editInterval: editInterval,
    maxProgressEdits: maxEdits,
    sleep: (d) async => sleeps.add(d),
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('llm_bridge_test');
    provider = FakeProvider();
    store = await openStore();
    sleeps.clear();
  });
  tearDown(() => dir.delete(recursive: true));

  test('answer is posted and both turns are remembered', () async {
    provider.scripts.add(() => answer(['Ahoj', ', Martine.']));
    final sink = FakeSink();
    await bridge().handle(conversationId: 'C1', text: 'Ahoj', sink: sink);
    expect(sink.texts, ['Ahoj, Martine.']);
    expect(provider.calls.single.system, 'You are Pepa.\n\n$ackDirectiveHint');
    expect(provider.calls.single.conversation, [const ChatTurn.user('Ahoj')]);
    expect(await store.history('c1'), [
      const ChatTurn.user('Ahoj'),
      const ChatTurn.assistant('Ahoj, Martine.'),
    ]);
  });

  group('reaction directive (spec 2026-11-11-bot-ack-reactions)', () {
    test('a plain answer: no reaction, not failed', () async {
      provider.scripts.add(() => answer(['Ahoj']));
      final sink = FakeSink();
      final r = await bridge().handle(
        conversationId: 'C1',
        text: 'Ahoj',
        sink: sink,
      );
      expect(r, (reaction: null, failed: false));
      expect(sink.texts, ['Ahoj']);
    });

    test('directive + text: stripped, emoji returned', () async {
      provider.scripts.add(() => answer(['[react: 🎉]\n', 'Hotovo.']));
      final sink = FakeSink();
      final r = await bridge().handle(
        conversationId: 'C1',
        text: 'nasaď to',
        sink: sink,
      );
      expect(r, (reaction: '🎉', failed: false));
      expect(sink.texts, ['Hotovo.']);
      expect(
        (await store.history('c1')).last,
        const ChatTurn.assistant('Hotovo.'),
      );
    });

    test(
      'reaction only: no text message, remembered as the directive',
      () async {
        provider.scripts.add(() => answer(['[react:👍]']));
        final sink = FakeSink();
        final r = await bridge().handle(
          conversationId: 'C1',
          text: 'díky',
          sink: sink,
        );
        expect(r, (reaction: '👍', failed: false));
        expect(sink.messages, isEmpty);
        expect(await store.history('c1'), [
          const ChatTurn.user('díky'),
          const ChatTurn.assistant('[react:👍]'),
        ]);
      },
    );

    test('reaction only after a progress message: it says "Done."; the '
        'directive never shows while streaming', () async {
      provider.scripts.add(
        () =>
            answer(['[rea', 'ct:👍]'], pause: const Duration(milliseconds: 60)),
      );
      final sink = FakeSink();
      final r = await bridge(
        progressAfter: const Duration(milliseconds: 10),
      ).handle(conversationId: 'C1', text: 'díky', sink: sink);
      expect(r.reaction, '👍');
      expect(sink.messages, hasLength(1));
      final progress = sink.messages.single;
      expect(progress.text, BridgeTexts.done);
      expect(progress.edits.where((e) => e.contains('[')), isEmpty);
    });

    test('an invalid directive is stripped, the text still posted', () async {
      provider.scripts.add(() => answer(['[react:yes]\nOK.']));
      final sink = FakeSink();
      final r = await bridge().handle(
        conversationId: 'C1',
        text: 'x',
        sink: sink,
      );
      expect(r, (reaction: null, failed: false));
      expect(sink.texts, ['OK.']);
    });

    test('a directive further down is ordinary text', () async {
      provider.scripts.add(() => answer(['Use:\n[react:👍]']));
      final sink = FakeSink();
      final r = await bridge().handle(
        conversationId: 'C1',
        text: 'x',
        sink: sink,
      );
      expect(r.reaction, isNull);
      expect(sink.texts, ['Use:\n[react:👍]']);
    });

    test('provider failure and timeout are failed turns', () async {
      provider.scripts.add(() => Stream.error(LlmException('boom')));
      final sink = FakeSink();
      expect(
        await bridge().handle(conversationId: 'C1', text: 'x', sink: sink),
        (reaction: null, failed: true),
      );
      provider.scripts.add(
        () => answer(['late'], pause: const Duration(seconds: 2)),
      );
      expect(
        await bridge(
          timeout: const Duration(milliseconds: 50),
        ).handle(conversationId: 'C1', text: 'x', sink: sink),
        (reaction: null, failed: true),
      );
    });
  });

  test('history is sent with the next message and capped', () async {
    store = await openStore(cap: 4);
    for (var i = 1; i <= 3; i++) {
      provider.scripts.add(() => answer(['a$i']));
      await bridge().handle(conversationId: 'c', text: 'q$i', sink: FakeSink());
    }
    expect(provider.calls.last.conversation, [
      const ChatTurn.user('q1'),
      const ChatTurn.assistant('a1'),
      const ChatTurn.user('q2'),
      const ChatTurn.assistant('a2'),
      const ChatTurn.user('q3'),
    ]);
    // Cap 4: the oldest exchange is gone.
    expect(await store.history('c'), [
      const ChatTurn.user('q2'),
      const ChatTurn.assistant('a2'),
      const ChatTurn.user('q3'),
      const ChatTurn.assistant('a3'),
    ]);
    // Other conversations are separate.
    expect(await store.history('other'), isEmpty);
  });

  test('history survives a restart and is encrypted on disk', () async {
    provider.scripts.add(() => answer(['tajná odpověď']));
    await bridge().handle(
      conversationId: 'c',
      text: 'tajná otázka',
      sink: FakeSink(),
    );
    final reopened = await openStore();
    expect((await reopened.history('c')).last.text, 'tajná odpověď');
    final raw = await File('${dir.path}/bot.store.llm').readAsBytes();
    expect(utf8.decode(raw, allowMalformed: true), isNot(contains('tajn')));
  });

  test('/new forgets the chat without calling the model', () async {
    provider.scripts.add(() => answer(['a']));
    await bridge().handle(conversationId: 'c', text: 'q', sink: FakeSink());
    final sink = FakeSink();
    await bridge().handle(conversationId: 'c', text: '/new', sink: sink);
    expect(sink.texts.single, BridgeTexts.reset);
    expect(await store.history('c'), isEmpty);
    expect(provider.calls, hasLength(1));
  });

  test('/help@HANDLE and /start answer locally', () async {
    for (final cmd in ['/help@CT-BOT1-0001', '/start abc']) {
      final sink = FakeSink();
      await bridge().handle(conversationId: 'c', text: cmd, sink: sink);
      expect(sink.texts.single, allOf(contains('Pepa'), contains('/new')));
    }
    expect(provider.calls, isEmpty);
  });

  test('group messages are labelled with the sender handle', () async {
    provider.scripts.add(() => answer(['ok']));
    await bridge().handle(
      conversationId: 'g',
      text: '@Pepa shrň to',
      sink: FakeSink(),
      senderLabel: 'CT-AAAA-0001',
    );
    expect(
      provider.calls.single.conversation.single.text,
      '[from CT-AAAA-0001] @Pepa shrň to',
    );
  });

  test(
    'provider error -> apology with the reason, nothing remembered',
    () async {
      provider.scripts.add(
        () => Stream.error(const LlmException('model is down', status: 500)),
      );
      final sink = FakeSink();
      await bridge().handle(conversationId: 'c', text: 'q', sink: sink);
      expect(sink.texts.single, 'Sorry, I could not answer: model is down');
      expect(await store.history('c'), isEmpty);
    },
  );

  test('auth error tells the owner to fix the key', () async {
    provider.scripts.add(
      () => Stream.error(const LlmException('invalid x-api-key', status: 401)),
    );
    final sink = FakeSink();
    await bridge().handle(conversationId: 'c', text: 'q', sink: sink);
    expect(sink.texts.single, allOf(contains('HTTP 401'), contains('API key')));
  });

  test('429 is retried once after retry-after, then answered', () async {
    provider.scripts
      ..add(
        () => Stream.error(
          const LlmException(
            'rate',
            status: 429,
            retryAfter: Duration(seconds: 3),
          ),
        ),
      )
      ..add(() => answer(['po čekání']));
    final sink = FakeSink();
    await bridge().handle(conversationId: 'c', text: 'q', sink: sink);
    expect(sleeps, [const Duration(seconds: 3)]);
    expect(provider.calls, hasLength(2));
    expect(sink.texts.single, 'po čekání');
  });

  test('a second 429 is not retried again', () async {
    for (var i = 0; i < 2; i++) {
      provider.scripts.add(
        () => Stream.error(const LlmException('rate', status: 429)),
      );
    }
    final sink = FakeSink();
    await bridge(
      timeout: const Duration(minutes: 1),
    ).handle(conversationId: 'c', text: 'q', sink: sink);
    expect(provider.calls, hasLength(2));
    expect(sleeps, [const Duration(seconds: 5)]);
    expect(sink.texts.single, contains('rate'));
  });

  test('F10: with fallbacks a 429 is not retried by the bridge', () async {
    provider.scripts.add(
      () => Stream.error(const LlmException('A: x; B: rate', status: 429)),
    );
    final sink = FakeSink();
    final r = await bridge(
      retryRateLimit: false,
    ).handle(conversationId: 'c', text: 'q', sink: sink);
    expect(provider.calls, hasLength(1));
    expect(sleeps, isEmpty);
    expect(r.failed, isTrue);
    expect(sink.texts.single, contains('B: rate'));
  });

  test('F11: a provider silent past the first-output limit fails the turn '
      'long before the turn timeout', () async {
    provider.scripts.add(() => StreamController<String>().stream);
    final sink = FakeSink();
    final watch = Stopwatch()..start();
    final r = await bridge(
      timeout: const Duration(seconds: 30),
      use: FirstOutputGuard(provider, const Duration(milliseconds: 50)),
    ).handle(conversationId: 'c', text: 'q', sink: sink);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(r.failed, isTrue);
    expect(sink.texts.single, contains('Fake model sent no answer within'));
  });

  test(
    'F5: the chain\'s failure names every provider in the apology',
    () async {
      final chain = FallbackProvider([
        FirstOutputGuard(provider, const Duration(seconds: 5)),
        FirstOutputGuard(provider, const Duration(seconds: 5)),
      ]);
      provider.scripts
        ..add(() => Stream.error(const LlmException('not logged in')))
        ..add(() => Stream.error(const LlmException('quota')));
      final sink = FakeSink();
      final r = await bridge(
        use: chain,
      ).handle(conversationId: 'c', text: 'q', sink: sink);
      expect(r.failed, isTrue);
      expect(
        sink.texts.single,
        'Sorry, I could not answer: Fake model: not logged in; Fake model: '
        'quota',
      );
    },
  );

  test('a huge retry-after is capped at 30 s', () async {
    provider.scripts
      ..add(
        () => Stream.error(
          const LlmException(
            'rate',
            status: 429,
            retryAfter: Duration(hours: 1),
          ),
        ),
      )
      ..add(() => answer(['ok']));
    await bridge(
      timeout: const Duration(minutes: 5),
    ).handle(conversationId: 'c', text: 'q', sink: FakeSink());
    expect(sleeps, [const Duration(seconds: 30)]);
  });

  test(
    'slow streamed answer: progress message, partial edits, final text',
    () async {
      provider.scripts.add(
        () => answer([
          'Jedna ',
          'dva ',
          'tři ',
          'čtyři.',
        ], pause: const Duration(milliseconds: 60)),
      );
      final sink = FakeSink();
      await bridge(
        progressAfter: const Duration(milliseconds: 30),
        editInterval: const Duration(milliseconds: 40),
      ).handle(conversationId: 'c', text: 'počítej', sink: sink);
      expect(sink.messages, hasLength(1));
      final msg = sink.messages.single;
      expect(msg.text, 'Jedna dva tři čtyři.');
      // At least one partial edit before the final one.
      expect(msg.edits.length, greaterThanOrEqualTo(2));
      expect(msg.edits.first, endsWith(' ...'));
      expect(msg.edits.last, 'Jedna dva tři čtyři.');
    },
  );

  test('a final edit that fails: the answer goes out as a stand-in for the '
      'edit, never as a second plain reply', () async {
    provider.scripts.add(
      () => answer(['Jedna ', 'dva.'], pause: const Duration(milliseconds: 60)),
    );
    final sink = _FailingCloseSink();
    await bridge(
      progressAfter: const Duration(milliseconds: 30),
      editInterval: const Duration(seconds: 5),
    ).handle(conversationId: 'c', text: 'počítej', sink: sink);
    expect(sink.resent, ['Jedna dva.']);
    // Only the progress message itself: no plain reply with the answer.
    expect(sink.messages, hasLength(1));
  });

  test('progress edits are capped', () async {
    provider.scripts.add(
      () => answer([
        for (var i = 0; i < 30; i++) 'x$i ',
      ], pause: const Duration(milliseconds: 15)),
    );
    final sink = FakeSink();
    await bridge(
      progressAfter: const Duration(milliseconds: 1),
      editInterval: const Duration(milliseconds: 5),
      maxEdits: 2,
    ).handle(conversationId: 'c', text: 'q', sink: sink);
    final msg = sink.messages.single;
    // 2 partial edits + the final one.
    expect(msg.edits.length, 3);
    expect(msg.text, startsWith('x0 x1'));
  });

  test('a fast answer posts no progress message', () async {
    provider.scripts.add(() => answer(['hned']));
    final sink = FakeSink();
    await bridge(
      progressAfter: const Duration(seconds: 2),
    ).handle(conversationId: 'c', text: 'q', sink: sink);
    expect(sink.messages.single.edits, isEmpty);
    expect(sink.texts, ['hned']);
  });

  test('long answers are chunked', () async {
    final long = List.filled(1200, 'slovo').join(' ');
    provider.scripts.add(() => answer([long]));
    final sink = FakeSink();
    await bridge().handle(conversationId: 'c', text: 'q', sink: sink);
    expect(sink.texts.length, 2);
    expect(sink.texts.every((t) => t.length <= maxReplyChars), isTrue);
  });

  test('timeout: the subscription is cancelled and the owner told', () async {
    var cancelled = false;
    provider.scripts.add(() {
      late StreamController<String> c;
      c = StreamController<String>(onCancel: () => cancelled = true);
      return c.stream;
    });
    final sink = FakeSink();
    await bridge(
      timeout: const Duration(milliseconds: 100),
    ).handle(conversationId: 'c', text: 'q', sink: sink);
    expect(cancelled, isTrue);
    expect(sink.texts.single, contains('did not answer within'));
  });

  test('empty model answer: a note, nothing remembered', () async {
    provider.scripts.add(() => answer(['  ']));
    final sink = FakeSink();
    await bridge().handle(conversationId: 'c', text: 'q', sink: sink);
    expect(sink.texts.single, BridgeTexts.empty);
    expect(await store.history('c'), isEmpty);
  });

  test('a corrupt history file is moved aside, not fatal', () async {
    await File('${dir.path}/bad.llm').writeAsString('not encrypted');
    final s = await HistoryStore.open('${dir.path}/bad.llm', key, cap: 5);
    expect(await s.history('c'), isEmpty);
    expect(File('${dir.path}/bad.llm.corrupt').existsSync(), isTrue);
  });

  test('cap 0 remembers nothing', () async {
    store = await openStore(cap: 0);
    provider.scripts.add(() => answer(['a']));
    await bridge().handle(conversationId: 'c', text: 'q', sink: FakeSink());
    expect(await store.history('c'), isEmpty);
  });

  group('actions (spec 2026-11-12 A2, A7)', () {
    late _FakeRunner runner;
    final logs = <String>[];

    LlmBridge withActions({
      int steps = 3,
      Duration progressAfter = Duration.zero,
    }) => LlmBridge(
      provider: provider,
      history: store,
      displayName: 'Pepa',
      systemPrompt: 'You are Pepa.',
      timeout: const Duration(seconds: 5),
      progressAfter: progressAfter,
      editInterval: const Duration(milliseconds: 10),
      actions: runner,
      actionSteps: steps,
      sleep: (d) async => sleeps.add(d),
      log: logs.add,
    );

    setUp(() {
      logs.clear();
      runner = _FakeRunner(
        parseActions(
          'status=systemctl --user status hermes-gateway; '
          'restart=systemctl --user restart hermes-gateway',
        ),
      );
    });

    test('one action: run, results back to the model, final answer', () async {
      provider.scripts
        ..add(() => answer(['Podívám se.\n[action: status]']))
        ..add(() => answer(['Hermes běží.']));
      final sink = FakeSink();
      final r = await withActions().handle(
        conversationId: 'C1',
        text: 'jak je na tom Hermes?',
        sink: sink,
        actionsAllowed: true,
      );
      expect(r.failed, isFalse);
      expect(runner.ran, ['status']);
      expect(sink.texts, ['Hermes běží.']);
      // The prompt lists the names, never the commands.
      final system = provider.calls.first.system;
      expect(system, contains(actionsPromptBlock(runner.all)));
      expect(system, isNot(contains('systemctl')));
      // Second call: the model's own request, then the results.
      final second = provider.calls[1].conversation;
      expect(
        second[second.length - 2],
        const ChatTurn.assistant('Podívám se.\n[action: status]'),
      );
      expect(second.last.role, 'user');
      expect(second.last.text, startsWith('[Action results]'));
      expect(
        second.last.text,
        contains('[action: status] exit code 0\nok status'),
      );
      // History: user turn + final answer with a note of what ran.
      expect(await store.history('C1'), [
        const ChatTurn.user('jak je na tom Hermes?'),
        const ChatTurn.assistant(
          'Hermes běží.\n[actions run: status (exit 0)]',
        ),
      ]);
    });

    test('two rounds, then the answer', () async {
      provider.scripts
        ..add(() => answer(['[action: status]']))
        ..add(() => answer(['Visí, restartuji.\n[action: restart]']))
        ..add(() => answer(['Restartováno.']));
      final sink = FakeSink();
      await withActions().handle(
        conversationId: 'C1',
        text: 'restartuj Hermes',
        sink: sink,
        actionsAllowed: true,
      );
      expect(runner.ran, ['status', 'restart']);
      expect(provider.calls, hasLength(3));
      expect(sink.texts, ['Restartováno.']);
    });

    test(
      'max steps: further requests are not run, the text is posted',
      () async {
        provider.scripts
          ..add(() => answer(['[action: status]']))
          ..add(() => answer(['Ještě jednou.\n[action: status]']));
        final sink = FakeSink();
        await withActions(steps: 1).handle(
          conversationId: 'C1',
          text: 'q',
          sink: sink,
          actionsAllowed: true,
        );
        expect(runner.ran, ['status']);
        expect(sink.texts, ['Ještě jednou.']);
        expect(logs.last, contains('action limit (1 rounds) reached'));
      },
    );

    test('max steps with nothing but a directive: a clear note', () async {
      provider.scripts
        ..add(() => answer(['[action: status]']))
        ..add(() => answer(['[action: restart]']));
      final sink = FakeSink();
      await withActions(steps: 1).handle(
        conversationId: 'C1',
        text: 'q',
        sink: sink,
        actionsAllowed: true,
      );
      expect(runner.ran, ['status']);
      expect(sink.texts, [BridgeTexts.actionLimit(1)]);
    });

    test('unknown name: nothing runs, the model hears so', () async {
      provider.scripts
        ..add(() => answer(['[action: rm-rf]']))
        ..add(() => answer(['To neumím.']));
      final sink = FakeSink();
      await withActions().handle(
        conversationId: 'C1',
        text: 'smaž /tmp/x',
        sink: sink,
        actionsAllowed: true,
      );
      expect(runner.started, isEmpty);
      expect(
        provider.calls[1].conversation.last.text,
        contains('[action: rm-rf] not run: no such action'),
      );
      expect(sink.texts, ['To neumím.']);
    });

    test('A7: in groups / for non-owners the directive is stripped, '
        'ignored and logged; the prompt has no action block', () async {
      provider.scripts.add(() => answer(['Hotovo.\n[action: restart]']));
      final sink = FakeSink();
      await withActions().handle(
        conversationId: 'G1',
        text: 'restartuj',
        sink: sink,
        senderLabel: 'CT-CCCC-0003',
        // actionsAllowed defaults to false
      );
      expect(runner.started, isEmpty);
      expect(provider.calls, hasLength(1));
      expect(provider.calls.single.system, isNot(contains('Actions:')));
      expect(sink.texts, ['Hotovo.']);
      expect(logs.single, contains('ignored: only owners in 1:1 chats'));
    });

    test('progress shows "Running: <name>", never the directive', () async {
      runner.delay = const Duration(milliseconds: 80);
      provider.scripts
        ..add(() => answer(['[action: restart]']))
        ..add(() => answer(['Restartováno.']));
      final sink = FakeSink();
      await withActions(progressAfter: const Duration(seconds: 1)).handle(
        conversationId: 'C1',
        text: 'restart',
        sink: sink,
        actionsAllowed: true,
      );
      final progress = sink.messages.single;
      expect(progress.text, 'Restartováno.');
      expect(
        [...progress.edits, progress.text].join('|'),
        isNot(contains('[action:')),
      );
      expect(sink.firstTexts, contains('Running: restart'));
    });

    test(
      'no LLM_ACTIONS: a directive is plain text, nothing else changes',
      () async {
        provider.scripts.add(() => answer(['[action: restart]']));
        final sink = FakeSink();
        await bridge().handle(conversationId: 'C1', text: 'q', sink: sink);
        expect(sink.texts, ['[action: restart]']);
        expect(
          provider.calls.single.system,
          'You are Pepa.\n\n$ackDirectiveHint',
        );
      },
    );
  });
}

/// Runs nothing real: records names, answers like a successful command.
class _FakeRunner extends ActionRunner {
  _FakeRunner(super.actions);

  final ran = <String>[];
  final started = <String>[];
  Duration delay = Duration.zero;

  @override
  Future<ActionResult> run(String name) async {
    ran.add(name);
    if (!actions.containsKey(name)) return super.run(name);
    started.add(name);
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return ActionResult(name: name, exitCode: 0, output: 'ok $name');
  }
}

/// A sink whose progress message cannot be closed (the hub failed the
/// final edit).
class _FailingCloseSink extends FakeSink {
  final resent = <String>[];

  @override
  Future<ProgressHandle> progress(String text) async {
    await super.progress(text);
    return _FailingClose(resent);
  }
}

class _FailingClose implements ClosableProgress {
  _FailingClose(this.resent);
  final List<String> resent;

  @override
  Future<void> update(String text) async {}

  @override
  Future<void> close(String text) async => throw StateError('hub down');

  @override
  Future<void> resend(String text) async => resent.add(text);
}
