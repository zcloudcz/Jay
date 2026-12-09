import 'package:calltype/app/router.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:calltype/features/onboarding/onboarding_screen.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_invite_screens.dart';
import 'package:calltype_core/messaging/space_invite.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../features/spaces/space_screens_test.dart' show ScreenSpaces;
import '../helpers/localized_app.dart';

class _Storage extends SecureStorage {
  _Storage(this.registered);
  bool registered;

  @override
  Future<String?> getDeviceId() async => registered ? 'phone' : null;
  @override
  Future<String?> getDeviceSecret() async => registered ? 'credential' : null;
  @override
  Future<String?> read(String key) async => null;
}

void main() {
  testWidgets('browser invite opens preview at a secret-free location', (
    tester,
  ) async {
    final link = SpaceInviteLink.generate();
    final fake = ScreenSpaces();
    final router = createAppRouter(
      initialLocation: '/join/${link.inviteId}#${link.encodedSecret}',
      inviteIntent: SpaceInviteIntent(),
    );
    addTearDown(fake.dispose);
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<SecureStorage>.value(value: _Storage(true)),
          ChangeNotifierProvider<SpaceController>.value(value: fake),
        ],
        child: localizedApp(router: router),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      router.routeInformationProvider.value.uri.toString(),
      '/join/${link.inviteId}',
    );
    expect(find.text('Studio'), findsOneWidget);
    expect(find.text(l10nEn.spaceInvitedBy('Pat')), findsOneWidget);
  });

  testWidgets(
    'native invite survives first-run routing and resumes after registration',
    (tester) async {
      final link = SpaceInviteLink.generate();
      final storage = _Storage(false);
      final fake = ScreenSpaces();
      final router = createAppRouter(
        initialLocation: link.toAppUri(),
        inviteIntent: SpaceInviteIntent(),
      );
      addTearDown(fake.dispose);
      addTearDown(router.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<SecureStorage>.value(value: storage),
            Provider(create: (_) => ApiClient(baseUrl: 'http://localhost')),
            ChangeNotifierProvider<SpaceController>.value(value: fake),
          ],
          child: localizedApp(router: router),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingScreen), findsOneWidget);
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/onboarding',
      );

      storage.registered = true;
      router.go('/chats');
      await tester.pumpAndSettle();

      expect(find.text('Studio'), findsOneWidget);
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/join/${link.inviteId}',
      );
    },
  );

  testWidgets(
    'malformed join links never show the fragment in the error page',
    (tester) async {
      final fake = ScreenSpaces();
      final router = createAppRouter(
        initialLocation: '/join/bad-id#private-fragment',
        inviteIntent: SpaceInviteIntent(),
      );
      addTearDown(fake.dispose);
      addTearDown(router.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<SecureStorage>.value(value: _Storage(true)),
            ChangeNotifierProvider<SpaceController>.value(value: fake),
          ],
          child: localizedApp(router: router, locale: const Locale('ar')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/join/invalid',
      );
      expect(find.textContaining('private-fragment'), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
