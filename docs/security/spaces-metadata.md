# Spaces, threads and agent features: server-visible metadata ledger

Final pass of package S31 (2026-12-09, Hermes Dev) over the metadata the spaces project
(`docs/superpowers/specs/2026-12-09-spaces/`, epics A to H) adds to what the Jay server, the push
gateway and the push providers can see. Every field below is NEW compared with the release 1.0.0
build 10. Content, names, topics and canvas text never reach the server.

"Audience" = who can read the field through the API (the operator of the server can read all of it).
"Retention" = how long it is kept. The table is the contract table of the spec README, checked
against the built code: the EF migrations listed in `docs/acceptance/spaces-release-notes.md` add
exactly these columns and tables, and nothing else.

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

## How the ledger is enforced by tests

| Claim | Test |
|---|---|
| No space, channel or category name in any server column | AC-A4: `CallType.Api.Tests/Endpoints/SpaceEndpointsTests.cs` (schema check plus a scan of a test database for a known name) |
| Canvas text only as a sealed blob | AC-F1: `calltype_protocol/test/crypto/space_crypto_test.dart`; AC-F4 server role gate `SpaceBlobsTests.cs` |
| No thread field in hub calls or stored rows | AC-B10: `calltype/test/features/threads/thread_flow_test.dart`, `calltype_core/test/network/signalr_client_test.dart` |
| Delegation lists and scopes never in a request, URL or column (only the relay projection) | AC-C7: `CallType.Api.Tests/Endpoints/BotCommandsEndpointsTests.cs` |
| The per-message `run` choice stays inside the encrypted payload | AC-E8: `calltype_bot/test/steering_test.dart` |
| The API database holds no readable push token for a sealed device; the gateway request has no ids | AC-H1, AC-H2: `CallType.Api.Tests/Services/PrivatePushTests.cs` |
| The gateway keeps no database and logs no token, sealed blob or provider URL | AC-H8: `CallType.PushGateway.Tests/GatewayRedactionTests.cs` |
| `ask:` excerpts and agent API calls stay on the devices and the bot host | Design: the excerpt is inside the encrypted 1:1 payload (`docs/protocol/payloads.md`, "`ask:` messages"); the agent API is a local socket (`src/bots/jay_agent/README.md`) |

## Where the rest is documented

- Cryptographic constructions (space keys, commitments, sealed blobs, invite grants, delegation
  signatures, push seal): `docs/security/crypto-baseline.md`, `docs/protocol/crypto.md`.
- Private push threat scope (what the gateway, Apple and Google can still link):
  `docs/security/private-push.md`.
- Bot key isolation per OS (which hosts keep the model away from the bot keys):
  `docs/acceptance/key-isolation.md`.
