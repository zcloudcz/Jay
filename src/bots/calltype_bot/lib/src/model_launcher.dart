/// The ONE seam through which a bridge starts a model process or an action
/// (spec `2026-12-09-spaces/arch-key-isolation.md` K1, K4, K10).
///
/// A [LaunchPlan] says what to run; a [ModelLauncher] wraps it in the
/// operating system isolation of its [IsolationBackend], gives it the
/// allowlisted environment of [childEnvironment] and refuses a plan whose
/// view would expose a protected path. The bridge itself never runs inside
/// that isolation.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'child_env.dart';
import 'secret_files.dart' show restrictMode;
import 'windows_isolation.dart' show windowsRealPathKey, windowsWithin;

/// Starts a process (a seam: tests record the call instead).
typedef ProcessStarter =
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      Map<String, String>? environment,
      bool includeParentEnvironment,
    });

Future<Process> _processStart(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
}) => Process.start(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  environment: environment,
  includeParentEnvironment: includeParentEnvironment,
);

/// Which view of the machine a child gets.
enum LaunchView {
  /// A model CLI or the probe: work folder, its login folder, the system.
  model,

  /// An operator-defined action: the model view plus what a service
  /// manager call needs (the user's runtime folder, the journal).
  action,
}

/// What [Process.start] gets: executable, arguments and the environment the
/// plan adds on purpose (everything else comes from the K1 allowlist).
class LaunchPlan {
  const LaunchPlan(
    this.executable,
    this.arguments, {
    this.environment = const {},
    this.writable = const [],
    this.view = LaunchView.model,
  });

  final String executable;
  final List<String> arguments;

  /// Added to the allowlisted environment (`CODEX_HOME`, action secrets,
  /// `JAY_BRIDGE_CMDLINE`). Never the parent's whole environment.
  final Map<String, String> environment;

  /// Folders the child may write besides its working directory (the
  /// per-bot CLI login folder, K9).
  final List<String> writable;

  final LaunchView view;

  /// Starts the plan WITHOUT isolation, with the K1 environment. Used where
  /// no launcher is configured (tests, tools); bridges go through
  /// [ModelLauncher.start].
  Future<Process> start({
    String? workingDirectory,
    Map<String, String>? parentEnvironment,
    ProcessStarter? starter,
  }) => (starter ?? _processStart)(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: childEnvironment(
      parent: parentEnvironment ?? Platform.environment,
      extra: environment,
      windows: Platform.isWindows,
    ),
    includeParentEnvironment: false,
  );

  LaunchPlan copyWith({
    String? executable,
    List<String>? arguments,
    Map<String, String>? environment,
    List<String>? writable,
    LaunchView? view,
  }) => LaunchPlan(
    executable ?? this.executable,
    arguments ?? this.arguments,
    environment: environment ?? this.environment,
    writable: writable ?? this.writable,
    view: view ?? this.view,
  );

  @override
  String toString() => '$executable ${arguments.join(' ')}';
}

/// One path of the host made visible to a child.
class Mount {
  const Mount(this.source, this.target, {this.writable = false});
  final String source;
  final String target;
  final bool writable;

  @override
  String toString() => '${writable ? 'rw' : 'ro'} $source -> $target';
}

/// Thrown when a launch plan or the isolation is unusable (exit 78).
class IsolationException implements Exception {
  const IsolationException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// How children are isolated from the bridge's state.
abstract class IsolationBackend {
  const IsolationBackend();

  /// `bwrap`, `sudo`, `none`: logged and shown by `--doctor`.
  String get name;

  /// The command that really starts [plan] in [workingDirectory].
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory);

  /// The host paths the wrapped plan makes visible (for K10). Empty for a
  /// backend that does not mount anything.
  Future<List<Mount>> mounts(LaunchPlan plan, String workingDirectory) async =>
      const [];

  /// Makes a file or folder the bridge wrote for the child usable by it.
  /// Only a backend with a separate OS user needs it; the bridge's umask
  /// (077) makes everything owner-only otherwise.
  Future<void> share(String path, {bool directory = false}) async {}

  /// Whether this mechanism passed the REAL probe with the REAL launcher on
  /// a real machine of the host's operating system, as recorded in
  /// `docs/acceptance/key-isolation.md` (spec section 5, AC-D9). A probe
  /// that passes with an unverified backend never makes a protected start:
  /// one machine's pass is not the documented evidence for the mechanism,
  /// and the status rule says an unverified row is `refused`.
  bool get verified => true;
}

/// No isolation: the child sees what the bridge's user sees. Only the
/// environment is cleaned (K1). The probe fails with it wherever state
/// exists, so it can only run in mode `unisolated` (or with no model
/// process at all).
class NoIsolation extends IsolationBackend {
  const NoIsolation();
  @override
  String get name => 'none';
  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) => plan;
}

/// Linux: the generated `sandbox.sh` (bubblewrap, spec 3.1). The bridge
/// passes the dynamic parts as options; the script adds the system
/// allowlist and the CLIs it was generated for:
///
///     sandbox.sh [--action] --work DIR [--rw DIR]... [--ro PATH]... -- CMD ARGS
///
/// With `--print` the script prints the bubblewrap argument list
/// (NUL-separated) instead of running it, which [mounts] parses for K10.
class BwrapIsolation extends IsolationBackend {
  const BwrapIsolation(
    this.script, {
    this.readOnly = const [],
    this.starter = _processStart,
    this.verified = true,
  });

  /// Path of `sandbox.sh`.
  final String script;

  /// Verified on Linux only (bubblewrap does not exist elsewhere).
  @override
  final bool verified;

  /// `SANDBOX_RO_PATHS`: extra read-only paths the operator allowed.
  final List<String> readOnly;
  final ProcessStarter starter;

  @override
  String get name => 'bwrap';

  List<String> _options(LaunchPlan plan, String workingDirectory) => [
    if (plan.view == LaunchView.action) '--action',
    '--work',
    workingDirectory,
    for (final w in plan.writable) ...['--rw', w],
    for (final r in readOnly) ...['--ro', r],
  ];

  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) => plan.copyWith(
    executable: script,
    arguments: [
      ..._options(plan, workingDirectory),
      '--',
      plan.executable,
      ...plan.arguments,
    ],
  );

  @override
  Future<List<Mount>> mounts(LaunchPlan plan, String workingDirectory) async {
    final p = await starter(
      script,
      [
        '--print',
        ..._options(plan, workingDirectory),
        '--',
        plan.executable,
        ...plan.arguments,
      ],
      environment: childEnvironment(
        parent: Platform.environment,
        extra: plan.environment,
      ),
      includeParentEnvironment: false,
    );
    unawaited(p.stdin.close().catchError((Object _) {}));
    final out = p.stdout.fold<List<int>>([], (a, b) => a..addAll(b));
    final err = p.stderr.transform(utf8.decoder).join();
    final code = await p.exitCode;
    if (code != 0) {
      throw IsolationException(
        'sandbox $script --print failed with exit $code: '
        '${(await err).trim()}',
      );
    }
    return parseBwrapMounts(
      utf8.decode(await out, allowMalformed: true).split('\u0000'),
    );
  }
}

/// The binds of a bubblewrap argument list. `--tmpfs`, `--dev`, `--proc`,
/// `--dir` and `--symlink` expose no host content and are skipped.
List<Mount> parseBwrapMounts(List<String> argv) {
  final mounts = <Mount>[];
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    switch (a) {
      case '--bind' || '--bind-try' || '--dev-bind' || '--dev-bind-try':
        if (i + 2 < argv.length) {
          mounts.add(Mount(argv[i + 1], argv[i + 2], writable: true));
        }
        i += 2;
      case '--ro-bind' || '--ro-bind-try':
        if (i + 2 < argv.length) mounts.add(Mount(argv[i + 1], argv[i + 2]));
        i += 2;
      case '--symlink' || '--setenv' || '--chmod':
        i += 2;
      case '--tmpfs' || '--dev' || '--proc' || '--dir' || '--unsetenv':
        i += 1;
      case '--':
        return mounts;
    }
  }
  return mounts;
}

/// Docker: the child runs as the unprivileged `model` user through
/// `sudo -u model` (spec 2.2, Docker row). `/data` (mode 700, owned by
/// `bot`) is unreadable for that user. `--preserve-env` hands over exactly
/// the names of the K1 environment (sudoers: SETENV).
class SudoIsolation extends IsolationBackend {
  const SudoIsolation({
    this.user = 'model',
    this.sudo = 'sudo',
    this.verified = true,
  });
  final String user;
  final String sudo;

  /// The Linux image (Docker row); the macOS dedicated model user (spec
  /// 3.2, second choice) is [macosModelUserVerified].
  @override
  final bool verified;

  @override
  String get name => 'sudo';

  /// The work folder is group-owned by the group the bridge user and the
  /// model user share (`jaywork` in the image, setgid): the bridge's 077
  /// umask is widened to that group for what the model must read or write.
  @override
  Future<void> share(String path, {bool directory = false}) =>
      restrictMode(path, mode: directory ? '2770' : '660');

  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) {
    final names = childEnvironment(
      parent: Platform.environment,
      extra: plan.environment,
    ).keys.toList()..sort();
    return plan.copyWith(
      executable: sudo,
      arguments: [
        '-n',
        '-u',
        user,
        if (names.isNotEmpty) '--preserve-env=${names.join(',')}',
        '--',
        plan.executable,
        ...plan.arguments,
      ],
    );
  }
}

/// A protected path that a plan's mount exposes (K10).
class MountViolation {
  const MountViolation(this.mount, this.path, this.reason);
  final Mount mount;
  final String path;
  final String reason;
  @override
  String toString() => '$mount $reason $path';
}

/// The real path of [path]: symlinks of the longest existing prefix
/// resolved, the rest appended (a protected file may not exist yet).
String realPathOf(String path) {
  var p = File(path).absolute.path;
  final tail = <String>[];
  while (true) {
    final type = FileSystemEntity.typeSync(p, followLinks: true);
    if (type != FileSystemEntityType.notFound) {
      try {
        final real = Directory(p).resolveSymbolicLinksSync();
        return _normalize([real, ...tail.reversed].join('/'));
      } on FileSystemException {
        break;
      }
    }
    final parent = File(p).parent.path;
    if (parent == p) break;
    tail.add(p.substring(parent.length).replaceAll(RegExp('^/+'), ''));
    p = parent;
  }
  return _normalize(File(path).absolute.path);
}

String _normalize(String p) {
  final parts = <String>[];
  for (final s in p.split('/')) {
    if (s.isEmpty || s == '.') continue;
    if (s == '..') {
      if (parts.isNotEmpty) parts.removeLast();
      continue;
    }
    parts.add(s);
  }
  return '/${parts.join('/')}';
}

bool _within(String path, String dir) =>
    path == dir || dir == '/' || path.startsWith('$dir/');

/// K10: every mount whose (real) source is a protected path, a parent of
/// one, or lies below [stateDir]. Pure apart from resolving symlinks.
///
/// [windows] compares Windows paths (`\`, drive letters, no case; a
/// mount there is an ACL grant of the installer or a folder handed to the
/// model account), so the check also holds when it runs on another host
/// (unit tests of the Windows plan).
List<MountViolation> checkMounts(
  List<Mount> mounts, {
  required Iterable<String> protectedPaths,
  required String stateDir,
  bool windows = false,
}) {
  final real = windows ? windowsRealPathKey : realPathOf;
  final within = windows ? windowsWithin : _within;
  final state = real(stateDir);
  final protected = {for (final p in protectedPaths) real(p)};
  final out = <MountViolation>[];
  for (final m in mounts) {
    final src = real(m.source);
    if (within(src, state)) {
      out.add(MountViolation(m, state, 'lies in the state folder'));
      continue;
    }
    for (final p in protected) {
      if (src == p) {
        out.add(MountViolation(m, p, 'is the protected path'));
        break;
      }
      if (within(p, src)) {
        out.add(MountViolation(m, p, 'is a parent of the protected path'));
        break;
      }
    }
  }
  return out;
}

/// Starts model and action children through [backend] with the K1
/// environment, after the K10 check of the plan's view (cached per
/// executable and view).
class ModelLauncher {
  ModelLauncher({
    this.backend = const NoIsolation(),
    this.protectedPaths = const [],
    this.stateDir,
    Map<String, String>? parentEnvironment,
    ProcessStarter? starter,
    bool? windows,
  }) : parentEnvironment = parentEnvironment ?? Platform.environment,
       _starter = starter ?? _processStart,
       windows = windows ?? Platform.isWindows;

  final IsolationBackend backend;
  final List<String> protectedPaths;

  /// The bridge's state folder; null = no K10 check (no state layout,
  /// e.g. unit tests of a provider).
  final String? stateDir;
  final Map<String, String> parentEnvironment;
  final ProcessStarter _starter;
  final bool windows;
  final _checked = <String>{};

  /// Throws [IsolationException] naming each mount that would expose a
  /// protected path (K10).
  Future<void> checkPlan(LaunchPlan plan, String workingDirectory) async {
    final state = stateDir;
    if (state == null) return;
    final key = '${plan.view.name}\u0000${plan.executable}';
    if (_checked.contains(key)) return;
    final mounts = await backend.mounts(plan, workingDirectory);
    final bad = checkMounts(
      [
        ...mounts,
        Mount(workingDirectory, workingDirectory, writable: true),
        for (final w in plan.writable) Mount(w, w, writable: true),
      ],
      protectedPaths: protectedPaths,
      stateDir: state,
      windows: windows,
    );
    if (bad.isNotEmpty) {
      throw IsolationException(
        'Refusing to start ${plan.executable}: its view would expose '
        'protected bot state (K10): ${bad.join('; ')}. Fix the bot folder '
        'layout or SANDBOX_RO_PATHS (rerun the setup command).',
      );
    }
    _checked.add(key);
  }

  /// See [IsolationBackend.share].
  Future<void> share(String path, {bool directory = false}) =>
      backend.share(path, directory: directory);

  /// Starts [plan] in [workingDirectory] inside the isolation.
  Future<Process> start(
    LaunchPlan plan, {
    required String workingDirectory,
  }) async {
    await checkPlan(plan, workingDirectory);
    await backend.share(workingDirectory, directory: true);
    final wrapped = backend.wrap(plan, workingDirectory);
    return _starter(
      wrapped.executable,
      wrapped.arguments,
      workingDirectory: workingDirectory,
      environment: childEnvironment(
        parent: parentEnvironment,
        extra: wrapped.environment,
        windows: windows,
      ),
      includeParentEnvironment: false,
    );
  }
}

/// Status of the macOS sandbox-exec mechanism (spec 3.2 first choice,
/// AC-D9). False until the REAL launcher passed the REAL probe on a real
/// Mac (`src/bots/llm_bridge/test/isolation_macos_test.dart`) and that run
/// is recorded with the macOS and CLI versions in
/// `docs/acceptance/key-isolation.md`; flip it in the same commit as that
/// row and the installer's `MACOS_ISOLATION_VERIFIED`. While false, CLI
/// providers and actions never start in mode `required` on macOS (a NEW
/// bot is refused, an old one runs `unisolated`), also when the probe on
/// one machine passes: a profile generator test or a dry run is
/// configuration coverage, not verification.
const macosSandboxVerified = false;

/// Status of the macOS dedicated model user (spec 3.2 second choice,
/// `sudo -u _jaymodel`); same rule as [macosSandboxVerified].
const macosModelUserVerified = false;

/// [s] as a string literal of Apple's sandbox profile language (SBPL).
String sbplString(String s) =>
    '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

String _sbplUnescape(String s) =>
    s.replaceAllMapped(RegExp(r'\\(.)'), (m) => m.group(1)!);

/// Folders every macOS process reads anyway under `(allow default)`; an
/// executable there needs no rule of its own.
const _macosSystemPrefixes = [
  '/usr/',
  '/bin/',
  '/sbin/',
  '/System/',
  '/Library/Apple/',
];

String _parentOf(String path) {
  final i = path.lastIndexOf('/');
  return i <= 0 ? '/' : path.substring(0, i);
}

/// Every proper ancestor of [path] below `/`, outermost first.
List<String> _ancestors(String path) {
  final out = <String>[];
  var p = _parentOf(path);
  while (p != '/') {
    out.insert(0, p);
    p = _parentOf(p);
  }
  return out;
}

/// The profile of ONE macOS launch (spec 3.2): [base] is the bot's
/// `model.sb` written by the setup script (`(allow default)`, no write
/// except devices and the per-user temp folder, no read or write of the
/// home folder, read-only allows for the provider CLIs and their
/// interpreters, the state folder denied last). The bridge appends what
/// only it knows at launch time: the work folder and the CLI login folders
/// (read-write), `SANDBOX_RO_PATHS` and the executable's own folder
/// (read-only), metadata reads of their parent folders (resolving a path
/// needs them), and then, LAST, a deny of every entry of
/// `protectedPaths(config)` and the state folder. SBPL applies the last
/// matching rule, so no allow above can open protected state, also when
/// the store lives outside the default layout.
///
/// Paths are written as real paths: the sandbox matches the resolved path
/// (`/var` is `/private/var` on macOS). A protected path is denied under
/// both its given and its real spelling.
String macosLaunchProfile({
  required String base,
  required String workingDirectory,
  List<String> writable = const [],
  List<String> readOnly = const [],
  String? executable,
  required List<String> protectedPaths,
  required String stateDir,
}) {
  final rules = <String>[];
  final opened = <String>[];
  void allow(String ops, String path, {String filter = 'subpath'}) {
    final real = realPathOf(path);
    rules.add('(allow $ops ($filter ${sbplString(real)}))');
    opened.add(real);
  }

  allow('file-read* file-write*', workingDirectory);
  for (final w in writable) {
    allow('file-read* file-write*', w);
  }
  for (final r in readOnly) {
    allow('file-read*', r);
  }
  final exe = executable;
  if (exe != null && exe.startsWith('/')) {
    final real = realPathOf(exe);
    if (!_macosSystemPrefixes.any(real.startsWith)) {
      // An action's own script or a CLI given by path: its file and the
      // folder it really lives in, like `exe()` in the Linux sandbox.sh.
      if (exe != real) allow('file-read*', exe, filter: 'literal');
      allow('file-read*', _parentOf(real));
    }
  }
  final parents = <String>{for (final p in opened) ..._ancestors(p)}.toList()
    ..sort();
  final deny = <String>{};
  for (final p in [stateDir, ...protectedPaths]) {
    deny.add(_normalizeSlashes(p));
    deny.add(realPathOf(p));
  }
  return [
    base.trimRight(),
    '',
    ';; --- added by the bridge for this launch (arch-key-isolation 3.2) ---',
    ...rules,
    for (final p in parents)
      '(allow file-read-metadata (literal ${sbplString(p)}))',
    ';; --- protected bot state, LAST: no rule above can open it (K5, K10) ---',
    for (final p in deny)
      '(deny file-read* file-write* (subpath ${sbplString(p)}))',
    '',
  ].join('\n');
}

String _normalizeSlashes(String p) {
  final abs = File(p).absolute.path;
  final parts = abs.split('/').where((s) => s.isNotEmpty && s != '.');
  return '/${parts.join('/')}';
}

/// The paths a profile opens with an explicit `allow` of file contents
/// (`file-read*`, `file-write*` on a `subpath` or `literal`), as [Mount]s
/// for K10. Metadata-only allows and the `(allow default)` of the system
/// are not listed: the home folder deny and the final state deny cover
/// what K10 protects, and K10 refuses an explicit allow of state or of a
/// parent of a protected path (a layout mistake fails at start).
List<Mount> parseSandboxProfileMounts(String profile) {
  final rule = RegExp(
    r'^\(allow ((?:file-read\*|file-write\*)(?: (?:file-read\*|file-write\*))*)'
    r' \((?:subpath|literal) "((?:[^"\\]|\\.)*)"\)\)$',
  );
  final out = <Mount>[];
  for (final raw in const LineSplitter().convert(profile)) {
    final m = rule.firstMatch(raw.trim());
    if (m == null) continue;
    final path = _sbplUnescape(m.group(2)!);
    out.add(Mount(path, path, writable: m.group(1)!.contains('file-write*')));
  }
  return out;
}

/// macOS, first choice of spec 3.2: every model and action child starts as
/// `sandbox-exec -p <profile> CMD ARGS` with the profile of
/// [macosLaunchProfile] (the bot's `model.sb` plus this launch's folders
/// and the protected paths of the ACTUAL configuration). `sandbox-exec` is
/// deprecated by Apple but ships with every current macOS; the bridge runs
/// outside it. The child's `TMPDIR` is a `.tmp` folder inside its work
/// folder, so its temporary files stay in the only folder it owns.
class SandboxExecIsolation extends IsolationBackend {
  SandboxExecIsolation(
    this.profilePath, {
    required this.protectedPaths,
    required this.stateDir,
    this.readOnly = const [],
    this.sandboxExec = '/usr/bin/sandbox-exec',
    this.verified = macosSandboxVerified,
    String Function(String path)? readProfile,
  }) : _read = readProfile ?? ((p) => File(p).readAsStringSync());

  /// `SANDBOX_PROFILE`, default `<bot>/model.sb`.
  final String profilePath;

  /// `protectedPaths(config)`: denied last in every profile.
  final List<String> protectedPaths;
  final String stateDir;

  /// `SANDBOX_RO_PATHS`.
  final List<String> readOnly;
  final String sandboxExec;
  final String Function(String path) _read;

  @override
  final bool verified;

  @override
  String get name => 'sandbox-exec';

  /// The complete profile of [plan] in [workingDirectory]. Throws
  /// [IsolationException] when `model.sb` is missing (fail closed).
  String profileFor(LaunchPlan plan, String workingDirectory) {
    final String base;
    try {
      base = _read(profilePath);
    } on FileSystemException catch (e) {
      throw IsolationException(
        'macOS sandbox profile $profilePath is unreadable '
        '(${e.osError?.message ?? e.message}); rerun the setup command.',
      );
    }
    if (!base.contains('(version 1)')) {
      throw IsolationException(
        'macOS sandbox profile $profilePath is not a sandbox profile; '
        'rerun the setup command.',
      );
    }
    return macosLaunchProfile(
      base: base,
      workingDirectory: workingDirectory,
      writable: plan.writable,
      readOnly: readOnly,
      executable: plan.executable,
      protectedPaths: protectedPaths,
      stateDir: stateDir,
    );
  }

  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) {
    final tmp = '$workingDirectory/.tmp';
    try {
      Directory(tmp).createSync(recursive: true);
    } on FileSystemException {
      // The child then fails on its own temp files, not on the launch.
    }
    return plan.copyWith(
      executable: sandboxExec,
      arguments: [
        '-p',
        profileFor(plan, workingDirectory),
        plan.executable,
        ...plan.arguments,
      ],
      environment: {...plan.environment, 'TMPDIR': tmp},
    );
  }

  @override
  Future<List<Mount>> mounts(LaunchPlan plan, String workingDirectory) async =>
      parseSandboxProfileMounts(profileFor(plan, workingDirectory));
}
