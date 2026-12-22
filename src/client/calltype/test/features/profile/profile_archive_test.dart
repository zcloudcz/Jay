import 'dart:convert';
import 'dart:typed_data';
import 'package:drift/drift.dart' show Value;

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/profile/profile_archive.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Deliberately no Flutter binding or keychain fake: ordinary chat backups
  // must not acquire a new platform dependency when profiles are absent.
  test(
    'backup and restore without profiles need no platform binding',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db
          .into(db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: 'peer',
              userHandle: 'CT-PEER-TEST',
              identityKey: Uint8List(32),
              addedAt: DateTime.utc(2026),
              displayName: const Value('Saved contact'),
            ),
          );
      final archive = jsonDecode(jsonEncode(await buildBackupData(db)));
      expect(archive[profileBackupKey], {'v': 1, 'records': []});
      await importBackup(db, archive);
      expect(
        (await db.select(db.contacts).get()).single.displayName,
        'Saved contact',
      );
    },
  );

  test(
    'empty adoption section never looks up the local platform identity',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await importProfileArchive(db, {
        'v': 1,
        'ownIdentity': 'a0000000-0000-4000-8000-000000000001',
        'records': [],
      }, adoptOwn: true);
      expect(await db.select(db.backupState).get(), isEmpty);
    },
  );
}
