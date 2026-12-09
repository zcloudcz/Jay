// Windows launch plan of the LLM bridge, on ANY host (spec docs/superpowers/
// specs/2026-12-09-spaces/arch-key-isolation.md 3.3 and 5, AC-D1, AC-D3,
// AC-D9): the backend chosen through the HostOs seam, the probe started
// through the logon helper, and the mode decision with the real
// ModelLauncher and a fake process starter in place of
// CreateProcessWithLogonW. Configuration coverage, not verification: the
// status stays `refused` until test/isolation_windows_test.dart passed on
// a real Windows machine.
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

/// Stands in for the helper + model account: records the call and prints
/// fixed probe markers ([leak]: the store is readable, like an account
/// whose ACLs are wrong).
class _FakeLogon {
  _FakeLogon({required this.leak});
  final bool leak;
  final calls = <List<String>>[];
  final envs = <Map<String, String>>[];

  Future<Process> call(
    String exe,
    List<String> args, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
  }) {
    calls.add([exe, ...args]);
    envs.add(environment ?? const {});
    expect(includeParentEnvironment, isFalse);
    return Process.start('/bin/sh', [
      '-c',
      leak ? r'printf "R 0\r\nEND\r\n"' : r'printf "END\r\n"',
    ], includeParentEnvironment: false);
  }
}

void main() {
  late Directory tmp;
  late String bot;

  setUp(() {
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('jay-windows-')
          .resolveSymbolicLinksSync(),
    );
    bot = '${tmp.path}/.jay-bots/t';
    Directory('$bot/state').createSync(recursive: true);
    Directory('$bot/login/claude').createSync(recursive: true);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Map<String, String> env(Map<String, String> extra) => {
    'Path': r'C:\Windows\system32',
    'SystemRoot': r'C:\Windows',
    'USERPROFILE': r'C:\Users\Jan',
    'CALLTYPE_API_URL': 'https://api.example.invalid',
    'ALLOWED_HANDLES': 'CT-AAAA-0001',
    'BOT_STORE_PATH': '$bot/state/bot.store',
    'JAY_BOT_DIR': bot,
    'BOT_STORE_KEY': 'must-not-leak',
    'ANTHROPIC_API_KEY': 'sk-must-not-leak',
    'LLM_PROVIDER': 'claude-cli',
    'CLAUDE_BIN': '/bin/true',
    'MODEL_USER': 'jaymodel_t',
    ...extra,
  };

  Future<IsolationSetup> prepare(Map<String, String> e, ProcessStarter s) =>
      prepareIsolation(
        LlmConfig.fromEnvironment(e),
        e,
        os: HostOs.windows,
        starter: s,
      );

  Matcher refused(String text) => throwsA(
    isA<IsolationStartException>().having(
      (x) => x.message,
      'message',
      contains(text),
    ),
  );

  test('the backend for Windows with MODEL_USER is windows-user, '
      'unverified; on Linux the same settings select nothing', () {
    final b = isolationBackendFor(
      LlmConfig.fromEnvironment(env({})),
      env({}),
      os: HostOs.windows,
    );
    expect(b, isA<WindowsLogonIsolation>());
    expect((b as WindowsLogonIsolation).passwordFile, '$bot/state/model.pwd');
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

  test('NEW store, an account that can read state: exit 78 naming the '
      'path; the probe went through the logon helper as PowerShell with the '
      'K1 environment (AC-D1, AC-D3)', () async {
    final fake = _FakeLogon(leak: true);
    await expectLater(
      prepare(env({}), fake.call),
      refused('$bot/state/bot.store'),
    );
    final call = fake.calls.single;
    expect(call, contains(logonLaunchFlag));
    final i = call.indexOf(logonLaunchFlag);
    expect(call.sublist(i + 1, i + 6), [
      '--user',
      'jaymodel_t',
      '--password-file',
      '$bot/state/model.pwd',
      '--',
    ]);
    expect(call[i + 6], endsWith(r'WindowsPowerShell\v1.0\powershell.exe'));
    final e = fake.envs.single;
    for (final name in e.keys) {
      expect(isForbiddenEnvName(name), isFalse, reason: name);
    }
    expect(e.values, isNot(contains('must-not-leak')));
    expect(e.values, isNot(contains('sk-must-not-leak')));
    expect(e['USERPROFILE'], startsWith('$bot/work/cli'));
    expect(e['SystemRoot'], r'C:\Windows');
    // The script itself carries the targets, never their contents.
    final b64 = call.last;
    final bytes = base64.decode(b64);
    final script = String.fromCharCodes([
      for (var k = 0; k < bytes.length; k += 2) bytes[k] | (bytes[k + 1] << 8),
    ]);
    expect(script, contains("'$bot/state/bot.store'"));
  });

  test('OLD store, the same leaking account: unisolated, features off, '
      'children start without the helper', () async {
    File('$bot/state/bot.store').writeAsStringSync('old');
    final s = await prepare(
      env({'AGENT_TOOLS': 'on'}),
      _FakeLogon(leak: true).call,
    );
    expect(s.decision.status, 'unisolated');
    expect(s.decision.backend, 'windows-user');
    expect(s.decision.allowsAgentTools, isFalse);
    expect(s.decision.allowsModelSecrets, isFalse);
    expect(s.launcher.backend, isA<NoIsolation>());
    expect(s.launcher.windows, isTrue);
    expect(s.warnings.join('\n'), contains('UNISOLATED'));
    expect(s.warnings.join('\n'), contains('AGENT_TOOLS stays off'));
  });

  test('a probe that PASSES does not make a protected start while the '
      'Windows row is refused (AC-D9)', () async {
    final sealed = _FakeLogon(leak: false).call;
    await expectLater(prepare(env({}), sealed), refused('not verified'));
    File('$bot/state/bot.store').writeAsStringSync('old');
    final s = await prepare(env({}), sealed);
    expect(s.probes[LaunchView.model]!.passed, isTrue);
    expect(s.decision.status, 'unisolated');
    await expectLater(
      prepare(env({'ISOLATION': 'required'}), sealed),
      refused('not verified'),
    );
    writeIsolationMarker('$bot/state/bot.store');
    await expectLater(prepare(env({}), sealed), refused('not verified'));
  });

  test('actions get the action view through the same helper', () async {
    final fake = _FakeLogon(leak: false);
    await expectLater(
      prepare(
        env({'LLM_PROVIDER': 'anthropic', 'LLM_ACTIONS': 'status=/bin/true'}),
        fake.call,
      ),
      refused('not verified'),
    );
    expect(fake.calls.single, contains(logonLaunchFlag));
    expect(fake.envs.single['USERPROFILE'], startsWith('$bot/work/actions'));
  });

  test('Codex as primary refuses on an old store (unisolated)', () async {
    File('$bot/state/bot.store').writeAsStringSync('old');
    await expectLater(
      prepare(
        env({'LLM_PROVIDER': 'codex-cli', 'CODEX_BIN': '/bin/true'}),
        _FakeLogon(leak: false).call,
      ),
      refused('Codex'),
    );
  });
}
