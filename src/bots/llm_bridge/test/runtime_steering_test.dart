import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:llm_bridge/src/jay_glue.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';
import 'support/fakes.dart';

/// A provider that restarts on a steer, like the HTTP providers.
class _RestartProvider extends FakeProvider implements SteerCapable {
  @override
  SteerSupport get steerSupport => SteerSupport.restart;
}

/// Steering through the glue on the REAL runtime (arch-steering-model.md
/// 3.2-3.5): options published, /stop, restart merge, model per message.
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner;
  late CallTypeBot bot;
  late _RestartProvider provider;
  final logs = <String>[];
  final read = <int>[];
  final texts = <String>[];
  // Per entry of [texts]: the payload was marked `interim`.
  final marks = <bool>[];

  setUp(() async {
    read.clear();
    texts.clear();
    marks.clear();
    dir = await Directory.systemTemp.createTemp('llm_runtime_steer');
    api = await FakeApi.start();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.keyBundles[owner.id] = await owner.keyBundle();
    api.handles['CT-AAAA-0001'] = owner.id;
    hub = FakeHub();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Pepa',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      preKeyCheckInterval: Duration.zero,
    );
    provider = _RestartProvider();
    final store = await HistoryStore.open(
      '${dir.path}/bot.store.llm',
      base64Decode(testStoreKey),
      cap: 20,
    );
    final allowed = await resolveAllowedHandles({
      'CT-AAAA-0001',
    }, bot.deviceIdForHandle);
    bot.delegation.operator = OperatorAccess(staticOwners: allowed);
    await runJayGlue(
      bot,
      bridge: LlmBridge(
        provider: provider,
        history: store,
        displayName: 'Pepa',
        systemPrompt: 's',
        progressAfter: const Duration(milliseconds: 10),
        editInterval: const Duration(milliseconds: 10),
      ),
      allowedIds: allowed,
      runOptions: const BotRunOptions(
        models: [
          BotRunModel(id: 'sonnet', label: 'Sonnet'),
          BotRunModel(id: 'opus', label: 'Opus'),
        ],
        efforts: ['low', 'high'],
        defaultModel: 'sonnet',
        steer: SteerSupport.restart,
        stop: true,
      ),
      runTimings: const RunTimings(
        killTimeout: Duration(milliseconds: 500),
        detachAfter: Duration(milliseconds: 500),
        coalesce: Duration.zero,
      ),
      log: logs.add,
    );
  });

  tearDown(() async {
    await bot.close();
    await owner.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<List<String>> transcript() async {
    final calls = hub.invocations;
    for (var i = read.isEmpty ? 0 : read.last; i < calls.length; i++) {
      final c = calls[i];
      String? body;
      if (c.method == 'SendReliableMessage' && c.args[0] == owner.id) {
        body = c.args[2] as String;
      } else if (c.args.length > 3 && c.args[3] is Map) {
        body = (c.args[3] as Map)[owner.id] as String?;
      }
      if (body != null) {
        final p = await owner.readPayload(bot.deviceId, body);
        texts.add(switch (p['type']) {
          reactionType => 'react:${ReactionPayload.decode(p['body'])!.emoji}',
          botRunStateType => 'state',
          'edit' => 'edit:${p['body']}',
          _ => p['body'] as String,
        });
        marks.add(p[interimKey] == true);
      }
      read.add(i + 1);
    }
    return texts;
  }

  Future<void> say(
    String text, {
    Map<String, dynamic> extra = const {},
  }) async => hub.deliver(
    await owner.messageTo(bot.deviceId, api.botBundle, text, extra: extra),
  );

  Future<void> eventually(Future<bool> Function() check) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!await check()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('never: ${await transcript()}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test('publishes the run options and the /stop command (2.2)', () async {
    await bot.spacesIdle;
    final o = api.botRunOptions[FakeApi.botId]!;
    expect([for (final m in o['models'] as List) m['id']], ['sonnet', 'opus']);
    expect(o['steer'], 'restart');
    expect(o['stop'], true);
    expect(api.capabilities[FakeApi.botId], contains('runs1'));
  });

  test('/stop: the provider call ends, (stopped), 🛑, no apology, no '
      'history (AC-E4)', () async {
    final gate = Completer<void>();
    provider.scripts.add(() async* {
      yield 'Partial';
      await gate.future;
      yield ' rest';
    });
    await say('long task');
    await eventually(
      () async => (await transcript()).any((t) => t.startsWith('Partial')),
    );
    await say('/stop');
    await eventually(() async => (await transcript()).contains('Stopped.'));
    await eventually(() async => (await transcript()).contains('react:🛑'));
    final t = await transcript();
    expect(
      t.where((x) => x.startsWith('edit:')).last,
      'edit:Partial ${RunTexts.stoppedMark}',
    );
    expect(t.any((x) => x.startsWith('Sorry')), isFalse);
    expect(provider.calls, hasLength(1));
    gate.complete();
  });

  test('a streamed answer: the progress message and the partial edits are '
      'interim, only the final edit is the answer other bots act on', () async {
    final gate = Completer<void>();
    provider.scripts.add(() async* {
      yield 'Partial';
      await gate.future;
      yield ' answer.';
    });
    await say('long task');
    await eventually(
      () async => (await transcript()).any((t) => t.startsWith('Partial')),
    );
    gate.complete();
    await eventually(
      () async => (await transcript()).contains('edit:Partial answer.'),
    );
    final t = await transcript();
    final last = t.indexOf('edit:Partial answer.');
    expect(marks[last], isFalse);
    final progress = t.indexWhere((x) => x.startsWith('Partial'));
    expect(marks[progress], isTrue, reason: 'the progress message itself');
    for (var i = 0; i < t.length; i++) {
      if (i != last && t[i].startsWith('edit:')) {
        expect(marks[i], isTrue, reason: t[i]);
      }
    }
  });

  test('restart: M2 of the initiator cancels M1 and ONE call answers both '
      '(3.2)', () async {
    final gate = Completer<void>();
    provider.scripts
      ..add(() async* {
        await gate.future;
        yield 'never';
      })
      ..add(() => answer(['Both.']));
    await say('write the notes');
    await eventually(() async => provider.calls.length == 1);
    await say('and the changelog');
    await eventually(() async => provider.calls.length == 2);
    await eventually(() async => (await transcript()).contains('Both.'));
    final second = provider.calls.last.conversation
        .map((t) => t.text)
        .join('|');
    expect(second, contains('write the notes'));
    expect(second, contains('and the changelog'));
    final t = await transcript();
    expect(t, isNot(contains('never')));
    expect(t, contains('react:🧭'));
    gate.complete();
  });

  test(
    'a model for one message, then the default again (AC-E5, AC-E6)',
    () async {
      provider.scripts
        ..add(() => answer(['A']))
        ..add(() => answer(['B']))
        ..add(() => answer(['C']));
      await say(
        'one',
        extra: {
          'run': {
            'v': 1,
            'bot': bot.deviceId,
            'model': 'opus',
            'effort': 'high',
          },
        },
      );
      await eventually(() async => (await transcript()).contains('A'));
      await say('two');
      await eventually(() async => (await transcript()).contains('B'));
      await say(
        'three',
        extra: {
          'run': {'v': 1, 'bot': bot.deviceId, 'model': 'gpt-x'},
        },
      );
      await eventually(
        () async => (await transcript()).contains(
          '(Model choice ignored: unknown model)\nC',
        ),
      );
      expect(provider.choices.map((c) => (c?.model, c?.effort)), [
        ('opus', 'high'),
        (null, null),
        (null, null),
      ]);
    },
  );
}
