import 'dart:async';
import 'dart:typed_data';

import 'package:calltype/app/notification_routes.dart';
import 'package:calltype/core/network/push_service.dart';
import 'package:calltype/features/notifications/notification_service.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_models.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:dio/dio.dart';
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
  // 1.9.0, D5: a tap on the "Incoming call" notification opened the chat
  // with go(), which removed the incoming call screen for good.
  testWidgets('a notification opened while a call rings keeps the call '
      'screen on top', (tester) async {
    Widget page(BuildContext context, GoRouterState state) =>
        Scaffold(body: Text(state.uri.path));
    final router = GoRouter(
      initialLocation: '/chats',
      routes: [
        GoRoute(path: '/chats', builder: page),
        GoRoute(path: '/chats/:id', builder: page),
        GoRoute(path: '/call/:id', builder: page),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    unawaited(router.push<void>('/call/peer'));
    await tester.pumpAndSettle();
    expect(find.text('/call/peer'), findsOneWidget);

    openNotificationRoute(router, '/chats/peer', ringingCallPeer: 'peer');
    await tester.pumpAndSettle();
    expect(find.text('/call/peer'), findsOneWidget);
    expect(router.canPop(), isTrue, reason: 'the chat is underneath');

    // No call ringing: the chat, as before.
    openNotificationRoute(router, '/chats/peer');
    await tester.pumpAndSettle();
    expect(find.text('/chats/peer'), findsOneWidget);
    expect(find.text('/call/peer'), findsNothing);
  });

  testWidgets(
    'a cancelled notification query cannot strand database teardown',
    (tester) async {
      await tester.pumpWidget(const SizedBox());
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      await tester.runAsync(() => db.select(db.conversations).get());
      final subscription = db.select(db.conversations).watch().listen((_) {});
      await tester.pump();
      // Deliberately cancel after the last pump: this leaves Drift's cache
      // eviction timer in FakeAsync, as a timed-out notification watch can do.
      unawaited(subscription.cancel());
      await _closeDatabase(tester, db);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('opened pushes and local taps resolve through the router', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(() => _closeDatabase(tester, db));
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
        GoRoute(path: '/spaces/:space/channels/:id', builder: page),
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
    final spaces = _Spaces(db);
    addTearDown(spaces.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<AppDatabase>.value(value: db),
          Provider<ApiClient>.value(value: _Groups()),
          ChangeNotifierProvider<SpaceController>.value(value: spaces),
        ],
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

    // A group call alert for a channel nobody wrote in yet: no conversation
    // row exists (a call stores no message) and the spaces were not built
    // (cold start). It opens the channel, where the banner offers Join.
    push.openedController.add({
      'type': 'incoming_call',
      'conversationId': 'quiet',
    });
    await tester.pumpAndSettle();
    expect(find.text('/spaces/space/channels/quiet'), findsOneWidget);
    expect(spaces.loaded, isTrue);

    // The first call of an ordinary group created a moment ago, on a
    // device that was offline: no message, so no row. The server confirms
    // the membership, the group gets its row and opens (banner with Join).
    push.openedController.add({
      'type': 'incoming_call',
      'conversationId': 'fresh',
    });
    await tester.pumpAndSettle();
    expect(find.text('/chats/fresh'), findsOneWidget);
    final fresh = await tester.runAsync(
      () => (db.select(
        db.conversations,
      )..where((row) => row.id.equals('fresh'))).getSingle(),
    );
    expect(fresh!.type, 'group');

    // A private channel of the space this identity is not a member of.
    push.openedController.add({
      'type': 'incoming_call',
      'conversationId': 'foreign',
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('/chats?notificationUnavailable=1'), findsOneWidget);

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

// Drift waits for cache-eviction Timer.run callbacks during close. A query
// cancelled in the last fake frame can leave one pending forever: real-time
// teardown cannot advance FakeAsync. Unmount and drain it BEFORE starting close.
Future<void> _closeDatabase(WidgetTester tester, AppDatabase db) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
  await tester.runAsync(() => db.close().timeout(const Duration(seconds: 10)));
}

/// A space controller that knows one space with one channel, without a
/// service behind it: what a device holds after the space synced.
class _Spaces extends SpaceController {
  _Spaces(AppDatabase db) : super(database: db, runtime: () => null);

  /// False until [load]: a cold start from the notification.
  bool loaded = false;

  @override
  List<SpaceListItem> get spaces => [
    if (loaded)
      const SpaceListItem(
        spaceId: 'space',
        role: 'member',
        keyState: SpaceKeyState.listed,
        sortOrder: 0,
        memberCount: 2,
      ),
  ];

  @override
  List<SpaceListItem> get removedSpaces => const [];

  SpaceDetail? _detail;

  @override
  SpaceDetail? detail(String spaceId) => _detail;

  @override
  Future<void> load() async => loaded = true;

  @override
  Future<SpaceDetail?> loadDetail(String spaceId, {bool refresh = true}) async {
    return _detail = const SpaceDetail(
      spaceId: 'space',
      role: 'member',
      keyState: SpaceKeyState.listed,
      settings: SpaceSettings(),
      channels: [
        SpaceChannelRow(groupId: 'quiet', visibility: 'open', isMember: true),
        SpaceChannelRow(
          groupId: 'foreign',
          visibility: 'private',
          isMember: false,
        ),
      ],
      people: [],
      bots: [],
      capacity: SpaceCapacity(members: 2, devices: 2, channels: 1),
      fresh: false,
    );
  }
}

class _Keys implements PushKeyStore {
  _Keys(this.key);
  Uint8List key;

  @override
  Future<Uint8List?> read() async => key;

  @override
  Future<void> write(Uint8List value) async => key = value;
}

/// The server's word on groups: `fresh` is an ordinary group this identity
/// is a member of, everything else is unknown (404, also a 1:1 id).
class _Groups extends ApiClient {
  _Groups() : super(baseUrl: 'http://unused');

  @override
  Future<GroupDetails> getGroup(String groupId) async {
    if (groupId == 'fresh') return GroupDetails(groupId: groupId);
    final options = RequestOptions(path: '/groups/$groupId');
    throw DioException(
      requestOptions: options,
      response: Response(requestOptions: options, statusCode: 404),
    );
  }
}
