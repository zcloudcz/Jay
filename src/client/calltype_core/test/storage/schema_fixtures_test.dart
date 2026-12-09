// The schema floor fixtures (package S03) and their helper: every supported
// schema version opens at its version with the full data set, and today's
// upgrade chain keeps contacts (bots included), groups, topics and messages.
// Package S07 adds the migration to the next version on top of these.

import 'dart:convert';
import 'dart:io';

import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../fixtures/schema/schema_fixtures.dart';

typedef Ids = SchemaFixtureIds;

Set<String> dumpTables(int version) {
  final dump =
      jsonDecode(
            File(
              '${schemaFixturesDir().path}/drift/drift_schema_v$version.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  return {
    for (final e in dump['entities'] as List)
      if (e['type'] == 'table') (e['data'] as Map)['name'] as String,
  };
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  test('a fixture exists for every version from 1 up to 10', () {
    expect(schemaFixtureVersions, List.generate(10, (i) => i + 1));
    for (final v in schemaFixtureVersions) {
      final dir = schemaFixturesDir().path;
      expect(File('$dir/drift/drift_schema_v$v.json').existsSync(), isTrue);
      expect(File('$dir/data_v$v.sql').existsSync(), isTrue);
      expect(File('$dir/generated/schema_v$v.dart').existsSync(), isTrue);
    }
  });

  test('the upgrade chain starts at the oldest fixture', () {
    // A version below the oldest fixture would be an upgrade path no test
    // covers; database.dart's chain starts at 1.
    expect(schemaFixtureVersions.first, 1);
  });

  for (final version in schemaFixtureVersions) {
    group('schema v$version', () {
      test('opens at its version with that version\'s tables', () async {
        final schema = await openSchemaFixture(version);
        final raw = schema.rawDatabase;
        expect(raw.select('PRAGMA user_version').single.values.single, version);
        final tables = {
          for (final row in raw.select(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name NOT LIKE 'sqlite_%'",
          ))
            row['name'] as String,
        };
        expect(tables, dumpTables(version));
        raw.close();
      });

      test(
        'holds the data set: a bot, a group with its topic, messages',
        () async {
          final schema = await openSchemaFixture(version);
          final raw = schema.rawDatabase;
          final contacts = raw.select(
            'SELECT * FROM contacts ORDER BY added_at',
          );
          expect(contacts.map((r) => r['device_id']), [Ids.alice, Ids.bot]);
          if (version >= 2) {
            expect(contacts.map((r) => r['is_bot']), [0, 1]);
          } else {
            expect(contacts.first.keys, isNot(contains('is_bot')));
          }
          final group = raw.select('SELECT * FROM conversations WHERE id = ?', [
            Ids.group,
          ]).single;
          expect(group['type'], 'group');
          expect(group['title'], Ids.groupTitle);
          expect(
            raw
                .select('SELECT id FROM messages ORDER BY id')
                .map((r) => r['id']),
            Ids.messageIds,
          );
          expect(
            raw.select('SELECT sender_id FROM messages WHERE id = ?', [
              'm-3',
            ]).single['sender_id'],
            Ids.bot,
          );
          expect(
            raw.select('SELECT value FROM backup_state WHERE key = ?', [
              Ids.topicKey,
            ]),
            hasLength(1),
          );
          raw.close();
        },
      );

      test('today\'s AppDatabase upgrades it and keeps every row', () async {
        final schema = await openSchemaFixture(version);
        final db = AppDatabase(schema.newConnection());
        try {
          // The first query runs the migration from [version].
          final contacts = await (db.select(
            db.contacts,
          )..orderBy([(c) => OrderingTerm(expression: c.addedAt)])).get();
          final raw = schema.rawDatabase;
          expect(
            raw.select('PRAGMA user_version').single.values.single,
            db.schemaVersion,
          );
          expect(contacts.map((c) => c.deviceId), [Ids.alice, Ids.bot]);
          expect(contacts.last.displayName, 'Helper bot');
          // Before v2 there was no flag: the bot is an ordinary contact
          // until the next contact sync or bot lookup marks it.
          expect(contacts.last.isBot, version >= 2);
          final group = await (db.select(
            db.conversations,
          )..where((c) => c.id.equals(Ids.group))).getSingle();
          expect(group.title, Ids.groupTitle);
          expect(group.unreadCount, 2);
          final messages = await (db.select(
            db.messages,
          )..orderBy([(m) => OrderingTerm(expression: m.id)])).get();
          expect(messages.map((m) => m.id), Ids.messageIds);
          expect(messages[2].senderId, Ids.bot);
          expect(messages[2].body, 'Build is green.');
          expect(messages[2].replyToId, version >= 4 ? 'm-2' : null);
          final topic = await (db.select(
            db.backupState,
          )..where((s) => s.key.equals(Ids.topicKey))).getSingle();
          expect(jsonDecode(topic.value)['topic'], 'Ship 1.1');
          if (version >= 8) {
            expect(await db.select(db.messageReactions).get(), hasLength(1));
          }
          if (version >= 9) {
            expect(await db.select(db.messagePins).get(), hasLength(1));
          }
          // The upgraded tables equal a fresh install of the current
          // version (drift's own schema comparison). drift/ holds a dump
          // of the current version also before it ships with a data
          // fixture (schema 11, package S07).
          await schemaFixtureVerifier().migrateAndValidate(
            db,
            db.schemaVersion,
          );
        } finally {
          await db.close();
        }
      });
    });
  }

  test(
    'writeSchemaFixtureFile writes a database file at its version',
    () async {
      final dir = await Directory.systemTemp.createTemp('schema-fixture-');
      try {
        final file = await writeSchemaFixtureFile(5, '${dir.path}/v5.sqlite');
        final db = AppDatabase(NativeDatabase(file));
        final contacts = await db.select(db.contacts).get();
        expect(contacts, hasLength(2));
        expect(db.schemaVersion, greaterThanOrEqualTo(5));
        await db.close();
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
}
