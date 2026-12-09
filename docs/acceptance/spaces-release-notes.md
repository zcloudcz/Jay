# Release notes: spaces, threads and agent features (`feat/spaces`)

Owner request 2026-12-09. Contract: `docs/superpowers/specs/2026-12-09-spaces/README.md`. Integrated gate:
package S31 (Hermes Dev, 2026-12-09). Nothing of this was pushed, merged, deployed or released by a worker.

## For the ops agent: database migrations (back up first)

The API applies EF Core migrations at startup (`Database:ApplyMigrationsOnStartup`). **Take a PostgreSQL backup
of the main database before the first deploy of this branch.** All five migrations are additive (new tables and
nullable or defaulted columns only; no `AlterColumn`, no SQL, no data rewrite), so code of the previous release
runs on the migrated schema; rolling the database back with the `Down` methods drops every space, invite, blob,
key epoch and sealed push registration written since.

| # | Migration (`src/server/CallType.Api/Migrations/`) | Package | Changes |
|---|---|---|---|
| 1 | `20261209110526_AddSpaces` | S04 | New tables `Spaces`, `SpaceMembers`, `SpaceBlobs`, `SpaceKeyEpochs`; `Groups` + `SpaceId` (FK, index), `Visibility`, `ArchivedAt`, `KeyEpoch`, `RekeyPending`, `RekeyPendingSince`; `Devices` + `Capabilities` (text[]) |
| 2 | `20261209115314_AddSpaceInvitesAndRekey` | S05 | New tables `SpaceInvites`, `SpaceRekeys`, `SpaceRekeyBlobs` (staged rotation, rows live at most 24 h) |
| 3 | `20261209123551_AddBotRunOptions` | S06 | `Devices` + `BotRunOptionsJson` |
| 4 | `20261209123627_ExtendBotInboundPolicy` | S06 | `Devices` + `BotInboundSpaceIds`, `BotInboundDirectSpaceIds`, `BotInboundGroupIds` (uuid[]) |
| 5 | `20261209162625_AddSealedPush` | S28 | `Devices` + `PushProviderClass`, `PushGatewayKeyId`, `PushKey` (bytea), `VoipPushSealed`, `VoipGatewayKeyId` |

The Audit database (business mode) has no migration in this branch.

## Client and bot data

- App database: drift schema 10 -> 11 (package S07): new tables for spaces, channels, threads, keys and canvases,
  new nullable columns on `conversations` and `messages`. The upgrade runs in one transaction; on any error the
  old file stays as it was and the app shows the migration recovery screen (`MigrationFailure`), it never
  creates an empty database. Proven from every schema 1 to 10 (`calltype_core/test/storage/`).
- Bot stores: no format change. Rerunning the installer (`infra/bots/jay-new-bot.sh` / `.ps1`) moves the store
  key out of `bot.env` into `state/bot.key` and changes the folder layout (epic D); the bot identity is kept. A
  bot on a host that cannot isolate the model keeps running in the visible mode `unisolated`.
- Bots running on this host (`jay-bridge`, `~/.jay-bots/*`) keep their old version until they are updated.

## Settings

| Setting | Default | Effect |
|---|---|---|
| `Push:Gateway:Url`, `Push:Gateway:ApiKey`, `Push:Gateway:PublicKey` (API) | empty | Private push gateway (epic H). Empty = off: every app registers the legacy way, exactly as before. Nothing pinned = standard push continues. The gateway service and infrastructure templates are implemented (`src/server/CallType.PushGateway`, `infra/push-gateway.bicep`) but no gateway is deployed and no key is pinned in the default app build. |
| Bot settings `LLM_MODELS`, `LLM_EFFORTS`, `HERMES_STEER`, `AGENT_TOOLS`, `AGENT_ALLOW`, `ISOLATION`, `BOT_OWNER_KEY` | see `src/bots/*/README.md` | Run options, steering, agent tools (Linux only, isolation `verified`), delegation enrollment |

## Backward compatibility (evidence)

Today's payloads of every epic run through the vendored receiver of the installed release 1.0.0 build 10
(`src/client/calltype/test/compat/v1_0_0_b10/`): channel messages, thread events and replies, a run choice, a
bot answer inside a thread, capability withdrawal of `space-key-request`, `bot-run-state` and
`bot-delegation-state` (unacked, nothing shown, later messages flow) and `read-state` v2 (dropped). The old
importer reads a backup with the spaces sections. A new app on an old server hides spaces
(`space_flow_test.dart`); push rollback rows are in `docs/acceptance/private-push.md`.

## Integrated gate results (S31, 2026-12-09, Linux)

| Suite | Result |
|---|---|
| App: compat suite + spaces, threads, canvas, ask, runs, delegation flows incl. the new whole-story test | 72 tests passed (`flutter test` on the files listed in `docs/acceptance/spaces.md`) |
| Frozen 1.0.0 build 10 scenarios of the later epics (`integrated_s31_test.dart`) | 3 passed |
| Core: schema fixtures, schema 11 migration, space service (Buzz: invited member, upgrade) | 155 passed |
| Server: `SpaceMembersTests`, `SpaceInvitesTests` (Buzz: invited member, bots visible) | 24 passed |
| Bots: calltype_bot delegation, runs, steering, spaces, threads, old store; llm_bridge delegation, threads, context, steering, isolation start; hermes_bridge and a2a_bridge spaces context | 88 + 33 + 6 + 3 passed |
| Live AC-G1: `jay` CLI agent + human client through a local API and hub (`jay_agent/test/e2e`) | passed (5 auth calls, production rate limit); continuation: 16 passed, comprising 1 live story and 15 loopback-target safety tests |

Continuation verification (Hermes Dev, 2026-12-09): `flutter test
 test/features/spaces/integrated_story_test.dart test/compat` passed 15 tests, including the three new
frozen-receiver scenarios. `flutter analyze` and `dart analyze` in `jay_agent` found no issues. All seven
changed Dart files passed the format check. The earlier owning-package re-runs above were not repeated
unnecessarily. The full suites of every package remain for the pipeline's final verify, per the stricter
S31 testing rules; this sign-off is not a full-suite or release approval.

## Unverified rows (must be read before a release)

| Area | Row | Why |
|---|---|---|
| Spaces | UI on a phone and on web/desktop by a person | Needs a beta build |
| Threads | Offline push of a thread reply on a real phone | Needs a device |
| Delegation | Grant and revoke from the app against a real bot | Needs a beta build with S22 |
| Steering | Hermes `HERMES_STEER=native` against a running Hermes | Only the installed source was read (S23) |
| Canvas, search, ask | `ask:` against a real bot with a real provider | Needs a beta build and a bridge release |
| Key isolation | Docker image users (AC-D6) | Needs the image workflow run |
| Key isolation | Hermes `--bridge-user` full install with real `useradd` and systemd | Not run on the owner's host on purpose |
| Private push | Every manual row (Android, iOS, web delivery, rings, cancel, before first unlock, settings text) and AC-H13 iOS RunnerTests | No gateway deployed, no key pinned, no Mac |

Refused by design until verified on a real machine: key isolation on macOS and Windows (AC-D9), Hermes
`--bridge-user` on macOS, Hermes on Windows, Claude Code native steer (AC-E1). Platform-disabled: Flutter
`integration_test` on Linux/web in this environment (no Linux target, no chromedriver), `jay run` on Windows,
Codex/HTTP/a2a native steer.

## Execution deviations and pipeline follow-ups

- The live run used the already-built local API (`dotnet run --no-build`) and disposable PostgreSQL
  and Azurite containers instead of a compose API image build, because the worker rules forbid Docker
  builds. The continuation passed again on `http://127.0.0.1:18880`, with the auth limit explicitly 10.
  A tested guard now rejects remote targets, credentials, query strings and path prefixes before any
  identity registration.
- This package changes tests and docs only. The previous attempt's production Dockerfile and lockfile
  edits were removed from S31. The owning package must add `COPY bots/jay_agent bots/jay_agent` to
  `src/bots/jay_archiver/Dockerfile` before its dependency resolution, because the `hermes_bridge` dev
  dependency now resolves `jay_agent`. Build this image in the final pipeline; it is not verified here.
- The metadata ledger corrects the actual retention: soft deletion leaves the complete space row,
  not only its id and timestamps; space deletion revokes invites for later purge; staged rotations
  expire after 24 hours but physical removal waits for the next successful hourly cleanup.

## AGENTS.md and CLAUDE.md

Package S31 was asked to update both files, but the worker's tool guard refused writes to these agent
instruction files without an interactive approval, so they are unchanged on this branch. The proposed
addition (for the owner or the merge step):

- Under "Spec & plan": a line pointing to the spaces contract, the eight acceptance files, these release
  notes and `docs/security/spaces-metadata.md`.
- A "Spaces integrated gate" subsection before "EF Core migrations" with the three commands:
  `flutter test test/features/spaces/integrated_story_test.dart` and `flutter test test/compat` in
  `src/client/calltype`, and `JAY_E2E_API=http://localhost:8080 dart test test/e2e` in `src/bots/jay_agent`
  (LOCAL API only, 5 auth calls), plus the rule that every bot Dockerfile resolving `llm_bridge` or
  `hermes_bridge` (also as a dev dependency) must COPY `bots/jay_agent`.
- In the project tree: `src/bots/jay_agent/` (`jay` CLI, `jay mcp`, `jay run`).
