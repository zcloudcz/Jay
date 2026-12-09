// a2a_bridge and the agent API (arch-agent-api.md 2): AGENT_TOOLS is
// refused (a remote agent has no local model to give tools to); the
// operator socket (AGENT_SOCKET=on) serves the host's `jay` CLI.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:calltype_bot/calltype_bot.dart';
import 'package:jay_agent/jay_agent.dart' show runJayCli;
import 'package:test/test.dart';

import '../../jay_agent/test/support.dart' show Harness;

void main() {
  late Harness h;
  setUp(() async => h = await Harness.start());
  tearDown(() => h.close());

  IsolationDecision na() => decideIsolation(
    hasModelProcess: false,
    newStore: false,
    markerPresent: false,
  );

  test(
    'AGENT_TOOLS=on is refused with a clear line; no socket by default',
    () async {
      final lines = <String>[];
      final s = await startA2aAgentSocket(
        env: {'AGENT_TOOLS': 'on'},
        decision: na(),
        bot: h.bot,
        apiUrl: h.api.url,
        stateDir: '${h.dir.path}/a2a',
        log: lines.add,
      );
      expect(s, isNull);
      expect(lines.single, contains('AGENT_TOOLS refused'));
      expect(lines.single, contains('remote'));
    },
  );

  test('AGENT_SOCKET=on: the jay CLI acts for this identity', () async {
    final state = '${h.dir.path}/a2a';
    await Directory(state).create();
    final s = await startA2aAgentSocket(
      env: {'AGENT_SOCKET': 'on'},
      decision: na(),
      bot: h.bot,
      apiUrl: h.api.url,
      stateDir: state,
    );
    expect(s, isNotNull);
    expect(FileStat.statSync('$state/agent.sock').modeString(), 'rw-------');
    final c = StreamController<List<int>>();
    final b = BytesBuilder();
    final done = c.stream.forEach(b.add);
    final out = IOSink(c);
    final code = await runJayCli(
      ['--state', state, 'identity', '--json'],
      environment: const {},
      out: out,
      err: IOSink(StreamController<List<int>>()..stream.drain<void>()),
    );
    await out.close();
    await done;
    expect(code, 0);
    expect(
      (jsonDecode(utf8.decode(b.toBytes())) as Map)['handle'],
      h.bot.handle,
    );
    // No run token can exist here.
    expect(s!.service.exposure.enabled, isFalse);
    await s.close();
  });
}
