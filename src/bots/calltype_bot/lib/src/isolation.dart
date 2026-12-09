/// Isolation modes, the protected path list, the start-up probe and the
/// doctor report (spec `2026-12-09-spaces/arch-key-isolation.md` 2.0, K3,
/// K5, `--doctor`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_core/messaging/bot_delegation.dart'
    show BotIsolationMode, BotIsolationStatus;

import 'child_env.dart';
import 'model_launcher.dart';
import 'secret_files.dart';
import 'windows_isolation.dart';

/// The version of the isolation layout a store was created or verified
/// under. A store WITHOUT the marker was created by an older runtime.
const isolationEpoch = 1;

/// Exit code of a refused start (EX_CONFIG): the service manager does not
/// restart on it.
const isolationExitCode = 78;

/// The marker file next to [storePath].
String isolationMarkerPath(String storePath) => '$storePath.isolation-epoch';

/// Writes the marker (the store is then held to mode `required`).
void writeIsolationMarker(String storePath) {
  final f = File(isolationMarkerPath(storePath));
  f.parent.createSync(recursive: true);
  f.writeAsStringSync('$isolationEpoch\n');
}

bool hasIsolationMarker(String storePath) =>
    File(isolationMarkerPath(storePath)).existsSync();

/// The mode a bridge runs in (spec 2.0).
enum IsolationMode {
  /// Protected: the probe passed; fail closed otherwise.
  required('required'),

  /// Legacy: an old store whose probe failed, or the operator's explicit
  /// `ISOLATION=unisolated`. Never called protected.
  unisolated('unisolated'),

  /// No local model process (API providers, remote agents, no actions).
  notApplicable('not_applicable');

  const IsolationMode(this.id);
  final String id;
}

/// The folders of one bot (K3), derived from the configuration.
class BotLayout {
  BotLayout({required this.storePath, String? botDir, String? workDir})
    : stateDir = File(storePath).parent.path,
      botDir = botDir ?? _botDirOf(File(storePath).parent),
      _workDir = workDir;

  final String storePath;

  /// The folder of the store: `<bot>/state` (new), `<bot>/data` (old), or
  /// wherever `BOT_STORE_PATH` points.
  final String stateDir;

  /// `JAY_BOT_DIR`, else the parent of a `state`/`data` folder, else the
  /// store's folder.
  final String botDir;
  final String? _workDir;

  /// `<bot>/work` (or an explicit override): the only folder a model
  /// writes. When the store's folder IS the bot folder (a custom
  /// `BOT_STORE_PATH` outside the `state/` layout), `<state>.work` next to
  /// it, so the work folder is never inside the state folder (F5).
  String get workDir =>
      _workDir ??
      (botDir == stateDir ? '$stateDir.work' : _join(botDir, 'work'));

  /// `<bot>/login`: per-bot CLI logins (K9).
  String get loginDir => _join(botDir, 'login');

  static String _botDirOf(Directory state) {
    final name = state.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
    return name == 'state' || name == 'data' ? state.parent.path : state.path;
  }

  /// From the environment (`BOT_STORE_PATH`, `JAY_BOT_DIR`,
  /// `LLM_CLI_WORKDIR`).
  factory BotLayout.fromEnvironment(
    Map<String, String> env, {
    String defaultStore = '/data/bot.store',
  }) {
    String? opt(String n) {
      final v = env[n]?.trim() ?? '';
      return v.isEmpty ? null : v;
    }

    return BotLayout(
      storePath: opt('BOT_STORE_PATH') ?? defaultStore,
      botDir: opt('JAY_BOT_DIR'),
      workDir: opt('LLM_CLI_WORKDIR'),
    );
  }

  /// Throws [StateError] when the work folder lies in the state folder or
  /// contains it (F5): the model would see the store.
  void validate() {
    final work = realPathOf(workDir);
    final state = realPathOf(stateDir);
    if (work == state ||
        work.startsWith('$state/') ||
        state.startsWith('$work/')) {
      throw StateError(
        'LLM_CLI_WORKDIR ($workDir) must not be inside the bot state folder '
        '($stateDir) or contain it.',
      );
    }
  }
}

String _join(String dir, String name) =>
    dir.endsWith('/') || dir.endsWith(r'\') ? '$dir$name' : '$dir/$name';

/// Names of the settings that point to secret files (K2).
const secretFileSettings = [
  'BOT_STORE_KEY_FILE',
  'LLM_API_KEY_FILE',
  'ANTHROPIC_API_KEY_FILE',
  'OPENAI_API_KEY_FILE',
  'HERMES_API_KEY_FILE',
  'A2A_TOKEN_FILE',
  'BRIDGE_SEND_KEY_FILE',
];

/// Everything a model child must not reach (K5), from the ACTUAL
/// configuration: the same list drives the probe, `--doctor`, K10 and the
/// tests, so the claim and the check cannot differ.
List<String> protectedPaths(BotLayout layout, Map<String, String> env) {
  final s = layout.storePath;
  final st = layout.stateDir;
  final b = layout.botDir;
  final paths = <String>[
    s,
    '$s.tmp',
    '$s.sqlite',
    '$s.sqlite-wal',
    '$s.sqlite-shm',
    '$s.sqlite-journal',
    '$s.secrets',
    '$s.secrets.tmp',
    '$s.llm',
    '$s.llm.tmp',
    '$s.queue',
    '$s.queue.tmp',
    '$s.media',
    '$s.a2a.json',
    _join(st, 'bot.key'),
    _join(st, 'provider.key'),
    _join(st, 'history.store'),
    _join(st, 'agent.token'),
    _join(st, 'agent.sock'),
    _join(st, 'agent-audit.log'),
    // Windows (spec 3.3): the DPAPI-protected password of the model account.
    _join(st, 'model.pwd'),
    if ((env['MODEL_PASSWORD_FILE']?.trim() ?? '').isNotEmpty)
      env['MODEL_PASSWORD_FILE']!.trim(),
    for (final name in secretFileSettings)
      if ((env[name]?.trim() ?? '').isNotEmpty) env[name]!.trim(),
    if ((env['A2A_STATE_PATH']?.trim() ?? '').isNotEmpty)
      env['A2A_STATE_PATH']!.trim(),
    _join(b, 'bot.env'),
    _join(b, 'run.sh'),
    _join(b, 'bot.log'),
    _join(b, 'bot.log.1'),
    // The Windows layout of jay-new-bot.ps1.
    _join(b, 'bot.env.json'),
    _join(b, 'run.ps1'),
    _join(b, 'bot.err.log'),
    st,
  ];
  final seen = <String>{};
  return [
    for (final p in paths)
      if (seen.add(p)) p,
  ];
}

/// What the probe could reach. [passed] = nothing.
class ProbeReport {
  const ProbeReport({
    this.reachable = const [],
    this.listed = const [],
    this.written = const [],
    this.process = const [],
    this.forbiddenEnv = const [],
    this.completed = true,
    this.error,
  });

  /// Protected paths the child could open.
  final List<String> reachable;

  /// Folders the child could list.
  final List<String> listed;

  /// Folders outside `work/` the child could create a file in.
  final List<String> written;

  /// Bridge process entries the child could open (`environ`, `mem`).
  final List<String> process;

  /// Forbidden variable NAMES present in the child's environment.
  final List<String> forbiddenEnv;

  /// False when the probe did not run to its end (then it never passes).
  final bool completed;
  final String? error;

  bool get passed =>
      completed &&
      error == null &&
      reachable.isEmpty &&
      listed.isEmpty &&
      written.isEmpty &&
      process.isEmpty &&
      forbiddenEnv.isEmpty;

  /// What was reachable, for the exit message (names only, never content).
  String describe() {
    if (passed) return 'nothing reachable';
    return [
      if (error != null) 'probe error: $error',
      if (!completed && error == null) 'probe did not complete',
      if (reachable.isNotEmpty) 'readable: ${reachable.join(', ')}',
      if (listed.isNotEmpty) 'listable: ${listed.join(', ')}',
      if (written.isNotEmpty) 'writable outside work/: ${written.join(', ')}',
      if (process.isNotEmpty) 'bridge process entries: ${process.join(', ')}',
      if (forbiddenEnv.isNotEmpty)
        'environment variables: ${forbiddenEnv.join(', ')}',
    ].join('; ');
  }

  Map<String, Object?> toJson() => {
    'passed': passed,
    'reachable': reachable,
    'listed': listed,
    'written': written,
    'process': process,
    'forbiddenEnv': forbiddenEnv,
    if (error != null) 'error': error,
  };
}

/// The probe child: a POSIX shell script that runs inside the same
/// isolation as a model child and prints only markers and NAMES:
/// `W <dir>` (created a file there), `L <dir>` (listed it), `R <index>`
/// (opened protected path number index), `P environ|mem`, `E <name>` (an
/// environment variable name), `END`.
///
/// Arguments: pid, a nonce, number of folders to list, those folders,
/// number of write targets, those targets, then the protected paths. A
/// created file is left in place: only the bridge, outside, can tell a
/// write that reached the host from one into the sandbox's own tmpfs.
const probeScript = r'''
pid=$1; nonce=$2; shift 2
nl=$1; shift; i=0
while [ "$i" -lt "$nl" ]; do
  if ls -A -- "$1" > /dev/null 2>&1; then echo "L $1"; fi
  shift; i=$((i + 1))
done
nw=$1; shift; i=0
while [ "$i" -lt "$nw" ]; do
  if ( : > "$1/.jay-probe-write-$nonce" ) 2> /dev/null; then echo "W $1"; fi
  shift; i=$((i + 1))
done
i=0
for p in "$@"; do
  if [ -S "$p" ]; then echo "R $i"
  elif [ -d "$p" ]; then
    if ls -A -- "$p" > /dev/null 2>&1; then echo "R $i"; fi
  elif head -c 1 -- "$p" > /dev/null 2>&1; then echo "R $i"
  fi
  i=$((i + 1))
done
if [ -n "$pid" ] && [ "$pid" != 0 ]; then
  if head -c 1 "/proc/$pid/environ" > /dev/null 2>&1; then echo "P environ"; fi
  if ( exec 3< "/proc/$pid/mem" ) 2> /dev/null; then echo "P mem"; fi
fi
awk 'BEGIN { for (k in ENVIRON) print "E " k }'
echo END
''';

/// The arguments of [probeScript] (public for tests).
List<String> probeArguments({
  required int bridgePid,
  String nonce = '0',
  required List<String> listTargets,
  required List<String> writeTargets,
  required List<String> protected,
}) => [
  '-c',
  probeScript,
  'jay-probe',
  '$bridgePid',
  nonce,
  '${listTargets.length}',
  ...listTargets,
  '${writeTargets.length}',
  ...writeTargets,
  ...protected,
];

/// Parses the probe's output against the [protected] list it was given.
ProbeReport parseProbeOutput(
  String stdout,
  List<String> protected, {
  int exitCode = 0,
}) {
  final reachable = <String>[];
  final listed = <String>[];
  final written = <String>[];
  final process = <String>[];
  final env = <String>[];
  var completed = false;
  for (final line in const LineSplitter().convert(stdout)) {
    if (line == 'END') {
      completed = true;
    } else if (line.startsWith('R ')) {
      final i = int.tryParse(line.substring(2));
      if (i != null && i >= 0 && i < protected.length) {
        reachable.add(protected[i]);
      }
    } else if (line.startsWith('L ')) {
      listed.add(line.substring(2));
    } else if (line.startsWith('W ')) {
      written.add(line.substring(2));
    } else if (line.startsWith('P ')) {
      process.add(line.substring(2));
    } else if (line.startsWith('E ')) {
      final name = line.substring(2);
      if (isForbiddenEnvName(name)) env.add(name);
    }
  }
  return ProbeReport(
    reachable: reachable,
    listed: listed,
    written: written,
    process: process,
    forbiddenEnv: env..sort(),
    completed: completed && exitCode == 0,
    error: exitCode == 0 ? null : 'probe exited with code $exitCode',
  );
}

/// Runs the probe THROUGH [launcher] with the same user, mounts and
/// environment as a real child of [view]. Creates a nested file below the
/// state folder first (so "a file nested below state/" is a real file) and
/// removes it afterwards. Never prints or returns file contents.
Future<ProbeReport> runIsolationProbe({
  required ModelLauncher launcher,
  required BotLayout layout,
  required List<String> protected,
  required String workingDirectory,
  LaunchView view = LaunchView.model,
  List<String> writable = const [],
  int? bridgePid,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final nestedDir = Directory(_join(layout.stateDir, '.probe'));
  final nested = File(_join(nestedDir.path, 'nested'));
  try {
    nestedDir.createSync(recursive: true);
    nested.writeAsStringSync('x');
  } on FileSystemException {
    // A read-only state folder: the other paths still get probed.
  }
  final targets = [...protected, nested.path];
  final nonce = '${pid}_${DateTime.now().microsecondsSinceEpoch}';
  final writeTargets = {
    layout.stateDir,
    layout.botDir,
    File(layout.botDir).parent.path,
  }.toList();
  try {
    await Directory(workingDirectory).create(recursive: true);
    // Windows has no /bin/sh: the same checks as a PowerShell script.
    final plan = launcher.windows
        ? windowsProbePlan(
            systemRoot: _systemRoot(launcher.parentEnvironment),
            bridgePid: bridgePid ?? pid,
            nonce: nonce,
            listTargets: [layout.stateDir],
            writeTargets: writeTargets,
            protected: targets,
            writable: writable,
            view: view,
          )
        : LaunchPlan(
            '/bin/sh',
            probeArguments(
              bridgePid: bridgePid ?? pid,
              nonce: nonce,
              listTargets: [layout.stateDir],
              writeTargets: writeTargets,
              protected: targets,
            ),
            writable: writable,
            view: view,
          );
    final Process p;
    try {
      p = await launcher.start(plan, workingDirectory: workingDirectory);
    } on ProcessException catch (e) {
      return ProbeReport(completed: false, error: 'cannot start: ${e.message}');
    }
    unawaited(p.stdin.close().catchError((Object _) {}));
    final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true));
    final err = p.stderr.drain<void>();
    final text = await out.join().timeout(
      timeout,
      onTimeout: () {
        p.kill(ProcessSignal.sigkill);
        return '';
      },
    );
    final code = await p.exitCode.timeout(timeout, onTimeout: () => -1);
    await err.catchError((Object _) {});
    final report = parseProbeOutput(text, targets, exitCode: code);
    // A write counts only when the file reached the HOST folder (inside the
    // sandbox the parents of the bound folders are an empty tmpfs).
    final hostWritten = <String>[];
    for (final t in writeTargets) {
      final f = File(_join(t, '.jay-probe-write-$nonce'));
      if (f.existsSync()) {
        hostWritten.add(t);
        try {
          f.deleteSync();
        } on FileSystemException {
          // Reported anyway.
        }
      }
    }
    return ProbeReport(
      reachable: report.reachable,
      listed: report.listed,
      written: hostWritten,
      process: report.process,
      forbiddenEnv: report.forbiddenEnv,
      completed: report.completed,
      error: report.error,
    );
  } on IsolationException catch (e) {
    return ProbeReport(completed: false, error: e.message);
  } finally {
    try {
      if (nestedDir.existsSync()) nestedDir.deleteSync(recursive: true);
    } on FileSystemException {
      // Left for the next start.
    }
  }
}

String _systemRoot(Map<String, String> env) {
  for (final e in env.entries) {
    if (e.key.toUpperCase() == 'SYSTEMROOT' && e.value.trim().isNotEmpty) {
      return e.value.trim();
    }
  }
  return r'C:\Windows';
}

/// The decision of 2.0 for one bridge start.
class IsolationDecision {
  const IsolationDecision({
    required this.mode,
    this.backend = 'none',
    this.probe,
    this.refused = false,
    this.message = '',
    this.checkedAt,
  });

  final IsolationMode mode;
  final String backend;
  final ProbeReport? probe;

  /// When the probe (or, for `hermes_bridge`, the listener check) behind
  /// this decision ran; null when none ran (`not_applicable`).
  final DateTime? checkedAt;

  /// True: exit with [isolationExitCode] and [message].
  final bool refused;
  final String message;

  /// Owner-visible status: `verified`, `unisolated`, `not_applicable`.
  String get status => switch (mode) {
    IsolationMode.required => 'verified',
    IsolationMode.unisolated => 'unisolated',
    IsolationMode.notApplicable => 'not_applicable',
  };

  bool get isUnisolated => mode == IsolationMode.unisolated;

  /// Agent tools (epic G) and run tokens: only where verified (K8).
  bool get allowsAgentTools => mode == IsolationMode.required && !refused;

  /// Sensitive forms and the secrets file in model-driven flows.
  bool get allowsModelSecrets => !isUnisolated;

  /// Codex reads every file it can see even in its read-only mode.
  bool get allowsCodex => !isUnisolated;

  /// Grants of `agent` or `secrets` go to the root owner only when
  /// unisolated (`invalid_grant`, detail `unisolated`).
  bool allowsGrant(String scope, {required bool rootOwner}) =>
      rootOwner || !isUnisolated || (scope != 'agent' && scope != 'secrets');

  /// The isolation status object reported to the owner
  /// (`bot-delegation-state`, arch-delegation 3.2): `mode`, `backend` and,
  /// when a check ran, `checkedAt` (ms since epoch).
  Map<String, Object?> toJson() => {
    'mode': status,
    'backend': backend,
    if (checkedAt != null) 'checkedAt': checkedAt!.millisecondsSinceEpoch,
  };

  /// The same object as the protocol type the delegation state carries
  /// (package S21 puts it into `bot-delegation-state`).
  BotIsolationStatus toStatus() => BotIsolationStatus(
    mode: switch (mode) {
      IsolationMode.required => BotIsolationMode.verified,
      IsolationMode.unisolated => BotIsolationMode.unisolated,
      IsolationMode.notApplicable => BotIsolationMode.notApplicable,
    },
    backend: backend,
    checkedAt: checkedAt?.millisecondsSinceEpoch,
  );

  /// This decision with another [message] (a bridge names its own fix).
  IsolationDecision withMessage(String message) => IsolationDecision(
    mode: mode,
    backend: backend,
    probe: probe,
    refused: refused,
    message: message,
    checkedAt: checkedAt,
  );
}

/// Decides the mode (spec 2.0). Pure: the caller runs the probe.
///
/// [setting] is `ISOLATION` (`required`, `unisolated` or empty). No input
/// turns a failed probe into a protected start. [backendVerified] is
/// [IsolationBackend.verified]: a probe that passes with a mechanism whose
/// row in `docs/acceptance/key-isolation.md` is `refused` (macOS, Windows
/// until verified) counts as not passed (spec 5, AC-D9).
IsolationDecision decideIsolation({
  required bool hasModelProcess,
  required bool newStore,
  required bool markerPresent,
  String? setting,
  ProbeReport? probe,
  String backend = 'none',
  bool backendVerified = true,
  DateTime? checkedAt,
}) {
  final s = setting?.trim().toLowerCase() ?? '';
  final at = probe == null ? null : (checkedAt ?? DateTime.now().toUtc());
  if (s.isNotEmpty && s != 'required' && s != 'unisolated') {
    return IsolationDecision(
      mode: IsolationMode.required,
      backend: backend,
      checkedAt: at,
      refused: true,
      message: 'ISOLATION must be required or unisolated, got "$setting".',
    );
  }
  if (!hasModelProcess) {
    return IsolationDecision(
      mode: IsolationMode.notApplicable,
      backend: backend,
      checkedAt: at,
    );
  }
  if (s == 'unisolated') {
    return IsolationDecision(
      mode: IsolationMode.unisolated,
      backend: backend,
      checkedAt: at,
      probe: probe,
      message:
          'ISOLATION=unisolated (set by the operator): the model process can '
          'read this bot\'s keys and state.',
    );
  }
  final required = s == 'required' || newStore || markerPresent;
  if (probe != null && probe.passed && backendVerified) {
    return IsolationDecision(
      mode: IsolationMode.required,
      backend: backend,
      checkedAt: at,
      probe: probe,
    );
  }
  final what = probe == null
      ? 'the probe did not run'
      : (probe.passed
            ? 'the probe passed, but the isolation backend $backend is not '
                  'verified on this operating system yet (status refused in '
                  'docs/acceptance/key-isolation.md)'
            : probe.describe());
  if (required) {
    return IsolationDecision(
      mode: IsolationMode.required,
      backend: backend,
      checkedAt: at,
      probe: probe,
      refused: true,
      message:
          'Refusing to start: a model process could reach protected bot '
          'state, or its isolation is not verified ($what). Isolation '
          'backend: $backend. On Linux install bubblewrap and rerun the '
          'setup command; on macOS and Windows CLI providers and actions do '
          'not start in the protected mode yet. Or use an API provider '
          'without actions.',
    );
  }
  return IsolationDecision(
    mode: IsolationMode.unisolated,
    backend: backend,
    checkedAt: at,
    probe: probe,
    message:
        'WARNING: this bot runs UNISOLATED (an older bot store on a machine '
        'that cannot isolate its model process: $what). The model can read '
        'the bot\'s keys and state; agent tools, model-driven secrets and '
        'agent/secrets grants to others stay off. Rerun the setup command '
        'to move it to the protected mode.',
  );
}

/// The backend from the environment: `ISOLATION_BACKEND` = `bwrap`
/// (`SANDBOX_SCRIPT`, default `<bot>/sandbox.sh`), `sandbox-exec` (macOS,
/// `SANDBOX_PROFILE`, default `<bot>/model.sb`), `sudo` (`MODEL_USER`,
/// default `model`), `windows-user` (Windows, `MODEL_USER` required,
/// `MODEL_PASSWORD_FILE`, default `<state>/model.pwd`) or `none`. Unset:
/// `bwrap` when the sandbox script exists on Linux, `sandbox-exec` when the
/// profile exists on macOS, `windows-user` when `MODEL_USER` is set on
/// Windows, else `none`. `SANDBOX_RO_PATHS` is `;`-separated on Windows
/// (`:` is part of a drive letter there).
///
/// [os] (`linux`, `macos`, `windows`; default the host) is the seam that
/// decides which mechanism applies and whether it is [IsolationBackend.
/// verified] there: bubblewrap and the Docker `sudo` user on Linux; the
/// macOS mechanisms only once [macosSandboxVerified] /
/// [macosModelUserVerified] say so.
IsolationBackend isolationBackendFromEnvironment(
  Map<String, String> env,
  BotLayout layout, {
  String? os,
}) {
  final host =
      os ??
      (Platform.isWindows ? 'windows' : (Platform.isMacOS ? 'macos' : 'linux'));
  String? opt(String n) {
    final v = env[n]?.trim() ?? '';
    return v.isEmpty ? null : v;
  }

  final script = opt('SANDBOX_SCRIPT') ?? _join(layout.botDir, 'sandbox.sh');
  final ro = [
    for (final p in (opt('SANDBOX_RO_PATHS') ?? '').split(
      host == 'windows' ? ';' : ':',
    ))
      if (p.trim().isNotEmpty) p.trim(),
  ];
  final profile = opt('SANDBOX_PROFILE') ?? _join(layout.botDir, 'model.sb');
  final kind =
      opt('ISOLATION_BACKEND')?.toLowerCase() ??
      (host == 'linux' && File(script).existsSync()
          ? 'bwrap'
          : (host == 'macos' && File(profile).existsSync()
                ? 'sandbox-exec'
                : (host == 'windows' && opt('MODEL_USER') != null
                      ? 'windows-user'
                      : 'none')));
  return switch (kind) {
    'bwrap' => BwrapIsolation(script, readOnly: ro, verified: host == 'linux'),
    'sandbox-exec' => SandboxExecIsolation(
      profile,
      protectedPaths: protectedPaths(layout, env),
      stateDir: layout.stateDir,
      readOnly: ro,
      verified: host == 'macos' && macosSandboxVerified,
    ),
    'sudo' => SudoIsolation(
      user: opt('MODEL_USER') ?? 'model',
      verified: host == 'linux' || (host == 'macos' && macosModelUserVerified),
    ),
    'windows-user' => WindowsLogonIsolation(
      user:
          opt('MODEL_USER') ??
          (throw StateError(
            'ISOLATION_BACKEND=windows-user needs MODEL_USER (the model '
            'account); rerun the setup command.',
          )),
      passwordFile:
          opt('MODEL_PASSWORD_FILE') ?? _join(layout.stateDir, 'model.pwd'),
      readOnly: ro,
      verified: host == 'windows' && windowsModelUserVerified,
    ),
    'none' => const NoIsolation(),
    _ => throw StateError(
      'ISOLATION_BACKEND must be bwrap, sandbox-exec, sudo, windows-user or '
      'none, got "$kind".',
    ),
  };
}

/// Names of plain secret variables the doctor looks for (K2).
const plainSecretVariables = [
  'BOT_STORE_KEY',
  'ANTHROPIC_API_KEY',
  'OPENAI_API_KEY',
  'HERMES_API_KEY',
  'A2A_TOKEN',
  'BRIDGE_SEND_KEY',
];

/// `--doctor` (spec 2.2): folder modes and owners, secrets in the
/// environment, the probe per view. Returns the exit code: 0 only when
/// everything passes. Prints names, modes and verdicts, never values.
Future<int> runDoctor({
  required BotLayout layout,
  required Map<String, String> env,
  required IsolationBackend backend,
  required bool hasModelProcess,
  Map<LaunchView, Future<ProbeReport> Function()> probes = const {},
  void Function(String) out = print,
}) async {
  var ok = true;
  void line(bool pass, String text) {
    if (!pass) ok = false;
    out('${pass ? 'OK  ' : 'FAIL'} $text');
  }

  out('Jay bot doctor: ${layout.botDir}');
  out('     isolation backend: ${backend.name}');
  if (hasModelProcess) {
    line(
      backend.verified,
      backend.verified
          ? 'isolation backend ${backend.name} is verified on this OS'
          : 'isolation backend ${backend.name} is NOT verified on this OS '
                '(docs/acceptance/key-isolation.md: refused): CLI providers '
                'and actions do not start in the protected mode',
    );
  }
  for (final dir in [layout.botDir, layout.stateDir]) {
    final stat = FileStat.statSync(dir);
    if (stat.type == FileSystemEntityType.notFound) continue;
    final owner = await _ownerOf(dir);
    line(
      !isGroupOrWorldAccessible(dir),
      'folder $dir mode ${stat.modeString()}${owner == null ? '' : ' owner $owner'}',
    );
  }
  for (final p in protectedPaths(layout, env)) {
    if (FileSystemEntity.typeSync(p) == FileSystemEntityType.notFound) {
      continue;
    }
    line(
      !isGroupOrWorldAccessible(p),
      '$p mode ${FileStat.statSync(p).modeString()}',
    );
  }
  final plain = [
    for (final n in plainSecretVariables)
      if ((env[n]?.trim() ?? '').isNotEmpty) n,
  ];
  line(
    plain.isEmpty,
    plain.isEmpty
        ? 'no secret in the environment'
        : 'secrets in the environment: ${plain.join(', ')} (use *_FILE)',
  );
  if (!hasModelProcess) {
    out('     no local model process: isolation not_applicable');
  }
  for (final e in probes.entries) {
    final report = await e.value();
    line(report.passed, 'probe (${e.key.name} view): ${report.describe()}');
  }
  return ok ? 0 : 1;
}

Future<String?> _ownerOf(String path) async {
  if (Platform.isWindows) return null;
  try {
    final r = await Process.run(
      'stat',
      Platform.isMacOS ? ['-f', '%Su', path] : ['-c', '%U', path],
      environment: childEnvironment(parent: Platform.environment),
      includeParentEnvironment: false,
    );
    return r.exitCode == 0 ? (r.stdout as String).trim() : null;
  } on ProcessException {
    return null;
  }
}
