// The AGENT_TOOLS gate (arch-agent-api.md 2, arch-key-isolation.md K8):
// tools and run tokens only where isolation is verified for the platform
// and the bridge; refused in mode unisolated and on refused platforms.

import 'package:calltype_bot/calltype_bot.dart';
import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

IsolationDecision _verified() => decideIsolation(
  hasModelProcess: true,
  newStore: true,
  markerPresent: false,
  probe: const ProbeReport(),
  backend: 'bwrap',
);

IsolationDecision _unisolated() => decideIsolation(
  hasModelProcess: true,
  newStore: false,
  markerPresent: false,
  setting: 'unisolated',
  probe: const ProbeReport(),
);

IsolationDecision _notApplicable() => decideIsolation(
  hasModelProcess: false,
  newStore: true,
  markerPresent: false,
);

void main() {
  test('verified Linux llm_bridge and hermes_bridge: tools on', () {
    for (final b in [AgentBridge.llm, AgentBridge.hermes]) {
      final g = AgentToolsGate.decide(
        setting: 'on',
        decision: _verified(),
        bridge: b,
        os: 'linux',
      );
      expect(g.enabled, isTrue, reason: b.name);
    }
  });

  test('mode unisolated: refused with a clear message, on every OS', () {
    for (final os in ['linux', 'macos', 'windows']) {
      final g = AgentToolsGate.decide(
        setting: 'on',
        decision: _unisolated(),
        bridge: AgentBridge.llm,
        os: os,
      );
      expect(g.enabled, isFalse);
      expect(g.requested, isTrue);
      expect(g.message, contains('unisolated'));
    }
  });

  test('a refused platform never gets tools, even with a passing probe', () {
    for (final (os, b) in [
      ('macos', AgentBridge.llm),
      ('windows', AgentBridge.llm),
      ('macos', AgentBridge.hermes),
      ('windows', AgentBridge.hermes),
      ('linux', AgentBridge.a2a),
    ]) {
      final g = AgentToolsGate.decide(
        setting: 'on',
        decision: _verified(),
        bridge: b,
        os: os,
      );
      expect(g.enabled, isFalse, reason: '$os ${b.name}');
      expect(g.message, contains('refused'));
      expect(agentToolsPlatformStatus(os, b), 'refused');
    }
    expect(agentToolsPlatformStatus('linux', AgentBridge.llm), 'verified');
  });

  test('no local model (not_applicable) and the setting off', () {
    expect(
      AgentToolsGate.decide(
        setting: 'on',
        decision: _notApplicable(),
        bridge: AgentBridge.llm,
        os: 'linux',
      ).enabled,
      isFalse,
    );
    final off = AgentToolsGate.decide(
      setting: null,
      decision: _verified(),
      bridge: AgentBridge.llm,
      os: 'linux',
    );
    expect([off.requested, off.enabled], [false, false]);
    expect(() => parseAgentToolsSetting('maybe'), throwsFormatException);
  });

  test('a closed gate mints no run token', () async {
    final h = await Harness.start();
    try {
      final closed = AgentService(
        backend: h.backend,
        exposure: AgentToolsGate.decide(
          setting: 'on',
          decision: _unisolated(),
          bridge: AgentBridge.llm,
          os: 'linux',
        ),
      );
      expect(
        () => closed.mintRunToken(
          RunScope(
            runId: 'r1',
            initiatorId: aliceId,
            conversationKey: groupG1,
            agent: true,
          ),
        ),
        throwsA(isA<AgentToolsRefused>()),
      );
      await closed.close();
      final daemonOnly = AgentService(
        backend: h.backend,
        exposure: const AgentToolsGate.off(),
      );
      expect(
        () => daemonOnly.mintRunToken(
          RunScope(
            runId: 'r2',
            initiatorId: aliceId,
            conversationKey: groupG1,
            agent: false,
          ),
        ),
        throwsA(isA<AgentToolsRefused>()),
      );
      await daemonOnly.close();
    } finally {
      await h.close();
    }
  });
}
