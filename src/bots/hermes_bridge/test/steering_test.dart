import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:hermes_bridge/hermes_bridge.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';

Future<void> untilAsync(Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition never held');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A fake of the Hermes run routes: the run id of the turn streaming per
/// key, the steered lines and the stops it saw.
class FakeRunApi implements HermesRunApi {
  FakeRunApi({this.stopRoute = true, this.steerAccepted = true});

  final bool stopRoute;
  final bool steerAccepted;
  final runIds = <String, String>{};
  final steered = <(String, String)>[];
  final stops = <String>[];
  final choices = <String, ({String? model, String? effort})>{};
  void Function(String runId)? onStop;

  @override
  String? runIdOf(String conversationKey) => runIds[conversationKey];

  @override
  void chooseNext(String conversationKey, {String? model, String? effort}) =>
      choices[conversationKey] = (model: model, effort: effort);

  @override
  Future<bool> steer(String runId, String text) async {
    steered.add((runId, text));
    return steerAccepted;
  }

  @override
  Future<bool> stop(String runId) async {
    stops.add(runId);
    if (!stopRoute) return false;
    onStop?.call(runId);
    return true;
  }
}

/// HERMES_STEER, the cancel path and `detached` through the real runtime
/// (arch-steering-model.md 3.3, 3.4, 6), real crypto and a fake hub.
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice; // owner
  late CallTypeBot bot;
  late List<String> prompts;
  late List<String> logs;
  late Map<String, Completer<void>> gates;
  late FakeRunApi runs;

  /// A prompt whose last line contains "long" waits for its gate (or a stop); every turn
  /// answers with its prompt's last line.
  Stream<HermesEvent> stream(String text, {required String conversationId}) {
    final out = StreamController<HermesEvent>();
    () async {
      prompts.add(text);
      final runId = 'run_${prompts.length}';
      runs.runIds[conversationId] = runId;
      if (text.split('\n').last.contains('long')) {
        final gate = gates[runId] = Completer<void>();
        out.add(const HermesToolEvent(phase: 'started', toolName: 'terminal'));
        await gate.future;
      }
      if (runs.stops.contains(runId)) {
        // Hermes ends a stopped run's stream without an answer.
        runs.runIds.remove(conversationId);
        await out.close();
        return;
      }
      out.add(HermesCompleted('answer to ${text.split('\n').last}'));
      runs.runIds.remove(conversationId);
      await out.close();
    }();
    return out.stream;
  }

  setUp(() async {
    prompts = [];
    logs = [];
    gates = {};
    runs = FakeRunApi();
    dir = await Directory.systemTemp.createTemp('hermes_bridge_steering');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.handles['CT-AAAA-0001'] = alice.id;
    api.keyBundles[alice.id] = await alice.keyBundle();
    api.capabilities[alice.id] = ['runs1'];
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      preKeyCheckInterval: Duration.zero,
    );
  });

  tearDown(() async {
    for (final g in gates.values) {
      if (!g.isCompleted) g.complete();
    }
    await bot.close();
    await alice.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<HermesBridge> start(HermesSteer steer) => runBridge(
    bot,
    ackReactions: false,
    allowedHandles: {'CT-AAAA-0001'},
    stream: stream,
    progress: const ProgressSettings(after: Duration(milliseconds: 1)),
    reactions: ReactionMode.off,
    runs: runs,
    steer: steer,
    runTimings: const RunTimings(
      killTimeout: Duration(milliseconds: 300),
      detachAfter: Duration(milliseconds: 300),
      coalesce: Duration.zero,
    ),
    log: logs.add,
  );

  Future<void> deliver(String body, {Map<String, dynamic>? extra}) async {
    hub.deliver(
      await alice.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        extra: extra ?? const {},
      ),
    );
  }

  /// Texts the bot sent to alice, decrypted in order.
  var read = 0;
  final texts = <String>[];
  final edits = <Map<String, dynamic>>[];
  Future<List<String>> inbox() async {
    // Every send to alice in order (run states too): the ratchet needs all.
    final calls = hub.invocations;
    for (; read < calls.length; read++) {
      final c = calls[read];
      String? body;
      if (c.method == 'SendReliableMessage' && c.args[0] == alice.id) {
        body = c.args[2] as String;
      } else if (c.args.length > 3 && c.args[3] is Map) {
        body = (c.args[3] as Map)[alice.id] as String?;
      }
      if (body == null) continue;
      final p = await alice.readPayload(bot.deviceId, body);
      if (p['type'] == 'text' && p['body'] is String) {
        texts.add(p['body'] as String);
      }
      if (p['type'] == 'edit') edits.add(p);
    }
    return texts;
  }

  setUp(() {
    read = 0;
    texts.clear();
    edits.clear();
  });

  test('parse HERMES_STEER, models and efforts; run options and menu', () {
    expect(parseHermesSteer(null), HermesSteer.queue);
    expect(parseHermesSteer(' Native '), HermesSteer.native);
    expect(() => parseHermesSteer('steer'), throwsFormatException);
    expect(steerSupportOfHermes(HermesSteer.interrupt), SteerSupport.restart);
    final models = parseHermesModels('gpt-5:mini:Mini;opus:Opus (thorough)');
    expect([for (final m in models) m.id], ['gpt-5:mini', 'opus']);
    expect(() => parseHermesModels('a b:X'), throwsFormatException);
    expect(() => parseHermesModels('x:A;x:B'), throwsFormatException);
    expect(parseHermesEfforts('low, high,low'), ['low', 'high']);
    expect(() => parseHermesEfforts('LOW'), throwsFormatException);
    final options = hermesRunOptions(
      steer: HermesSteer.native,
      models: models,
      efforts: const ['low'],
    );
    expect(options.steer, SteerSupport.native);
    expect(options.stop, isTrue);
    expect(options.defaultModel, 'gpt-5:mini');
    expect(hermesRunOptions(steer: HermesSteer.queue).models, isEmpty);
    expect(
      withStopCommand(const [
        BotCommand(command: 'deploy', description: 'Deploy'),
      ]).map((c) => c.command),
      ['deploy', 'stop'],
    );
    const own = [BotCommand(command: 'stop', description: 'Hermes stop')];
    expect(definesStop(own), isTrue);
    expect(withStopCommand(own), own);
  });

  test(
    'queue (default): a message during a turn waits and runs next',
    () async {
      await start(HermesSteer.queue);
      await deliver('long task');
      await until(() => gates.isNotEmpty);
      await deliver('second');
      await until(() => bot.runs.queued(alice.id) == 1);
      expect(prompts, hasLength(1), reason: 'no second Hermes turn yet');
      gates.values.single.complete();
      await until(() => prompts.length == 2);
      expect(prompts.last, endsWith('second'));
      await until(
        () => logs.where((l) => l.contains('ended: done')).length == 2,
      );
      expect(runs.steered, isEmpty);
    },
  );

  test(
    'native: the follow-up goes to /v1/runs/{id}/steer, no second turn',
    () async {
      await start(HermesSteer.native);
      await deliver('long task');
      await until(() => gates.isNotEmpty);
      await deliver('also update the changelog');
      await until(() => runs.steered.isNotEmpty);
      expect(runs.steered.single, (
        'run_1',
        '[from CT-AAAA-0001]: also update the changelog',
      ));
      expect(bot.runs.queued(alice.id), 0);
      gates.values.single.complete();
      await until(() => logs.any((l) => l.contains('ended: done')));
      expect(prompts, hasLength(1));
    },
  );

  test('native in a group: a steered follow-up with a nickname mention reaches '
      'Hermes with the public name and handle', () async {
    const groupId = '00000000-0000-4000-8000-0000000000c0';
    // A real member: the bot's group answers are encrypted to him too.
    final bob = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    addTearDown(bob.close);
    final bobId = bob.id;
    api.keyBundles[bobId] = await bob.keyBundle();
    api.groups[groupId] = [alice.id, bobId, bot.deviceId];
    api.memberFields[alice.id] = {
      'role': 'admin',
      'userHandle': 'CT-AAAA-0001',
    };
    api.memberFields[bobId] = {
      'userHandle': 'CT-BBBB-0001',
      'displayName': 'Robert',
    };
    api.memberFields[bot.deviceId] = {
      'isBot': true,
      'userHandle': bot.handle,
      'displayName': 'Hermes',
    };
    Future<void> toGroup(String body, Map<String, dynamic> extra) async =>
        hub.deliver(
          await alice.messageTo(
            bot.deviceId,
            api.botBundle,
            body,
            groupId: groupId,
            extra: extra,
          ),
        );
    await start(HermesSteer.native);
    await toGroup('${'@'}${bot.handle} long task', const {});
    await until(() => gates.isNotEmpty);
    // Alice calls the bot "Robot" and Bob "Bobik" on her device only.
    await toGroup('@Robot ask @Bobik first', {
      'mentions': [bot.deviceId.toLowerCase(), bobId],
      'mentionTokens': [
        {'id': bot.deviceId.toLowerCase(), 'token': 'Robot'},
        {'id': bobId, 'token': 'Bobik'},
      ],
    });
    await until(() => runs.steered.isNotEmpty);
    expect(runs.steered.single, (
      'run_1',
      '[from CT-AAAA-0001]: @"Hermes" (${bot.handle}) ask '
          '@"Robert" (CT-BBBB-0001) first',
    ));
    gates.values.single.complete();
    await until(() => logs.any((l) => l.contains('ended: done')));
    expect(prompts, hasLength(1));
  });

  test(
    'native refused by Hermes (409): the message is queued instead',
    () async {
      runs = FakeRunApi(steerAccepted: false);
      await start(HermesSteer.native);
      await deliver('long task');
      await until(() => gates.isNotEmpty);
      await deliver('later');
      await until(() => bot.runs.queued(alice.id) == 1);
      gates.values.single.complete();
      await until(() => prompts.length == 2);
    },
  );

  test('/stop with the stop route: Hermes stops, the run ends stopped, no '
      'answer is posted', () async {
    runs.onStop = (id) => gates[id]?.complete();
    await start(HermesSteer.queue);
    await deliver('long task');
    await until(() => gates.isNotEmpty);
    await untilAsync(() async => (await inbox()).isNotEmpty); // progress + Stop
    await deliver('/stop');
    await until(() => logs.any((l) => l.contains('ended: stopped')));
    expect(runs.stops, ['run_1']);
    final all = await inbox();
    expect(all.where((t) => t.startsWith('answer to')), isEmpty);
    expect(all, contains(RunTexts.stopped));
    expect(prompts, hasLength(1), reason: '/stop is no Hermes turn');
    // The progress message became "(stopped)" without its Stop button.
    expect(edits.last['body'], RunTexts.stoppedMark);
    expect(edits.last['actions'], isEmpty);
  });

  test('/stop without a stop route (older Hermes): stops listening, the run '
      'is detached and late output is dropped', () async {
    runs = FakeRunApi(stopRoute: false);
    await start(HermesSteer.queue);
    await deliver('long task');
    await until(() => gates.isNotEmpty);
    await deliver('/stop');
    await until(() => logs.any((l) => l.contains('ended: detached')));
    // Hermes finishes in the background: nothing reaches the chat.
    gates.values.single.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect((await inbox()).where((t) => t.startsWith('answer to')), isEmpty);
  });

  test('interrupt: the initiator\'s follow-up restarts the turn with both '
      'messages', () async {
    runs.onStop = (id) => gates[id]?.complete();
    await start(HermesSteer.interrupt);
    await deliver('long task');
    await until(() => gates.isNotEmpty);
    await deliver('make it short');
    await until(() => prompts.length == 2);
    expect(prompts.last, contains('long task\nmake it short'));
    await untilAsync(
      () async => (await inbox()).any((t) => t.startsWith('answer')),
    );
  });

  group('HermesClient run routes (fake HTTP)', () {
    late HttpServer server;
    late List<(String, Map<String, dynamic>)> requests;

    setUp(() async {
      requests = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        final json = body.isEmpty
            ? <String, dynamic>{}
            : (jsonDecode(body) as Map).cast<String, dynamic>();
        requests.add((req.uri.path, json));
        final res = req.response;
        switch (req.uri.path) {
          case final p when p.endsWith('/chat/stream'):
            res.headers.contentType = ContentType('text', 'event-stream');
            res.write(
              'event: run.started\n'
              'data: {"run_id":"run_abc","session_id":"s"}\n\n',
            );
            res.write(
              'event: assistant.completed\n'
              'data: {"run_id":"run_abc","content":"hi"}\n\n',
            );
            res.write('event: done\ndata: {}\n\n');
          case '/v1/runs/run_abc/steer':
            res.write(jsonEncode({'accepted': true}));
          case '/v1/runs/run_abc/stop':
            res.write(jsonEncode({'status': 'stopping'}));
          default:
            res.statusCode = 404;
        }
        await res.close();
      });
    });

    tearDown(() => server.close(force: true));

    test('one-off model and effort in the chat body, run id from the '
        'stream, steer and stop routes', () async {
      final client = HermesClient(
        baseUrl: 'http://127.0.0.1:${server.port}',
        apiKey: 'k',
      );
      client.chooseNext('conv', model: 'opus', effort: 'high');
      String? seenRunId;
      await for (final e in client.chat('hello', conversationId: 'conv')) {
        seenRunId ??= client.runIdOf('conv');
        expect(e, isA<HermesCompleted>());
      }
      expect(seenRunId, 'run_abc');
      expect(client.runIdOf('conv'), isNull, reason: 'cleared at the end');
      final chat = requests.first.$2;
      expect(chat['model'], 'opus');
      expect(chat['model_options'], {
        'reasoning': {'effort': 'high'},
      });
      // The choice is for one turn only.
      await client.chat('again', conversationId: 'conv').drain<void>();
      expect(requests[1].$2.containsKey('model'), isFalse);
      expect(await client.steer('run_abc', 'more'), isTrue);
      expect(requests[2].$1, '/v1/runs/run_abc/steer');
      expect(requests[2].$2, {'input': 'more'});
      expect(await client.stop('run_abc'), isTrue);
      expect(await client.stop('run_gone'), isFalse);
      client.close();
    });
  });
}
