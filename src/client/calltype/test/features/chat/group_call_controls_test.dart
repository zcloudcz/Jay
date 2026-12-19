import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/calls/group_call_banner.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/chat_screen.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat_list/chat_list_controller.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/fake_group_calls.dart';
import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';

class _LinkedChat extends ChatController {
  _LinkedChat(TestDevice device, FakeGroupCallHub hub, FakeGroupCallApi api)
    : super(
        database: device.db,
        signalRClient: hub,
        sessionManager: device.sessions,
        inbox: MessageInboxService(
          database: device.db,
          sessionManager: device.sessions,
          directory: () => device.directory,
          incomingMessages: const Stream.empty(),
        ),
        apiClient: api,
        conversationId: 'g1',
        directory: device.directory,
      );

  @override
  bool get isCompanion => true;
  @override
  String get myIdentityId => 'alice';
  @override
  List<GroupMemberInfo> get groupMembers => const [
    GroupMemberInfo(deviceId: 'alice'),
    GroupMemberInfo(deviceId: 'bob'),
  ];
}

void main() {
  testWidgets(
    'linked devices show group call controls only in eligible chats',
    (tester) async {
      final device = (await tester.runAsync(
        () => TestDevice.create('laptop'),
      ))!;
      final hub = FakeGroupCallHub(deviceId: device.id);
      final api = FakeGroupCallApi();
      final calls = GroupCallManager(
        signalRClient: hub,
        apiClient: api,
        selfIdentity: () => 'alice',
      );
      final chats = ChatListController(database: device.db);
      final contacts = ContactsController(database: device.db);
      final chat = (await tester.runAsync(
        () async => _LinkedChat(device, hub, api),
      ))!;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        chat.dispose();
        calls.dispose();
        chats.dispose();
        contacts.dispose();
        await hub.events.close();
        await hub.signals.close();
        hub.dispose();
        await tester.runAsync(device.close);
      });

      Future<void> showChat({
        bool business = false,
        bool direct = false,
        bool readOnly = false,
      }) async {
        await tester.runAsync(() async {
          final db = device.db;
          await db
              .into(db.conversations)
              .insertOnConflictUpdate(
                ConversationsCompanion.insert(
                  id: 'g1',
                  type: direct ? 'direct' : 'group',
                  organizationName: Value(business ? 'Company' : null),
                ),
              );
          await chats.loadConversations();
        });
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider.value(value: device.db),
              ChangeNotifierProvider<SignalRClient>.value(value: hub),
              ChangeNotifierProvider.value(value: calls),
              ChangeNotifierProvider.value(value: contacts),
              ChangeNotifierProvider.value(value: chats),
              ChangeNotifierProvider<ChatController>.value(value: chat),
            ],
            child: localizedApp(
              home: ChatScreen(
                contactId: 'g1',
                spaceChannelTitle: readOnly ? 'General' : null,
                spaceReadOnlyMessage: readOnly ? l10nEn.spaceArchived : null,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      void controls(Matcher matcher) {
        expect(find.byTooltip(l10nEn.groupCallIncomingVoice), matcher);
        expect(find.byTooltip(l10nEn.groupCallIncomingVideo), matcher);
        expect(find.byType(GroupCallBanner), matcher);
      }

      // Another browser tab shares this device id. Both it and a linked
      // phone occupy the same identity's seat.
      for (final participant in ['phone', 'bob', device.id]) {
        hub.events.add({
          'type': 'state',
          'groupId': 'g1',
          'callId': 'call',
          'participants': [
            {
              'deviceId': participant,
              'identityId': participant == 'bob' ? 'bob' : 'alice',
            },
          ],
        });
        await showChat();
        controls(findsOneWidget);
        final mine = participant != 'bob';
        expect(
          find.text(l10nEn.groupCallElsewhere),
          mine ? findsOneWidget : findsNothing,
        );
        expect(
          find.text(l10nEn.groupCallJoin),
          mine ? findsNothing : findsOneWidget,
        );
      }
      await showChat(readOnly: true);
      controls(findsNothing);
      await showChat(business: true);
      controls(findsNothing);
      await showChat(direct: true);
      controls(findsNothing);
      expect(find.byTooltip(l10nEn.chatVoiceCall), findsNothing);
      expect(find.byTooltip(l10nEn.chatVideoCall), findsNothing);
    },
  );
}
