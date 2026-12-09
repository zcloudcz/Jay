// The `jay` CLI (arch-agent-api.md 5, 8): argument parsing from the method
// table, exit codes, and the AC-G1 script against the fakes with the
// explicit profile AGENT_ALLOW=* (the live compose run is package S31).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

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

void main() {
  group('parseCommand', () {
    Future<CliCommand> p(List<String> a, {String stdin = ''}) =>
        parseCommand(a, readStdin: () async => stdin);

    test('every method of the table has a reachable command', () async {
      for (final m in agentMethods.where((m) => !m.stream)) {
        final words = m.cli.words.where((w) => !w.startsWith('--')).toList();
        // Supply the required params as flags so the schema check passes
        // for the method's own words; only the mapping is checked here.
        try {
          final c = await p(words);
          expect(c.method.name, m.name);
        } on UsageError catch (e) {
          // Missing required params are reported, never another method.
          expect(e.message, isNot(contains('unknown command')), reason: m.name);
        }
      }
      expect((await p(['events', '--follow'])).method.name, 'events.subscribe');
    });

    test('flags, positionals and coercion', () async {
      var c = await p([
        'invite',
        'create',
        '--space',
        spaceS1,
        '--expires',
        '168',
        '--max-uses',
        '25',
        '--allow-bots',
        '--json',
      ]);
      expect(c.method.name, 'spaces.invites.create');
      expect(c.params, {
        'spaceId': spaceS1,
        'expiresInHours': 168,
        'maxUses': 25,
        'allowBots': true,
      });
      expect(c.json, isTrue);
      c = await p(['send', '--to', groupG1, '--thread', 'r1', 'hello', 'all']);
      expect(c.params, {
        'to': groupG1,
        'threadRoot': 'r1',
        'text': 'hello all',
      });
      c = await p(['send', '--to', aliceHandle], stdin: 'from stdin\n');
      expect(c.params['text'], 'from stdin');
      c = await p([
        'channels',
        'create',
        '--space',
        spaceS1,
        '--name',
        'notes',
        '--visibility',
        'open',
        '--bots',
        'CT-BBBB-0002,CT-CCCC-0003',
      ]);
      expect(c.params['bots'], ['CT-BBBB-0002', 'CT-CCCC-0003']);
      c = await p(['search', 'from:me', 'in:#release', 'has:link']);
      expect(c.params, {'query': 'from:me in:#release has:link'});
    });

    test('--file: canvas text and file bytes read by the client', () async {
      final dir = await Directory.systemTemp.createTemp('jay_cli');
      try {
        final f = File('${dir.path}/notes.md')..writeAsStringSync('# Goal');
        var c = await p(['canvas', 'set', groupG1, '--file', f.path]);
        expect(c.params, {'scopeId': groupG1, 'text': '# Goal'});
        c = await p(['send-file', '--to', groupG1, '--file', f.path]);
        expect(c.params['path'], isNull);
        expect(c.params['filename'], 'notes.md');
        expect(
          utf8.decode(base64Decode(c.params['contentBase64'] as String)),
          '# Goal',
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('usage errors', () async {
      for (final a in [
        ['frobnicate'],
        ['spaces', 'get', 'not-a-uuid'],
        ['invite', 'create', '--space', spaceS1, '--max-uses', 'many'],
        ['send', '--to', groupG1, '--no-such-flag', 'x', 'hi'],
        ['spaces', 'list', '--follow'],
      ]) {
        await expectLater(p(a), throwsA(isA<UsageError>()), reason: '$a');
      }
    });
  });

  group('exit codes against the daemon', () {
    late Harness h;
    setUp(() async => h = await Harness.start(config: AgentConfig()));
    tearDown(() => h.close());

    Future<(int, String, String)> jay(
      List<String> args, {
      Map<String, String>? env,
    }) async {
      final out = _Capture();
      final err = _Capture();
      final code = await runJayCli(
        args,
        environment:
            env ??
            {
              'JAY_AGENT_SOCKET': h.socketPath,
              'JAY_AGENT_TOKEN': h.operatorToken,
            },
        out: out.sink,
        err: err.sink,
      );
      return (code, await out.done(), await err.done());
    }

    test('0, 2, 3, 4, 6 and the --state lookup', () async {
      var r = await jay(['identity', '--json']);
      expect(r.$1, JayExit.ok);
      expect((jsonDecode(r.$2) as Map)['isBot'], isTrue);
      // The default AGENT_ALLOW refuses management (AC-G5) -> 3.
      r = await jay(['spaces', 'create', '--name', 'x']);
      expect(r.$1, JayExit.forbidden);
      expect(r.$3, contains('method_not_allowed'));
      r = await jay(['spaces', 'get', '6d0c0000-0000-4000-8000-0000000000ff']);
      expect(r.$1, JayExit.notFound);
      r = await jay(['no', 'such', 'command']);
      expect(r.$1, JayExit.usage);
      r = await jay(
        ['identity'],
        env: {
          'JAY_AGENT_SOCKET': '${h.dir.path}/gone.sock',
          'JAY_AGENT_TOKEN': 'x',
        },
      );
      expect(r.$1, JayExit.offline);
      expect(r.$3, contains('agent is not running'));
      // --state: the socket and the operator token file of that folder.
      r = await jay(['--state', '${h.dir.path}/state', 'identity'], env: {});
      expect(r.$1, JayExit.ok);
      expect(r.$2, contains('handle='));
      r = await jay(['doctor', '--state', '${h.dir.path}/state'], env: {});
      // The harness folder is not 700: doctor must say so.
      expect(r.$1, JayExit.other);
      expect(r.$2, contains('FAIL folder'));
      Process.runSync('chmod', ['700', '${h.dir.path}/state']);
      r = await jay(['doctor', '--state', '${h.dir.path}/state'], env: {});
      expect(r.$1, JayExit.ok, reason: r.$2);
      expect(r.$2, contains('operator token may call'));
    });
  });

  test('AC-G1 (fakes, AGENT_ALLOW=*): space, channel, invite, send, thread, '
      'canvas, search with only the CLI; the joined human sees it', () async {
    final h = await Harness.start();
    try {
      final env = {
        'JAY_AGENT_SOCKET': h.socketPath,
        'JAY_AGENT_TOKEN': h.operatorToken,
      };
      Future<Map> jay(List<String> args) async {
        final out = _Capture();
        final err = _Capture();
        final code = await runJayCli(
          [...args, '--json'],
          environment: env,
          out: out.sink,
          err: err.sink,
        );
        final text = await out.done();
        expect(code, 0, reason: '$args: ${await err.done()}');
        final v = jsonDecode(text);
        return v is Map ? v : {'list': v};
      }

      final space = await jay(['spaces', 'create', '--name', 'Release']);
      final spaceId = space['spaceId'] as String;
      final channel = await jay([
        'channels',
        'create',
        '--space',
        spaceId,
        '--name',
        'notes',
        '--visibility',
        'open',
      ]);
      final groupId = channel['groupId'] as String;
      final invite = await jay([
        'invite',
        'create',
        '--space',
        spaceId,
        '--expires',
        '168',
        '--max-uses',
        '25',
      ]);
      expect(invite['link'], startsWith('https://'));
      // alice joins by the link: the fake server admits her to the space and
      // its open channel (the real join flow is tested in S05/S31).
      final botId = h.bot.deviceId.toLowerCase();
      h.spaces.spaces[spaceId]!.roles[aliceId] = 'member';
      h.api.groups[groupId] = [botId, aliceId];

      final sent = await jay(['send', '--to', groupId, 'Release plan v1']);
      final wire = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect(wire['body'], 'Release plan v1');
      final thread = await jay([
        'threads',
        'start',
        '--channel',
        groupId,
        '--root-message-id',
        sent['messageId'] as String,
        '--title',
        'Plan',
      ]);
      expect(thread['rootId'], sent['messageId']);
      final t = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect((t['thread'] as Map)['event'], 'start');

      final dir = await Directory.systemTemp.createTemp('jay_g1');
      final notes = File('${dir.path}/notes.md')..writeAsStringSync('# Goal');
      final canvas = await jay([
        'canvas',
        'set',
        groupId,
        '--file',
        notes.path,
      ]);
      expect(canvas['result'], isNotNull);
      await dir.delete(recursive: true);
      final read = await jay(['canvas', 'get', groupId]);
      expect(read['text'], '# Goal');

      final hits = await jay(['search', 'Release plan']);
      expect(
        (hits['hits'] as List).map((x) => (x as Map)['messageId']),
        contains(sent['messageId']),
      );
      final channels = await jay(['channels', 'list', '--space', spaceId]);
      expect(
        (channels['list'] as List).map((c) => (c as Map)['groupId']),
        contains(groupId),
      );
    } finally {
      await h.close();
    }
  });
}
