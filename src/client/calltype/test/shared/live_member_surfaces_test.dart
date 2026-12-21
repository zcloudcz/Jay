import 'dart:async';
import 'dart:typed_data';

import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/features/calls/group_call_screen.dart';
import 'package:calltype/features/chat/poll_widgets.dart';
import 'package:calltype/features/chat/polls.dart';
import 'package:calltype/features/chat/reaction_widgets.dart';
import 'package:calltype/features/chat/reactions.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/contacts/member_picker.dart';
import 'package:calltype/features/groups/bot_talk_controller.dart';
import 'package:calltype/features/groups/bot_talk_screen.dart';
import 'package:calltype/features/groups/group_create_screen.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_invite_screens.dart';
import 'package:calltype/features/spaces/space_management.dart';
import 'package:calltype/shared/models/member_names.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../features/groups/bot_talk_test.dart' show FakeBotTalkApi;
import '../features/spaces/space_screens_test.dart' show ScreenSpaces;
import '../helpers/fake_group_calls.dart';
import '../helpers/localized_app.dart';

void main() {
  for (final (surface, id) in [
    ('invite', 'owner'),
    ('bot settings', 'bot-a'),
    ('new group', 'alice'),
    ('picker', 'alice'),
    ('reactions', 'alice'),
    ('votes', 'alice'),
    ('channel roster', 'reviewer'),
    ('group call', 'alice'),
  ]) {
    testWidgets('$surface follows contact sync without reopening', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final contacts = ContactsController(database: db);
      late LiveMemberNames live;
      addTearDown(db.close);
      addTearDown(contacts.dispose);
      Future<void> waitFor(String label) async {
        if (live.nickname(id) == label) return;
        final done = Completer<void>();
        void changed() {
          if (live.nickname(id) == label && !done.isCompleted) done.complete();
        }

        live.addListener(changed);
        try {
          await done.future.timeout(const Duration(seconds: 5));
        } finally {
          live.removeListener(changed);
        }
      }

      await tester.runAsync(() async {
        await db
            .into(db.contacts)
            .insert(
              ContactsCompanion.insert(
                deviceId: id,
                userHandle: 'CT-ALIC-0001',
                identityKey: Uint8List(32),
                displayName: const Value('First nickname'),
                addedAt: DateTime.utc(2026),
              ),
            );
        await contacts.loadContacts();
        live = LiveMemberNames(db);
        await waitFor('First nickname');
      });
      addTearDown(live.dispose);
      final spaces = ScreenSpaces();
      addTearDown(spaces.dispose);
      final api = FakeBotTalkApi();
      final hub = FakeGroupCallHub();
      final manager = GroupCallManager(
        signalRClient: hub,
        apiClient: FakeGroupCallApi(),
      );
      addTearDown(() async {
        manager.dispose();
        await hub.events.close();
        await hub.signals.close();
      });
      if (surface == 'group call') {
        hub.events.add({
          'type': 'ring',
          'groupId': 'g1',
          'callId': 'c1',
          'callerId': 'alice-laptop',
          'callerIdentityId': 'alice',
          'video': false,
        });
        await tester.pump();
      }
      final screen = switch (surface) {
        'invite' => SpaceJoinScreen(incomingLink: spaces.link),
        'bot settings' => const BotTalkScreen(channel: true),
        'new group' => const GroupCreateScreen(),
        'channel roster' => const SpaceManagement(
          spaceId: 'studio',
          groupId: 'general',
          page: SpaceManagementPage.channel,
        ),
        'group call' => GroupCallScreen(
          manager: manager,
          groupId: 'g1',
          groupTitle: 'Team',
        ),
        _ => Scaffold(
          body: Builder(
            builder: (context) => IconButton(
              icon: const Icon(Icons.people),
              onPressed: () {
                switch (surface) {
                  case 'picker':
                    pickNewMember(context, []);
                  case 'reactions':
                    showReactorsSheet(
                      context,
                      reactions: const [
                        ReactionSummary(
                          emoji: '👍',
                          reactorIds: ['alice'],
                          mine: false,
                        ),
                      ],
                      nameOf: (_) => 'Profile',
                      myId: 'me',
                    );
                  case 'votes':
                    showPollVotersSheet(
                      context,
                      results: const PollResults(
                        poll: PollPayload(
                          question: 'When?',
                          options: ['Today', 'Tomorrow'],
                        ),
                        votersByOption: [
                          ['alice'],
                          [],
                        ],
                        mine: [],
                        voterCount: 1,
                      ),
                      nameOf: (_) => 'Profile',
                    );
                }
              },
            ),
          ),
        ),
      };
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider.value(value: db),
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider.value(value: contacts),
            ChangeNotifierProvider.value(value: live),
            ChangeNotifierProvider<SpaceController>.value(value: spaces),
            ChangeNotifierProvider(
              create: (_) => BotTalkController(
                apiClient: api,
                groupId: 'group-1',
                selfDeviceId: 'me-device',
              ),
            ),
          ],
          child: localizedApp(home: screen),
        ),
      );
      if (surface == 'new group') {
        await tester.runAsync(() => db.select(db.contacts).get());
      }
      if (['picker', 'votes', 'reactions'].contains(surface)) {
        await tester.tap(find.byIcon(Icons.people));
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('First nickname'), findsWidgets);
      await tester.runAsync(() async {
        await db
            .update(db.contacts)
            .write(const ContactsCompanion(displayName: Value('New nickname')));
        await waitFor('New nickname');
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('New nickname'), findsWidgets);
      expect(find.textContaining('First nickname'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      manager.declineIncoming();
    });
  }
}
