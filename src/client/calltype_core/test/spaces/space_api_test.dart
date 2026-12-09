// DioSpaceApi wire shapes (arch-spaces-channels.md 3.2) and the capability
// directory (A20 full list, A21 cache of at most 10 minutes).

import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.answer);
  final (int, Object?) Function(String method, String path) answer;
  final requests = <({String method, String path, Object? data})>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add((
      method: options.method,
      path: options.path,
      data: options.data,
    ));
    final (status, body) = answer(options.method, options.path);
    return ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

(SpaceApi, _Adapter) _api((int, Object?) Function(String, String) answer) {
  final adapter = _Adapter(answer);
  final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
    ..httpClientAdapter = adapter;
  return (ApiClient(baseUrl: 'https://api.test', dio: dio).spaces, adapter);
}

const _space = '6d0c0000-0000-4000-8000-000000000001';
const _channel = '91aa0000-0000-4000-8000-000000000002';
const _owner = '8a1d0000-0000-4000-8000-000000000003';
final _b32 = base64Encode(Uint8List(32));
final _b64 = base64Encode(Uint8List(64));

void main() {
  test('GET /spaces/{id} parses the SpaceDto of the contract', () async {
    final (api, adapter) = _api(
      (_, _) => (
        200,
        {
          'spaceId': _space.toUpperCase(),
          'role': 'admin',
          'keyEpoch': 2,
          'rekeyPending': false,
          'rekeyPendingSince': null,
          'memberVersion': 41,
          'deviceCount': 19,
          'defaultChannelId': _channel,
          'key': {
            'epoch': 2,
            'commitment': _b32,
            'signature': _b64,
            'signer': _owner,
            'signerRole': 'owner',
          },
          'settings': {
            'membersCanCreateChannels': true,
            'membersCanInvite': false,
            'canvasEdit': 'members',
            'botsEditCanvas': true,
          },
          'members': [
            {
              'deviceId': _owner,
              'role': 'owner',
              'joinedAt': '2026-12-09T10:00:00Z',
              'userHandle': 'CT-AB12-CD34',
              'displayName': 'Martin',
              'isBot': false,
            },
          ],
          'channels': [
            {
              'groupId': _channel,
              'visibility': 'open',
              'archived': false,
              'isMember': true,
              'memberCount': 7,
              'deviceCount': 19,
              'keyEpoch': 0,
              'rekeyPending': false,
              'key': null,
              'createdBy': _owner,
              'managers': [_owner],
              'botDeviceIds': <String>[],
              'state': {
                'version': 3,
                'keyKind': 'o',
                'keyEpoch': 2,
                'updatedBy': _owner,
                'authorRole': 'manager',
                'updatedAt': '2026-12-09T10:00:00Z',
              },
              'canvas': null,
              'topic': null,
            },
          ],
          'blobs': {
            'state': {
              'version': 5,
              'keyKind': 's',
              'keyEpoch': 2,
              'updatedBy': _owner,
              'authorRole': 'admin',
              'updatedAt': '2026-12-09T10:00:00Z',
            },
            'canvas': null,
          },
        },
      ),
    );
    final s = await api.getSpace(_space);
    expect(adapter.requests.single.path, '/spaces/$_space');
    expect(s.spaceId, _space, reason: 'ids are lower-cased');
    expect(s.key!.signerRole, 'owner');
    expect(s.key!.commitment, hasLength(32));
    expect(s.settings.canvasEdit, 'members');
    expect(s.settings.botsEditCanvas, isTrue);
    expect(s.member(_owner)!.displayName, 'Martin');
    expect(s.channel(_channel)!.state!.version, 3);
    expect(s.channel(_channel)!.managers, [_owner]);
    expect(s.state!.authorRole, 'admin');
    expect(s.canvas, isNull);
  });

  test('requests carry the contract bodies', () async {
    final (api, adapter) = _api(
      (method, path) => switch (path) {
        '/spaces' => (201, {'memberVersion': 1}),
        '/devices/capabilities/query' => (
          200,
          {
            _owner.toUpperCase(): ['spaces1'],
          },
        ),
        _ => (204, null),
      },
    );
    await api.createSpace(
      spaceId: _space,
      defaultChannelId: _channel,
      key: KeyProofDto(commitment: Uint8List(32), signature: Uint8List(64)),
      state: [1, 2],
      defaultChannelState: [3],
    );
    expect(adapter.requests.last.data, {
      'spaceId': _space,
      'defaultChannelId': _channel,
      'key': {'commitment': _b32, 'signature': _b64},
      'state': base64Encode([1, 2]),
      'defaultChannelState': base64Encode([3]),
    });
    await api.commitRekey(
      _space,
      'r1',
      memberVersion: 7,
      invites: {
        'i1': [9],
      },
    );
    expect(adapter.requests.last.path, '/spaces/$_space/rekey/r1/commit');
    expect(adapter.requests.last.data, {
      'memberVersion': 7,
      'invites': [
        {
          'inviteId': 'i1',
          'wrappedKey': base64Encode([9]),
        },
      ],
    });
    await api.putCapabilities(_owner, ['spaces1']);
    expect(adapter.requests.last.method, 'PUT');
    expect(adapter.requests.last.data, {
      'capabilities': ['spaces1'],
    });
    expect(await api.queryCapabilities([_owner]), {
      _owner: ['spaces1'],
    });
  });

  test('errors map to SpaceApiException with code and extras; no_blob is '
      'null', () async {
    final (api, _) = _api(
      (method, path) => path.endsWith('/canvas')
          ? (404, {'error': 'no_blob', 'code': 'no_blob'})
          : (
              409,
              {
                'error': 'membership_changed',
                'code': 'membership_changed',
                'memberVersion': 9,
              },
            ),
    );
    expect(await api.getBlob(_space, _space, 'canvas'), isNull);
    await expectLater(
      api.commitRekey(_space, 'r', memberVersion: 1),
      throwsA(
        isA<SpaceApiException>()
            .having((e) => e.status, 'status', 409)
            .having((e) => e.code, 'code', 'membership_changed')
            .having((e) => e.body['memberVersion'], 'memberVersion', 9),
      ),
    );
  });

  test('capabilities: the full list is published, answers are cached for '
      'at most 10 minutes', () async {
    var now = DateTime.utc(2026, 12, 9, 10);
    var queries = 0;
    final (api, adapter) = _api((method, path) {
      if (path == '/devices/capabilities/query') {
        queries++;
        return (
          200,
          {
            _owner: ['spaces1', 'canvas1'],
          },
        );
      }
      return (204, null);
    });
    final caps = CapabilityDirectory(api: api, now: () => now);
    await caps.publish(_owner, ['threads1', 'spaces1', 'spaces1']);
    expect(adapter.requests.single.data, {
      'capabilities': ['spaces1', 'threads1'],
    });
    expect(await caps.withCapability([_owner, _channel], capabilitySpaces), [
      _owner,
    ]);
    now = now.add(const Duration(minutes: 9));
    await caps.of([_owner]);
    expect(queries, 1);
    now = now.add(const Duration(minutes: 2));
    await caps.of([_owner]);
    expect(queries, 2);
  });
}
