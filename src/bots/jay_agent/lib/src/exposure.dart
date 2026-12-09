// ---------------------------------------------------------------------------
// exposure.dart - may a model get agent tools here? (AGENT_TOOLS gate)
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2 ("Tools for a model exist only where epic D
// reports isolation verified") and arch-key-isolation.md K8.
//
// A run token is the only way a model can cause a signed Jay action. It is
// therefore minted only when BOTH hold:
//
// 1. the bridge's isolation decision of THIS start is mode `required` with a
//    passed probe (IsolationDecision.allowsAgentTools), and
// 2. the platform row of the bridge is `verified` in the status table below
//    (packages S13-S16). A platform whose status is `refused` never gets
//    tools, even if a probe passed there (one machine's pass is evidence to
//    record, not a documented mechanism: AC-D9).
//
// In mode `unisolated`, `not_applicable` (no local model, e.g. a remote A2A
// agent) or on a refused platform, `AGENT_TOOLS=on` is refused with a clear
// line for the start log and the switch stays off.
// ---------------------------------------------------------------------------

import 'package:calltype_bot/calltype_bot.dart'
    show
        IsolationDecision,
        macosModelUserVerified,
        macosSandboxVerified,
        windowsModelUserVerified;

/// The bridges that can embed the agent service.
enum AgentBridge { llm, hermes, a2a }

/// Isolation status of a platform for a bridge (S13-S16): `verified` or
/// `refused`. Keep in sync with docs/acceptance/key-isolation.md.
///
/// [hermesMacosVerified] is hermes_bridge's own constant (it lives in that
/// package); the default matches it today.
String agentToolsPlatformStatus(
  String os,
  AgentBridge bridge, {
  bool hermesMacosVerified = false,
}) {
  final verified = switch ((os, bridge)) {
    // S13: bubblewrap (and the Docker model user) verified on Linux; S16:
    // Hermes under its own OS user (`--bridge-user`) verified on Linux.
    ('linux', AgentBridge.llm || AgentBridge.hermes) => true,
    // S14: not run on a real Mac yet.
    ('macos', AgentBridge.llm) =>
      macosSandboxVerified || macosModelUserVerified,
    ('macos', AgentBridge.hermes) => hermesMacosVerified,
    // S15: not run on a real Windows host yet.
    ('windows', AgentBridge.llm) => windowsModelUserVerified,
    // A remote A2A agent has no local model process to isolate: tools are
    // not applicable (it cannot reach a local socket anyway).
    _ => false,
  };
  return verified ? 'verified' : 'refused';
}

/// `AGENT_TOOLS`: requested or not. Throws [FormatException] on a typo, so
/// a misspelled value never silently means "off" or "on".
bool parseAgentToolsSetting(String? value) =>
    switch (value?.trim().toLowerCase()) {
      null || '' || 'off' || '0' || 'false' || 'no' => false,
      'on' || '1' || 'true' || 'yes' => true,
      _ => throw FormatException('AGENT_TOOLS: "$value" is not on or off'),
    };

/// The decision for one bridge start.
class AgentToolsGate {
  const AgentToolsGate._({
    required this.requested,
    required this.enabled,
    required this.message,
  });

  /// Tools off and never requested (the `jay run` daemon: operator tokens
  /// only, no model).
  const AgentToolsGate.off()
    : requested = false,
      enabled = false,
      message = 'AGENT_TOOLS is off.';

  /// Tests of the daemon library itself (no bridge, no model).
  const AgentToolsGate.forTests()
    : requested = true,
      enabled = true,
      message = 'test';

  /// Decides for [bridge] on [os] from the start's [decision].
  factory AgentToolsGate.decide({
    required String? setting,
    required IsolationDecision decision,
    required AgentBridge bridge,
    required String os,
    bool hermesMacosVerified = false,
  }) {
    final requested = parseAgentToolsSetting(setting);
    if (!requested) return const AgentToolsGate.off();
    final platform = agentToolsPlatformStatus(
      os,
      bridge,
      hermesMacosVerified: hermesMacosVerified,
    );
    if (decision.isUnisolated) {
      return const AgentToolsGate._(
        requested: true,
        enabled: false,
        message:
            'AGENT_TOOLS refused: this bot runs in mode unisolated (the model '
            'could read the bot\'s keys), so no run token is minted. Rerun '
            'the setup command to isolate it.',
      );
    }
    if (platform != 'verified') {
      return AgentToolsGate._(
        requested: true,
        enabled: false,
        message: bridge == AgentBridge.a2a
            ? 'AGENT_TOOLS refused: the A2A agent is remote, there is no '
                  'local model process to give tools to.'
            : 'AGENT_TOOLS refused: key isolation of ${bridge.name}_bridge '
                  'on $os has status refused (not verified on a real '
                  'machine yet, docs/acceptance/key-isolation.md).',
      );
    }
    if (!decision.allowsAgentTools) {
      return AgentToolsGate._(
        requested: true,
        enabled: false,
        message:
            'AGENT_TOOLS refused: agent tools need isolation status verified '
            '(now ${decision.status}).',
      );
    }
    return const AgentToolsGate._(
      requested: true,
      enabled: true,
      message: 'AGENT_TOOLS on: run tokens for isolated model runs.',
    );
  }

  final bool requested;
  final bool enabled;

  /// One line for the start log (never a secret).
  final String message;
}

/// Thrown by `AgentService.mintRunToken` when the gate is closed.
class AgentToolsRefused implements Exception {
  const AgentToolsRefused(this.message);
  final String message;
  @override
  String toString() => message;
}
