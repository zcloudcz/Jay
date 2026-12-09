// Schema floor fixtures (package S03 of the spaces work, README "Migration
// of existing data"): every drift schema version the upgrade chain in
// lib/storage/database.dart handles, as shipped, with the same small data
// set in each. Migration tests open a fixture at its version, then let
// today's AppDatabase upgrade it.
//
// Contents of this directory (see README.md):
//   drift/drift_schema_v<N>.json  `drift_dev schema dump` of version N
//   generated/                    `drift_dev schema generate` of drift/
//   data_v<N>.sql                 make_data.py output for version N

import 'dart:io';

import 'package:drift_dev/api/migrations_native.dart';

import 'generated/schema.dart';

/// Every schema version with a fixture, oldest first. Version 10 shipped in
/// 1.0.0 build 10 (the release floor); 1 to 9 are older installs the
/// upgrade chain still handles.
const schemaFixtureVersions = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];

/// Ids used by the data set of every fixture (make_data.py).
abstract final class SchemaFixtureIds {
  static const alice = 'a11ce000-0000-4000-8000-000000000001';
  static const bot = 'b0770000-0000-4000-8000-000000000002';
  static const self = '5e1f0000-0000-4000-8000-000000000004';
  static const group = '6a0f0000-0000-4000-8000-000000000003';
  static const channel = 'c4a00000-0000-4000-8000-000000000005';
  static const botHandle = 'CT-B0TT-Y002';
  static const groupTitle = 'Release team';
  static const topicKey = 'group-topic:$group';
  static const messageIds = ['m-1', 'm-2', 'm-3', 'm-4'];
}

/// This directory. Works from the calltype_core package root (its own
/// `dart test`) and from a sibling package such as the app
/// (`../calltype_core/...`), or from an explicit [override].
Directory schemaFixturesDir([String? override]) {
  for (final candidate in [
    ?override,
    'test/fixtures/schema',
    '../calltype_core/test/fixtures/schema',
  ]) {
    final dir = Directory(candidate);
    if (File('${dir.path}/data_v1.sql').existsSync()) return dir;
  }
  throw StateError('schema fixtures not found from ${Directory.current.path}');
}

SchemaVerifier schemaFixtureVerifier() => SchemaVerifier(GeneratedHelper());

/// A fresh in-memory database at schema [version] (tables exactly as that
/// version created them, `user_version` = [version]) holding the fixture
/// data. Connect today's database class to `newConnection()` to migrate it;
/// use `rawDatabase` to inspect or seed more rows.
Future<InitializedSchema> openSchemaFixture(
  int version, {
  SchemaVerifier? verifier,
  String? fixturesDir,
}) async {
  if (!schemaFixtureVersions.contains(version)) {
    throw ArgumentError.value(version, 'version', 'no schema fixture');
  }
  final schema = await (verifier ?? schemaFixtureVerifier()).schemaAt(version);
  final sql = File(
    '${schemaFixturesDir(fixturesDir).path}/data_v$version.sql',
  ).readAsStringSync();
  schema.rawDatabase.execute(sql);
  return schema;
}

/// The fixture at [version] written to the database file [path] (for tests
/// that reopen a file, e.g. an interrupted migration). Overwrites [path].
Future<File> writeSchemaFixtureFile(
  int version,
  String path, {
  String? fixturesDir,
}) async {
  final file = File(path);
  if (file.existsSync()) file.deleteSync();
  final schema = await openSchemaFixture(version, fixturesDir: fixturesDir);
  try {
    // VACUUM INTO keeps user_version, so the file opens at [version].
    schema.rawDatabase.execute('VACUUM INTO ?', [file.absolute.path]);
  } finally {
    schema.rawDatabase.close();
  }
  return file;
}
