import 'package:calltype/features/search/ask_controller.dart';
import 'package:calltype/features/search/search_screen.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';
import 'ask_controller_test.dart' as fixture;

class _Roster implements AskRoster {
  @override
  Future<AskMembership> botMembership(String group, String bot) async =>
      group == fixture.sales && bot == fixture.botId
      ? AskMembership(member: true, joinedAt: fixture.joined)
      : AskMembership.none;
}

void main() {
  testWidgets('Enter opens review, only confirmed lines cross boundaries', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await fixture.seed(db);
    await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: fixture.jana,
            type: 'direct',
            title: const Value('Jana'),
          ),
        );
    await fixture.add(db, 'ok', 'release current');
    await fixture.add(
      db,
      'old',
      'release before join',
      at: DateTime.utc(2026, 11, 1),
    );
    await fixture.add(db, 'external', 'release outside', conv: fixture.hr);
    await fixture.add(
      db,
      'direct',
      'release in another DM',
      conv: fixture.jana,
    );
    await fixture.add(db, 'business', 'release commercial', conv: fixture.biz);

    final sent = <AskOutgoing>[];
    final opened = <String>[];
    late AskController ask;
    await tester.pumpWidget(
      localizedApp(
        home: SearchScreen(
          database: db,
          myIdentityId: fixture.me,
          conversationTitle: (value) => value,
          senderName: (value) => value,
          onOpen: (_) {},
          onBotOpen: opened.add,
          ask: () => ask = AskController(
            database: db,
            selfIdentityId: fixture.me,
            roster: _Roster(),
            send: (ask) async => sent.add(ask),
            dataNoteOf: (_) async => const BotRunDataNote(
              processing: BotDataProcessing.remote,
              retention: BotDataRetention.session,
            ),
          ),
        ),
      ),
    );
    await tester.enterText(
      find.byKey(const ValueKey('search-field')),
      'ask:@Builder release',
    );
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    expect(
      ask.preview?.sources.map((s) => s.boundary).toSet(),
      AskBoundary.values.toSet(),
    );
    expect(ask.preview?.selectedItems.map((i) => i.messageId), ['ok']);

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Finder source(AskBoundary boundary) => find.byKey(
      ValueKey(
        'ask-source:${ask.preview!.sources.singleWhere((s) => s.boundary == boundary).key}',
      ),
    );

    for (final boundary in AskBoundary.values.where(
      (b) => b != AskBoundary.botIsMember,
    )) {
      final switchTile = source(boundary);
      expect(tester.widget<SwitchListTile>(switchTile).value, isFalse);
      await tap(switchTile);
      expect(tester.widget<SwitchListTile>(switchTile).value, isTrue);
      if (boundary != AskBoundary.otherPersonDirect) await tap(switchTile);
    }
    await tap(find.text(l10nEn.askDisclosure));
    expect(sent, isEmpty);
    final dialog = find.byType(AlertDialog);
    Finder inDialog(Finder finder) =>
        find.descendant(of: dialog, matching: finder);
    expect(
      inDialog(find.text(l10nEn.askDestination('Builder'))),
      findsOneWidget,
    );
    expect(inDialog(find.text(l10nEn.askPersistence)), findsOneWidget);
    expect(inDialog(find.textContaining('release current')), findsOneWidget);
    expect(
      inDialog(find.textContaining('release in another DM')),
      findsOneWidget,
    );
    expect(inDialog(find.textContaining('release before join')), findsNothing);
    expect(inDialog(find.textContaining('release outside')), findsNothing);
    expect(inDialog(find.textContaining('release commercial')), findsNothing);

    await tap(inDialog(find.text(l10nEn.commonCancel)));
    expect(sent, isEmpty);
    await tap(find.text(l10nEn.askDisclosure));
    await tap(inDialog(find.text(l10nEn.askConfirmSend)));
    expect(sent.single.sent.map((i) => i.messageId).toSet(), {'ok', 'direct'});
    expect(opened, [fixture.botId]);
  });

  test('Czech excerpt count uses the expected plural forms', () {
    final l = lookupAppLocalizations(const Locale('cs'));
    expect(l.askLineCount(1), '1 úryvek');
    expect(l.askLineCount(3), '3 úryvky');
    expect(l.askLineCount(5), '5 úryvků');
  });
}
