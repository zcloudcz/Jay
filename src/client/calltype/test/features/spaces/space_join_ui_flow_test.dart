import 'package:calltype/app/router.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/chat/chat_screen.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat_list/chat_list_controller.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/features/spaces/space_ui.dart';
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
        final api = FakeDeviceApi(server);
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
        final chats = ChatListController(database: guest.db);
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
                ChangeNotifierProvider.value(value: chats),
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

          router.go(spacePath(spaceId));
          await _pumpUntil(tester, find.text('Build room'));
          expect(find.text('Workshop'), findsOneWidget);
          expect(find.text('Build room'), findsOneWidget);
          expect(find.text('Welcome room'), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          router.dispose();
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
