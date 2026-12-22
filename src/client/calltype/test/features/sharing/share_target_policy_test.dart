import 'dart:convert';

import 'package:calltype/features/sharing/share_target_policy.dart';
import 'package:calltype/features/spaces/space_models.dart';
import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart' show SpaceKeyState;
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';
import '../profile/profile_api_test.dart' show Adapter;

const self = 'a0000000-0000-4000-8000-000000000001';
const peer = 'b0000000-0000-4000-8000-000000000001';

SpaceDetail detail({
  bool fresh = true,
  bool rekey = false,
  bool member = true,
  bool archived = false,
  String? name = 'Channel',
  SpaceKeyState key = SpaceKeyState.ready,
}) => SpaceDetail(
  spaceId: 'space',
  role: 'member',
  keyState: key,
  settings: const SpaceSettings(),
  channels: [
    SpaceChannelRow(
      groupId: 'group',
      visibility: 'private',
      isMember: member,
      archived: archived,
      rekeyPending: rekey,
      name: name,
    ),
  ],
  people: const [],
  bots: const [],
  capacity: const SpaceCapacity(members: 1, devices: 1, channels: 1),
  fresh: fresh,
  state: const SpaceState(name: 'Space'),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late TestDevice device;
  late ShareTargetPolicy policy;
  late Map<String, dynamic> group;
  late List<String> members;
  late List<String> blocked;
  late bool localBlocked;
  late bool fail;
  int blockReads = 0;
  SpaceDetail? loaded;
  late List<String> requestedSpaces;

  setUp(() async {
    device = await TestDevice.create(self);
    group = {};
    members = [self, peer];
    blocked = [];
    localBlocked = false;
    fail = false;
    requestedSpaces = [];
    loaded = detail();
    final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
      ..httpClientAdapter = Adapter((request, _) async {
        if (fail) return ResponseBody.fromString('', 503);
        Object body;
        if (request.path == '/blocks') {
          blockReads++;
          body = {
            'blocks': [
              for (final id in blocked) {'deviceId': id},
            ],
          };
        } else if (request.path == '/groups/group') {
          body = group;
        } else if (request.path == '/groups/group/members') {
          body = [
            for (final id in members) {'deviceId': id, 'role': 'member'},
          ];
        } else {
          throw StateError('Unexpected endpoint');
        }
        return ResponseBody.fromString(
          jsonEncode(body),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });
    policy = ShareTargetPolicy(
      database: device.db,
      api: ApiClient(baseUrl: 'http://unused', dio: dio),
      directory: () => device.directory,
      isBlocked: (_) => localBlocked,
      loadSpace: (id) async {
        requestedSpaces.add(id);
        return loaded;
      },
    );
    await device.db
        .into(device.db.conversations)
        .insert(ConversationsCompanion.insert(id: peer, type: 'direct'));
    await device.db
        .into(device.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'group', type: 'group'));
  });
  tearDown(() => device.close());

  test(
    'a chooser scan shares block evidence, send rechecks, and lock invalidates a scan',
    () async {
      blockReads = 0;
      var active = true;
      final check = policy.chooserCheck(() {
        if (!active) throw StateError('closed');
      });
      expect(await check(peer), isTrue);
      expect(await check(peer), isTrue);
      expect(blockReads, 1);
      blocked = [peer];
      expect(await policy.allows(peer), isFalse);
      expect(blockReads, 2);
      active = false;
      await expectLater(check(peer), throwsStateError);
    },
  );

  test(
    'direct target requires existing conversation and live unblocked identity',
    () async {
      expect(await policy.allows(peer), isTrue);
      expect(await policy.allows('missing'), isFalse);
      blocked = [peer];
      expect(await policy.allows(peer), isFalse);
      blocked = [];
      localBlocked = true;
      expect(await policy.allows(peer), isFalse);
      localBlocked = false;
      await device.db
          .into(device.db.backupState)
          .insert(BackupStateCompanion.insert(key: 'block:$peer', value: '{}'));
      expect(await policy.allows(peer), isFalse);
    },
  );

  test('group requires current self membership and network evidence', () async {
    expect(await policy.allows('group'), isTrue);
    members = [peer];
    expect(await policy.allows('group'), isFalse);
    members = [self, peer];
    fail = true;
    expect(await policy.allows('group'), isFalse);
    expect(await policy.allows(peer), isFalse);
  });

  test(
    'moved group consults fresh space channel policy, never retained history',
    () async {
      group = {
        'space': {'spaceId': 'space', 'archived': false},
      };
      expect(await policy.allows('group'), isTrue);
      expect(requestedSpaces, ['space']);
      for (final snapshot in [
        detail(fresh: false),
        detail(member: false),
        detail(archived: true),
        detail(rekey: true),
        detail(name: null),
      ]) {
        loaded = snapshot;
        expect(await policy.allows('group'), isFalse);
      }
      loaded = null;
      expect(await policy.allows('group'), isFalse);
      loaded = detail();
      group = {
        'space': {'spaceId': 'space', 'archived': true},
      };
      expect(await policy.allows('group'), isFalse);
    },
  );

  test('public feed is not a writable share conversation', () async {
    await device.db
        .into(device.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'feed', type: 'channel'));
    expect(await policy.allows('feed'), isFalse);
  });
}
