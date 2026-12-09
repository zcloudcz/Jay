# Drift schema floor fixtures

Package S03 of the spaces work (`docs/superpowers/specs/2026-12-09-spaces/README.md`,
"Migration of existing data"). One fixture per client schema version the
upgrade chain in `lib/storage/database.dart` handles: 10 shipped in the release
floor 1.0.0 build 10 (commit `ae3e43a`), 1 to 9 are older installs.

| Version | Dumped from (last commit at that version) | Added |
|---|---|---|
| 1 | `1c050ea^` (first v1 commit `8d118d7`, then still in the app package) | contacts, conversations, messages, sessions, backup state |
| 2 | `02fdd4a^` | `contacts.is_bot`, channels |
| 3 | `a7c56fd^` | organization columns |
| 4 | `d8b4ea9^` | reply, forward, delete columns |
| 5 | `77f95c7^` | known device lists |
| 6 | `4a9cf88^` | `edited_at`, `actions_json` |
| 7 | `4789465^` | channel moderation columns |
| 8 | `dd371dd^` | message reactions |
| 9 | `6bd858e^` | pins, poll votes |
| 10 | `ae3e43a` (release floor; equal to the first v10 commit and to the spaces base) | `contacts.name_changed_at` |
| 11 | dump only, no data fixture until it ships (package S07) | spaces, threads, canvas tables; conversation and message columns; indexes |

Each version's dump was compared with the dump of the commit that introduced
it: no version changed its tables after the bump.

## Files

- `drift/drift_schema_v<N>.json`: `dart run drift_dev schema dump lib/storage/database.dart <file>`
  on `database.dart` and `tables.dart` of that commit.
- `generated/`: `dart run drift_dev schema generate test/fixtures/schema/drift/ test/fixtures/schema/generated/`
  (run in `src/client/calltype_core`). Do not edit.
- `data_v<N>.sql`: `python3 make_data.py`. The same data in every version,
  reduced to that version's columns: Alice, the bot "Helper bot" (`is_bot` from
  v2 on), a direct chat, the group "Release team" where the bot replies, its
  topic and a participant colour in `backup_state`, four messages, and from v8/v9
  on a reaction and a pin. Group membership itself lives on the server; on the
  device a bot member shows as the sender of group messages.
- `schema_fixtures.dart`: `openSchemaFixture(version)` (in-memory database at
  that version with the data; `newConnection()` for `AppDatabase`, `rawDatabase`
  for raw SQL) and `writeSchemaFixtureFile(version, path)` (a database file, for
  reopen and interruption tests). Works from `calltype_core` and from sibling
  packages (`../calltype_core/...`).

## When the schema version changes

Dump the new version into `drift/`, regenerate `generated/`, extend `DATA` in
`make_data.py` if the version adds tables or columns worth data, rerun it, and
add the version to `schemaFixtureVersions` once it ships. Until then
`drift/` and `generated/` hold the current version's dump without a
`data_v<N>.sql` (do not rerun `make_data.py` before it ships), and the
migration tests validate against it. `test/storage/schema11_migration_test.dart`
(S07) migrates every fixture to 11 row by row and covers the failure rules. `test/storage/schema_fixtures_test.dart`
migrates every fixture with today's `AppDatabase` and validates the result
against the dump of the current version.
