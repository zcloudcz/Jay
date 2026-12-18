# Spaces, threads and agent features: architecture overview

Status: built through package S30; S31 targeted tests and status inventory recorded 2026-12-09, with an
explicit status for every acceptance row in `docs/acceptance/{spaces,threads,delegation,key-isolation,steering,
canvas-search,agent-api,private-push}.md`, release notes with the migrations in
`docs/acceptance/spaces-release-notes.md`, metadata ledger in `docs/security/spaces-metadata.md`. Revised after
the architecture review by Codex and aligned with the UI review (section "Review log" at the end). Branch `feat/spaces`. Owner request of
2026-12-09 (Martin Zahalka): "Chci vsechny [5 napadu]. Zapada do toho i pozadovana funkce z Discordu -
vlakna. Vlastne jde o skupiny skupinovych chatu. Buzz UX se mi libi, nebranim se zmenam."

Inputs: `~/handoff/Jay/2026-12-09-analyza-buzz-xyz.md` (Buzz by Block), `~/handoff/Jay/2026-12-08-vlakna-formulare.md`
section 1 (superseded here: shared spaces are in scope), the specs `2026-11-05-agent-messaging-contract.md`,
`2026-11-13-group-topics.md`, `2026-12-08-bot-forms.md`, `2026-11-09-bot-access.md`, `2026-11-27-bot-public-dm.md`,
`2026-11-11-bot-ack-reactions.md`, `2026-11-06-notifications.md`, `docs/protocol/*.md`.

Screens, layout and visual design are NOT in these files. Codex owns `ui.md` in this folder. The arch files
only name the data the UI reads and the user actions it triggers (sections "Data for the UI" and "User actions").

## Files

| File | Epic | Requirement |
|---|---|---|
| `arch-spaces-channels.md` | A: spaces, channels, invites, space keys, capabilities | R1 |
| `arch-threads.md` | B: threads inside a group or channel | R1 |
| `arch-delegation.md` | C: owner-signed bot delegation | R2 |
| `arch-key-isolation.md` | D: bot keys outside the model process, sandbox audit | R3 |
| `arch-steering-model.md` | E: steering, queue, run state, per-message model and effort | R4 |
| `arch-canvas-search-ask.md` | F: shared canvas, search filters, `ask:` | R5 |
| `arch-agent-api.md` | G: agent parity through CLI, JSON-RPC and MCP | R6 |
| `arch-private-push.md` | H: push gateway that cannot link identity and token | R6 |
| `packages.json` | 31 ordered work packages | all |
| `ui.md` | Screens and navigation (Codex) | R1-R6 |

## What the code looks like today (verified, with sources)

| Fact | Source |
|---|---|
| A group on the server is `Group` + `GroupMember(GroupId, DeviceId, Role)`. Member rows hold device ids AS SUPPLIED by the caller: the app passes primary ids, but the server does not enforce it (creation only refuses a companion CALLER, `AddMember` stores `request.DeviceId`). A row that names a companion can therefore exist. The name is never stored (`NameEncrypted` exists, nothing writes it). Max 100 members. | `src/server/CallType.Api/Models/Group.cs`, `Endpoints/GroupEndpoints.cs:33-64,355-380` |
| Group creation checks the communication policy for the CREATOR against each invitee; the hub checks each actual SENDER against each member at send time. | `GroupEndpoints.cs:49-53`, `Hubs/MessengerHub.cs:262-273` |
| Group roles are edited by `PUT /groups/{id}/members/{id}/role` (admin, row lock, `last_admin`, `bot_cannot_be_admin`). | `GroupEndpoints.cs:238-262` |
| Group messages are pairwise fan-out: one envelope per member device, no group key. The hub requires the declared recipient set to equal every device of every member (`device_list_stale:`), at most 256 DEVICES; payloads of one message may be split over several calls, a call without payloads is rejected, and the member devices are recomputed on every call. | `Hubs/MessengerHub.cs:253-300`, `calltype_protocol/lib/crypto/group_cipher.dart` |
| Silent twins of every reliable send exist (same arguments, no push). | `Hubs/MessengerHub.Silent.cs`, spec `2026-11-11-bot-ack-reactions.md` N1 |
| The server cannot tell message kinds apart. It sees sender device, recipient device, group id, message id, size, time. | `Models/QueuedMessage.cs`, hub signatures |
| There is no "list my groups" endpoint, no group invite link, no add-member UI and no rename flow in the app. The group name travels as `groupName` in every payload and is used only when the conversation row is created. | `GroupEndpoints.cs:18-26`, `features/chat/message_sender.dart:429`, `message_inbox_service.dart:501-512` |
| An old app throws on an unknown payload `type` and never acks it (queued 30 days). Unknown top-level KEYS are ignored. So new features that old apps must survive use `type: text` + fallback body + an additive object. | `message_inbox_service.dart:278-294,611-614`, `docs/protocol/payloads.md` |
| A companion device cannot create or manage groups (it has no member row). | `GroupEndpoints.cs:38-42` |
| Client DB: drift `schemaVersion` 10 with stepwise upgrades from schema 1, 13 tables, no groups or members table, per-conversation extras in `BackupState` key prefixes. Conversation id = group id, or the peer identity for 1:1. `calltype_core` is pure Dart (its tests run with `dart test`). | `calltype_core/lib/storage/database.dart:47,71-118`, `tables.dart`, `calltype_core/pubspec.yaml` |
| App shell: one `GoRouter`, bottom bar (Chats, Updates), no shell route, no two-pane layout. Platforms: android, ios, macos, web, windows (no linux, no `integration_test`). | `calltype/lib/app/router.dart`, `shared/widgets/main_navigation_bar.dart` |
| Search is a paged Dart scan over text, poll question and media caption. No filters. | `features/search/message_search.dart:41-82` |
| Push: the API server holds the raw FCM, APNs or Web Push token per device and calls the providers itself. FCM and APNs get the raw `conversationId` (group id, or the sender's identity id for 1:1) as data, collapse key and thread id. Ringing is a separate native path (`RingRoute`: VoIP token, else FCM with `PushRingCalls`; cancellation is Android only). | `Services/PushNotificationService.cs:160-290`, `Services/Push/PushPayloads.cs:36-149`, `ApnsSender.cs:110-148` |
| Bots: one handler queue per conversation, a message during a turn waits. No `/stop`, no model choice, no MCP server, no group or space management API. | `src/bots/calltype_bot/lib/calltype_bot.dart:652-654,1875-1885` |
| Bot access: `ALLOWED_HANDLES` resolved to identities at start; server inbound policy `owners` (max 10). | `llm_bridge/lib/src/access.dart`, `DeviceEndpoints.cs:360-427`, `Services/BotInboundPolicy.cs` |
| A model CLI child inherits the bridge's WHOLE environment (with `BOT_STORE_KEY` and API keys). The Linux sandbox binds the whole bot folder read-write (store, key file, secrets). macOS and Windows have no sandbox. | `llm_bridge/lib/src/os_process.dart:39-44`, `infra/bots/jay-new-bot.sh:604-660,1030-1037` |

## Decisions

| # | Decision | Options considered | Choice | Reason |
|---|---|---|---|---|
| D1 | What is a channel | (a) new entity with its own transport; (b) an existing `Group` row that belongs to a space | (b) | Transport, membership checks, bot policy, mutes, topics and OLD APPS keep working: an old app sees a channel as an ordinary group. |
| D2 | Message encryption in channels | (a) Sender Keys or MLS now; (b) keep pairwise fan-out | (b) | The crypto core does not change. Cost: a space is limited to 100 members and 256 devices per channel (the hub limits of today), enforced at join, add and device linking. MLS stays a later step (`spikes/mls/REPORT.md`). |
| D3 | Where space and channel names, categories and the canvas live | (a) control messages only (like `group-topic`); (b) encrypted blobs on the server under a symmetric space key | (b) | A member who joins while nobody is online must still see names and channels (the Buzz "invited member has no channels" bug). Control messages cannot do that. |
| D4 | How the space key reaches a member | (a) per-member key envelopes on the server (new asymmetric construction); (b) pairwise E2E control message from a member that has it, plus the invite link secret | (b) | Reuses the audited pairwise sessions. The invite link carries a secret that unwraps the CURRENT key and the inviter's signing key, so a link join needs nobody online. A request and answer path covers every other case. |
| D5 | How old devices are kept away from new control types | (a) accept the stuck-queue cost; (b) text + fallback bubbles; (c) devices publish capabilities, single-device control messages go only to capable devices | (c) for key, run state and delegation messages, (b) for threads | Single-device sends can skip incapable devices. Thread events are group fan-out (every device must be included), so they use readable fallback text. |
| D6 | Thread transport | (a) new control types; (b) additive `thread` key on ordinary messages, events as readable system lines | (b) | No server change, no new metadata. An old app shows a thread reply as a reply and a thread event as a short text line. |
| D7 | Thread id | (a) new random id; (b) the id of the root message | (b) | Discord model "start a thread from a message". No extra mapping, deterministic for everybody. |
| D8 | Thread push | (a) push every member; (b) per-recipient flag or per-thread routing (server change, the server learns threads); (c) split one fan-out into a loud call for thread participants and a silent call for the rest | (c) | Works with the hub of today. The server learns which devices were pushed, see the metadata table. The offline limits that follow are stated in `arch-threads.md` section 4. |
| D9 | Personal chat folders | (a) build local folders too; (b) no folders, "Home" plus spaces | (b) | A space of one person plus bots covers "sort my bot chats" and syncs to own devices for free. Folders for 1:1 chats can come later as local pins. Owner question Q1. |
| D10 | Existing groups | (a) auto-create a space per group; (b) stay standalone in "Home", optional "move into a space" | (b) | Nothing changes for a user who ignores spaces. No surprise migration. |
| D11 | Bots in channels | (a) bots auto-join every open channel; (b) bots are space members and are added per channel | (b) | A bot in a channel receives every message of it. Explicit is cheaper and more private. The roster is server truth, identical for all members (Buzz bug "bots not visible to all"). |
| D12 | Delegation transport | (a) signed list stored on the server; (b) signed list sent E2E to the bot, bot keeps it | (b) | Scopes stay off the server. The server gets only the relay projection: which identities may reach the bot and which spaces and groups it serves (new metadata, listed below). |
| D13 | `ALLOWED_HANDLES` | (a) replace at once; (b) keep as static grants next to the signed list (union); (c) two modes: `legacy` until the first signed list, then `signed` where only the list grants | (c) | With a union the owner could not revoke a configured handle from the app. Installed bots keep working unchanged until the owner publishes a list; the first list is proposed from the configuration and confirmed by the owner. |
| D14 | Sandbox boundary | (a) whole bridge in one sandbox (today); (b) only the model child and actions are sandboxed, with a view that excludes the bot state | (b) | The untrusted party is the model process. Today's sandbox shares the store with it. |
| D15 | Steering feedback | (a) reactions only; (b) reactions as the visible trace plus an authoritative run state | (b), see D31 | Reactions can be switched off and exist only on the sender's own message. |
| D16 | Where a bot advertises models | (a) E2E info message; (b) public plaintext next to the command menu | (b) | Same class of data as `BotCommandsJson`, cached the same way, works for every group member without a round trip. Documented as server-visible. |
| D17 | Canvas scope | (a) every group; (b) spaces and their channels only | (b) | A standalone group has no space key. Standalone groups keep the topic (4000 characters). |
| D18 | Canvas concurrency | (a) CRDT; (b) optimistic version check, client-side three-way merge | (b) | A canvas is a short document edited rarely. A CRDT is not worth its size in v1. |
| D19 | Search engine | (a) FTS5; (b) keep the Dart scan, add SQL pre-filters | (b) | The reasons recorded in `message_search.dart:36-40` still hold (web sqlite build, triggers). Filters cut the scanned set. |
| D20 | Agent API shape | (a) MCP server that holds the keys; (b) a daemon holds the keys, CLI and MCP are thin clients over a local socket | (b) | Required by R3: the MCP server is started BY the model CLI, so it must not hold keys. |
| D21 | Private push | (a) keep direct sends; (b) separate gateway, sealed tokens, encrypted push data | (b) | The API server stops holding raw tokens, the gateway never learns identities, Apple and Google stop seeing conversation ids. |
| D22 | Client DB | (a) more `BackupState` prefixes; (b) one schema bump to 11 with real tables | (b) | Spaces, threads and keys are relational and queried in lists. ONE package (S07) owns the bump so parallel branches cannot collide. |
| D23 | Bots as admins | (a) keep "bots are never admins"; (b) a bot identity owns the spaces it creates itself, and can never be promoted elsewhere | (b) | R6 asks for full parity for the agent's OWN identity. Humans join such a space knowingly through its invite. |
| D24 | Key rotation after a removal | (a) bump the epoch first, re-seal lazily; (b) staged rotation: new key distributed and every blob staged first, then ONE commit, tied to the membership version | (b) | (a) cleared "pending" before anything was replaced, allowed writes under the old key and left stale blobs readable. (b) has no half state and survives a crash at any step. |
| D25 | Where a channel's name lives | (a) in the space state (owner and admin write); (b) in the channel's own `state` blob, written by its creator in the creating request | (b) | A member who may create a channel can name it; a space or channel never exists without its name blob; visibility changes touch only the channel's own slots. |
| D26 | How a receiver knows a key is THE key | (a) trust any member who sends it; (b) a commitment signed by the device that generated the key, stored on the server | (b) | A member can no longer plant a wrong key for an epoch that has no blob yet; a key is used only after it matches the commitment. |
| D27 | Roles inside a channel | (a) editable group roles (today's endpoint); (b) derived only, one mutation service behind both API families | (b) | The old group endpoints must not create authority outside the space role model or skip the rekey rule. |
| D28 | Ordering of thread events | (a) sender clocks (last writer wins); (b) a per-thread Lamport counter and message ids | (b) | Convergence must not depend on clocks; no thread rule reads one. |
| D29 | Delegation applied state | (a) one ack = applied; (b) applied means every bot device applied it and the relay admission is published | (b) | "Applied" must be true for delivery too; a lagging device or an unpublished relay policy is shown as such. |
| D30 | Unisolated model processes | (a) a switch that lets a protected bridge start anyway; (b) two named modes: `required` (fail closed, default for new stores) and `unisolated` (only old stores or an explicit operator choice, visibly labelled, tools and secrets off) | (b) | No bypass inside the protected mode, and no silent stop of bots that run today. |
| D31 | Run feedback and authority | (a) infer everything from reactions, one implicit current run; (b) a bounded run state message to the people involved, controls bound to a run id, a run acts with its initiator's rights and queued messages are re-authorized | (b) | A late control must not hit a successor run; a steer must not ride on somebody else's rights; feedback must work with reactions off. |
| D32 | `ask:` disclosure and untrusted context | (a) counts only, consent only when the bot is not a member, in-band framing; (b) the actual lines, per-source opt-in by boundary, always a confirmation, typed context and limits enforced outside the model | (b) | Other people's messages leave their conversation; text framing cannot stop a model. Owner question Q11. |
| D33 | What a model's run token may reach | (a) everything the bot may; (b) what the bot AND the initiating person may, re-checked per request, hit and event | (b) | A member must not read or cause through the bot what it could not read or do itself. |
| D34 | Gateway key trust | (a) the API server hands out the gateway key; (b) the key is pinned in the app build, the server only names the active one | (b) | The API server must not be able to substitute a key it can open. |
| D35 | Who is an "admin" for `canvasEdit = admins` on a channel canvas | (a) space owner and admins only, with a receiver exception for canvases a channel manager re-seals in a rotation; (b) also the channel's managers | (b) | A channel manager is the admin of its channel: it already renames it, changes its visibility and re-seals its canvas in a rotation, so refusing its direct write protected nothing and needed an exception readers could not verify by content. The space canvas stays owner and admin only. No protocol or signature change. |

## Epics and dependency order

```
A spaces+channels ──┬─> B threads ──┬─> F canvas+search+ask
                    │               │
                    └───────────────┴─> G agent API  <── D key isolation
C delegation ──> E steering+model ──────^
H private push (independent, last)
```

1. A (protocol, server, core, app state, UI). Everything else builds on its tables and services.
2. B threads (protocol key, app state, bots, UI). Needs only the client schema of A.
3. D key isolation. Independent of A and B. It lands before any package that gives a model context from
   other people or tools (bot adapters, G).
4. C delegation, then E steering and model choice (E uses the scopes `steer` and `model`).
5. F canvas, search, ask (needs space keys of A and thread ids of B).
6. G agent API (needs A, B, F services in `calltype_core`, the run authority of E and the isolation of D).
7. H private push (independent; needs new infrastructure, so it ships last and behind configuration).

## What the server can see (new metadata)

Everything in this table is NEW compared with today. Content, names and canvas text never reach the
server. "Audience" = who can read the field through the API (the operator of the server can read all of
it). "Retention" = how long the server keeps it.

| Field | Where | Audience | Retention | What it reveals |
|---|---|---|---|---|
| Space id, creator, created time, soft deletion time | `Spaces` | Members | Retained as a soft-deleted tombstone without a scheduled purge; creator, settings and other space-row fields also remain | That a space exists, who made it, when it ended |
| Default channel id | `Spaces.DefaultChannelId` | Members | Retained on the soft-deleted space row; target channel is deleted | Which channel new members land in |
| Space membership, role, join time, join provenance (`AddedBy`, `InviteId`) | `SpaceMembers` | Roster (identity, role, join time): members. Provenance: owner and admins | Until the member leaves or the device is deleted | Who is in which space with which role, who added them or which invite they used |
| `Groups.SpaceId`, `Visibility`, `ArchivedAt`, creator, derived managers | `Groups`, `GroupMembers` | Members of the space (private channels: their members, owner, admins) | Life of the channel | Structure of a space: number of channels, open or private, who manages which |
| Member version, device counts | `Spaces.MemberVersion`, computed | Members | Life of the space | How often membership changed; how many devices the members have in total |
| Space settings: `MembersCanCreateChannels`, `MembersCanInvite`, `CanvasEdit`, `BotsEditCanvas` | `Spaces` | Members | Retained on the soft-deleted space row | Four flags |
| Invite rows: id, creator, created, expiry, max uses, use count, time of the last use, revoked time, `AllowBots`, key epoch, stale flag, hash of the link's auth token, wrapped grant (opaque) | `SpaceInvites` | Owner and admins (all), other members (their own) | Active rows persist; revoked, expired and used-up rows qualify for purge after 30 days. Space deletion revokes them; hourly cleanup purges later | How many people joined by which invite and whether bots may. Not the link secret, not the key |
| Invite preview and join attempts | Request logs, rate limiter (per IP) | Operator only | Standard request log retention | That an IP tried an invite id. The link secret never arrives (URL fragment) |
| Encrypted blobs: slot (space or channel, `state` or `canvas`), version, key kind, key epoch, author device, author role at write time, time, size (padded to 1 KiB steps) | `SpaceBlobs` | Members of the scope | Current version only (replaced on write and on rotation); deleted with the scope | That and when a name or canvas changed, who changed it and in which role. Not what |
| Key epochs: epoch number, `RekeyPending` and since when, commitment (HMAC under the key), signer device, signer role, signature, time | `Spaces`, `Groups`, `SpaceKeyEpochs` | Members of the scope | Life of the scope | When keys were rotated and by whom. Nothing about the key |
| Staged rotation: who started it, when, staged ciphertexts | `SpaceRekeys`, `SpaceRekeyBlobs` | The rotator | Expires after 24 hours; removed on commit, space deletion or the next successful hourly cleanup | That a rotation is in progress |
| Device capabilities (short tokens: `spaces1`, `threads1`, `runs1`, `delegation1`, `canvas1`) | `Devices.Capabilities` | Any authenticated device that asks for that device id | Until the device republishes or is deleted | Roughly the app or bot generation of a device |
| Capability lookups | Request logs of `POST /devices/capabilities/query` | Operator only | Standard request log retention | Which device asked about which other devices (the same pairs the fan-out already shows) |
| Hub events `SpaceChanged` (space id, reason, scope id) | Sent, not stored | Recipients of `arch-spaces-channels.md` 3.3 | None | That something of a kind changed in a space, to members only; a private scope id only to those who may list it |
| Bot run options (model ids and labels, effort ids, steer mode, the operator's processing and retention note) | `Devices.BotRunOptionsJson` | Any device that knows the bot (public, like the command menu) | Until the bot republishes | Which models a bot offers and what its operator declares |
| Bot inbound policy: up to 50 owner identities, allowed space ids, direct space ids, allowed group ids | `Devices.BotInbound*` | The bot itself | Until the bot republishes | Who may reach a bot and which spaces and groups it serves. NEW associations the server did not have: an identity that is granted access without sharing a group with the bot |
| Loud or silent copy per recipient of one message | Hub call pattern, not stored | Operator only | None | Which members take part in SOME thread at that moment. Not which thread |
| Sealed push token (opaque), sealed VoIP token (opaque), push key, provider class, gateway key ids, ring flag, platform `gateway` | `Devices` | The device itself (write only) | Until the device re-registers or is deleted | LESS than today: the raw tokens are gone. The provider class and ring flag were already known |
| At the push gateway: token, app id, environment, kind, locale, per-device collapse value, one-time call id, time | Gateway memory and (without tokens, collapse or call id) logs | Gateway operator | No database; logs keep kind, platform, result, latency | See `arch-private-push.md` 2.1 for the linkability that remains |

Not visible to the server: space, channel, category and thread names; topics; canvas text; which message
belongs to which thread; thread titles, archive state, read state; delegation lists and scopes; the
per-message model choice; run ids and run states; search queries; `ask:` excerpts; agent API calls (they
are local to the bot host).

Server trust limits that stay (as for groups today): the server decides membership and roles, so it can
add a member (who then gets the key from an honest member) and it records the role under which a blob
was written. A space member (also a bot) holds the space key and could read the blobs of an open channel
it is not in if the server handed them over. Both are documented in `docs/security`.

## Backward compatibility (installed apps 1.0.0 build 10 and later)

| Situation | Behaviour |
|---|---|
| Old app, member of a space channel | The channel is a normal group for it: named by `groupName` of the first message, send and receive work. It sees no space, no categories, no canvas. |
| Old app receives a thread reply | A normal message with a reply quote of the root (or of the quoted thread message). |
| Old app receives a thread event (start, rename, archive) | A short text line, for example "Thread: Release plan". |
| Old app replies into an archived thread | The thread stays archived for new apps and shows the reply with its unread count. |
| Old app would receive a space key, run state or delegation message | It never does: these go only to devices that published the capability. After the update the device asks for the key (`space-key-request`). |
| Old app tries to leave an open channel, or to change a role in a channel | 409 `open_channel` / 409 `derived_role`, shown as the generic error. Leaving happens at space level. |
| Old app links a device while its identity is in a space that is at the device limit | 409 `space_device_limit` from `PUT /devices/{id}/device-list`, shown as its generic linking error. |
| Old app + new server | Never calls the new endpoints. Unknown hub events (`SpaceChanged`) have no handler and are ignored. Legacy push registration keeps the direct push path, rings included. |
| New app + old server | `GET /spaces` answers 404: spaces are hidden, Home works as today. Threads work (no server part; a server without the silent send twin gets one normal fan-out per thread message). Canvas, delegation UI for spaces and sealed push are hidden. |
| Old bot runtime in a channel | Sees a group. Ignores `thread`, `run`, `ask` keys; answers in the main timeline (the app still shows the answer; it is not attached to the thread). It publishes no capability, so the app knows it has no thread context, no run state and no canvas. |
| New app, old bot | No run options published: no model picker. A `run` key is ignored. Busy state falls back to reactions. `ask:` works because the excerpt is in the body; the preview says the bot does not state its retention. |
| Old own companion gets a thread read state | `read-state` with `v: 2` decodes to null on the old app and is dropped silently (`read_state.dart` rejects `v != 1`). |
| An app is downgraded or a web deploy is rolled back | Capabilities are republished in full at every start, so the device withdraws what it lost and senders (cache at most 10 minutes) stop sending it control messages. A control message already queued for it stays unacked until the app is updated again; it shows nothing and does not block later messages (pinned by the frozen receiver test). |
| Push gateway switched off, or the app rolled back, with sealed devices | `arch-private-push.md` 4.3: one registration kind per channel after the next start, never a false "ringing". |

How compatibility is proven (package S03, used by every later package): payload fixtures written by the
NEW senders are run through the FROZEN receiver of the release 1.0.0 build 10: a vendored copy of the
inbox decode and apply code at that release commit (recorded in the fixture's README), not through
fixtures that only the new parser reads. The same suite holds: a new backup file read by the frozen old
importer; mixed primary and companion versions over `FakeMultiDeviceServer`; capability withdrawal with a
queued unknown control message; the old-server behaviours of the table above; legacy push and ring
registration after a rollback.

As built (S03): the floor release is Google Play production 1.0.0 (10), commit `ae3e43a` (also iOS
TestFlight 24, Windows `windows-v1.0.0-9`), schema 10. The frozen receiver and importer are vendored byte
for byte with a hash manifest in `src/client/calltype/test/compat/v1_0_0_b10/` and run as their own
package in a child `flutter test` (the old files import `package:calltype_core`, so they cannot share an
isolate with today's code). Schema fixtures 1 to 10 are in `src/client/calltype_core/test/fixtures/schema/`.

## Migration of existing data

- Server: additive migrations only (new tables, nullable columns). Existing groups keep `SpaceId = NULL`.
  The migrations are listed per epic; the owner's ops agent must back up the database before the release.
  `PUT /groups/{id}/members/{id}/role` and `PUT /devices/{id}/device-list` gain a refusal for space
  channels only; standalone groups behave as before.
- Client: drift schema to 11 (new tables, new nullable columns on `conversations` and `messages`). Every
  existing conversation gets `spaceId = NULL` and shows in Home. No row is rewritten.
  - Supported floor: every schema version that shipped in a release from 1.0.0 build 10 on, and every
    older one the upgrade chain in `database.dart` still handles (it starts at 1). Package S03 dumps a
    drift schema snapshot and a data fixture per version; S07 migrates each of them to 11.
  - The migration test proves that contacts with `isBot`, group conversations, topics and their messages
    survive unchanged (Buzz bug "upgrade silently loses agents").
  - Failure handling: the migration runs in one transaction. On any error the database file is left
    exactly as it was (old schema), the open call returns a `MigrationFailure` (schema from, schema to,
    step, error class) and the app shows a recovery surface (retry, export a diagnostic without content).
    Nothing may fall back to creating an empty database, deleting the file or opening a second store: a
    test injects a failure and an interruption (process killed mid-migration) and asserts that the old
    data is still there at the next start.
- An existing group can be moved into a space by a user who is admin of both (`PUT /groups/{id}/space`); all
  its members must already be space members and every member row must name a primary device (a row that
  names a companion, possible before spaces, is refused with a count; the member is removed and added
  again). It becomes a private channel with the same members and history; its roles are re-derived.
- Bots: the bot store gains rows, no format change. `ALLOWED_HANDLES` keeps its meaning until the owner
  publishes the first signed list. The installer rerun moves the store key out of `bot.env` and changes
  the folder layout (epic D); the bot identity is kept. A bot store from an older runtime whose host
  cannot isolate the model keeps running in the visible mode `unisolated`; it is never stopped by the
  upgrade.

## Risks

| Risk | Effect | Mitigation |
|---|---|---|
| Pairwise fan-out cost in busy spaces | 100 members with 2 devices = 200 envelopes per message | Hard limits (100 members, 256 devices), enforced at join, add and device linking. MLS later. |
| No history for late joiners | A new member sees channels and canvas but no old messages | Stated in the UI data (`joinedAt`), canvas is the durable memory. History share is a later feature. |
| New symmetric crypto (blob AEAD, key commitment, invite grant, push seal) | A mistake leaks names or canvas | Small constructions on existing primitives, domain separators, vectors in `calltype_protocol/test/vectors`, `docs/security/crypto-baseline.md` updated in the same package. |
| The server is still authoritative for membership and roles | A malicious server can add a member, or record a role a writer did not have | Same trust model as groups today; documented. Blobs are signed by the author device, keys are committed and signed, version rollback is detected by clients. |
| Rotation needs an owner or admin primary device | After a removal, canvas and name edits and new invites wait until one comes online | Any owner or admin device rotates automatically; the data shows since when it waits; reading, joining and messaging continue. |
| Rotation cannot take back what was already downloaded | A removed member keeps names and canvas text up to the removal | Stated to the user; everything written afterwards is protected. |
| Companion devices manage spaces (since 1.5.0) | A stolen linked device manages everything its identity may. It cannot sign bot delegations in 1.5.0: the identity signing key stays on the primary (C2 deferred to 1.6.0, owner decision 2026-12-18) | Owner decision 2026-12-17 (Q3): authorization by identity. Consequence and limits in `../2026-12-17-any-device-management.md`. |
| Sandbox on macOS and Windows | Mechanisms differ per OS version | Fail closed for new bots: the probe must prove the model child cannot reach the state, else CLI providers do not start. Status per OS is `verified` or `refused`, never assumed. |
| Old bots on hosts that cannot isolate | They keep running unisolated | Named mode `unisolated`, shown to the operator and the owner, agent tools and model-driven secrets off. |
| Steering needs provider support | Claude Code stream input and the Hermes API must be verified | `native` only for versions verified by the spike; the queue is always correct. |
| `ask:` moves other people's messages to a bot | Disclosure the authors did not choose | Off by default per source, actual lines shown, always a confirmation, business and sensitive data never, read-only turn. Q11. |
| A model with tools acts on injected text | Invites, messages or reads the asker should not get | Run token limited to what the initiator may reach, confirmation for mutating calls with untrusted context, management off by default, audit log. |
| Private push needs a second service and, on iOS and Android, native changes | Cannot be released without infrastructure and store builds | Behind configuration, legacy path stays, ring routes defined for mixed installations. Last epic. |
| One client schema bump shared by many packages | Merge conflicts | S07 alone defines schema 11; later packages must not bump. |
| Scope: 8 epics | Long branch | 31 packages, each small enough to verify; UI packages come after their services; integration gate at the end. |

## Regression tests for the known Buzz bugs

Each of the three bugs is tested in the package that owns the code AND again at the integrated gate (S31).

| Buzz bug | Test (owner package) |
|---|---|
| Invited member ends up with no channels | Server: join by invite is one transaction that adds the member to the default channel and every open channel; a space or channel cannot exist without its name blob (S04, S05). Core: `joinByLink` from an empty identity store with nobody online returns channels with real names, also after a rotation (S08). App flow with `FakeMultiDeviceServer` (S09), in the UI (S11) and in the integrated suite (S31). |
| Upgrade silently loses agents | Drift migration from every supported schema to 11 with bot contacts, groups with bot members, topics; an injected and an interrupted migration keep the old data and surface `MigrationFailure` (S03 fixtures, S07). Bot store upgrade test with a store written by the previous runtime (S17). An old bot on a host without isolation still starts (S13). Again in S31. |
| Bots not visible to all members | Server: every member's `GET /spaces/{id}` returns the same bot rows; a member who joins later sees them too (S04). Flow: three members and a web-like companion see the same roster (S09), and again in S31. |
| Deleting a bot or form really stops it | Removing a bot from a space removes it from every channel in the same transaction; the bot's next send is refused (S04). `/stop` ends the run or says that it could not (S23). |
| Errors say the reason | Delegation rejects carry a reason code and detail shown by the app (S21, S22); run results carry a reason (S23, S24). |

## S31 execution deviations and remaining gates

- The stricter worker rules prohibit Docker builds and full suites. The live AC-G1 test instead ran
  against `dotnet run --no-build` with disposable local PostgreSQL and Azurite containers, using the
  production auth limit of 10 per minute. Its URL guard rejects non-loopback targets before registration.
  A human is the second identity, as AC-G1 requires. No beta or production request was made.
- No Flutter `integration_test` dependency was added: no Linux target or chromedriver is available, and
  web builds are prohibited for this package. The row is explicitly platform-disabled for this host.
- AGENTS.md and CLAUDE.md updates are blocked by the non-interactive instruction-file write guard.
  Proposed additions are recorded in the release notes; the merge owner must apply them with approval.
- S31 contains tests and docs only. The previous attempt's `jay_archiver` Dockerfile and lockfile edits
  were withdrawn as out of scope. That Dockerfile needs the `jay_agent` path dependency copied before
  `dart pub get` (via its `hermes_bridge` dev dependency); the owning package must fix and build it in
  the final pipeline. No image build was attempted here.
- Full suite, image, real-provider and physical-device gates remain as listed in
  `docs/acceptance/spaces-release-notes.md`. Manual status assignment is not evidence of execution and
  is not release approval. Metadata retention was reconciled with `SpaceService.DeleteAsync`,
  `SpaceInviteService.PurgeAsync` and the hourly `SpaceCleanupService`: soft-delete retains all space-row
  fields, invite deletion is delayed, and staged-rekey expiry is distinct from physical cleanup.

## Owner questions (implementation proceeds with the recommendation)

| # | Question | Recommendation |
|---|---|---|
| Q1 | Are personal chat folders still wanted next to spaces? | No. Home + spaces in v1. Revisit local pins or favourites after spaces are used for a month. |
| Q2 | May any member start a thread, or admins only? | Any member (Discord default). Rename and archive: the thread creator and group admins. Replying reopens an archived thread. |
| Q3 | Should companion devices (web, desktop) be able to create and manage spaces? | ANSWERED 2026-12-17 (Jay 1.5.0): yes, for spaces and groups together. The owner does not want to care which linked device is the primary. The server authorizes by identity (member rows stay primary ids, every role check stays). Bot delegations are the exception in 1.5.0: copying the identity signing key to every verified linked device so delegations can be issued anywhere (option B, C2) was DEFERRED to 1.6.0 by the owner on 2026-12-18 (it widens who can sign for the identity, and the 1.5.0 review was not clean; the code is kept behind `identityKeyCopyEnabled`, off). Until then delegations are issued and revoked on the primary and companions show the list read only. Spec: `../2026-12-17-any-device-management.md`. v1 (up to 1.4.x) refused management from companions with 403 `companion_cannot_manage_groups`. |
| Q4 | Space size limit | 100 members (people and bots), 256 devices per channel, 50 channels, 20 spaces owned and 50 joined per identity. |
| Q5 | Default invite | Expires in 7 days, 25 uses, revocable. "No expiry" allowed for admins. An invite pauses after a key rotation until its creator's device is online again. |
| Q6 | May members (not only admins) create channels and edit the canvas? | Create channels: yes by default (setting). Canvas: admins by default, switchable to members; "admins" includes the managers of a channel for that channel's canvas (decided 2026-12-11, D35). Bots edit the canvas only when the space allows it. |
| Q7 | Who operates the push gateway? | ZCLOUD in a separate App Service and resource group with its own credentials and logs in v1; document honestly that one operator runs both. An independent operator is the stronger later step. |
| Q8 | Windows isolation of model CLIs needs a second local account (one elevation at install). Acceptable? | Yes. Without it CLI providers on a new Windows bot do not start. |
| Q9 | Threads in 1:1 chats with a bot? | Not in v1 (groups and channels only). A person can make a one-person space with the bot. |
| Q10 | May a bot own a space it created? | Yes (D23), with a BOT label on the owner row. |
| Q11 | `ask:` with a bot that is not a member of the source conversation (or for messages older than its membership): offer it at all? | Yes, but off by default per source, with the lines shown and an explicit confirmation. The stricter alternative (only bots that are members) is what `ui.md` assumed; the UI can show only eligible bots first and the rest behind "other bots". |
| Q12 | Agent parity exclusions in v1: calls, device linking, account, backup, MFA, business administration, moderation, blocking and reporting, delegation management. Approved? | Yes for v1; blocking and reporting next. |
| Q13 | Existing bots on a host that cannot isolate the model (macOS, Windows, same-user Hermes): keep them running in the visible `unisolated` mode, or stop them until the operator fixes the host? | Keep them running, labelled, with agent tools and model-driven secrets off. New bots fail closed. |

## Review log

Architecture review by Codex (`review-arch-by-codex.md`, 26 findings, numbered CR-01 to CR-26 in the order
of that file) and alignment with the UI review by Fable (`review-ui-by-fable.md`). "Accepted" = the
contract changed; the place is named.

| # | Finding (short) | Verdict | Where it landed, or the reason |
|---|---|---|---|
| CR-01 | Offline first join has no signer key; stale invite needs another device | Accepted | `arch-spaces-channels.md` 5.2 `SignerResolver`, 5.3 invite grant with the inviter's signing key, A16 "an invite always carries the current key", `authorRole` instead of the current roster; AC-A15. |
| CR-02 | Epoch PUT clears pending before anything is replaced; lazy re-seal; snapshot race | Accepted | Staged, membership-versioned rotation (A17, 6.4, D24), `rekey_pending` refusals, no lazy re-seal, stated limit on downloaded plaintext; AC-A16, AC-A17. |
| CR-03 | Legacy group endpoints bypass the space role model; visibility conversion | Accepted | `ChannelMutationService`, `derived_role`, rekey on private removal through the group endpoint, visibility through the staged rekey with epochs that never reset, stated limit for formerly open names (3.2, 6.6, D27); AC-A18, AC-A24. |
| CR-04 | A member cannot name the channel it creates; creator lifecycle | Accepted | Per-channel `state` slot written in the creating request, client-generated ids, manager handover (section 2, 5.2, D25); AC-A19. |
| CR-05 | Unauthenticated key envelopes, own-device bypass | Accepted | Signed key commitments, staged keys, the same membership check for own devices (5.1, 5.4, D26); AC-A20. |
| CR-06 | Union of grants cannot revoke; limits mismatch; applied before admission; DM and private channels | Accepted | Modes `legacy` and `signed`, `policy` switches, grantee limits equal to the relay limits, relay projection validated before storing and reported, exact matching table, `direct`, open channels only for space grants (`arch-delegation.md` 2, 3.1, 4, 6; D13, D29). |
| CR-07 | Root enrollment, missing `ownerId`, per-device acks | Accepted | Enrollment ceremony with fingerprint, `root` always in the state, `requestId`, idempotent replay, per-device acks with `partial` (2.1, 3.2, 5). |
| CR-08 | `ALLOW_UNISOLATED_MODEL`, same-user Hermes, broad read-only root, probe covers three paths | Accepted, one part rejected | Explicit allowlist filesystem, per-bot login folders, `protectedPaths` shared by probe and AC, process boundary, K10, real-launcher tests, Hermes fail closed on new stores, dry run = configuration coverage only (`arch-key-isolation.md`, D30). Rejected: refusing to start EXISTING bots that cannot be isolated; reason: an upgrade that stops running bots is the Buzz regression we must not ship, so they run in the named, visibly unprotected mode with tools and secrets off (Q13). |
| CR-09 | Controls hit "the current run"; mixed authority; no re-check at dequeue; replay authority | Accepted | `runId` on controls, `RunAuthority`, steering rule, re-authorization at dequeue and after restart, serialized cancel and completion, `sideEffects` (`arch-steering-model.md` 2.1, 3.2, 3.4, 3.6; D31). |
| CR-10 | `ask:` disclosure, in-band framing, retention | Accepted | Preview with the actual lines, source boundaries, default-off sources, send-time enforcement, data note, typed context, read-only `ask` turn, confirmation for mutating calls with untrusted context (`arch-canvas-search-ask.md` 1.3, 3.1-3.3; `arch-agent-api.md` 2.3; D32). |
| CR-11 | Run token can read and write across memberships; file paths | Accepted | `RunScope` checked per request, hit and event; audience and data limited to what the initiator may reach; bytes instead of paths; token revocation; tests through MCP and direct RPC (`arch-agent-api.md` 2.3, 2.4; D33). |
| CR-12 | Gateway key without a trust anchor; free token; unconditional unlinkability claim | Accepted, one part rejected | Pinned keys, app tuple and host allowlists, threat scope table with same-token, timing and locale linkability, log redaction (`arch-private-push.md` 2.1, 3.1, 5; D34). Rejected: protection against collusion or one operator; reason: it needs an independent gateway operator (Q7), so it is documented as a limit, not claimed. |
| CR-13 | Native ring and cancel routing, asynchronous VoIP token, raw columns left behind | Accepted | Independent VoIP registration, atomic replacement, compare-and-clear, ring routes with cancel, clear one-time `callId`, native reception contracts, disable and rollback (4.1-4.3, 6.2). |
| CR-14 | Admission checks creator vs invitee only; 256 device cap | Accepted | Admission invariants for every implicit membership edge, atomic refusal, device capacity at join, add and device linking (`arch-spaces-channels.md` 3.4, 3.5); AC-A21, AC-A22. |
| CR-15 | Companion rule vs per-device capabilities; event recipients | Accepted | Companion permission table, event recipient table with the removal tombstone and private scope filtering (section 2, 3.3); AC-A13, AC-A23. |
| CR-16 | Thread start rule contradiction, clocks, cached admin, empty legs, membership between legs | Accepted, one part rejected | Clock-free registers with `seq`, roster freshness rule, skipped empty legs, retry rule without double push (`arch-threads.md` 2, 4; D28). Rejected: "old-server fallback without widening notices"; reason: without the silent call a server cannot be told not to push, so the fallback is one normal fan-out and that is documented. |
| CR-17 | `notify` cannot control offline push; collapse per conversation; read-state v2 rules | Accepted (the "explicit limits" option) | Notification contract table, v2 read-state rules, provider-level test with two threads; AC-B11. The per-thread push option is not taken; reason: the server would learn threads or per-member thread settings (D8). |
| CR-18 | Busy state from optional reactions; unverified provider capabilities | Accepted | `bot-run-state` and `bot-run-query`, `verifiedNativeSteer`, stop results, staleness and reconnect (`arch-steering-model.md` 2.3, 3.3, 3.4, 4). |
| CR-19 | Canvas and ask limits in characters | Accepted | Byte limits for the sealed content, deterministic excerpt budget, 8 KiB `ask` object, re-announce after a provider session reset (`arch-canvas-search-ask.md` 1.1, 1.3, 3.1, 3.2). |
| CR-20 | Parity matrix gaps, placeholder DTOs, streaming without MCP mapping, AC-G1 vs default deny | Accepted | Parity floor with class and MCP columns, added methods, exclusion list for the owner (Q12), schemas, event cursor and stream lifetime, `events.poll`, pinned MCP revision, AC-G1 profile (`arch-agent-api.md` 3, 6, 9). |
| CR-21 | README baseline and metadata ledger incomplete | Accepted | Baseline rows corrected (member rows as supplied, policy checks, roles, ring path); D12 reworded; metadata table rebuilt with audience and retention and the missing fields; `non_primary_members` on move. |
| CR-22 | Compatibility evidence, capability downgrade, schema floor, silent empty database | Accepted | Frozen 1.0.0 build 10 receiver (S03), full capability republish, schema floor fixtures, `MigrationFailure` rules with interruption test, rollback rows (sections "Backward compatibility" and "Migration"). |
| CR-23 | Package order and size | Accepted | 31 packages: shared canvas reader in S08, bot runtime and adapters split (S17, S18) with adapters after isolation, isolation per platform (S13-S16), agent daemon and exposure split (S25, S26) gated on verified isolation, push split (S27-S30), Buzz regressions in owning packages and in S31. |
| CR-24 | UI ownership inside Opus packages | Accepted | Every widget, ARB string, widget test and recovery surface is in a Codex package (S11, S12, S20, S22, S24, S30); Opus packages expose enums and data only; each package states the boundary. |
| CR-25 | S01 and S02 edit the same files; `flutter test` for the pure Dart core; manual checks unassigned | Accepted | S02 depends on S01 (which owns the shared exports and documents); `dart test` for `calltype_protocol` and `calltype_core`; AC-D9 and AC-H5 tracked with `verified`, `unverified`, `refused` or `platform-disabled` and signed off in S31. |
| CR-26 | Unbounded thread keys | Accepted | Provisional thread bound, bot concurrency and key budgets, no state for unaddressed unknown roots (`arch-threads.md` 7); AC-B13. |

Alignment with the UI review (architecture side only; `ui.md` is not edited here):

| UI item | Architecture answer |
|---|---|
| 1 companions | Permission table in `arch-spaces-channels.md` section 2: canvas publish, threads and sending work on a companion; management and join by link do not (`isCompanion` in the UI data). |
| 2 isolation status | New data source: `isolation` in `bot-delegation-state` (`arch-delegation.md` 3.2, AC-D13). A bridge that fails closed is offline; the status then stays the last known one. |
| 3, 22, 23, 24 steering outcomes and own rights | After-the-fact results and the recipient's own rights (`you`) come from the run state (`arch-steering-model.md` 2.3, 4). No pre-send confirmation exists. |
| 4, 27, 28 `ask:` | Q11; the preview carries lines, boundaries and exclusions; no canvas is sent. |
| 5 removal | Arch rule kept and made explicit: history and last known titles stay read only; keys, cached canvas text and drafts are deleted (6.8). |
| 6 private channel without a name | Stated in 3.2 and in the UI data (section 8). |
| 7, 8, 9 invites | The preview can name the inviter (invite grant); one generic error for every unusable invite, now including stale; `hasSecret`, `stale`, `allowBots`, limits in the UI data. |
| 14 missing keys | Unchanged: placeholders, never a blocked channel. A link join always has the key. |
| 16 name source | Resolved by D25: the channel's own `state` blob; the creator writes it. |
| 17, 18, 19, 34 threads | Three notify modes, participation is derived; replying reopens (explicit `unarchive`); `threads1` tells whether a bot keeps thread context; provisional threads. |
| 20, 21 delegation states and grantees | Per-device status with `partial` and delivery pending; kinds, `direct`, `policy` in the UI data (`arch-delegation.md` 5, 8). |
| 25 canvas | Byte limit and `encodedBytes`, `rekeyPending` result, bot context limit in the UI data. |
| 26d thread search scope | `SearchScope` preset, not a grammar token. |
| 29 parity table | `arch-agent-api.md` 3.1 is the source; thread read state and notify methods and the `run` parameter were added; delegation management is an approved exclusion (Q12). |
| 30 push copy | Threat scope table in `arch-private-push.md` 2.1 is what the settings text may claim. |
| 37 space order | `Spaces.sortOrder` is the user's own manual order, local and in backups. |
| 38, 40 | Run options are unsigned public data; `canvas1` tells whether a bot gets the canvas. |
| 43 | The Files table now lists `ui.md` for R1-R6. |
