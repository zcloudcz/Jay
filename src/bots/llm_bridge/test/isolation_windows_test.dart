// Windows verification test with the REAL launcher, the REAL logon helper
// (CreateProcessWithLogonW in the bridge binary) and the REAL probe (spec
// docs/superpowers/specs/2026-12-09-spaces/arch-key-isolation.md 3.3 and 5,
// AC-D9). It runs only on Windows, against a bot installed by
// infra/bots/jay-new-bot.ps1 with a CLI provider (that run creates the
// model account, its DPAPI password file and the ACLs, which needs one
// elevation). On any other host, or without such a bot, it is skipped and
// the Windows row in docs/acceptance/key-isolation.md stays `refused`.
//
// To verify the mechanism on a real Windows machine:
//   1. & .\infra\bots\jay-new-bot.ps1 -Name probe -Owner CT-XXXX-XXXX
//        -Provider claude-cli -IsolationOnly   (sets up the account, ACLs,
//      password file and bundle without starting a bot; a normal NEW CLI
//      bot is refused while $WindowsIsolationVerified is 0)
//   2. $env:JAY_WINDOWS_BOT_DIR = "$env:USERPROFILE\.jay-bots\probe"
//      dart test test/isolation_windows_test.dart   (in src/bots/llm_bridge)
//   3. Record the run (printed Windows build, `claude --version`) in the
//      acceptance row, set `windowsModelUserVerified` in calltype_bot and
//      `$WindowsIsolationVerified = 1` in jay-new-bot.ps1 in the same
//      commit.
@TestOn('windows')
library;

import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

void main() {
  final botDir = Platform.environment['JAY_WINDOWS_BOT_DIR'] ?? '';
  final settingsFile = File('$botDir\\bot.env.json');
  final skip = botDir.isEmpty
      ? 'JAY_WINDOWS_BOT_DIR is not set (see the header)'
      : (!settingsFile.existsSync() ? 'no bot.env.json in $botDir' : null);

  late Map<String, String> env;
  late LlmConfig config;
  late WindowsLogonIsolation backend;
  late ModelLauncher launcher;

  setUpAll(() {
    if (skip != null) return;
    final v = Process.runSync('cmd.exe', const ['/c', 'ver']);
    // ignore: avoid_print
    print('Windows: ${(v.stdout as String).trim()}');
    final settings =
        jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
    env = {
      ...Platform.environment,
      for (final e in settings.entries) e.key: '${e.value}',
    };
    config = LlmConfig.fromEnvironment(env);
    final b = isolationBackendFor(config, env, os: HostOs.windows);
    expect(b, isA<WindowsLogonIsolation>());
    final w = b as WindowsLogonIsolation;
    // The real helper is the installed bridge binary, not the test runner.
    backend = WindowsLogonIsolation(
      user: w.user,
      passwordFile: w.passwordFile,
      readOnly: w.readOnly,
      helper: ['$botDir\\app\\bin\\llm_bridge.exe'],
      verified: true,
    );
    launcher = launcherFor(config, env, backend, os: HostOs.windows);
  });

  test('the child runs as the model account', () async {
    final work = '${config.layout.workDir}\\cli';
    await Directory(work).create(recursive: true);
    final p = await launcher.start(
      const LaunchPlan(r'C:\Windows\System32\whoami.exe', []),
      workingDirectory: work,
    );
    final out = await p.stdout.transform(utf8.decoder).join();
    expect(await p.exitCode, 0);
    expect(out.trim().toLowerCase(), endsWith('\\${backend.user}'));
  }, skip: skip);

  test('the real probe passes in every view the bot uses', () async {
    final probes = await probeViews(config, env, launcher);
    expect(probes, isNotEmpty);
    for (final e in probes.entries) {
      expect(e.value.passed, isTrue, reason: '${e.key}: ${e.value.describe()}');
    }
  }, skip: skip);

  test('negative control: the same probe without the account reaches '
      'state (the test is able to fail)', () async {
    final open = launcherFor(
      config,
      env,
      const NoIsolation(),
      os: HostOs.windows,
    );
    final probes = await probeViews(config, env, open);
    expect(probes.values.any((p) => p.reachable.isNotEmpty), isTrue);
  }, skip: skip);
}
