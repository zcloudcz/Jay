// Live proof of AC-G1 (arch-agent-api.md 9) on the integrated branch
// (package S31): with only the `jay` CLI, an operator token, a running
// daemon and the explicit profile AGENT_ALLOW=*, agent A creates a space, a
// channel and an invite link; a SECOND Jay identity joins by that link
// through the real server and hub; A sends a message, starts a thread on
// it, replies in it, sets the channel canvas and finds its own message by
// search; the second identity sees the space and channel names, the
// message, the thread start, the thread reply and the canvas.
//
// The second identity is a HUMAN client (human_client.dart): a non-bot
// device with the app's calltype_core composition (SpaceService,
// CanvasReader, pairwise sessions, hub) and no Flutter. The Flutter side of
// the same story runs in calltype/test/features/spaces/
// integrated_story_test.dart.
//
// Skipped without JAY_E2E_API. LOCAL docker compose (or a local
// `dotnet run`) ONLY, never beta or production. The whole run makes at most
// 5 auth calls (two registrations, one token per started runtime), under
// the production limit of 10 per minute, so it needs no raised limit.
@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'human_client.dart';

/// Captures one CLI invocation's stdout or stderr.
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

/// `jay --state <dir> <args> --json` through the CLI entry point, against
/// the daemon's real socket and operator token.
Future<Object?> jay(String state, List<String> args) async {
  final out = _Capture();
  final err = _Capture();
  final code = await runJayCli(
    ['--state', state, ...args, '--json'],
    environment: const {},
    out: out.sink,
    err: err.sink,
  );
  final text = await out.done();
  final error = await err.done();
  if (code != 0) {
    throw StateError('jay ${args.join(' ')} exited $code: $error');
  }
  return jsonDecode(text);
}

void main() {
  // Fail before registering any identity when the target is not local.
  final baseUrl = checkedLocalApi(Platform.environment['JAY_E2E_API']);
  // The agent runtime and the human client each open their own database.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'AC-G1 live: agent A creates space, channel, invite, message, thread, '
    'canvas and searches; a human client joins by the link and sees it',
    skip: baseUrl == null ? 'set JAY_E2E_API to a LOCAL API' : null,
    () async {
      final temp = await Directory.systemTemp.createTemp('jay_g1_live');
      final stateA = '${temp.path}/a';
      AgentDaemon? daemon;
      HumanClient? human;
      try {
        // `jay init` (one registration) and `jay run` with the explicit
        // profile of AC-G1.
        final out = _Capture();
        final err = _Capture();
        final code = await runJayCli(
          ['--state', stateA, 'init', '--api', baseUrl!, '--name', 'Builder'],
          environment: const {},
          out: out.sink,
          err: err.sink,
        );
        expect(code, 0, reason: await err.done());
        expect((await out.done()).trim(), matches(r'^CT-[A-Z0-9-]+$'));
        daemon = await AgentDaemon.start(
          stateDir: stateA,
          env: const {'AGENT_ALLOW': '*'},
        );
        final agentId = daemon.bot.deviceId.toLowerCase();

        final space =
            await jay(stateA, ['spaces', 'create', '--name', 'Release']) as Map;
        final spaceId = space['spaceId'] as String;
        final channel =
            await jay(stateA, [
                  'channels',
                  'create',
                  '--space',
                  spaceId,
                  '--name',
                  'notes',
                  '--visibility',
                  'open',
                ])
                as Map;
        final groupId = channel['groupId'] as String;
        final invite =
            await jay(stateA, [
                  'invite',
                  'create',
                  '--space',
                  spaceId,
                  '--expires',
                  '24',
                  '--max-uses',
                  '2',
                ])
                as Map;
        final link = invite['link'] as String;
        expect(link, contains('#'), reason: 'the secret is in the fragment');

        // The human joins by the link while the agent does nothing: real
        // space and channel names at once (AC-A2 through the real server).
        human = await HumanClient.register(baseUrl);
        await human.connect();
        final joined = await human.spaces.joinByLink(link);
        expect(joined.spaceId, spaceId);
        expect({for (final c in joined.channels) c.name}, {'general', 'notes'});

        final sent =
            await jay(stateA, ['send', '--to', groupId, 'Release plan v1'])
                as Map;
        final rootId = sent['messageId'] as String;
        expect(sent['queued'], isFalse);
        final thread =
            await jay(stateA, [
                  'threads',
                  'start',
                  '--channel',
                  groupId,
                  '--root-message-id',
                  rootId,
                  '--title',
                  'Plan',
                ])
                as Map;
        expect(thread['rootId'], rootId);
        await jay(stateA, [
          'send',
          '--to',
          groupId,
          '--thread',
          rootId,
          'Android on Monday',
        ]);
        final notes = File('${temp.path}/notes.md')
          ..writeAsStringSync('# Goal\nShip 1.1');
        await jay(stateA, ['canvas', 'set', groupId, '--file', notes.path]);
        expect(
          (await jay(stateA, ['canvas', 'get', groupId]) as Map)['text'],
          '# Goal\nShip 1.1',
        );

        // A finds its own message by search.
        final hits = await jay(stateA, ['search', 'Release plan']) as Map;
        expect([
          for (final h in hits['hits'] as List) (h as Map)['messageId'],
        ], contains(rootId));

        // The human got the root, the thread start event and the reply in
        // the thread, all as group messages of #notes from the agent.
        final h = human;
        await eventually(what: 'three group payloads on the human', () async {
          final mine = [
            for (final p in h.payloads)
              if (p['groupId'] == groupId) p,
          ];
          return mine.length >= 3 ? mine : null;
        });
        final inNotes = [
          for (final p in h.payloads)
            if (p['groupId'] == groupId) p,
        ];
        final root = inNotes.firstWhere((p) => p['id'] == rootId);
        expect(root['body'], 'Release plan v1');
        final start = inNotes.firstWhere(
          (p) => (p['thread'] as Map?)?['event'] == 'start',
        );
        expect((start['thread'] as Map)['root'], rootId);
        final reply = inNotes.firstWhere(
          (p) => p['body'] == 'Android on Monday',
        );
        expect((reply['thread'] as Map)['root'], rootId);

        // The canvas through the shared read layer, verified against the
        // agent's signing key and the space key from the link.
        final dto = await h.spaceApi.getSpace(spaceId);
        final read = await h.canvases.read(
          spaceId: spaceId,
          scopeId: groupId,
          settings: dto.settings,
        );
        expect(read.canvas?.text, '# Goal\nShip 1.1');
        expect(read.canvas?.authorDeviceId.toLowerCase(), agentId);
      } finally {
        await human?.close();
        await daemon?.close();
        await temp.delete(recursive: true);
      }
    },
  );
}
