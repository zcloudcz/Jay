// Package S07 of the spaces work: the drift migration to schema 11 from
// every supported schema (S03 fixtures), row by row, and the failure rules
// (README "Migration of existing data", AC-A11): one transaction, a typed
// MigrationFailure, and the old file left intact after an injected error,
// a real SQLite error, a downgrade, a broken file and a killed process.
// Also the Buzz regression "upgrade silently loses agents".

import 'dart:convert';
import 'dart:io';

import 'package:calltype_core/storage/database.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import '../fixtures/schema/schema_fixtures.dart';

typedef Ids = SchemaFixtureIds;

const _target = AppDatabase.currentSchemaVersion;

/// Tables and columns schema 11 adds, with the value an old row must get.
const _newConversationColumns = {
  'space_id': null,
  'channel_visibility': null,
  'channel_archived': 0,
  'channel_state_version': 0,
  'thread_unread_count': 0,
};
const _newMessageColumns = {'thread_root_id': null};
const _newTables = {
  'spaces',
  'space_members',
  'space_keys',
  'space_invites_local',
  'space_outbox',
  'threads',
  'canvases',
  'canvas_versions',
};
const _newIndexes = {
  'conversations_space',
  'messages_conversation_created',
  'messages_conversation_thread_created',
  'threads_conversation_activity',
};

/// Every step a migration from [from] runs, in order.
List<String> _stepsFrom(int from) => [
  for (var v = from + 1; v <= _target; v++) migrationStepFor(v),
  migrationStepCommit,
];

class _InjectedFailure implements Exception {}

Set<String> _dumpTables(int version) {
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

Set<String> _tablesOf(sqlite.Database raw) => {
  for (final row in raw.select(
    "SELECT name FROM sqlite_master WHERE type = 'table' "
    "AND name NOT LIKE 'sqlite_%'",
  ))
    row['name'] as String,
};

Set<String> _indexesOf(sqlite.Database raw) => {
  for (final row in raw.select(
    "SELECT name FROM sqlite_master WHERE type = 'index' "
    "AND name NOT LIKE 'sqlite_%'",
  ))
    row['name'] as String,
};

int _userVersion(sqlite.Database raw) =>
    raw.select('PRAGMA user_version').single.values.single as int;

/// Every row of every table, as plain maps, in a stable order.
Map<String, List<Map<String, Object?>>> _snapshot(sqlite.Database raw) {
  return {
    for (final table in _tablesOf(raw).toList()..sort())
      table: [
        for (final row in raw.select('SELECT * FROM "$table" ORDER BY rowid'))
          {for (final key in row.keys) key: row[key]},
      ],
  };
}

String _sha(File file) => sha256.convert(file.readAsBytesSync()).toString();

/// Directory listing (names only), to prove nothing was created next to
/// the database (no second store, no leftover journal).
Set<String> _listing(Directory dir) => {
  for (final e in dir.listSync()) e.uri.pathSegments.lastWhere((s) => s != ''),
};

/// Opens [file] read-write WITHOUT drift (no migration). Opening read-write
/// also rolls back a hot journal, exactly like the next app start would.
T _withRaw<T>(File file, T Function(sqlite.Database raw) body) {
  final raw = sqlite.sqlite3.open(file.path);
  try {
    return body(raw);
  } finally {
    raw.close();
  }
}

/// The file holds exactly the fixture at [version]: version, tables, rows.
void _expectOldFile(
  File file,
  int version,
  Map<String, List<Map<String, Object?>>> before,
) {
  _withRaw(file, (raw) {
    expect(_userVersion(raw), version);
    expect(_tablesOf(raw), _dumpTables(version));
    expect(_indexesOf(raw), isEmpty);
    expect(_snapshot(raw), before);
  });
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('schema11-');
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('the schema is 11 and its dump matches the code', () async {
    expect(_target, 11);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    expect(db.schemaVersion, 11);
    // drift_schema_v11.json is the reference for every upgrade below.
    await schemaFixtureVerifier().migrateAndValidate(db, 11);
    expect(_dumpTables(11), containsAll(_newTables));
  });

  for (final version in schemaFixtureVersions) {
    group('from schema v$version', () {
      test(
        'keeps every row unchanged and adds the schema 11 objects',
        () async {
          final schema = await openSchemaFixture(version);
          final raw = schema.rawDatabase;
          final before = _snapshot(raw);
          final opened = await AppDatabase.open(schema.newConnection());
          expect(opened, isA<AppDatabaseOpened>());
          final db = (opened as AppDatabaseOpened).database;
          try {
            expect(_userVersion(raw), 11);
            expect(_tablesOf(raw), _dumpTables(11));
            expect(_indexesOf(raw), _newIndexes);
            final after = _snapshot(raw);
            // Row by row: every row of every old table is still there, in the
            // same order, with every old column unchanged.
            for (final table in before.keys) {
              final oldRows = before[table]!;
              final newRows = after[table]!;
              expect(newRows, hasLength(oldRows.length), reason: table);
              for (var i = 0; i < oldRows.length; i++) {
                for (final column in oldRows[i].keys) {
                  expect(
                    newRows[i][column],
                    oldRows[i][column],
                    reason: '$table row $i column $column',
                  );
                }
              }
            }
            // The new columns take their neutral value: no conversation is
            // moved into a space, no message into a thread.
            for (final row in after['conversations']!) {
              for (final e in _newConversationColumns.entries) {
                expect(row[e.key], e.value, reason: 'conversations.${e.key}');
              }
            }
            for (final row in after['messages']!) {
              for (final e in _newMessageColumns.entries) {
                expect(row[e.key], e.value, reason: 'messages.${e.key}');
              }
            }
            for (final table in _newTables) {
              expect(after[table], isEmpty, reason: table);
            }
            // drift's own comparison with a fresh install of schema 11.
            await schemaFixtureVerifier().migrateAndValidate(db, 11);
          } finally {
            await db.close();
          }
        },
      );

      test('Buzz regression: agents, groups and topics survive', () async {
        final schema = await openSchemaFixture(version);
        final opened = await AppDatabase.open(schema.newConnection());
        final db = (opened as AppDatabaseOpened).database;
        try {
          final bot = await (db.select(
            db.contacts,
          )..where((c) => c.deviceId.equals(Ids.bot))).getSingle();
          expect(bot.userHandle, Ids.botHandle);
          expect(bot.displayName, 'Helper bot');
          // Before v2 there was no flag; the contact itself must survive.
          expect(bot.isBot, version >= 2);
          final group = await (db.select(
            db.conversations,
          )..where((c) => c.id.equals(Ids.group))).getSingle();
          expect(group.type, 'group');
          expect(group.title, Ids.groupTitle);
          expect(group.spaceId, isNull);
          // The bot is a member of the group as the sender of its messages.
          final fromBot =
              await (db.select(db.messages)..where(
                    (m) =>
                        m.conversationId.equals(Ids.group) &
                        m.senderId.equals(Ids.bot),
                  ))
                  .get();
          expect(fromBot.single.body, 'Build is green.');
          expect(fromBot.single.threadRootId, isNull);
          final topic = await (db.select(
            db.backupState,
          )..where((s) => s.key.equals(Ids.topicKey))).getSingle();
          expect(jsonDecode(topic.value)['topic'], 'Ship 1.1');
          // The schema 11 tables accept rows right away.
          await db
              .into(db.threads)
              .insert(
                ThreadsCompanion.insert(
                  conversationId: Ids.group,
                  rootId: 'm-3',
                  createdAt: DateTime.utc(2026, 12, 9),
                ),
              );
          await db
              .into(db.spaceMembers)
              .insert(
                SpaceMembersCompanion.insert(
                  spaceId: 's-1',
                  deviceId: Ids.bot,
                  role: 'member',
                  userHandle: Ids.botHandle,
                  isBot: const Value(true),
                ),
              );
          expect(await db.select(db.threads).get(), hasLength(1));
        } finally {
          await db.close();
        }
      });

      for (final step in _stepsFrom(version)) {
        test('an error injected at step $step leaves the old file', () async {
          final file = await writeSchemaFixtureFile(
            version,
            '${dir.path}/db.sqlite',
          );
          final before = _withRaw(file, _snapshot);
          final sha = _sha(file);
          final listing = _listing(dir);
          final seen = <String>[];

          final result = await AppDatabase.open(
            NativeDatabase(file),
            migrationStepHook: (from, s) async {
              expect(from, version);
              seen.add(s);
              if (s == step) throw _InjectedFailure();
            },
          );

          expect(result, isA<MigrationFailure>());
          final failure = result as MigrationFailure;
          expect(failure.fromVersion, version);
          expect(failure.toVersion, 11);
          expect(failure.step, step);
          expect(failure.errorClass, '_InjectedFailure');
          expect(
            seen,
            _stepsFrom(version).takeWhile((s) => s != step).toList()..add(step),
          );
          // The same file, byte for byte, and nothing new beside it.
          expect(file.existsSync(), isTrue);
          expect(_sha(file), sha);
          expect(_listing(dir), listing);
          _expectOldFile(file, version, before);

          // A retry (e.g. after an app update fixed the cause) upgrades it.
          final retry = await AppDatabase.open(NativeDatabase(file));
          final db = (retry as AppDatabaseOpened).database;
          expect(await db.select(db.messages).get(), hasLength(4));
          await db.close();
          _withRaw(file, (raw) => expect(_userVersion(raw), 11));
        });
      }
    });
  }

  test('a real SQLite error mid-migration surfaces MigrationFailure', () async {
    // A v10 file whose messages table already has `thread_root_id`
    // (whatever put it there): the v11 step fails inside SQLite after it
    // already added the conversations columns.
    final file = await writeSchemaFixtureFile(10, '${dir.path}/db.sqlite');
    _withRaw(
      file,
      (raw) => raw.execute('ALTER TABLE messages ADD COLUMN thread_root_id'),
    );
    final before = _withRaw(file, _snapshot);
    final sha = _sha(file);

    final result = await AppDatabase.open(NativeDatabase(file));

    final failure = result as MigrationFailure;
    expect(failure.fromVersion, 10);
    expect(failure.step, 'v11');
    expect(failure.errorClass, 'SqliteException');
    expect(failure.cause, isA<SqliteException>());
    // The diagnostic carries no content, only these four fields.
    expect(failure.toDiagnosticJson(), {
      'fromVersion': 10,
      'toVersion': 11,
      'step': 'v11',
      'errorClass': 'SqliteException',
    });
    expect(_sha(file), sha);
    _withRaw(file, (raw) {
      expect(_userVersion(raw), 10);
      // The columns added before the error were rolled back.
      expect(
        raw.select('PRAGMA table_info(conversations)').map((r) => r['name']),
        isNot(contains('space_id')),
      );
      expect(_snapshot(raw), before);
    });
  });

  test('a file from a newer app version is refused, not downgraded', () async {
    final file = await writeSchemaFixtureFile(10, '${dir.path}/db.sqlite');
    _withRaw(file, (raw) => raw.execute('PRAGMA user_version = 12'));
    final sha = _sha(file);

    final failure = await AppDatabase.open(NativeDatabase(file));

    expect(failure, isA<MigrationFailure>());
    expect((failure as MigrationFailure).step, migrationStepDowngrade);
    expect(failure.fromVersion, 12);
    expect(failure.toVersion, 11);
    expect(_sha(file), sha);
    _withRaw(file, (raw) => expect(_userVersion(raw), 12));
  });

  test('a file that is not a database is reported, never replaced', () async {
    final file = File('${dir.path}/db.sqlite')
      ..writeAsBytesSync(List.generate(4096, (i) => (i * 7 + 3) % 256));
    final sha = _sha(file);

    final failure = await AppDatabase.open(NativeDatabase(file));

    expect(failure, isA<MigrationFailure>());
    expect((failure as MigrationFailure).step, migrationStepOpen);
    expect(failure.fromVersion, isNull);
    expect(failure.errorClass, 'SqliteException');
    expect(_sha(file), sha);
    expect(_listing(dir), {'db.sqlite'});
  });

  test('a failed fresh install leaves no half-built schema', () async {
    final file = File('${dir.path}/db.sqlite');
    final result = await AppDatabase.open(
      NativeDatabase(file),
      migrationStepHook: (from, step) async {
        if (step == migrationStepCommit) throw _InjectedFailure();
      },
    );
    final failure = result as MigrationFailure;
    expect(failure.fromVersion, 0);
    expect(failure.step, migrationStepCommit);
    _withRaw(file, (raw) {
      expect(_tablesOf(raw), isEmpty);
      expect(_userVersion(raw), 0);
    });
    // The next start simply creates the schema.
    final retry = await AppDatabase.open(NativeDatabase(file));
    await (retry as AppDatabaseOpened).database.close();
    _withRaw(file, (raw) => expect(_tablesOf(raw), _dumpTables(11)));
  });

  group('a process killed mid-migration', () {
    // A kill at the first step, in the middle (after earlier steps ran in
    // the same transaction) and right before the commit.
    final cases = <(int, String)>[
      (1, 'v2'),
      (1, 'v11'),
      (5, 'v8'),
      (9, migrationStepCommit),
      (10, 'v11'),
      (10, migrationStepCommit),
    ];
    for (final (version, step) in cases) {
      test(
        'from v$version at $step: the next start reads the old data',
        () async {
          final file = await writeSchemaFixtureFile(
            version,
            '${dir.path}/db.sqlite',
          );
          final before = _withRaw(file, _snapshot);

          final run = await Process.run(Platform.resolvedExecutable, [
            'test/storage/support/kill_mid_migration.dart',
            file.path,
            step,
          ]);
          expect(
            run.exitCode,
            -ProcessSignal.sigkill.signalNumber,
            reason: '${run.stdout}${run.stderr}',
          );
          // After earlier steps wrote inside the open transaction, the kill
          // leaves SQLite's rollback journal: it was really interrupted
          // mid-migration. At the first step nothing was written yet.
          final firstStep = step == _stepsFrom(version).first;
          expect(File('${file.path}-journal').existsSync(), !firstStep);

          // Next start, raw: the journal is rolled back, the old data reads.
          _expectOldFile(file, version, before);

          // Next start, app: the migration runs again and succeeds.
          final result = await AppDatabase.open(NativeDatabase(file));
          final db = (result as AppDatabaseOpened).database;
          expect(
            (await db.select(db.contacts).get()).map((c) => c.deviceId),
            containsAll([Ids.alice, Ids.bot]),
          );
          await db.close();
          _withRaw(file, (raw) => expect(_userVersion(raw), 11));
        },
        testOn: '!windows',
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }
  });

  test('the storage layer has no code path that deletes or creates a '
      'database file', () {
    // The opener returns a failure; deciding what to do with the file is
    // never done here. The storage library does not even import dart:io,
    // and opens no executor of its own: the caller passes one in.
    final forbidden = RegExp(
      r"import 'dart:io'|\bFile\(|NativeDatabase|driftDatabase\(",
    );
    for (final entity in Directory('lib/storage').listSync()) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('.g.dart')) continue;
      // Code only: doc comments may name the openers the callers use.
      final source = entity
          .readAsLinesSync()
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      expect(
        forbidden.hasMatch(source),
        isFalse,
        reason: '${entity.path} touches files',
      );
    }
  });
}
