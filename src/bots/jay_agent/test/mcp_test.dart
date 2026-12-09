// `jay mcp` (arch-agent-api.md 6, 8; AC-G2, AC-G14): initialize for each
// revision, tools/list per token, tools/call, list_changed, and the real
// stdio binary against the daemon over its socket.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  group('MCP over the in-process server', () {
    late Harness h;
    setUp(() async => h = await Harness.start());
    tearDown(() => h.close());

    AgentEndpoint ep(String token) =>
        AgentEndpoint(socketPath: h.socketPath, token: token);

    test('AC-G14: initialize answers each supported revision as asked, '
        'anything else with the pinned one', () async {
      for (final (asked, want) in [
        ('2025-06-18', '2025-06-18'),
        ('2025-03-26', '2025-03-26'),
        ('2024-11-05', '2024-11-05'),
        ('2099-01-01', mcpPinnedRevision),
      ]) {
        final c = await McpTestClient.start(
          ep(h.operatorToken),
          revision: asked,
        );
        expect(c.initializeResult['protocolVersion'], want, reason: asked);
        expect(c.initializeResult['capabilities'], {
          'tools': {'listChanged': true},
        });
        expect((c.initializeResult['serverInfo'] as Map)['name'], 'jay');
        expect(await c.request('ping'), isEmpty);
        await c.close();
      }
    });

    test('AC-G2: tools/list is exactly what the token may call now', () async {
      final op = await McpTestClient.start(ep(h.operatorToken));
      final all = await op.toolNames();
      expect(all, [
        for (final m in agentMethods)
          if (m.mcp && !m.stream) m.toolName,
      ]);
      expect(all, isNot(contains('jay_bot_setCommands')));
      expect(all, isNot(contains('jay_events_subscribe')));
      final tools = (await op.request('tools/list'))['tools'] as List;
      final send = tools.cast<Map>().firstWhere(
        (t) => t['name'] == 'jay_messages_send',
      );
      expect((send['inputSchema'] as Map)['type'], 'object');
      expect(send['description'], contains('messages.send'));

      // A run token without `agent`: only the left column of 2.3.
      final run = await McpTestClient.start(ep(h.run(aliceId, groupG1)));
      final left = await run.toolNames();
      expect(left, [
        for (final m in agentMethods)
          if (m.mcp && !m.stream && m.baseRun && !m.needsAgent) m.toolName,
      ]);
      expect(left, contains('jay_messages_send'));
      expect(left, isNot(contains('jay_spaces_create')));
      expect(left, isNot(contains('jay_ask_send')));
      await op.close();
      await run.close();
    });

    test('AC-G2: the default AGENT_ALLOW lists no management tool', () async {
      final h2 = await Harness.start(config: AgentConfig());
      try {
        final c = await McpTestClient.start(
          AgentEndpoint(socketPath: h2.socketPath, token: h2.operatorToken),
        );
        final names = await c.toolNames();
        for (final m in agentMethods.where(
          (m) => m.cls == MethodClass.manage,
        )) {
          expect(names, isNot(contains(m.toolName)), reason: m.name);
        }
        expect(names, contains('jay_messages_send'));
        await c.close();
      } finally {
        await h2.close();
      }
    });

    test('AC-G2: a tool call has the effect of the CLI command', () async {
      final c = await McpTestClient.start(ep(h.operatorToken));
      final r = await c.callTool('jay_messages_send', {
        'to': groupG1,
        'text': 'via mcp',
      });
      expect(r['isError'], isFalse);
      final sent =
          jsonDecode(((r['content'] as List).single as Map)['text'] as String)
              as Map;
      expect(sent['messageId'], isA<String>());
      expect(
        (await h.lastPayload('SendReliableGroupFanout', h.alice))['body'],
        'via mcp',
      );

      // The same through the CLI.
      final out = _Capture();
      final code = await runJayCli(
        ['send', '--to', groupG1, 'via cli', '--json'],
        environment: {
          'JAY_AGENT_SOCKET': h.socketPath,
          'JAY_AGENT_TOKEN': h.operatorToken,
        },
        out: out.sink,
        err: _Capture().sink,
      );
      expect(code, 0);
      expect((jsonDecode(await out.done()) as Map)['messageId'], isA<String>());
      expect(
        (await h.lastPayload('SendReliableGroupFanout', h.alice))['body'],
        'via cli',
      );
      await c.close();
    });

    test('a refusal is a tool error with the code; an unknown tool is a '
        'protocol error', () async {
      final c = await McpTestClient.start(ep(h.run(aliceId, groupG1)));
      final r = await c.callTool('jay_spaces_create', {'name': 'x'});
      expect(r['isError'], isTrue);
      final e =
          jsonDecode(((r['content'] as List).single as Map)['text'] as String)
              as Map;
      expect(e['code'], AgentErrorCode.forbidden);
      expect(e['error'], 'out_of_scope');
      final unknown = await c.raw('tools/call', {'name': 'jay_nope'});
      expect((unknown['error'] as Map)['code'], -32602);
      final missing = await c.raw('resources/list');
      expect((missing['error'] as Map)['code'], -32601);
      c.sendLine('not json');
      await c.close();
    });

    test(
      'list_changed when the scope drops agent and when the token dies',
      () async {
        final t = h.run(aliceId, groupG1, agent: true, runId: 'runmcpchg001');
        final c = await McpTestClient.start(
          ep(t),
          refresh: const Duration(milliseconds: 50),
        );
        final before = await c.toolNames();
        expect(before, contains('jay_spaces_create'));
        // The initiator loses `agent` (a new delegation list): the scope
        // drops to the left column.
        final changed = c.notified.first;
        await h.service.tokens.reauthorize(
          (_) async => RunAuthorization.dropAgent,
        );
        expect(
          await changed.timeout(const Duration(seconds: 10)),
          'notifications/tools/list_changed',
        );
        final after = await c.toolNames();
        expect(after, isNot(contains('jay_spaces_create')));
        expect(after, contains('jay_messages_send'));
        // The run ends: nothing is listed any more.
        final gone = c.notified.first;
        h.service.tokens.revokeRun('runmcpchg001');
        await gone.timeout(const Duration(seconds: 10));
        expect(await c.toolNames(), isEmpty);
        await c.close();
      },
    );
  });

  group('the real `jay` binary over stdio', () {
    late Harness h;
    late String jay;
    late Directory bin;

    setUpAll(() async {
      bin = await Directory.systemTemp.createTemp('jay_bin');
      jay = await compileJay(bin.path);
    });
    tearDownAll(() => bin.delete(recursive: true));
    setUp(() async => h = await Harness.start());
    tearDown(() => h.close());

    test(
      'AC-G14/AC-G2: initialize, tools/list, tools/call over stdio',
      () async {
        final p = await Process.start(
          jay,
          ['mcp'],
          environment: {
            'JAY_AGENT_SOCKET': h.socketPath,
            'JAY_AGENT_TOKEN': h.run(aliceId, groupG1),
          },
          includeParentEnvironment: false,
        );
        final lines = p.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .asBroadcastStream();
        unawaited(p.stderr.drain<void>());
        Future<Map> ask(int id, String method, [Object? params]) async {
          final next = lines.firstWhere(
            (l) => (jsonDecode(l) as Map)['id'] == id,
          );
          p.stdin.writeln(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'method': method,
              'params': ?params,
            }),
          );
          return jsonDecode(await next.timeout(const Duration(seconds: 30)))
              as Map;
        }

        final init = await ask(1, 'initialize', {
          'protocolVersion': '2025-06-18',
          'capabilities': {},
          'clientInfo': {'name': 'test', 'version': '1'},
        });
        expect((init['result'] as Map)['protocolVersion'], '2025-06-18');
        p.stdin.writeln(
          jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
        );
        final list = await ask(2, 'tools/list');
        final names = [
          for (final t in (list['result'] as Map)['tools'] as List)
            (t as Map)['name'],
        ];
        expect(names, contains('jay_messages_send'));
        expect(names, isNot(contains('jay_spaces_create')));
        final call = await ask(3, 'tools/call', {
          'name': 'jay_messages_send',
          'arguments': {'to': groupG1, 'text': 'from the binary'},
        });
        expect((call['result'] as Map)['isError'], isFalse);
        expect(
          (await h.lastPayload('SendReliableGroupFanout', h.alice))['body'],
          'from the binary',
        );
        await p.stdin.close();
        expect(await p.exitCode.timeout(const Duration(seconds: 20)), 0);
      },
    );

    test('CLI exit codes of the binary', () async {
      Future<int> run(List<String> args, {Map<String, String>? env}) async {
        final r = await Process.run(
          jay,
          args,
          environment:
              env ??
              {
                'JAY_AGENT_SOCKET': h.socketPath,
                'JAY_AGENT_TOKEN': h.operatorToken,
              },
          includeParentEnvironment: false,
        );
        return r.exitCode;
      }

      expect(await run(['identity', '--json']), JayExit.ok);
      expect(await run(['nonsense', 'words']), JayExit.usage);
      expect(await run(['spaces', 'get', 'not-a-uuid']), JayExit.usage);
      expect(
        await run(['spaces', 'get', '6d0c0000-0000-4000-8000-0000000000ff']),
        JayExit.notFound,
      );
      expect(
        await run(
          ['identity'],
          env: {'JAY_AGENT_SOCKET': h.socketPath, 'JAY_AGENT_TOKEN': 'bad'},
        ),
        JayExit.forbidden,
      );
      expect(
        await run(
          ['identity'],
          env: {
            'JAY_AGENT_SOCKET': '${h.dir.path}/none.sock',
            'JAY_AGENT_TOKEN': 'x',
          },
        ),
        JayExit.offline,
      );
    });
  });
}

/// Compiles bin/jay.dart once into [dir]; returns the executable.
Future<String> compileJay(String dir) async {
  // `dart build cli`, not `dart compile exe`: sqlite3 has build hooks.
  final r = await Process.run(Platform.resolvedExecutable, [
    'build',
    'cli',
    '-t',
    'bin/jay.dart',
    '-o',
    dir,
  ]);
  if (r.exitCode != 0) throw StateError('build failed: ${r.stderr}');
  return '$dir/bundle/bin/jay';
}

class _Capture {
  _Capture() {
    _listened = _c.stream.forEach(_b.add);
  }
  final _c = StreamController<List<int>>();
  final _b = BytesBuilder();
  late final Future<void> _listened;
  late final IOSink sink = IOSink(_c);

  Future<String> done() async {
    await sink.close();
    await _listened;
    return utf8.decode(_b.toBytes());
  }
}
