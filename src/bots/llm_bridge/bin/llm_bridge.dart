import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:llm_bridge/src/jay_glue.dart';

/// Entry point: a Jay contact whose replies come from an LLM.
/// Configuration is environment-only (see README) so the same binary runs
/// as a user service, in Docker or by hand, and no secret lands in an
/// argument list or shell history.
Future<void> main(List<String> args) async {
  // Windows key isolation (spec arch-key-isolation 3.3): the bridge starts
  // itself as the helper that launches a model child under the model
  // account. Nothing else runs in that mode (no settings, no store).
  if (args.isNotEmpty && args.first == logonLaunchFlag) {
    exit(runLogonLaunch(args.sublist(1)));
  }
  // K6: every file this process creates is owner-only (600/700).
  restrictProcessUmask();
  final env = Platform.environment;
  // K7: key material never reaches a log line, filled once it is known.
  final scrub = <String>{};
  void log(String line) => stdout.writeln(
    '${DateTime.now().toUtc().toIso8601String()} ${scrubSecrets(line, scrub)}',
  );
  Never fail(String line, int code) {
    stderr.writeln('llm_bridge: ${scrubSecrets(line, scrub)}');
    exit(code);
  }

  // Everything that can be checked offline is checked before the first
  // network call, so a typo fails in a second with one clear line.
  final LlmConfig config;
  try {
    config = LlmConfig.fromEnvironment(env);
  } on ConfigException catch (e) {
    fail('configuration error: ${e.message}', 78); // EX_CONFIG
  }
  scrub.addAll(config.secretValues);

  // `--owner-confirm <fingerprint>` (arch-delegation.md 2.1): offline, only
  // the store and its key.
  final confirmed = await runOwnerConfirm(
    args,
    storePath: config.storePath,
    env: env,
    out: stdout.writeln,
  );
  if (confirmed != null) exit(confirmed);

  // `--doctor` (spec arch-key-isolation 2.2) and `--probe` (used by the
  // setup script; `--write-marker` moves an old store to mode required
  // when the probe passes). Neither needs the store key.
  if (args.contains('--doctor') || args.contains('--probe')) {
    final IsolationBackend backend;
    try {
      backend = isolationBackendFor(config, env);
    } on StateError catch (e) {
      fail(e.message, 78);
    }
    final launcher = launcherFor(config, env, backend);
    if (args.contains('--doctor')) {
      final probes = await probeViews(config, env, launcher);
      exit(
        await runDoctor(
          layout: config.layout,
          env: env,
          backend: backend,
          hasModelProcess: hasModelProcess(config),
          probes: {for (final e in probes.entries) e.key: () async => e.value},
        ),
      );
    }
    final probes = await probeViews(config, env, launcher);
    final passed = probes.values.every((p) => p.passed);
    for (final e in probes.entries) {
      log('Probe (${e.key.name} view, ${backend.name}): ${e.value.describe()}');
    }
    if (passed && !backend.verified && hasModelProcess(config)) {
      // Spec arch-key-isolation 5: one machine's pass is evidence to record
      // (docs/acceptance/key-isolation.md), not a protected start. Writing
      // the marker here would make the next start fail closed.
      log(
        'Probe passed, but the isolation backend ${backend.name} is not '
        'verified on this OS yet: no isolation marker written; the bot '
        'stays unisolated. Record this run to verify the mechanism.',
      );
    } else if (passed && args.contains('--write-marker')) {
      writeIsolationMarker(config.storePath);
      log('Isolation marker written: this store now requires isolation.');
    }
    exit(passed ? 0 : 78);
  }

  final Uint8List storeKey;
  try {
    final keys = SecretSettings(env);
    storeKey = EncryptedFileStore.parseKey(keys.read('BOT_STORE_KEY'));
    scrub.addAll(keys.values);
    final warning = config.secretWarning ?? keys.warning;
    if (warning != null) log(warning);
  } on StateError catch (e) {
    fail('configuration error: ${e.message}', 78); // EX_CONFIG
  }

  // Spec arch-key-isolation 2.0: decide the isolation mode before any
  // model process exists. A new store (no file yet) is protected from its
  // first start; the marker records that.
  await wipeWorkDirs(config, env);
  final IsolationSetup isolation;
  try {
    isolation = await prepareIsolation(config, env);
  } on IsolationStartException catch (e) {
    fail(e.message, isolationExitCode);
  }
  if (!File(config.storePath).existsSync()) {
    writeIsolationMarker(config.storePath);
  }
  isolation.warnings.forEach(log);
  log(
    'Isolation: ${isolation.decision.status} (backend '
    '${isolation.decision.backend}).',
  );
  final modelSecrets = isolation.decision.allowsModelSecrets;

  final provider = buildProvider(
    config,
    log: log,
    launcher: isolation.launcher,
    exclude: isolation.excluded,
  );
  log('Provider: ${provider.label}.');
  // Steering level (arch-steering-model.md 3.3): `native` only for a Claude
  // Code version the spike verified, else `restart`; Codex `queue`.
  final steer = await detectProviderSteer(provider);
  log('Steering: ${steer.name}.');
  // Names and commands only: commands carry no secrets by contract (A1).
  // Secrets typed into forms (spec 2026-12-08-bot-forms): their own
  // encrypted file next to the bot store; the model never sees a value.
  final BotSecrets secrets;
  try {
    secrets = await BotSecrets.open('${config.storePath}.secrets', storeKey);
  } on StateError catch (e) {
    fail(e.message, 78); // EX_CONFIG
  }
  final actions = config.actions.isEmpty
      ? null
      : ActionRunner(
          config.actions,
          timeout: config.actionTimeout,
          // Unisolated: no stored secret reaches a model-driven flow.
          secrets: modelSecrets ? secrets : null,
          launcher: isolation.launcher,
          workDir: config.actionsWorkDir,
        );
  if (actions != null) {
    log(
      'Actions (owners in 1:1 chats only, max ${config.actionSteps} rounds '
      'per message): ${config.actions.join('; ')}.',
    );
  }
  final imageGenerator = buildImageGenerator(config);
  if (imageGenerator != null) log('Image generation: ${imageGenerator.label}.');

  final HistoryStore history;
  try {
    history = await HistoryStore.open(
      config.statePath,
      storeKey,
      cap: config.historyMessages,
      log: log,
    );
  } on FileSystemException catch (e) {
    fail('cannot open ${config.statePath}: ${e.message}', 73); // EX_CANTCREAT
  }

  final CallTypeBot bot;
  try {
    bot = await CallTypeBot.start(
      apiBaseUrl: config.apiUrl,
      storePath: config.storePath,
      displayName: config.displayName,
      log: log,
    );
  } on StateError catch (error) {
    // Store key problems: a clear one-liner beats a stack trace.
    fail(error.message, 78); // EX_CONFIG
  } catch (error) {
    stderr.writeln(
      'llm_bridge: cannot reach the Jay API ${config.apiUrl}: $error',
    );
    exit(69); // EX_UNAVAILABLE
  }
  // The setup scripts wait for this line (handle + invite).
  log('Bot ${bot.handle} starting, invite: ${bot.inviteLink}');
  // The owner-visible status (arch-delegation 3.2, AC-D13).
  bot.isolation = isolation.decision;

  // ponytail: resolved at startup only; restart after changing
  // ALLOWED_HANDLES or after an owner reinstalls Jay (new device id).
  final Map<String, String> allowedIds;
  try {
    allowedIds = await resolveAllowedHandles(
      config.allowedHandles,
      bot.deviceIdForHandle,
      log: log,
    );
  } on ConfigException catch (e) {
    stderr.writeln('llm_bridge: ${e.message}');
    await bot.close();
    exit(78); // EX_CONFIG
  }

  // Delegation (arch-delegation.md 2.1): the operator configuration decides
  // in mode `legacy`; the root owner (BOT_OWNER, else the first allowed
  // handle) is pinned for the signed list.
  bot.delegation.operator = OperatorAccess(
    staticOwners: allowedIds,
    groupMembers: config.groupReplies == GroupReplies.members,
    publicDm: config.publicDm,
  );
  try {
    await enrollFromSettings(
      bot.delegation,
      env,
      allowedHandles: config.allowedHandles,
    );
  } on DelegationConfigException catch (e) {
    stderr.writeln('llm_bridge: ${e.message}');
    await bot.close();
    exit(e.exitCode);
  }
  log(
    'Delegation: mode ${bot.delegation.mode.name}'
    '${bot.delegation.root == null ? ', no root owner' : ', root owner key ${bot.delegation.root!.keyFp}${bot.delegation.root!.verified ? '' : ' (UNVERIFIED)'}'}.',
  );

  // AGENT_TOOLS (arch-agent-api.md 6): only with isolation verified for
  // this platform; otherwise one line says why and no token is minted.
  final agentTools = await LlmAgentTools.start(
    config: config,
    env: env,
    decision: isolation.decision,
    bot: bot,
    launcher: isolation.launcher,
    log: log,
  );

  final bridge = LlmBridge(
    provider: provider,
    history: history,
    displayName: config.displayName,
    systemPrompt: config.systemPrompt,
    timeout: config.timeout,
    progressAfter: config.progressAfter,
    imageGenerator: imageGenerator,
    mediaDir: config.mediaDir,
    retryRateLimit: config.fallbacks.isEmpty,
    actions: actions,
    actionSteps: config.actionSteps,
    summaryKeep: config.historySummary ? config.historyKeep : null,
    secrets: modelSecrets ? secrets : null,
    log: log,
  );
  await runJayGlue(
    bot,
    bridge: bridge,
    allowedIds: allowedIds,
    groupReplies: config.groupReplies,
    peerTurnsCap: config.peerTurnsCap,
    inbound: config.inbound,
    imageMaxBytes: config.imageMaxBytes,
    ackReactions: config.ackReactions,
    forms: config.forms,
    formLanguage: config.formLanguage,
    publicDm: config.publicDm
        ? PublicDmLimiter(
            rate: config.publicRate,
            daily: config.publicDaily,
            botRate: config.publicBotRate,
          )
        : null,
    runOptions: config.runOptions(steer),
    agentTools: agentTools,
    log: log,
  );
  log(
    'Connected. Waiting for messages (acknowledgement reactions: '
    '${config.ackReactions ? 'on' : 'off'}).',
  );

  if (config.greeting) {
    await greetOwners(
      handles: allowedIds.values,
      store: history,
      send: (handle, text) => bot.send(to: handle, text: text),
      displayName: config.displayName,
      log: log,
    );
  }

  // Let `docker stop` / the service manager flush the stores instead of
  // killing mid-write.
  Future<void> shutdown(ProcessSignal _) async {
    log('Shutting down.');
    await agentTools?.close();
    await bot.close();
    await provider.close();
    await imageGenerator?.close();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(shutdown);
}
