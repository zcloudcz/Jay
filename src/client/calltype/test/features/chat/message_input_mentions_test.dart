import 'package:calltype/features/chat/bot_commands.dart';
import 'package:calltype/features/chat/mentions.dart';
import 'package:calltype/features/chat/message_bubble.dart';
import 'package:calltype/features/chat/message_input.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

const _hermes = MentionCandidate(
  label: 'Boss bot',
  token: 'Hermes',
  detail: 'CT-AAAA-BBBB',
  isBot: true,
);

Widget _input(List<MentionCandidate> candidates) => localizedApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: MessageInput(onSend: (_) async {}, mentionCandidates: candidates),
    ),
  ),
);

void main() {
  testWidgets(
    'channel aliases, noncontacts, live roster rename and picked collision',
    (tester) async {
      List<String>? sent;
      Widget channel(String nick) => localizedApp(
        home: Scaffold(
          body: MessageInput(
            group: true,
            mentionCandidates: [
              MentionCandidate(
                id: 'friend',
                label: nick,
                token: nick,
                profileName: 'Public',
                detail: 'CT-ALFA-0001',
              ),
              const MentionCandidate(
                id: 'other',
                label: 'Visitor',
                token: 'Visitor',
                profileName: 'Buddy',
                detail: 'CT-BETA-0001',
              ),
            ],
            onSend: (_) async {},
            onSendRun: (_, ids, _) async => sent = ids,
          ),
        ),
      );
      await tester.pumpWidget(channel('Old'));
      await tester.enterText(find.byType(TextField), '@bud');
      await tester.pumpWidget(channel('Buddy'));
      await tester.tap(find.text('Buddy'));
      await tester.pump();
      await tester.tap(find.byTooltip(l10nEn.chatInputSend));
      await tester.pump();
      expect(sent, ['friend']);
      for (final entry in {
        'Buddy': ['friend', 'other'],
        'Public': ['friend'],
        'CT-ALFA-0001': ['friend'],
        'Visitor': ['other'],
      }.entries) {
        await tester.enterText(find.byType(TextField), '@${entry.key}');
        await tester.pump();
        await tester.tap(find.byTooltip(l10nEn.chatInputSend));
        await tester.pump();
        expect(sent, entry.value);
      }
    },
  );

  const robot = MentionCandidate(
    label: 'Robot',
    token: 'Robot',
    profileName: 'Echo',
    detail: 'CT-AAAA-BBBB',
    isBot: true,
    id: 'echo',
  );
  const echo = CommandBot(deviceId: 'echo', name: 'Echo');

  testWidgets(
    'a restored draft addresses the picked nickname even when another bot shares it',
    (tester) async {
      String? draft;
      List<PickedMention> picks = [];
      List<String>? sent;
      Widget composer(String key) => localizedApp(
        home: Scaffold(
          body: MessageInput(
            key: ValueKey(key),
            group: true,
            runBots: const [
              echo,
              CommandBot(deviceId: 'other', name: 'Robot'),
            ],
            mentionCandidates: const [robot],
            loadDraft: () async => draft,
            loadDraftMentions: () async => picks,
            saveDraft: (text) async {
              draft = text;
              if (text.isEmpty) picks = [];
            },
            saveDraftMentions: (value) async => picks = value,
            onSend: (_) async {},
            onSendRun: (_, ids, _) async => sent = ids,
          ),
        ),
      );
      await tester.pumpWidget(composer('thread'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '@rob');
      await tester.pump();
      await tester.tap(find.text('Robot'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(draft, '@Robot ');
      expect(picks, [(token: 'Robot', id: 'echo')]);

      await tester.pumpWidget(composer('thread'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'hello @Robot ');
      await tester.pump();
      await tester.tap(find.byTooltip(l10nEn.chatInputSend));
      await tester.pump();
      expect(sent, ['echo']);
      expect(draft, isEmpty);
      expect(picks, isEmpty);
    },
  );

  testWidgets('a deleted pick does not return when its label is retyped', (
    tester,
  ) async {
    List<String>? sent;
    Widget composer(List<MentionCandidate> roster) => localizedApp(
      home: Scaffold(
        body: MessageInput(
          onSend: (_) async {},
          group: true,
          mentionCandidates: roster,
          onSendRun: (_, ids, _) async => sent = ids,
        ),
      ),
    );
    await tester.pumpWidget(composer(const [robot]));
    final field = find.byType(TextField);
    await tester.enterText(field, 'hello @rob');
    await tester.pump();
    await tester.tap(find.text('Robot'));
    await tester.pump();
    await tester.enterText(field, 'hello ');
    // Typed aliases now resolve too. The old pick must not override a
    // different owner of that label after a roster change.
    await tester.pumpWidget(
      composer(const [
        MentionCandidate(id: 'new-owner', label: 'Robot', token: 'Robot'),
      ]),
    );
    await tester.enterText(field, 'hello @Robot');
    await tester.pump();
    await tester.tap(find.byTooltip(l10nEn.chatInputSend));
    await tester.pump();
    expect(sent, ['new-owner']);
  });

  testWidgets('extending a pick cannot move it to a typed copy', (
    tester,
  ) async {
    List<String>? sent;
    await tester.pumpWidget(
      localizedApp(
        home: Scaffold(
          body: MessageInput(
            onSend: (_) async {},
            group: true,
            loadDraft: () async => 'hello @Robot ',
            loadDraftMentions: () async => [(token: 'Robot', id: 'echo')],
            onSendRun: (_, ids, _) async => sent = ids,
          ),
        ),
      ),
    );
    await tester.pump();
    final field = find.byType(TextField);
    await tester.enterText(field, 'hello @Robot and @Robot');
    await tester.enterText(field, 'hello @Robotics and @Robot');
    await tester.pump();
    await tester.tap(find.byTooltip(l10nEn.chatInputSend));
    await tester.pump();
    expect(sent, isEmpty);
  });

  for (final removeFirst in [true, false]) {
    testWidgets(
      'retain the correct restored pick (remove first: $removeFirst)',
      (tester) async {
        List<String>? sent;
        await tester.pumpWidget(
          localizedApp(
            home: Scaffold(
              body: MessageInput(
                onSend: (_) async {},
                group: true,
                loadDraft: () async => '@Echo @Echo ',
                loadDraftMentions: () async => [
                  (token: 'Echo', id: 'person'),
                  (token: 'Echo', id: 'bot'),
                ],
                onSendRun: (_, ids, _) async => sent = ids,
              ),
            ),
          ),
        );
        await tester.pump();
        final field = tester.widget<TextField>(find.byType(TextField));
        field.controller!.value = TextEditingValue(
          text: '@Echo ',
          selection: TextSelection.collapsed(offset: removeFirst ? 0 : 6),
        );
        await tester.pump();
        await tester.tap(find.byTooltip(l10nEn.chatInputSend));
        await tester.pump();
        expect(sent, [removeFirst ? 'bot' : 'person']);
      },
    );
  }

  testWidgets(
    'open mention and command queries follow channel membership changes',
    (tester) async {
      Widget composer(bool added) => localizedApp(
        home: Scaffold(
          body: MessageInput(
            onSend: (_) async {},
            group: true,
            runBots: added ? const [echo] : const [],
            mentionCandidates: added ? const [robot] : const [],
            commandSuggestions: added
                ? () async => const [
                    CommandSuggestion(
                      command: 'ping',
                      description: 'Ping',
                      insert: '/ping ',
                    ),
                  ]
                : null,
          ),
        ),
      );
      await tester.pumpWidget(composer(false));
      for (final (query, label) in [('@rob', 'Robot'), ('/p', '/ping')]) {
        await tester.enterText(find.byType(TextField), query);
        await tester.pump();
        expect(find.text(label), findsNothing);
        await tester.pumpWidget(composer(true));
        await tester.pump();
        expect(find.text(label), findsOneWidget);
        await tester.pumpWidget(composer(false));
        await tester.pump();
        expect(find.text(label), findsNothing);
      }
    },
  );

  testWidgets('a bot nickname, profile and handle find the same row', (
    tester,
  ) async {
    await tester.pumpWidget(
      _input(const [
        MentionCandidate(
          label: 'Robot',
          token: 'Robot',
          profileName: 'Echo',
          detail: 'CT-AAAA-BBBB',
          isBot: true,
          id: 'bot',
        ),
      ]),
    );
    for (final query in ['@rob', '@ech', '@ct-aa']) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pump();
      expect(find.text('Robot'), findsOneWidget);
      expect(find.text('Echo · CT-AAAA-BBBB'), findsOneWidget);
    }
    await tester.tap(find.text('Robot'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '@Robot ',
    );
  });

  for (final mine in [true, false]) {
    testWidgets('scaled mention, self and link in bubble (mine: $mine)', (
      tester,
    ) async {
      final taps = <String>[];
      const raw = 'hey @Robot ping @Me https://jaychat.app';
      Future<void> show(String body, List<MentionView> views) =>
          tester.pumpWidget(
            localizedApp(
              theme: mine ? ThemeData.dark() : ThemeData.light(),
              home: Scaffold(
                body: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(320, 600),
                    textScaler: TextScaler.linear(2),
                  ),
                  child: SizedBox(
                    width: 320,
                    child: MessageBubble(
                      text: body,
                      time: '10:00',
                      isMine: mine,
                      mentions: views,
                      onMention: taps.add,
                      launchLink: (uri) async {
                        taps.add(uri.host);
                        return true;
                      },
                    ),
                  ),
                ),
              ),
            ),
          );
      await show(raw, const []);
      expect(find.text(raw), findsOneWidget);
      await show(raw, const [
        MentionView(start: 4, end: 10, id: 'bot', label: 'Karel Novák'),
        MentionView(start: 16, end: 19, id: 'self', label: 'Me', isSelf: true),
      ]);
      const visible = 'hey @Karel Novák ping @Me https://jaychat.app';
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byType(MessageBubble),
          matching: find.byWidgetPredicate(
            (w) =>
                w is RichText &&
                w.text.toPlainText(includeSemanticsLabels: false) == visible,
          ),
        ),
      );
      expect(paragraph.text.toPlainText(), contains('Mention: Karel Novák'));
      Offset point(String word) {
        final start = visible.indexOf(word);
        return paragraph.localToGlobal(
          paragraph
              .getBoxesForSelection(
                TextSelection(
                  baseOffset: start,
                  extentOffset: start + word.length,
                ),
              )
              .first
              .toRect()
              .center,
        );
      }

      await tester.tapAt(point('Karel'));
      await tester.tapAt(point('@Me'));
      await tester.tapAt(point('https'));
      expect(taps, ['bot', 'jaychat.app']);
      await tester.longPressAt(point('app'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('link-sheet-url')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await show('https://jaychat.app/@Robot', const [
        MentionView(start: 20, end: 26, id: 'bot', label: 'Echo'),
      ]);
      expect(find.text('https://jaychat.app/Mention: Echo'), findsOneWidget);
      await show('hey ping', const []);
      expect(find.text('hey ping'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('typing @ shows suggestions; tapping inserts the token', (
    tester,
  ) async {
    await tester.pumpWidget(_input(const [_hermes]));
    await tester.enterText(find.byType(TextField), '@he');
    await tester.pump();
    expect(find.text('Boss bot'), findsOneWidget);
    expect(find.text('CT-AAAA-BBBB'), findsOneWidget);

    await tester.tap(find.text('Boss bot'));
    await tester.pump();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, '@Hermes ');
    expect(field.controller!.selection.baseOffset, 8);
    expect(find.text('Boss bot'), findsNothing);
  });

  testWidgets('no candidates means no list', (tester) async {
    await tester.pumpWidget(_input(const []));
    await tester.enterText(find.byType(TextField), '@he');
    await tester.pump();
    expect(find.byType(ListTile), findsNothing);
  });

  testWidgets('non-matching query hides the list', (tester) async {
    await tester.pumpWidget(_input(const [_hermes]));
    await tester.enterText(find.byType(TextField), '@zzz');
    await tester.pump();
    expect(find.byType(ListTile), findsNothing);
  });

  Widget bubble(VoidCallback onCopy) => localizedApp(
    home: Scaffold(
      body: MessageBubble(
        text: 'hello',
        time: '10:00',
        isMine: false,
        actions: [
          MessageAction(
            icon: Icons.copy_rounded,
            label: l10nEn.chatMessageCopy,
            onSelected: onCopy,
          ),
        ],
      ),
    ),
  );

  testWidgets('touch: long-press opens a sheet whose Copy calls onCopy', (
    tester,
  ) async {
    var copies = 0;
    await tester.pumpWidget(bubble(() => copies++));
    // No mouse expected on a phone, so no extra button clutters the bubble.
    expect(find.byIcon(Icons.more_vert), findsNothing);
    await tester.longPress(find.text('hello'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10nEn.chatMessageCopy));
    await tester.pumpAndSettle();
    expect(copies, 1);
  });

  testWidgets('desktop/web: a visible three-dots menu offers Copy', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    var copies = 0;
    await tester.pumpWidget(bubble(() => copies++));
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10nEn.chatMessageCopy));
    await tester.pumpAndSettle();
    expect(copies, 1);
    debugDefaultTargetPlatformOverride = null;
  });
}
