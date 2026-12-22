import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/features/settings/identity_screen.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/profile/profile_api.dart';
import 'package:calltype/features/profile/profile_editor.dart';
import 'package:calltype/features/profile/profile_image.dart';
import 'package:calltype/features/profile/profile_service.dart';
import 'package:calltype/features/profile/profile_types.dart';
import 'package:calltype/shared/widgets/avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:provider/provider.dart';
import '../../helpers/localized_app.dart';

class _Directory implements DeviceDirectory {
  @override
  String get selfIdentityId => 'primary';
  @override
  Future<String> identityOf(String deviceId) async => selfIdentityId;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Companion extends ChangeNotifier implements DeviceService {
  @override
  final DeviceDirectory directory = _Directory();
  @override
  bool get isOpen => true;
  @override
  bool get isCompanion => true;
  @override
  Future<String?> linkedPrimaryHandle() async => 'CT-MAIN-0001';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Profiles extends ChangeNotifier implements ProfileService {
  Uint8List? bytes;
  bool pending = false;
  bool conflict = false;
  bool offline = false;
  int reads = 0, sets = 0;
  Completer<void>? refreshed;
  @override
  String Function() get self =>
      () => 'primary';
  @override
  Future<ProfileRecord?> own() async {
    refreshed?.complete();
    refreshed = null;
    return bytes == null
        ? null
        : ProfileRecord(ProfileGrant(version: 1, avatarId: 'id'));
  }

  @override
  Future<Uint8List?> photo(String id) async {
    expect(id, self());
    reads++;
    return bytes;
  }

  @override
  Future<bool> hasPending() async => pending;
  @override
  Future<void> setPhoto(Uint8List input, {ProfileGrant? expected}) async {
    sets++;
    if (conflict) throw ProfileConflict();
    if (offline) {
      pending = true;
      throw StateError('offline');
    }
    bytes = input;
    notifyListeners();
  }

  @override
  Future<void> removePhoto() async {
    bytes = null;
    notifyListeners();
  }

  @override
  Future<void> discardPending() async => pending = false;
  @override
  Future<void> retryPending() async => pending = false;
  void publish(Uint8List? data) {
    bytes = data;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final image = img.Image(width: 80, height: 40);
  img.fillRect(
    image,
    x1: 0,
    x2: 39,
    y1: 0,
    y2: 39,
    color: img.ColorRgb8(255, 0, 0),
  );
  img.fillRect(
    image,
    x1: 40,
    x2: 79,
    y1: 0,
    y2: 39,
    color: img.ColorRgb8(0, 0, 255),
  );
  final input = img.encodeJpg(image);
  testWidgets(
    'a companion can edit the primary photo and remove it from identity settings',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({'ct_device_id': 'companion'});
      final profiles = _Profiles()..bytes = input;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider.value(value: SecureStorage()),
            ChangeNotifierProvider<DeviceService>.value(value: _Companion()),
            ChangeNotifierProvider<ProfileService>.value(value: profiles),
          ],
          child: localizedApp(home: const IdentityScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfileEditor>(find.byType(ProfileEditor)).identityId,
        'primary',
      );
      expect(find.text(l10nEn.chatAttachPhoto), findsOneWidget);
      await tester.tap(find.text(l10nEn.chatPhotoPreviewRemove));
      await tester.pumpAndSettle();
      expect(profiles.bytes, isNull);
      expect(find.byType(TextField), findsNothing);
    },
  );
  test('square crop respects EXIF rotation, zoom and clamped edges', () {
    final rotated = img.encodeJpg(
      img.Image.from(image)..exif.imageIfd.orientation = 6,
    );
    final preview = img.decodeJpg(profilePreview(rotated))!;
    expect((preview.width, preview.height), (40, 80));
    for (final y in [-1.0, 2.0]) {
      final result = img.decodeJpg(cropProfileImage((rotated, .5, y, 2)))!;
      expect((result.width, result.height), (512, 512));
      final p = result.getPixel(256, 256);
      expect(p.r > p.b, y < 0);
    }
    expect(
      () => profilePreview(Uint8List(16 * 1024 * 1024 + 1)),
      throwsFormatException,
    );
  });

  testWidgets(
    'selection is private until Save, cancel, change, conflict and remove',
    (tester) async {
      final service = _Profiles();
      await tester.pumpWidget(
        ChangeNotifierProvider<ProfileService>.value(
          value: service,
          child: localizedApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ProfileEditor(
                  identityId: 'primary',
                  name: 'Nick',
                  pick: () async => PickedMedia.bytes('pick.jpg', input),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('N'), findsOneWidget);
      Future<void> action(String label) async {
        final button = tester.widget<ButtonStyleButton>(
          find
              .ancestor(
                of: find.text(label),
                matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
              )
              .first,
        );
        await tester.runAsync(() async {
          final ready = service.refreshed = Completer<void>();
          button.onPressed!();
          await ready.future.timeout(const Duration(seconds: 10));
        });
        await tester.pump();
        await tester.pump();
      }

      await action(l10nEn.chatAttachPhoto);
      expect(service.sets, 0);
      await tester.tap(find.text(l10nEn.commonCancel));
      await tester.pump();
      expect(service.sets, 0);
      await action(l10nEn.chatAttachPhoto);
      await action(l10nEn.commonSave);
      expect(validProfileJpeg(service.bytes!), isTrue);
      final original = service.bytes;
      await action(l10nEn.chatAttachPhoto);
      service.offline = true;
      await action(l10nEn.commonSave);
      expect(find.text(l10nEn.profilePending), findsOneWidget);
      expect(find.text(l10nEn.profileFailed), findsOneWidget);
      expect(service.bytes, same(original));
      await action(l10nEn.shareDiscard);
      service.offline = false;
      await action(l10nEn.chatAttachPhoto);
      service.conflict = true;
      await action(l10nEn.commonSave);
      expect(find.text(l10nEn.profileConflict), findsOneWidget);
      expect(service.bytes, same(original));
      await action(l10nEn.chatPhotoPreviewRemove);
      expect(service.bytes, isNull);
      expect(find.text('N'), findsOneWidget);
    },
  );

  for (final retry in [true, false]) {
    testWidgets(
      'pending edit blocks conflicting actions until ${retry ? "retry" : "discard"}',
      (tester) async {
        final service = _Profiles()..pending = true;
        await tester.pumpWidget(
          ChangeNotifierProvider<ProfileService>.value(
            value: service,
            child: localizedApp(
              home: const Scaffold(
                body: ProfileEditor(identityId: 'primary', name: 'Nick'),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text(l10nEn.chatAttachPhoto), findsNothing);
        await tester.tap(
          find.text(retry ? l10nEn.commonRetry : l10nEn.shareDiscard),
        );
        await tester.pumpAndSettle();
        expect(find.text(l10nEn.chatAttachPhoto), findsOneWidget);
      },
    );
  }
  testWidgets(
    'live avatar keeps nickname, memoizes, returns to initials on removal',
    (tester) async {
      final service = _Profiles();
      Widget row() => ChangeNotifierProvider<ProfileService>.value(
        value: service,
        child: localizedApp(
          home: Scaffold(
            body: UserAvatar(name: 'Buddy', identityId: 'primary'),
          ),
        ),
      );
      await tester.pumpWidget(row());
      await tester.pumpWidget(row());
      expect(service.reads, 1);
      service.publish(input);
      await tester.pump();
      await tester.pump();
      expect(find.byType(Image), findsOneWidget);
      expect(find.bySemanticsLabel('Buddy'), findsOneWidget);
      service.publish(null);
      await tester.pump();
      await tester.pump();
      expect(find.text('B'), findsOneWidget);
    },
  );
}
