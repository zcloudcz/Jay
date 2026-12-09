// Start-up isolation of the LLM bridge (spec docs/superpowers/specs/
// 2026-12-09-spaces/arch-key-isolation.md 2.0, K5, K10, AC-D3) and the K2/K7
// configuration rules, with throwaway bot folders and fake backends.
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

class _ExposeState extends IsolationBackend {
  _ExposeState(this.dir);
  final String dir;
  @override
  String get name => 'broken';
  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) => plan;
  @override
  Future<List<Mount>> mounts(LaunchPlan plan, String workingDirectory) async =>
      [Mount(dir, dir)];
}

class _Failing implements LlmProvider {
  _Failing(this.message);
  final String message;
  @override
  String get label => 'failing';
  @override
  Stream<String> reply(List<ChatTurn> c, {required String system}) =>
      Stream.error(LlmException(message, status: 401));
  @override
  Future<void> close() async {}
}

void main() {
  late Directory tmp;
  late String bot;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('jay-llm-iso-');
    bot = '${tmp.path}/bot';
    Directory('$bot/state').createSync(recursive: true);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Map<String, String> env(Map<String, String> extra) => {
    'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
    'HOME': tmp.path,
    'CALLTYPE_API_URL': 'https://api.example.invalid',
    'ALLOWED_HANDLES': 'CT-AAAA-0001',
    'BOT_STORE_PATH': '$bot/state/bot.store',
    'CLAUDE_BIN': '/bin/true',
    'CODEX_BIN': '/bin/true',
    ...extra,
  };

  void oldStore() => File('$bot/state/bot.store').writeAsStringSync('old');

  Future<IsolationSetup> prepare(Map<String, String> e, {bool? newStore}) {
    final config = LlmConfig.fromEnvironment(e);
    return prepareIsolation(
      config,
      e,
      backend: const NoIsolation(),
      newStore: newStore,
    );
  }

  Matcher refused(String text) => throwsA(
    isA<IsolationStartException>().having(
      (x) => x.message,
      'message',
      contains(text),
    ),
  );

  group('mode at start (AC-D3)', () {
    test('API provider without actions: not_applicable, no probe', () async {
      final s = await prepare(
        env({'LLM_PROVIDER': 'anthropic', 'ANTHROPIC_API_KEY': 'sk-ant-1234'}),
      );
      expect(s.decision.status, 'not_applicable');
      expect(s.probes, isEmpty);
    });

    test('NEW store with a CLI and no isolation exits 78, names the path', () {
      final e = env({'LLM_PROVIDER': 'claude-cli'});
      expect(prepare(e), refused('$bot/state'));
    });

    test('actions alone count as a model process', () {
      final e = env({
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'sk-ant-1234',
        'LLM_ACTIONS': 't=/bin/true',
      });
      expect(prepare(e), refused('Refusing to start'));
    });

    test('Buzz regression: an OLD store on a host that cannot isolate '
        'still starts, unisolated, with features off', () async {
      oldStore();
      final s = await prepare(
        env({'LLM_PROVIDER': 'claude-cli', 'AGENT_TOOLS': 'on'}),
      );
      expect(s.decision.status, 'unisolated');
      expect(s.decision.allowsModelSecrets, isFalse);
      expect(s.decision.allowsAgentTools, isFalse);
      expect(s.warnings.join('\n'), contains('UNISOLATED'));
      expect(s.warnings.join('\n'), contains('AGENT_TOOLS stays off'));
      expect(s.launcher.backend, isA<NoIsolation>());
    });

    test('old store with the marker, or ISOLATION=required, fails closed', () {
      oldStore();
      expect(
        prepare(env({'LLM_PROVIDER': 'claude-cli', 'ISOLATION': 'required'})),
        refused('Refusing'),
      );
      writeIsolationMarker('$bot/state/bot.store');
      expect(prepare(env({'LLM_PROVIDER': 'claude-cli'})), refused('Refusing'));
    });

    test('Codex is refused unisolated; as a fallback it is dropped', () async {
      oldStore();
      expect(
        prepare(env({'LLM_PROVIDER': 'codex-cli'})),
        refused('Codex CLI cannot run unisolated'),
      );
      final s = await prepare(
        env({'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': 'codex-cli'}),
      );
      expect(s.excluded, {LlmProviderKind.codexCli});
      final config = LlmConfig.fromEnvironment(
        env({'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': 'codex-cli'}),
      );
      expect(
        buildProvider(config, exclude: s.excluded),
        isNot(isA<FallbackProvider>()),
      );
    });

    test('ISOLATION=unisolated is the operator\'s explicit choice', () async {
      final s = await prepare(
        env({'LLM_PROVIDER': 'claude-cli', 'ISOLATION': 'unisolated'}),
        newStore: true,
      );
      expect(s.decision.status, 'unisolated');
    });

    test('K10: a backend that mounts state/ never runs, not even old', () {
      oldStore();
      final e = env({'LLM_PROVIDER': 'claude-cli'});
      final config = LlmConfig.fromEnvironment(e);
      expect(
        prepareIsolation(config, e, backend: _ExposeState('$bot/state')),
        refused('(K10)'),
      );
    });
  });

  group('configuration (K2, K3, K9)', () {
    test('*_FILE wins; LLM_API_KEY_FILE for the primary; warning', () {
      File('$bot/state/provider.key').writeAsStringSync('sk-from-file-1\n');
      final c = LlmConfig.fromEnvironment(
        env({
          'LLM_PROVIDER': 'anthropic',
          'ANTHROPIC_API_KEY': 'sk-plain-0000',
          'LLM_API_KEY_FILE': '$bot/state/provider.key',
          'OPENAI_API_KEY': 'sk-openai-plain',
          'LLM_FALLBACK': 'openai',
        }),
      );
      expect(c.apiKey, 'sk-from-file-1');
      expect(c.fallbacks.single.apiKey, 'sk-openai-plain');
      expect(c.secretWarning, contains('OPENAI_API_KEY'));
      expect(c.secretWarning, isNot(contains('ANTHROPIC_API_KEY')));
      expect(
        c.secretValues,
        containsAll(['sk-from-file-1', 'sk-openai-plain']),
      );
    });

    test('a missing key file is a configuration error', () {
      expect(
        () => LlmConfig.fromEnvironment(
          env({
            'LLM_PROVIDER': 'anthropic',
            'LLM_API_KEY_FILE': '$bot/state/nope',
          }),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('work dir default is <bot>/work, never under state/', () {
      final c = LlmConfig.fromEnvironment(env({'LLM_PROVIDER': 'claude-cli'}));
      expect(c.cliWorkDir, '$bot/work/cli');
      expect(c.actionsWorkDir, '$bot/work/actions');
      expect(
        () => LlmConfig.fromEnvironment(
          env({
            'LLM_PROVIDER': 'claude-cli',
            'LLM_CLI_WORKDIR': '$bot/state/x',
          }),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('per-bot login folder is used when it exists', () {
      expect(
        LlmConfig.fromEnvironment(
          env({'LLM_PROVIDER': 'claude-cli'}),
        ).primary.loginDir,
        isNull,
      );
      Directory('$bot/login/claude').createSync(recursive: true);
      Directory('$bot/login/codex').createSync(recursive: true);
      final c = LlmConfig.fromEnvironment(
        env({'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': 'codex-cli'}),
      );
      expect(c.primary.loginDir, '$bot/login/claude');
      expect(c.fallbacks.single.loginDir, '$bot/login/codex');
    });

    test('CLI child: login variable set, login folder writable', () async {
      Directory('$bot/work/cli').createSync(recursive: true);
      Map<String, String>? seenEnv;
      bool? inherit;
      final p = ClaudeCliProvider(
        executable: '/bin/true',
        workDir: '$bot/work/cli',
        loginDir: '$bot/login/claude',
        launcher: ModelLauncher(
          parentEnvironment: {'PATH': '/bin', 'BOT_STORE_KEY': 'k'},
          starter:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
              }) {
                seenEnv = environment;
                inherit = includeParentEnvironment;
                return Process.start('/bin/sh', [
                  '-c',
                  'echo \'{"result":"ok"}\'',
                ]);
              },
        ),
      );
      expect(
        await p.reply([const ChatTurn.user('hi')], system: 's').join(),
        'ok',
      );
      expect(inherit, isFalse);
      expect(seenEnv, {
        'PATH': '/bin',
        'CLAUDE_CONFIG_DIR': '$bot/login/claude',
      });
    });
  });

  test('K7: provider errors and log lines never carry key material', () async {
    const key = 'sk-ant-SECRETVALUE-99';
    final p = ScrubbingProvider(_Failing('bad key $key rejected'), {key});
    try {
      await p.reply(const [], system: '').join();
      fail('must throw');
    } on LlmException catch (e) {
      expect(e.message, isNot(contains(key)));
      expect(e.message, contains('[redacted]'));
      expect(e.status, 401);
    }
    expect(scrubSecrets('using $key now', {key}), 'using [redacted] now');
  });

  test('wipeWorkDirs empties work/cli and work/actions only', () async {
    final c = LlmConfig.fromEnvironment(env({'LLM_PROVIDER': 'claude-cli'}));
    File('$bot/work/cli/old.txt')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('x');
    File('$bot/work/keep.txt').writeAsStringSync('k');
    await wipeWorkDirs(c, const {});
    expect(File('$bot/work/cli/old.txt').existsSync(), isFalse);
    expect(Directory('$bot/work/cli').existsSync(), isTrue);
    expect(File('$bot/work/keep.txt').existsSync(), isTrue);
  });
}
