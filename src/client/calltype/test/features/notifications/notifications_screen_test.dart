import 'package:calltype/features/notifications/full_screen_prompt.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:calltype/core/auth/app_lock.dart';
import 'package:calltype/core/network/push_service.dart';
import 'package:calltype/features/calls/call_ring.dart';
import 'package:calltype/features/notifications/local_notifier.dart';
import 'package:calltype/features/notifications/notification_service.dart';
import 'package:calltype/features/notifications/notifications_screen.dart';
import 'package:calltype_core/network/group_dtos.dart' show MuteMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';
import 'fake_notifications.dart';

/// Settings > Notifications against the fake platform layer.
void main() {
  Future<NotificationHarness> pump(
    WidgetTester tester, {
    FakeNotifier? notifier,
    FakePushProvider? provider,
    Widget child = const NotificationsScreen(),
    Locale locale = const Locale('en'),
    String? deviceId = 'dev-1',
  }) async {
    final h = NotificationHarness(
      notifier: notifier,
      provider: provider,
      deviceId: deviceId,
    );
    await h.service.start();
    await tester.pumpWidget(
      ChangeNotifierProvider<NotificationService>.value(
        value: h.service,
        child: localizedApp(home: child, locale: locale),
      ),
    );
    await tester.pumpAndSettle();
    return h;
  }

  for (final hasPin in [false, true]) {
    testWidgets(
      'preview explanation follows app PIN ($hasPin) with previews on and off',
      (tester) async {
        final h = await pump(
          tester,
          child: Provider<AppLock>.value(
            value: _TestLock(hasPin),
            child: const NotificationsScreen(),
          ),
        );
        for (final previews in [true, false]) {
          expect(h.service.previews, previews);
          expect(
            find.text(l10nEn.notificationsPreviewPin),
            hasPin ? findsOneWidget : findsNothing,
          );
          expect(
            find.text(l10nEn.notificationsPreviewSubtitle),
            hasPin ? findsNothing : findsOneWidget,
          );
          if (previews) {
            await tester.tap(find.text(l10nEn.notificationsPreview));
            await tester.pumpAndSettle();
          }
        }
      },
    );
  }

  testWidgets('defaults: on, previews on; switches persist', (tester) async {
    final h = await pump(tester, provider: FakePushProvider());
    expect(find.text(l10nEn.settingsNotifications), findsOneWidget);
    final switches = tester
        .widgetList<SwitchListTile>(find.byType(SwitchListTile))
        .toList();
    expect(switches.map((s) => s.value), [true, true]);

    await tester.tap(find.text(l10nEn.notificationsPreview));
    await tester.pumpAndSettle();
    expect(h.service.previews, isFalse);
    expect(h.prefs.values['ct_notifications_previews'], 'false');

    await tester.tap(find.text(l10nEn.notificationsEnable));
    await tester.pumpAndSettle();
    expect(h.service.enabled, isFalse);
    expect(find.text(l10nEn.notificationsStateOff), findsOneWidget);
    // Preview switch is disabled while notifications are off.
    final preview = tester
        .widgetList<SwitchListTile>(find.byType(SwitchListTile))
        .last;
    expect(preview.onChanged, isNull);
  });

  testWidgets('status: active once the push token is registered', (
    tester,
  ) async {
    // Opening the screen re-reads the permission and registers when allowed.
    final h = await pump(tester, provider: FakePushProvider());
    expect(find.text(l10nEn.notificationsStateActive), findsOneWidget);
    expect(find.text(l10nEn.notificationsPushStandard), findsOneWidget);
    expect(find.text(l10nEn.notificationsPushPrivacy), findsNothing);
    expect(h.api.calls, ['PUT dev-1 fcm tok cs']);
  });

  testWidgets('status: push pending while the device has no id yet', (
    tester,
  ) async {
    await pump(tester, provider: FakePushProvider(), deviceId: null);
    expect(find.text(l10nEn.notificationsStatePushPending), findsOneWidget);
  });

  testWidgets('desktop shows "while running" only', (tester) async {
    await pump(tester);
    expect(find.text(l10nEn.notificationsStateLocalOnly), findsOneWidget);
    expect(find.text(l10nEn.notificationsPushNone), findsOneWidget);
  });

  testWidgets('denied permission: explanation and an Allow button', (
    tester,
  ) async {
    final notifier = FakeNotifier(
      current: NotifierPermission.notDetermined,
      answer: NotifierPermission.denied,
      needsGesture: true,
    );
    await pump(tester, notifier: notifier);
    expect(
      find.text(l10nEn.notificationsStatePermissionRequired),
      findsOneWidget,
    );

    await tester.tap(find.text(l10nEn.notificationsAllow));
    await tester.pumpAndSettle();
    expect(notifier.prompts, 1);
    expect(
      find.text(l10nEn.notificationsStatePermissionDenied),
      findsOneWidget,
    );
  });

  testWidgets('test notification: shown, or a snackbar when it cannot be', (
    tester,
  ) async {
    final h = await pump(tester);
    await tester.tap(find.text(l10nEn.notificationsTest));
    await tester.pumpAndSettle();
    expect(h.notifier.shown, hasLength(1));

    h.notifier.current = NotifierPermission.denied;
    await h.service.refreshPermission();
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10nEn.notificationsTest));
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.notificationsTestFailed), findsOneWidget);
  });

  testWidgets('web banner: visible until answered, Not now hides it', (
    tester,
  ) async {
    final h = await pump(
      tester,
      notifier: FakeNotifier(
        current: NotifierPermission.notDetermined,
        needsGesture: true,
      ),
      child: const Scaffold(body: NotificationPermissionBanner()),
    );
    expect(find.text(l10nEn.notificationsBannerText), findsOneWidget);

    await tester.tap(find.text(l10nEn.notificationsBannerDismiss));
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.notificationsBannerText), findsNothing);
    expect(h.service.showPermissionBanner, isFalse);
  });

  testWidgets('banner is absent on mobile and without the service', (
    tester,
  ) async {
    await pump(
      tester,
      notifier: FakeNotifier(current: NotifierPermission.notDetermined),
      child: const Scaffold(body: NotificationPermissionBanner()),
    );
    expect(find.text(l10nEn.notificationsBannerText), findsNothing);

    await tester.pumpWidget(
      localizedApp(home: const Scaffold(body: NotificationPermissionBanner())),
    );
    expect(find.byType(MaterialBanner), findsNothing);
  });

  for (final open in [true, false]) {
    testWidgets('full-screen prompt remembers the choice (open: $open)', (
      tester,
    ) async {
      final access = FakeFullScreenAccess()..allowed = false;
      final h = NotificationHarness();
      await h.service.start();
      await h.service.setEnabled(false);
      final db = (await tester.runAsync(() async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        await db.select(db.backupState).get();
        return db;
      }))!;
      addTearDown(db.close);
      Future<void> mount() async {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider.value(value: db),
              Provider<FullScreenIntentAccess?>.value(value: access),
              ChangeNotifierProvider.value(value: h.service),
            ],
            child: localizedApp(home: FullScreenPrompt(key: UniqueKey())),
          ),
        );
        await tester.pumpAndSettle();
      }

      await mount();
      expect(find.byType(AlertDialog), findsNothing);
      await h.service.setEnabled(true);
      await tester.pumpAndSettle();
      expect(find.text(l10nEn.callsPermission), findsOneWidget);
      await tester.tap(find.text(
        open ? l10nEn.callsOpenSettings : l10nEn.notificationsBannerDismiss,
      ));
      await tester.pumpAndSettle();
      expect(access.requests, open ? 1 : 0);
      await mount();
      expect(find.byType(AlertDialog), findsNothing);
    });
  }

  testWidgets('Bluetooth hint opens app settings and refreshes on resume', (
    tester,
  ) async {
    const channel = MethodChannel('jay/call_settings');
    var missing = true;
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return call.method == 'needsBluetoothPermission' ? missing : null;
    });
    await pump(
      tester,
      child: Provider<FullScreenIntentAccess?>.value(
        value: FakeFullScreenAccess(),
        child: const NotificationsScreen(),
      ),
    );
    final hint = find.text(l10nEn.callsBluetoothPermission);
    expect(calls, ['needsBluetoothPermission']);
    await tester.ensureVisible(hint);
    await tester.tap(hint);
    await tester.pumpAndSettle();
    expect(calls.last, 'openAppSettings');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    missing = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls.last, 'needsBluetoothPermission');
    expect(hint, findsNothing);
  });

  testWidgets('Android 14+: a missing full-screen call permission shows a '
      'row that opens the system setting', (tester) async {
    final access = FakeFullScreenAccess()..allowed = false;
    final h = NotificationHarness(provider: FakePushProvider());
    await h.service.start();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<NotificationService>.value(value: h.service),
          Provider<FullScreenIntentAccess?>.value(value: access),
        ],
        child: localizedApp(home: const NotificationsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.notificationsFullScreenTitle), findsOneWidget);

    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    expect(find.text(l10nEn.callsBattery), findsOneWidget);
    access.allowed = true;
    await tester.tap(find.text(l10nEn.notificationsFullScreenTitle));
    await tester.pumpAndSettle();
    expect(access.requests, 1);
    expect(find.text(l10nEn.notificationsFullScreenTitle), findsNothing);
  });

  testWidgets('the full-screen row is absent when allowed or not Android', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text(l10nEn.notificationsFullScreenTitle), findsNothing);
  });

  testWidgets('alert and VoIP transport are independent and update live', (
    tester,
  ) async {
    final service = _MixedTransportService();
    addTearDown(service.dispose);
    await service.start();
    await tester.pumpWidget(
      ChangeNotifierProvider<NotificationService>.value(
        value: service,
        child: localizedApp(home: const NotificationsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.notificationsPushStandard), findsOneWidget);
    expect(find.text(l10nEn.notificationsPushSealed), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text(l10nEn.notificationsPushPrivacy),
      150,
    );
    expect(find.text(l10nEn.notificationsPushPrivacy), findsOneWidget);
    service.invalidateVoip();
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.notificationsPushPrivacy), findsNothing);
    expect(find.text(l10nEn.notificationsPushSealed), findsNothing);
  });

  testWidgets('renders in Czech and right-to-left Arabic', (tester) async {
    await pump(tester, locale: const Locale('cs'));
    expect(find.text('Oznámení'), findsOneWidget);
    expect(find.text('Push upozornění'), findsOneWidget);
    await pump(tester, locale: const Locale('ar'));
    expect(find.text('تنبيهات الدفع'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class FakeFullScreenAccess implements FullScreenIntentAccess {
  bool allowed = true;
  int requests = 0;
  @override
  Future<bool> canUseFullScreenIntent() async => allowed;
  @override
  Future<void> requestFullScreenIntent() async => requests++;
}

class _MixedTransportService extends NotificationService {
  _MixedTransportService()
    : super(
        notifier: FakeNotifier(),
        prefs: MemoryPrefs(),
        strings: () => l10nEn,
        directory: FakeDirectory(),
        currentPath: () => null,
        appFocused: () => true,
        openRoute: (_) {},
        muteOf: (_) => MuteMode.off,
      );

  @override
  PushTransport get pushTransport => PushTransport.standard;
  @override
  PushTransport voipTransport = PushTransport.sealed;
  @override
  bool get hasVoipPush => true;

  void invalidateVoip() {
    voipTransport = PushTransport.none;
    notifyListeners();
  }
}

class _TestLock extends AppLock {
  _TestLock(this.enabled);
  final bool enabled;

  @override
  Future<bool> isEnabled() async => enabled;
}
