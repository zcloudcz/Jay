# Payloads (inside the envelope)

The plaintext of every envelope is one UTF-8 JSON object, the payload.
Sources of truth: the codecs in `src/client/calltype_protocol/lib/messaging/`,
the app's sender (`ChatController`) and receiver (`MessageInboxService`),
the bot runtime (`src/bots/calltype_bot`) and the feature specs linked per
type. This file is the summary a foreign implementation needs; where a spec
has more detail it is linked, not copied.

General rules:

- All keys are additive: a receiver ignores keys it does not know.
- Invalid OPTIONAL data degrades to "absent" (the message still shows its
  text); an invalid control message is acknowledged and dropped.
- A receiver that does not know a `type` must NOT acknowledge the message
  (the app throws, the message stays queued on the server). That is how old
  clients behave for types added later.

## Common payload (version 1)

| Key | Type | Required | Meaning |
|---|---|---|---|
| `v` | int | yes | `1`. Any other value: the message is rejected. |
| `id` | string | yes | Message id (UUID). Must equal the outer `messageId` of the delivery. |
| `type` | string | no, default `text` | One of the types below. |
| `body` | string | yes | Type-specific; always a string (JSON-in-a-string for structured types). |
| `groupId` | string or null | yes for groups | Must equal the outer `groupId` (null for 1:1); a mismatch is rejected. |
| `groupName` | string or null | no | Group title for a receiver that does not know the group yet. |
| `createdAt` | string | no | ISO 8601 UTC send time on the sender's clock. Missing or invalid: receive time. |
| `to` | string | own copies | Direct conversation id for a copy sent to the sender's OWN other devices (multi-device). Honoured only when the sender is a verified device of the receiver's own identity. |
| `replyTo` | object | no | `{"id", "senderId", "preview"}`, all strings. The quote is the sender's claim; receivers cut `preview` to 140 characters and drop a malformed `replyTo` silently. |
| `forwarded` | bool | no | `true` marks a forwarded message. |
| `mentions` | list | no | Identity ids (lower case), max 50, `text` only. |
| `actions` | list | no | Bot buttons `{"id", "label"}`, max 8, id `^[A-Za-z0-9_.:-]{1,64}$`, label 1..40 characters. Rendered only under a BOT's message. |
| `action` | object | no | Button press `{"messageId", "id"}` on a `text` message; `body` = the label. |
| `editOf` | string | `edit` | Target message id. |
| `interim` | bool | no | `true` on a `text` or an `edit` of a bot: the text is a status of work in progress ("Working on it...", a partly streamed answer) and more edits of the same message follow. The last edit carries no `interim`. Apps ignore the key; a bot never takes an interim text as addressed to it. |
| `answerOf` | string | no | On a `text` of a bot: this message stands in for the final edit of the sender's message with this id, whose send failed and may have arrived anyway. Apps ignore the key (they show the message). A bot starts at most one turn for the target, its edits and its stand-in together, and reads the key only for the sender's own message of the same conversation. |
| `media` | object | no | Encrypted media descriptor, see `media` below. |
| `poll` | object | no | Poll, see `poll` below. |
| `thread` | object | no | Thread reply or thread event (group conversations only), see "Threads" below. |
| `run` | object | no | Per-message model, effort and busy mode for ONE addressed bot, see "Run options" below. |
| `ask` | object | no | Structure of an `ask:` message to a bot, see "`ask:` messages" below. |

Mentions, buttons and edits: `docs/superpowers/specs/2026-11-05-agent-messaging-contract.md`
(section 1) and `lib/messaging/agent_payload.dart`.

Example:

```json
{"v":1,"id":"3f0c6c1e-6a43-4b8e-9b1f-0d7c1c2f5a10","body":"Hi @Bob","type":"text",
 "groupId":null,"groupName":null,"createdAt":"2026-11-08T10:15:00.000Z",
 "to":"8a1d...","mentions":["8a1d..."],"replyTo":{"id":"...","senderId":"...","preview":"earlier text"}}
```

## Types

### `text`

`body` = the text. May carry `mentions`, `actions` (from bots), `action`,
`replyTo`, `forwarded`, and the `media` or `poll` objects below.

### `media` (sent as `text` + `media`)

Sent as `type: text` with a human-readable fallback `body` (old clients show
it) plus a `media` object. A receiver that understands it stores a media
message; an invalid object or a newer `v` keeps the fallback text. Media wins
when a message carries both `media` and `poll`.

`media` (version 1): `v` (1), `id` (relay media id), `kind`
(`image`/`video`/`audio`/`voice`/`file`; unknown kinds are shown as `file`), `name`, `mime`, `size`
(bytes), `sha256` (base64), `key` (base64, 32 bytes), `nonce` (base64, nonce
prefix), `chunkSize`; optional `expiresAt` (ISO 8601), `durationMs`, `width`,
`height`, `thumbnail` (base64), `waveform` (base64), `caption`. Chunked
encryption, sizes and limits: `docs/superpowers/specs/2026-11-07-encrypted-media.md`.

### `poll` (sent as `text` + `poll`)

Same pattern: `type: text`, fallback `body`, plus
`"poll": {"v": 1, "question": "...", "options": ["...", "..."], "multiple": false}`.
2 to 10 distinct options, question 1..300 and options 1..100 characters,
already trimmed (an untrimmed value makes the poll invalid, the fallback text
stays). Not used in business conversations. Spec:
`docs/superpowers/specs/2026-11-08-chat-extras.md`, code `lib/messaging/poll.dart`.

### `poll-vote` (control)

`body` = JSON string `{"pollId": "<poll message id>", "options": [0, 2]}`:
sorted distinct option indexes; an empty list withdraws the vote. Per voter
the vote with the newest `createdAt` wins (an older one arriving late is
ignored).

### `file`

`body` = JSON string `{"name": "...", "data": "<base64 bytes>", "caption": "..."}`
(`caption` optional), at most 256 KiB of data. The older inline attachment;
new clients send `media`.

### `call-event` (business groups)

Sent by each participant when a call ends, to the group including the
auditor device. `body` = JSON string with exactly the 7 keys `callId`,
`role` (`caller|callee`), `peerDeviceId`, `startedAt`, `endedAt` (or null),
`media` (`audio|video`), `outcome` (`completed|missed|rejected|failed|unavailable`).
Spec: `docs/superpowers/plans/2026-09-18-business-mode-contracts.md`, section
"Call event wire format".

### `delete` (control)

`body` = id of the message to delete for everyone. Applied only when the
target is in the same conversation and the authenticated sender is the
target's sender. Never creates a message.

### `edit` (control)

`body` = the full new text, `editOf` = target id, optional `actions`
(present = replace the buttons, empty list = remove them, absent = keep).
Applied only to an existing, not deleted `text` message of the same sender,
and only if `createdAt` is newer than the last applied edit.

A bot keeps no history, so it applies nothing. It treats an edit without
`interim` as a message of the edit's sender when the edit NEWLY addresses
it: at most one turn per target message, rules in
`docs/superpowers/specs/2026-12-15-mentions-and-channel-members.md`
section 4a. A bot sends `thread` (a plain reference, no event) with an edit
of a message it sent in a thread; a receiving bot places the edit in the
thread it recorded for the target and reads the edit's own `thread` only
for a target it never saw.

### `reaction` (control)

`body` = JSON string `{"targetId": "<message id>", "emoji": "<one emoji>"}`;
`emoji` = `""` removes the sender's reaction. Exactly one emoji grapheme, at
most 32 UTF-16 code units; target id at most 64 characters. Spec:
`docs/superpowers/specs/2026-11-07-message-reactions.md`, code
`lib/messaging/reaction.dart`.

### `pin` (control)

`body` = JSON string `{"targetId": "<message id>", "pinned": true}`;
`false` unpins. At most 3 pins per conversation are shown. Spec:
`docs/superpowers/specs/2026-11-08-chat-extras.md`, code `lib/messaging/pin.dart`.

### Own-device sync (control, only between devices of ONE identity)

Accepted only from a verified device of the receiver's own identity and only
in a direct (non-group) delivery; anything else is acknowledged and dropped.
Spec: `docs/superpowers/specs/2026-11-08-contact-sync.md`.

- `contact-sync`: `body` = JSON string, one of
  - `{"op": "upsert", "contacts": [Contact, ...]}`
  - `{"op": "snapshot", "contacts": [Contact, ...], "conversations": [Conversation, ...]}`
  - `{"op": "remove", "deviceIds": ["..."], "changedAt": <ms>}`

  `Contact = {"deviceId", "userHandle", "displayName" (string or null),
  "isBot", "addedAt" (ISO 8601), "nameChangedAt" (ms, 0 = never)}`;
  `Conversation = {"id", "type" ("direct"|"group"), "title",
  "organizationId", "organizationName"}`. At most 2000 entries per list; a
  bigger snapshot is split into several messages. Identity keys, `verified`
  and sessions are never synced. Code: `lib/messaging/contact_sync.dart`.
- `contact-sync-request`: `body` = `"{}"`; asks the primary for a snapshot.
- `history-transfer`: `body` = JSON string `{"transferId", "targetDeviceId",
  "mediaId", "size", "sha256", "sourceEphemeralKey", "wrappedKey"}` (binary
  fields base64). `wrappedKey = AES-256-GCM(HKDF-SHA256(X25519(source
  ephemeral, target ephemeral), salt empty, info "CallType-HistoryTransfer-v1",
  32), archive key (32) || media nonce prefix (7))` as `nonce || ct || tag`.
  The target's ephemeral key comes from its QR code
  `calltype://history-transfer?v=1&d=<deviceId>&t=<transferId>&k=<key>`
(`k` = base64url without padding).
  Code: `lib/messaging/history_transfer.dart`.
- `history-transfer-done`: `body` = JSON string `{"transferId": "..."}`.
- `read-state`: `body` = JSON string `{"v": 1, "conversationId": "...",
  "readUpTo": <ms>}`: this identity has read the conversation up to the
  incoming message with that `createdAt` (ms since epoch). Receivers keep
  the maximum per conversation, lower their unread count to the incoming
  messages after it and cancel the conversation's notification when it
  reaches 0. Never raises an unread count. Spec:
  `docs/superpowers/specs/2026-11-09-auto-resend-read-sync.md`, code
  `lib/messaging/read_state.dart`.
  Version 2 is the read state of ONE thread: `{"v": 2, "conversationId":
  "<group id>", "threadRoot": "<root message id, 1..64>", "readUpTo": <ms>}`.
  `readUpTo` only grows, never raises an unread count, and a state for a
  thread the device does not know yet is kept as a pending marker (at most
  200 per conversation). A `v: 1` body never names a thread (a `threadRoot`
  key there is ignored). Old devices accept only `v: 1`, so they drop `v: 2`
  silently instead of lowering the main unread count. Spec:
  `docs/superpowers/specs/2026-12-09-spaces/arch-threads.md` section 4.
- `chat-deleted`: `body` = JSON string `{"v": 1, "conversationId": "...",
  "deletedAt": <ms>}`: this identity deleted the conversation (on this side
  only, not for the other participants) at that moment. Receivers delete the
  messages of that conversation with `createdAt <= deletedAt` together with
  their reactions, pins and votes, and drop the conversation row when nothing
  is left; a later message survives. An unknown conversation is ignored. Spec:
  `docs/superpowers/specs/2026-11-09-delete-chats-contacts.md`, code
  `lib/messaging/chat_deleted.dart`.

### Space key messages (control, single-device sends to capable devices)

Sent with `SendReliableMessageSilent` to each device of ONE identity that
published the capability `spaces1`, never by group fan-out; `groupId` is
null and `to` is the target identity. Never exported, never forwarded; the
app stores a `control:<id>` marker only. Spec:
`docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md` 5.4, code
`lib/messaging/space_key.dart`, key layout in crypto.md "Spaces".

- `space-key`: `body` = JSON string `{"v": 1, "spaceId": "...", "keys":
  [{"scopeId": "...", "epoch": <int >= 1>, "key": "<base64 32 bytes>",
  "commitment": "<base64 32 bytes>"}]}`. 1..64 entries, one per (scope,
  epoch), body at most 16 KiB. Each `commitment` must equal the one
  recomputed from `key`; otherwise the whole message is dropped. Decoding
  never makes a key usable: the receiver checks membership and the
  server-listed signed commitment first (unlisted epoch = kept as `staged`).
- `space-key-request`: `body` = JSON string `{"v": 1, "spaceId": "...",
  "want": [{"scopeId": "...", "epoch": <int >= 1>}]}`, 1..64 entries
  (repeats collapse).

### Run state (control, single-device sends to capable devices)

Sent with `SendReliableMessageSilent` only to devices that published the
capability `runs1`, never by group fan-out; no row, no unread, no
notification. Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md`
section 2.3, code `lib/messaging/run_state.dart`.

- `bot-run-state` (bot to app): `body` = JSON string, at most 4 KiB:
  `{"v":1,"bot":"<identity>","conversation":"<group or peer id>",
  "threadRoot":<string or null>,"seq":<int >= 1>,"at":<ms>,"run":<run or
  null>,"queued":<0..1000>,"results":[...],"you":{...}}`.
  `run` = `{"id":"^[a-z0-9]{8,16}$","state":"running"|"stopping"|"ended",
  "initiator":"<identity>","startedAt":<ms>,"steer":"native"|"restart"|"queue",
  "outcome":...,"sideEffects":...}`; for `ended` both are required
  (`outcome` = `done`, `failed`, `stopped`, `stop_failed`, `detached`;
  `sideEffects` = `none`, `some`, `unknown`), otherwise they are null.
  `results` = at most 10 of the recipient's own messages
  `{"messageId","outcome","reason","position"}` with `outcome` = `started`,
  `steered`, `restarted`, `queued` (then `position` 1..1000 is required),
  `interrupted`, `done`, `refused`, `dropped`; `reason` matches
  `^[a-z_]{1,32}$` (`queue_full`, `not_allowed`, `left_conversation`,
  `stale_run`, `already_ended`, `model_not_allowed`, `unknown_model`; a
  newer code is kept as text). An entry with an unknown outcome is skipped,
  not the whole state. `you` = `{"chat","steer","stop","model": bool,
  "models"?: [model ids]}` (no `models` = every advertised model). The app
  keeps the highest `seq` per bot device and conversation key.
- `bot-run-query` (app to bot): `{"v":1,"conversation":"...",
  "threadRoot":<string or null>}`, at most 512 bytes. The bot answers the
  sending device with the current state, also when idle.

### Bot delegation (control, single-device sends)

Between the root owner's devices and the bot's devices only, with
`SendReliableMessageSilent`; own-device copies go only to devices with the
capability `delegation1`. Spec:
`docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md` section 3,
code `lib/messaging/bot_delegation.dart`, the signed list in crypto.md
"Bot delegation".

- `bot-delegation` (owner primary to each bot device): `{"v":1,"list":
  {"payload":"<base64>","signature":"<base64>"}}`, at most 24 KiB.
- `bot-delegation-request` (owner device to each bot device):
  `{"v":1,"requestId":"<lower-case uuid>"}`.
- `bot-delegation-state` (bot device to owner devices), at most 32 KiB:
  `{"v":1,"deviceId","requestId","status","reason","detail","mode",
  "version","payloadHash","appliedAt","relay","relayError","root","list",
  "legacy"?,"isolation"?,"botTime"}`. `status` = `applied`, `rejected`
  (needs `reason`), `current` (needs the echoed `requestId`; other statuses
  ignore it). `mode` = `legacy` (then `version` 0, no `list`, no
  `payloadHash`) or `signed` (then `version` >= 1 with `list`,
  `payloadHash` = base64 SHA-256 of the payload bytes, and `relay` =
  `published`, `pending` or `failed`; `relayError` only with `failed`).
  `reason`, `detail`, `relayError` are codes `^[a-z][a-z0-9_]{0,63}$` (a newer
  code is kept as text). `root` = `{"ownerId","keyFp","verified"}` is always
  present (`keyFp` in the fingerprint format of crypto.md). `legacy` =
  `{"static":[handles],"groupMembers","publicDm"}`. `isolation` =
  `{"mode":"verified"|"unisolated"|"not_applicable","backend","checkedAt"}`;
  an unknown mode reads as absent. `botTime` = the bot's clock in ms.

### Space blob contents (not messages)

Sealed in server-stored blobs (crypto.md "Spaces"), listed here because
they are payload shapes. Unknown keys are ignored; `v` must be 1.

- Space `state` (`SpaceState`, `lib/messaging/space_state.dart`), at most
  32 KiB canonical JSON: `{"v":1,"name","description","emoji"?,
  "categories":[{"id","name"}],"order":[{"id","category"}]}`. `name` 1..80
  characters after trim, `description` 0..500, `emoji` one emoji grapheme,
  at most 20 categories (id `^[a-z0-9]{1,8}$`, unique; name 1..40), `order`
  = channel ids (canonical UUIDs) in display order with a category id or
  null. An order entry naming an unknown category is uncategorized, a
  repeated id keeps its first position; listed channels missing from
  `order` follow by creation time.
- Channel `state` (`ChannelState`), at most 8 KiB: `{"v":1,"name",
  "description"}` with the same name and description rules.
- `canvas` (`CanvasContent`, `lib/messaging/canvas.dart`): `{"v":1,
  "format":"markdown","text","editedAt","editor","summary"?}`. `text` at
  most 196608 UTF-8 bytes, the canonical JSON at most 245760 bytes (escapes
  count), `editedAt` ms >= 0, `editor` identity id, `summary` 0..120
  characters and at most 480 bytes. Another `format` is shown as plain
  text.

## Additive keys on `text` messages (spaces project)

Each key is optional data: an invalid object is ignored and the message is
kept as an ordinary message. Old clients ignore all three.

### Threads

`thread` on `type: text` (and `file`) messages of a GROUP conversation
(direct and business conversations ignore it). Code
`lib/messaging/thread.dart`, spec
`docs/superpowers/specs/2026-12-09-spaces/arch-threads.md` sections 1 and 2.

`{"v":1,"root":"<root message id>","event"?,"title"?,"seq"?}`, compact JSON
at most 512 bytes. `root` 1..64 characters. `event` = `start`, `rename`,
`archive`, `unarchive` (another value: the key is ignored). `title` is
required for `start` and `rename` (1..80 characters after trim) and ignored
on any other message. `seq` (Lamport counter per thread) is required with an
event, integer 1..2147483646, exactly 1 for `start`, and ignored on a plain
reply. Every thread message also carries `replyTo` (the root, or the quoted
thread message), so old apps show a reply. A thread event is a readable
text line (`Vlákno: <title>` / `Thread: <title>`, `Vlákno přejmenováno:
<title>` / `Thread renamed: <title>`, `Vlákno archivováno` / `Thread
archived`, `Vlákno obnoveno` / `Thread reopened`). Control messages
(`reaction`, `edit`, `delete`, `pin`, `poll-vote`) never carry `thread`.

### Run options

`run` on `type: text` messages addressed to a bot. Code
`lib/messaging/run_options.dart`, spec `arch-steering-model.md` 2.1.

`{"v":1,"bot":"<bot identity>","model"?,"effort"?,"mode"?,"runId"?}`, at
most 512 bytes. `model` `^[A-Za-z0-9_.:-]{1,64}$`, `effort`
`^[a-z0-9_-]{1,16}$`, `mode` = `steer` (default), `queue`, `interrupt`,
`runId` `^[a-z0-9]{8,16}$` (a control with a run id acts only on that run).
A present but invalid field makes the whole key ignored. Bots other than
`bot` ignore it.

### `ask:` messages

`ask` on a 1:1 `type: text` message to a bot. Code `lib/messaging/ask.dart`,
spec `arch-canvas-search-ask.md` 3.2. The excerpt is IN THE BODY:
`<question>\n---\n[History excerpt: N messages]\n<one line per message>`
(only the question when there is no excerpt), at most 24 KiB.

`{"v":1,"question","query","count","truncated","sources":[{"conversationId",
"title","count"}]}`, at most 8 KiB. `question` 1..2000 characters, equal to
the body up to the first `\n---\n` and never containing it; `query` 0..500;
`count` 0..50 (the sources' counts add up to at most 50); at most 20
sources with distinct conversation ids; `title` 1..40 characters, at most
160 UTF-8 bytes, trimmed, no control characters. A sender whose object would
exceed 8 KiB (only possible with a long non-ASCII or heavily escaped
question next to many sources) sends the body without the key.

## Idempotence

A message id is processed at most once per device: the receiver commits the
ratchet step together with the message row (or a `control:<id>` marker for
control messages) in one transaction, and acknowledges a redelivered id
without decrypting it again.
