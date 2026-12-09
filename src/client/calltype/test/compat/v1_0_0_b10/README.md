# Frozen receiver of Jay 1.0.0 build 10 (compatibility harness)

Package S03 of the spaces work (`docs/superpowers/specs/2026-12-09-spaces/README.md`,
"Backward compatibility" and "Migration of existing data"). New senders are
proven compatible by running what they write through the code of the oldest
supported installed app, not through fixtures only the new parser reads.

## Release

| | |
|---|---|
| Release | Jay 1.0.0 build 10 = Google Play production 1.0.0 (versionCode 10), the release floor |
| Release commit | `ae3e43ae8cce9d18ea153b36b47526072a2a3ea1` ("docs(spec): go-live web deletion path and database location as built", 2026-11-24) |
| Evidence | `android-play.yml` run 9 (2026-11-24) checked out this commit and built `--build-number=10` (run number + 1); the same commit went to iOS TestFlight (run 24) and Windows (`windows-v1.0.0-9`) |
| Drift schema | 10 |

Not to be confused with the iOS TestFlight build 10 of 2026-11-05 (commit
`40e30f7`, schema 5), an internal test build older than the floor. Its schema
5 is still covered by the schema fixtures in
`src/client/calltype_core/test/fixtures/schema/`, and the iOS build of the
floor commit is TestFlight build 24.

## Layout

| Path | What | Frozen |
|---|---|---|
| `frozen/calltype_protocol/` | `lib/` and `pubspec.yaml` of the release | yes |
| `frozen/calltype_core/` | `lib/`, `pubspec.yaml`, `pubspec.lock` of the release | yes |
| `frozen/calltype_core/lib/storage/database.g.dart` | drift code generated from the frozen `database.dart` with the release lock's drift_dev (`dart run build_runner build` in `frozen/calltype_core`) | generated |
| `frozen/calltype/lib/`, `frozen/calltype/test/helpers/`, `frozen/calltype/l10n.yaml` | the app files the inbox (`message_inbox_service.dart`) and the backup importer (`backup_import.dart`) import, transitively, plus the old `TestDevice` and `FakeMultiDeviceServer` helpers; `app_en.arb` only (the generated `AppLocalizations` needs one template) | yes |
| `frozen/calltype/pubspec.yaml`, `pubspec.lock`, `analysis_options.yaml` | harness package named `calltype`, so the vendored `package:calltype/...` imports resolve to the frozen copies; its lock started from the release app's lock (drift 2.33.0 as shipped) | no |
| `frozen/calltype/harness/` | `scenario_runner.dart` (plays scenarios), `run_scenarios.dart` (entry, deliberately not `*_test.dart`) | no |
| `manifest.json` | release path and SHA-256 of every frozen file | written by `vendor.py` |
| `vendor.py` | re-vendors from the release commit and rewrites the manifest; never edit frozen files by hand | |
| `frozen_b10.dart` | API for tests in the app package: `FrozenScenario`, `runFrozenB10`, `FrozenResult` | |
| `manifest_test.dart` | hashes on every run, the git comparison when the commit is in the clone, no unlisted file in `frozen/` | |
| `baseline_test.dart` | today's payloads and today's backup file through the frozen code | |

The app's `analysis_options.yaml` excludes `frozen/**`: it is another
package with other dependencies. Analyse the harness itself with
`flutter analyze harness` in `frozen/calltype`.

The vendored files (and `database.g.dart`, which copies their doc comments)
contain em dashes from the release. They stay: byte identity wins over the
repository's no-em-dash rule for added lines, which applies to new code. An
em dash check over a diff should skip `frozen/` except `frozen/calltype/harness/`.

## How it runs

`runFrozenB10([...scenarios])` writes the scenarios as JSON, runs
`flutter pub get` (offline first) and `flutter test --no-pub
harness/run_scenarios.dart` in `frozen/calltype` with `JAY_COMPAT_IN` /
`JAY_COMPAT_OUT`, and parses the result. One child run compiles for 20 to 40 s,
so put all scenarios of a test file into one call (`setUpAll`). A file lock
serialises parallel test files.

Per scenario the harness creates a fresh receiver (`bob` by default) with the
release's in-memory database and sender devices on demand, and plays steps:

| Step | Meaning |
|---|---|
| `inbound(from, messageId, plaintext, groupId?, senderPrimaryId?)` | `from` encrypts `plaintext` (exactly the string a new sender passes to its session; a map is JSON-encoded) with the RELEASE's Double Ratchet and the hub stream delivers it to the release's `MessageInboxService` |
| `redeliver(step)` | the same delivery again (lost ack, reconnect) |
| `importBackup(json, mergeContacts?)` | the release's `importBackup` |
| `sql(statement)` | seed the receiver database |
| `group(id, members, details)` | the server's answers for `GET /groups/{id}/members` and `GET /groups/{id}` (topic checks) |

The result has per step `acked` and `error` (the inbox's error stream, or the
importer's exception), the acked ids, and every table of the release schema as
drift `toJson` rows (`rows('messages')`, `message(id)`, `conversation(id)`).

## Adding cases (later packages)

Add a test file next to `baseline_test.dart` (or scenarios to it). Build the
plaintext with the NEW production code where a builder exists (codecs in
`calltype_protocol`, `buildBackupData`), never by hand-copying what the old
parser expects. Assert what an installed build 10 shows: rows, unread counts,
acks, and that an unknown type stays unacked without blocking later messages.
Do not edit frozen files or replace this harness. Still to come from the spec:
mixed primary and companion versions over the frozen `FakeMultiDeviceServer`,
capability withdrawal, old-server behaviour, legacy push after a rollback.
