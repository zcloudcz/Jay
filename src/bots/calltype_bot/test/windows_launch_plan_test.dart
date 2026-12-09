// Windows launch plan of the key isolation (spec docs/superpowers/specs/
// 2026-12-09-spaces/arch-key-isolation.md 3.3 and 5, AC-D1, AC-D3, AC-D9):
// the logon helper plan, the child environment, the helper's command line
// and environment block, K10 with Windows paths, the PowerShell probe and
// the status rule. These run on any host through the `windows`/`os` seam;
// they are configuration coverage, NOT proof of isolation (that is the
// real probe on a real Windows machine,
// llm_bridge/test/isolation_windows_test.dart).
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

const _bot = r'C:\Users\Jan Novak\.jay-bots\b';
const _state = '$_bot\\state';
const _work = '$_bot\\work\\cli';
const _login = '$_bot\\login\\claude';
const _helper = '$_bot\\app\\bin\\llm_bridge.exe';

/// A Windows parent environment with every kind of secret a bridge may
/// carry (old installs export all of bot.env.json).
const _parent = {
  'Path': r'C:\Windows\system32;C:\Program Files\nodejs',
  'SystemRoot': r'C:\Windows',
  'SystemDrive': 'C:',
  'USERPROFILE': r'C:\Users\Jan Novak',
  'APPDATA': r'C:\Users\Jan Novak\AppData\Roaming',
  'LOCALAPPDATA': r'C:\Users\Jan Novak\AppData\Local',
  'TEMP': r'C:\Users\Jan Novak\AppData\Local\Temp',
  'TMP': r'C:\Users\Jan Novak\AppData\Local\Temp',
  'ProgramFiles(x86)': r'C:\Program Files (x86)',
  'PATHEXT': '.COM;.EXE;.BAT;.CMD',
  'ComSpec': r'C:\Windows\system32\cmd.exe',
  'USERNAME': 'Jan Novak',
  'BOT_STORE_KEY': 'store-key-value',
  'BOT_STORE_KEY_FILE': '$_state\\bot.key',
  'OPENAI_API_KEY': 'sk-openai',
  'ANTHROPIC_API_KEY': 'sk-ant',
  'BRIDGE_SEND_KEY': 'send-key',
  'LLM_ACTIONS': 'status=sc.exe query x',
  'GITHUB_TOKEN': 'ghp',
  'MODEL_USER': 'jaymodel_b',
  'MODEL_PASSWORD_FILE': '$_state\\model.pwd',
};

class _Recorder {
  String? executable;
  List<String>? arguments;
  Map<String, String>? environment;
  bool? includeParent;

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
    return Process.start('/bin/true', const []);
  }
}

WindowsLogonIsolation _backend({List<String> readOnly = const []}) =>
    WindowsLogonIsolation(
      user: 'jaymodel_b',
      passwordFile: '$_state\\model.pwd',
      helper: const [_helper],
      readOnly: readOnly,
      createFolders: false,
    );

String _decodeEncodedCommand(String b64) {
  final bytes = base64.decode(b64);
  return String.fromCharCodes([
    for (var i = 0; i < bytes.length; i += 2) bytes[i] | (bytes[i + 1] << 8),
  ]);
}

void main() {
  final protected = protectedPaths(
    BotLayout(storePath: '$_state\\bot.store', botDir: _bot),
    _parent,
  );

  group('helper command line and environment block', () {
    test('C runtime quoting', () {
      expect(quoteWindowsArgument('plain'), 'plain');
      expect(quoteWindowsArgument(''), '""');
      expect(quoteWindowsArgument('a b'), '"a b"');
      expect(quoteWindowsArgument('a"b'), r'"a\"b"');
      expect(quoteWindowsArgument(r'C:\x y\'), r'"C:\x y\\"');
      expect(quoteWindowsArgument(r'a\\"b'), r'"a\\\\\"b"');
      expect(quoteWindowsArgument(r'C:\no\space'), r'C:\no\space');
      expect(
        windowsCommandLine([
          r'C:\Program Files\nodejs\node.exe',
          '-p',
          'hi there',
        ]),
        r'"C:\Program Files\nodejs\node.exe" -p "hi there"',
      );
    });

    test('environment block is sorted without case and double-NUL ended', () {
      final b = windowsEnvironmentBlock({'b': '2', 'A': '1', 'Path': 'x'});
      expect(b, 'A=1\u0000b=2\u0000Path=x\u0000\u0000');
      expect(windowsEnvironmentBlock({}), '\u0000\u0000');
      // A name with `=` (cmd's hidden `=C:` variables) cannot be expressed.
      expect(windowsEnvironmentBlock({'=C:': 'C:\\'}), '\u0000\u0000');
    });

    test('helper arguments', () {
      final a = parseLogonLaunchArgs([
        '--user',
        'jaymodel_b',
        '--password-file',
        r'C:\b\state\model.pwd',
        '--',
        'claude.exe',
        '--',
        '-p',
      ]);
      expect(a.user, 'jaymodel_b');
      expect(a.domain, '.');
      expect(a.command, ['claude.exe', '--', '-p']);
      for (final bad in [
        ['--user', 'u', '--', 'x'],
        ['--password-file', 'f', '--', 'x'],
        ['--user', 'u', '--password-file', 'f', '--'],
        ['--user'],
        ['--bogus', 'v', '--', 'x'],
      ]) {
        expect(
          () => parseLogonLaunchArgs(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    test('password file: only a DPAPI export (hex) is accepted', () {
      expect(parseSecureStringExport('01000000d08c\n'), [
        1,
        0,
        0,
        0,
        0xd0,
        0x8c,
      ]);
      // A key-based export (base64 with a header) needs a key file next
      // to it: refused, never guessed.
      for (final bad in ['', 'abc', '76492d1116743f0423413b16050a5345|x=']) {
        expect(() => parseSecureStringExport(bad), throwsFormatException);
      }
    });

    test('the helper refuses to run off Windows', () {
      if (Platform.isWindows) return;
      final errors = <String>[];
      expect(
        runLogonLaunch(const ['--user', 'u'], error: errors.add),
        logonLaunchFailedExitCode,
      );
      expect(errors.single, contains('only on Windows'));
    });
  });

  group('launch plan (3.3)', () {
    test('wrap: helper, logon flag, account, password FILE, then the '
        'command; profile variables inside the work folder', () {
      final w = _backend().wrap(
        const LaunchPlan(
          r'C:\Users\Jan Novak\AppData\Roaming\npm\claude.exe',
          ['-p', 'hi'],
          environment: {'CLAUDE_CONFIG_DIR': _login},
          writable: [_login],
        ),
        _work,
      );
      expect(w.executable, _helper);
      expect(w.arguments, [
        logonLaunchFlag,
        '--user',
        'jaymodel_b',
        '--password-file',
        '$_state\\model.pwd',
        '--',
        r'C:\Users\Jan Novak\AppData\Roaming\npm\claude.exe',
        '-p',
        'hi',
      ]);
      expect(w.environment, {
        'CLAUDE_CONFIG_DIR': _login,
        'USERPROFILE': _work,
        'HOME': _work,
        'APPDATA': '$_work\\.appdata\\Roaming',
        'LOCALAPPDATA': '$_work\\.appdata\\Local',
        'TEMP': '$_work\\.tmp',
        'TMP': '$_work\\.tmp',
      });
      expect(w.writable, [_login]);
      // The password itself never appears in the plan.
      expect(w.arguments.join(' '), isNot(contains('secret')));
    });

    test('a dart-run bridge uses dart <script> as the helper', () {
      final b = WindowsLogonIsolation(
        user: 'u',
        passwordFile: 'p',
        helper: const ['dart.exe', r'C:\src\bin\llm_bridge.dart'],
        createFolders: false,
      );
      final w = b.wrap(const LaunchPlan('x.exe', []), _work);
      expect(w.executable, 'dart.exe');
      expect(w.arguments.take(2), [
        r'C:\src\bin\llm_bridge.dart',
        logonLaunchFlag,
      ]);
    });

    test('AC-D1: ModelLauncher (windows) starts the helper with the K1 '
        'environment: no store key, API key, send key or bridge setting; '
        'profile paths point into work', () async {
      final rec = _Recorder();
      final launcher = ModelLauncher(
        backend: _backend(),
        protectedPaths: protected,
        stateDir: _state,
        parentEnvironment: _parent,
        starter: rec.call,
        windows: true,
      );
      await launcher.start(
        const LaunchPlan(
          r'C:\Program Files\nodejs\node.exe',
          ['cli.js'],
          environment: {'CODEX_HOME': '$_bot\\login\\codex'},
          writable: ['$_bot\\login\\codex'],
        ),
        workingDirectory: _work,
      );
      expect(rec.executable, _helper);
      expect(rec.includeParent, isFalse);
      final env = rec.environment!;
      for (final name in env.keys) {
        expect(
          isForbiddenEnvName(name),
          isFalse,
          reason: '$name must not reach a model child',
        );
      }
      for (final secret in [
        'store-key-value',
        'sk-openai',
        'sk-ant',
        'send-key',
        'ghp',
      ]) {
        expect(env.values, isNot(contains(secret)));
      }
      expect(env.keys, isNot(contains('MODEL_PASSWORD_FILE')));
      expect(env.keys, isNot(contains('USERNAME')));
      expect(env['Path'], _parent['Path']);
      expect(env['SystemRoot'], r'C:\Windows');
      expect(env['ProgramFiles(x86)'], r'C:\Program Files (x86)');
      expect(env['CODEX_HOME'], '$_bot\\login\\codex');
      expect(env['USERPROFILE'], _work);
      expect(env['APPDATA'], '$_work\\.appdata\\Roaming');
      expect(env['TEMP'], '$_work\\.tmp');
      // The helper passes exactly this block on: same check, block form.
      final block = windowsEnvironmentBlock(env);
      expect(block, isNot(contains('store-key-value')));
      expect(block, isNot(contains('BOT_STORE_KEY')));
    });

    test('a .cmd shim keeps its cmd.exe line variable through the helper', () {
      final w = _backend().wrap(
        const LaunchPlan(
          r'C:\Windows\system32\cmd.exe',
          ['/d', '/v:off', '/c', '%JAY_BRIDGE_CMDLINE%'],
          environment: {'JAY_BRIDGE_CMDLINE': '"C:\\a b\\claude.cmd" "-p"'},
        ),
        _work,
      );
      expect(w.arguments.sublist(6), [
        r'C:\Windows\system32\cmd.exe',
        '/d',
        '/v:off',
        '/c',
        '%JAY_BRIDGE_CMDLINE%',
      ]);
      expect(w.environment['JAY_BRIDGE_CMDLINE'], '"C:\\a b\\claude.cmd" "-p"');
      expect(
        childEnvironment(
          parent: _parent,
          extra: w.environment,
          windows: true,
        )['JAY_BRIDGE_CMDLINE'],
        isNotNull,
      );
    });
  });

  group('K10 with Windows paths', () {
    test('path keys: slashes, case, dots, drive root, UNC', () {
      expect(windowsPathKey(r'C:\Users\Jan\..\X\.\y\'), r'c:\users\x\y');
      expect(windowsPathKey('c:/USERS/x'), r'c:\users\x');
      expect(windowsPathKey(r'C:\'), r'c:\');
      expect(windowsPathKey(r'\\srv\share\b'), r'\\srv\share\b');
      expect(windowsWithin(r'c:\a\b', r'c:\a'), isTrue);
      expect(windowsWithin(r'c:\ab', r'c:\a'), isFalse);
      expect(windowsWithin(r'c:\a', r'c:\'), isTrue);
    });

    test('the bot folder, the drive, the state folder in another spelling '
        'and a protected file are refused; CLI folders and work pass', () {
      final bad = checkMounts(
        [
          const Mount(_bot, _bot),
          const Mount(r'C:\', r'C:\'),
          const Mount('c:/users/jan novak/.jay-bots/B/STATE/sub', 'x'),
          const Mount('$_bot\\bot.env.json', 'x'),
          const Mount(r'C:\Users\Jan Novak\AppData\Roaming\npm', 'x'),
          const Mount(_work, _work, writable: true),
          const Mount(_login, _login, writable: true),
        ],
        protectedPaths: protected,
        stateDir: _state,
        windows: true,
      );
      expect(bad.map((v) => v.mount.source), [
        _bot,
        r'C:\',
        'c:/users/jan novak/.jay-bots/B/STATE/sub',
        '$_bot\\bot.env.json',
      ]);
    });

    test('ModelLauncher refuses a plan whose SANDBOX_RO_PATHS grant covers '
        'state (AC-D12)', () async {
      final launcher = ModelLauncher(
        backend: _backend(readOnly: [r'C:\Users\Jan Novak\.jay-bots']),
        protectedPaths: protected,
        stateDir: _state,
        parentEnvironment: _parent,
        starter: _Recorder().call,
        windows: true,
      );
      await expectLater(
        launcher.start(
          const LaunchPlan('claude.exe', []),
          workingDirectory: _work,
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

    test('protected paths include the model password and the Windows '
        'settings files', () {
      for (final p in [
        '$_state\\model.pwd',
        '$_bot/bot.env.json',
        '$_bot/run.ps1',
        '$_bot/bot.err.log',
      ]) {
        expect(protected, contains(p));
      }
    });
  });

  group('probe on Windows (K5)', () {
    test('PowerShell plan: -EncodedCommand with every target quoted, '
        'markers of the POSIX probe', () {
      final plan = windowsProbePlan(
        systemRoot: r'C:\Windows',
        bridgePid: 4242,
        nonce: 'n1',
        listTargets: [_state],
        writeTargets: [_state, _bot],
        protected: ["$_state\\it's.key", ...protected],
        writable: [_login],
      );
      expect(
        plan.executable,
        r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
      );
      expect(plan.arguments.take(5), [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
      ]);
      expect(plan.writable, [_login]);
      final script = _decodeEncodedCommand(plan.arguments.last);
      expect(script, contains("'$_state\\it''s.key'"));
      expect(script, contains('\$bridgePid = 4242'));
      for (final m in ['"L ', '"W ', '"R ', "'P handle'", "'E '", "'END'"]) {
        expect(script, contains(m));
      }
      expect(script, isNot(contains('Get-Content')));
      final r = parseProbeOutput(
        'R 0\r\nP handle\r\nE BOT_STORE_KEY\r\nE Path\r\nEND\r\n',
        ['a', 'b'],
      );
      expect(r.reachable, ['a']);
      expect(r.process, ['handle']);
      expect(r.forbiddenEnv, ['BOT_STORE_KEY']);
    });

    test('runIsolationProbe on a windows launcher runs PowerShell through '
        'the helper and reads its markers', () async {
      final tmp = Directory.systemTemp.createTempSync('jay-win-probe-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final layout = BotLayout(storePath: '${tmp.path}/b/state/bot.store');
      Directory(layout.stateDir).createSync(recursive: true);
      final calls = <List<String>>[];
      final launcher = ModelLauncher(
        backend: WindowsLogonIsolation(
          user: 'jaymodel_b',
          passwordFile: '${layout.stateDir}/model.pwd',
          helper: const [_helper],
        ),
        parentEnvironment: _parent,
        windows: true,
        starter:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
            }) {
              calls.add([exe, ...args]);
              return Process.start('/bin/sh', [
                '-c',
                r'printf "R 0\r\nEND\r\n"',
              ], includeParentEnvironment: false);
            },
      );
      final prot = protectedPaths(layout, const {});
      final report = await runIsolationProbe(
        launcher: launcher,
        layout: layout,
        protected: prot,
        workingDirectory: '${tmp.path}/b/work/cli',
      );
      expect(report.passed, isFalse);
      expect(report.reachable, [prot.first]);
      final call = calls.single;
      expect(call[0], _helper);
      expect(call[1], logonLaunchFlag);
      expect(call[6], '--');
      expect(call[7], endsWith('powershell.exe'));
      expect(call, contains('-EncodedCommand'));
    });
  });

  group('backend for os windows (status rule, AC-D9)', () {
    final layout = BotLayout(storePath: '/b/state/bot.store');

    test('MODEL_USER selects windows-user, NOT verified; RO paths split '
        'on ;', () {
      final b = isolationBackendFromEnvironment(
        {
          'MODEL_USER': 'jaymodel_b',
          'SANDBOX_RO_PATHS': r'C:\nodejs;C:\Users\J\AppData\Roaming\npm',
        },
        layout,
        os: 'windows',
      );
      expect(b, isA<WindowsLogonIsolation>());
      b as WindowsLogonIsolation;
      expect(b.name, 'windows-user');
      expect(b.user, 'jaymodel_b');
      expect(b.passwordFile, '/b/state/model.pwd');
      expect(b.readOnly, [r'C:\nodejs', r'C:\Users\J\AppData\Roaming\npm']);
      expect(b.verified, windowsModelUserVerified);
      expect(windowsModelUserVerified, isFalse);
      // MODEL_USER alone selects nothing elsewhere.
      expect(
        isolationBackendFromEnvironment(
          {'MODEL_USER': 'jaymodel_b'},
          layout,
          os: 'linux',
        ),
        isA<NoIsolation>(),
      );
      expect(
        isolationBackendFromEnvironment(const {}, layout, os: 'windows'),
        isA<NoIsolation>(),
      );
    });

    test('explicit windows-user: MODEL_PASSWORD_FILE wins, no MODEL_USER '
        'fails, never verified off Windows', () {
      final b =
          isolationBackendFromEnvironment(
                {
                  'ISOLATION_BACKEND': 'windows-user',
                  'MODEL_USER': 'm',
                  'MODEL_PASSWORD_FILE': r'D:\keys\m.pwd',
                },
                layout,
                os: 'linux',
              )
              as WindowsLogonIsolation;
      expect(b.passwordFile, r'D:\keys\m.pwd');
      expect(b.verified, isFalse);
      expect(
        () => isolationBackendFromEnvironment(
          {'ISOLATION_BACKEND': 'windows-user'},
          layout,
          os: 'windows',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('MODEL_USER'),
          ),
        ),
      );
      expect(
        () => isolationBackendFromEnvironment(
          {'ISOLATION_BACKEND': 'appcontainer'},
          layout,
          os: 'windows',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('windows-user'),
          ),
        ),
      );
    });

    test('AC-D3: NEW store fails closed (leak named, or pass but not '
        'verified); OLD store runs unisolated with features off', () {
      const leak = ProbeReport(reachable: [r'C:\b\state\bot.key']);
      const pass = ProbeReport();
      for (final probe in [leak, pass]) {
        final d = decideIsolation(
          hasModelProcess: true,
          newStore: true,
          markerPresent: false,
          probe: probe,
          backend: 'windows-user',
          backendVerified: false,
        );
        expect(d.refused, isTrue);
        expect(d.message, contains('windows-user'));
        expect(
          d.message,
          contains(probe.passed ? 'not verified' : r'state\bot.key'),
        );
      }
      final old = decideIsolation(
        hasModelProcess: true,
        newStore: false,
        markerPresent: false,
        probe: pass,
        backend: 'windows-user',
        backendVerified: false,
      );
      expect(old.status, 'unisolated');
      expect(old.allowsAgentTools, isFalse);
      expect(old.allowsModelSecrets, isFalse);
      expect(old.allowsCodex, isFalse);
      expect(old.allowsGrant('agent', rootOwner: false), isFalse);
    });

    test('doctor fails on the unverified Windows backend', () async {
      final lines = <String>[];
      final code = await runDoctor(
        layout: BotLayout(storePath: '/nonexistent/jay/state/bot.store'),
        env: const {},
        backend: _backend(),
        hasModelProcess: true,
        out: lines.add,
      );
      expect(code, 1);
      expect(
        lines,
        contains(
          contains('FAIL isolation backend windows-user is NOT verified'),
        ),
      );
    });
  });
}
