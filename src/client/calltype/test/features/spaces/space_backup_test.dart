// Backup and history transfer sections of spaces (package S09,
// arch-spaces-channels.md section 4): additive `spaces`, `spaceKeys`
// (current only), `spaceInvites` and the channel columns of conversations,
// imported leniently; wipe and resetForLinking clear every space row.

import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/features/spaces/space_control_queue.dart';
import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

const spaceId = '50000000-0000-4000-8000-000000000001';
const goneSpaceId = '50000000-0000-4000-8000-000000000002';
const channelId = '60000000-0000-4000-8000-000000000001';
const privateId = '60000000-0000-4000-8000-000000000002';
const inviteId = '70000000-0000-4000-8000-000000000001';

Uint8List bytes(int v) => Uint8List.fromList(List.filled(32, v));

/// A device that is in one space (two channels, keys in every status, an
/// invite it created) and remembers one it was removed from.
Future<void> seed(AppDatabase db) async {
  final at = DateTime.utc(2026, 12, 9, 10);
  await db
      .into(db.spaces)
      .insert(
        SpacesCompanion.insert(
          id: spaceId,
          role: 'owner',
          keyEpoch: const Value(2),
          memberVersion: const Value(7),
          rekeyPending: const Value(true),
          defaultChannelId: const Value(channelId),
          stateVersion: const Value(3),
          stateJson: Value(
            jsonEncode(const SpaceState(name: 'Jay dev', emoji: '🚀').toJson()),
          ),
          settingsJson: const Value('{"membersCanInvite":true}'),
          sortOrder: const Value(2),
          memberCount: const Value(4),
          joinedAt: Value(at),
        ),
      );
  await db
      .into(db.spaces)
      .insert(
        SpacesCompanion.insert(
          id: goneSpaceId,
          role: 'member',
          deleted: const Value(true),
        ),
      );
  await db
      .into(db.spaceMembers)
      .insert(
        SpaceMembersCompanion.insert(
          spaceId: spaceId,
          deviceId: 'bob',
          role: 'member',
          userHandle: 'CT-BOB0-0001',
        ),
      );
  for (final (id, visibility) in [
    (channelId, 'open'),
    (privateId, 'private'),
  ]) {
    await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: id,
            type: 'group',
            title: Value(id == channelId ? 'general' : 'board'),
            spaceId: const Value(spaceId),
            channelVisibility: Value(visibility),
            channelStateVersion: const Value(1),
            channelArchived: Value(id == privateId),
          ),
        );
  }
  Future<void> key(String scope, int epoch, String status, int v) => db
      .into(db.spaceKeys)
      .insert(
        SpaceKeysCompanion.insert(
          scopeId: scope,
          epoch: epoch,
          key: bytes(v),
          commitment: bytes(v + 100),
          status: Value(status),
          receivedAt: at,
        ),
      );
  await key(spaceId, 2, 'current', 1);
  await key(spaceId, 3, 'staged', 2);
  await key(spaceId, 1, 'previous', 3);
  await key(privateId, 1, 'current', 4);
  await key(privateId, 2, 'pending', 5);
  await db
      .into(db.spaceInvitesLocal)
      .insert(
        SpaceInvitesLocalCompanion.insert(
          inviteId: inviteId,
          spaceId: spaceId,
          secret: bytes(9),
          keyEpoch: 2,
          createdAt: at,
        ),
      );
  await db
      .into(db.spaceOutbox)
      .insert(
        SpaceOutboxCompanion.insert(
          id: 'op-1',
          spaceId: spaceId,
          kind: 'rotate',
          payload: '{}',
          createdAt: at,
        ),
      );
  await db
      .into(db.backupState)
      .insert(
        BackupStateCompanion.insert(
          key: '${spaceControlKeyPrefix}m-1',
          value: '{"type":"space-key"}',
        ),
      );
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('round trip: spaces, current keys, invites and channel columns are '
      'carried; staged, pending and previous keys, the roster, the outbox '
      'and queued key messages are not', () async {
    final source = await TestDevice.create('a');
    await seed(source.db);
    final data =
        jsonDecode(jsonEncode(await buildBackupData(source.db)))
            as Map<String, dynamic>;
    final keys = data['spaceKeys'] as List;
    expect(
      {for (final k in keys) '${k['scopeId']}/${k['epoch']}'},
      {'$spaceId/2', '$privateId/1'},
    );
    expect(
      [for (final s in data['spaces'] as List) s['id']],
      [spaceId],
      reason: 'a removed space is history only, its keys are gone',
    );
    expect(jsonEncode(data), isNot(contains('CT-BOB0-0001')));
    expect(jsonEncode(data), isNot(contains('op-1')));
    expect(jsonEncode(data), isNot(contains(spaceControlKeyPrefix)));

    final target = await TestDevice.create('b');
    await importBackup(target.db, data);
    final space = (await target.db.select(target.db.spaces).get()).single;
    expect(space.id, spaceId);
    expect(space.role, 'owner');
    expect(space.keyEpoch, 2);
    expect(space.stateVersion, 3);
    expect(SpaceState.fromJson(jsonDecode(space.stateJson!))!.name, 'Jay dev');
    expect(space.sortOrder, 2);
    expect(
      space.joinedAt!.isAtSameMomentAs(DateTime.utc(2026, 12, 9, 10)),
      isTrue,
    );
    expect(space.memberVersion, 0, reason: 'first sync refetches the roster');
    expect(space.rekeyPending, isFalse);
    final convs = {
      for (final c in await target.db.select(target.db.conversations).get())
        c.id: c,
    };
    expect(convs[channelId]!.spaceId, spaceId);
    expect(convs[channelId]!.channelVisibility, 'open');
    expect(convs[privateId]!.channelVisibility, 'private');
    expect(convs[privateId]!.channelArchived, isTrue);
    expect(convs[privateId]!.channelStateVersion, 1);
    final restoredKeys = await target.db.select(target.db.spaceKeys).get();
    expect(restoredKeys, hasLength(2));
    expect(restoredKeys.every((k) => k.status == 'current'), isTrue);
    expect(restoredKeys.firstWhere((k) => k.scopeId == spaceId).key, bytes(1));
    final invite =
        (await target.db.select(target.db.spaceInvitesLocal).get()).single;
    expect(invite.secret, bytes(9));
    expect(await target.db.select(target.db.spaceMembers).get(), isEmpty);

    // A second import (history transfer again) changes nothing.
    await importBackup(target.db, data, mergeContacts: true);
    expect(await target.db.select(target.db.spaceKeys).get(), hasLength(2));
    await source.close();
    await target.close();
  });

  test('lenient import: bad rows are skipped, a channel of a missing space '
      'stays in Home, an old backup without the sections restores', () async {
    final target = await TestDevice.create('b');
    await importBackup(target.db, {
      'version': 1,
      'contacts': [],
      'conversations': [
        {'id': channelId, 'type': 'group', 'title': 'x', 'spaceId': spaceId},
        {
          'id': privateId,
          'type': 'group',
          'title': 'y',
          'spaceId': goneSpaceId,
          'channelVisibility': 'weird',
          'channelStateVersion': -4,
        },
      ],
      'messages': [],
      'spaces': [
        {'id': 'not-a-uuid', 'role': 'owner'},
        {'id': goneSpaceId, 'role': 'king'},
        {'id': spaceId, 'role': 'member', 'stateJson': '{"v":1}'},
        42,
      ],
      'spaceKeys': [
        {'scopeId': spaceId, 'epoch': 1, 'key': 'AAAA', 'commitment': 'AAAA'},
        {
          'scopeId': goneSpaceId,
          'epoch': 1,
          'key': base64Encode(bytes(1)),
          'commitment': base64Encode(bytes(2)),
        },
        {
          'scopeId': spaceId,
          'epoch': 0,
          'key': base64Encode(bytes(1)),
          'commitment': base64Encode(bytes(2)),
        },
      ],
      'spaceInvites': [
        {'inviteId': inviteId, 'spaceId': spaceId, 'secret': 'bad'},
      ],
    });
    final space = (await target.db.select(target.db.spaces).get()).single;
    expect(space.id, spaceId);
    expect(space.stateJson, isNull, reason: 'invalid state is dropped');
    expect(space.stateVersion, 0);
    expect(await target.db.select(target.db.spaceKeys).get(), isEmpty);
    expect(await target.db.select(target.db.spaceInvitesLocal).get(), isEmpty);
    final convs = {
      for (final c in await target.db.select(target.db.conversations).get())
        c.id: c,
    };
    expect(convs[channelId]!.spaceId, spaceId);
    expect(convs[privateId]!.spaceId, isNull, reason: 'Home');

    final old = await TestDevice.create('c');
    await importBackup(old.db, {
      'version': 1,
      'contacts': [],
      'conversations': [
        {'id': 'g', 'type': 'group', 'title': 'Team'},
      ],
      'messages': [],
    });
    expect(
      (await old.db.select(old.db.conversations).get()).single.spaceId,
      isNull,
    );
    await target.close();
    await old.close();
  });

  // Review 16 of 1.5.0: the server accepted the creation and its answer
  // was lost. There is no space row yet, only the key and the outbox entry
  // that finishes the creation.
  test('resetForLinking refuses while a space creation is unfinished and '
      'keeps its key and outbox entry', () async {
    final server = FakeMultiDeviceServer();
    final device = await TestDevice.create(
      'a0000000-0000-4000-8000-00000000000a',
    );
    server.add(device);
    final service = await server.deviceServiceFor(device);
    await seed(device.db);
    final db = device.db;
    await db.delete(db.spaces).go();
    await db.delete(db.spaceOutbox).go();
    expect(await service.linkResetRefusal(), isNull);
    await db
        .into(db.spaceOutbox)
        .insert(
          SpaceOutboxCompanion.insert(
            id: 'op',
            spaceId: 's-new',
            kind: 'create',
            payload: '{}',
            createdAt: DateTime.now().toUtc(),
          ),
        );
    final keys = (await db.select(db.spaceKeys).get()).length;
    expect(keys, greaterThan(0));
    expect(await service.linkResetRefusal(), LinkResetRefusal.spaces);
    await expectLater(
      service.resetForLinking(),
      throwsA(
        isA<LinkResetRefused>().having(
          (e) => e.reason,
          'reason',
          LinkResetRefusal.spaces,
        ),
      ),
    );
    expect(await db.select(db.spaceKeys).get(), hasLength(keys));
    expect(await db.select(db.spaceOutbox).get(), hasLength(1));
    expect(await db.select(db.conversations).get(), isNotEmpty);

    // Another kind of entry is not a creation.
    await db
        .update(db.spaceOutbox)
        .write(const SpaceOutboxCompanion(kind: Value('rotate')));
    expect(await service.linkResetRefusal(), isNull);
    await device.close();
  });

  test(
    'resetForLinking refuses while the device is in a space and deletes '
    'nothing; after it left, every space row and queued key message goes',
    () async {
      final server = FakeMultiDeviceServer();
      final device = await TestDevice.create(
        'a0000000-0000-4000-8000-000000000009',
      );
      server.add(device);
      final service = await server.deviceServiceFor(device);
      await seed(device.db);
      final db = device.db;
      // Review 14 of 1.5.0: the server would refuse the link
      // (companion_has_spaces) AFTER the reset had deleted the keys.
      final keys = (await db.select(db.spaceKeys).get()).length;
      expect(keys, greaterThan(0));
      expect(await service.linkResetRefusal(), LinkResetRefusal.spaces);
      await expectLater(
        service.resetForLinking(),
        throwsA(
          isA<LinkResetRefused>().having(
            (e) => e.reason,
            'reason',
            LinkResetRefusal.spaces,
          ),
        ),
      );
      expect(await db.select(db.spaceKeys).get(), hasLength(keys));
      expect(await db.select(db.spaces).get(), isNotEmpty);
      expect(await db.select(db.conversations).get(), isNotEmpty);

      // The user left the spaces (the rows are tombstones now).
      await db
          .update(db.spaces)
          .write(const SpacesCompanion(deleted: Value(true)));
      expect(await service.linkResetRefusal(), isNull);
      await service.resetForLinking();
      expect(await db.select(db.spaces).get(), isEmpty);
      expect(await db.select(db.spaceMembers).get(), isEmpty);
      expect(await db.select(db.spaceKeys).get(), isEmpty);
      expect(await db.select(db.spaceInvitesLocal).get(), isEmpty);
      expect(await db.select(db.spaceOutbox).get(), isEmpty);
      expect(
        await (db.select(
          db.backupState,
        )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get(),
        isEmpty,
      );
      await server.close();
      await device.close();
    },
  );
}
