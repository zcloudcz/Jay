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
  for (final (locale, passphrase) in [('en', 'secret'), ('cs', null)]) {
    testWidgets('only Delete anyway skips key handover in $locale', (
      tester,
    ) async {
      FlutterSecureStorage.setMockInitialValues({
        'ct_user_handle': 'CT-ABCD-EFGH',
        if (passphrase != null) 'ct_account_id': 'account',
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
            locale: Locale(locale),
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

      final strings = AppLocalizations.of(
        tester.element(find.byType(DeleteAccountScreen)),
      );
      if (locale == 'en') {
        expect(
          find.textContaining('Your other devices stay linked'),
          findsOneWidget,
        );
        expect(
          find.textContaining('account and cloud backups'),
          findsOneWidget,
        );
        expect(find.textContaining('your identity CT-ABCD-EFGH'), findsNothing);
      }
      await press(strings.deleteAccountContinue);
      await tester.enterText(
        find.byKey(const ValueKey('delete-account-handle')),
        'CT-ABCD-EFGH',
      );
      final phraseField = find.byKey(
        const ValueKey('delete-account-passphrase'),
      );
      if (passphrase != null) {
        await tester.enterText(phraseField, passphrase);
      } else {
        expect(phraseField, findsNothing);
      }
      await tester.pumpAndSettle();
      expect(find.text(strings.deleteAccountAnyway), findsNothing);
      await press(strings.commonDelete);
      await tester.scrollUntilVisible(
        find.text(strings.deleteAccountAnyway),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.textContaining(
          locale == 'cs'
              ? 'můžete o tyto prostory přijít'
              : 'may lose access to those spaces',
        ),
        findsOneWidget,
      );
      final forceButton = find.widgetWithText(
        FilledButton,
        strings.deleteAccountAnyway,
      );
      expect(
        tester
            .widget<FilledButton>(forceButton)
            .style
            ?.backgroundColor
            ?.resolve({}),
        Theme.of(tester.element(forceButton)).colorScheme.error,
      );
      expect(
        find.widgetWithText(OutlinedButton, strings.commonRetry),
        findsOneWidget,
      );
      await press(locale == 'cs' ? 'Zkusit znovu' : 'Retry');
      await press(locale == 'cs' ? 'Smazat přesto' : 'Delete anyway');
      expect(service.attempts, [
        (passphrase, false),
        (passphrase, false),
        (passphrase, true),
      ]);
      expect(find.text(strings.deleteAccountAnyway), findsNothing);
    });
  }
}
