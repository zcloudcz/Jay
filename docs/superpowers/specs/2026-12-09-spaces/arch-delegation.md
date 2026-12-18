# Epic C: owner-signed bot delegation (contract)

Status: spec, revised after the architecture review (see "Review log" in `README.md`). Requirement R2.
Decisions D12, D13, D29 in `README.md`.

The owner of a bot signs a list that says who may command the bot and what each of them may do. The bot
verifies the signature offline with the owner's pinned key. The owner changes or revokes the list from the
app; the bot identity never changes. `ALLOWED_HANDLES` and `--owner` keep working until the owner publishes
the first signed list; from then on the signed list is the ONLY source of grants, so a revocation in the
app really revokes.

## 1. Today (verified)

- `ALLOWED_HANDLES` (installer flag `--owner`) is resolved to identity ids once at start
  (`llm_bridge/lib/src/config.dart:616-637`); a change needs a restart.
- Decisions: `LlmAccess` (`llm_bridge/lib/src/access.dart:65-162`), `_allowSender` and friends in
  `hermes_bridge/bin/hermes_bridge.dart:571-666`, a2a `jay_glue.dart:40-88`. Sender = identity (primary
  device id), resolved through the verified device list (`calltype_bot.dart:1478-1509`).
- The server drops messages of strangers before storage using the bot's inbound policy: `mode` and at
  most 10 owner identities (`DeviceEndpoints.cs:360-427`, `Services/BotInboundPolicy.cs:31-52`).
- There are no scopes: an owner may do everything, a group member (with `GROUP_REPLIES=members`) may chat.

## 2. Model

| Term | Meaning |
|---|---|
| Root owner | The identity that may sign. `BOT_OWNER=<handle>` in the bot config; when unset, the FIRST handle of `ALLOWED_HANDLES`. Enrolled as in section 2.1. Always has every scope, in both modes. |
| Mode `legacy` | No signed list was ever applied. The bot behaves exactly as before this epic: every handle in `ALLOWED_HANDLES` is an owner, `GROUP_REPLIES` and `PUBLIC_DM` as configured. |
| Mode `signed` | Entered, durably, when the first valid list is applied. Grants come ONLY from the list. `ALLOWED_HANDLES` beyond the root owner no longer grants anything; `GROUP_REPLIES=members` and `PUBLIC_DM=on` stay in force only while the list's `policy` keeps them on. Leaving the mode needs the operator (section 2.1, reset). |
| Effective scopes | For a sender in a conversation at a time: the union of the grants that match exactly (section 4.2). |

Scopes:

| Scope | Allows |
|---|---|
| `chat` | Start turns (1:1 and where the grant applies). |
| `steer` | Steer or interrupt a running turn, `/stop` (epic E). The initiator of a run may always stop its own run. |
| `model` | Choose model and effort per message (epic E), limited to `models` of the grant when present. |
| `actions` | Named actions (`LLM_ACTIONS`, rescue). Still 1:1 only, as today. |
| `approve` | Press approval buttons (`hermes_bridge` tool approvals, agent confirmations of epic G). |
| `agent` | Let the bot act in Jay through the agent API during a turn started by this sender (epic G). |
| `secrets` | Receive sensitive form requests from the bot (a bot may ask only such a sender for a secret). |
| `delegate` | Sign the list. Root owner only, never grantable. |

Grantee kinds: `identity` (one person or bot), `space` (every current member of a space the bot is a
member of), `group` (every current member of a group or channel the bot is in).

### 2.1 Root enrollment, verification and recovery

The bot must know WHICH key signs. Resolving a handle through the server is trust on first use; the
ceremony below lets the operator and the owner verify it.

| Step | Rule |
|---|---|
| Fingerprint | `ownerKeyFp` = the first 16 bytes of SHA-256 over the owner's Ed25519 identity signing public key, lower-case hex in 8 groups of 4. The app shows the user's own fingerprint on the delegation screen data ("your owner key") and in the bot setup flow. |
| Verified enrollment | `BOT_OWNER_KEY=<fingerprint>` in the bot config (installer `--owner-key`). At the first start the bot resolves `BOT_OWNER`, fetches the key bundle and pins `owner-root = {identityId, keyFp, verified: true}` ONLY when the fetched key matches; a mismatch exits with code 78 and names both fingerprints. |
| Unverified enrollment | No `BOT_OWNER_KEY`: the bot pins the key the server returned, with `verified: false` (the same trust as `ALLOWED_HANDLES` today). `--doctor` and the state answer report it. The operator verifies later with `<bridge> --owner-confirm <fingerprint>` (compares with the pin, sets `verified: true`). |
| Limit while unverified | Lists are accepted, but a grant that gives anybody except the root owner one of `agent`, `actions`, `secrets`, `approve` is rejected (`invalid_grant`, detail `root_unverified`). |
| First contact | A fresh bot has no session with the owner. The owner's first `bot-delegation-request` creates it (normal X3DH). The bot accepts delegation messages only from the pinned identity id AND only when the signing key of that session's verified identity bundle has the pinned fingerprint; otherwise it drops them silently and logs one line. |
| Recovery | The owner lost the identity, or the wrong key was pinned: the operator starts the bot once with `BOT_OWNER_RESET=1` (and the new `BOT_OWNER`, `BOT_OWNER_KEY`). That clears the pin and the stored list, returns to mode `legacy`, and keeps the version floor (the next list must still have a higher version than any applied before). |

## 3. Wire shapes (calltype_protocol)

`lib/crypto/bot_delegation.dart` (sign and verify, same pattern as `device_list.dart`),
`lib/messaging/bot_delegation.dart` (control message codecs).

### 3.1 Signed list

Payload = the UTF-8 bytes of exactly this compact JSON, keys in this order (canonical encoder; the verifier
re-encodes and compares bytes, like `verifyDeviceList` step 4):

```json
{"v":1,"botId":"77f0...","ownerId":"8a1d...","version":4,"issuedAt":1765270800000,
 "policy":{"groupMembers":false,"publicDm":false},
 "grants":[
  {"grantee":{"kind":"identity","id":"c3d4..."},"scopes":["chat","steer","model"],
   "models":["sonnet"],"in":["91aa..."],"expiresAt":1767862800000,"label":"Jana"},
  {"grantee":{"kind":"space","id":"6d0c..."},"scopes":["chat"],"direct":true}]}
```

```
signature = Sign(owner identity SK_sig (the primary's key; from 1.6.0 a linked device signs with its copy, see section 5), UTF-8("CallType-BotDelegation-v1") || 0x00 || payload bytes)
on the wire: {"payload": base64(payload bytes), "signature": base64(signature)}
```

| Field | Rule |
|---|---|
| `botId`, `ownerId` | Lower-case UUID of the bot identity and of the root owner identity. |
| `version` | Positive integer, strictly increasing per bot. |
| `issuedAt`, `expiresAt` | Milliseconds since epoch. `expiresAt` optional per grant. |
| `policy` | Required. `groupMembers`: keep the operator's `GROUP_REPLIES=members` rule (members of groups that contain the root owner may chat). `publicDm`: keep the operator's `PUBLIC_DM=on`. Each flag can only NARROW the operator configuration: `true` with the setting off changes nothing. |
| `grants` | 0..100 entries. Empty = nobody but the root owner (and what `policy` keeps). |
| grantee limits | At most 49 distinct `identity` grantees, 20 distinct `space` grantees and 20 distinct `group` grantees: exactly what the relay policy of section 6 can express (50 identities with the root owner, 20 spaces, 40 groups). More is `invalid_grant`, so a list can never be applied that the relay cannot admit. |
| `grantee.kind` | `identity`, `space`, `group`; `id` lower-case UUID. |
| `scopes` | 1..7 distinct values from the table above, never `delegate`. |
| `models` | Optional, 1..20 model ids (`^[A-Za-z0-9_.:-]{1,64}$`); only meaningful with `model`. |
| `in` | Optional, 1..20 GROUP ids (group or channel). Narrows the grant to those conversations (section 4.2). |
| `direct` | Optional boolean, kind `space` only: the grant also applies in 1:1 with a current member of that space. Absent = false. |
| `label` | Optional, 1..40 characters (the owner's note; the bot shows it in logs). |
| whole payload | At most 16 KiB. Optional keys are omitted when absent (canonical form). |

Dart:

```dart
enum BotScope { chat, steer, model, actions, approve, agent, secrets }
enum GranteeKind { identity, space, group }
class BotGrant { grantee kind/id, Set<BotScope> scopes, List<String>? models, List<String>? inConversations,
                 bool direct, int? expiresAt, String? label }
class BotDelegationPolicy { final bool groupMembers, publicDm; }
class BotDelegationList { botId, ownerId, version, issuedAt, BotDelegationPolicy policy, List<BotGrant> grants;
                          List<int> canonicalBytes(); }
class SignedBotDelegation { final String payload, signature; Map<String, dynamic> toJson(); static SignedBotDelegation? fromJson(Object?) }
Future<SignedBotDelegation> signBotDelegation(BotDelegationList list, SimpleKeyPair ownerSigningKey);
/// Throws BotDelegationException(reason) with reason one of the codes of section 4.
Future<BotDelegationList> verifyBotDelegation(SignedBotDelegation signed, {required List<int> ownerSigningKey,
    required String expectedBotId, required String expectedOwnerId, required int minVersion, required int nowMs});
String ownerKeyFingerprint(List<int> ed25519PublicKey);
```

As implemented in package S02 (`calltype_protocol/lib/crypto/bot_delegation.dart`), deviations and
additions to the sketch above:

- `verifyBotDelegation` takes two more named parameters: `List<int>? storedPayload` (the bytes of the list in
  force: an equal version with other bytes is `stale_version`, the same bytes verify and the caller treats
  them as the idempotent replay of 4.1 step 3) and `bool rootVerified = true` (the `root_unverified` rule of
  2.1). `minVersion` is the version floor (stored version, or the highest ever applied + 1 after a reset).
- Grant key order: `grantee`, `scopes`, `models`, `in`, `direct`, `expiresAt`, `label`; `direct` is written
  only as `true`; `scopes` are written in `BotScope` declaration order, so a set has one encoding.
- Check order: payload base64 and size (`not_canonical`), signature (`bad_signature`), top-level object
  (`not_canonical`), `wrong_bot`, `wrong_owner`, `stale_version`, `clock_skew`, grant shape
  (`invalid_grant`, detail `malformed`, a new detail), canonical re-encoding (`not_canonical`), limits
  (`limit`), `root_unverified`. `not_a_member` and `bad_in` need memberships and stay in the bot runtime.
- Limits: an `identity` grant naming the root owner does not count toward the 49; the union of `group`
  grantees and every `in` id is checked against 40 (the relay's `groupIds`), not only the 20 group grantees.
- `signBotDelegation` throws `BotDelegationException` for a list every bot would reject (shape, limits),
  `parseBotDelegationPayload` parses stored bytes without the signature, `botDelegationPayloadHash` computes
  `payloadHash`, `isOwnerKeyFingerprint` checks the format.

### 3.2 Control messages

All three are single-device reliable sends between the owner's devices and the bot's devices (since 1.6.0
every one of them through the identity-bound relay `SendReliableIdentityDeviceMessageSilent`, bound to the
recipient identity: a device the bot removed from its list gets nothing, live or queued; on a server
without that relay a request goes to the bot's primary only through `SendReliableMessageSilent` and a
signed list is not sent at all, the edit stays pending), payload `{v:1, id, type, body:"<JSON string>", groupId:null, to, createdAt}`. An old bot
runtime acks and ignores unknown types. The app receives the answer types only from a bot it sent a list
to, and never before it has this feature, so no old app is involved (an old own companion is not sent a
copy: own-device copies go only to devices with the capability `delegation1`).

| Type | Direction | Body |
|---|---|---|
| `bot-delegation` | owner device that holds the identity key to EACH current bot device | `{"v":1,"list":{"payload":"...","signature":"..."}}` |
| `bot-delegation-request` | owner device to each bot device | `{"v":1,"requestId":"<uuid>"}` |
| `bot-delegation-state` | each bot device to the sending owner device, and to the owner's other capable devices; since 1.5.0 only through the identity-bound relay (hub `SendReliableIdentityDeviceMessageSilent`, bound to the owner identity), so a device the owner revoked gets no further state; old server: the owner's primary only | below |

```json
{"v":1,"deviceId":"77f0...","requestId":null,"status":"applied","reason":null,"detail":null,
 "mode":"signed","version":4,"payloadHash":"<base64 SHA-256 of the payload bytes>","appliedAt":1765270805000,
 "relay":"published","relayError":null,
 "root":{"ownerId":"8a1d...","keyFp":"3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18","verified":true},
 "list":{"payload":"...","signature":"..."},
 "legacy":{"static":["CT-AB12-CD34"],"groupMembers":true,"publicDm":false},
 "isolation":{"mode":"verified","backend":"bwrap","checkedAt":1765270000000},
 "botTime":1765270805000}
```

| Key | Rule |
|---|---|
| `deviceId` | The answering bot device. The app tracks the state PER bot device (section 5). |
| `requestId` | Echo of the request for `status: current`; null for an answer to a `bot-delegation`. |
| `status` | `applied` (this list is now the decision policy of this device), `rejected` (with `reason`, `detail`), `current` (answer to a request). |
| `mode`, `version`, `payloadHash` | What this device has in force. `version` 0 and `list: null` = mode `legacy`, no list. |
| `relay` | `published`, `pending` (will be retried) or `failed` (with `relayError`, a server code): whether the server's inbound policy matches this list (section 4.1). |
| `root` | ALWAYS present, also with no list: the pinned root owner, its fingerprint and whether it was verified. This is how the app knows the bot is "mine" and for which identity. |
| `legacy` | The operator configuration: static handles and the two switches, so the app can show them and prefill the first list. |
| `isolation` | Epic D status for the owner: `mode` = `verified`, `unisolated` or `not_applicable` (no model process on the host), the backend name (`bwrap`, `sandbox-exec`, `sudo`, `windows-user`, `none`; `hermes_bridge`: `bridge-user`, `remote`), the time of the last probe (`checkedAt`, absent when no check ran). Absent from an old runtime. Every bridge sets it at start (`CallTypeBot.isolationStatus`, package S16). |
| `botTime` | Lets the app explain a clock problem. |

Codec details fixed by package S02 (`calltype_protocol/lib/messaging/bot_delegation.dart`): bodies at most
24 KiB (`bot-delegation`), 512 bytes (request) and 32 KiB (state). `reason`, `detail` and `relayError` are
codes `^[a-z][a-z0-9_]{0,63}$`; an unknown but well-formed code is kept as text for the app's generic
message. Consistency: `current` needs the echoed `requestId` (other statuses ignore one), `rejected` needs a
`reason`, version 0 = mode `legacy` with no `list` and no `payloadHash`, version >= 1 = mode `signed` with
`list`, `payloadHash` and `relay`; `relayError` only with `failed`. `legacy.static` holds at most 50 handles
of 1..32 characters. An `isolation` object with an unknown `mode` reads as absent (unknown).

## 4. Bot rules

### 4.1 Applying a list

On `bot-delegation` (in the conversation queue of the owner's 1:1):

1. The authenticated sender must be the enrolled root owner (section 2.1, first contact rule), else ack and
   drop (no answer: no oracle).
2. `verifyBotDelegation` with the owner's PINNED signing key, never a key from the message. Reject reasons,
   sent back in `bot-delegation-state`:

| `reason` | Meaning |
|---|---|
| `bad_signature` | Signature does not verify. |
| `wrong_bot`, `wrong_owner` | `botId` or `ownerId` do not match. |
| `not_canonical` | Re-encoding differs from the payload bytes, or the payload is too large. |
| `stale_version` | `version <` the stored version, or equal with DIFFERENT payload bytes (the answer carries the stored version). |
| `clock_skew` | `issuedAt` is more than 10 minutes ahead of the bot's clock (the answer carries `botTime`). |
| `invalid_grant` | A grant breaks a rule of 3.1, with `detail`: `limit`, `root_unverified`, `not_a_member` (the bot is not in a granted space or group), `bad_in` (an `in` id is not a group the bot is in, or not a channel of the granted space). |

3. Same `version` AND the same payload bytes as the stored list: idempotent replay. Nothing changes; the
   bot answers `applied` again with the current `relay` state (a lost answer is repaired by resending).
4. Derive the relay projection (section 6) and validate it against the bot's memberships (fresh
   `GET /spaces`, group membership) and the limits. A list whose projection cannot be published is rejected
   in step 2 terms (`invalid_grant`), BEFORE anything is stored.
5. Store, in ONE store write: the signed bytes (replacing the previous list), mode `signed`, and
   `relay: pending`. From this write on, the new list decides: a revocation is effective immediately, even
   when the server is unreachable.
6. Publish the projection with `PUT /devices/{id}/bot-policy`. Success: `relay: published`. A refusal by
   the server: `relay: failed` with its code. No answer or a transient error: stays `pending`, retried with
   backoff and at every start (crash recovery: a `pending` marker at start means "publish again").
7. Answer `bot-delegation-state` with `applied` and the relay state reached. When a later retry changes the
   relay state, the bot sends another state message.
8. Running turns are not cancelled, but their authority is re-evaluated (epic E section 3.6, epic G 2.3):
   run tokens are narrowed or revoked, queued messages are rechecked when dequeued.

At the expiry time of any grant the projection is derived and published again.

### 4.2 Decision

`DelegationPolicy` (pure, in `calltype_bot/lib/src/delegation.dart`, shared by all bridges):

```dart
class SenderContext { final String senderId; final String? groupId; final String? spaceId;
                      final bool groupIsOpenChannel; final bool senderIsBot; final bool ownerInGroup; }
class DelegationPolicy {
  Set<BotScope> scopes(SenderContext c, {required DateTime now});
  bool allows(SenderContext c, BotScope scope, {required DateTime now});
  List<String>? modelsFor(SenderContext c, {required DateTime now}); // null = every advertised model
}
```

Sources of scopes, by mode:

| Source | Mode `legacy` | Mode `signed` |
|---|---|---|
| Root owner | all scopes | all scopes |
| `ALLOWED_HANDLES` (others) | all but `delegate` | nothing |
| `GROUP_REPLIES=members` | `chat` for members of groups that contain an owner | the same, only while `policy.groupMembers` is true (owner = root owner) |
| `PUBLIC_DM=on` | `chat` in 1:1 with the public limits | the same, only while `policy.publicDm` is true |
| Signed grants | none exist | exact matching, table below |

Exact matching of a signed grant (not expired):

| Grant | Applies in | Does not apply in |
|---|---|---|
| `identity`, no `in` | 1:1 with that identity; every group the bot shares with it | |
| `identity` with `in` | The listed groups | 1:1, other groups |
| `group` (with or without `in` = itself) | That group or channel, for a current member (the hub guarantees membership for delivered group messages) | 1:1, other groups |
| `space`, no `in` | The OPEN channels of that space where the bot is a member, for a current space member | Private channels of the space, standalone groups, 1:1 |
| `space` with `in` | The listed channels of that space (open or private) | Everything else |
| `space` with `direct: true` | Additionally 1:1 with a current member of that space | |

- Space membership: `GET /spaces/{id}`, cached 60 s and invalidated by `SpaceChanged`; a failed lookup = no
  match (fail closed).
- Bots as senders: a grant with kind `identity` naming a bot gives it `chat`; otherwise bot talk rules
  decide exactly as today. Scopes other than `chat` are never given to a bot sender.
- Mapping in the bridges: every `isOwner` check becomes a scope check: turns = `chat`; approval buttons =
  `approve`; actions = `actions` and 1:1; sensitive forms = `secrets` and 1:1; rescue = root owner only in
  mode `signed` (any owner in mode `legacy`). `allowSender` (before decryption) admits exactly what the
  relay projection admits.
- A message from an addressed sender without `chat` gets no receipt reaction and, at most once per sender
  per hour, the notice "You are not allowed to command this bot." (cs + en like other notices). Never for
  bot senders.

As implemented in package S21 (`calltype_bot/lib/src/delegation.dart`, the three bridges), deviations
and additions to 4.1 and 4.2:

- The pre-decrypt admission in mode `signed` is done by the runtime itself (`BotDelegation.admits`, the
  relay projection: owner ids in 1:1, members of a `directSpaceIds` space, anyone when `open`; in groups a
  listed group, an open channel of a listed space, or a group with an owner id as member). The bridges'
  `allowSender` callbacks decide only in mode `legacy`. Delegation messages from the pinned root owner are
  decrypted even when `ALLOWED_HANDLES` does not name it (`BOT_OWNER` outside the list); anything else
  from such a sender is dropped.
- Step 4: when a membership lookup fails (network), the list is neither applied nor answered; the owner's
  resend (same bytes) retries. No new reason code.
- Step 6: the projection is published again at EVERY start in mode `signed` (not only with a `pending`
  marker), like the operator policy before, so a server that lost it is repaired. A 4xx refusal is
  `failed` with the server code (`not_supported` for 404, `http_<status>` without a code); 408, 429, 5xx
  and network errors stay `pending` and are retried (5 s, 30 s, 2 min, 10 min, then every 30 min).
- Enrollment: an unknown handle or a network failure leaves the bot unenrolled (no `root`, no answers;
  retried at the next start). The key bundle is fetched once (it consumes one one-time pre-key of the
  owner) and the owner's identity is pinned in the session store too, so a later X3DH with another key
  fails. With a pin present, `BOT_OWNER` is not resolved again; changing the owner needs
  `BOT_OWNER_RESET=1`.
- `notAllowedNotice` is Czech first, then English (`Tohoto bota nemůžete ovládat. / You are not allowed to
  command this bot.`), like the other bridge notices. `llm_bridge` and `a2a_bridge` look a 1:1 sender up
  (`GET /devices/{id}/profile`) to never send it to a bot; an unknown sender counts as a bot.
- `a2a_bridge` now uses manual acknowledgement reactions (accepted after its access check), so a sender
  the list refuses gets no reaction; in mode `legacy` the visible behaviour is unchanged. It publishes
  no operator inbound policy (as before), only the relay projection in mode `signed`.
- Bot talk (`BotTalkPolicy.setOwners`): in mode `signed` only the root owner makes a group one "with an
  owner" for bot talk, `GROUP_REPLIES` and served groups.

## 5. App rules

- 1.5.0 only: just the PRIMARY of the root owner signed; companions showed the list read only.
- Since 1.6.0 (`identityKeyCopyEnabled` on; `../2026-12-17-any-device-management.md`, "1.6.0").
  A linked device signs only after it re-read its own device list in that very call and is still in it
  (`IdentitySigningKey.keyPairForSigning`): offline or unverifiable = `BotDelegationRefusal.cannotVerify`,
  nothing signed; no longer listed = its copy is deleted and it is refused like a device without the key.
  Every device of the root owner that HOLDS the identity signing key can sign:
  the primary and every verified linked device, which is handed a copy
  over the checked own-device relay (owner decision 2026-12-17, option B; rules, wire shape `identity-key`
  and the security consequence in `../2026-12-17-any-device-management.md` C2). A companion that was not
  handed the key yet (linked a moment ago, or its primary runs an older app) shows the list read only.
  Consequence to state wherever devices are linked: a stolen linked device (an unlocked web session) can
  issue delegations, and removing it from the device list does not take the key back; after a theft the
  owner key of each bot must be reset (2.1).
- Issuing and revoking work from any such device. The version rule (`max(local, every bot device) + 1`)
  keeps two devices from colliding: the bot applies the higher version and answers the lower one
  `stale_version`.
- `BotDelegationService` (app-wide): `load(botId)` (sends a request with a fresh `requestId` to every bot
  device, waits up to 10 s for `current`, falls back to the local copy), `publish(botId, policy, grants)`
  (builds version = max(local, every bot device) + 1, signs, sends to every bot device, stores the pending
  list), `revoke(botId, grant)`, `revokeAll(botId)`, `resend(botId)` (same version and bytes: idempotent).
- Migration from mode `legacy` (the first publish): the service builds a PROPOSED list from the state
  answer: one `identity` grant with all grantable scopes per static handle, and `policy` = the two legacy
  switches. The owner reviews and confirms it. Nothing is carried over silently, and nothing stays granted
  that the list does not show.
- State per bot, stored in `BackupState` key `bot-delegation:<botId>`:
  `{"signed": {...}, "status": ..., "reason": null, "detail": null, "sentAt": ..., "acks": {"<bot deviceId>":
  {"version": 4, "payloadHash": "...", "relay": "published", "at": ...}}, "root": {...}, "isolation": {...}}`.
- Status of a version, derived from the acks of EVERY device in the bot's verified device list (one device
  acking does not make a list applied while another bot device still honours the old one):

| Status | Condition |
|---|---|
| `pending` | No device answered for this version yet. A transient send failure is retried by the automatic resend, which first asks the bot for its current list and sends only when that list is one the draft was built on (1.5.0, spec `2026-12-17-any-device-management` review 6). |
| `partial` | Some bot devices answered `applied`, others not yet (the data names how many). |
| `applied` | Every bot device answered `applied` for this version and hash, and every `relay` is `published`. |
| `applied_delivery_pending` | Every device applied, but a `relay` is `pending` or `failed`: the grants are in force on the bot, but some granted people cannot reach it yet (with the server code). |
| `rejected` | A device answered `rejected` (reason, detail). The previous applied list stays visible and in force. |

- The app accepts `bot-delegation-state` only from a device of the bot identity it talks to (verified
  device list) and only for a bot whose list it holds or requested (matching `requestId`, or a version it
  sent). When `list` is present the app verifies the signature with its OWN signing key before showing it
  (a bot cannot invent a list).
- Is a contact "my bot"? When a state answer has `root.ownerId` equal to the own identity AND `root.keyFp`
  equal to the own fingerprint. A matching id with a different fingerprint is shown as a warning ("this bot
  pinned a different owner key"). Listed in `legacy.static` only: the delegation data is read only. An old
  bot runtime never answers: the delegation UI is not offered.
- Part of backup and history transfer (`botDelegations` section); wipe clears it.

As implemented in package S21 (`calltype/lib/features/bots/bot_delegation_service.dart`, no widgets):

- `BotDelegationService`: `load(botId)` (fresh requestId to every bot device, waits up to 10 s for a
  `current` answer from each, else the local copy), `snapshot(botId)` (`BotDelegationSnapshot`: `answered`,
  `isMine`, `keyMismatch`, `canSign`, `isPrimary`, `ownFingerprint`, `root`, `mode`, `legacy`, `inForce`,
  `sent`, `status`, `reason`, `detail`, `devicesTotal`, `devicesApplied`, `acks`, `relay`, `relayError`,
  `isolation`, `appliedAt`), `proposeFirstList`, `publish`, `revoke`, `revokeAll`, `resend`,
  `resendPending` (run at start), `ownFingerprint`, `changes` (bot ids). Status enum
  `BotDelegationProgress { pending, partial, applied, appliedDeliveryPending, rejected }`; refusals
  `BotDelegationRefused(notPrimary | notRootOwner | invalidList)` (`notPrimary` = this device
  does not hold the identity signing key; `isPrimary` in the snapshot = it holds the key. In 1.5.0 that
  is the primary alone, with C2 on also a companion that was handed the copy).
- A `rejected` answer counts against the newest sent list only when it arrived after that list was sent
  (the answer names the device's old version, not the refused one).
- The first-list proposal leaves the privileged scopes (`actions`, `approve`, `agent`, `secrets`) out
  while `root.verified` is false, because the bot would reject them (`root_unverified`); static handles
  the server does not know are returned as `unresolvedHandles`, never granted.
- A returned list is verified for authorship only (own identity signing key: the own key on the primary,
  the primary's pinned key on a companion; bot id, owner id); the version floor and the clock are the
  bot's checks. An answer whose list does not verify, or whose `payloadHash` differs, is dropped whole.
- Inbox: `bot-delegation-state` is queued in `backup_state` (`botdelegctl:<messageId>`) inside the inbox
  transaction and handled after the commit (`BotDelegationStateQueue`); `bot-delegation` and
  `bot-delegation-request` are acked and dropped. The app publishes `delegation1` (`appCapabilities`).
  Backup and history transfer carry `botDelegations: [{botId, record}]`; wipe and resetForLinking
  delete `bot-delegation:` and `botdelegctl:` rows.

S22 extends the local record with each device's reported `botTime` and an optional verified `reported`
list for devices that observe a submission they did not sign. Per-device progress uses the tracked version
and payload hash. The displayed applied list advances only when every verified bot device reports the
same signed payload. A refresh reporting the older list retains the last rejection for the tracked
local submission. The first-list proposal also omits `agent` and `secrets` when the last reported
isolation mode is `unisolated`. This adds no wire fields, server metadata or database migration.

## 6. Server (migration `ExtendBotInboundPolicy`, additive)

`PUT /devices/{id}/bot-policy` body gains optional fields; old bots keep sending the old body.

```json
{"mode":"owners","owners":["CT-AB12-CD34"],"ownerIds":["c3d4..."],
 "spaceIds":["6d0c..."],"directSpaceIds":["6d0c..."],"groupIds":["91aa..."]}
```

| Field | Rule |
|---|---|
| `owners` | Handles, as today. Limit raised from 10 to 50 (handles and `ownerIds` together). |
| `ownerIds` | Identity ids (a bot knows grantees by id). Unknown ids: 400 `unknown_owner`. |
| `spaceIds` | Up to 20. Admits group messages of OPEN channels of that space only. The bot must be a member (else 400 `not_a_member`). |
| `directSpaceIds` | Up to 20. Admits 1:1 messages from current members of that space. The bot must be a member too (else 400 `not_a_member`, the same rule as the bot runtime's `invalid_grant` `not_a_member`); a bot that left the space stops admitting its members at once. |
| `groupIds` | Up to 40 (group grants and channels named by `in`). Admits group messages of exactly those groups. The bot must be a member. |

New columns `Devices.BotInboundSpaceIds`, `BotInboundDirectSpaceIds`, `BotInboundGroupIds` (`uuid[] NULL`).
`BotInboundPolicy` accepts: 1:1 when the sender identity is an owner, or (new) a member of a
`directSpaceIds` space; group messages when an owner is a member (as today), or (new) the group id is
allowed, or the group is an open channel of an allowed space. A private channel is admitted only by its
own id, so a space grant never feeds a private channel the bot happens to be in. Everything else is dropped
silently as today. `GET` stays self only and returns the stored lists additively
(`{mode, owners, ownerIds, spaceIds, directSpaceIds, groupIds}`).

Server details (S06): unknown, foreign and deleted space or group ids all answer `not_a_member`, so the
endpoint cannot probe which spaces exist; an owner id of a companion device is stored as its identity
(primary); handles and ids count together against the 50 after they collapse to identities (each input
list is also capped at 50 before any lookup). The lists are stored only for mode `owners` (empty list =
null): mode `open` admits everybody, so they would be dead metadata. Membership is read at send time:
a member removed from a space, a deleted space, or a channel switched to private stops being admitted
without a republish.

Relay projection (pure function, the same code on the bot for validation and publishing):
`ownerIds` = root owner + every `identity` grantee; `spaceIds` = `space` grantees without `in`;
`directSpaceIds` = `space` grantees with `direct`; `groupIds` = `group` grantees + every `in` id;
`mode` = `open` (public) only when the operator has `PUBLIC_DM=on` AND `policy.publicDm`, else `owners`
(the server knows only these two mode values). Expired grants are left
out.

These lists are new server-visible metadata: which identities may reach a bot and which spaces and groups
it serves (`README.md` metadata table).

Key delivery (1.5.0, spec `2026-12-17-any-device-management.md` review 8): the identity-bound relay
`SendReliableIdentityDeviceMessageSilent`, which carries `space-key` messages, additionally admits a
sender identity that is a current member of a not deleted space the bot is a member of, whatever the
lists above say. A member bot needs the space and channel keys from whoever rotates; the lists above keep
deciding every ordinary message (all other relays apply them unchanged), and the bot runtime reads only
key messages from such a space peer.

## 7. State machine (one list version, as the app sees it)

```
draft --publish--> pending --all devices applied, relay published--> applied
                      |--some devices applied--> partial --rest--> applied
                      |--applied, relay pending or failed--> applied_delivery_pending --retry ok--> applied
                      |--a device rejected--> rejected (previous applied list stays in force there)
                      |--no answer--> pending (queued for the bot up to 30 days; resend = same bytes, idempotent)
applied --new version--> pending ...
```

Revocation is a new version. It takes effect on a bot device when that device processes it (step 5), before
any network call; while the bot is offline it cannot act for anybody, and the message waits in its queue.
Limit of v1: there is no way to block a bot server-side on behalf of the owner (the inbound policy is self
only).

## 8. Data for the UI and user actions

Data: for a bot the owner controls: root owner with fingerprint and `verified`, the own fingerprint, mode,
the operator configuration (`legacy`: static handles and switches, read only, and whether they still
grant anything), the proposed first list, signed grants (grantee name and kind, scopes, models, `in`,
`direct`, expiry, label), `policy` switches, list version, status per section 5 with reason, detail and
per-device progress, relay state, the bot's advertised models (epic E), last applied time, the isolation
status of epic D (`verified`, `unisolated`, `not_applicable`, or unknown for an old runtime).
For any other bot: nothing here; what the user may do with a foreign bot comes from the run state of
epic E (`you`).
Actions: review and confirm the first list, add a grant (pick a contact, a space or a channel; pick scopes,
models, limit, `direct`, expiry), edit, revoke one, revoke all, switch the two policy flags, resend a
pending list.

## 9. Tests

Unit (`calltype_protocol`): sign and verify round trip; every reject reason; canonical bytes (optional
keys omitted, key order, `policy` required); grantee limits; fingerprint format; vector file
`test/vectors/bot_delegation_v1.json`; codecs of the three messages.

Bot (`calltype_bot`): `DelegationPolicy` matrix (root, static handles in both modes, identity with and
without `in`, space open and private channel, `direct`, group, expiry, bots, `policy` switches against
both operator settings, overlapping grants = union); relay projection table and its validation
(`not_a_member`, limits, overflow); apply and reject paths with a fake hub; idempotent replay of the same
bytes; same version with other bytes rejected; relay publish failure and crash between store and publish
(restart republishes); expiry republishes; list survives a restart; enrollment (verified, unverified,
mismatch exits 78, `--owner-confirm`, first contact with a wrong key dropped), reset; a list from a
non-owner is dropped without an answer.

Bridges: each `isOwner` use replaced (llm: turn, actions, forms; hermes: approvals; a2a: turn); a grantee
with `chat` but without `approve` cannot press an approval; revocation stops the next message; a public
bot keeps answering strangers only while `policy.publicDm` is true.

Server: policy with `ownerIds`, `spaceIds`, `directSpaceIds`, `groupIds` (delivered, dropped, limits,
unknown ids, old body unchanged); a private channel of an allowed space is dropped unless its id is listed.

App: `BotDelegationService` publish, pending, partial (two bot devices, one lagging), applied, delivery
pending, rejected with reason, lost answer repaired by resend, request correlation (a stale answer with
another `requestId` is ignored), first-list proposal from the legacy state, companion read only, backup
round trip. Flow test with a real `CallTypeBot` against `FakeMultiDeviceServer` or the bot test `FakeHub`.

## 10. Acceptance criteria

- AC-C1: A list signed by anyone but the pinned root owner changes nothing on the bot and gets no answer.
- AC-C2: After the owner publishes a grant `chat` for identity X, X's 1:1 message starts a turn without a
  bot restart; after the owner revokes it, X's next message starts none.
- AC-C3: X with `chat` only cannot run an action, press an approval button, steer another person's run or
  choose a model.
- AC-C4: A rejected list returns a reason code and detail; with `clock_skew` the answer carries the bot's
  time.
- AC-C5: A bot with no signed list (mode `legacy`) behaves exactly as before this epic for every existing
  test of the three bridges.
- AC-C6: The bot identity (device id, handle, keys) is unchanged by any number of list changes.
- AC-C7: The list and its scopes never appear in a server request body, URL or column (only the inbound
  policy ids do).
- AC-C8: A grant for a space lets every current member of that space start turns in that space's OPEN
  channels where the bot is a member, not in its private channels and not in 1:1 (unless `direct`), and
  stops working for a member removed from the space within 60 seconds.
- AC-C9: A lower `version`, or an equal one with different bytes, is rejected with `stale_version`; the
  same bytes again are answered `applied` without any change.
- AC-C10: The app refuses to show a list returned by the bot whose signature does not verify with the
  owner's own key.
- AC-C11: In mode `signed`, a handle that is only in `ALLOWED_HANDLES` has no access, and switching
  `policy.groupMembers` or `policy.publicDm` off stops the corresponding implicit access without a restart.
- AC-C12: A list that names more grantees than the relay can admit, or a space or group the bot is not in,
  is rejected with `invalid_grant` and nothing is stored.
- AC-C13: The answer `applied` carries the relay state; with the server unreachable the app shows
  `applied_delivery_pending`, and after a bot restart the relay policy is published without a new list.
- AC-C14: With `BOT_OWNER_KEY` set to another fingerprint the bot refuses to start; without it the state
  reports `verified: false` and a list that grants `agent` to a third party is rejected.
- AC-C15: A state answer with no list still carries `root.ownerId` and the fingerprint, and the app
  offers delegation only when both match the own identity.
- AC-C16: With two bot devices of which one is offline, the app reports `partial`, never `applied`.
