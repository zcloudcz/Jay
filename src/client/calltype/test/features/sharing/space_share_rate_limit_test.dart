import 'package:calltype/features/sharing/share_target_scan.dart';
import 'package:calltype/features/sharing/share_page.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'dart:convert';
import 'package:calltype/features/sharing/share_target_policy.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import '../../helpers/fake_multi_device_server.dart';
import '../spaces/space_node.dart';
import '../profile/profile_api_test.dart' show Adapter;

const owner = 'a0000000-0000-4000-8000-000000000001';

class LimitedSpaceApi extends FakeSpaceApi {
  LimitedSpaceApi(super.server, super.device);
  bool limited = false;
  @override
  Future<SpaceDto> getSpace(String id) {
    if (limited) throw const SpaceApiException(429, 'rate_limited', {}, '7');
    return super.getSpace(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  test(
    'Dio spaces errors retain Retry-After for the permission retry',
    () async {
      final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
        ..httpClientAdapter = Adapter(
          (_, _) async => ResponseBody.fromString(
            '{"code":"rate_limited"}',
            429,
            headers: {
              'retry-after': ['7'],
              Headers.contentTypeHeader: ['application/json'],
            },
          ),
        );
      final api = DioSpaceApi(ApiClient(baseUrl: 'http://unused', dio: dio));
      await expectLater(
        api.getSpace('space'),
        throwsA(
          isA<SpaceApiException>()
              .having((e) => e.status, 'status', 429)
              .having((e) => e.retryAfter, 'retryAfter', '7'),
        ),
      );
    },
  );

  test(
    'production permission path propagates 429 and a resumed scan refreshes failed evidence',
    () async {
      final server = FakeMultiDeviceServer();
      final node = await SpaceNode.create(server, owner);
      final api = LimitedSpaceApi(server.spaceServer, owner);
      node.apiOverride = () => api;
      await node.start(withInbox: false);
      try {
        final space = await node.spaces.createSpace(
          name: 'Space',
          defaultChannelName: 'general',
        );
        final cached = (await node.spaces.loadDetail(space))!;
        final group = cached.channels.single.groupId;
        final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
          ..httpClientAdapter = Adapter((request, _) async {
            final Object body;
            if (request.path == '/groups/$group') {
              body = {
                'groupId': group,
                'space': {'spaceId': space, 'archived': false},
              };
            } else if (request.path == '/groups/$group/members') {
              body = [
                {'deviceId': owner, 'role': 'admin'},
              ];
            } else {
              throw StateError('Unexpected endpoint: ${request.path}');
            }
            return ResponseBody.fromString(
              jsonEncode(body),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          });
        final policy = ShareTargetPolicy.forSession(
          database: node.db,
          api: ApiClient(baseUrl: 'http://unused', dio: dio),
          directory: () => node.directory,
          isBlocked: (_) => false,
          spaces: node.spaces,
        );
        api.limited = true;
        expect(
          (await node.spaces.loadDetail(space))!.fresh,
          isFalse,
          reason: 'display refresh may retain stale history',
        );
        final scan = policy.chooserCheck(() {});
        await expectLater(
          scan(group),
          throwsA(
            isA<DioException>()
                .having((e) => e.response?.statusCode, 'status', 429)
                .having(
                  (e) => e.response?.headers.value('retry-after'),
                  'retryAfter',
                  '7',
                ),
          ),
        );
        api.limited = false;
        expect(
          await scan(group),
          isTrue,
          reason: 'failed cached Future must not poison the rest of the scan',
        );
        final gate = ShareGate()
          ..identity = owner
          ..onboarded = true
          ..unlocked = true
          ..resumed = true;
        final lease = gate.capture();
        final check = policy.chooserCheck(lease.check);
        final attempts = <String>[];
        api.limited = true;
        final chooser = ShareTargetScan<String>(
          lease,
          () async => ['first', group, 'last'],
          (id) async {
            attempts.add(id);
            if (id == group && !await check(id)) return null;
            return ShareTarget(id, id);
          },
          wait: (delay) async {
            expect(delay, const Duration(seconds: 7));
            api.limited = false;
          },
        );
        expect((await chooser.resume().toList()).map((t) => t.id), [
          'first',
          group,
          'last',
        ]);
        expect(attempts, ['first', group, group, 'last']);
      } finally {
        await node.close();
        await server.close();
        await node.device.close();
      }
    },
  );
}
