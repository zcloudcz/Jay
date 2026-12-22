import 'package:calltype_core/search/message_search.dart' as local;
import 'package:calltype_core/storage/database.dart';
import 'package:calltype/features/chat/polls.dart';
import 'package:calltype/features/media/media_message.dart';
import 'package:calltype/features/search/message_search.dart';
import 'package:calltype/features/search/search_screen.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

/// Message search (spec 2026-11-08-chat-extras): local only, case and
/// diacritics insensitive, no deleted / control / file rows.
/// The search query runs on the real database outside the fake clock, so
/// under a loaded full run `pumpAndSettle` can return before the results
/// arrive. Poll with real time (30 s budget, the full suite runs under heavy load) until [finder] matches.
Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 1500 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    // Advance fake time too, so a debounce timer can fire under load.
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Same for a callback result that has no widget to find (a hit opened
/// after a real database lookup).
Future<void> _waitUntil(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 1500 && !done(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    // Advance fake time too, so a debounce timer can fire under load.
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late AppDatabase db;
  var order = 0;

  setUp(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    order = 0;
  });

  tearDown(() => db.close());

  Future<void> add(
    String id,
    String? body, {
    String conversationId = 'bob',
    String senderId = 'bob',
    String type = 'text',
    bool deleted = false,
    String? threadRootId,
  }) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: id,
          conversationId: conversationId,
          senderId: senderId,
          body: Value(body),
          type: Value(type),
          deleted: Value(deleted),
          threadRootId: Value(threadRootId),
          // Later rows are newer.
          createdAt: DateTime.utc(2026, 11, 1).add(Duration(hours: order++)),
        ),
      );

  Future<List<String>> ids(String query, {String? conversationId}) async =>
      (await searchMessages(
        db,
        query,
        conversationId: conversationId,
      )).hits.map((h) => h.message.id).toList();

  group('searchMessages', () {
    test('ignores case and Latin diacritics, newest first', () async {
      await add('a', 'Příliš žluťoučký kůň');
      await add('b', 'PRILIS pozde');
      await add('c', 'nothing here');
      expect(await ids('prilis'), ['b', 'a']);
      expect(await ids('PŘÍLIŠ'), ['b', 'a']);
      expect(await ids('kun'), ['a']);
      expect(await ids('   '), isEmpty);
    });

    test(
      'skips deleted, control rows, files, call lines and device notices',
      () async {
        await add('text', 'budget plan');
        await add('gone', 'budget plan', deleted: true);
        await add('edit', 'budget plan', type: 'edit');
        await add('pin', '{"targetId":"budget","pinned":true}', type: 'pin');
        await add('file', '{"name":"budget.pdf","data":"AA=="}', type: 'file');
        await add('call', '{"outcome":"budget"}', type: 'call-event');
        await add('device', 'budget', type: 'device-change');
        expect(await ids('budget'), ['text']);
      },
    );

    test('finds poll questions and options and media captions, never the '
        'media JSON', () async {
      await add(
        'poll',
        PollPayload.create(
          question: 'Where to eat?',
          options: ['Pizza place', 'Sushi bar'],
        ).encode(),
        type: pollMessageType,
      );
      final media = MediaInfo(
        id: '0b0b0b0b-0000-4000-8000-000000000001',
        kind: MediaKind.image,
        name: 'holiday.jpg',
        mime: 'image/jpeg',
        size: 10,
        sha256: Uint8List(32),
        key: Uint8List(32),
        nonce: Uint8List(7),
        expiresAt: DateTime.utc(2026, 12),
        caption: 'Beach sunset',
      );
      await add('media', media.encode(), type: 'media');
      expect(await ids('sushi'), ['poll']);
      expect(await ids('where'), ['poll']);
      expect(await ids('sunset'), ['media']);
      expect(await ids('holiday'), isEmpty, reason: 'file names not searched');
      expect(await ids('0b0b0b0b'), isEmpty, reason: 'no JSON keys');
    });

    test('limits to one conversation when asked', () async {
      await add('x', 'release notes', conversationId: 'bob');
      await add('y', 'release party', conversationId: 'g');
      expect(await ids('release'), ['y', 'x']);
      expect(await ids('release', conversationId: 'bob'), ['x']);
    });

    test('pages through the history and stops at the limit', () async {
      for (var i = 0; i < 30; i++) {
        await add('m$i', i.isEven ? 'match $i' : 'other $i');
      }
      final all = await searchMessages(db, 'match', pageSize: 4);
      expect(all.hits, hasLength(15));
      expect(all.limited, isFalse);
      expect(all.hits.first.message.id, 'm28');
      final cut = await searchMessages(db, 'match', limit: 5, pageSize: 4);
      expect(cut.hits, hasLength(5));
      expect(cut.limited, isTrue);
    });
  });

  test('snippet keeps the match position and marks cut ends', () {
    final text = '${'word ' * 30}Needle in the haystack ${'tail ' * 60}';
    final hit = SearchHit(
      message: Message(
        id: 'm',
        conversationId: 'c',
        senderId: 's',
        body: text,
        type: 'text',
        status: 'sent',
        createdAt: DateTime.utc(2026),
        forwarded: false,
        deleted: false,
      ),
      text: text,
      matchStart: text.indexOf('Needle'),
      matchLength: 6,
    );
    final snippet = searchSnippet(hit);
    expect(snippet.text, startsWith('…'));
    expect(snippet.text, endsWith('…'));
    expect(
      snippet.text.substring(snippet.start, snippet.start + snippet.length),
      'Needle',
    );
    expect(foldForSearch('ŽLUŤOUČKÝ'), 'zlutoucky');
    expect(foldForSearch('İx').length, 2, reason: 'one unit per unit');
  });

  group('SearchScreen', () {
    Widget screen({
      String? conversationId,
      String? threadRootId,
      required List<local.SearchHit> opened,
      List<local.SearchHit>? containers,
    }) => localizedApp(
      home: SearchScreen(
        database: db,
        myIdentityId: 'me',
        conversationId: conversationId,
        threadRootId: threadRootId,
        threadTitle: 'Release checklist',
        conversationTitle: (id) => id == 'g' ? 'Team' : 'Bob',
        senderName: (id) => id == 'bob' ? 'Bob' : id,
        onOpen: opened.add,
        onOpenContainer: containers?.add,
        debounce: Duration.zero,
      ),
    );

    testWidgets('shows conversation, sender, highlighted snippet; tap opens', (
      tester,
    ) async {
      final opened = <local.SearchHit>[];
      await tester.runAsync(() async {
        await add('m1', 'Deploy on Friday', conversationId: 'g');
        await add('m2', 'no deploy today', senderId: 'me');
      });
      await tester.pumpWidget(screen(opened: opened));
      expect(find.text(l10nEn.searchPrompt), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('search-field')),
        'deploy',
      );
      await tester.pumpAndSettle();
      await _waitFor(tester, find.byKey(const ValueKey('search-hit:m1')));
      expect(find.text('Team'), findsOneWidget);
      expect(find.text('Bob'), findsOneWidget);
      expect(find.textContaining('You · '), findsOneWidget);
      expect(find.textContaining('Bob · '), findsOneWidget);
      final rich = tester.widget<Text>(
        find
            .descendant(
              of: find.byKey(const ValueKey('search-hit:m1')),
              matching: find.byType(Text),
            )
            .at(1),
      );
      final spans = (rich.textSpan! as TextSpan).children!.cast<TextSpan>();
      expect(spans[1].text, 'Deploy');
      expect(spans[1].style?.fontWeight, FontWeight.bold);

      await tester.tap(find.byKey(const ValueKey('search-hit:m1')));
      await tester.pumpAndSettle();
      await _waitUntil(tester, () => opened.isNotEmpty);
      expect(opened.single.messageId, 'm1');
    });

    testWidgets(
      'in one chat: unrelated matches are excluded and no hits says so',
      (tester) async {
        await tester.runAsync(() async {
          await add('m1', 'hello there', conversationId: 'bob');
          await add('m2', 'hello team', conversationId: 'g');
        });
        await tester.pumpWidget(screen(conversationId: 'bob', opened: []));
        await tester.enterText(
          find.byKey(const ValueKey('search-field')),
          'hello',
        );
        await tester.pumpAndSettle();
        await _waitFor(tester, find.byKey(const ValueKey('search-hit:m1')));
        expect(find.byKey(const ValueKey('search-hit:m1')), findsOneWidget);
        expect(find.byKey(const ValueKey('search-hit:m2')), findsNothing);
        expect(find.widgetWithText(InputChip, 'Bob'), findsOneWidget);

        await tester.enterText(
          find.byKey(const ValueKey('search-field')),
          'zebra',
        );
        await tester.pumpAndSettle();
        await _waitFor(tester, find.text(l10nEn.searchNoResults));
        expect(find.text(l10nEn.searchNoResults), findsOneWidget);
      },
    );
    testWidgets(
      'a deleted anchor offers its conversation without the message',
      (tester) async {
        final opened = <local.SearchHit>[];
        final containers = <local.SearchHit>[];
        // Real database work runs outside the fake clock (runAsync), and
        // every result of a real query is polled for: a single
        // pumpAndSettle returned too early in the loaded full run.
        await tester.runAsync(
          () => add('deleted', 'Release on Friday', conversationId: 'g'),
        );
        await tester.pumpWidget(screen(opened: opened, containers: containers));
        await tester.enterText(
          find.byKey(const ValueKey('search-field')),
          'Release',
        );
        await tester.pumpAndSettle();
        final hit = find.byKey(const ValueKey('search-hit:deleted'));
        await _waitFor(tester, hit);
        await tester.runAsync(
          () => (db.delete(
            db.messages,
          )..where((m) => m.id.equals('deleted'))).go(),
        );
        await tester.tap(hit);
        await tester.pumpAndSettle();
        await _waitFor(tester, find.text(l10nEn.threadRootUnavailable));
        expect(find.text(l10nEn.threadRootUnavailable), findsOneWidget);
        await tester.tap(find.text(l10nEn.commonOpen));
        await tester.pumpAndSettle();
        await _waitUntil(tester, () => containers.isNotEmpty);
        expect(opened, isEmpty);
        expect(containers.single.conversationId, 'g');
      },
    );

    testWidgets('exact thread scope and a filter suggestion', (tester) async {
      final opened = <local.SearchHit>[];
      await tester.runAsync(() async {
        await add(
          'thread-one',
          'Release on Friday',
          conversationId: 'g',
          threadRootId: 'r1',
        );
        await add(
          'thread-two',
          'Release on Saturday',
          conversationId: 'g',
          threadRootId: 'r2',
        );
      });
      await tester.pumpWidget(
        screen(conversationId: 'g', threadRootId: 'r1', opened: opened),
      );
      final field = find.byKey(const ValueKey('search-field'));
      await tester.enterText(field, 'Release has:nope');
      await tester.pumpAndSettle();
      await _waitFor(tester, find.textContaining(l10nEn.searchBadHas));
      expect(find.textContaining(l10nEn.searchBadHas), findsOneWidget);
      await tester.enterText(field, 'Release before:');
      await tester.pumpAndSettle();
      final today = find.widgetWithText(ActionChip, 'today');
      await _waitFor(tester, today);
      expect(today, findsOneWidget);
      await tester.tap(today);
      await tester.pumpAndSettle();
      final match = find.byKey(const ValueKey('search-hit:thread-one'));
      await _waitFor(tester, match);
      expect(match, findsOneWidget);
      expect(find.byKey(const ValueKey('search-hit:thread-two')), findsNothing);
      await tester.ensureVisible(match);
      await tester.tap(match);
      await tester.pumpAndSettle();
      await _waitUntil(tester, () => opened.isNotEmpty);
      expect(opened.single.threadRootId, 'r1');
    });
  });
}
