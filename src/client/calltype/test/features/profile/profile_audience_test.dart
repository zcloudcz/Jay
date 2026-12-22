import 'dart:convert';
import 'package:calltype/features/profile/profile_audience.dart';
import 'package:calltype/features/chat/chat_deletion.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import '../../helpers/test_device.dart';
import 'profile_api_test.dart' show Adapter;

const selfId = 'a0000000-0000-4000-8000-000000000001';
const contactId = 'b0000000-0000-4000-8000-000000000001';
const groupPeer = 'c0000000-0000-4000-8000-000000000001';
const spacePeer = 'd0000000-0000-4000-8000-000000000001';
const blockedId = 'e0000000-0000-4000-8000-000000000001';
const botId = 'f0000000-0000-4000-8000-000000000001';
const spaceId = 'a0000000-0000-4000-8000-000000000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  test(
    'cold discovery recovers a newly created or missed group without chat history',
    () async {
      final device = await TestDevice.create(selfId);
      addTearDown(device.close);
      var joined = true;
      var rosterReads = 0;
      final api = ApiClient(
        baseUrl: 'http://unused',
        dio: Dio(BaseOptions(baseUrl: 'http://unused'))
          ..httpClientAdapter = Adapter((request, _) async {
            final Object body;
            switch (request.path) {
              case '/groups':
                body = joined ? ['new-group'] : [];
              case '/groups/new-group/members':
                rosterReads++;
                body = [
                  if (joined) {'deviceId': selfId},
                  {'deviceId': groupPeer},
                ];
              case '/spaces':
                body = [];
              case '/blocks':
                body = {'blocks': []};
              default:
                throw StateError('Unexpected endpoint: ${request.path}');
            }
            return ResponseBody.fromString(
              jsonEncode(body),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }),
      );
      final audience = CurrentProfileAudience(
        device.db,
        api,
        () => device.directory,
      );
      expect(await audience.load(), {groupPeer});
      expect(await device.db.select(device.db.conversations).get(), isEmpty);
      expect(await device.db.select(device.db.messages).get(), isEmpty);
      // Reconstruct the audience just like reconnect/startup, without hub events.
      expect(
        await CurrentProfileAudience(
          device.db,
          api,
          () => device.directory,
        ).load(),
        {groupPeer},
      );
      joined = false;
      expect(await audience.load(), isEmpty);
      final before = rosterReads;
      expect(await audience.load(), isEmpty);
      expect(
        rosterReads,
        before,
        reason: 'departed discovery hints are discarded',
      );
    },
  );

  test(
    'live HTTP rosters and blocks control the actual audience without consuming prekeys',
    () async {
      final device = await TestDevice.create(selfId);
      addTearDown(device.close);
      for (final id in [contactId, botId]) {
        await device.db
            .into(device.db.contacts)
            .insert(
              ContactsCompanion.insert(
                deviceId: id,
                userHandle: id,
                isBot: Value(id == botId),
                identityKey: Uint8List(32),
                addedAt: DateTime.utc(2026),
              ),
            );
      }
      await device.db
          .into(device.db.conversations)
          .insert(ConversationsCompanion.insert(id: 'group', type: 'group'));
      await device.db
          .into(device.db.conversations)
          .insert(
            ConversationsCompanion.insert(id: 'left-group', type: 'group'),
          );
      var selfInGroup = true;
      var many = <String>[];
      var fail = false;
      final lookups = <String>[];
      final summary = {
        'spaceId': spaceId,
        'role': 'member',
        'keyEpoch': 1,
        'memberVersion': 1,
        'defaultChannelId': spaceId,
      };
      final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
        ..httpClientAdapter = Adapter((options, _) async {
          final path = options.path;
          lookups.add(path);
          Object body;
          var status = 200;
          if (path == '/groups') {
            body = [];
          } else if (path == '/groups/group/members') {
            if (fail) return ResponseBody.fromString('', 500);
            body = [
              if (selfInGroup) {'deviceId': selfId, 'isBot': false},
              {'deviceId': groupPeer, 'isBot': false},
              for (final id in many) {'deviceId': id, 'isBot': false},
              {'deviceId': botId, 'isBot': true},
              {'deviceId': blockedId, 'isBot': false},
            ];
          } else if (path == '/groups/left-group/members') {
            status = 403;
            body = {};
          } else if (path == '/spaces') {
            body = [summary];
          } else if (path == '/spaces/$spaceId') {
            body = {
              ...summary,
              'members': [
                for (final id in [selfId, spacePeer, blockedId])
                  {'deviceId': id, 'role': 'member', 'isBot': false},
              ],
            };
          } else if (path == '/blocks') {
            body = {
              'blocks': [
                {'deviceId': blockedId},
              ],
            };
          } else if (path.startsWith('/devices/') &&
              path.endsWith('/profile')) {
            body = {'isBot': path.contains(botId)};
          } else {
            throw StateError('Unexpected endpoint: $path');
          }
          return ResponseBody.fromString(
            jsonEncode(body),
            status,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });
      final audience = CurrentProfileAudience(
        device.db,
        ApiClient(baseUrl: 'http://unused', dio: dio),
        () => device.directory,
      );
      // Even deletion BEFORE the first audience pass must preserve discovery.
      await deleteConversationRows(device.db, 'group', deletedAt: 1);
      expect(
        await device.db.select(device.db.conversations).get(),
        hasLength(1),
      );
      expect(await audience.load(), {contactId, groupPeer, spacePeer});
      expect(lookups.where((p) => p.contains('key-bundle')), isEmpty);
      many = [
        for (var i = 1; i <= 100; i++)
          'c0000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
      ];
      lookups.clear();
      expect(await audience.load(), {contactId, groupPeer, spacePeer, ...many});
      expect(
        lookups,
        hasLength(6),
        reason: 'One roster request, not 100 profiles',
      );
      expect(lookups.where((p) => p.startsWith('/devices/')), isEmpty);
      // A transient roster failure must not discard the discovery hint.
      fail = true;
      await expectLater(audience.load(), throwsA(isA<DioException>()));
      fail = false;
      expect(await audience.load(), {contactId, groupPeer, spacePeer, ...many});
      many = [];
      selfInGroup = false;
      expect(await audience.load(), {contactId, spacePeer});
      lookups.clear();
      expect(await audience.load(), {contactId, spacePeer});
      expect(
        lookups.where((p) => p == '/groups/group/members'),
        isEmpty,
        reason: 'confirmed departure removes the independent hint',
      );
    },
  );
}
