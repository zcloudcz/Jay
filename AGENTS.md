# CallType

End-to-end encrypted multiplatform messenger. Anonymous-first with optional
registration for cloud backup. Voice/video calls via WebRTC.

## What this is

A WhatsApp-like messaging app with strong privacy:
- **Anonymous by default** — no phone number, no email required. Each device
  gets a random ID (`CT-XXXX-XXXX`) and identity key pair on first launch.
- **Optional registration** (email + passphrase) enables cloud backup and
  multi-device sync.
- **E2E encryption** via Signal Protocol (X3DH + Double Ratchet). Server
  never sees plaintext. Messages stored as opaque encrypted blobs.
- **Store-and-forward** — server holds encrypted messages until delivered,
  then deletes. 30-day TTL.
- **Contact discovery** via QR code or invite link. No address book sync.

## Stack

| Layer | Tech |
|-------|------|
| **Client** | Flutter/Dart — single codebase for iOS, Android, Web |
| **Backend API** | ASP.NET Core 10 minimal API (net10.0) |
| **Real-time** | SignalR (WebSocket) |
| **Database (server)** | PostgreSQL via EF Core (Npgsql) |
| **Database (client)** | SQLite + SQLCipher via drift |
| **E2EE** | Signal Protocol in pure Dart (`cryptography` package): X3DH + full Double Ratchet, X25519 + HKDF + AES-256-GCM |
| **Voice/Video** | WebRTC (`flutter_webrtc`) |
| **STUN/TURN** | Pluggable via `Turn:Provider`: `cloudflare` (Cloudflare TURN, credentials minted by API — beta default) or `shared-secret` (self-hosted coturn / DeskShare.Turn from `C:\GIT\ZCLOUD\RemoteDesktopNet`) |
| **File storage** | Azure Blob Storage (encrypted attachments + backups) |
| **Hosting** | Azure Container Apps |
| **Push** | FCM HTTP v1 (Android) + APNs direct, HTTP/2 token auth (iOS) + Web Push with VAPID (browsers); generic localized texts only |

## Public hosts (jaychat.app)

| Host | What | Source / deploy |
|------|------|-----------------|
| `https://jaychat.app` (+ `www`) | Presentation site, cs at `/`, en at `/en/` (GitHub Pages) | `site/` (static, no build; `python3 site/check.py`), `landing-deploy.yml` (Pages source = GitHub Actions) |
| `https://app.jaychat.app` | Flutter web app + `/legal`, `/help`, `/bots`, `/admin` (SWA `calltype-beta-web`) | `deploy.yml` |
| `https://api.jaychat.app` | API + SignalR (App Service `calltype-beta-zahy`, the `azurewebsites.net` host keeps working) | `deploy.yml`, variable `CALLTYPE_API_BASE_URL` |

`jay.zcloud.cz` is a temporary alias of the web app. Server CORS
(`Cors:AllowedOrigins`) must list every web origin in use. Spec:
`docs/superpowers/specs/2026-12-08-jaychat-domain.md`.

## Project structure

```
CallType/
├── docs/superpowers/
│   ├── specs/2026-05-28-calltype-design.md   # Full design spec
│   └── plans/2026-05-28-calltype-implementation.md  # 26-task plan
├── src/
│   ├── server/
│   │   ├── CallType.Api/                       # ASP.NET Core backend
│   │   │   ├── Program.cs                      # Entry point, DI, middleware
│   │   │   ├── Data/AppDbContext.cs             # EF Core DbContext (8 entities)
│   │   │   ├── Models/                         # Entity models
│   │   │   ├── Endpoints/                      # Minimal API endpoint groups
│   │   │   ├── Hubs/                           # SignalR hubs
│   │   │   ├── Services/                       # Business logic services
│   │   │   └── Migrations/                     # EF Core migrations
│   │   ├── CallType.Api.Tests/                 # Integration tests (Testcontainers)
│   │   ├── CallType.Push/                      # Push senders + push seal, shared by API and gateway
│   │   ├── CallType.PushGateway/               # Private push gateway (opens sealed tokens, no DB)
│   │   └── CallType.PushGateway.Tests/         # Gateway tests (no Docker)
│   ├── client/calltype_protocol/               # Pure Dart protocol: crypto + wire format, no network/DB/Flutter (docs/protocol/)
│   ├── client/calltype_core/                   # Pure Dart client core: API client, SignalR, auth, devices, drift schema
│   └── client/calltype/                        # Flutter app
│       └── lib/
│           ├── core/network/                   # push, SignalR glue, WebRTC
│           ├── core/storage/                   # drift opener, secure storage
│           ├── features/                       # Feature-first UI modules
│           └── shared/                         # Reusable widgets, models
└── CallType.sln
```

## Build & test

### Backend
```bash
dotnet build src/server/CallType.Api
dotnet test src/server/CallType.Api.Tests    # requires Docker (Testcontainers)
```

### Client
```bash
cd src/client/calltype
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter test
flutter run -d chrome
```

### Push notifications (FCM, APNs, Web Push)

Contract: `docs/superpowers/specs/2026-11-06-notifications.md`. Server pushes go
only to OFFLINE devices and are visible but generic and localized (`cs` locale
prefix -> Czech, else English): "New message", "New message in a group",
"Incoming call", "New post in a channel". No sender, group name or text ever
leaves the server (E2E; names would be metadata for Apple/Google). Data keys:
`type` (`message`|`group_message`|`incoming_call`|`channel_post`),
`conversationId` (group id, the sender's primary device id for 1:1, channel id),
`v=1`. Collapse per conversation: FCM `tag`/`collapse_key`, APNs
`apns-collapse-id`/`thread-id`, Web Push `Topic` (SHA-256 of the id, 32 chars).
A silent send (`SendReliable...Silent`, spec `2026-11-11-bot-ack-reactions` N1)
never pushes; bots use it for their reactions.
Background sync (spec `2026-12-19-background-sync`, Jay 1.8.0): a message push
also wakes the app, which fetches its queue over `GET /messages/pending`, stores
it through the normal inbox and replaces the generic notification with a local
one (Android). The FCM body of a chat message gains the constant
`android.notification.proxy: "DENY"` (the app must be started, not shown by
Google Play services on its behalf). The APNs alert of `message` /
`group_message` gains `"content-available": 1` ONLY for a device that published
capability `bgsync1` (the iOS app from 1.8.0); nothing else new leaves the
server. The gateway route passes the same flag as `"bg": true`.
An `offer` call signal to an offline device sends `incoming_call` (muted only by
a 1:1 mute in mode `all`), unless the device can RING (iOS VoIP token, or
Android registered with `ringCalls`): then the hub keeps a pending call (offer +
ICE, 60 s since 1.9.0, in memory, `PendingCallStore`), answers the caller `ringing` and
sends a VoIP push (`apns-push-type: voip`, topic `<BundleId>.voip`) or a
data-only FCM ring instead; hub `RequestPendingCalls` / `DeclinePendingCall`,
signals `ringing` / `cancelled`, Android `call_cancelled` push. Contract:
`docs/superpowers/specs/2026-11-06-call-ringing.md`; ring windows (60 s on every side), phone apps going offline in the background and the device diagnostic log: `docs/superpowers/specs/2026-12-21-call-ring-fix-and-bug-report.md`. Dead tokens are cleared: FCM 404 `UNREGISTERED`,
APNs 410 or 400 `BadDeviceToken`/`Unregistered`, Web Push 404/410.

Code: shared library `src/server/CallType.Push/` (`IPushSender` per provider: `FcmSender`, `ApnsSender`,
`WebPushSender`; payload builders in `PushPayloads`), dispatch and token
clearing in `PushNotificationService`. Each provider uses its own named
HttpClient (`fcm`, `apns`, `webpush`) so tests swap in a fake handler.
Every provider is optional: empty settings = provider disabled (logged once at
startup), messages still arrive through store-and-forward.

| Setting (env: `__` for `:`) | Meaning |
|---|---|
| `Push:FcmServiceAccountJson` | The *entire* Firebase service account JSON (Firebase console -> Project settings -> Service accounts). FCM HTTP v1 only; the legacy server-key API was shut down in June 2024. |
| `Push:Apns:KeyId` | Key ID of the APNs auth key (.p8) |
| `Push:Apns:TeamId` | Apple team, default `DZR3FD9ZNT` |
| `Push:Apns:BundleId` | `apns-topic`, default `cz.zcloud.jay` |
| `Push:Apns:PrivateKeyP8` | PEM text of the .p8 file (with the BEGIN/END lines) |
| `Push:Apns:UseSandbox` | `true` only for builds run from Xcode; TestFlight and App Store use production (default `false`) |
| `Push:WebPush:PublicKey` | VAPID public key, base64url uncompressed P-256 point (87 chars); served by `GET /push/webpush-key` |
| `Push:WebPush:PrivateKey` | VAPID private key, base64url 32-byte scalar (43 chars) |
| `Push:WebPush:Subject` | VAPID contact, default `mailto:martin@zcloud.cz` |
| `Push:Gateway:Url` | Private push gateway base URL (https, arch-private-push.md 4.2). Empty = feature off: `GET /push/gateway-key` 404, sealed registrations 400 `unknown_gateway_key`, already sealed devices skipped (not cleared) until they register again |
| `Push:Gateway:ApiKey` | Bearer for the gateway's `POST /v1/push`, same value as the gateway's `Gateway:ApiKey`, at least 32 characters (production validator when the URL is set) |
| `Push:Gateway:PublicKey` | Gateway X25519 public key, base64url 32 bytes; served with its key id by `GET /push/gateway-key`. The API server never holds the private key. Apps seal only to keys pinned in their build |

APNs: HTTP/2 to `api.push.apple.com`, ES256 provider JWT signed with the .p8,
cached 50 min (Apple: refresh at most every 20 min, never older than 60).
Web Push: own RFC 8291 (aes128gcm) + RFC 8292 (VAPID) implementation on
`System.Security.Cryptography`, pinned to the RFC 8291 section 5 vector in
`WebPushTests`. A mismatched VAPID pair disables Web Push at startup.

Generate a VAPID key pair once per environment (keep the private key secret;
changing the pair invalidates every browser subscription):
```bash
openssl ecparam -name prime256v1 -genkey -noout -out vapid.pem
# Push:WebPush:PublicKey
openssl ec -in vapid.pem -pubout -outform DER | tail -c 65 | base64 -w0 | tr '/+' '_-' | tr -d '='
# Push:WebPush:PrivateKey
openssl ec -in vapid.pem -outform DER | tail -c +8 | head -c 32 | base64 -w0 | tr '/+' '_-' | tr -d '='
rm vapid.pem
```
(macOS: `base64` without `-w0`.)

### Channel moderation operator (`/admin/*`)

The operator web signs in with e-mail + authKey + TOTP (`POST /admin/session`).
An account is an operator when it matches EITHER list below; with both empty
every `/admin` route answers 404. The lists are re-checked on every operator
call, so removing an entry (or unlinking the listed device) cuts live sessions.
TOTP MFA must be enabled for the account first (app: Settings -> Account).

| Setting (env: `__` for `:`) | Meaning |
|---|---|
| `Moderation:OperatorAccountIds` | Array of account GUIDs (`Moderation__OperatorAccountIds__0=...`) |
| `Moderation:OperatorHandles` | Array of device handles, case-insensitive (`Moderation__OperatorHandles__0=CT-77NN-3FMS`); the account the device is linked to is the operator |
| `Moderation:SessionMinutes` | Operator token lifetime, default 30 (no refresh) |
| `Moderation:MaxUserReportsPerDay` | User reports one identity may file per 24 h, default 10 |
| `Moderation:UserReportRetentionDays` | Days a user report (with its message evidence) is kept, default 180 (stated in the privacy policy) |

### Encrypted media (`/media/*`)

Contract: `docs/superpowers/specs/2026-11-07-encrypted-media.md`. Large files,
voice, audio and video are encrypted on the client (AES-256-GCM per chunk,
key only inside the Signal message) and relayed through the API in chunks:
each chunk is staged as an Azure block of blob `media/{id}`, `complete`
commits the block list. The server never sees plaintext or keys. Completed
media lives `RetentionHours` after completion, an unfinished upload
`UploadWindowHours` after creation; `MediaCleanupService` deletes blob + row.
Device and account deletion (N09) delete the media of the device(s) at once.
All byte limits are encrypted bytes.

| Setting (env: `__` for `:`) | Default | Meaning |
|---|---|---|
| `Media:MaxFileBytes` | 5368709120 (5 GiB) | Max encrypted size of one file |
| `Media:RetentionHours` | 72 | Completed media lifetime from completion |
| `Media:UploadWindowHours` | 24 | Time to finish an upload |
| `Media:MaxActiveBytesPerDevice` | 10737418240 (10 GiB) | Uploading + completed, not expired, per uploader device |
| `Media:MaxDailyBytesPerDevice` | 21474836480 (20 GiB) | Declared bytes of uploads created in a rolling 24 h (deleted ones count) |
| `Media:MaxUploadsPerDay` | 500 | Uploads created per device in a rolling 24 h |
| `Media:MaxTotalBytes` | 536870912000 (500 GiB) | Whole installation, active bytes |
| `Media:CleanupIntervalMinutes` | 10 | Cleanup period |
| `Media:MaxConcurrentChunkUploadsPerDevice` | 8 | Chunk PUTs one device may have in flight (429 `media_rate_limited` above) |
| `RateLimiting:MediaPermitLimit` | 600 | Requests/min per device on chunk PUT + download GET (policy `media`) |

### Group calls (hub, mesh WebRTC)

Contract: `docs/superpowers/specs/2026-11-08-group-calls.md` (v2, 1.7.0). Voice
and video calls in groups and in channels of a space (a channel is a group),
full mesh (one peer connection per pair, no media server, DTLS-SRTP end to
end). The server keeps only an in-memory roster per group (`GroupCallService`,
singleton) and relays offer/answer/ICE between participants. Hub methods
`StartGroupCall(groupId, video)`, `JoinGroupCall(groupId, callId)`,
`LeaveGroupCall(groupId, callId)`,
`GroupCallSignal(groupId, callId, targetDeviceId, signalType, payload)`,
`RequestGroupCalls()`; events `GroupCall`
(`ring`/`joined`/`state`/`ended`/`sync`, roster entries
`{deviceId, identityId}`, per-call `version`) and `GroupCallSignal`.
WHO belongs to a call is decided only by `GroupCallService.AudienceAsync`
(every device of every human member identity, a pre-1.5.0 row that names a
companion only that device; never bots or bot devices, business groups or
archived channels): any device of a member may call, one device per identity
(`group_call_elsewhere`). A roster seat belongs to the connection that joined
last: only its closing starts the grace, and a leave from another connection
of the device (second browser tab) counts only once it is gone. `GroupEndpoints.NotifyGroupChangedAsync` reconciles
the roster on every membership change, so never send `GroupChanged` another
way. Only devices with capability `gcall1` are rung or pushed (generic
`incoming_call` push with the group id). 1:1 calls are unchanged (phone only).

| Setting (env: `__` for `:`) | Default | Meaning |
|---|---|---|
| `GroupCalls:MaxAudioParticipants` | 6 | Participants in a voice group call |
| `GroupCalls:MaxVideoParticipants` | 4 | Participants in a video group call |
| `GroupCalls:ReconnectGraceSeconds` | 20 | A participant whose SignalR connection dropped stays in the roster this long |
| `GroupCalls:MaxRingIdentities` | 12 | A new call rings/pushes the other members only up to this many identities; above it, banner only |
| `GroupCalls:PushConcurrency` | 8 | Call pushes of one ring sent to the push providers at the same time (online devices ring first, without waiting for any push) |

### EF Core migrations
```bash
# Add migration
dotnet ef migrations add MigrationName --project src/server/CallType.Api --context AppDbContext
# Apply to DB
dotnet ef database update --project src/server/CallType.Api
```

## Database entities (server — PostgreSQL)

| Entity | Purpose | Key |
|--------|---------|-----|
| `Device` | Anonymous device identity + public keys; push registration (`PushToken`, `PushPlatform`, `PushLocale`, `PushRingCalls`, iOS `VoipPushToken`; private push (migration AddSealedPush): `PushPlatform` `gateway` = `PushToken` holds a token sealed to the push gateway, plus `PushProviderClass`, `PushGatewayKeyId`, `VoipPushSealed`, `VoipGatewayKeyId`, bytea `PushKey`; each channel legacy XOR sealed); bots may publish a command menu (`BotCommandsJson`) and run options (`BotRunOptionsJson`), both public plaintext metadata like `DisplayName`, and an inbound policy (`BotInboundMode` `open`/`owners`, uuid[] `BotInboundOwnerIds` (owner identities), `BotInboundSpaceIds`, `BotInboundDirectSpaceIds`, `BotInboundGroupIds`; private, never returned to others); `FormerIdentity` (sticky: its ordinary-group rows once moved to an identity at a link; copied to every later `DeviceListMembers` row so apps before 1.5.0 may leave it out of a fan-out); published capability tokens `Capabilities` (text[], e.g. `spaces1`, spaces A20) | `DeviceId` (Guid) |
| `OneTimePreKey` | Single-use X3DH pre-keys | `Id` (auto), unique(DeviceId, KeyId) |
| `Account` | Optional registered account | `AccountId` (Guid), unique Email |
| `AccountDevice` | Links accounts to devices (multi-device) | Composite(AccountId, DeviceId) |
| `QueuedMessage` | Store-and-forward encrypted message blobs; `BoundIdentityId` (nullable) = the identity a checked-relay copy (identity-bound or own-device relay) was addressed through, such a row is delivered only while the recipient device belongs to it (checked again under the device-list lock at replay) | `Id` (auto), index(RecipientId, CreatedAt) |
| `Group` | Group chat metadata; a channel of a space has `SpaceId`, `Visibility` open/private, `ArchivedAt`, private key `KeyEpoch`, `RekeyPending`/`RekeyPendingSince` (all NULL/default for standalone groups) | `GroupId` (Guid), index(SpaceId) |
| `GroupMember` | Group membership + roles; the row names the IDENTITY (primary device id) and only that row gives rights: `PUT device-list` moves the ordinary-group rows of a newly linked companion to its identity (higher role wins, never `auditor` rows, never a business group; 409 `companion_last_admin` + `groupId` when the link would leave a group without an admin), migration `MoveCompanionGroupRowsToIdentity` did it for stored data; a moved device is marked `DeviceListMember.FormerIdentity` (the hub lets a sender without capability `idmove1`, an app before 1.5.0, leave every COMPANION of an identity that has such a device out of a fan-out, never the primary); 409 `group_device_limit` + `groupId` when the link would put an ordinary group over 256 devices, 409 `business_conversation_required` + `groupId` when it would bring the identity into an ordinary group with somebody its organization forbids (the migration skips groups it would put over 256 devices) | Composite(GroupId, DeviceId) |
| `Space` | Space of channels (arch spec `2026-12-09-spaces/arch-spaces-channels.md` 3.1): `CreatedBy`, soft delete `DeletedAt` (tombstone keeps the id), `DefaultChannelId` (no FK), `KeyEpoch`, `RekeyPending`/`RekeyPendingSince`, `MemberVersion`, settings `MembersCanCreateChannels`, `MembersCanInvite`, `CanvasEdit`, `BotsEditCanvas`. No name column: names live in `SpaceBlob` | `SpaceId` (client generated Guid) |
| `SpaceMember` | Identity (always a primary device id) in a space: `Role` owner/admin/member, `JoinedAt`, provenance `AddedBy`, `InviteId` | Composite(SpaceId, DeviceId), index(DeviceId) |
| `SpaceKeyEpoch` | Commitment (HMAC under the key) + signature of one random space or private channel key, `SignerDeviceId`, `SignerRole` | Composite(SpaceId, ScopeId, Epoch) |
| `SpaceBlob` | E2E sealed `state` (names, order) or `canvas` slot of a space or channel: `Version`, `KeyKind` s/o/p, `KeyEpoch`, `UpdatedBy`, `AuthorRole`, `Ciphertext` (state <= 64 KiB, canvas <= 256 KiB) | Composite(SpaceId, ScopeId, Kind) |
| `SpaceInvite` | Invite link (S05): `CreatedBy` identity, `ExpiresAt?`, `MaxUses?`, `Uses`, `LastUsedAt?`, `RevokedAt?`, `AllowBots`, `AuthTokenHash` (SHA-256 of the link's auth token), `WrappedKey` (opaque grant), `KeyEpoch` (usable only at the current space epoch, else stale). Revoked, expired and used-up rows purged 30 days later (`SpaceCleanupService`) | `InviteId` (client generated Guid), index(SpaceId, CreatedBy) |
| `SpaceRekey` / `SpaceRekeyBlob` | Staged key rotation (A17): scope, target epoch, commitment + signature (null for private to open), `TargetVisibility?`, rotator device, 24 h expiry; staged ciphertext per slot with `BaseVersion`. Deleted at commit or expiry | `RekeyId` / Composite(RekeyId, ScopeId, Kind) |
| `Backup` | Backup metadata (blobs in Azure) | `Id` (auto) |
| `MediaUpload` | Encrypted media metadata (blob `media/{Id}`): uploader device (no FK), encrypted `SizeBytes`, `ChunkSize`, `Status` `Uploading`/`Completed`/`Deleted` (text), `CreatedAt`, `CompletedAt`, `ExpiresAt` (upload deadline, then retention end) | `Id` (random Guid = download capability), index(UploaderDeviceId, CreatedAt), index(ExpiresAt) |
| `ConversationMute` | Per-device mute of a group or 1:1 (push skip) | `Id` (auto), unique(DeviceId, GroupId), unique(DeviceId, PeerPrimaryDeviceId) |
| `Channel` | Public one-way channel (plaintext), soft delete, operator suspension `SuspendedUntil` | `ChannelId` (Guid), unique Handle |
| `ChannelAdmin` | Delegated members, `Role` `admin` or `publisher` (publish + delete own posts only) | Composite(ChannelId, DeviceId) |
| `ChannelReport` | Abuse report (`Category`, optional `ContactEmail`, `GoodFaith`, `Status` open/dismissed/actioned, `DecisionId`); reporter never exposed | `Id` (auto), index(Status, CreatedAt) |
| `ModerationDecision` | Append-only operator decision = statement of reasons | `Id` (auto), index(ChannelId, CreatedAt) |
| `UserBlock` | Identity blocks identity (both primary device ids, FK cascade); the hub drops the blocked identity's copies, call signals and typing to every device of the blocker | `Id` (auto), unique(BlockerPrimaryId, BlockedPrimaryId), index(BlockedPrimaryId) |
| `UserReport` | Report against a user (`Category`, `Reason`, `EvidenceJson` = message texts the reporter's app attached, optional `ContactEmail`, `Status`); reporter never exposed; deleted after `Moderation:UserReportRetentionDays` | `Id` (auto), index(Status, CreatedAt), index(ReporterDeviceId, CreatedAt) |

All timestamps are `DateTimeOffset` (UTC). Server never stores plaintext content.

## API endpoints

| Endpoint | Purpose | Status |
|----------|---------|--------|
| `GET /health` | Health check | ✅ Done |
| `POST /devices` | Register device + upload keys | ✅ Done |
| `GET /devices/{id}/key-bundle` | Fetch key bundle for X3DH; one caller DEVICE takes at most 5 one-time pre-keys per target per hour (in memory), further bundles come without `oneTimePreKey` (signed pre-key X3DH still works) | ✅ Done |
| `GET /devices/{id}/one-time-prekeys/count`, `POST /devices/{id}/one-time-prekeys` | Self only (else 403): count `{count}`; add `{"oneTimePreKeys":[{keyId,publicKey}]}` (1..100 per call, 32-byte keys, max 200 stored) -> `{count}`; 400 `invalid_prekeys`, 409 `duplicate_key_id`. Bots replenish below 20 (spec `2026-11-09-bot-access` A6) | ✅ Done |
| `PUT` / `GET /devices/{id}/bot-policy` | Bot inbound policy, self only and bot only (403, 403 `not_a_bot`): `{"mode":"open"\|"owners","owners":["CT-..."],"ownerIds"?,"spaceIds"?,"directSpaceIds"?,"groupIds"?}` (handles and `ownerIds` together max 50 identities, `spaceIds` max 20, `directSpaceIds` max 20, `groupIds` max 40; the bot must be a member of every listed space and group; 400 `invalid_bot_policy`, 400 `unknown_owner`, 400 `not_a_member`; lists stored only for `owners`) -> 200 `{mode, owners, ownerIds, spaceIds, directSpaceIds, groupIds}` (current handles). Default `open`. With `owners` the hub silently skips the bot's copy (same ack as success) of a 1:1 send unless the sender identity is an owner or a member of a `directSpaceIds` space the bot is in, and of a group send unless an owner identity is a member, the group is in `groupIds`, or it is an OPEN channel of a `spaceIds` space (a private channel only by its own id); specs `2026-11-09-bot-access` A1/A2, spaces `arch-delegation.md` 6 | ✅ Done |
| `GET /devices/{id}/profile` | Public profile by device id, same fields as `GET /devices/by-handle/{handle}`: `{deviceId, userHandle, isBot, displayName}`; 404 unknown, 401 without auth; consumes no pre-key (used by the app to add a 1:1 peer as a contact) | ✅ Done |
| `PUT /devices/{id}/profile` | Set the public profile name, self only (else 403): `{"displayName"}` trimmed (ordinary blanks), max 60 characters, null or blank clears it; one visible line: control characters (also CR, LF, TAB), U+2028/U+2029 and the bidi override/isolate controls (U+202A..U+202E, U+2066..U+2069) anywhere in the raw value, also at its ends, answer 400 `invalid_display_name` (a name reaches other people's apps and the prompt of agent bots; stored rows are not rewritten, bots clean names themselves); 204 | ✅ Done |
| `POST /accounts` | Register account (Argon2id) | ✅ Done |
| `POST /accounts/login` | Authenticate | ✅ Done |
| `POST /accounts/{id}/devices/{id}` | Link device to account | ✅ Done |
| `GET /accounts/{id}/devices` | List linked devices | ✅ Done |
| `POST /groups` | Create group: the creator and every `memberDeviceIds` entry are stored as identities (a companion id = its primary), so any linked device creates a group for its identity; business policy decided for the identities, uncached; 409 `group_device_limit` when the members' devices would exceed 256 (hub fan-out cap) | ✅ Done |
| `GET /groups/{id}/members` | List members | ✅ Done |
| `PUT /groups/{id}/members` | Add member (admin by identity: any linked device of an admin; the member is stored as its identity); business policy decided for the identities, uncached; 409 `group_device_limit` when the members' devices would exceed 256 (hub fan-out cap) | ✅ Done |
| `DELETE /groups/{id}/members/{id}` | Remove member (admin), or leave: any device of the member's own identity may remove it, a companion by removing its primary; last admin gets 409 `code: last_admin`, auditor 409 `auditor_immutable` | ✅ Done |
| `PUT` / `GET /devices/{id}/bot-commands` | Bot command menu `{"commands":[{"command","description"}]}`: PUT only by the bot itself (403, 403 `not_a_bot`, 400 `invalid_bot_commands`; empty list clears), GET by any device (empty for a non-bot, 404 unknown) -> `{commands, run}` with the additive `run` options below | ✅ Done |
| `PUT /devices/{id}/bot-run-options` | Bot run options (self only, bot only: 403, 403 `not_a_bot`): `{"models":[{"id","label"}],"efforts":[...],"defaultModel"?,"defaultEffort"?,"steer"?:"native"\|"restart"\|"queue","stop"?,"data"?:{"processing","retention"}}` (models 0..20, efforts 0..6, defaults must be listed, steer default `queue`, stop default false; 400 `invalid_bot_run_options`; nothing set = clear) -> 200 stored object. Public, read as the additive `run` field of `GET /devices/{id}/bot-commands` (`null` when none); spaces `arch-steering-model.md` 2.2 | ✅ Done |
| `PUT /devices/{id}/push-token` | Register push (self only, else 403): `{"platform":"fcm"\|"apns"\|"webpush","token","locale"?,"ringCalls"?}`; APNs = 64..200 hex, Web Push = `PushSubscription.toJSON()` as a JSON string (https endpoint, keys), max 2048; `ringCalls: true` (FCM only, else stored false) = the Android app rings on data-only call pushes; 400 `invalid_platform` / `invalid_token` / `invalid_locale`; sealed body (arch-private-push 4.1) `{"platform":"gateway","class":"fcm"\|"apns"\|"webpush","token":"<sealed base64url, max 4096>","keyId","pushKey":"<base64 32 bytes>","locale"?,"ringCalls"?}`, 400 `invalid_class` / `invalid_push_key` / `unknown_gateway_key`; each body replaces the other form of the alert channel in one UPDATE; 204 | ✅ Done |
| `DELETE /devices/{id}/push-token` | Clear token, platform, locale, `ringCalls` AND the VoIP token, raw and sealed, plus `PushKey` (self only, idempotent), 204 | ✅ Done |
| `PUT` / `DELETE /devices/{id}/voip-token` | iOS PushKit token for call ringing (self only, else 403): `{"token"}` 64..200 hex, stored lowercase, or sealed `{"platform":"gateway","token","keyId","pushKey"}` (max 1024); 400 `invalid_token` / `invalid_platform` / `invalid_push_key` / `unknown_gateway_key`; each form replaces the other in one UPDATE; 204. DELETE (idempotent) clears both forms | ✅ Done |
| `GET /push/webpush-key` | Anonymous, `{"publicKey"}` VAPID key (base64url) for `PushManager.subscribe`; 404 when Web Push is not configured | ✅ Done |
| `GET /push/gateway-key` | Anonymous, `{"keyId","publicKey","platforms":["fcm","apns","apns-voip","webpush"]}` of the private push gateway; 404 `gateway_not_configured` when `Push:Gateway:Url` is empty (clients register legacy) | ✅ Done |
| `PUT /groups/{id}/bot-talk` | Bot conversation setting (admin); optional `botsReadAll` / `replyWithoutMention` (group topics T3/T4, omitted = kept) | ✅ Done |
| `PUT /groups/{id}/members/{deviceId}/role` | Promote/demote admin (`deviceId` may be any device of the member, the row is its identity; admin; `last_admin`, `bot_cannot_be_admin`, `auditor_immutable`, `not_a_member`, `invalid_role`), sends `GroupChanged` (spec 2026-11-13-group-topics S1) | ✅ Done |
| `PUT /groups/{id}/topic` | Record a new topic version (admin by identity, `updatedBy` = the identity also when a companion sets it; content stays E2E; `business_group` 409), sends `GroupChanged`; `GET /groups/{id}` returns `topic` (S2/S3) | ✅ Done |
| `PUT /groups/{id}/mute`, `PUT /mutes/direct/{id}`, `GET /mutes` | Per-device mute (push skip) | ✅ Done |
| `POST /calls/pending/{callId}/decline` | Decline a call that rings on this device from its ring push, without the hub (call ringing spec R7, since 1.9.0): self only (device from the JWT), rate policy `api`, 204 always (no-op when nothing is pending, so a retry and a second decline over the hub are safe); an online caller gets the same `hangup` / `declined` as from hub `DeclinePendingCall`. The device does NOT become online. Used by the Android push isolate when Jay is not running | ✅ Done |
| `GET /messages/pending`, `POST /messages/ack` | Background sync (spec `2026-12-19-background-sync`), self only (device from the JWT), rate policy `api`: `GET ?after=<cursor>&limit=<1..50>` -> `{"messages":[{cursor,messageId,senderId,senderPrimaryId,encryptedBody,createdAt,groupId}],"more"}` in queue row order, hub `ReceiveMessage` field names plus an opaque `cursor`, at most 50 rows / about 4 MiB per page; read only (no delete, the device does NOT become online, pushes keep coming); identity-bound rows (space keys) are never returned and leave only over the hub. `POST {"items":[{senderId,messageId}]}` (1..100) -> 204, same as the hub's `AcknowledgeMessage`, idempotent. 400 `invalid_request`. An app before 1.8.0 does not call them | ✅ Done |
| `POST /backups` | Upload backup metadata | ✅ Done |
| `GET /backups/{accountId}` | List backups | ✅ Done |
| `GET /turn/credentials` | Time-limited TURN credentials | ✅ Done |
| `POST /media` | Create an encrypted media upload `{"size","chunkSize"}` (encrypted bytes, chunk 1 MiB+16..8 MiB+16) -> 201 `{id, chunkSize, chunkCount, uploadExpiresAt}`; 400 `invalid_media_size`, 413 `media_too_large`, 409 `media_quota_exceeded`, 429 `media_rate_limited`, 503 `media_storage_full` | ✅ Done |
| `PUT /media/{id}/chunks/{index}` | Stage one encrypted chunk (raw body, exact length), uploader only (else 404 `media_not_found`), rate policy `media`; 400 `invalid_chunk`, 409 `media_not_uploading`, 410 `media_expired`; 204 | ✅ Done |
| `GET /media/{id}/upload` | Resume state `{id, status, chunkCount, received, uploadExpiresAt, expiresAt?}`, uploader only | ✅ Done |
| `POST /media/{id}/complete` | Commit chunks -> 200 `{id, size, expiresAt}` (idempotent); 409 `media_incomplete` + `missing` | ✅ Done |
| `DELETE /media/{id}` | Cancel/delete (blob gone, row `Deleted` until createdAt + 24 h for the daily caps), uploader only, 204 idempotent | ✅ Done |
| `GET /media/{id}` | Download by ANY authenticated device (id = capability), 200 or 206 for `Range: bytes=a-`/`a-b`, `Cache-Control: no-store`, rate policy `media`; 404 `media_not_found`, 410 `media_expired` | ✅ Done |
| `POST /channels/{id}/report` | Abuse report with `category`/`contactEmail`/`goodFaith`, 200 receipt `{reportId, createdAt}` | ✅ Done |
| `GET /channels/reports/mine`, `GET /channels/{id}/moderation` | Reporter outcome / statements of reasons for owner, admin, publisher | ✅ Done |
| `PUT /channels/{id}/admins/{deviceId}` | Owner appoints `admin` or `publisher` (body `{"role"}` optional); bot posts labelled `byBot`, limited by `Channels:MaxBotPostsPerDay` (429 `bot_post_limit`); suspended channel -> 403 `channel_suspended` | ✅ Done |
| `POST /admin/session`, `/admin/*` | Operator moderation API (allowlist `Moderation:OperatorAccountIds` or `Moderation:OperatorHandles` + TOTP, token `scope=moderation` valid only on `/admin/*`): summary, report queue, case detail, decisions (+ CSV log), channel search, attachments | ✅ Done |
| `PUT` / `DELETE /blocks/{deviceId}`, `GET /blocks` | Block a user's identity (400 `cannot_block_self` / `block_limit`, 404 `unknown_device`; blocking deletes their undelivered queued messages to you; the hub then drops their messages, calls and typing to all your devices without telling them); list `{"blocks":[{deviceId,userHandle,displayName,isBot,createdAt}]}`. Spec `2026-11-14-go-live` | ✅ Done |
| `POST /users/{deviceId}/report` | Report a user `{category,reason,contactEmail?,goodFaith?,groupId?,messages?:[{messageId?,sentAt?,text}]}` (max 20 texts of 4000 chars), 200 `{reportId,createdAt}`; 429 `report_limit_reached` per identity per day | ✅ Done |
| `GET /admin/user-reports`, `PUT /admin/user-reports/{id}/status` | Operator queue of user reports (never the reporter), resolve as `dismissed`/`actioned` | ✅ Done |
| `DELETE /devices/{id}[?includeCompanions=true]`, `GET /devices/{id}/export` | Delete this device (a primary may take its companions along; a deleted companion's uncollected identity-bound key hand-offs for the other devices of its own identity stay queued, everything else it sent is deleted; reports it filed lose their contact e-mail); device-scope GDPR export for anonymous devices (`GET /accounts/{id}/export` also lists groups, mutes, blocks, user reports) | ✅ Done |
| `POST /spaces`, `GET /spaces`, `GET` / `PATCH` / `DELETE /spaces/{id}` | Spaces A1-A5 (arch spec `2026-12-09-spaces/arch-spaces-channels.md` 3.2): create stores space, owner, open default channel, key commitment and both sealed `state` blobs in one transaction (409 `space_exists`, `channel_exists`, `space_limit`, 413 `blob_too_large`, 400 `invalid_key`/`invalid_blob`); list; `SpaceDto` (roster identical for every member, private channels only to their members and owner/admins); settings (400 `invalid_setting`); soft delete by the owner. 404 `space_not_found` for unknown, deleted or foreign; 403 `not_allowed`. Every space, channel, invite, rekey and group management endpoint authorizes by IDENTITY since 1.5.0: a companion has its primary's role, member rows stay primary ids, the device is recorded only as signer/author (spec `2026-12-17-any-device-management.md`; the old 403 `companion_cannot_manage_groups` is no longer produced). The identity is read again under the space row lock (A1: the identity lock): 409 `identity_changed` when the device was removed from or moved to another device list while the request waited | ✅ Done |
| `PUT /spaces/{id}/members`, `DELETE /spaces/{id}/members/{deviceId}`, `PUT /spaces/{id}/members/{deviceId}/role` | A6-A8: add (human into every open channel, bot only the space; 409 `already_member`, `space_full`, `space_limit`, `space_device_limit`, `business_conversation_required`, 400 `device_not_found`); leave/remove (cascade over channels, manager promotion, `RekeyPending`, `MemberVersion`; 409 `owner_must_transfer`, 404 `not_a_member`); role/transfer under the space row lock (400 `invalid_role`, `bot_cannot_be_admin`) | ✅ Done |
| `POST /spaces/{id}/channels`, `PATCH` / `DELETE /spaces/{id}/channels/{groupId}`, `PUT /spaces/{id}/default-channel`, `PUT /groups/{id}/space` | A9-A13: create open/private channel with its sealed name (400 `not_a_space_member`, `invalid_visibility`; 409 `channel_exists`, `channel_limit`, `rekey_pending`, `space_device_limit`, `business_conversation_required`); archive (409 `default_channel`); delete; default channel (409 `invalid_default_channel`); move a standalone group into a space as a private channel (409 `members_not_in_space` + `missing`, `non_primary_members` + `count`, `business_group`, `already_in_space`) | ✅ Done |
| `POST` / `GET /spaces/{id}/invites`, `DELETE /spaces/{id}/invites/{inviteId}`, `PUT /spaces/{id}/invites/{inviteId}/key`, `POST /spaces/invites/preview`, `POST /spaces/join` | A14-A16 (S05): create (owner/admin, members when `membersCanInvite`, never a bot member; no expiry for owner/admin only; 400 `invalid_invite`; 409 `invite_exists`, `stale_key_epoch`, `rekey_pending`, `invite_limit` 50); list (owner/admin all, others own, with `stale`); revoke (creator, owner, admin); re-wrap after a rotation (creator only). A companion joins for its identity (409 `identity_changed` when a link moved it meanwhile). Preview and join on rate policy `auth`: one 404 `invite_not_found` for unknown, wrong token, revoked, expired, used-up, stale and deleted; join is one transaction into the default and every open channel (a bot only with `allowBots`, else 403 `bots_not_allowed`, into the default channel only), admission and capacity like A6 | ✅ Done |
| `POST /spaces/{id}/rekey`, `PUT /spaces/{id}/rekey/{rekeyId}/blobs/{scopeId}/{kind}`, `POST /spaces/{id}/rekey/{rekeyId}/commit` | A17 staged rotation (S05): begin (409 `stale_key_epoch`, `rekey_in_progress`, `default_channel`, `rekey_pending` for private to open; 400 `invalid_visibility`), stage (409 `version_conflict`, 400 `invalid_slot`, 404 `rekey_not_found`), commit in one transaction under the space row lock (409 `membership_changed` + `memberVersion`, `rekey_incomplete` + `missing`, `version_conflict` + `current`, `stale_key_epoch`); `targetVisibility` switches a channel open/private with the keys and blobs; only a commit clears `RekeyPending` | ✅ Done |
| `GET` / `PUT /spaces/{id}/blobs/{scopeId}/{kind}` | A18/A19 (S05): member of the scope reads (404 `no_blob`); write with `baseVersion` + `keyEpoch` (409 `version_conflict` + `current`, `stale_key_epoch`, `rekey_pending`; 413 `blob_too_large`); role gate: state = owner/admin or channel manager, canvas = owner/admin and, for a channel canvas, its channel managers (recorded `manager`), members when `canvasEdit=members`, bots when `botsEditCanvas` (403 `canvas_edit_not_allowed`); any device of an allowed identity writes (since 1.5.0 also `state` from a companion) | ✅ Done |
| Group endpoints on a channel | `PUT /groups/{id}/members/{id}/role` 409 `derived_role`; `PUT /groups/{id}/members` 409 `not_a_space_member`, `open_channel` (humans), `already_member`, 200 `{message, deviceId}` with the identity that was added (the request may name a companion); `DELETE /groups/{id}/members/{id}` 409 `open_channel` for humans of an open channel, private removal sets `Groups.RekeyPending` and promotes a manager; `GET /groups/{id}` gains `space: {spaceId, visibility, archived}`. All through `ChannelMutationService` | ✅ Done |
| `PUT /devices/{id}/capabilities`, `POST /devices/capabilities/query` | A20/A21: self only (also a companion), full list of <= 16 tokens `^[a-z0-9_.-]{1,24}$` (400 `invalid_capabilities`), 204; query <= 256 ids -> `{"<deviceId>": [..]}`, unknown omitted (400 `invalid_request`) | ✅ Done |
| `SignalR /hub` | Message relay, typing, call signaling; `Ping()` = the app's liveness probe, does nothing (an older server answers `Failed to invoke 'Ping'`, which proves the same; spec `2026-12-15-send-reliability` C4); call ringing for offline callees (`RequestPendingCalls`, `DeclinePendingCall(callId)`, signals `ringing` / `cancelled`). Spaces: event `SpaceChanged {spaceId, reason, scopeId?}` (reasons `state`, `settings`, `canvas`, `key`, `channels`, `members`, `removed`, `deleted`; a private channel id only to its members, owner and admins); group sends to an archived channel fail with `channel_archived`. A fan-out whose required device set is empty (the sender is the only member and has no other device) is accepted with no payloads and stores nothing; with a non-empty required set an empty declaration still answers `device_list_stale` (spec `2026-12-15-send-reliability` A3). `PUT /devices/{id}/device-list` answers 409 `space_device_limit` (+ `spaceId`) when a new companion would push a channel of the identity's spaces over 256 devices. | ✅ Done |
| `GET /devices/{id}/device-list[?own=true]` | Any authenticated device: the signed list `id` is in (primary or companion, same list), 404 when none. `own=true` = the list `id` SIGNED as a primary, also when it is a companion of another identity by now (a peer needs the final empty list of a former primary to accept its move), 404 when it never signed one | ✅ Done |
| `SignalR /hub` own-device relay | `SendReliableOwnDeviceMessageSilent(recipientDeviceId, messageId, encryptedBodyBase64)`: like `SendReliableMessageSilent` (never a push), but stored and delivered only while sender and recipient are devices of ONE identity in the current device lists, else `HubException` `not_own_device` (nothing stored, device ids logged, never content). Check, insert and live delivery hold the device-list write lock shared (`PUT device-list` holds it exclusively), the row records the identity (`QueuedMessage.BoundIdentityId`), and a `PUT device-list` that removes a companion deletes the unacknowledged 1:1 messages (`GroupId` null) the identity's devices had queued for it plus every row bound to the identity, whoever sent it. A removed or deleted companion that signed a current space or channel key, or sealed a blob, sets `RekeyPending` on those scopes (`SpaceChanged` reason `key`), so a device still listed re-signs them. The app sends space keys for its own devices only this way, with no fallback on an old server, and, once C2 is switched on (deferred to 1.6.0: `identityKeyCopyEnabled` in the app is off in 1.5.0, so no app sends it and none publishes `idkey1`), also the identity signing key (`identity-key`, only to devices that published capability `idkey1`; spec `2026-12-17-any-device-management.md` C2). Since 1.5.0 the app uses `SendReliableOwnIdentityMessageSilent(identityId, recipientDeviceId, messageId, encryptedBodyBase64)`: same relay, same error, and BOTH devices must be devices of the named identity (two companions moved together to another identity are refused the former identity's keys, review 13); the identity signing key goes only this way, a space key falls back to the unnamed method on an older server. Spaces arch spec 5.4 | ✅ Done |
| `SignalR /hub` identity-bound relay | `SendReliableIdentityDeviceMessageSilent(recipientIdentityId, recipientDeviceId, messageId, encryptedBodyBase64)`: like `SendReliableMessageSilent` (never a push; same business and block rules, the business policy evaluated for the two identities resolved under the device-list lock, uncached; bot inbound policy as for 1:1, and a bot in mode `owners` also takes it from an identity that shares a not deleted space with it, because space keys come from whoever rotates; the plain relays keep the strict rule), but stored and delivered only while `recipientDeviceId` is `recipientIdentityId` itself or one of its companions in the current device lists, else `HubException` `not_identity_device` (nothing stored, ids logged, never content). Check, insert and live delivery hold the device-list write lock shared; the row records the identity (`QueuedMessage.BoundIdentityId`), `PUT device-list` deletes the bound rows of a removed companion and the replay skips and deletes a bound row whose device left the identity (each bound row is re-checked under the shared list lock right before it is sent). The app and the bot runtime send every `space-key` for ANOTHER member this way; on an old server the key goes to the member's primary only. Spec `2026-12-17-any-device-management` | ✅ Done |
| `SignalR /hub` identity-bound relay | `SendReliableIdentityDeviceMessageSilent(recipientIdentityId, recipientDeviceId, messageId, encryptedBodyBase64)`: stored and delivered only while the device is in the named identity's current list, else `HubException` `not_identity_device`; the row is bound (`BoundIdentityId`), deleted when the recipient is revoked and re-checked at replay. Business policy, bot inbound policy (plus identities sharing a space with the bot) and user blocks apply, a dropped send gets the same ack. Since 1.6.0 the app sends EVERY single-device control message for another identity this way (space keys, bot delegation lists and requests, run queries, key requests); on an old server only the identity's primary through the plain silent relay, and a signed delegation list not at all. Spec `2026-12-17-any-device-management` "One delivery rule" | ✅ Done |
| `SignalR /hub` silent sends | `SendReliableMessageSilent`, `SendReliableGroupMessageSilent`, `SendReliableDirectFanoutSilent`, `SendReliableGroupFanoutSilent`: same arguments, validation, storage and delivery as the plain `SendReliable...` method, but never the "New message" push to an offline device. Separate names because SignalR binds arguments by count (an optional argument would break old clients); a new client on an old server gets `Failed to invoke '<name>'` and falls back to the plain method. Nothing stored, no migration. Bots send every reaction silently; the app does not use it. Spec `2026-11-11-bot-ack-reactions` N1 | ✅ Done |
| `SignalR /hub` group calls | `StartGroupCall`, `JoinGroupCall`, `LeaveGroupCall`, `GroupCallSignal`, `RequestGroupCalls` (answers one `sync` event, also empty); events `GroupCall` (types `ring`, `joined`, `state`, `ended`, `sync`, `drop`), `GroupCallSignal` (spec 2026-11-08 v2; signals go to the connection the target's call lives on, events to every live connection of the device; `PUT /blocks/{id}` during a call cuts the pair with `drop` to the blocker, repeated when that device rejoins; a call button in a second tab of the device moves the seat there and the tab that held it gets `ended` with reason `moved`); errors `not_a_group_member`, `group_call_business_unsupported`, `group_call_bot`, `channel_archived`, `group_call_full`, `group_call_elsewhere`, `group_call_not_found`, `not_in_group_call`, `invalid_group_call_signal`, `business_conversation_required` | ✅ Done |

## Conventions

- **Backend:** C# minimal API, one file per endpoint group. No controllers.
- **Client:** Feature-first folders. Provider for state management.
- **E2EE:** All messages encrypted client-side. Server = opaque relay.
- **Comments:** Write comments explaining WHY for non-obvious decisions.
  This is a firm project requirement — do not skip.
- **Tests:** Both unit and integration tests required. Integration tests use
  real PostgreSQL via Testcontainers (Docker required). No mocking the DB.
- **Timestamps:** Always `DateTimeOffset`, always UTC.

## Key design decisions

1. **Store-and-forward model** — server holds encrypted messages until
   delivered (max 30 days), then deletes. Not permanent storage.
2. **Signal Protocol for E2EE** — X3DH key agreement + full Double Ratchet
   in pure Dart (`cryptography` package). The initiator's first messages are
   pre-key messages carrying the X3DH prologue, so the responder establishes
   its session from the first incoming message (see `session_manager.dart`
   for the wire format). **Known limitations:** no header encryption, no
   signed pre-key signature verification (server doesn't store it), Sender
   Keys for groups pending. Document limits honestly anywhere user-facing.
3. **Anonymous identity** — device generates UUID + key pair. User Handle
   (`CT-XXXX-XXXX`) for human-readable discovery. QR code for contact exchange.
4. **Backup encryption** — independent passphrase-derived key (Argon2id).
   Server never sees backup content. Only for registered users.
5. **TURN provider is pluggable** — `ITurnCredentialProvider` with two
   implementations: `CloudflareTurnCredentialService` (Cloudflare TURN; no
   relay to operate, UDP/TCP/TLS included, config `Turn:Cloudflare:KeyId` +
   `Turn:Cloudflare:ApiToken`) and `TurnCredentialService` (HMAC shared-secret
   for self-hosted coturn / DeskShare.Turn from RemoteDesktopNet). The client
   response shape is identical; DTLS-SRTP keeps media end-to-end encrypted
   regardless of who relays it.
6. **Azure Container Apps** (not Functions) — persistent WebSocket connections
   needed for SignalR. Functions have cold start + execution time limits.

## Related projects

- **RemoteDesktopNet** (`C:\GIT\ZCLOUD\RemoteDesktopNet`) — provides
  DeskShare.Stun and DeskShare.Turn servers. RFC 5389/5766 compliant .NET 8
  implementations with HMAC-SHA1 auth. CallType uses these for WebRTC
  NAT traversal.

## Spec & plan

- Full design spec: `docs/superpowers/specs/2026-05-28-calltype-design.md`
- Implementation plan (26 tasks, 7 phases): `docs/superpowers/plans/2026-05-28-calltype-implementation.md`
