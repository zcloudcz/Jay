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
  });

  /// Path of `sandbox.sh`.
  final String script;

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
  const SudoIsolation({this.user = 'model', this.sudo = 'sudo'});
  final String user;
  final String sudo;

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
List<MountViolation> checkMounts(
  List<Mount> mounts, {
  required Iterable<String> protectedPaths,
  required String stateDir,
}) {
  final state = realPathOf(stateDir);
  final protected = {for (final p in protectedPaths) realPathOf(p)};
  final out = <MountViolation>[];
  for (final m in mounts) {
    final src = realPathOf(m.source);
    if (_within(src, state)) {
      out.add(MountViolation(m, state, 'lies in the state folder'));
      continue;
    }
    for (final p in protected) {
      if (src == p) {
        out.add(MountViolation(m, p, 'is the protected path'));
        break;
      }
      if (_within(p, src)) {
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
