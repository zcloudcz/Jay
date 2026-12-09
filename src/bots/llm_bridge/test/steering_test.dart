import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart'
    show MessageButton, RunTexts, SteerSupport;
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

import 'support/fakes.dart';

/// Steering, stop and per-message model choice in the LLM bridge
/// (arch-steering-model.md 3.3-3.5).
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('llm_steer_test');
  });
  tearDown(() => dir.delete(recursive: true));

  /// A fake `claude`: `--version` prints [version]; a run reads the first
  /// stdin line, then (when [readsSecond]) waits up to 3 s for a second
  /// one, answers with one stream-json result naming what it got, and
  /// waits for stdin to close like the real CLI in stream-json mode.
  Future<String> fakeClaude({
    required String version,
    required bool readsSecond,
  }) async {
    final f = File('${dir.path}/claude');
    await f.writeAsString(
      '#!/usr/bin/env bash\n'
      'printf "%s\\n" "\$@" > "${dir.path}/claude.args"\n'
      'if [ "\$1" = "--version" ]; then echo "$version (Claude Code)"; exit 0; fi\n'
      'read -r first\n'
      'second=""\n'
      '${readsSecond ? 'read -r -t 3 second || true\n' : ''}'
      'case "\$second" in *BANANA*) got="first+second";; *) got="first";; esac\n'
      'printf \'{"type":"system","subtype":"init"}\\n\'\n'
      'printf \'{"type":"result","subtype":"success","is_error":false,"result":"%s"}\\n\' "\$got"\n'
      'cat > /dev/null\n',
    );
    await Process.run('chmod', ['+x', f.path]);
    return f.path;
  }

  Future<List<String>> args() async => const LineSplitter().convert(
    await File('${dir.path}/claude.args').readAsString(),
  );

  group('Claude Code native steering (3.3, AC-E1)', () {
    test('the spike result: no version is verified, the list ships empty', () {
      expect(ClaudeCliProvider.verifiedNativeSteer, isEmpty);
    });

    test('every verified version has its recorded transcript fixture', () {
      for (final v in ClaudeCliProvider.verifiedNativeSteer) {
        final f = File('test/fixtures/steer/claude-$v-native.json');
        expect(f.existsSync(), isTrue, reason: v);
        final json = jsonDecode(f.readAsStringSync()) as Map;
        expect(json['summary']['results'], 1);
        expect(json['summary']['firstResultHasBanana'], isTrue);
      }
    });

    test('the recorded spike of 2.1.328 shows a second turn, not steering', () {
      final json =
          jsonDecode(
                File(
                  'test/fixtures/steer/claude-2.1.328-not-native.json',
                ).readAsStringSync(),
              )
              as Map;
      final events = (json['events'] as List).cast<Map>();
      final m2 = events.indexWhere((e) => e['marker'] == 'M2 written');
      final firstResult = events.indexWhere((e) => e['type'] == 'result');
      // M2 was written while the first turn was still streaming ...
      expect(m2, lessThan(firstResult));
      // ... and still the first result did not take it in.
      expect(events[firstResult]['containsSecondInstruction'], isFalse);
      final results = events.where((e) => e['type'] == 'result').toList();
      expect(results, hasLength(2));
      expect(results.last['containsSecondInstruction'], isTrue);
      expect(json['claudeCodeVersion'], '2.1.328');
      expect(ClaudeCliProvider.verifiedNativeSteer, isNot(contains('2.1.328')));
    });

    test('a verified version: a second user line reaches the running '
        'process (fake CLI that reads it)', () async {
      final p = ClaudeCliProvider(
        executable: await fakeClaude(version: '9.9.9', readsSecond: true),
        workDir: '${dir.path}/work',
      );
      expect(await p.detectSteer(verified: ['9.9.9']), SteerSupport.native);
      final channel = SteerChannel();
      final answer = withTurnValues(
        () => p.reply([const ChatTurn.user('task')], system: 'sys').join(),
        steer: channel,
      );
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!channel.open && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await channel.inject('also BANANA'), isTrue);
      expect(await answer, 'first+second');
      expect(channel.open, isFalse, reason: 'stdin closed at the result');
      expect(await args(), containsAll(['--input-format', 'stream-json']));
    });

    test('a CLI that does not read further: the turn ends, a late steer is '
        'refused (the runtime queues it)', () async {
      final p = ClaudeCliProvider(
        executable: await fakeClaude(version: '9.9.9', readsSecond: false),
        workDir: '${dir.path}/work',
      );
      await p.detectSteer(verified: ['9.9.9']);
      final channel = SteerChannel();
      final answer = await withTurnValues(
        () => p.reply([const ChatTurn.user('task')], system: 'sys').join(),
        steer: channel,
      );
      expect(answer, 'first');
      expect(await channel.inject('too late BANANA'), isFalse);
    });

    test('a version outside the list advertises restart', () async {
      final p = ClaudeCliProvider(
        executable: await fakeClaude(version: '9.9.9', readsSecond: true),
        workDir: '${dir.path}/work',
      );
      expect(await p.detectSteer(verified: ['1.0.0']), SteerSupport.restart);
      expect(await p.detectSteer(), SteerSupport.restart);
      expect(p.arguments('s'), containsAll(['--output-format', 'json']));
      expect(
        await detectProviderSteer(FirstOutputGuard(p, Duration.zero)),
        SteerSupport.restart,
      );
    });

    test('levels: Codex queue, HTTP restart, wrappers delegate', () {
      final codex = CodexCliProvider(workDir: dir.path);
      final api = AnthropicProvider(apiKey: 'k', model: 'm');
      expect(steerSupportOf(codex), SteerSupport.queue);
      expect(steerSupportOf(api), SteerSupport.restart);
      expect(
        steerSupportOf(FallbackProvider([api, codex])),
        SteerSupport.restart,
      );
      expect(steerSupportOf(FakeProvider()), SteerSupport.queue);
    });
  });

  group('per-message model and effort (3.5, AC-E5)', () {
    test('each provider takes the choice for that call only', () async {
      const choice = RunChoice(model: 'opus', effort: 'high');
      final anthropic = AnthropicProvider(
        apiKey: 'k',
        model: 'sonnet',
        effort: 'low',
      );
      final openai = OpenAiProvider(apiKey: 'k', model: 'gpt', effort: 'low');
      final claude = ClaudeCliProvider(workDir: dir.path, model: 'sonnet');
      final codex = CodexCliProvider(workDir: dir.path, model: 'gpt');
      final turns = [const ChatTurn.user('x')];
      withTurnValues(() {
        expect(anthropic.requestBody(turns, 's')['model'], 'opus');
        expect(anthropic.requestBody(turns, 's')['output_config'], {
          'effort': 'high',
        });
        expect(openai.requestBody(turns, 's')['model'], 'opus');
        expect(openai.requestBody(turns, 's')['reasoning_effort'], 'high');
        expect(
          claude.arguments('s'),
          containsAllInOrder(['--model', 'opus', '--effort', 'high']),
        );
        expect(
          codex.arguments('s'),
          containsAllInOrder([
            '-m',
            'opus',
            '-c',
            'model_reasoning_effort="high"',
          ]),
        );
      }, choice: choice);
      // Without a choice: the configured defaults again.
      expect(anthropic.requestBody(turns, 's')['model'], 'sonnet');
      expect(openai.requestBody(turns, 's')['reasoning_effort'], 'low');
      expect(claude.arguments('s'), isNot(contains('--effort')));
      expect(codex.arguments('s'), containsAllInOrder(['-m', 'gpt']));
    });

    test('the fallback chain uses the choice for the primary only', () async {
      final seen = <RunChoice?>[];
      final failing = _Recording(seen, fail: true);
      final second = _Recording(seen);
      await withTurnValues(
        () => FallbackProvider([
          failing,
          second,
        ]).reply([const ChatTurn.user('x')], system: 's').join(),
        choice: const RunChoice(model: 'opus'),
      );
      expect(seen.map((c) => c?.model), ['opus', null]);
    });

    test(
      'the refused-choice note is the first line of the answer (AC-E6)',
      () async {
        final provider = FakeProvider()..scripts.add(() => answer(['Hi.']));
        final store = await openStore(dir);
        final sink = FakeSink();
        await _bridge(provider, store).handle(
          conversationId: 'c',
          text: 'hello',
          sink: sink,
          note: RunTexts.modelIgnored('model_not_allowed'),
        );
        expect(sink.texts.single, '(Model choice ignored: not allowed)\nHi.');
      },
    );

    test('LLM_MODELS and LLM_EFFORTS', () {
      expect(parseRunModels(null, 'sonnet').single.id, 'sonnet');
      expect(parseRunModels(null, null), isEmpty);
      final m = parseRunModels(
        'sonnet:Sonnet (fast);opus:Opus (thorough);gpt-5:mini:GPT mini',
        null,
      );
      expect(m.map((x) => (x.id, x.label)), [
        ('sonnet', 'Sonnet (fast)'),
        ('opus', 'Opus (thorough)'),
        ('gpt-5:mini', 'GPT mini'),
      ]);
      expect(
        () => parseRunModels('a b:X', null),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parseRunModels('a:X;a:Y', null),
        throwsA(isA<ConfigException>()),
      );
      expect(parseRunEfforts(null, provider: LlmProviderKind.claudeCli), [
        'low',
        'medium',
        'high',
      ]);
      expect(
        parseRunEfforts(
          null,
          provider: LlmProviderKind.openai,
          officialOpenAi: false,
        ),
        isEmpty,
      );
      expect(
        parseRunEfforts('low, high,low', provider: LlmProviderKind.codexCli),
        ['low', 'high'],
      );
      expect(
        () => parseRunEfforts('LOW', provider: LlmProviderKind.codexCli),
        throwsA(isA<ConfigException>()),
      );
    });

    test('the published options: models, efforts, defaults, steer, stop', () {
      final config = LlmConfig.fromEnvironment({
        'CALLTYPE_API_URL': 'https://api.example',
        'BOT_STORE_KEY': base64Encode(List.filled(32, 1)),
        'BOT_STORE_PATH': '${dir.path}/bot.store',
        'ALLOWED_HANDLES': 'CT-AAAA-0001',
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'k',
        'LLM_MODEL': 'sonnet',
        'LLM_MODELS': 'sonnet:Sonnet;opus:Opus',
        'LLM_EFFORTS': 'low,high',
        'LLM_EFFORT': 'low',
      });
      final o = config.runOptions(SteerSupport.restart);
      expect(o.models.map((m) => m.id), ['sonnet', 'opus']);
      expect(o.efforts, ['low', 'high']);
      expect(o.defaultModel, 'sonnet');
      expect(o.defaultEffort, 'low');
      expect(o.steer, SteerSupport.restart);
      expect(o.stop, isTrue);
    });
  });

  group('stop and restart in the bridge (3.2, 3.4)', () {
    test('a cancelled turn: no apology, partial text marked (stopped), '
        'nothing in the history', () async {
      final gate = Completer<void>();
      final provider = FakeProvider()
        ..scripts.add(() async* {
          yield 'Half an ans';
          await gate.future;
          yield 'wer';
        });
      final store = await openStore(dir);
      final sink = FakeSink();
      final control = TurnControl(
        sideEffectNote: () => RunTexts.sideEffects,
        progressButtons: const [
          MessageButton(id: 'run:stop:abcd1234efgh', label: 'Stop'),
        ],
      );
      final turn = _bridge(
        provider,
        store,
        progressAfter: const Duration(milliseconds: 20),
      ).handle(conversationId: 'c', text: 'go', sink: sink, control: control);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (sink.messages.isEmpty ||
          !sink.messages.first.text.startsWith('Half')) {
        if (DateTime.now().isAfter(deadline)) fail('no progress');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      control.cancel();
      final outcome = await turn;
      gate.complete();
      expect(outcome.failed, isFalse);
      expect(
        sink.messages.single.text,
        'Half an ans ${RunTexts.stoppedMark}\n${RunTexts.sideEffects}',
      );
      expect(control.finishing, isTrue, reason: 'the Stop button goes');
      expect(await store.history('c'), isEmpty);
    });

    test('restart: one HTTP request after the cancel carries M1 and M2 '
        '(fake HTTP server)', () async {
      final bodies = <Map<String, dynamic>>[];
      final server = await HttpServer.bind('127.0.0.1', 0);
      final firstHeld = Completer<void>();
      server.listen((r) async {
        bodies.add(
          jsonDecode(await utf8.decodeStream(r)) as Map<String, dynamic>,
        );
        r.response.headers.contentType = ContentType('text', 'event-stream');
        if (bodies.length == 1) {
          // The first turn streams nothing until it is cancelled.
          r.response.write(': open\n\n');
          await r.response.flush();
          firstHeld.complete();
          await Future<void>.delayed(const Duration(seconds: 5));
        } else {
          r.response.write(
            'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Both done."}}\n\n',
          );
        }
        await r.response.close().catchError((Object _) {});
      });
      final provider = AnthropicProvider(
        apiKey: 'k',
        model: 'sonnet',
        baseUrl: 'http://127.0.0.1:${server.port}',
      );
      final store = await openStore(dir);
      final bridge = _bridge(provider, store);
      final sink = FakeSink();
      final control = TurnControl();
      final first = bridge.handle(
        conversationId: 'c',
        text: 'Write the release notes',
        sink: sink,
        control: control,
      );
      await firstHeld.future;
      control.cancel(restart: true);
      await first;
      await bridge.handle(
        conversationId: 'c',
        text: 'and the changelog',
        sink: sink,
        earlier: const ['Write the release notes'],
      );
      // The first request was aborted by the cancel; the server only has
      // to stop listening (closing the client would race that abort).
      await server.close(force: true);
      expect(bodies, hasLength(2));
      final messages = bodies.last['messages'] as List;
      final text = jsonEncode(messages);
      expect(text, contains('Write the release notes'));
      expect(text, contains('and the changelog'));
      expect(sink.texts, ['Both done.']);
      final history = await store.history('c');
      expect(history.map((t) => t.text), [
        'Write the release notes',
        'and the changelog',
        'Both done.',
      ]);
    });

    test('a steered message enters the history as a user turn', () async {
      final provider = FakeProvider()..scripts.add(() => answer(['Ok.']));
      final store = await openStore(dir);
      final control = TurnControl();
      control.steer.writer = (_) async => true;
      expect(await control.inject('shorter please'), isTrue);
      await _bridge(provider, store).handle(
        conversationId: 'c',
        text: 'go',
        sink: FakeSink(),
        control: control,
      );
      expect((await store.history('c')).map((t) => t.text), [
        'go',
        'shorter please',
        'Ok.',
      ]);
    });
  });
}

Future<HistoryStore> openStore(Directory dir) => HistoryStore.open(
  '${dir.path}/bot.store.llm',
  base64Decode(base64Encode(List.filled(32, 1))),
  cap: 20,
);

LlmBridge _bridge(
  LlmProvider provider,
  HistoryStore store, {
  Duration progressAfter = Duration.zero,
}) => LlmBridge(
  provider: provider,
  history: store,
  displayName: 'Pepa',
  systemPrompt: 'You are Pepa.',
  timeout: const Duration(seconds: 10),
  progressAfter: progressAfter,
  editInterval: const Duration(milliseconds: 10),
);

class _Recording implements LlmProvider {
  _Recording(this.seen, {this.fail = false});
  final List<RunChoice?> seen;
  final bool fail;

  @override
  String get label => 'rec';

  @override
  Stream<String> reply(List<ChatTurn> conversation, {required String system}) {
    seen.add(currentRunChoice);
    return fail ? Stream.error(const LlmException('down')) : Stream.value('ok');
  }

  @override
  Future<void> close() async {}
}
