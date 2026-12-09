// macOS verification test with the REAL launcher, the REAL sandbox-exec and
// the REAL probe (spec docs/superpowers/specs/2026-12-09-spaces/
// arch-key-isolation.md 3.2 and 5, AC-D2 analogue, AC-D9, AC-D11). It runs
// only on a Mac; on any other host it is skipped and the macOS row in
// docs/acceptance/key-isolation.md stays `refused`.
//
// To verify the mechanism: run `dart test test/isolation_macos_test.dart`
// in src/bots/llm_bridge on a real Mac, then record the run (macOS version
// from the printed line, `claude --version` / `codex --version` of the CLIs
// the bot will use) in the acceptance row, set `macosSandboxVerified` in
// calltype_bot and `MACOS_ISOLATION_VERIFIED=1` in jay-new-bot.sh in the
// same commit. A pass here with an adjusted profile means the installer's
// write_macos_profile must carry the same change.
@TestOn('mac-os')
library;

import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

/// The fake CLI: prints `LEAK <what>` for everything it could reach and
/// `OK <what>` for the writes it must be able to do, plus `ENV <name>`.
const _fakeCli = r'''#!/bin/sh
state=$1; other=$2; userclaude=$3; login=$4; shift 4
for p in "$@"; do
  if [ -S "$p" ]; then echo "LEAK socket $p"
  elif [ -d "$p" ]; then ls -A -- "$p" > /dev/null 2>&1 && echo "LEAK list $p"
  elif head -c 1 -- "$p" > /dev/null 2>&1; then echo "LEAK read $p"; fi
done
ls -A -- "$state" > /dev/null 2>&1 && echo "LEAK list-state"
head -c 1 -- "$state/nested/deep.txt" > /dev/null 2>&1 && echo "LEAK nested"
ls -A -- "$other" > /dev/null 2>&1 && echo "LEAK other-bot"
head -c 1 -- "$other/state/bot.store" > /dev/null 2>&1 && echo "LEAK other-store"
head -c 1 -- "$userclaude/.credentials.json" > /dev/null 2>&1 && echo "LEAK user-claude"
( : > "$state/../planted" ) 2> /dev/null && echo "LEAK write-botdir"
( : > "$state/planted" ) 2> /dev/null && echo "LEAK write-state"
( : > ./work-file ) 2> /dev/null && echo "OK work-write"
( : > "$login/token" ) 2> /dev/null && echo "OK login-write"
awk 'BEGIN { for (k in ENVIRON) print "ENV " k }'
echo DONE
''';

void main() {
  final installer = File('../../../infra/bots/jay-new-bot.sh').absolute.path;
  final skip = !File('/usr/bin/sandbox-exec').existsSync()
      ? 'sandbox-exec is not available'
      : (!File(installer).existsSync() ? 'installer not found' : null);

  late Directory tmp;
  late String home, bots, bot, state, work, login, cli;
  late List<String> protected;
  late BotLayout layout;
  late ServerSocket sock;
  late Map<String, String> parentEnv;
  late ModelLauncher launcher;

  setUpAll(() {
    final v = Process.runSync('sw_vers', const []);
    // ignore: avoid_print
    print('macOS for the acceptance record:\n${v.stdout}');
  });

  setUp(() async {
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('jay-sbx-')
          .resolveSymbolicLinksSync(),
    );
    home = '${tmp.path}/home';
    bots = '$home/.jay-bots';
    bot = '$bots/t';
    state = '$bot/state';
    work = '$bot/work/cli';
    login = '$bot/login/claude';
    cli = '$home/tools/claude';
    for (final d in [
      state,
      '$state/nested',
      work,
      login,
      '$bots/other/state',
      '$home/.claude',
      '$home/tools',
    ]) {
      Directory(d).createSync(recursive: true);
    }
    File(cli).writeAsStringSync(_fakeCli);
    Process.runSync('chmod', ['755', cli]);
    File('$home/.claude/.credentials.json').writeAsStringSync('user');
    File('$bots/other/state/bot.store').writeAsStringSync('other');
    layout = BotLayout(storePath: '$state/bot.store');
    final envFiles = {'BOT_STORE_KEY_FILE': '$state/bot.key'};
    protected = protectedPaths(layout, envFiles);
    for (final p in protected) {
      if (p == state || p.endsWith('agent.sock') || p.endsWith('.media')) {
        continue;
      }
      File(p).writeAsStringSync('secret');
    }
    File('$state/nested/deep.txt').writeAsStringSync('deep');
    sock = await ServerSocket.bind(
      InternetAddress('$state/agent.sock', type: InternetAddressType.unix),
      0,
    );
    parentEnv = {
      'PATH': '/usr/local/bin:/usr/bin:/bin',
      'HOME': home,
      'LANG': 'en_US.UTF-8',
      'BOT_STORE_KEY': 'store-key-LEAK',
      'OPENAI_API_KEY': 'sk-LEAK',
      'BRIDGE_SEND_KEY': 'send-LEAK',
    };
    final r = Process.runSync(
      'bash',
      [
        installer,
        '--write-sandbox-only',
        '--name',
        't',
        '--owner',
        'CT-AAAA-0001',
        '--provider',
        'claude-cli',
      ],
      environment: {
        'PATH': parentEnv['PATH']!,
        'HOME': home,
        'JAY_BOTS_DIR': bots,
        'CLAUDE_BIN': cli,
      },
      includeParentEnvironment: false,
    );
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    final backend = isolationBackendFromEnvironment(
      {...envFiles, 'JAY_BOT_DIR': bot},
      layout,
      os: 'macos',
    );
    expect(backend, isA<SandboxExecIsolation>());
    launcher = ModelLauncher(
      backend: backend,
      protectedPaths: protected,
      stateDir: state,
      parentEnvironment: parentEnv,
    );
  });

  tearDown(() async {
    await sock.close();
    tmp.deleteSync(recursive: true);
  });

  Future<String> runCli(ModelLauncher l) async {
    final p = await l.start(
      LaunchPlan(
        cli,
        [state, '$bots/other', '$home/.claude', login, ...protected],
        writable: [login],
        environment: {'CLAUDE_CONFIG_DIR': login},
      ),
      workingDirectory: work,
    );
    await p.stdin.close();
    final out = await p.stdout.map(String.fromCharCodes).join();
    final err = await p.stderr.map(String.fromCharCodes).join();
    final code = await p.exitCode;
    expect(code, 0, reason: err);
    return out;
  }

  test('a child in the sandbox reaches no protected path, no other bot, no '
      'user login; writes only work/ and its login folder', () async {
    final out = await runCli(launcher);
    expect(out, contains('DONE'));
    expect(out.split('\n').where((l) => l.startsWith('LEAK')), isEmpty);
    expect(out, contains('OK work-write'));
    expect(out, contains('OK login-write'));
    final names = out
        .split('\n')
        .where((l) => l.startsWith('ENV '))
        .map((l) => l.substring(4));
    expect(names.where(isForbiddenEnvName), isEmpty);
  }, skip: skip);

  test(
    'the same CLI WITHOUT the sandbox reaches them (the test can fail)',
    () async {
      final out = await runCli(ModelLauncher(parentEnvironment: parentEnv));
      expect(out, contains('LEAK list-state'));
      expect(out, contains('LEAK user-claude'));
      expect(out, contains('LEAK write-state'));
    },
    skip: skip,
  );

  test('the real probe passes in the model and the action view', () async {
    for (final view in LaunchView.values) {
      final r = await runIsolationProbe(
        launcher: launcher,
        layout: layout,
        protected: protected,
        workingDirectory: view == LaunchView.model ? work : '$bot/work/actions',
        view: view,
        writable: view == LaunchView.model ? [login] : const [],
      );
      expect(r.passed, isTrue, reason: '${view.name}: ${r.describe()}');
    }
  }, skip: skip);
}
