/// Start-up isolation of the LLM bridge (spec
/// `2026-12-09-spaces/arch-key-isolation.md` 2.0, K5, K10): which launcher
/// the CLI providers and actions use, the probe through it, and the mode.
library;

import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';

import 'config.dart';
import 'os_process.dart' show HostOs;

/// A refused start: the bridge exits with [isolationExitCode] and
/// [message].
class IsolationStartException implements Exception {
  const IsolationStartException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The outcome of [prepareIsolation].
class IsolationSetup {
  const IsolationSetup({
    required this.decision,
    required this.launcher,
    this.excluded = const {},
    this.warnings = const [],
    this.probes = const {},
  });

  final IsolationDecision decision;

  /// The ONE launcher of every model and action child (K4).
  final ModelLauncher launcher;

  /// Providers that must not run in this mode (Codex when unisolated).
  final Set<LlmProviderKind> excluded;

  /// Lines for the start log.
  final List<String> warnings;
  final Map<LaunchView, ProbeReport> probes;
}

/// The CLI providers of [config]'s chain.
List<ProviderSettings> cliChain(LlmConfig config) =>
    [config.primary, ...config.fallbacks].where((p) => p.isCli).toList();

/// Whether [config] starts a local model process (spec 2.0).
bool hasModelProcess(LlmConfig config) =>
    cliChain(config).isNotEmpty || config.actions.isNotEmpty;

/// The launcher for [config] with [backend], K10 checked against the
/// actual protected paths. [os] (default the host) decides the Windows
/// rules: environment allowlist, path comparison, PowerShell probe.
ModelLauncher launcherFor(
  LlmConfig config,
  Map<String, String> env,
  IsolationBackend backend, {
  ProcessStarter? starter,
  HostOs? os,
}) => ModelLauncher(
  backend: backend,
  protectedPaths: protectedPaths(config.layout, env),
  stateDir: config.layout.stateDir,
  parentEnvironment: env,
  starter: starter,
  windows: (os ?? HostOs.current).isWindows,
);

/// The isolation backend of this host for [config]: the settings of
/// [env] read with the rules of [os] (the seam that lets the macOS and
/// Windows launch plans be tested on any host).
IsolationBackend isolationBackendFor(
  LlmConfig config,
  Map<String, String> env, {
  HostOs? os,
}) => isolationBackendFromEnvironment(
  env,
  config.layout,
  os: (os ?? HostOs.current).name,
);

/// Runs the probe for every view [config] uses: the model view when a CLI
/// provider exists (in the primary CLI's work folder, with every CLI login
/// folder writable), the action view when actions exist.
Future<Map<LaunchView, ProbeReport>> probeViews(
  LlmConfig config,
  Map<String, String> env,
  ModelLauncher launcher, {
  int? bridgePid,
}) async {
  final layout = config.layout;
  final protected = protectedPaths(layout, env);
  final clis = cliChain(config);
  final out = <LaunchView, ProbeReport>{};
  if (clis.isNotEmpty) {
    out[LaunchView.model] = await runIsolationProbe(
      launcher: launcher,
      layout: layout,
      protected: protected,
      workingDirectory: clis.first.cliWorkDir!,
      writable: [
        for (final c in clis)
          if (c.loginDir != null) c.loginDir!,
      ],
      bridgePid: bridgePid,
    );
  }
  if (config.actions.isNotEmpty) {
    out[LaunchView.action] = await runIsolationProbe(
      launcher: launcher,
      layout: layout,
      protected: protected,
      workingDirectory: config.actionsWorkDir,
      view: LaunchView.action,
      bridgePid: bridgePid,
    );
  }
  return out;
}

/// Decides the isolation mode of this start. Throws
/// [IsolationStartException] for a refused start (exit 78). [backend],
/// [newStore], [os] and [starter] are seams for tests; by default they come
/// from the environment, the store file and the host.
Future<IsolationSetup> prepareIsolation(
  LlmConfig config,
  Map<String, String> env, {
  IsolationBackend? backend,
  bool? newStore,
  int? bridgePid,
  HostOs? os,
  ProcessStarter? starter,
}) async {
  final layout = config.layout;
  final IsolationBackend b;
  try {
    b = backend ?? isolationBackendFor(config, env, os: os);
  } on StateError catch (e) {
    throw IsolationStartException(e.message);
  }
  final launcher = launcherFor(config, env, b, starter: starter, os: os);
  final model = hasModelProcess(config);
  final probes = <LaunchView, ProbeReport>{};
  if (model) {
    probes.addAll(
      await probeViews(config, env, launcher, bridgePid: bridgePid),
    );
  }
  // One report for the decision: the first failing view, else any passing.
  final failing = probes.values.where((p) => !p.passed);
  final probe = failing.isNotEmpty
      ? failing.first
      : (probes.isEmpty ? null : probes.values.first);
  final decision = decideIsolation(
    hasModelProcess: model,
    newStore: newStore ?? !File(layout.storePath).existsSync(),
    markerPresent: hasIsolationMarker(layout.storePath),
    setting: config.isolation,
    probe: probe,
    backend: b.name,
    backendVerified: b.verified,
  );
  if (decision.refused) throw IsolationStartException(decision.message);
  // K10 is a layout mistake, never a reason to fall back: a backend that
  // mounts state must not run even an old store.
  if (b is! NoIsolation) {
    for (final r in probes.values) {
      final e = r.error;
      if (e != null && e.contains('(K10)')) throw IsolationStartException(e);
    }
  }
  final warnings = <String>[];
  final excluded = <LlmProviderKind>{};
  if (decision.isUnisolated) {
    warnings.add(decision.message);
    if (!decision.allowsCodex &&
        [
          config.primary,
          ...config.fallbacks,
        ].any((p) => p.kind == LlmProviderKind.codexCli)) {
      if (config.provider == LlmProviderKind.codexCli) {
        throw const IsolationStartException(
          'Refusing to start: the Codex CLI cannot run unisolated (its '
          'read-only mode still reads every file, including this bot\'s '
          'keys). Rerun the setup command on a machine that can isolate it, '
          'or choose another provider.',
        );
      }
      excluded.add(LlmProviderKind.codexCli);
      warnings.add(
        'Codex fallback disabled: it cannot run unisolated (its read-only '
        'mode still reads every file).',
      );
    }
  }
  if ((env['AGENT_TOOLS']?.trim() ?? '').isNotEmpty &&
      !decision.allowsAgentTools) {
    warnings.add(
      'AGENT_TOOLS stays off: agent tools need isolation status verified '
      '(now ${decision.status}).',
    );
  }
  return IsolationSetup(
    decision: decision,
    // Unisolated keeps the old behaviour: the model already sees the
    // state, so children start directly, with the K1 environment only.
    launcher: decision.isUnisolated
        ? ModelLauncher(
            parentEnvironment: env,
            starter: starter,
            windows: (os ?? HostOs.current).isWindows,
          )
        : launcher,
    excluded: excluded,
    warnings: warnings,
    probes: probes,
  );
}

/// Empties the bridge's own work subfolders (`work/cli`, `work/actions`)
/// at start (K3: model working directories are wiped at start). An
/// explicit `LLM_CLI_WORKDIR` is left alone: it may be an operator's
/// folder.
Future<void> wipeWorkDirs(LlmConfig config, Map<String, String> env) async {
  final dirs = [
    config.actionsWorkDir,
    if ((env['LLM_CLI_WORKDIR']?.trim() ?? '').isEmpty)
      '${config.layout.workDir}/cli',
  ];
  for (final d in dirs) {
    final dir = Directory(d);
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      await dir.create(recursive: true);
    } on FileSystemException {
      // Not fatal: the provider creates its folder before each run.
    }
  }
}
