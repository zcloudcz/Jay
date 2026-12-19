import 'package:calltype/app/router.dart';
import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/chat/chat_screen.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat_list/chat_list_controller.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/features/spaces/space_ui.dart';
import 'package:calltype/features/spaces/space_management.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_invite_screens.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'space_node.dart';
import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/localized_app.dart';

// Simulate space detail arriving before the conversation list catches up.
class _Chats extends ChatListController {
  _Chats({required super.database});

  String? hiddenChannel;

  @override
  List<Conversation> get conversations =>
      super.conversations.where((c) => c.id != hiddenChannel).toList();
}

class _ChannelApi extends FakeDeviceApi {
  _ChannelApi(super.server);

  @override
  Future<GroupDetails> getGroup(String groupId) async =>
      GroupDetails(groupId: groupId);
}

class _Storage extends SecureStorage {
  @override
  Future<String?> getDeviceId() async => 'phone';
  @override
  Future<String?> getDeviceSecret() async => 'credential';
  @override
  Future<String?> read(String key) async => null;
}

// Yield to drift between frames when exercising the real controller.
Future<void> _pumpUntil(WidgetTester tester, Finder finder) async {
  for (var frame = 0; frame < 60; frame++) {
    await Future<void>(() {});
    await tester.pump(const Duration(milliseconds: 50));
    if (finder.evaluate().isNotEmpty) {
      await tester.pump(const Duration(milliseconds: 650));
      return;
    }
  }
  expect(finder, findsWidgets);
}

void main() {
  testWidgets(
    'open channel bot and private channel manager membership actions',
    (tester) async {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false,
      );
      tester.view.physicalSize = const Size(420, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        final server = FakeMultiDeviceServer();
        final owner = await SpaceNode.create(
          server,
          'a0000000-0000-4000-8000-000000000001',
          handle: 'CT-AAAA-0001',
        );
        final manager = await SpaceNode.create(
          server,
          'b0000000-0000-4000-8000-000000000001',
          handle: 'CT-BBBB-0001',
        );
        final bob = await SpaceNode.create(
          server,
          'c0000000-0000-4000-8000-000000000001',
          handle: 'CT-CCCC-0001',
        );
        final bot = await SpaceNode.create(
          server,
          'd0000000-0000-4000-8000-000000000001',
          handle: 'CT-B0T0-0001',
          isBot: true,
        );
        final nodes = [owner, manager, bob, bot];
        try {
          for (final node in nodes) {
            await node.start();
          }
          await bot.spaces.sync();
          final id = await owner.spaces.createSpace(
            name: 'Team',
            defaultChannelName: 'general',
          );
          await owner.spaces.updateSettings(id, membersCanCreateChannels: true);
          for (final node in [manager, bob]) {
            await node.spaces.joinByLink(await owner.spaces.createInvite(id));
            await node.spaces.sync();
          }
          await owner.spaces.addMember(id, bot.id);
          await settleAll(nodes);
          final general = (await owner.spaces.loadDetail(
            id,
          ))!.defaultChannelId!;
          Finder key(String value) => find.byKey(ValueKey(value));
          Future<void> open(SpaceNode node, String channel) async {
            await node.spaces.loadDetail(id);
            await tester.pumpWidget(
              ChangeNotifierProvider<SpaceController>.value(
                value: node.spaces,
                child: localizedApp(
                  home: SpaceManagement(
                    key: ValueKey(channel),
                    spaceId: id,
                    page: SpaceManagementPage.channel,
                    groupId: channel,
                  ),
                ),
              ),
            );
            await _pumpUntil(tester, key('channel-add-bot'));
          }

          Future<void> add(SpaceNode member, {required bool isBot}) async {
            final row = key('channel-add-${member.id}');
            await tester.tap(
              key(isBot ? 'channel-add-bot' : 'channel-add-people'),
            );
            await _pumpUntil(tester, row);
            await tester.tap(row);
            await _pumpUntil(tester, key('channel-remove-${member.id}'));
            expect(row, findsNothing);
            if (isBot) expect(find.byType(SnackBar), findsOneWidget);
            await tester.tap(find.byType(CloseButton));
            await _pumpUntil(
              tester,
              key('channel-remove-${member.id}').hitTestable(),
            );
          }

          await open(owner, general);
          expect(find.text(l10nEn.spaceChannelOpenPeopleNote), findsOneWidget);
          expect(key('channel-add-people'), findsNothing);
          await add(bot, isBot: true);
          await manager.spaces.loadDetail(id);
          final board = await manager.spaces.createChannel(
            id,
            name: 'board',
            visibility: 'private',
          );
          await open(manager, board);
          await add(bob, isBot: false);
          await add(bot, isBot: true);
          await tester.tap(key('channel-remove-${bob.id}'));
          final confirm = find.widgetWithText(
            FilledButton,
            l10nEn.spaceRemoveMember,
          );
          await _pumpUntil(tester, confirm);
          expect(
            find.textContaining(l10nEn.spaceChannelKeyChange),
            findsOneWidget,
          );
          await tester.tap(confirm);
          await _pumpUntil(tester, key('channel-add-people').hitTestable());
          expect(key('channel-remove-${bob.id}'), findsNothing);
          expect(key('channel-remove-${bot.id}'), findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await settleAll(nodes);
          for (final node in nodes) {
            await node.close();
          }
          await server.close();
          for (final node in nodes) {
            await node.device.close();
          }
        }
      });
    },
  );

  testWidgets(
    'Home opens existing chats and an offline-owner invite opens the named default channel',
    (tester) async {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false,
      );
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.runAsync(() async {
        final server = FakeMultiDeviceServer();
        late SpaceNode owner;
        late SpaceNode guest;
        late DeviceService devices;
        late String spaceId;
        late String link;
        late String defaultId;
        final api = _ChannelApi(server);
        owner = await SpaceNode.create(
          server,
          'a0000000-0000-4000-8000-000000000001',
        );
        guest = await SpaceNode.create(
          server,
          'b0000000-0000-4000-8000-000000000001',
        );
        // Keep the owner inbox offline. The invite and server blobs must be
        // enough to name both channels on the new member's device.
        await owner.start(withInbox: false);
        spaceId = await owner.spaces.createSpace(
          name: 'Workshop',
          defaultChannelName: 'Welcome room',
        );
        defaultId = (await owner.spaces.loadDetail(spaceId))!.defaultChannelId!;
        await owner.spaces.createChannel(spaceId, name: 'Build room');
        link = await owner.spaces.createInvite(spaceId);
        await guest.start();
        await guest.db
            .into(guest.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                id: owner.id,
                type: 'direct',
              ).copyWith(title: const Value('Existing direct')),
            );
        await guest.db
            .into(guest.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                id: 'existing-group',
                type: 'group',
              ).copyWith(title: const Value('Existing group')),
            );
        devices = DeviceService(
          database: guest.db,
          apiClient: api,
          keyManager: guest.device.keys,
          sessionManager: guest.device.sessions,
          signalRClient: guest.hub,
        );
        await devices.open(guest.id);

        final router = createAppRouter(inviteIntent: SpaceInviteIntent());
        final chats = _Chats(database: guest.db);
        final calls = GroupCallManager(
          signalRClient: guest.hub,
          apiClient: api,
        );
        final contacts = ContactsController(database: guest.db, apiClient: api);
        try {
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                Provider<SecureStorage>.value(value: _Storage()),
                Provider<ApiClient>.value(value: api),
                Provider<AppDatabase>.value(value: guest.db),
                Provider<SessionManager>.value(value: guest.device.sessions),
                Provider<MessageInboxService>.value(value: guest.inbox!),
                ChangeNotifierProvider<SignalRClient>.value(value: guest.hub),
                ChangeNotifierProvider<DeviceService>.value(value: devices),
                ChangeNotifierProvider<ChatListController>.value(value: chats),
                ChangeNotifierProvider.value(value: calls),
                ChangeNotifierProvider.value(value: contacts),
                ChangeNotifierProvider<SpaceController>.value(
                  value: guest.spaces,
                ),
              ],
              child: localizedApp(router: router),
            ),
          );
          await _pumpUntil(tester, find.text('Existing group').hitTestable());
          for (final (label, id) in [
            ('Existing direct', owner.id),
            ('Existing group', 'existing-group'),
          ]) {
            await tester.tap(find.text(label).hitTestable());
            await _pumpUntil(tester, find.byType(ChatScreen));
            expect(
              tester.widget<ChatScreen>(find.byType(ChatScreen)).contactId,
              id,
            );
            router.pop();
            await _pumpUntil(tester, find.text('Existing group').hitTestable());
          }

          router.go(link);
          await _pumpUntil(tester, find.text('Workshop'));
          expect(find.text('Workshop'), findsOneWidget);
          await tester.tap(find.widgetWithText(FilledButton, l10nEn.spaceJoin));
          await _pumpUntil(tester, find.text('Welcome room'));
          expect(
            router.routeInformationProvider.value.uri.path,
            spaceChannelPath(spaceId, defaultId),
          );
          expect(find.text('Welcome room'), findsOneWidget);

          await _pumpUntil(
            tester,
            find.byTooltip(l10nEn.groupCallIncomingVoice),
          );
          expect(find.byTooltip(l10nEn.groupCallIncomingVideo), findsOneWidget);
          chats.hiddenChannel = defaultId;
          router.go('/group-call/$defaultId');
          await _pumpUntil(tester, find.text(l10nEn.callClose).hitTestable());
          expect(find.text('Welcome room'), findsOneWidget);
          await tester.tap(find.text(l10nEn.callClose));
          await _pumpUntil(tester, find.byType(ChatScreen));
          expect(
            router.routeInformationProvider.value.uri.path,
            spaceChannelPath(spaceId, defaultId),
          );
          expect(
            tester.widget<ChatScreen>(find.byType(ChatScreen)).contactId,
            defaultId,
          );
          chats.hiddenChannel = null;

          final menu = find.byKey(const ValueKey('chat-channel-menu'));
          await _pumpUntil(tester, menu);
          await tester.tap(menu);
          final talk = find.byKey(const ValueKey('chat-channel-bot-talk'));
          await _pumpUntil(tester, talk);
          expect(find.text(l10nEn.spaceChannelDetails), findsOneWidget);
          await tester.tap(talk);
          await _pumpUntil(tester, find.text(l10nEn.botTalkReadOnlyChannel));
          expect(find.text(l10nEn.botTalkNoBotsChannel), findsOneWidget);
          router.pop();
          await _pumpUntil(tester, menu);
          await tester.tap(menu);
          await _pumpUntil(tester, find.text(l10nEn.spaceChannelDetails));
          await tester.tap(find.text(l10nEn.spaceChannelDetails));
          final detailsTalk = find.byKey(const ValueKey('channel-bot-talk'));
          await _pumpUntil(tester, detailsTalk);
          await tester.tap(detailsTalk);
          await _pumpUntil(tester, find.text(l10nEn.botTalkReadOnlyChannel));
          router.pop();
          await _pumpUntil(tester, detailsTalk);

          router.go(spacePath(spaceId));
          await _pumpUntil(tester, find.text('Build room'));
          expect(find.text('Workshop'), findsOneWidget);
          expect(find.text('Build room'), findsOneWidget);
          expect(find.text('Welcome room'), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          router.dispose();
          calls.dispose();
          chats.dispose();
          contacts.dispose();
          devices.dispose();
          await guest.close();
          await owner.close();
          await server.close();
          await guest.device.close();
          await owner.device.close();
        }
      });
    },
  );
}
