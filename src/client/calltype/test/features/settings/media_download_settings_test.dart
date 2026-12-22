import 'package:calltype/app/router.dart';
import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:calltype/features/media/media_auto_settings.dart';
import 'package:calltype/features/settings/media_download_settings_screen.dart';
import 'package:calltype/features/spaces/space_invite_screens.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';

class _Storage extends InMemorySecureStorage {
  @override
  Future<String?> getDeviceId() async => 'me';
  @override
  Future<String?> getDeviceSecret() async => 'test';
}

class _Calls extends ChangeNotifier implements WebRTCManager {
  @override
  bool get forceIceRelay => false;
  @override
  void setForceIceRelay(bool value) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'Settings tile opens media settings and persists caps and switches',
    (t) async {
      final router = createAppRouter(
        initialLocation: '/settings',
        inviteIntent: SpaceInviteIntent(),
      );
      addTearDown(router.dispose);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final settings = MediaAutoSettingsStore(db);
      await t.runAsync(settings.load);
      await t.pumpWidget(
        MultiProvider(
          providers: [
            Provider<SecureStorage>.value(value: _Storage()),
            ChangeNotifierProvider<WebRTCManager>(create: (_) => _Calls()),
            ChangeNotifierProvider.value(value: settings),
          ],
          child: localizedApp(router: router),
        ),
      );
      await t.pumpAndSettle();
      Future<void> tap(String text) async {
        await t.tap(find.text(text));
        await t.pumpAndSettle();
      }

      await tap(l10nEn.settingsMedia);
      expect(find.byType(MediaDownloadSettingsScreen), findsOneWidget);
      await tap(l10nEn.mediaLimit(5));
      expect(settings.global.image, 5 * 1024 * 1024);
      await tap(l10nEn.mediaAutoImages);
      expect(settings.global.image, 0);
      await tap(l10nEn.mediaAutoImages);
      await tap(l10nEn.mediaAutoVoice);
      await tap(l10nEn.mediaStrangers);
      final restored = MediaAutoSettingsStore(db);
      await t.runAsync(restored.load);
      expect(restored.global.image, 5 * 1024 * 1024);
      expect(restored.global.voice, 0);
      expect(restored.global.strangers, isTrue);
      await t.pumpWidget(const SizedBox());
      settings.dispose();
      restored.dispose();
      await t.runAsync(db.close);
    },
  );
}
