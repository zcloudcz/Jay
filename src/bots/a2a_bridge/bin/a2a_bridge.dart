import 'dart:io';

import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:a2a_bridge/src/jay_glue.dart';
import 'package:calltype_bot/calltype_bot.dart';

/// Entry point: a Jay contact whose replies come from an A2A agent.
/// Configuration is environment-only (see README) so the same image runs
/// anywhere and no secret lands in a file or an argument list.
Future<void> main(List<String> args) async {
  // K6 (spec 2026-12-09-spaces/arch-key-isolation): state files 600/700.
  restrictProcessUmask();
  // K7: no token or key in a log line.
  final scrub = <String>{};
  void log(String line) => stdout.writeln(
    '${DateTime.now().toUtc().toIso8601String()} ${scrubSecrets(line, scrub)}',
  );

  final BridgeConfig config;
  try {
    config = BridgeConfig.fromEnvironment(Platform.environment);
  } on ConfigException catch (e) {
    stderr.writeln(e.message);
    exit(78); // EX_CONFIG
  }
  scrub.addAll(config.secretValues);
  // `--doctor` (spec arch-key-isolation 2.2): no local model process here,
  // so folder modes and secrets in the environment only.
  if (args.contains('--doctor')) {
    exit(
      await runDoctor(
        layout: BotLayout(storePath: config.storePath),
        env: Platform.environment,
        backend: const NoIsolation(),
        hasModelProcess: false,
      ),
    );
  }
  if (config.secretWarning != null) log(config.secretWarning!);
  // `--owner-confirm <fingerprint>` (arch-delegation.md 2.1): offline.
  final confirmed = await runOwnerConfirm(
    args,
    storePath: config.storePath,
    env: Platform.environment,
    out: stdout.writeln,
  );
  if (confirmed != null) exit(confirmed);

  final client = A2aClient(
    agentUrl: config.agentUrl,
    token: config.token,
    endpointOverride: config.endpointUrl,
    log: log,
  );
  // WHY the card comes BEFORE the bot starts: its `name` is the default
  // display name the bot registers with, and an unusable agent should stop
  // the container (restart policy retries) instead of running a mute bot.
  final AgentCard card;
  try {
    card = await client.discover();
  } on A2aConfigException catch (e) {
    stderr.writeln(e.message);
    exit(78); // EX_CONFIG
  } catch (e) {
    stderr.writeln('Cannot read the A2A agent card: $e');
    exit(69); // EX_UNAVAILABLE
  }
  log(
    'Agent "${card.name}" at ${client.endpoint} (${client.version.name}), '
    '${card.skills.length} skill(s).',
  );

  final state = await StateStore.open(config.statePath, log: log);

  final CallTypeBot bot;
  try {
    bot = await CallTypeBot.start(
      apiBaseUrl: config.apiUrl,
      storePath: config.storePath,
      displayName:
          config.displayName ?? (card.name.isEmpty ? 'Agent' : card.name),
      log: log,
    );
  } on StateError catch (error) {
    // Store key problems: a clear one-liner beats a stack trace.
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  } catch (error) {
    stderr.writeln('Cannot reach the CallType API: $error');
    exit(69); // EX_UNAVAILABLE
  }
  log('Bot ${bot.handle} starting, invite: ${bot.inviteLink}');
  // The agent is remote: no model process on this host (arch-key-isolation
  // F11), reported to the owner as not_applicable (AC-D13).
  bot.isolation = decideIsolation(
    hasModelProcess: false,
    newStore: false,
    markerPresent: false,
  );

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
    stderr.writeln(e.message);
    await bot.close();
    exit(78); // EX_CONFIG
  }

  // Delegation (arch-delegation.md 2.1): the allowlist decides in mode
  // `legacy`; the root owner is pinned for the signed list.
  bot.delegation.operator = OperatorAccess(staticOwners: allowedIds);
  try {
    await enrollFromSettings(
      bot.delegation,
      Platform.environment,
      allowedHandles: config.allowedHandles,
    );
  } on DelegationConfigException catch (e) {
    stderr.writeln(e.message);
    await bot.close();
    exit(e.exitCode);
  }

  // arch-agent-api.md 2: AGENT_TOOLS is refused (remote agent); the
  // operator socket (AGENT_SOCKET=on) gives the host's `jay` CLI this
  // identity without a second copy of the keys.
  final agentSocket = await startA2aAgentSocket(
    env: Platform.environment,
    decision: bot.isolation!,
    bot: bot,
    apiUrl: config.apiUrl,
    stateDir: BotLayout(storePath: config.storePath).stateDir,
    log: log,
  );

  final bridge = A2aBridge(
    client: client,
    state: state,
    card: card,
    timeout: config.timeout,
    pollInterval: config.pollInterval,
    log: log,
  );
  await runJayGlue(
    bot,
    bridge: bridge,
    allowedIds: allowedIds,
    ackReactions: config.ackReactions,
    log: log,
  );
  final note = config.dataNote;
  if (note != null && await bot.setRunOptions(BotRunOptions(data: note))) {
    log(
      'Published the data note (processing ${note.processing.name}, '
      'retention ${note.retention.name}).',
    );
  }
  log(
    'Connected. Waiting for messages (acknowledgement reactions: '
    '${config.ackReactions ? 'on' : 'off'}).',
  );

  // Let `docker stop` flush the DB instead of killing mid-write.
  Future<void> shutdown(ProcessSignal _) async {
    log('Shutting down.');
    await agentSocket?.close();
    await bot.close();
    client.close();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(shutdown);
}
