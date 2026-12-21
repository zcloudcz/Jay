// LiveMemberNames (spec 2026-12-21-call-ring-fix-and-bug-report, S3): the
// one resolver every member label reads follows the contacts table.

import 'package:calltype/shared/models/member_names.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('nickname > profile name > handle, and every change of a contact '
      'notifies', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final names = LiveMemberNames(db);
    addTearDown(names.dispose);
    var changes = 0;
    names.addListener(() => changes++);

    Future<void> until(bool Function() done) async {
      final limit = DateTime.now().add(const Duration(seconds: 5));
      while (!done() && DateTime.now().isBefore(limit)) {
        await pumpEventQueue();
      }
      expect(done(), isTrue);
    }

    await until(() => names.loaded);
    String title() => names.title(
      identityId: 'BOB',
      profileName: 'Bob Profile',
      handle: 'CT-B000-0000',
    );
    expect(title(), 'Bob Profile');
    expect(
      names.title(identityId: 'bob', profileName: ' ', handle: 'CT-B000-0000'),
      'CT-B000-0000',
    );

    // Synced from the phone after the screen was built.
    await db
        .into(db.contacts)
        .insert(
          ContactsCompanion.insert(
            deviceId: 'bob',
            userHandle: 'CT-B000-0000',
            displayName: const Value('Bobby'),
            identityKey: Uint8List(0),
            addedAt: DateTime.utc(2026, 12, 21),
          ),
        );
    await until(() => title() == 'Bobby');
    expect(names.nickname('bob'), 'Bobby');
    final before = changes;

    await (db.update(db.contacts)..where((c) => c.deviceId.equals('bob')))
        .write(const ContactsCompanion(displayName: Value('Robert')));
    await until(() => title() == 'Robert');
    expect(changes, greaterThan(before));

    await db.delete(db.contacts).go();
    await until(() => title() == 'Bob Profile');
  });
}
