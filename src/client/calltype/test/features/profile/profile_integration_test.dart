import 'dart:async';
import 'dart:convert';
import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/profile/profile_inbox.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype/features/profile/profile_types.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import '../../helpers/test_device.dart';

const aliceId = 'a0000000-0000-4000-8000-000000000001';
const bobId = 'b0000000-0000-4000-8000-000000000001';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late TestDevice alice;
  late TestDevice bob;
  late MessageInboxService inbox;
  late ProfileStore store;
  late List<String> acks;
  var seq = 0;
  setUp(() async {
    alice = await TestDevice.create(aliceId);
    bob = await TestDevice.create(bobId);
    store = ProfileStore.of(bob.db, secrets: bob.secureStorage);
    acks = [];
    inbox = MessageInboxService(
      database: bob.db,
      sessionManager: bob.sessions,
      directory: () => bob.directory,
      incomingMessages: const Stream.empty(),
      acknowledge: (sender, id) async => acks.add(id),
    );
    await alice.sessions.initiateSession(bob.id, await bob.keyBundle());
  });
  tearDown(() async {
    await inbox.dispose();
    await alice.close();
    await bob.close();
  });

  Future<Map<String, dynamic>> delivery(
    String type,
    String body, {
    String? groupId,
  }) async {
    final id = 'profile-${seq++}';
    final envelope = await alice.sessions.encryptMessage(
      bob.id,
      jsonEncode({
        'v': 1,
        'id': id,
        'groupId': groupId,
        'type': type,
        'body': body,
        'createdAt': DateTime.utc(2026).toIso8601String(),
      }),
    );
    return {
      'senderId': alice.id,
      'messageId': id,
      'groupId': groupId,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
    };
  }

  test(
    'real encrypted profile control commits once without chats or unread',
    () async {
      final data = await delivery(
        profileType,
        const ProfileGrant(version: 3).encode(),
      );
      expect((await inbox.process(data)).result, InboxResult.handled);
      expect((await store.record(aliceId))!.grant.version, 3);
      expect((await inbox.process(data)).result, InboxResult.duplicate);
      expect(acks, [data['messageId'], data['messageId']]);
      expect(await bob.db.select(bob.db.messages).get(), isEmpty);
      expect(await bob.db.select(bob.db.conversations).get(), isEmpty);
      expect(await bob.db.select(bob.db.contacts).get(), isEmpty);
      expect(
        (await inbox.process(
          await delivery(profileType, const ProfileGrant(version: 2).encode()),
        )).result,
        InboxResult.handled,
      );
      expect((await store.record(aliceId))!.grant.version, 3);
    },
  );

  test(
    'group, malformed and non-own profile-sync controls are acked and ignored',
    () async {
      for (final data in [
        await delivery(
          profileType,
          const ProfileGrant(version: 8).encode(),
          groupId: 'group',
        ),
        await delivery(profileType, '{bad'),
        await delivery(
          profileSyncType,
          jsonEncode({
            'v': 1,
            'records': [
              {
                'owner': aliceId,
                'grant': const ProfileGrant(version: 9).toJson(),
              },
            ],
          }),
        ),
      ]) {
        expect((await inbox.process(data)).result, InboxResult.handled);
      }
      expect(await store.record(aliceId), isNull);
      expect(acks, hasLength(3));
    },
  );

  test(
    'blocked sender is not imported even when delivery predates the block',
    () async {
      await bob.db
          .into(bob.db.backupState)
          .insert(
            BackupStateCompanion.insert(key: 'block:$aliceId', value: '{}'),
          );
      expect(
        (await inbox.process(
          await delivery(profileType, const ProfileGrant(version: 1).encode()),
        )).result,
        InboxResult.handled,
      );
      expect(await store.record(aliceId), isNull);
    },
  );

  test(
    'authenticated own snapshot carries peer grants, direct peer cannot name owner',
    () async {
      final snapshot = jsonEncode({
        'v': 1,
        'records': [
          {'owner': aliceId, 'grant': const ProfileGrant(version: 3).toJson()},
          {'owner': bobId, 'grant': const ProfileGrant(version: 4).toJson()},
        ],
      });
      await bob.db.transaction(
        () => applyProfileControl(
          db: bob.db,
          type: profileSyncType,
          body: snapshot,
          senderIdentity: bobId,
          own: true,
          groupId: null,
        ),
      );
      expect((await store.record(aliceId))!.grant.version, 3);
      expect((await store.record(bobId))!.grant.version, 4);
      await store.wipe();
      await applyProfileControl(
        db: bob.db,
        type: profileType,
        body: jsonEncode({
          'owner': bobId,
          ...const ProfileGrant(version: 5).toJson(),
        }),
        senderIdentity: aliceId,
        own: false,
        groupId: null,
      );
      expect(await store.record(bobId), isNull);
      expect((await store.record(aliceId))!.grant.version, 5);
    },
  );

  test(
    'real backup and history importer wrap profiles, skip bad rows and keep newer removal',
    () async {
      final source = ProfileStore.of(alice.db, secrets: alice.secureStorage);
      await source.accept(
        aliceId,
        const ProfileRecord(ProfileGrant(version: 2)),
      );
      await source.accept(bobId, const ProfileRecord(ProfileGrant(version: 1)));
      await source.write('pending:$aliceId', {'doNot': 'export'});
      final backup = jsonDecode(jsonEncode(await buildBackupData(alice.db)));
      expect(jsonEncode(backup[profileBackupKey]), isNot(contains('pending')));
      await store.accept(bobId, const ProfileRecord(ProfileGrant(version: 7)));
      (backup[profileBackupKey]['records'] as List).add({
        'owner': 'bad',
        'grant': null,
      });
      await importBackup(bob.db, backup, mergeContacts: true);
      expect((await store.record(aliceId))!.grant.version, 2);
      expect((await store.record(bobId))!.grant.version, 7);
      final withoutProfiles = Map<String, dynamic>.from(backup)
        ..remove(profileBackupKey);
      await importBackup(bob.db, withoutProfiles);
      expect((await store.record(bobId))!.grant.version, 7);
    },
  );
}
