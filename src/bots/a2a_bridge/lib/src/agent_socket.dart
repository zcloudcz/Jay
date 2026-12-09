// ---------------------------------------------------------------------------
// agent_socket.dart - the agent API of an A2A bot (arch-agent-api.md 2)
// ---------------------------------------------------------------------------
// The A2A agent is REMOTE: no model process runs on this host, so there is
// nothing to hand tools to and isolation is `not_applicable`.
// `AGENT_TOOLS=on` is therefore refused with one log line (AgentToolsGate,
// bridge a2a) and no run token is ever minted.
//
// What the bridge does embed is the same AgentService for the HOST
// OPERATOR: with `AGENT_SOCKET=on` it serves `state/agent.sock` (mode 600)
// with the operator token in `state/agent.token`, so `jay --state <state>
// ...` can act for this bot's identity (create a space, invite, post) while
// the bridge keeps the only copy of the keys. Linux and macOS only (no
// named-pipe listener on Windows yet).
// ---------------------------------------------------------------------------

import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:jay_agent/jay_agent.dart'
    show
        AgentBridge,
        AgentConfig,
        AgentService,
        AgentSocketServer,
        AgentToolsGate,
        BotAgentBackend,
        FileAuditLog,
        attachAgentEvents;

/// The running operator socket.
class A2aAgentSocket {
  A2aAgentSocket._(this.service, this.server);

  final AgentService service;
  final AgentSocketServer server;

  Future<void> close() async {
    await server.close();
    await service.close();
  }
}

/// Logs the AGENT_TOOLS refusal and starts the operator socket when
/// `AGENT_SOCKET=on`; returns null when it is off (or not possible here).
/// Call before the glue's `onMessage`, which connects.
Future<A2aAgentSocket?> startA2aAgentSocket({
  required Map<String, String> env,
  required IsolationDecision decision,
  required CallTypeBot bot,
  required String apiUrl,
  required String stateDir,
  void Function(String line) log = _noLog,
}) async {
  if ((env['AGENT_TOOLS']?.trim() ?? '').isNotEmpty) {
    try {
      final gate = AgentToolsGate.decide(
        setting: env['AGENT_TOOLS'],
        decision: decision,
        bridge: AgentBridge.a2a,
        os: Platform.operatingSystem,
      );
      if (gate.requested) log(gate.message);
    } on FormatException catch (e) {
      log('${e.message}; agent tools stay off.');
    }
  }
  final on = switch (env['AGENT_SOCKET']?.trim().toLowerCase()) {
    'on' || '1' || 'true' || 'yes' => true,
    _ => false,
  };
  if (!on) return null;
  if (Platform.isWindows) {
    log('AGENT_SOCKET: not available on Windows yet (no named pipe).');
    return null;
  }
  final AgentConfig config;
  try {
    config = AgentConfig.fromEnvironment(env);
  } on FormatException catch (e) {
    log('${e.message}; the agent socket stays off.');
    return null;
  }
  final backend = BotAgentBackend(bot: bot, apiUrl: apiUrl, log: log);
  final service = AgentService(
    backend: backend,
    config: config,
    audit: FileAuditLog('$stateDir/agent-audit.log'),
    // Operator tokens only: no model under this bridge.
    exposure: const AgentToolsGate.off(),
    log: log,
  );
  await service.tokens.loadOperatorToken('$stateDir/agent.token');
  final server = await AgentSocketServer.bind('$stateDir/agent.sock', service);
  // Reactions, forms and space changes feed the operator's events; the
  // glue sets no handler for them (it answers messages only). Button
  // presses keep going to the glue as before.
  attachAgentEvents(bot, backend, buttons: false);
  log('Agent socket for the operator: ${server.path} (jay --state $stateDir).');
  return A2aAgentSocket._(service, server);
}

void _noLog(String _) {}
