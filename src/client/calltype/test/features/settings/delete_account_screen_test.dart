import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:calltype/features/settings/account_deletion.dart';
import 'package:calltype/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _Companion extends ChangeNotifier implements DeviceService {
  @override
  bool get isCompanion => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Deletion extends Fake implements AccountDeletionService {
  final attempts = <(String?, bool)>[];

  @override
  Future<void> deleteEverything({
    String? passphrase,
    bool force = false,
  }) async {
    attempts.add((passphrase, force));
    if (!force) {
      throw const AccountDeletionException(
        AccountDeletionError.keysNotHandedOver,
      );
    }
  }
}

void main() {
  testWidgets(
    'only Delete anyway skips key handover and keeps the passphrase',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        'ct_user_handle': 'CT-ABCD-EFGH',
        'ct_account_id': 'account',
      });
      final service = _Deletion();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<DeviceService>(create: (_) => _Companion()),
            Provider.value(value: SecureStorage()),
            Provider<AccountDeletionService>.value(value: service),
          ],
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: DeleteAccountScreen(reauth: (_) async => true),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> press(String label) async {
        final button = find.text(label);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      expect(
        find.textContaining('Your other devices stay linked'),
        findsOneWidget,
      );
      expect(find.textContaining('account and cloud backups'), findsOneWidget);
      expect(find.textContaining('your identity CT-ABCD-EFGH'), findsNothing);
      await press('Continue');
      await tester.enterText(
        find.byKey(const ValueKey('delete-account-handle')),
        'CT-ABCD-EFGH',
      );
      await tester.enterText(
        find.byKey(const ValueKey('delete-account-passphrase')),
        'secret',
      );
      await tester.pumpAndSettle();
      expect(find.text('Delete anyway'), findsNothing);
      await press('Delete');
      await tester.scrollUntilVisible(
        find.text('Delete anyway'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.textContaining('may lose access to those spaces'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(FilledButton, 'Delete anyway'),
        findsOneWidget,
      );
      await press('Retry');
      await press('Delete anyway');
      expect(service.attempts, [
        ('secret', false),
        ('secret', false),
        ('secret', true),
      ]);
      expect(find.text('Delete anyway'), findsNothing);
    },
  );
}
