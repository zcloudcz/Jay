// `jay init` and `jay run` (arch-agent-api.md 2, 5): the state folder
// layout, the bot registration, the operator socket and token, and that
// the daemon mints no run token (there is no model under it).

import 'dart:convert';
import 'dart:io';

import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jay_daemon');
    api = await FakeApi.start();
    hub = FakeHub();
  });
  tearDown(() async {
    await api.close();
    await dir.delete(recursive: true);
  });

  test(
    'init registers a bot and writes the layout; run serves the socket',
    () async {
      final state = '${dir.path}/state';
      final r = await jayInit(
        apiUrl: api.url,
        displayName: 'Builder',
        stateDir: state,
        transportFactory: (_, _) => hub,
      );
      expect(r.handle, startsWith('CT-'));
      expect(FileStat.statSync(state).modeString(), 'rwx------');
      expect(FileStat.statSync('$state/bot.key').modeString(), 'rw-------');
      expect(
        (jsonDecode(File('$state/agent.json').readAsStringSync()) as Map),
        {'apiUrl': api.url, 'displayName': 'Builder'},
      );
      final daemon = await AgentDaemon.start(
        stateDir: state,
        env: const {'AGENT_HISTORY': 'off'},
        transportFactory: (_, _) => hub,
      );
      try {
        expect(daemon.bot.handle, r.handle);
        expect(
          FileStat.statSync('$state/agent.sock').modeString(),
          'rw-------',
        );
        expect(
          FileStat.statSync('$state/agent.token').modeString(),
          'rw-------',
        );
        final client = AgentClient(
          AgentEndpoint.resolve(stateDir: state, env: const {}),
        );
        final id = await client.call('identity.get') as Map;
        expect(id['handle'], r.handle);
        expect(id['isBot'], isTrue);
        await client.close();
        expect(daemon.service.exposure.enabled, isFalse);
        expect(
          () => daemon.service.mintRunToken(
            RunScope(
              runId: 'r',
              initiatorId: aliceId,
              conversationKey: groupG1,
              agent: true,
            ),
          ),
          throwsA(isA<AgentToolsRefused>()),
        );
      } finally {
        await daemon.close();
      }
      expect(File('$state/agent.sock').existsSync(), isFalse);
    },
  );

  test('run without init says how to start', () async {
    await expectLater(
      AgentDaemon.start(stateDir: '${dir.path}/none', env: const {}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('jay init'),
        ),
      ),
    );
  });
}
