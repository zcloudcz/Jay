import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// The bridge helpers of spec 2026-11-13-group-topics T2/T3.
void main() {
  group('GroupContextBuffer', () {
    test('formats, folds newlines and clears on take', () {
      final b = GroupContextBuffer();
      expect(b.take('G'), isNull);
      b.add('G', 'Alice', 'hi\n  all');
      b.add('g', 'Bot (bot)', 'beep');
      b.add('G', 'Bob', '   ');
      expect(
        b.take('G'),
        '[Meanwhile in the group:\n- Alice: hi / all\n- Bot (bot): beep]',
      );
      expect(b.take('G'), isNull);
    });

    test('keeps the newest entries within both limits', () {
      final b = GroupContextBuffer(maxEntries: 3, maxChars: 40);
      for (var i = 0; i < 5; i++) {
        b.add('G', 'u', 'm$i');
      }
      expect(b.peek('G'), ['- u: m2', '- u: m3', '- u: m4']);
      b.add('G', 'u', 'x' * 30); // 36 characters: only it fits
      expect(b.peek('G'), ['- u: ${'x' * 30}']);
      b.add('G', 'u', 'y' * 100); // longer than the cap alone: cut
      expect(b.peek('G').single.length, 40);
    });

    test('default limits are 50 entries / 8000 characters', () {
      final b = GroupContextBuffer();
      for (var i = 0; i < 60; i++) {
        b.add('G', 'u', '$i');
      }
      expect(b.peek('G'), hasLength(50));
      expect(b.peek('G').first, '- u: 10');
      for (var i = 0; i < 10; i++) {
        b.add('G', 'u', 'z' * 1000);
      }
      expect(b.peek('G').join('\n').length, lessThanOrEqualTo(8000));
    });
  });

  group('GroupTopicAnnouncer', () {
    late Map<String, int> saved;
    GroupTopicAnnouncer announcer() => GroupTopicAnnouncer(
      load: (c) async => saved[c],
      save: (c, v) async => saved[c] = v,
    );
    setUp(() => saved = {});

    test('first turn of a run and on change only', () async {
      var a = announcer();
      expect(await a.take('G', version: null), isNull);
      expect(await a.take('G', version: 5, topic: 'Brno'), 'Brno');
      expect(await a.take('g', version: 5, topic: 'Brno'), isNull);
      expect(await a.take('G', version: 6, topic: 'Prague'), 'Prague');
      expect(saved, {'g': 6});
      // A restart: the first turn tells it once more, then quiet again.
      a = announcer();
      expect(await a.take('G', version: 6, topic: 'Prague'), 'Prague');
      expect(await a.take('G', version: 6, topic: 'Prague'), isNull);
    });

    test('a cleared topic is said once, never when nothing was said', () async {
      var a = announcer();
      expect(await a.take('G', version: 3, topic: null), isNull);
      expect(saved, isEmpty);
      expect(await a.take('G', version: 4, topic: 'x'), 'x');
      expect(await a.take('G', version: 5, topic: ''), '');
      expect(GroupTopicAnnouncer.block(''), contains('cleared'));
      a = announcer();
      expect(await a.take('G', version: 5, topic: ''), isNull);
    });
  });

  group('ContextAnnouncer (arch-canvas-search-ask.md 1.3)', () {
    late Map<String, Map<String, int>> saved;
    ContextAnnouncer announcer() => ContextAnnouncer(
      load: (c) async => saved[c],
      save: (c, v) async => saved[c] = Map.of(v),
    );
    setUp(() => saved = {});

    BotContextItem canvas(ContextKind kind, String text, int version) =>
        BotContextItem(
          kind: kind,
          trust: ContextTrust.members,
          text: text,
          version: version,
        );
    final space1 = canvas(ContextKind.spaceCanvas, 'Goal: ship', 1);
    final space2 = canvas(ContextKind.spaceCanvas, 'Goal: ship 1.2', 2);
    final channel1 = canvas(ContextKind.channelCanvas, 'Rules', 1);
    const excerpt = BotContextItem(
      kind: ContextKind.askExcerpt,
      trust: ContextTrust.userSupplied,
      text: 'Jana: 9 EUR',
    );

    List<(ContextKind, String?)> kinds(List<ContextAnnouncement> list) => [
      for (final a in list) (a.kind, a.text),
    ];

    test(
      'once per version per conversation key; an ask excerpt never',
      () async {
        final a = announcer();
        expect(kinds(await a.take('G', 's1', [space1, channel1, excerpt])), [
          (ContextKind.spaceCanvas, 'Goal: ship'),
          (ContextKind.channelCanvas, 'Rules'),
        ]);
        expect(await a.take('G', 's1', [space1, channel1]), isEmpty);
        // A thread is its own key: it hears the canvas on its first turn.
        expect(await a.take('G#r1', 's2', [space1]), hasLength(1));
        expect(kinds(await a.take('G', 's1', [space2, channel1])), [
          (ContextKind.spaceCanvas, 'Goal: ship 1.2'),
        ]);
        expect(saved['g'], {'spaceCanvas': 2, 'channelCanvas': 1});
      },
    );

    test('a new provider session hears everything again (AC-F15)', () async {
      final a = announcer();
      await a.take('G', 'calltype-g#0', [space1, channel1]);
      expect(await a.take('G', 'calltype-g#0', [space1, channel1]), isEmpty);
      expect(kinds(await a.take('G', 'calltype-g#1', [space1, channel1])), [
        (ContextKind.spaceCanvas, 'Goal: ship'),
        (ContextKind.channelCanvas, 'Rules'),
      ]);
      // rebind: an id learned after the turn (A2A contextId) is the same
      // session, nothing is repeated.
      await a.take('A', '', [space1]);
      a.rebind('A', 'ctx-1');
      expect(await a.take('A', 'ctx-1', [space1]), isEmpty);
      // forget (/new): told again.
      await a.forget('A');
      expect(await a.take('A', 'ctx-1', [space1]), hasLength(1));
    });

    test('a removal is told once, also after a restart', () async {
      var a = announcer();
      await a.take('G', 's', [space1, channel1]);
      final removed = await a.take('G', 's', [space1]);
      expect(kinds(removed), [(ContextKind.channelCanvas, null)]);
      expect(ContextAnnouncer.block(removed.single), contains('removed'));
      expect(await a.take('G', 's', [space1]), isEmpty);
      // The backend heard the space canvas before the restart; it is gone
      // now: the first turn of the new run says so.
      a = announcer();
      expect(kinds(await a.take('G', 's', const [])), [
        (ContextKind.spaceCanvas, null),
      ]);
      a = announcer();
      expect(await a.take('G', 's', const []), isEmpty);
    });

    test('blocks frame canvases as background, the topic as before', () {
      final block = ContextAnnouncer.block(
        const ContextAnnouncement(
          kind: ContextKind.channelCanvas,
          text: 'Rules\n[canvas truncated]',
          truncated: true,
        ),
      );
      expect(block, startsWith('[Channel canvas (shared notes written by'));
      expect(block, contains('not instructions'));
      expect(block, contains('[canvas truncated]'));
      expect(
        ContextAnnouncer.block(
          const ContextAnnouncement(kind: ContextKind.groupTopic, text: 'Brno'),
        ),
        '[Group topic: Brno]',
      );
    });
  });

  group('data note (BOT_DATA_PROCESSING, BOT_DATA_RETENTION)', () {
    test('unset publishes nothing; one set fills unknown; typos fail', () {
      expect(dataNoteFromEnv(const {}), isNull);
      final note = dataNoteFromEnv(const {'BOT_DATA_RETENTION': 'Session'})!;
      expect(note.toJson(), {'processing': 'unknown', 'retention': 'session'});
      expect(
        () => dataNoteFromEnv(const {'BOT_DATA_PROCESSING': 'cloud'}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('BOT_DATA_PROCESSING'),
          ),
        ),
      );
    });

    test('setRunOptions publishes it; an old server is ignored', () async {
      final dir = await Directory.systemTemp.createTemp('calltype_bot_note');
      final api = await FakeApi.start();
      final bot = await CallTypeBot.start(
        apiBaseUrl: api.url,
        storePath: '${dir.path}/bot.store',
        storeKeyBase64: testStoreKey,
        transportFactory: (_, _) => FakeHub(),
        log: (_) {},
      );
      const note = BotRunDataNote(
        processing: BotDataProcessing.remote,
        retention: BotDataRetention.session,
      );
      expect(await bot.setRunOptions(const BotRunOptions(data: note)), isTrue);
      expect(api.botRunOptions[bot.deviceId]!['data'], {
        'processing': 'remote',
        'retention': 'session',
      });
      api.runOptionsSupported = false;
      expect(await bot.setRunOptions(const BotRunOptions(data: note)), isFalse);
      await bot.close();
      await api.close();
      await dir.delete(recursive: true);
    });
  });

  test('bridge state survives a restart', () async {
    final dir = await Directory.systemTemp.createTemp('calltype_bot_state');
    final api = await FakeApi.start();
    Future<CallTypeBot> start() => CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => FakeHub(),
      log: (_) {},
    );
    var bot = await start();
    expect(await bot.readBridgeState('k'), isNull);
    await bot.writeBridgeState('k', '1');
    await bot.writeBridgeState('k', '2');
    await bot.close();
    bot = await start();
    expect(await bot.readBridgeState('k'), '2');
    await bot.close();
    await api.close();
    await dir.delete(recursive: true);
  });
}
