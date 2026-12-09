import 'dart:typed_data';

import 'package:calltype/app/notification_routes.dart';
import 'package:calltype/core/network/push_service.dart';
import 'package:calltype/features/notifications/notification_service.dart';
import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../features/notifications/fake_notifications.dart';
import '../helpers/localized_app.dart';

void main() {
  testWidgets('opened pushes and local taps resolve through the router', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(id: 'peer', type: 'direct'));
    await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(id: 'group', type: 'group'));

    Widget page(BuildContext context, GoRouterState state) =>
        Scaffold(body: Text(state.uri.toString()));

    final router = GoRouter(
      initialLocation: '/chats',
      redirect: (context, state) =>
          state.uri.queryParameters[notificationTapParameter] == '1'
          ? resolveNotificationRoute(context, state.uri)
          : null,
      routes: [
        GoRoute(path: '/chats', builder: page),
        GoRoute(path: '/chats/:id', builder: page),
      ],
    );
    addTearDown(router.dispose);

    final key = Uint8List(32);
    final encrypted = await tester.runAsync(
      () => PushDataCipher(
        key,
      ).encrypt(const PushData(type: 'message', conversationId: 'peer')),
    );
    final notifier = FakeNotifier();
    final push = FakePushProvider()..unavailable = PushStatus.notConfigured;
    final service = NotificationService(
      notifier: notifier,
      prefs: MemoryPrefs(),
      strings: () => l10nEn,
      directory: FakeDirectory(),
      currentPath: () => router.state.uri.path,
      appFocused: () => true,
      openRoute: (route) => openNotificationRoute(router, route),
      muteOf: (_) => MuteMode.off,
      apiClient: FakePushApi(),
      pushProvider: push,
      pushSealing: PushSealing(
        keyStore: _Keys(key),
        pinnedKeys: const [],
        app: 'test',
      ),
      deviceId: () => 'self',
    );
    addTearDown(service.dispose);
    addTearDown(notifier.tapController.close);
    addTearDown(push.openedController.close);
    await tester.pumpWidget(
      Provider<AppDatabase>.value(
        value: db,
        child: localizedApp(router: router),
      ),
    );
    await service.start();
    await tester.pumpAndSettle();

    push.openedController.add({'v': '2', 'd': encrypted!});
    await tester.pumpAndSettle();
    expect(find.text('/chats/peer'), findsOneWidget);

    notifier.tapController.add({
      'type': 'group_message',
      'conversationId': 'group',
      'threadRoot': 'root',
    });
    await tester.pumpAndSettle();
    expect(find.text('/chats/group?thread=root'), findsOneWidget);

    push.openedController.add({
      'type': 'incoming_call',
      'conversationId': 'peer',
      'callId': 'call',
    });
    await tester.pumpAndSettle();
    expect(find.text('/chats/peer'), findsOneWidget);

    push.openedController.add({'v': '2', 'd': 'unreadable'});
    await tester.pumpAndSettle();
    expect(find.text('/chats?notificationUnavailable=1'), findsOneWidget);

    push.openedController.add({
      'type': 'group_message',
      'conversationId': 'missing',
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('/chats?notificationUnavailable=1'), findsOneWidget);
  });
}

class _Keys implements PushKeyStore {
  _Keys(this.key);
  Uint8List key;

  @override
  Future<Uint8List?> read() async => key;

  @override
  Future<void> write(Uint8List value) async => key = value;
}
