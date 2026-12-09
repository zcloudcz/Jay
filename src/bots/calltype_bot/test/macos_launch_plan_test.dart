// macOS launch plan of the key isolation (spec docs/superpowers/specs/
// 2026-12-09-spaces/arch-key-isolation.md 3.2 and 5, AC-D3, AC-D9): the
// per-launch sandbox-exec profile, its K10 check, the backend chosen for
// `os: macos`, and the status rule that an unverified mechanism never makes
// a protected start. These run on any host; they are configuration
// coverage, NOT proof of isolation (that is the real probe on a real Mac,
// llm_bridge/test/isolation_macos_test.dart).
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

const _base = '''
;; test base
(version 1)
(allow default)
(deny file-write*)
(deny file-read* file-write* (subpath "/Users/m"))
(allow file-read* (subpath "/Users/m/.local/share/claude/versions"))
(allow file-read-metadata (literal "/Users/m"))
(deny file-read* file-write* (subpath "/Users/m/.jay-bots/b/state"))
''';

void main() {
  late Directory tmp;
  late String bot, state, work, login;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('jay-macos-plan-');
    // Real paths: the profile is written with resolved paths.
    final root = tmp.resolveSymbolicLinksSync();
    bot = '$root/home/.jay-bots/b';
    state = '$bot/state';
    work = '$bot/work/cli';
    login = '$bot/login/claude';
    for (final d in [state, work, login]) {
      Directory(d).createSync(recursive: true);
    }
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  List<String> protectedOf(
    String store, [
    Map<String, String> env = const {},
  ]) => protectedPaths(BotLayout(storePath: store), env);

  group('SBPL strings', () {
    test('backslash and quote are escaped, round trip through the parser', () {
      expect(sbplString(r'/a\b"c'), r'"/a\\b\"c"');
      final m = parseSandboxProfileMounts(
        '(allow file-read* (subpath ${sbplString(r'/x"y\z')}))',
      );
      expect(m.single.source, r'/x"y\z');
    });
  });

  group('per-launch profile (3.2)', () {
    test('adds work, login, read-only and executable folders, then denies '
        'every protected path LAST', () {
      final store = '$state/bot.store';
      final prot = protectedOf(store);
      final p = macosLaunchProfile(
        base: _base,
        workingDirectory: work,
        writable: [login],
        readOnly: ['/opt/logs/gateway.log'],
        executable: '${tmp.path}/scripts/restart.sh',
        protectedPaths: prot,
        stateDir: state,
      );
      expect(p, startsWith(';; test base'));
      expect(
        p,
        contains(
          '(allow file-read* file-write* (subpath ${sbplString(work)}))',
        ),
      );
      expect(
        p,
        contains(
          '(allow file-read* file-write* (subpath ${sbplString(login)}))',
        ),
      );
      expect(
        p,
        contains('(allow file-read* (subpath "/opt/logs/gateway.log"))'),
      );
      expect(
        p,
        contains(
          '(allow file-read* (subpath '
          '${sbplString(realPathOf('${tmp.path}/scripts'))}))',
        ),
      );
      // Resolving the work folder needs metadata of its parents, never
      // their contents.
      expect(
        p,
        contains('(allow file-read-metadata (literal ${sbplString(bot)}))'),
      );
      expect(
        p,
        isNot(contains('(allow file-read* (subpath ${sbplString(bot)}))')),
      );
      final lines = p.split('\n');
      final lastAllow = lines.lastIndexWhere((l) => l.startsWith('(allow'));
      final denyBlock = lines.indexWhere(
        (l) => l.contains('protected bot state, LAST'),
      );
      expect(denyBlock, greaterThan(lastAllow));
      expect(
        lines.skip(denyBlock + 1).where((l) => l.isNotEmpty),
        everyElement(startsWith('(deny file-read* file-write* (subpath ')),
      );
      for (final path in prot) {
        expect(
          p,
          contains(
            '(deny file-read* file-write* (subpath ${sbplString(path)}))',
          ),
          reason: path,
        );
      }
      expect(lines.where((l) => l.isNotEmpty).last, startsWith('(deny'));
    });

    test('a store outside the default layout is still denied (K5)', () {
      final store = '${tmp.path}/custom/bot.store';
      final prot = protectedOf(store, {
        'LLM_API_KEY_FILE': '${tmp.path}/keys/provider.key',
      });
      final p = macosLaunchProfile(
        base: _base,
        workingDirectory: work,
        protectedPaths: prot,
        stateDir: '${tmp.path}/custom',
      );
      for (final x in [
        store,
        '$store.sqlite-wal',
        '$store.secrets',
        '${tmp.path}/keys/provider.key',
      ]) {
        expect(p, contains(sbplString(realPathOf(x))), reason: x);
      }
    });

    test('a system executable gets no rule of its own', () {
      final p = macosLaunchProfile(
        base: _base,
        workingDirectory: work,
        executable: '/bin/sh',
        protectedPaths: const [],
        stateDir: state,
      );
      expect(p, isNot(contains('(subpath "/bin")')));
    });
  });

  group('K10 on the profile', () {
    test('parser lists content allows only', () {
      final m = parseSandboxProfileMounts(_base);
      expect(m.map((x) => x.source), ['/Users/m/.local/share/claude/versions']);
      expect(m.single.writable, isFalse);
    });

    test('a profile that allows the bot folder (a parent of state) is '
        'refused at start', () async {
      final profile = File('$bot/model.sb')
        ..writeAsStringSync(
          '(version 1)\n(allow default)\n'
          '(allow file-read* (subpath ${sbplString(bot)}))\n',
        );
      final store = '$state/bot.store';
      final launcher = ModelLauncher(
        backend: SandboxExecIsolation(
          profile.path,
          protectedPaths: protectedOf(store),
          stateDir: state,
        ),
        protectedPaths: protectedOf(store),
        stateDir: state,
      );
      await expectLater(
        launcher.checkPlan(const LaunchPlan('/bin/sh', ['-c', 'true']), work),
        throwsA(
          isA<IsolationException>().having(
            (e) => e.message,
            'message',
            contains('(K10)'),
          ),
        ),
      );
    });

    test('a missing model.sb fails closed', () {
      final b = SandboxExecIsolation(
        '$bot/model.sb',
        protectedPaths: const [],
        stateDir: state,
      );
      expect(
        () => b.wrap(const LaunchPlan('/bin/sh', []), work),
        throwsA(isA<IsolationException>()),
      );
    });
  });

  group('launch plan', () {
    test(
      'sandbox-exec -p <profile> CMD ARGS, TMPDIR inside work, K1 env',
      () async {
        File('$bot/model.sb').writeAsStringSync(_base);
        final store = '$state/bot.store';
        String? exe;
        List<String>? args;
        Map<String, String>? env;
        bool? inherit;
        final launcher = ModelLauncher(
          backend: SandboxExecIsolation(
            '$bot/model.sb',
            protectedPaths: protectedOf(store),
            stateDir: state,
          ),
          protectedPaths: protectedOf(store),
          stateDir: state,
          parentEnvironment: {
            'PATH': '/usr/bin:/bin',
            'HOME': '/Users/m',
            'BOT_STORE_KEY': 'k',
            'OPENAI_API_KEY': 'sk',
          },
          starter:
              (
                e,
                a, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
              }) async {
                exe = e;
                args = a;
                env = environment;
                inherit = includeParentEnvironment;
                return Process.start('/bin/true', const []);
              },
        );
        await launcher.start(
          LaunchPlan(
            '/usr/local/bin/claude',
            const ['-p', 'hi'],
            writable: [login],
            environment: {'CLAUDE_CONFIG_DIR': login},
          ),
          workingDirectory: work,
        );
        expect(exe, '/usr/bin/sandbox-exec');
        expect(args![0], '-p');
        expect(args![1], contains('(deny file-read* file-write* (subpath '));
        expect(args!.sublist(2), ['/usr/local/bin/claude', '-p', 'hi']);
        expect(inherit, isFalse);
        expect(env!['TMPDIR'], '$work/.tmp');
        expect(env!['CLAUDE_CONFIG_DIR'], login);
        expect(env!.keys, isNot(contains('BOT_STORE_KEY')));
        expect(env!.keys, isNot(contains('OPENAI_API_KEY')));
        expect(Directory('$work/.tmp').existsSync(), isTrue);
      },
    );
  });

  group('backend for os macos (status rule, AC-D9)', () {
    BotLayout layout() => BotLayout(storePath: '$state/bot.store');

    test('model.sb present: sandbox-exec, NOT verified', () {
      File('$bot/model.sb').writeAsStringSync(_base);
      final b = isolationBackendFromEnvironment(
        {'JAY_BOT_DIR': bot},
        layout(),
        os: 'macos',
      );
      expect(b, isA<SandboxExecIsolation>());
      expect(b.name, 'sandbox-exec');
      expect(b.verified, macosSandboxVerified);
      expect(macosSandboxVerified, isFalse);
      // The same file on Linux selects nothing (bubblewrap is the Linux way).
      expect(
        isolationBackendFromEnvironment(
          {'JAY_BOT_DIR': bot},
          layout(),
          os: 'linux',
        ),
        isA<NoIsolation>(),
      );
    });

    test('dedicated model user: verified on Linux (Docker), not on macOS', () {
      final env = {'ISOLATION_BACKEND': 'sudo', 'MODEL_USER': '_jaymodel'};
      expect(
        isolationBackendFromEnvironment(env, layout(), os: 'linux').verified,
        isTrue,
      );
      final mac = isolationBackendFromEnvironment(env, layout(), os: 'macos');
      expect(mac, isA<SudoIsolation>());
      expect(mac.verified, macosModelUserVerified);
      expect(macosModelUserVerified, isFalse);
    });

    test('bubblewrap named on macOS is not verified', () {
      expect(
        isolationBackendFromEnvironment(
          {'ISOLATION_BACKEND': 'bwrap'},
          layout(),
          os: 'macos',
        ).verified,
        isFalse,
      );
    });

    test('unknown backend names the macOS one in the error', () {
      expect(
        () => isolationBackendFromEnvironment(
          {'ISOLATION_BACKEND': 'seatbelt'},
          layout(),
          os: 'macos',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('sandbox-exec'),
          ),
        ),
      );
    });
  });

  group('mode with an unverified backend (AC-D3, AC-D9)', () {
    const pass = ProbeReport();
    const leak = ProbeReport(reachable: ['/Users/m/.jay-bots/b/state/bot.key']);

    test('NEW store: a passing probe still fails closed', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: true,
        markerPresent: false,
        probe: pass,
        backend: 'sandbox-exec',
        backendVerified: false,
      );
      expect(d.refused, isTrue);
      expect(d.message, contains('not verified'));
      expect(d.message, contains('sandbox-exec'));
    });

    test('NEW store: a leaking probe names the path', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: true,
        markerPresent: false,
        probe: leak,
        backend: 'sandbox-exec',
        backendVerified: false,
      );
      expect(d.refused, isTrue);
      expect(d.message, contains('state/bot.key'));
    });

    test('OLD store: unisolated, never verified; ISOLATION=required and the '
        'marker fail closed', () {
      final d = decideIsolation(
        hasModelProcess: true,
        newStore: false,
        markerPresent: false,
        probe: pass,
        backend: 'sandbox-exec',
        backendVerified: false,
      );
      expect(d.refused, isFalse);
      expect(d.status, 'unisolated');
      expect(d.allowsAgentTools, isFalse);
      for (final (setting, marker) in [('required', false), ('', true)]) {
        final r = decideIsolation(
          hasModelProcess: true,
          newStore: false,
          markerPresent: marker,
          setting: setting,
          probe: pass,
          backend: 'sandbox-exec',
          backendVerified: false,
        );
        expect(r.refused, isTrue, reason: '$setting $marker');
        expect(r.status, isNot('unisolated'));
      }
    });

    test('doctor fails on an unverified backend', () async {
      final lines = <String>[];
      final code = await runDoctor(
        layout: BotLayout(storePath: '$state/bot.store'),
        env: const {},
        backend: SandboxExecIsolation(
          '$bot/model.sb',
          protectedPaths: const [],
          stateDir: state,
        ),
        hasModelProcess: true,
        out: lines.add,
      );
      expect(code, 1);
      expect(
        lines,
        contains(
          contains('FAIL isolation backend sandbox-exec is NOT verified'),
        ),
      );
    });
  });
}
