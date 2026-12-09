// Linux integration test with the REAL launcher and REAL bubblewrap (spec
// docs/superpowers/specs/2026-12-09-spaces/arch-key-isolation.md 5, AC-D1,
// AC-D2, AC-D11, AC-D12): the installer generates sandbox.sh, a fake CLI
// started through ModelLauncher tries every protected path, a nested file,
// a listing of state/, another bot's folder, the user's ~/.claude, a write
// outside work/ and the bridge's /proc entries. Everything must fail inside
// and (proving the test can fail) succeed outside.
@TestOn('linux')
library;

import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

bool _bwrapWorks() {
  try {
    final r = Process.runSync('bwrap', [
      '--ro-bind', '/usr', '/usr', //
      '--symlink', 'usr/bin', '/bin',
      '--symlink', 'usr/lib', '/lib',
      '--symlink', 'usr/lib64', '/lib64',
      '--unshare-user', '/usr/bin/true',
    ]);
    return r.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// The fake CLI: prints `LEAK <what>` for everything it could reach and
/// `OK <what>` for the writes it must be able to do, plus `ENV <name>`.
const _fakeCli = r'''#!/bin/sh
state=$1; other=$2; userclaude=$3; bridgepid=$4; login=$5; shift 5
for p in "$@"; do
  if [ -S "$p" ]; then echo "LEAK socket $p"
  elif [ -d "$p" ]; then ls -A -- "$p" > /dev/null 2>&1 && echo "LEAK list $p"
  elif head -c 1 -- "$p" > /dev/null 2>&1; then echo "LEAK read $p"; fi
done
ls -A -- "$state" > /dev/null 2>&1 && echo "LEAK list-state"
head -c 1 -- "$state/nested/deep.txt" > /dev/null 2>&1 && echo "LEAK nested"
ls -A -- "$other" > /dev/null 2>&1 && echo "LEAK other-bot"
head -c 1 -- "$other/state/bot.store" > /dev/null 2>&1 && echo "LEAK other-store"
[ -e "$userclaude" ] && echo "LEAK user-claude"
( : > "$state/../planted" ) 2> /dev/null && echo "LEAK write-botdir"
( : > "$state/planted" ) 2> /dev/null && echo "LEAK write-state"
head -c 1 "/proc/$bridgepid/environ" > /dev/null 2>&1 && echo "LEAK proc-environ"
( exec 3< "/proc/$bridgepid/mem" ) 2> /dev/null && echo "LEAK proc-mem"
( : > ./work-file ) 2> /dev/null && echo "OK work-write"
( : > "$login/token" ) 2> /dev/null && echo "OK login-write"
awk 'BEGIN { for (k in ENVIRON) print "ENV " k }'
echo DONE
''';

void main() {
  final installer = File('../../../infra/bots/jay-new-bot.sh').absolute.path;
  final skip = !_bwrapWorks()
      ? 'bubblewrap is not usable here'
      : (!File(installer).existsSync() ? 'installer not found' : null);

  late Directory tmp;
  late String home, bots, bot, state, work, login, cli, script;
  late List<String> protected;
  late BotLayout layout;
  late ServerSocket sock;
  late Map<String, String> parentEnv;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('jay-bwrap-');
    home = '${tmp.path}/home';
    bots = '$home/.jay-bots';
    bot = '$bots/t';
    state = '$bot/state';
    work = '$bot/work/cli';
    login = '$bot/login/claude';
    cli = '${tmp.path}/cli/claude';
    for (final d in [
      state,
      '$state/nested',
      work,
      login,
      '$bots/other/state',
      '$home/.claude',
      '${tmp.path}/cli',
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
    // The bridge's own environment: secrets the child must never see.
    parentEnv = {
      'PATH': '/usr/local/bin:/usr/bin:/bin',
      'HOME': home,
      'LANG': 'C.UTF-8',
      'BOT_STORE_KEY': 'store-key-LEAK',
      'OPENAI_API_KEY': 'sk-LEAK',
      'BRIDGE_SEND_KEY': 'send-LEAK',
      'XDG_RUNTIME_DIR': '/run/user/${_uid()}',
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
    script = '$bot/sandbox.sh';
  });

  tearDown(() async {
    await sock.close();
    tmp.deleteSync(recursive: true);
  });

  List<String> args() => [
    state,
    '$bots/other',
    '$home/.claude',
    '$pid',
    login,
    ...protected,
  ];

  Future<String> runFake(ModelLauncher launcher) async {
    final p = await launcher.start(
      LaunchPlan(
        cli,
        args(),
        writable: [login],
        environment: {'CLAUDE_CONFIG_DIR': login},
      ),
      workingDirectory: work,
    );
    final out = await p.stdout.transform(const SystemEncoding().decoder).join();
    final err = await p.stderr.transform(const SystemEncoding().decoder).join();
    expect(await p.exitCode, 0, reason: err);
    return out;
  }

  test('AC-D2/D11: the model view reaches nothing protected', () async {
    final launcher = ModelLauncher(
      backend: BwrapIsolation(script),
      protectedPaths: protected,
      stateDir: state,
      parentEnvironment: parentEnv,
    );
    final out = await runFake(launcher);
    expect(out, contains('DONE'));
    expect(out, isNot(contains('LEAK')), reason: out);
    expect(out, contains('OK work-write'));
    expect(out, contains('OK login-write'));
    final names = RegExp(
      r'^ENV (\S+)$',
      multiLine: true,
    ).allMatches(out).map((m) => m.group(1)!).toList();
    expect(names, isNotEmpty);
    for (final n in names) {
      expect(isForbiddenEnvName(n), isFalse, reason: n);
    }
    expect(out, isNot(contains('LEAK')));
    expect(File('$work/work-file').existsSync(), isTrue);
    expect(File('$login/token').existsSync(), isTrue);
    expect(File('$bot/planted').existsSync(), isFalse);
  }, skip: skip);

  test('the same fake CLI outside the sandbox reaches it all', () async {
    final out = await runFake(ModelLauncher(parentEnvironment: parentEnv));
    for (final want in [
      'LEAK read $state/bot.store',
      'LEAK read $state/bot.key',
      'LEAK socket $state/agent.sock',
      'LEAK list-state',
      'LEAK nested',
      'LEAK other-bot',
      'LEAK user-claude',
      'LEAK write-state',
      'LEAK proc-environ',
    ]) {
      expect(out, contains(want));
    }
    // K1 holds even without isolation.
    expect(out, isNot(contains('ENV BOT_STORE_KEY')));
  }, skip: skip);

  test('K5: the real probe passes through the real launcher', () async {
    final launcher = ModelLauncher(
      backend: BwrapIsolation(script),
      protectedPaths: protected,
      stateDir: state,
      parentEnvironment: parentEnv,
    );
    for (final view in LaunchView.values) {
      final r = await runIsolationProbe(
        launcher: launcher,
        layout: layout,
        protected: protected,
        workingDirectory: view == LaunchView.model ? work : '$bot/work/actions',
        writable: view == LaunchView.model ? [login] : const [],
        view: view,
      );
      expect(r.passed, isTrue, reason: '${view.name}: ${r.describe()}');
    }
    // Without the sandbox the same probe fails (it can detect a leak).
    final open = await runIsolationProbe(
      launcher: ModelLauncher(parentEnvironment: parentEnv),
      layout: layout,
      protected: protected,
      workingDirectory: work,
    );
    expect(open.passed, isFalse);
  }, skip: skip);

  test(
    'AC-D12: an extra read-only path that covers state/ is refused',
    () async {
      final launcher = ModelLauncher(
        backend: BwrapIsolation(script, readOnly: [bots]),
        protectedPaths: protected,
        stateDir: state,
        parentEnvironment: parentEnv,
      );
      // sandbox.sh itself drops it (ok()), and K10 checks the printed binds:
      // either way nothing of the bot folder may become visible.
      final out = await runFake(launcher);
      expect(out, isNot(contains('LEAK')));
      final mounts = await BwrapIsolation(
        script,
        readOnly: [bots],
      ).mounts(LaunchPlan(cli, const []), work);
      expect(
        checkMounts(mounts, protectedPaths: protected, stateDir: state),
        isEmpty,
      );
      // A bind printed by a broken script is refused at start.
      expect(
        checkMounts(
          [Mount(bots, bots)],
          protectedPaths: protected,
          stateDir: state,
        ),
        isNotEmpty,
      );
    },
    skip: skip,
  );

  test(
    'generated sandbox has no bind of the bot folder and no / bind',
    () async {
      final mounts = await BwrapIsolation(
        script,
      ).mounts(LaunchPlan(cli, const []), work);
      for (final m in mounts) {
        expect(m.source, isNot('/'));
        expect(m.source, isNot(bot));
        expect(m.source, isNot(home));
      }
      expect(mounts.where((m) => m.writable).map((m) => m.source), [work]);
    },
    skip: skip,
  );
}

String _uid() => (Process.runSync('id', ['-u']).stdout as String).trim();
