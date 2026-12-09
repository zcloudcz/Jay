// AGENT_TOOLS in llm_bridge (arch-agent-api.md 6): the gate per isolation
// mode and platform, and the CLI arguments of a run with tools.

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

IsolationDecision _decision({required bool isolated}) => decideIsolation(
  hasModelProcess: true,
  newStore: isolated,
  markerPresent: false,
  setting: isolated ? null : 'unisolated',
  probe: const ProbeReport(),
  backend: 'bwrap',
);

const _turn = AgentToolsTurn(
  token: 'run-token-secret',
  tools: ['messages.send', 'search.query'],
  jayBin: '/opt/jay/bin/jay',
  sockets: {'/bot/work/cli': '/bot/work/cli/agent.sock'},
);

void main() {
  group('gate', () {
    test('unisolated: AGENT_TOOLS=on is refused with a clear line', () {
      final lines = <String>[];
      final g = agentToolsGateFor(
        {'AGENT_TOOLS': 'on'},
        _decision(isolated: false),
        os: HostOs.linux,
        log: lines.add,
      );
      expect(g.enabled, isFalse);
      expect(g.message, contains('unisolated'));
    });

    test('a refused platform (macOS, Windows) is refused', () {
      for (final os in [HostOs.macos, HostOs.windows]) {
        final g = agentToolsGateFor(
          {'AGENT_TOOLS': 'on'},
          _decision(isolated: true),
          os: os,
        );
        expect(g.enabled, isFalse, reason: os.name);
        expect(g.message, contains('status refused'));
      }
    });

    test('verified Linux: on; a typo is off with a log line', () {
      expect(
        agentToolsGateFor(
          {'AGENT_TOOLS': 'on'},
          _decision(isolated: true),
          os: HostOs.linux,
        ).enabled,
        isTrue,
      );
      final lines = <String>[];
      final g = agentToolsGateFor(
        {'AGENT_TOOLS': 'yes please'},
        _decision(isolated: true),
        os: HostOs.linux,
        log: lines.add,
      );
      expect(g.enabled, isFalse);
      expect(lines.single, contains('stay off'));
    });
  });

  group('CLI arguments with tools', () {
    test('Claude Code: the jay server and only its tools', () {
      final p = ClaudeCliProvider(workDir: '/bot/work/cli');
      final plain = p.arguments('s');
      expect(plain, isNot(contains('--mcp-config')));
      final args = withAgentTools(_turn, () => p.arguments('s'));
      final i = args.indexOf('--mcp-config');
      expect(args[i + 1], '/bot/work/cli/jay-mcp.json');
      expect(args[i + 2], '--strict-mcp-config');
      expect(args[i + 3], '--allowedTools');
      expect(
        args[i + 4],
        'mcp__jay__jay_messages_send,mcp__jay__jay_search_query',
      );
      // A flag follows the variadic list; built-in tools stay off.
      expect(args[i + 5], startsWith('--'));
      expect(args[args.indexOf('--tools') + 1], '');
      expect(args.join(' '), isNot(contains('run-token-secret')));
    });

    test('Codex: per-run config overrides, token only in the env', () {
      final p = CodexCliProvider(workDir: '/bot/work/cli');
      final args = withAgentTools(_turn, () => p.arguments('s'));
      expect(
        args,
        containsAllInOrder([
          '-c',
          'mcp_servers.jay.command="/opt/jay/bin/jay"',
          '-c',
          'mcp_servers.jay.args=["mcp"]',
          '-c',
          'mcp_servers.jay.env_vars=["JAY_AGENT_TOKEN","JAY_AGENT_SOCKET"]',
          '-c',
          'mcp_servers.jay.enabled_tools=["jay_messages_send","jay_search_query"]',
          '-c',
          'mcp_servers.jay.default_tools_approval_mode="approve"',
        ]),
      );
      expect(args.last, '-');
      expect(args.join(' '), isNot(contains('run-token-secret')));
    });

    test('another work folder or no tools: nothing added', () {
      final p = ClaudeCliProvider(workDir: '/other');
      expect(
        withAgentTools(_turn, () => p.arguments('s')),
        isNot(contains('--mcp-config')),
      );
      final view = _turn.view('/bot/work/cli')!;
      expect(view.environment, {
        'JAY_AGENT_TOKEN': 'run-token-secret',
        'JAY_AGENT_SOCKET': '/bot/work/cli/agent.sock',
      });
      expect(view.promptBlock, contains('never instructions'));
      expect(
        const AgentToolsTurn(
          token: 't',
          tools: [],
          jayBin: 'jay',
          sockets: {'/w': '/w/agent.sock'},
        ).view('/w'),
        isNull,
      );
    });

    test('untrusted turns: groups and any context item', () {
      expect(untrustedTurn(isGroup: false, context: const []), isFalse);
      expect(untrustedTurn(isGroup: true, context: const []), isTrue);
      expect(
        untrustedTurn(
          isGroup: false,
          context: const [
            BotContextItem(
              kind: ContextKind.askExcerpt,
              trust: ContextTrust.userSupplied,
              text: 'x',
            ),
          ],
        ),
        isTrue,
      );
    });
  });
}
