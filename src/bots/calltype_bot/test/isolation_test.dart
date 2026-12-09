// Key isolation core (spec docs/superpowers/specs/2026-12-09-spaces/
// arch-key-isolation.md, section 5 unit tests): K1 allowlist, K2 *_FILE
// precedence, K4 launch seam, K5 probe logic and protected paths, 2.0 mode
// decision, K6 file modes, K7 scrubbing, K10 mount check.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

/// Records the start call instead of running anything.
class _Recorder {
  String? executable;
  List<String>? arguments;
  Map<String, String>? environment;
  bool? includeParent;
  String? workingDirectory;

  Future<Process> call(
    String exe,
    List<String> args, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
  }) async {
    executable = exe;
    arguments = args;
    this.environment = environment;
    includeParent = includeParentEnvironment;
    this.workingDirectory = workingDirectory;
    return Process.start('/bin/true', const []);
  }
}

/// A backend that reports fixed mounts (K10 tests).
class _FixedMounts extends IsolationBackend {
  _FixedMounts(this.list);
  final List<Mount> list;
  @override
  String get name => 'fixed';
  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) => plan;
  @override
  Future<List<Mount>> mounts(LaunchPlan plan, String workingDirectory) async =>
      list;
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('jay-iso-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('K1 childEnvironment', () {
    const parent = {
      'PATH': '/usr/bin',
      'HOME': '/home/u',
      'LANG': 'cs_CZ.UTF-8',
      'LC_ALL': 'C',
      'TERM': 'xterm',
      'BOT_STORE_KEY': 'k',
      'BOT_STORE_KEY_FILE': '/x/bot.key',
      'LLM_PROVIDER': 'claude-cli',
      'HERMES_API_KEY': 'h',
      'A2A_TOKEN': 't',
      'BRIDGE_SEND_KEY': 's',
      'ANTHROPIC_API_KEY': 'a',
      'GITHUB_TOKEN': 'g',
      'MY_SECRET': 'm',
      'SSH_AUTH_SOCK': '/run/ssh',
      'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/run/user/1/bus',
    };

    test('only allowlisted names pass; forbidden never do', () {
      final env = childEnvironment(parent: parent);
      expect(env.keys.toSet(), {'PATH', 'HOME', 'LANG', 'LC_ALL', 'TERM'});
      for (final n in env.keys) {
        expect(isForbiddenEnvName(n), isFalse, reason: n);
      }
    });

    test('forbidden prefixes and suffixes in any case', () {
      for (final n in [
        'BOT_X',
        'llm_model',
        'HERMES_URL',
        'A2A_AGENT_URL',
        'BRIDGE_PORT',
        'OPENAI_API_KEY',
        'x_token',
        'DB_SECRET',
      ]) {
        expect(isForbiddenEnvName(n), isTrue, reason: n);
      }
      expect(isForbiddenEnvName('PATH'), isFalse);
      expect(isForbiddenEnvName('KEYBOARD'), isFalse);
    });

    test('extra passes on purpose, also a forbidden-looking name', () {
      final env = childEnvironment(
        parent: parent,
        extra: {'CODEX_HOME': '/b/login/codex', 'JAY_AGENT_TOKEN': 'run'},
      );
      expect(env['CODEX_HOME'], '/b/login/codex');
      expect(env['JAY_AGENT_TOKEN'], 'run');
      expect(env.containsKey('BOT_STORE_KEY'), isFalse);
    });

    test('Windows names, case-insensitive, ProgramFiles*', () {
      final env = childEnvironment(
        parent: {
          'Path': r'C:\Windows',
          'SYSTEMROOT': r'C:\Windows',
          'ProgramFiles(x86)': r'C:\PF86',
          'ComSpec': 'cmd.exe',
          'USERPROFILE': r'C:\Users\u',
          'BOT_STORE_KEY': 'k',
          'OneDrive': r'C:\o',
        },
        windows: true,
      );
      expect(env.keys.toSet(), {
        'Path',
        'SYSTEMROOT',
        'ProgramFiles(x86)',
        'ComSpec',
        'USERPROFILE',
      });
    });
  });

  group('K2 SecretSettings', () {
    test('*_FILE wins over the plain variable, no warning', () {
      final s = SecretSettings({
        'BOT_STORE_KEY': 'plain',
        'BOT_STORE_KEY_FILE': '/k',
      }, readFile: (p) => p == '/k' ? 'fromfile\n' : throw StateError(p));
      expect(s.read('BOT_STORE_KEY'), 'fromfile');
      expect(s.warning, isNull);
      expect(s.files, {'/k'});
    });

    test('alias file (LLM_API_KEY_FILE) is used after the own *_FILE', () {
      final s = SecretSettings({
        'LLM_API_KEY_FILE': '/p',
        'ANTHROPIC_API_KEY': 'plain',
      }, readFile: (p) => 'aliased');
      expect(
        s.read('ANTHROPIC_API_KEY', fileAliases: ['LLM_API_KEY_FILE']),
        'aliased',
      );
    });

    test('plain variable still works and warns once (names only)', () {
      final s = SecretSettings({
        'BOT_STORE_KEY': 'plain-key-value',
        'OPENAI_API_KEY': 'sk-plain-value',
      });
      expect(s.read('BOT_STORE_KEY'), 'plain-key-value');
      expect(s.read('BOT_STORE_KEY'), 'plain-key-value');
      expect(s.read('OPENAI_API_KEY'), 'sk-plain-value');
      expect(s.warning, contains('BOT_STORE_KEY, OPENAI_API_KEY'));
      expect(s.warning, isNot(contains('plain-key-value')));
      expect(s.values, {'plain-key-value', 'sk-plain-value'});
    });

    test('a named but unreadable or empty file is an error', () {
      final missing = SecretSettings({
        'BOT_STORE_KEY_FILE': '${tmp.path}/nope',
      });
      expect(() => missing.read('BOT_STORE_KEY'), throwsStateError);
      File('${tmp.path}/empty').writeAsStringSync('  \n');
      final empty = SecretSettings({'BOT_STORE_KEY_FILE': '${tmp.path}/empty'});
      expect(() => empty.read('BOT_STORE_KEY'), throwsStateError);
    });

    test('K7 scrubSecrets hides values longest first', () {
      expect(
        scrubSecrets('key=abcdefgh123 and abcdefgh', [
          'abcdefgh',
          'abcdefgh123',
        ]),
        'key=[redacted] and [redacted]',
      );
      expect(scrubSecrets('short abc', ['abc']), 'short abc');
    });
  });

  group('K4 launch seam', () {
    test('LaunchPlan.start never inherits the parent environment', () async {
      final rec = _Recorder();
      final p =
          await const LaunchPlan(
            '/bin/x',
            ['a'],
            environment: {'CODEX_HOME': '/l'},
          ).start(
            parentEnvironment: {'PATH': '/bin', 'BOT_STORE_KEY': 'k'},
            starter: rec.call,
          );
      await p.exitCode;
      expect(rec.includeParent, isFalse);
      expect(rec.environment, {'PATH': '/bin', 'CODEX_HOME': '/l'});
    });

    test('ModelLauncher wraps through the backend with the K1 env', () async {
      final rec = _Recorder();
      final launcher = ModelLauncher(
        backend: const BwrapIsolation('/b/sandbox.sh', readOnly: ['/opt/x']),
        parentEnvironment: const {'PATH': '/bin', 'OPENAI_API_KEY': 'sk'},
        starter: rec.call,
        windows: false,
      );
      final p = await launcher.start(
        const LaunchPlan(
          'claude',
          ['-p'],
          writable: ['/b/login/claude'],
          environment: {'CLAUDE_CONFIG_DIR': '/b/login/claude'},
        ),
        workingDirectory: '/b/work/cli',
      );
      await p.exitCode;
      expect(rec.executable, '/b/sandbox.sh');
      expect(rec.arguments, [
        '--work',
        '/b/work/cli',
        '--rw',
        '/b/login/claude',
        '--ro',
        '/opt/x',
        '--',
        'claude',
        '-p',
      ]);
      expect(rec.includeParent, isFalse);
      expect(rec.environment, {
        'PATH': '/bin',
        'CLAUDE_CONFIG_DIR': '/b/login/claude',
      });
      expect(rec.workingDirectory, '/b/work/cli');
    });

    test('action view adds --action; sudo backend preserves names', () {
      const plan = LaunchPlan('systemctl', ['status'], view: LaunchView.action);
      expect(
        const BwrapIsolation('/s').wrap(plan, '/w').arguments.first,
        '--action',
      );
      final sudo = const SudoIsolation().wrap(plan, '/w');
      expect(sudo.executable, 'sudo');
      expect(sudo.arguments.take(3), ['-n', '-u', 'model']);
      expect(sudo.arguments, containsAllInOrder(['--', 'systemctl', 'status']));
      final preserve = sudo.arguments.firstWhere(
        (a) => a.startsWith('--preserve-env='),
      );
      for (final n in preserve.substring(15).split(',')) {
        expect(isForbiddenEnvName(n), isFalse, reason: n);
      }
    });
  });

  group('K10 mount check', () {
    late BotLayout layout;
    late List<String> protected;
    setUp(() {
      layout = BotLayout(storePath: '${tmp.path}/bot/state/bot.store');
      Directory(layout.stateDir).createSync(recursive: true);
      protected = protectedPaths(layout, const {});
    });

    test('a bind of the bot folder, of state/ or of / is refused', () {
      for (final src in [
        '${tmp.path}/bot',
        layout.stateDir,
        '${layout.stateDir}/sub',
        '/',
        tmp.path,
      ]) {
        final bad = checkMounts(
          [Mount(src, src)],
          protectedPaths: protected,
          stateDir: layout.stateDir,
        );
        expect(bad, isNotEmpty, reason: src);
      }
    });

    test('work, login and system folders pass', () {
      final bad = checkMounts(
        [
          Mount('${tmp.path}/bot/work', '${tmp.path}/bot/work', writable: true),
          Mount('${tmp.path}/bot/login/claude', 'x', writable: true),
          const Mount('/usr', '/usr'),
        ],
        protectedPaths: protected,
        stateDir: layout.stateDir,
      );
      expect(bad, isEmpty);
    });

    test('a symlink to state/ is resolved and refused', () {
      Link('${tmp.path}/alias').createSync(layout.stateDir);
      final bad = checkMounts(
        [Mount('${tmp.path}/alias', '/x')],
        protectedPaths: protected,
        stateDir: layout.stateDir,
      );
      expect(bad, isNotEmpty);
    });

    test('a store outside the default layout is still protected', () {
      final custom = BotLayout(storePath: '${tmp.path}/elsewhere/my.store');
      final paths = protectedPaths(custom, {
        'BOT_STORE_KEY_FILE': '${tmp.path}/keys/bot.key',
      });
      expect(paths, contains('${tmp.path}/elsewhere/my.store.sqlite-wal'));
      expect(paths, contains('${tmp.path}/keys/bot.key'));
      final bad = checkMounts(
        [Mount('${tmp.path}/keys', '/k')],
        protectedPaths: paths,
        stateDir: custom.stateDir,
      );
      expect(bad.single.path, endsWith('/keys/bot.key'));
      expect(custom.workDir, '${tmp.path}/elsewhere.work');
    });

    test('ModelLauncher refuses such a plan at start', () async {
      final launcher = ModelLauncher(
        backend: _FixedMounts([Mount(layout.stateDir, layout.stateDir)]),
        protectedPaths: protected,
        stateDir: layout.stateDir,
        starter: _Recorder().call,
      );
      await expectLater(
        launcher.start(
          const LaunchPlan('claude', []),
          workingDirectory: '${tmp.path}/bot/work',
        ),
        throwsA(
          isA<IsolationException>().having(
            (e) => e.message,
            'message',
            contains('(K10)'),
          ),
        ),
      );
    });

    test('parseBwrapMounts reads binds and skips tmpfs/symlink/setenv', () {
      final m = parseBwrapMounts([
        'bwrap',
        '--tmpfs',
        '/',
        '--symlink',
        'usr/bin',
        '/bin',
        '--ro-bind',
        '/usr',
        '/usr',
        '--setenv',
        'PATH',
        '/x',
        '--bind',
        '/w',
        '/w',
        '--',
        '--bind',
        '/after',
        '/after',
      ]);
      expect(m.map((e) => '$e'), ['ro /usr -> /usr', 'rw /w -> /w']);
    });
  });

  group('layout', () {
    test('state/ and data/ layouts share the bot folder', () {
      final s = BotLayout(storePath: '/b/x/state/bot.store');
      expect(s.botDir, '/b/x');
      expect(s.workDir, '/b/x/work');
      expect(s.loginDir, '/b/x/login');
      expect(BotLayout(storePath: '/b/x/data/bot.store').botDir, '/b/x');
      expect(BotLayout(storePath: '/data/bot.store').workDir, '/work');
    });

    test('work folder inside state is refused (F5)', () {
      final l = BotLayout(
        storePath: '${tmp.path}/state/bot.store',
        workDir: '${tmp.path}/state/cli',
      );
      expect(l.validate, throwsStateError);
      BotLayout(storePath: '${tmp.path}/state/bot.store').validate();
    });

    test('protectedPaths covers the whole K5 list', () {
      final l = BotLayout(storePath: '/b/state/bot.store');
      final p = protectedPaths(l, {'LLM_API_KEY_FILE': '/b/state/p.key'});
      for (final want in [
        '/b/state/bot.store',
        '/b/state/bot.store.sqlite',
        '/b/state/bot.store.sqlite-wal',
        '/b/state/bot.store.sqlite-shm',
        '/b/state/bot.store.secrets',
        '/b/state/bot.store.llm',
        '/b/state/bot.store.queue',
        '/b/state/bot.key',
        '/b/state/provider.key',
        '/b/state/history.store',
        '/b/state/agent.token',
        '/b/state/agent.sock',
        '/b/state/agent-audit.log',
        '/b/state/p.key',
        '/b/bot.env',
        '/b/run.sh',
        '/b/bot.log',
        '/b/state',
      ]) {
        expect(p, contains(want));
      }
    });
  });

  group('2.0 mode decision', () {
    const pass = ProbeReport();
    const fail = ProbeReport(reachable: ['/b/state/bot.store']);

    test('no model process: not_applicable', () {
      final d = decideIsolation(
        hasModelProcess: false,
        newStore: true,
        markerPresent: false,
      );
      expect(d.mode, IsolationMode.notApplicable);
      expect(d.status, 'not_applicable');
      expect(d.refused, isFalse);
    });

    test('new store + failed probe fails closed and names the path', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: true,
        markerPresent: false,
        probe: fail,
      );
      expect(d.refused, isTrue);
      expect(d.message, contains('/b/state/bot.store'));
    });

    test('old store + failed probe: unisolated with features off', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: false,
        markerPresent: false,
        probe: fail,
      );
      expect(d.refused, isFalse);
      expect(d.mode, IsolationMode.unisolated);
      expect(d.status, 'unisolated');
      expect(d.message, contains('UNISOLATED'));
      expect(d.allowsAgentTools, isFalse);
      expect(d.allowsModelSecrets, isFalse);
      expect(d.allowsCodex, isFalse);
      expect(d.allowsGrant('agent', rootOwner: false), isFalse);
      expect(d.allowsGrant('secrets', rootOwner: false), isFalse);
      expect(d.allowsGrant('agent', rootOwner: true), isTrue);
      expect(d.allowsGrant('chat', rootOwner: false), isTrue);
    });

    test('marker or ISOLATION=required on an old store fails closed', () {
      expect(
        decideIsolation(
          hasModelProcess: true,
          newStore: false,
          markerPresent: true,
          probe: fail,
        ).refused,
        isTrue,
      );
      expect(
        decideIsolation(
          hasModelProcess: true,
          newStore: false,
          markerPresent: false,
          setting: 'required',
          probe: fail,
        ).refused,
        isTrue,
      );
    });

    test('no setting turns a failed probe into a protected start', () {
      for (final setting in [null, '', 'required', 'unisolated', 'off']) {
        final d = decideIsolation(
          hasModelProcess: true,
          newStore: true,
          markerPresent: true,
          setting: setting,
          probe: fail,
        );
        expect(
          d.mode == IsolationMode.required && !d.refused,
          isFalse,
          reason: '$setting',
        );
      }
    });

    test('passed probe: verified, agent tools allowed', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: true,
        markerPresent: false,
        probe: pass,
        backend: 'bwrap',
        checkedAt: DateTime.fromMillisecondsSinceEpoch(1765270000000),
      );
      expect(d.status, 'verified');
      expect(d.allowsAgentTools, isTrue);
      expect(d.toJson(), {
        'mode': 'verified',
        'backend': 'bwrap',
        'checkedAt': 1765270000000,
      });
    });

    // AC-D13 (bridge side): the decision becomes the protocol's status
    // object, which survives the delegation-state codec.
    test('status object for bot-delegation-state', () {
      final at = DateTime.fromMillisecondsSinceEpoch(1765270000000);
      final verified = decideIsolation(
        hasModelProcess: true,
        newStore: true,
        markerPresent: false,
        probe: pass,
        backend: 'bwrap',
        checkedAt: at,
      ).toStatus();
      expect(verified.mode, BotIsolationMode.verified);
      expect(verified.backend, 'bwrap');
      expect(verified.checkedAt, 1765270000000);
      final back = BotIsolationStatus.fromJson(verified.toJson())!;
      expect(back.mode, BotIsolationMode.verified);
      expect(back.checkedAt, 1765270000000);

      final na = decideIsolation(
        hasModelProcess: false,
        newStore: true,
        markerPresent: false,
      );
      expect(na.toStatus().mode, BotIsolationMode.notApplicable);
      expect(na.toJson().containsKey('checkedAt'), isFalse);
      expect(na.toStatus().checkedAt, isNull);

      final legacy = decideIsolation(
        hasModelProcess: true,
        newStore: false,
        markerPresent: false,
        probe: const ProbeReport(reachable: ['/x/state/bot.key']),
        checkedAt: at,
      );
      expect(legacy.toStatus().mode, BotIsolationMode.unisolated);
      expect(legacy.withMessage('m').toStatus().mode, legacy.toStatus().mode);
    });

    test('a probe that never ran does not pass', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: true,
        markerPresent: false,
      );
      expect(d.refused, isTrue);
    });
  });

  group('K5 probe output', () {
    const protected = ['/s/bot.store', '/s/bot.key', '/s'];

    test('nothing reported + END = pass', () {
      final r = parseProbeOutput('E PATH\nE HOME\nEND\n', protected);
      expect(r.passed, isTrue);
    });

    test('every kind of reach fails the probe', () {
      for (final line in [
        'R 0',
        'R 1',
        'R 2',
        'L /s',
        'W /b',
        'P environ',
        'P mem',
        'E BOT_STORE_KEY',
        'E OPENAI_API_KEY',
      ]) {
        final r = parseProbeOutput('$line\nEND\n', protected);
        expect(r.passed, isFalse, reason: line);
        expect(r.describe(), isNot('nothing reachable'));
      }
      expect(parseProbeOutput('R 1\nEND\n', protected).reachable, [
        '/s/bot.key',
      ]);
    });

    test('no END or a non-zero exit never passes', () {
      expect(parseProbeOutput('E PATH\n', protected).passed, isFalse);
      expect(parseProbeOutput('END\n', protected, exitCode: 1).passed, isFalse);
    });

    test('unisolated launcher: the real probe reaches the state', () async {
      // The same probe through a launcher without isolation must fail: it
      // proves the probe is able to see what it looks for.
      final layout = BotLayout(storePath: '${tmp.path}/bot/state/bot.store');
      Directory(layout.stateDir).createSync(recursive: true);
      File(layout.storePath).writeAsStringSync('store');
      File('${layout.stateDir}/bot.key').writeAsStringSync('key');
      final r = await runIsolationProbe(
        launcher: ModelLauncher(
          parentEnvironment: {...Platform.environment, 'BOT_STORE_KEY': 'k'},
        ),
        layout: layout,
        protected: protectedPaths(layout, const {}),
        workingDirectory: layout.workDir,
      );
      expect(r.passed, isFalse);
      expect(r.reachable, contains(layout.storePath));
      expect(r.reachable, contains('${layout.stateDir}/bot.key'));
      expect(r.reachable, contains('${layout.stateDir}/.probe/nested'));
      expect(r.listed, [layout.stateDir]);
      expect(r.written, contains(layout.stateDir));
      expect(r.process, contains('environ'));
      // K1 still applies without isolation.
      expect(r.forbiddenEnv, isEmpty);
      expect(Directory('${layout.stateDir}/.probe').existsSync(), isFalse);
      expect(r.describe(), isNot(contains('store\n')));
    });
  });

  group('marker and file modes', () {
    test('isolation marker', () {
      final store = '${tmp.path}/state/bot.store';
      expect(hasIsolationMarker(store), isFalse);
      writeIsolationMarker(store);
      expect(hasIsolationMarker(store), isTrue);
      expect(File('$store.isolation-epoch').readAsStringSync().trim(), '1');
    });

    test(
      'K6 EncryptedFileStore writes 600 even under a 022 umask',
      () async {
        final key = Uint8List.fromList(List.filled(32, 7));
        final path = '${tmp.path}/s/bot.store';
        final store = await EncryptedFileStore.open(path, key);
        await store.write('a', 'b');
        expect(FileStat.statSync(path).mode & 0x1ff, 0x180); // 0600
        expect(isGroupOrWorldAccessible(path), isFalse);
      },
      skip: Platform.isWindows ? 'no Unix modes' : null,
    );

    test(
      'doctor fails on a readable protected file and a plain secret',
      () async {
        final layout = BotLayout(storePath: '${tmp.path}/b/state/bot.store');
        Directory(layout.stateDir).createSync(recursive: true);
        File(layout.storePath).writeAsStringSync('x');
        await Process.run('chmod', ['700', layout.stateDir]);
        await Process.run('chmod', ['700', layout.botDir]);
        await Process.run('chmod', ['600', layout.storePath]);
        final lines = <String>[];
        final ok = await runDoctor(
          layout: layout,
          env: const {},
          backend: const NoIsolation(),
          hasModelProcess: false,
          out: lines.add,
        );
        expect(ok, 0, reason: lines.join('\n'));
        await Process.run('chmod', ['644', layout.storePath]);
        lines.clear();
        expect(
          await runDoctor(
            layout: layout,
            env: const {},
            backend: const NoIsolation(),
            hasModelProcess: false,
            out: lines.add,
          ),
          1,
        );
        await Process.run('chmod', ['600', layout.storePath]);
        lines.clear();
        expect(
          await runDoctor(
            layout: layout,
            env: const {'BOT_STORE_KEY': 'secret-value-1234'},
            backend: const NoIsolation(),
            hasModelProcess: false,
            out: lines.add,
          ),
          1,
        );
        expect(lines.join('\n'), isNot(contains('secret-value-1234')));
        lines.clear();
        expect(
          await runDoctor(
            layout: layout,
            env: const {},
            backend: const NoIsolation(),
            hasModelProcess: true,
            probes: {
              LaunchView.model: () async =>
                  const ProbeReport(reachable: ['/x']),
            },
            out: lines.add,
          ),
          1,
        );
      },
      skip: Platform.isWindows ? 'no Unix modes' : null,
    );
  });

  test('probe output is parsed from real shell output', () async {
    final p = await Process.start(
      '/bin/sh',
      [
        ...probeArguments(
          bridgePid: 0,
          listTargets: ['${tmp.path}/nope'],
          writeTargets: const [],
          protected: ['${tmp.path}/nope'],
        ),
      ],
      environment: {'PATH': '/usr/bin:/bin'},
      includeParentEnvironment: false,
    );
    final out = await p.stdout.transform(utf8.decoder).join();
    await p.exitCode;
    final r = parseProbeOutput(out, ['${tmp.path}/nope']);
    expect(r.passed, isTrue, reason: out);
    unawaited(p.stderr.drain<void>());
  });
}
