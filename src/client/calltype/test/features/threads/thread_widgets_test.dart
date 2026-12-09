import 'package:calltype/features/threads/thread_service.dart';
import 'package:calltype/features/threads/thread_widgets.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

ThreadSummary summary({bool archived = false}) => ThreadSummary(
  row: Thread(
    conversationId: 'group',
    rootId: archived ? 'archived' : 'active',
    title: '',
    createdAt: DateTime.utc(2026, 12, 9),
    titleSeq: 0,
    titleEventId: '',
    archived: archived,
    archiveSeq: 0,
    archiveEventId: '',
    provisional: true,
    replyCount: 2,
    unreadCount: 1,
    notify: 'default',
    participating: false,
    readUpTo: 0,
  ),
  rootPreview: null,
  rootSenderId: null,
  rootDeleted: false,
);

void main() {
  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets(
      'thread list localizes provisional rows in ${locale.languageCode}',
      (tester) async {
        final strings = lookupAppLocalizations(locale);
        String? opened;
        await tester.pumpWidget(
          localizedApp(
            locale: locale,
            home: ThreadDirectory(
              threads: [summary(), summary(archived: true)],
              onOpen: (root) => opened = root,
              onClose: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        final untitled = find.descendant(
          of: find.byType(ThreadSummaryTile),
          matching: find.text(strings.threadUntitled),
        );
        expect(untitled, findsOneWidget);
        expect(find.text(strings.threadRootUnavailable), findsOneWidget);
        expect(find.text(strings.threadReplyCount(2)), findsOneWidget);
        expect(find.text(strings.threadUnreadCount(1)), findsOneWidget);
        await tester.tap(find.text(strings.threadArchived));
        await tester.pumpAndSettle();
        await tester.tap(untitled);
        expect(opened, 'archived');
      },
    );
  }

  testWidgets('start dialog validates and trims a name with a root preview', (
    tester,
  ) async {
    String? title;
    await tester.pumpWidget(
      localizedApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => IconButton(
              icon: const Icon(Icons.forum),
              onPressed: () async {
                title = await promptThreadTitle(
                  context,
                  heading: l10nEn.threadStart,
                  preview: 'A root message',
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.forum));
    await tester.pumpAndSettle();
    expect(find.text('A root message'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField), '  Discussion  ');
    await tester.pump();
    await tester.tap(find.text(l10nEn.commonSave));
    await tester.pumpAndSettle();
    expect(title, 'Discussion');
  });
}
