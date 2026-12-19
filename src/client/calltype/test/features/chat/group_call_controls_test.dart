import 'dart:async';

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
import 'package:go_router/go_router.dart';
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

class _DelayedHub extends FakeGroupCallHub {
  _DelayedHub({required super.deviceId});
  final reply = Completer<void>();

  @override
  Future<void> startGroupCall(String groupId, {required bool video}) async {
    await super.startGroupCall(groupId, video: video);
    await reply.future;
  }

  @override
  Future<void> joinGroupCall(String groupId, String callId) async {
    await super.joinGroupCall(groupId, callId);
    await reply.future;
  }
}

Future<
  ({
    TestDevice device,
    _DelayedHub hub,
    GroupCallManager calls,
    ChatListController chats,
    Widget Function(Widget) wrap,
  })
>
_setup(WidgetTester tester) async {
  final device = (await tester.runAsync(() => TestDevice.create('laptop')))!;
  final hub = _DelayedHub(deviceId: device.id);
  final api = FakeGroupCallApi();
  final calls = GroupCallManager(
    signalRClient: hub,
    apiClient: api,
    selfIdentity: () => 'alice',
    mediaFactory: (_) async => FakeStream(),
  );
  final chats = ChatListController(database: device.db);
  final contacts = ContactsController(database: device.db);
  final chat = (await tester.runAsync(
    () async => _LinkedChat(device, hub, api),
  ))!;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    calls.dispose();
    contacts.dispose();
    await hub.events.close();
    await hub.signals.close();
    hub.dispose();
    await tester.runAsync(() async {
      chat.dispose();
      chats.dispose();
      await device.close();
    });
  });

  Widget wrap(Widget child) => MultiProvider(
    providers: [
      Provider.value(value: device.db),
      ChangeNotifierProvider<SignalRClient>.value(value: hub),
      ChangeNotifierProvider.value(value: calls),
      ChangeNotifierProvider.value(value: contacts),
      ChangeNotifierProvider.value(value: chats),
      ChangeNotifierProvider<ChatController>.value(value: chat),
    ],
    child: child,
  );
  return (device: device, hub: hub, calls: calls, chats: chats, wrap: wrap);
}

void main() {
  testWidgets(
    'linked devices show group call controls only in eligible chats',
    (tester) async {
      final (:device, :hub, :chats, :wrap, calls: _) = await _setup(tester);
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
          wrap(
            localizedApp(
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

      void controls(Matcher matcher, {bool move = false}) {
        String tooltip(String mode) =>
            move ? l10nEn.groupCallMoveHere(mode) : mode;
        expect(find.byTooltip(tooltip(l10nEn.groupCallIncomingVoice)), matcher);
        expect(find.byTooltip(tooltip(l10nEn.groupCallIncomingVideo)), matcher);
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
        controls(findsOneWidget, move: participant == device.id);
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

  Future<({GoRouter router, _DelayedHub hub, GroupCallManager calls})> openChat(
    WidgetTester tester,
    VoidCallback onOpen,
  ) async {
    final fixture = await _setup(tester);
    await tester.runAsync(() async {
      final db = fixture.device.db;
      await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(id: 'g1', type: 'group'));
      await fixture.chats.loadConversations();
    });
    final hub = fixture.hub;
    final calls = fixture.calls;

    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const SizedBox()),
        GoRoute(
          path: '/chat',
          builder: (_, _) =>
              const ChatScreen(contactId: 'g1', spaceChannelTitle: 'General'),
        ),
        GoRoute(
          path: '/group-call/:id',
          builder: (_, _) {
            onOpen();
            return const SizedBox();
          },
        ),
      ],
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      router.dispose();
    });
    await tester.pumpWidget(fixture.wrap(localizedApp(router: router)));
    await tester.pumpAndSettle();
    unawaited(router.push<void>('/chat'));
    await tester.pumpAndSettle();

    return (router: router, hub: hub, calls: calls);
  }

  for (final video in [false, true]) {
    testWidgets('move a call here from another tab with video=$video', (
      tester,
    ) async {
      var opened = false;
      final (:hub, :calls, router: _) = await openChat(
        tester,
        () => opened = true,
      );
      final roster = {
        'groupId': 'g1',
        'callId': 'c1',
        'participants': [
          {'deviceId': hub.deviceId, 'identityId': 'alice'},
        ],
      };
      hub.events.add({...roster, 'type': 'state'});
      await tester.pumpAndSettle();
      expect(calls.joinedElsewhere('g1'), isTrue);
      expect(find.text(l10nEn.groupCallJoin), findsNothing);
      final mode = video
          ? l10nEn.groupCallIncomingVideo
          : l10nEn.groupCallIncomingVoice;
      // Roster reconciliation may already have sent a stale-seat leave.
      // The server ignores that while the other tab is connected.
      final beforeTap = hub.invocations.length;
      await tester.tap(find.byTooltip(l10nEn.groupCallMoveHere(mode)));
      expect(hub.invocations.skip(beforeTap), [
        ['StartGroupCall', 'g1', video],
      ]);
      hub.events.add({...roster, 'type': 'joined'});
      hub.reply.complete();
      await tester.pumpAndSettle();
      expect(opened, isTrue);
      expect(calls.joinedElsewhere('g1'), isFalse);
      await calls.leave();
    });
  }

  for (final entry in ['start', 'join', 'return']) {
    testWidgets('leaving chat during group call $entry', (tester) async {
      var opened = false;
      final (:router, :hub, :calls) = await openChat(
        tester,
        () => opened = true,
      );
      void event(String type) => hub.events.add({
        'type': type,
        'groupId': 'g1',
        'callId': 'c1',
        'participants': [],
      });
      if (entry == 'return') {
        hub.reply.complete();
        await calls.start('g1', video: false);
        event('joined');
        event('state');
        await tester.pumpAndSettle();
        await tester.tap(find.text(l10nEn.groupCallReturn));
        await tester.pumpAndSettle();
        expect(opened, isTrue);
        router.pop();
        await tester.pumpAndSettle();
        router.pop();
        await tester.pumpAndSettle();
        expect(calls.inCall, isTrue);
        expect(hub.invocations, [
          ['StartGroupCall', 'g1', false],
        ]);
        await calls.leave();
        return;
      }

      if (entry == 'join') {
        event('state');
        await tester.pumpAndSettle();
        await tester.tap(find.text(l10nEn.groupCallJoin));
      } else {
        await tester.tap(find.byTooltip(l10nEn.groupCallIncomingVoice));
      }
      event('joined');
      await tester.pump();
      expect(calls.callId, 'c1');
      router.pop();
      // Exercise both the outgoing route and a fully disposed chat.
      if (entry == 'join') {
        await tester.pump();
        expect(find.byType(ChatScreen, skipOffstage: false), findsOneWidget);
      } else {
        await tester.pumpAndSettle();
        expect(find.byType(ChatScreen, skipOffstage: false), findsNothing);
      }
      hub.reply.complete();
      await tester.pumpAndSettle();
      expect(opened, isFalse);
      expect(calls.inCall, isFalse);
      expect(hub.invocations, [
        if (entry == 'join')
          ['JoinGroupCall', 'g1', 'c1']
        else
          ['StartGroupCall', 'g1', false],
        ['LeaveGroupCall', 'g1', 'c1'],
      ]);
    });
  }
}
