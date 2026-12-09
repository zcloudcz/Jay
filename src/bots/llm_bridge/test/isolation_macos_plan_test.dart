// macOS launch plan of the LLM bridge, on ANY host (spec docs/superpowers/
// specs/2026-12-09-spaces/arch-key-isolation.md 3.2 and 5, AC-D3, AC-D9):
// the installer's model.sb generator, the backend chosen through the HostOs
// seam, and the mode decision with the real ModelLauncher and a fake
// process starter in place of sandbox-exec. This is configuration coverage,
// not verification: the status stays `refused` until
// test/isolation_macos_test.dart passed on a real Mac.
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

/// A starter that checks the sandbox-exec plan and then runs the wrapped
/// command WITHOUT any sandbox: an isolation backend that lets the probe
/// reach everything (AC-D3).
class _Unsandboxed {
  final calls = <List<String>>[];

  Future<Process> call(
    String exe,
    List<String> args, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
  }) {
    calls.add([exe, ...args]);
    expect(exe, '/usr/bin/sandbox-exec');
    expect(args.first, '-p');
    expect(includeParentEnvironment, isFalse);
    return Process.start(
      args[2],
      args.sublist(3),
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: false,
    );
  }
}

/// A starter that stands in for a sandbox that hides everything: the probe
/// child reports nothing reachable.
Future<Process> _sealed(
  String exe,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
}) => Process.start('/bin/sh', [
  '-c',
  'echo END',
], includeParentEnvironment: false);

void main() {
  final installer = File('../../../infra/bots/jay-new-bot.sh').absolute.path;
  late Directory tmp;
  late String home, bots, bot, nodeDir, cliLink, cliReal, modulesRoot;

  setUp(() {
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('jay-macos-')
          .resolveSymbolicLinksSync(),
    );
    home = '${tmp.path}/home';
    bots = '$home/.jay-bots';
    bot = '$bots/t';
    // npm-style CLI in the home folder: bin/claude -> lib/node_modules/...,
    // `#!/usr/bin/env node`, node itself in an nvm-like folder.
    nodeDir = '$home/.nvm/versions/node/v22/bin';
    modulesRoot = '$home/.npm-global/lib/node_modules';
    cliReal = '$modulesRoot/@anthropic-ai/claude-code/cli.js';
    cliLink = '$home/.npm-global/bin/claude';
    Directory(nodeDir).createSync(recursive: true);
    File(cliReal)
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/usr/bin/env node\n');
    File('$nodeDir/node').writeAsStringSync('#!/bin/sh\n');
    Process.runSync('chmod', ['755', cliReal, '$nodeDir/node']);
    Directory('$home/.npm-global/bin').createSync(recursive: true);
    Link(cliLink).createSync(cliReal);
    final r = Process.runSync(
      'bash',
      [
        installer,
        '--write-sandbox-only',
        '--os',
        'Darwin',
        '--arch',
        'arm64',
        '--name',
        't',
        '--owner',
        'CT-AAAA-0001',
        '--provider',
        'claude-cli',
      ],
      environment: {
        'PATH': '$nodeDir:/usr/bin:/bin',
        'HOME': home,
        'JAY_BOTS_DIR': bots,
        'CLAUDE_BIN': cliLink,
      },
      includeParentEnvironment: false,
    );
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    Directory('$bot/state').createSync(recursive: true);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('installer: model.sb generator (configuration only)', () {
    test('denies the home folder, opens only the CLI and node, denies '
        'state and settings LAST', () {
      final f = File('$bot/model.sb');
      expect(f.existsSync(), isTrue);
      expect(f.statSync().modeString(), 'rw-------');
      expect(File('$bot/sandbox.sh').existsSync(), isFalse);
      final p = f.readAsStringSync();
      final lines = p.split('\n');
      expect(lines, containsAllInOrder(['(version 1)', '(allow default)']));
      expect(p, contains('(deny file-write*)\n'));
      expect(
        p,
        contains('(deny file-read* file-write* (subpath ${sbplString(home)}))'),
      );
      expect(
        p,
        contains('(allow file-read* (subpath ${sbplString(modulesRoot)}))'),
      );
      expect(
        p,
        contains('(allow file-read* (literal ${sbplString(cliLink)}))'),
      );
      expect(
        p,
        contains('(allow file-read* (subpath ${sbplString(nodeDir)}))'),
      );
      expect(
        p,
        contains('(allow file-read-metadata (literal ${sbplString(home)}))'),
      );
      // Nothing that holds bot state or the user's other data is opened.
      for (final hidden in [bot, bots, home, '$home/.claude']) {
        expect(
          p,
          isNot(contains('(allow file-read* (subpath ${sbplString(hidden)}))')),
          reason: hidden,
        );
      }
      final lastAllow = lines.lastIndexWhere(
        (l) => l.startsWith('(allow file-read*'),
      );
      for (final d in ['state', 'data', 'bot.env', 'run.sh', 'bot.log']) {
        final i = lines.indexOf(
          '(deny file-read* file-write* (subpath ${sbplString('$bot/$d')}))',
        );
        expect(i, greaterThan(lastAllow), reason: d);
      }
    });

    test('K10 accepts the generated profile and the launch adds the work '
        'and login folders', () async {
      final layout = BotLayout(storePath: '$bot/state/bot.store');
      final prot = protectedPaths(layout, const {});
      final backend = SandboxExecIsolation(
        '$bot/model.sb',
        protectedPaths: prot,
        stateDir: layout.stateDir,
      );
      final launcher = ModelLauncher(
        backend: backend,
        protectedPaths: prot,
        stateDir: layout.stateDir,
      );
      final plan = LaunchPlan(
        cliLink,
        const ['--version'],
        writable: ['$bot/login/claude'],
      );
      await launcher.checkPlan(plan, '$bot/work/cli');
      final mounts = await backend.mounts(plan, '$bot/work/cli');
      expect(
        mounts
            .where((m) => m.writable && m.source.startsWith(bot))
            .map((m) => m.source),
        unorderedEquals(['$bot/work/cli', '$bot/login/claude']),
      );
    });
  });

  group('HostOs.macos launch plan through prepareIsolation (AC-D3)', () {
    Map<String, String> env(Map<String, String> extra) => {
      'PATH': '/usr/bin:/bin',
      'HOME': home,
      'CALLTYPE_API_URL': 'https://api.example.invalid',
      'ALLOWED_HANDLES': 'CT-AAAA-0001',
      'BOT_STORE_PATH': '$bot/state/bot.store',
      'BOT_STORE_KEY': 'must-not-leak',
      'LLM_PROVIDER': 'claude-cli',
      'CLAUDE_BIN': '/bin/true',
      ...extra,
    };

    Future<IsolationSetup> prepare(
      Map<String, String> e,
      ProcessStarter starter,
    ) => prepareIsolation(
      LlmConfig.fromEnvironment(e),
      e,
      os: HostOs.macos,
      starter: starter,
    );

    Matcher refused(String text) => throwsA(
      isA<IsolationStartException>().having(
        (x) => x.message,
        'message',
        contains(text),
      ),
    );

    test('the backend for macOS is sandbox-exec with model.sb, unverified', () {
      final b = isolationBackendFor(
        LlmConfig.fromEnvironment(env({})),
        env({}),
        os: HostOs.macos,
      );
      expect(b, isA<SandboxExecIsolation>());
      expect((b as SandboxExecIsolation).profilePath, '$bot/model.sb');
      expect(b.verified, isFalse);
      expect(
        isolationBackendFor(
          LlmConfig.fromEnvironment(env({})),
          env({}),
          os: HostOs.linux,
        ),
        isA<NoIsolation>(),
      );
    });

    test('NEW store, a backend that lets the probe reach state: exit 78 '
        'naming the path; the plan really was sandbox-exec -p', () async {
      final starter = _Unsandboxed();
      await expectLater(prepare(env({}), starter.call), refused('$bot/state'));
      final call = starter.calls.single;
      expect(call[0], '/usr/bin/sandbox-exec');
      expect(
        call[2],
        contains(
          '(deny file-read* file-write* (subpath '
          '${sbplString('$bot/state/bot.store')}))',
        ),
      );
      expect(call[3], '/bin/sh'); // the probe
    });

    test('OLD store, the same leaking backend: unisolated, features off, no '
        'sandbox for the children', () async {
      File('$bot/state/bot.store').writeAsStringSync('old');
      final s = await prepare(env({'AGENT_TOOLS': 'on'}), _Unsandboxed().call);
      expect(s.decision.status, 'unisolated');
      expect(s.decision.backend, 'sandbox-exec');
      expect(s.decision.allowsAgentTools, isFalse);
      expect(s.decision.allowsModelSecrets, isFalse);
      expect(s.launcher.backend, isA<NoIsolation>());
      expect(s.warnings.join('\n'), contains('UNISOLATED'));
    });

    test('a probe that PASSES does not make a protected start while the '
        'macOS row is refused (AC-D9)', () async {
      await expectLater(prepare(env({}), _sealed), refused('not verified'));
      File('$bot/state/bot.store').writeAsStringSync('old');
      final s = await prepare(env({}), _sealed);
      expect(s.probes[LaunchView.model]!.passed, isTrue);
      expect(s.decision.status, 'unisolated');
      // No setting turns it into a protected start.
      await expectLater(
        prepare(env({'ISOLATION': 'required'}), _sealed),
        refused('not verified'),
      );
      writeIsolationMarker('$bot/state/bot.store');
      await expectLater(prepare(env({}), _sealed), refused('not verified'));
    });

    test('Codex as primary refuses on an old store (unisolated)', () async {
      File('$bot/state/bot.store').writeAsStringSync('old');
      await expectLater(
        prepare(
          env({'LLM_PROVIDER': 'codex-cli', 'CODEX_BIN': '/bin/true'}),
          _sealed,
        ),
        refused('Codex'),
      );
    });
  });
}
