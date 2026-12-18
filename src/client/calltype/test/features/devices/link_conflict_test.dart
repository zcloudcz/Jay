import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/features/devices/devices_screen.dart';
import 'package:calltype/features/devices/link_code.dart';
import 'package:calltype/features/devices/link_controllers.dart';
import 'package:calltype_core/crypto/device_list.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';

class _ConflictApi extends FakeDeviceApi {
  _ConflictApi(super.server, this.code);
  final String code;
  bool attempted = false;

  @override
  Future<void> putDeviceList(
    String primaryDeviceId, {
    required String payload,
    required String signature,
  }) async {
    attempted = true;
    final request = RequestOptions(
      path: '/devices/$primaryDeviceId/device-list',
    );
    throw DioException.badResponse(
      statusCode: 409,
      requestOptions: request,
      response: Response(
        requestOptions: request,
        statusCode: 409,
        data: {'code': code, 'groupId': 'private-group-id'},
      ),
    );
  }
}

void main() {
  for (final (code, message) in [
    ('companion_last_admin', l10nEn.devicesLinkLastAdmin),
    ('business_conversation_required', l10nEn.devicesLinkBusinessGroup),
    ('group_device_limit', l10nEn.groupDeviceLimit),
    ('device_list_member_conflict', l10nEn.devicesLinkFailed),
  ]) {
    testWidgets('link dialog explains $code after consent', (tester) async {
      final server = FakeMultiDeviceServer();
      final api = _ConflictApi(server, code);
      late PrimaryLinkController controller;
      await tester.runAsync(() async {
        driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
        final phone = await TestDevice.create(
          'a0000000-0000-4000-8000-000000000001',
        );
        final web = await TestDevice.create(
          'a0000000-0000-4000-8000-000000000002',
        );
        server
          ..add(phone)
          ..add(web);
        addTearDown(phone.close);
        addTearDown(web.close);
        addTearDown(server.close);
        final hub = server.hubs[phone.id] = FakeHubClient(server, phone.id);
        final devices = DeviceService(
          database: phone.db,
          apiClient: api,
          keyManager: phone.keys,
          sessionManager: phone.sessions,
          signalRClient: hub,
        );
        addTearDown(devices.dispose);
        await devices.open(phone.id);
        controller = PrimaryLinkController(
          devices: devices,
          apiClient: api,
          signalRClient: hub,
        );
        addTearDown(controller.dispose);
        final bundle = await web.keys.getSignedIdentityBundle();
        final consent = await signDeviceLinkConsent(
          companionSigningKey: await web.keys.getSigningKeyPair(),
          primaryDeviceId: phone.id,
          companionDeviceId: web.id,
        );
        controller.addListener(() {
          if (controller.state == PrimaryLinkState.waitingForConsent) {
            hub.consents.add({'deviceId': web.id, 'consentSig': consent});
          }
        });
        await controller.link(
          LinkCode(
            web.id,
            linkFingerprint(bundle['identityKey']!, bundle['signingKey']!),
          ).toString(),
        );
      });
      expect(api.attempted, isTrue);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: controller,
          child: localizedApp(
            home: const PrimaryLinkDialog(handle: 'CT-PHON-E001'),
          ),
        ),
      );
      expect(find.text(message), findsOneWidget);
      expect(
        find.text(l10nEn.devicesLinkGroupRecovery(l10nEn.linkShowGroups)),
        code == 'device_list_member_conflict' ? findsNothing : findsOneWidget,
      );
      if (message != l10nEn.devicesLinkFailed) {
        expect(find.text(l10nEn.devicesLinkFailed), findsNothing);
      }
      expect(find.textContaining('private-group-id'), findsNothing);
    });
  }
}
