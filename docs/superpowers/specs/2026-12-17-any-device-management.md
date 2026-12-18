# Any linked device manages: spaces, groups, delegation (Jay 1.5.0)

Implemented on branch `feat/companion-admin`, including Flutter UI. Not released.

## Status of C2: ON since 1.6.0

Jay 1.5.0 shipped WITHOUT C2 (owner decision 2026-12-18: the review was not clean after 17 rounds and C2
is the one part that widens who can sign for the identity). Jay 1.6.0 switches it on
(`identityKeyCopyEnabled = true` in `calltype_core/lib/devices/identity_key_sync.dart`) after closing the
problems listed in "1.6.0" below. The off mode stays in the code and in the tests
(`IdentitySigningKey(copyEnabled: false)`, `SpaceNode.disableIdentityKeyCopy`); what it did in 1.5.0:
no device sent or took the seed, the app did not publish `idkey1`, a companion never signed and showed
delegations read only, and a copy from a pre-release build was deleted at start.

## 1.6.0

Requirements V1-V3 (owner, 2026-12-18). No wire change, no migration.

### The copy is governed by a checked rule (V1a)

Rule: a copy of the identity key exists only on a CURRENT companion, and only as the key pinned for its
primary. Before, the rule was enforced by events (the wipe that ran when a removal was noticed, a marker
for a crash in between); every path that skipped the event kept the copy.

- `IdentitySigningKey.reconcile()` (core) deletes the copy unless the rule holds; a companion without a
  pin keeps it and cannot sign. Idempotent, no marker. `DeviceService.open` runs it right after the
  stored lists are loaded, before the interrupted wipe and before any service reads the key. With no
  device id at start (fresh install, reinstall that kept the Keychain, account deletion that died half
  way) `main.dart` deletes the copy unconditionally.
- Seed first: `_wipe`, `resetForLinking` and the account deletion delete the copy BEFORE any companion
  state. Crash after the seed went: the companion marker and the stored list that lacks this device are
  still there, the next start runs the idempotent wipe again. A failing secret store does not stop the
  wipe; `identity_seed_clear` is written only then, and the next start deletes the copy whatever the
  marker says.
- Changes of the own list are applied one at a time, in order (a removal is finished before a link that
  follows it is handled).
- Fail closed on use: a companion signs a delegation only through
  `IdentitySigningKey.keyPairForSigning`, which re-reads the own device list
  (`DeviceDirectory.refreshOwnDevices`, throws offline, on an unverifiable list and when the server has
  no list) and requires this device in it. Not confirmed: `BotDelegationRefusal.cannotVerify`, nothing
  signed, the copy stays. No longer listed: the copy is deleted on the spot, `notPrimary`. The primary
  signs as before. Cost: one list read per signature on a companion; delegation edits are refused
  offline there instead of waiting as a draft. `canSign` for the screen keeps the stored check.
- Never in clear text in the database (review 1): a received `identity-key` waits in the control queue
  (`backup_state`, plain SQLite) between the inbox transaction and its check. Its body is sealed there
  with a device-local AES-256-GCM transit key that lives only in the secret store
  (`KeyManager.sealIdentityKeyInTransit`). `clearSyncedIdentitySigningSeed` deletes the transit key
  FIRST, so every path that deletes the copy (wipe, reset, account deletion, the start checks) also
  makes a waiting row and its remains in freed pages unreadable. A row that cannot be opened, a
  clear-text row of an older build and a message that could not be sealed are dropped, never handled.
- Acceptance is serialized with the wipes (review 1): `IdentityKeySync.handleMessage` runs in the
  processing queue in which removals and wipes run, derives the key pair first and reads identity and
  pin after it, right before the write. A wipe therefore ran completely before (the key is refused) or
  runs after (and deletes it). The account deletion clears the copy in the same queue.
- A deletion without an answer (review 1): `AccountDeletionService` writes `ct_deletion_pending` to the
  secret store before its first request and removes it only when the server clearly refused (4xx).
  When the answer was lost or was a 5xx, the next start deletes the copy
  (`resolveInterruptedDeletion`): the server may have deleted the device, and a deleted device cannot
  sign in to find out. A device that turns out to be still linked gets the key again when the holders'
  served markers expire. A marker left by an EARLIER attempt is never removed by a later refusal
  (review 2): the retry of a deletion that went through is answered 401, which says nothing about the
  first attempt.
- A device the server no longer knows (review 2): a companion that was offline while its primary
  deleted the whole identity is never sent a list that removes it, so the checked rule above (which
  reads the stored list) kept its copy for good. `AuthService.onCredentialsRejected` fires when
  `POST /auth/token` answers 401 for the STORED device id and secret (not for 429, 5xx or no answer);
  the app then deletes the copy and the transit key at once and once more in the message processing
  queue (`clearIdentityKeyCopyOnRejection`; the exchange can be awaited from inside that queue, so it
  does not wait for it). Fail closed: a device rejected by mistake is sent the key again like any device
  without a copy. Tests: `auth_service_test` "a device the server deleted while it was offline".
- A primary the server no longer knows (review 3): a companion that was removed and whose primary was
  then deleted, both while it was offline, is never shown the list that removed it, and its OWN
  credentials stay valid (it is a standalone device on the server), so neither rule above fires. On every
  own-list check (`DeviceService.checkOwnList`, each hub connect) a companion for which the server
  has no list of its primary AND answers the lookup for the device itself with no list, or with a list
  of another identity, deletes the copy and the transit key. The second case (review 4): a device that
  was a primary before it was linked keeps the empty list it signed then, and the server serves that
  list, with 200, once the device is in no other. Only the key:
  the conversations stay and the status is `cannotVerify` as before, because a missing list never
  shrinks a stored one. A list that does not verify, an error or no answer keep the copy. Tests:
  `device_service_test` "the primary is gone from the server", "the list this device once signed for
  itself".

### One delivery rule (V1b, V2d)

`HubSpaceControlSender` is the one place every single-device control message passes. Since 1.6.0 it has
no list of types for other identities:

| Recipient | Relay | Server without it |
|---|---|---|
| own device, `identity-key`, `identity-key-request` | named own-identity relay | not sent |
| own device, `space-key` | named own-identity relay, else own-device relay | not sent |
| own device, any other type (`space-key-request`) | plain silent relay (no secret; the answer comes back through the checked relay) | same |
| other identity, ANY type (`space-key`, `bot-delegation`, `bot-delegation-request`, `bot-run-query`, `space-key-request`, future types) | identity-bound relay `SendReliableIdentityDeviceMessageSilent` | the identity's primary through the plain silent relay; a companion gets nothing (`IdentityRelayUnsupported`); a signed `bot-delegation` list is NOT sent at all (the edit stays pending) |

So a device a bot removed from its list gets no grant list, live or from the queue (the server refuses
with `not_identity_device`, deletes bound rows at the revocation and re-checks at replay). The app then
re-reads the bot's list so the removed device stops counting as one that owes an answer. A key request
skips a device that is no longer its member's and goes on with the rest.

A bot device whose key bundle is gone (404) never reaches that relay: nothing can be encrypted for it.
For `bot-delegation` and `bot-delegation-request` the sender reports this as `SpaceControlUndelivered`
instead of returning like a send (review 2), and the app re-reads the bot's list in the same way. Other
types for other identities keep skipping such a device (it asks for its keys when it returns).

A linked bot device that deleted ITSELF stays in the bot's signed list (the server drops its rows, the
bot signs nothing), so the re-read returns the same list (review 3). `BotDelegationService` therefore
records a device that got one of the two definitive answers and is still listed as gone, together with
the version of the bot's stored device list, and does not count it (requests, per-device progress,
`applied`) while that version is the stored one. A newer verified list decides alone again, and so does
an answer from that device. Never the bot's primary. Tests: `bot_delegation_service_test` "a bot device
without a key bundle", "reported gone and answers after all".

Review 4, both in `BotDelegationService._sendToBotDevices` (the one loop for a signed list and for a
state request):

- The recipients are not a snapshot. After a pass in which a device got one of the two definitive
  answers and the bot's list was re-read, the devices the list names NOW and that were not tried yet are
  sent the same bytes (at most three passes; a list that keeps changing is left to the resend). Before,
  a re-read that replaced a removed device with a new one left the new device without the revocation
  until some later resend.
- The re-read is the app's ordinary one: `DeviceService.refreshDevicesOf`, inside the message
  processing queue and with session pinning, like the inbox does for a sender. Before, the service
  called the directory directly with an empty pin callback, so a newly listed device without a pin
  could fail verification and a refresh that retires sessions ran next to an encryption.

Test: `bot_delegation_service_test` "a re-read bot list that replaces a removed device".

The server cannot tell message types apart on this relay. A bot in mode `owners` admits its owners,
`ownerIds`, members of its `directSpaceIds` and (this relay only, review 8) identities it shares a space
with; the gate for a delegation is the bot runtime (root owner and pinned key, `arch-delegation.md` 4).
Tests: `FanoutHubTests.Identity_bound_send_to_a_restricted_bot_follows_its_inbound_policy`,
`..._from_a_blocked_identity_is_dropped_with_the_same_ack` (V3).

### A former primary becomes a companion (V2a)

`DeviceDirectory._isClaimedElsewhere` no longer asks for a pin of THIS device: the entry carries its
real keys and its consent signature verified against them. Still refused: listed by another identity,
own stored list still has companions, keys that are not its own (`self_not_consented`).

### The only copy of a space key survives (V2b, V2c)

Sequence: the phone is off, a linked device creates a space and queues its key for the phone, then is
deleted or unlinked; the phone comes back.

- Server (`DELETE /devices/{id}`): a row the deleted device SENT is kept when it went through a checked
  relay (`BoundIdentityId` set), is bound to the identity the sender is a companion of at that moment,
  the recipient is still a device of that identity and not deleted in the same call, and it is not
  collected yet. Everything else is deleted as before; `includeCompanions=true` keeps nothing. The row
  keeps its 30 day expiry and every delivery check. Privacy note: such opaque rows, with the deleted
  device's random id as sender, stay until collected or expired.
- App: before a linked device deletes itself, `AccountDeletionService` runs
  `SpaceService.handOverKeysBeforeDeletion` and goes on only when it answered true; otherwise
  `AccountDeletionError.keysNotHandedOver` before anything is deleted (the screen offers retry or
  "delete anyway", `force`). The hand-over (review 1) first resumes the space outbox and answers false
  while an operation is still open there (a creation or rotation whose answer was lost holds its key
  only in the outbox), then runs a FORCED own-device key pass: the served entries carry no time, and a
  key the hub accepted more than 30 days ago may never have reached a phone that stayed away, so every
  key is sent again and the 30 days count from the deletion.
  Review 3: the pass collects a private channel key also when the key of its space is missing here (a
  linked device that still waits for the space key can create a private channel), and "handed over" is
  no longer the pass ending normally: the own list is confirmed once more AFTER the pass, this device
  must still be in the identity it started with, and every other device of that list must have a served
  entry (written only per message the hub accepted) for every key held. A refused send
  (`not_own_device`), a link that changed during the pass or a device added meanwhile answer false.
- Receiver (`SpaceService.handleKeyMessage`): a key of the epoch the server lists proves itself
  (commitment, HMAC, signature of the listed signer) and is promoted WHOEVER carried it; for a private
  channel this device must be a member. Staging a future epoch still needs a sender that is a current
  member (of the channel too).

### Left for the known-findings list

- A removed device that kept the BYTES can still sign; see "Security consequence". Bot side: with a
  server that lies about the sender or an owner identity that was deleted, a removed device can still be
  attributed to the owner (needs a bot release).
- The served marker of the identity key records "the hub accepted", not "stored" (30 days, no receipt);
  a key kept for a pending link is lost by an app restart during the wait.
- A sender that was unlinked FIRST and deleted later keeps no queued key (it is no companion at the
  deletion); a phone that stays away longer than 30 days AFTER the deletion loses the queued key.
- A linked device that tried to delete itself, got no answer and was in fact not deleted has no copy of
  the identity key until the holders' served markers expire (30 days).
- A space key whose signer cannot be resolved when it arrives is dropped, not kept for a retry.
- The bot inbound policy is read from the recipient DEVICE row: a device linked under a bot identity is
  not covered by the bot's `owners` policy (no bot runtime runs as a linked device today).
- A wipe that is slower than a new link of the same device can end after the link was applied.

Sections below were written for 1.5.0; where they say "off in 1.5.0" or "kept code" they describe what
is live since 1.6.0.

Owner decision (Martin, 2026-12-17): "Obecne nechci u propojenych zarizenich resit ktere zarizeni je
primarni." A user does not have to know which of the linked devices is the primary one. This answers
question Q3 of `2026-12-09-spaces/README.md` and replaces the "management stays on the primary" rule of
`2026-10-13-multi-device-sync-design.md`, `2026-11-13-group-topics.md` and `arch-spaces-channels.md`.

## Decisions

| # | Topic | Decision |
|---|---|---|
| C1 | Who may manage | The server authorizes by IDENTITY. A companion is resolved to its primary and has exactly the role of that identity (owner, admin, manager, member). There is no "is primary" check left on spaces, channels, invites, key rotation, state blobs, bot talk, topics, roles or ordinary groups. Every role check stays as it was. |
| C1 | Member rows | `SpaceMember` and `GroupMember` rows are identities (primary ids). `POST /groups` and `PUT /groups/{id}/members` now resolve every supplied id to its primary, the creator included, so a group created on the web is the phone's group too. |
| C1 | Author of signed things | Key commitments and sealed blobs are signed by the DEVICE that made them, with its own signing key, and the server records that device (`SignerDeviceId`, `UpdatedBy`) next to the identity's role (`SignerRole`, `AuthorRole`). Readers already resolve a companion author through the primary's signed device list (`SignerResolver`), so no wire change. |
| C2 | Identity signing key | DEFERRED to 1.6.0 (owner decision 2026-12-18, see "Status of C2"); in 1.5.0 only the primary holds the key and signs delegations. Kept design, option B: the identity signing key (the primary's Ed25519 key, the bot "owner key") is copied to every verified linked device over the end-to-end encrypted own-device channel. A device that holds it issues and revokes delegations. |
| C3 | Names in member lists | One rule everywhere: the viewer's own name for the contact, else the member's profile name, else the handle. Bots follow the same rule. |
| C4 | Companion notice | Removed from the app and all 19 translations. |

## C1 Server

Removed: `SpaceService.RequirePrimary` and every call, the `companion_cannot_manage_groups` answers, the
`SpaceCaller.IsCompanion` flag. The error code is no longer produced by the server; old apps keep a mapping
for it and never see it again.

| Endpoint | Before | Now |
|---|---|---|
| A1, A4-A17 of `arch-spaces-channels.md` (create, settings, delete, members, roles, channels, default channel, move group, invites, re-wrap, rekey begin/stage/commit), `PUT .../blobs/{scope}/state` | 403 for a companion | role of the caller's identity |
| `POST /spaces/join` | 403 for a companion | the IDENTITY joins. The identity is resolved before the identity lock; if a link moved the device under another identity while the request waited, 409 `identity_changed` (retry). A join of an identity that is a member already answers 200 with the space and counts no use, as before for a primary. |
| `POST /groups` | 403 for a companion | creator = the caller's identity (row role `admin`, `CreatedBy` = identity); every `memberDeviceIds` entry is resolved to its primary |
| `PUT /groups/{id}/members`, `DELETE /groups/{id}/members/{id}`, `PUT .../members/{id}/role`, `PUT /groups/{id}/bot-talk`, `PUT /groups/{id}/topic` | raw caller device must hold the admin row | `AuthorizeIdentityAsync`: the caller's identity holds the admin row, and ONLY that row counts (review 8). The added member is stored as its identity; a member named by a companion id is found by its identity. |
| `PUT /groups/{id}/topic`, `PUT /groups/{id}/bot-talk` | `updatedBy` = caller device | `updatedBy` = caller IDENTITY. Required: receivers accept the encrypted topic only when `topic.updatedBy` equals the authenticated sender identity. |
| `PUT /groups/{id}/space` (A13) | group admin row of the caller device | group admin row of the caller's identity |
| `POST /spaces/{id}/channels` (A9), `PUT /groups/{id}/space` (A13) | state blob author and key signer = caller device (always a primary) | membership, `CreatedBy` and the role come from the IDENTITY, but `UpdatedBy` of the state blob and `SignerDeviceId` of the key are the calling DEVICE, like `PUT blob` and the rekey commit. A companion seals and signs with its own key; recording its primary would make the channel name and the private key unverifiable for every reader. |
| `PUT /groups/{id}/members/{id}/role` | target = exact member row | the target may be named by any device of the member: no exact row (a row from before 1.5.0) means the row of its identity, like add and remove |

Identity under the lock (review 2): a caller's identity is resolved before its request waits for a lock.
Every space, channel, invite, rekey and blob mutation therefore reads the device's identity again once
it holds the space row lock (`ChannelMutationService.LockSpaceAsync(spaceId, caller, ct)`), and
`POST /spaces` after the identity lock (it now also takes the lock of the calling device, like join). A
device that was removed from the list, or moved under another identity, while it waited answers 409
`identity_changed` and nothing is changed; the retry resolves it as what it is now (a removed companion
is a stranger: 404 `space_not_found`). Ordinary groups already authorize under the group row lock; the
"is the caller leaving for its own identity" decision of `DELETE /groups/{id}/members/{id}` moved under
that lock too. Old apps never see the code unless they are removed mid-request, and then show their
generic error.

Rows that name a companion (review 8; this replaces the first rule of 1.5.0, "such a row still
authorizes THAT device and only it"): `POST /groups` used to store ids as supplied, and a device can be
linked as a companion after it joined a group. A row of its own was a second source of rights next to
the identity: the device stayed an admin whatever happened to its identity's role, and the member list
showed one person twice. Now only the identity's row gives rights, and such rows do not exist:

- `PUT /devices/{id}/device-list`, for every NEW companion, in the list transaction (exclusive list
  lock; group mutations take it shared first): its rows of ordinary groups (`SpaceId` null and
  `OrganizationId` null) become the row of the identity. The identity's row is created when it has none (`member`, the device's
  `JoinedAt`), becomes `admin` when the device was one (never for a bot, never over an `auditor` row),
  and the device's row is deleted (bot-talk allow list pruned like a removal). `auditor` rows are not
  moved. The members of each changed group get `GroupChanged`.
- WHY the higher role wins: both sides of a link are the same person (the primary signs, the device
  consents), messages of such a group already reached the whole identity (fan-out resolves members to
  identities), and dropping an admin row could leave a group with no admin at all.
- Business groups are never moved (review 9), at the link or by the migration: a row there belongs to
  the device the organization enrolled (`OrgEnrollments` is per device, and so is its revocation). The
  row stays on the device and, like every companion row, gives it nothing while it is linked.
- A link that would leave an ordinary group without any admin is refused (review 9): 409
  `{code: "companion_last_admin", groupId}`, nothing changed. It happens when the device is the only
  admin and its new identity is a bot (`bot_cannot_be_admin`). The way out is the one of `last_admin`:
  appoint another admin first. An old app shows its generic linking error.
- Migration `MoveCompanionGroupRowsToIdentity` (idempotent data move, plus the marker column
  `DeviceListMembers.FormerIdentity` of review 11) applies the same rule to stored
  rows. It needs the DB backup like every migration. Where the link would now be refused (the only admin
  is a companion of a bot identity), it keeps that admin row instead of deleting it: nobody manages such
  a group while the device is linked (as before 1.5.0), and the row counts again once it is unlinked.
- A row that still names a companion (an `auditor` row, or one written by hand) gives that device
  nothing; it still answers 409 `non_primary_members` on a move into a space and can be removed by its id.

Business groups are not changed by this spec: the admin endpoints follow the identity rule like every
group, but a companion still cannot SEND in a business conversation (`companion_business`, multi-device
spec "Limits of v1"). That needs the auditor analysis and stays open.

## C1 Client (core and app state)

- `SpaceService`: `_maybeRotate`, `rotateKey` and `_rewrapOwnInvites` no longer return early on a
  companion. A pending rotation is run by whichever device of an owner, admin or manager sees it first;
  two devices of one identity starting together behave like two admins (one gets `rekey_in_progress`
  and reports busy).
- A rotation started on a companion sends the new key to every capable device of every member
  (`_sendKeys`, unchanged) and to the identity's own other devices through the checked own-device relay
  (`shareKeysWithOwnDevices`, unchanged). Covered by `space_flow_test.dart` (a space created on the web
  shows on the phone with its name).
- A device rotates only when it holds the verified CURRENT key the slots are sealed under (space key
  at the listed epoch; for a private channel its key, plus the space key when it turns open; for an
  open channel turning private the space key). A companion linked a moment ago would otherwise win the
  begin, send the replacement key to everybody and then fail with `missing_key` at the first blob,
  leaving `rekey_in_progress` for every other device until the staged rekey expires. An automatic
  rotation answers `RotationResult.missingKey` (new value) and begins nothing; a rotation the user asked
  for throws `missing_key`. `refresh` has already asked for the key, and the refresh that follows its
  arrival runs the pending rotation.
- Keys for other members (review 3). A `space-key` for another identity is sent by seven functions
  (new member, channel member, private channel create, key-request answer, and three rotation paths:
  first distribution, members added during the rotation, recovery after a crash behind the commit),
  each from the STORED copy of the member's device list, which may still name a device its owner
  revoked. The gate is therefore not in any of them but in the sender and on the server:
  - Hub `SendReliableIdentityDeviceMessageSilent(recipientIdentityId, recipientDeviceId, messageId,
    encryptedBodyBase64)`: like `SendReliableMessageSilent` (never a push; same business and block
    rules; bot inbound policy see "Review 8"), but stored and delivered only while `recipientDeviceId` is `recipientIdentityId`
    itself or one of its companions in the device lists AT THAT MOMENT; otherwise `HubException`
    `not_identity_device`, nothing stored. Check, insert and live delivery hold the device-list write
    lock shared. The stored row records the identity (`QueuedMessages.BoundIdentityId`, migration
    `AddQueuedMessageBoundIdentity`): `PUT device-list` deletes the bound rows of a removed companion,
    and the replay (`RequestPendingMessages`) hands a bound row out only while the binding still holds.
    The server learns no space or scope from the call.
  - Review 5: the own-device relay binds its rows the same way (`BoundIdentityId` = the sender's
    identity), so a queued own-device key (a space key, the identity signing seed) goes with the
    RECIPIENT's removal alone. Matching by "sender still on the list" missed a copy queued by companion
    A for offline B when A was revoked first and B afterwards. And the replay re-checks every bound row
    under the shared list lock right before it leaves (one short transaction per bound row, in queue
    order; `MessageQueueService.BindingHoldsAsync`): the batch is fetched without the lock, so a
    revocation that committed between the fetch and the send used to hand the key to the removed
    device. Unbound messages are replayed as before, outside any lock.
  - `HubSpaceControlSender` (and the bot runtime's `BotSpaceControlSender`) send every `space-key` for
    another identity through that method. A refused device gets nothing. On a server without the method
    the key goes to the member's PRIMARY only (it is the identity, no list is involved) through the
    plain silent relay; a companion gets nothing from the sender and is served by its own identity
    (`shareKeysWithOwnDevices` at that identity's next sync) or asks for the key.
  - A device gets a key only when BOTH agree: the sender encrypted for it (it is in the signed list the
    sender verified) and the server still has it in that identity. There is no "refresh the lists
    first" step any more (`refreshDevicesOf` of review 2 is removed): it had to be remembered per call
    site, treated a list the server did not serve as confirmed, and cost one request per member.
    `DeviceDirectory.refresh` is used for attribution only.
- Request budget of a rotation (review 3; the API allows 100 requests per minute per device, and a
  refused request carries `Retry-After`): no device-list request, ONE capability query per key pass
  (all devices of all recipients; `requestMissingKeys` likewise asks once for the whole roster), and the
  outbox payload records progress: `delivered` (identities
  already sent this key) and `staged` (slots staged under the current rekey id; cleared with it on
  `rekey_not_found`). A resume skips both, so a retry is cheaper than the attempt that failed. 408 and
  429 are never "permanent" (a create or a begin is not abandoned on them), and a 429 schedules one
  automatic `resumeOutbox` 61 s later. That holds for every outbox operation (create, channel create,
  rotation; review 5: the two creates kept their entry but nobody came back for it) and for both shapes
  of the refusal: `SpaceApiException` 429 from the space API and a raw `DioException` 429 from the
  key-bundle request the encryption makes for a device without a session (a companion linked a moment
  ago has none, so a 100 member rotation needs more than one window there; `delivered` keeps each
  window's progress). `resumeOutbox` goes on to the next entry after any other failure of one entry. A crash behind the commit resends the key only to members not in
  `delivered`, and keeps the outbox entry until that resend succeeded. Budget pinned by tests:
  `rotationRequestBudget` (50 requests for removal + rotation + refresh in a 100 member space with 11
  channels) in `space_service_test.dart`, and the server default in `RateLimitTests`.
- Invites: since review 12 the link secret follows from the identity signing key (see "Review 12"),
  so every device that holds the key shows the link and re-wraps the invite. Only an invite made
  with a random secret (an app before 1.5.0, or a device that had no identity key yet) stays with the
  device that created it.
- Invite grant (create and re-wrap): `inviterId` is the IDENTITY, so `inviterSigningKey` is the
  identity's signing key: the own key on the primary, on a companion the key it pinned for its primary
  at linking (`SignerResolver`), never the companion's own key. The joiner pins that pair as its only
  trust root and verifies the space key signature and companion device lists against it; a companion's
  own key under the primary's id made a primary-signed space fail with `key_unverified`. No pinned key
  = `missing_key`, no invite is created.
- A key message for an own device whose key bundle is gone (404) is not a delivery:
  `HubSpaceControlSender` throws `SpaceControlUndelivered`, no served marker is written (space keys and
  the identity key), and the next pass tries again. Messages for other members keep skipping a vanished
  device.
- `SpaceController._act` no longer refuses management locally. `SpaceDetail.canManage`,
  `canCreateChannel`, `canInvite` and `SpaceChannelRoster.canManage` depend on the role only.
  The screens no longer read device type to decide which actions to show.
- `DeviceService` emits `OwnLinkEvent.companionsAdded` on companions too, so a companion that holds keys
  serves a device linked while the phone sleeps. The contact snapshot stays with the primary.
- Groups: `GroupInfoController.isAdmin` and `BotTalkController.canEdit` compare the member row with the
  IDENTITY (the device still counts for an old row).
- Ordinary groups have no group key (pairwise fan-out per device), so there is no key material to sync
  for them. A group created on any device is announced to the identity's other devices at once (its
  header, see "Review 12"); before, they learned it from its first message.

## C2 Identity signing key on every linked device

Live since 1.6.0 (off in 1.5.0, see "Status of C2" and "1.6.0" at the top).

### What is copied

The 32-byte Ed25519 seed of the PRIMARY's signing key (`KeyManager.getSigningKeyPair` on the primary).
Bots pin its public key as the owner key and verify every delegation list against it
(`arch-delegation.md` 3.1). A companion stores the copy in the platform secret store under
`ct_identity_signing_seed`, next to and separate from its own device signing key (`ct_signing_seed`),
which keeps signing its link consent, its key bundle and its space key commitments.

### Wire

Control message `type: "identity-key"`, body (a JSON string, at most 512 bytes):

```json
{"v":1,"identityId":"<primary device id, lower case>","seed":"<base64, 32 bytes>"}
```

Codec: `calltype_protocol/lib/messaging/identity_key.dart` (`IdentityKeyPayload`; `encode` throws on what a
receiver would drop, `decode` returns null and never throws). Sent with the hub's checked own-device relay
that NAMES the identity, `SendReliableOwnIdentityMessageSilent` (review 13), only (no push, never by
fan-out, never by the unnamed relay; `HubSpaceControlSender` throws for any other recipient identity). Capability token `idkey1`: published by 1.5.0 apps, and the key is sent
only to devices that published it (an older app would reject the type and leave the message queued for
30 days). No server change and no migration.

### Sender (`IdentityKeySync.shareWithOwnDevices`, calltype_core)

Every HOLDER sends: the primary, and a companion that already has a valid copy. Triggers: the own device
list gained a device (forced: markers are deleted first, the device may be an earlier companion that was
wiped), and every sync (app start, reconnect). Rules, the same as for space keys to own devices
(`arch-spaces-channels.md` 5.4):

0. A forced pass deletes every served marker BEFORE anything that can fail (the refresh of rule 1, a
   send). Deleted after the refresh, a failed refresh left the marker of a device that was wiped and
   linked again, and every later ordinary pass skipped it.
1. Recipients are the devices of the own device list as a refresh that SUCCEEDED in this pass returned
   it. A failed refresh throws and nothing is sent. The seed is read only AFTER that refresh and is bound
   to one identity snapshot (identity id, seed, and a public key that the seed derives to): a refresh can
   turn a standalone device into a companion, and a seed read before it would be that device's own
   private key on its way to the new identity's devices. If the identity differs at any later check,
   including the one inside the send queue (rule 2), nothing is sent.
2. The stored list is read once more inside the send queue, right before the message is encrypted.
3. The hub relay delivers only while sender and recipient are in one device list at that moment
   (`not_own_device` otherwise). On an old server without the relay the key is not sent at all.
4. Served marker per device in `backup_state`: `identity-key-served:<deviceId>` = base64 of the public
   key that was sent, `|`, and the time it was sent (ms), written after the hub accepted the message.
   A device that left the list loses its marker. Markers are not in backups and are deleted by wipe and
   `resetForLinking`. The marker records acceptance by the hub, not storage on the device, so it
   EXPIRES after 30 days (`identityKeyServedTtl`, the server's queue TTL; review 5): a device that
   stayed away longer than its queued copy lived is sent the key again at the next ordinary pass. A
   device that already holds the key stores the same seed again. There is no receipt message.
5. Never to the primary (it is the origin), never to a device outside the own identity.

### Request (`IdentityKeySync.requestFromOwnDevices`, `handleRequest`; 1.6.0, review 4)

The holders' pushes are bounded (5 passes per event), and publishing `idkey1` notifies nobody. A phone
on 1.6.0 and a desktop that got 1.6.0 a day later therefore stayed connected for good with the desktop
unable to grant or revoke a delegation. So the device that lacks the key asks:

Control message `type: "identity-key-request"`, body `{"v":1,"identityId":"<primary device id>"}`
(`IdentityKeyRequest`, same file as the key codec). Same relay as the key (named own-identity relay
only, never to another identity, nothing on a server without it) and same capability: it is sent only
to devices that published `idkey1`. No new capability token: no released app publishes `idkey1`
without knowing the request.

- Asker: a companion without a valid copy, after a sync in which its capability list was published
  (and after a delayed publication that succeeded), with its own list refreshed in that call. To every
  other device of the identity with `idkey1`, the primary included. At most once per hour
  (`backup_state` `identity-key-requested`, written after the first accepted message), because a
  request waits in the server queue of a holder that is away. A request that reached nobody (no holder
  with `idkey1`, old server) is not recorded.
- Holder: acts only on a request the inbox authenticated as its OWN identity, whose body names that
  identity, and only when it holds the key. The request decides nothing: the holder forgets its served
  marker for the asking device (unless the marker is younger than 10 minutes: the copy is on its way,
  which is the normal case right after a link) and runs the ordinary pass above with a fresh retry
  count. Verified list, capability and checked relay are those of the pass. This also re-serves a
  device whose copy was lost while the marker still stood (known finding 1), within the hour.

Tests: `identity_key_test` (codec), `identity_key_sync_test` "a companion without the key asks", "a
request that reached nobody", "a holder answers a request", `fanout_sender_test` "no path to another
identity", `companion_link_sync_test` "staggered update".

### Receiver (`IdentityKeySync.handleMessage`)

The inbox hands the message to the durable control queue (no row, no unread, no notification, marker
`control:<id>`). It is stored only when ALL hold; otherwise it is acknowledged and dropped:

1. this device is a companion (a primary never takes a key);
2. `identityId` in the body is the own identity. The sender's identity is NOT a condition any more
   (review 15): a key that waited in the server's queue while the companion that sent it was removed
   arrived "from another identity" and was dropped, with every other holder's served marker still
   valid for 30 days. Nothing is trusted from the sender, see 3;
3. the public key derived from `seed` equals the signing key this device PINNED for its primary at
   linking (`peer_identity:<primary>`). This makes the seed self-authenticating: only somebody who already
   holds the identity key can produce it, and neither the server nor another sender can plant a different
   key. Without a pin the message stays queued for the next drain.

`IdentitySigningKey.keyPair()` compares the stored copy with the pin on EVERY use. A copy that is not the
key of the current identity (left by a crashed wipe, or from a link to another primary) never signs and
is deleted on sight. A device removed from the list deletes the copy in its wipe.

### Delegation

`BotDelegationService` signs with `IdentitySigningKey.keyPair()`. `BotDelegationSnapshot.canSign` is true
on every device that holds the key and is the bot's root owner; `publish`, `revoke`, `revokeAll`, `resend`
and `resendPending` work there. The version is `max(local, every bot device answer) + 1`, so a list issued
on the web and one issued on the phone never collide on the bot: the bot rejects the lower version
(`stale_version`) and both devices show what the bot reports in force. `BotDelegationRefusal.notPrimary`
now means "this device has not been handed the key yet".

Two devices editing at once: a device may hold an own list that is still pending, partial or rejected
when the bot reports another list signed with the identity key (the other device's change). The report
wins when its version is higher, or equal with different bytes (the bot holds that one and can never
accept ours). From then on the reported list is the base of the next edit, `revoke` and `revokeAll`; the
own unfinished list is never sent again (`resend`, `resendPending`), and
`BotDelegationSnapshot.draftSuperseded` is true until the next publish so the screen can say that the
change was replaced. WHY: keeping the stale draft as the base would re-publish, at a higher version, a
grant the other device had just revoked.

A whole prepared list (review 2): `publish` takes `expectedBase`, the `BotDelegationSnapshot.baseHash`
(payload hash of the tracked signed list, empty when there is none) of the snapshot the list was prepared
from. It is compared inside the serialized record queue, right before signing. If another device's change
was recorded in between, nothing is signed and `BotDelegationRefusal.staleBase` is thrown; the screen
passes the hash of the snapshot it shows. `revoke` and `revokeAll` read the base again and retry, so they
always apply to the current list.

After a same-version collision the bot's `rejected` answer names the list it HOLDS. When that is the
list tracked now (the replacement), the device counts as having it, so the status is `applied`, not a
permanent `pending`; and a later `current` answer is recorded instead of being dropped as "not our
draft" (the rule that a refresh must not erase a rejection holds only while the draft is still tracked).

A companion that is handed the identity key while the bot access screen is open:
`SpaceController.onIdentityKeyStored` calls `BotDelegationService.signingKeyChanged()`, which announces
every known bot on `changes`; the screen reloads its snapshot and stops being read only.

### Security consequence (accepted by the owner with option B)

- The owner key is no longer bound to one phone. Whoever controls ANY linked device can issue delegations
  as the identity: a stolen, unlocked web session can grant a stranger access to the owner's bots,
  including the privileged scopes (`actions`, `manage`).
- Removing a device from the list does not take the key back. The honest device deletes its copy first
  thing in the wipe, at every start while it is no companion, and before it would sign (1.6.0). With an
  honest server a removed device can also no longer DELIVER a list as the owner: the bot re-reads the
  owner's device list on the server's sender hint and the removed device resolves to itself. But the
  bytes are not taken back: a hostile device that kept them, together with a server that lies or a
  second channel, can still sign lists that every bot accepts, until each bot's
  owner key is changed (`BOT_OWNER_KEY` / owner reset, `arch-delegation.md` 2.1). There is no rotation
  of the identity signing key short of a new identity.
- The same bytes also sign the device list. The app of a companion never does that (it uses its own
  device key for everything else, and `PUT device-list` is accepted from the primary only), but a
  hostile holder of the bytes could sign a list. The server still accepts a list only from the
  authenticated primary device.
- Revocation of a grant works from any device that holds the key and stays effective against the stolen
  device only as long as the thief does not issue a higher version. After a theft: remove the device
  (stops new space keys, messages and its hub identity), then reset the owner on each bot.
- Unchanged: space keys and message history were already readable on every linked device.
- Web: the copy sits in browser storage like the device's own keys. Script injection on the app origin
  or a copied browser profile yields a key that cannot be rotated; before C2 the same attack yielded
  device keys and space keys.

User-facing text must say this plainly where devices are linked ("a linked device can manage your spaces,
groups and bots"); see `ui-todo.md`.

## C3 Names

`MemberNames` (`calltype/lib/shared/models/member_names.dart`), loaded from the local contacts:
`name(identityId, profileName)` = contact name (the nickname of this identity, already synced between its
devices) else the non-blank profile name else null (show the handle); `title(...)` adds the handle and,
as the last resort, the id.

- Spaces: `SpaceMemberRow.displayName` is now the name to SHOW (rule above), `profileName` is the
  member's own name when the viewer's nickname hides it. Every space screen that shows a member
  (members, channel roster, pickers, invite creator, canvas author) reads `memberTitle`, so they follow
  the same rule. The sort order uses the shown name.
- Groups: `GroupInfoController.nameOf(member)` and `profileNameOf(member)`; the list is sorted by
  `nameOf`. The screen shows a distinct profile name below the nickname.
- A bot with no profile name on the server and no contact is still shown by its handle: there is no
  other name to show.

## Identity fence (server, review 3)

"Which identity is this device" is derived from the device lists, and a row lock on a group or space
does not stop a list write. Rule: a transaction that decides by identity takes the device-list write
lock (`DeviceListEndpoints.ListWriteLockKey`) in SHARED mode as its FIRST statement
(`DeviceListService.ShareListLockAsync`) and resolves caller and target ONCE under it; authorization,
the changed row and `UpdatedBy` use that one result. `PUT device-list` holds the lock exclusively, and
so does device deletion (its cascade removes list rows; `TakeListLockAsync`, before the companion
snapshot). Lock order everywhere: list lock, identity locks, space row, group row.

Under the fence: every group mutation (`POST /groups`, add, remove/leave, role, bot-talk, topic), both
channel paths of the group routes, both checked hub relays, and (review 6) EVERY space mutation: create,
settings, delete, members, channels, default channel, move, invites, join, blob writes and the three
rekey steps (`ChannelMutationService.ShareListLockAsync`, first statement). The caller re-check under the
space row lock of review 2 (`identity_changed`) stays, and with the fence its answer holds until the
commit. WHY also the mutations that resolve no target: they record the caller DEVICE (key epoch signer,
blob `UpdatedBy`). Without the fence a `PUT device-list` could remove the companion after that check and
run the lost-signer scan (below) before the commit was visible: a signer outside the list and no
pending rotation. Now the list write waits for the commit and sees it, or commits first and the
mutation answers `identity_changed`.

`DELETE /groups/{id}/members/{deviceId}` on a standalone group: caller and named device are resolved in
one query; the row is the named device's own row (data from before 1.5.0) or else its identity's row;
it is a leave when both resolve to one identity, otherwise the caller's identity must be an admin (only
the identity's row, review 8). 403 for a non-member and for a non-admin, 404 only for an admin naming a
non-member. Before, the leave check and the row came from separate lookups, and a companion that moved
to another member in between had that member removed.

## Compatibility

| Combination | Behaviour |
|---|---|
| Old companion app (up to 1.4.x), new server | Still shows its notice and refuses locally. Nothing breaks. |
| Old primary app, new server | Works as before. It receives keys from a 1.5.0 companion that rotated (`space-key` from an own device was always accepted) and reads state blobs authored by a companion (the author is resolved through its own signed device list). |
| Old primary app, new companion app | Spaces and groups: full management on the companion. Delegation: read only on the companion (in 1.5.0 on every companion, C2 is off; with C2 on, until the phone is updated, because an old primary never sends the identity key). |
| Pre-release 1.5.0 build with C2 on, next to the released 1.5.0 | The released app does not publish `idkey1`, so the pre-release holder sends it nothing; a key already queued is dropped; a copy already stored is deleted at the next start of the released app. A device that stays on the pre-release build keeps its copy: such builds were never distributed outside testing. |
| New app, old server | Management from a companion answers 403 `companion_cannot_manage_groups`; the app maps it to `SpaceError.companion` (mapping kept). The identity key needs the own-device relay; without it nothing is sent. |
| New app or bot, server without `SendReliableIdentityDeviceMessageSilent` | A key for another member goes to its primary only; its companions get it from their own identity. |
| 1.4.x app, new server | Its key sends keep the plain relay (unchecked, as before). |
| Old bot runtime | No change: bots verify the list with the pinned owner key, whichever device signed. |
| Mixed topics | A topic set from a companion carries `updatedBy` = identity, which is what receivers of every version compare. |

## Signers that leave the list (server, review 5)

A companion signs key commitments and blobs with its own key (C1), and readers resolve that key through
the identity's signed device list. A device that is removed from the list or deleted can no longer be
resolved that way: a new member cannot verify the current key (`key_unverified` at invite redemption)
and sees its blobs as `unknownAuthor`. The server cannot keep the old key as a trust root, so the
material is replaced: `PUT device-list` (for each removed companion) and device deletion call
`ChannelMutationService.FlagRekeyForLostSignersAsync`, which sets `RekeyPending` on the space when the
device signed its current key or sealed a blob under the space key or an open channel key, and on each
private channel whose current key it signed or whose blob it sealed. Event `SpaceChanged` reason `key`.
The pending rotation that the apps of an owner, admin or manager run by themselves writes a commitment
signed by a device that is still listed and re-seals every slot (an `unknownAuthor` blob by its AEAD,
`arch-spaces-channels.md` 5.2 step 4). Same mechanism as a member leaving: no wire change, no client
change. Until that rotation commits the scope is in the usual pending state (no new invite, no blob
write); invites of other creators are stale until re-wrapped, as after any rotation.

Role lock of the admin settings writes (review 5): `PUT /groups/{id}/bot-talk` and `PUT
/groups/{id}/topic` take, after the fence and BEFORE the admin check, the lock the role changes of that
group take: the group row, and for a channel its space row first (same order as A13). A demotion that
commits while the request waits is seen by the check.

## Review 6 (client)

- Key granted at an admission: `SpaceService.addMember` reads the space again after the add and sends the
  verified key of the LISTED epoch only while the identity is in the listed roster (the rule
  `addChannelMember` had since review 2). Before, a late answer could send the replacement key of a
  rotation that removed the same identity meanwhile.
- First key of a private channel: the key is promoted before it is distributed, so the outbox entry now
  stays until the distribution ended; a retry finds the key by its commitment (pending or verified),
  skips the identities in `delivered` and sends to the picked people AND bots (`bots` was left out) that
  the server still lists in the channel. A channel rotated meanwhile: only the own devices get the old key.
- Bot delegation drafts: the record keeps `basis`, the payload hashes a draft descends from (the list
  the bot was known to hold, then every unconfirmed own list). A bot report outside that chain replaces
  the draft whatever its version (an offline desktop at v3 against the phone's revocation in v2).
  `resend` and `resendPending` first ask the bot and send only when every bot device answered and the
  draft is still the tracked list; no answer = nothing sent, the next start, reconnect or manual resend
  asks again.
- Own-device key pushes (`SpaceController`): a push of space keys or of the identity signing key that
  fails at a link or in a sync is repeated by a timer (61 s, at most 5 times, then the next connect).

### Review 7

- Delegation version = the highest version a bot device is KNOWN to hold + 1 (reported list, list in
  force, device answers). An own list the bot never confirmed does not raise it: the next edit replaces
  such a draft at the same version. With that the bot's own rule (only a higher version is accepted) is
  the predecessor check: a list another device got accepted since this device last heard from the bot
  has at least that version, so the stale edit is refused and the bot's list replaces it in the app.
  While a draft is unconfirmed, `publish` asks the bot first (up to the 10 s request timeout), so a draft
  the bot already holds counts as confirmed and a changed base ends in `staleBase` before signing.
- A pending draft without `basis` (signed by an app before 1.5.0) is unverified: against any different
  list of the bot it is not tracked and never resent; the user sees the bot's list with the "draft
  discarded" notice (`draftSuperseded`). Only a list every bot device confirmed needs no ancestry.
- `IdentityKeySync.incomplete`: a pass that ended without an error but left an own device unserved
  (key bundle missing, capability `idkey1` not published yet) is retried by the same timer as a failed
  one. A companion on an older app costs those 5 passes per connect (one capability query each); once
  it is updated it asks for the key itself (section "Request", review 4 of 1.6.0).
- Private channel create: only a definitive refusal (4xx except 408/429) of the roster read counts as
  "left the channel". A timeout, lost connection or 5xx keeps the outbox entry for `resumeOutbox`.

### Review 8

- Key-request answer bound to the checked roster. `handleKeyRequest` answered with "the local current
  key of the requested epoch". The local store moves on its own: a member could ask for the NEXT epoch,
  be removed, and the rotation caused by that removal could promote exactly that epoch between the
  handler's `GET /spaces/{id}` and its lookup. Now an answer is only the key the fetched space (or
  private channel) lists: same epoch AND same commitment as the DTO the requester's membership was read
  from. A request for any other epoch is not answered.
- Space keys for a restricted bot. The identity-bound relay applied the bot's 1:1 inbound rule
  (owners, `directSpaceIds`). A space or channel key comes from whoever rotates or admits (any owner,
  admin, manager or linked device of one), so a bot in mode `owners` with a space grant but no direct
  grant never got a key from anybody but its owners, while the sender recorded it as delivered; the
  answer to the bot's own key request was dropped the same way. Rule now, in
  `SendReliableIdentityDeviceMessageSilent` ONLY: such a bot also takes the send from an identity that
  is a current member of a not deleted space the bot is a member of (`BotInboundPolicy.SharesSpaceAsync`,
  membership read at send time). Every other relay keeps the strict rule, so the bot's ordinary 1:1
  restriction is unchanged; the bot runtime already reads only key messages from a space peer it would
  not otherwise admit (`isSpacePeer`). Membership and not the grant lists, because the bot holds the
  space key by being a member, whatever it was granted to answer. Known rest: a `space-key-request`
  TO a restricted bot from a non-owner still uses the plain relay and is dropped; the asker gets the
  key from another holder.
- Own devices after a key became current. The distribution of a rotation (and of a private channel's
  first key) records an identity as `delivered` after one try, and the outbox entry goes at the commit.
  An own device that was skipped (capability not published, key bundle missing) waited for this
  device's next sync. Now: (a) a send that could not be encrypted for an own device
  (`SpaceControlUndelivered`) does not record the own identity as delivered; (b) create, join, a
  committed rotation and a private channel create end with the tracked pass
  (`shareKeysWithOwnDevices`, per device, scope and epoch). Own devices the hub accepted the key for
  during the distribution get their marker first, so nobody is sent it twice (memory only: after a
  restart the pass repeats the send, which the receiver drops). (c) A pass that ends without an error
  but leaves a device unserved sets `SpaceService.ownShareIncomplete`; a pass the service started
  itself reports failure or incompleteness through `onOwnDevicesUnserved`. `SpaceController` runs ONE
  bounded retry timer for all of it (61 s, 5 tries, restarted by a new event).
- Reconnect sync: `SpaceController.sync` calls `refreshAll(shareWithOwnDevices: false)` and pushes
  space keys and the identity key itself through `_serveOwnDevices`, so a link first seen by a sync
  gets the same retry as a link event. `refreshAll()` without the argument (bots) is unchanged.
- Devices of OTHER members stay as designed: a skipped device is served by its own identity or asks
  (`requestMissingKeys`); the sender keeps no per-device record for identities whose lists it cannot
  verify at retry time.

### Review 9

- Bot delegation state (`bot-delegation-state`, arch-delegation.md 4.1) uses the identity-bound relay,
  bound to the root owner identity, for the requesting device and for the owner's other capable
  devices. The bot picks them from its stored copy of the owner's list, so the plain relay could keep
  telling a revoked companion every new grant and revocation. Now the server delivers and replays only
  while the device is in the owner's current list (`not_identity_device` otherwise, logged by the bot,
  ids only). Old server: the owner's primary through the plain silent relay, companions nothing. Bot
  images must be rebuilt for this.
- Business group rows stay on the enrolled device, and a link never removes the last admin of a group
  (see "Rows that name a companion").
- A committed rotation runs the tracked own-device pass even when its final refetch fails.
- An ordinary group that is still empty: built in review 12 for the creator's own devices (header
  over the existing contact sync). The devices of the OTHER members still learn it from its first
  message or topic.

## Tests

### Review 10

- A key-request answer ends with "nothing sent" for every refusal of the sender, also for a request of
  an OWN device: `not_own_device` (removed from the list after it asked), a server without the checked
  own-device relay, and a device without a key bundle. These used to leave `handleKeyRequest` as an
  error; the app's control queue keeps a row whose handler throws and stops, so one such request held
  back every later control message of the device, the identity signing key included.
- A device that was used on its own and is then linked (its user emptied it first, link UX A3) may be
  a contact of other people and a member of groups with them. The server lists those groups under the
  identity it joined ("Rows that name a companion"), and the hub requires every device of that
  identity. A peer that knew the device as a contact refused the list that names it
  (`device_claimed_by_other_identity`) and could not send to the group any more. Verified identity
  transition (`DeviceDirectory`, multi-device spec "A fetched list is stored only if"): a list may name
  a STANDALONE identity the peer knows when the entry carries exactly the keys the peer pinned for that
  device. The entry's consent is then a signature of the device's own key over (primary, device), which
  the list's author cannot make. Still refused: no pin, other keys, a device listed by another
  identity, a primary whose stored list has companions.
- Identity-bound relay: the business policy is evaluated AFTER the device-list lock is taken, for the
  two identities resolved under it, without the pair cache. Before, a link that committed while the
  send waited for the lock could turn the sender into a device of an enrolled employee and the key was
  still stored.
- Wipe of a removed companion (and the reset before linking): the database transaction writes a marker
  (`identity_seed_clear`) that is deleted only after the secret store deleted the copy of the identity
  signing key. A crash or a failing secret store between the two leaves the marker; the next start of
  a device that is not linked deletes the copy (only the copy: the wipe does not run again). A failed
  deletion no longer stops the wipe before it reloads and reports the removal.
- Capabilities: a publication that fails with a transient error (offline, 408, 429, 5xx, transport) is
  retried by a bounded timer (5 times, the interval of the own-device retry), so a newly linked device
  becomes "capable" for the phone's identity key retries without a reconnect. Any error of the
  publication no longer ends the sync.
- Migration `MoveCompanionGroupRowsToIdentity` (edited again, not yet released): a fourth statement
  removes from the bot-talk allowlist of ordinary groups every companion id that has no member row in
  the group afterwards, like the live link does. A row the migration keeps keeps its entry.

### Review 11

- Apps before 1.5.0 keep sending to a group a linked device brought along. The row move makes the hub
  require every device of the identity, and an app before 1.5.0 that has the device as a contact
  cannot verify the list naming it (no identity transition there), so its sends failed for good
  (`device_list_stale`, then its own refusal). Now:
  - `DeviceListMembers.FormerIdentity` (bool): set at the link for a device whose ordinary-group rows
    moved, and by the migration (first statement, before the rows are deleted) for stored companions
    with such rows. Gone with the list row at unlink; a later link sets it again from
    `Devices.FormerIdentity` (review 16).
  - Capability `idmove1`: published by 1.5.0 apps and the 1.5.0 bot runtime (both verify the
    transition).
  - Hub, both fan-out methods: when the declared set is not complete, a required device that is
    marked, belongs to ANOTHER identity than the sender's, and whose sender has not published
    `idmove1` is taken out of the required set. Everything else is unchanged (`device_list_stale` for
    any other missing device, also for an unmarked companion of the same identity). The check is about
    completeness, not secrecy: the message reaches the identity's other devices; the marked device
    misses that sender's messages until the sender updates. A complete declaration costs no query.
  - WHY a marker and not "any companion": an old app with a stale list must still be told to refresh
    it, or devices linked the usual way would silently miss its messages.
- A saved contact that was never written to has no pinned keys (adding a contact stores none). When it
  is listed as a companion, `DeviceDirectory.refresh` first takes the pin through the normal session
  start (`ensurePinned`, the callback that pins a primary: key bundle, X3DH), then applies the review
  10 rule. Trust is that of a first message to the contact: the keys come from the server's bundle for
  that device id, and a list whose entry carries other keys is still refused. A session that cannot
  start leaves the list refused, as before.
- Ordinary-group admission (`POST /groups`, `PUT /groups/{id}/members`) decides the business policy for
  the IDENTITIES resolved under the fence, without the pair cache (`IsAllowedBetweenIdentitiesAsync`,
  the review 10 rule of the identity-bound relay). The cache is keyed by raw device ids, so an
  allowance from before the caller's device was linked admitted a member the identity's organization
  forbids. The send paths without a list lock keep the cached check (`Business:PolicyCacheSeconds`).
- Device cap of ordinary groups: 409 `group_device_limit` (`groupId` when the group exists) from
  `POST /groups`, `PUT /groups/{id}/members` and `PUT /devices/{id}/device-list` when the devices of
  the members (companions included) would exceed 256, the hub's fan-out cap. The link counts the
  groups the identity is in and those whose rows move to it, as they are after the move; nothing is
  changed when it refuses. Before, only channels of a space were checked, and a group over the cap
  could not be written to by anybody (`fanout_too_many_devices`). Business groups are not counted
  (primary-only send path). An old app shows its generic error.
- Not done in review 11, done in review 12: the migration and the device cap, invite secrets on other
  own devices.

### Review 12

- Invite secrets are DERIVED, not synced. A new invite of an app that holds the identity signing key
  gets a version 8 UUID (RFC 9562 "custom"; random-secret invites keep version 4) and
  `secret = HKDF-SHA256(ikm = identity signing seed, salt = empty,
  info = "CallType-SpaceInviteSecret-v1" 0x00 inviteId(16 bytes), 32)`
  (`deriveInviteSecret`, `SpaceInviteLink.derived` / `ofIdentity`, `isDerivedInviteId`). Everything
  behind the secret (auth token, wrap key, grant, link form) is unchanged, so the server and joiners on
  any app version see an ordinary invite.
  - WHY derived instead of a new own-device message: the seed is on every verified own device since C2,
    under the rules that already decide who may have it. Nothing new is sent, stored per device,
    served, retried or taken back at an unlink, and a device linked later has every invite the moment
    it has the identity key.
  - `SpaceService.inviteLink(inviteId, createdBy:)`: the local row when there is one, else the derived
    link for a version 8 invite of the own identity, else null. The app's invite list uses it
    (`hasSecret`, `link`); a revoked invite has no link.
  - Rotation of the space key: the commit re-wraps the rotating identity's derived invites the server
    lists (one `GET .../invites` per rotation, outside the retry rounds) together with the local ones.
  - Rotation by somebody else, or by an own device without the key: every own device with the key
    re-wraps the stale derived invites at its next refresh. One `GET .../invites` per space and key
    epoch (`backup_state` `space-invites-epoch:<spaceId>`, written only after a pass that had the key
    and dealt with every stale invite; deleted with the space), so a refresh costs no request once the
    epoch is settled.
  - The version nibble is the only marker: a derived secret is never wrapped for a version 4 id (it
    would replace the grant of a link somebody handed out with one that link cannot open).
  - Security: HKDF is one way, a joiner holding a link learns nothing about the seed or another
    invite. Whoever holds the identity seed can compute the secret of every derived invite of the
    identity once they know its id; ids are listed only to the identity (and to owner/admins of the
    space). A removed device that kept the seed (see the security consequence of C2) is in that
    position for invites it can still learn the id of; revoke open invites after a theft. Bots do not
    pass a seed (they never invite) and keep random secrets.
- `PUT /devices/{id}/device-list`: 409 `{code: "business_conversation_required", groupId}`, nothing
  changed, when the row move would make the identity a member of an ordinary group with somebody its
  organization requires business conversations with (`GroupEndpoints.GroupRefusedByPolicyAfterLinkAsync`:
  only groups the identity is not in yet, uncached batch rule of space admissions, under the list
  write lock). The move is an admission, and create and add already refuse that pair. The way out:
  the device leaves that group before it is linked. An old app shows its generic linking error.
- Migration, device cap: a group the move would put over 256 devices is left out of every statement
  (work table `_MoveSkipGroups`, read once before anything changes, same count as the live check). It
  stays as before 1.5.0: the row names the device. See Limits.
- Migration, sole admin row of a bot's companion: unchanged (kept, review 9). Declined as a finding:
  before 1.5.0 no companion could manage anything, so that group had no acting admin before the
  migration either; the row counts again when the device is unlinked, and making another member admin
  in a migration would hand out rights nobody gave.
- A group created on one device is announced to the identity's other devices:
  `ContactSyncService.conversationCreated` sends a `contact-sync` snapshot with that one header
  (id, type, title) through the own-device fan-out, `GroupController` calls it after the create. The
  receiver is the existing one (unknown header inserted unless the chat was deleted there, a known one
  only gains a missing title), so apps before 1.5.0 show the group too. Never for a business group.
  With no other own device nothing is sent; a failed send stays in the own-device outbox.

- Server (Testcontainers): `GroupEndpointsTests` (companion of an admin manages, creates for its identity,
  group rows of a linked device, see review 8), `SpaceEndpointsTests.Companion_manages_everything_its_identity_may_and_nothing_more`,
  `SpaceRekeyTests.Companion_of_the_owner_rotates_the_space_key_and_signs_as_itself`, adjusted cases in
  `SpaceInvitesTests`, `SpaceMembersTests`, `SpaceChannelsTests`, `SpaceBlobsTests`,
  `GroupTopicsAndRolesTests`, `GroupBotTalkAndMuteEndpointsTests`.
- Server, review 2: `SpaceEndpointsTests.Companion_removed_while_its_request_waits_for_the_lock_no_longer_acts_for_the_identity`
  (settings under the space row lock, create under the identity lock; the request is seen waiting in
  `pg_stat_activity` before the removal commits).
- Core, review 2: `space_service_test.dart` (no begin without the current key, rotation after it
  arrived), `identity_key_sync_test.dart` (forced markers).
- Review 3, server: `FanoutHubTests` (`Identity_bound_send_...`: current companion and primary only,
  revoked companion refused, queued copy deleted by the revocation and never replayed, the send waits
  for a list write in flight), `GroupEndpointsTests` (identity fence: a companion that moves to another
  member while the leave waits removes nobody; a companion revoked while its request waits gets 403 for
  leave, topic, removal and role), `RateLimitTests` (default budget, `Retry-After`).
- Review 3, core: `fanout_sender_test.dart` (the sender's choice of relay, old server = primary only),
  `signalr_client_test.dart` (hub method), `space_service_test.dart` (revoked device gets nothing on
  the first distribution, for a member added during the rotation, in the recovery after a crash, for
  a new member and a key-request answer; old server; 100 members inside one window; 429 in the middle
  resumes by itself and repeats nothing; 429 at begin and at create). Bot: `spaces_test.dart`.
- Review 5, server: `FanoutHubTests` (own-device copy removed with its recipient although the sender was
  revoked first; a revocation committing while the replay waits keeps bound copies back),
  `GroupEndpointsTests.An_admin_demoted_while_its_settings_write_waits_changes_nothing`,
  `SpaceRekeyTests.Scopes_signed_or_sealed_by_a_companion_that_is_removed_or_deleted_get_a_pending_rotation`.
- Review 5, core: `space_service_test.dart` (a linked device without sessions rotates 100 members over
  several windows, the refusal is a `DioException` from the key-bundle request; create and channel
  create come back by themselves; a deleted signer: join fails, the flagged rotation repairs it),
  `identity_key_sync_test.dart` (marker expiry). The test net charges a key bundle per first send
  (`Net.sessionBundles`); it does not run the real `FanoutSender`.
- Review 6: server `SpaceRekeyTests.A_commit_and_a_blob_write_of_a_companion_wait_for_a_device_list_write_in_flight`;
  core `space_service_test.dart` (space member removed before the add returned; private channel key
  distribution interrupted and resumed, bots included, a member removed meanwhile); app
  `bot_delegation_service_test.dart` (higher-version draft against another device's list, no blind
  resend), `companion_link_sync_test.dart` (failed push at a link repeated without a reconnect).
- App, review 2: `bot_delegation_service_test.dart` (`staleBase`, status after a collision,
  `signingKeyChanged`).
- Protocol: `test/messaging/identity_key_test.dart`.
- Core: `test/devices/identity_key_sync_test.dart`, `test/spaces/space_service_test.dart`.
- App: `companion_link_sync_test.dart` (key handed at the link, tablet served by the web while the phone
  does nothing, removed and linked again), `space_flow_test.dart` (companion creates a space and manages
  a roster, names), `bot_delegation_service_test.dart` (companion issues and revokes),
  `group_info_controller_test.dart`, `bot_talk_test.dart`.
- Review 8: server `GroupEndpointsTests.Linking_a_device_moves_its_group_rows_to_the_identity_and_only_the_identity_row_counts`
  (real `PUT device-list`; demoting the identity takes the rights of the device that held the admin
  row), `A_stored_companion_row_gives_no_rights_until_the_migration_moves_it_to_the_identity` (runs the
  migration SQL twice), `FanoutHubTests.Identity_bound_send_reaches_a_restricted_bot_from_a_space_peer_and_its_1to1_rule_stays`
  (real hub; plain relays still drop, stranger, deleted space, removed member). Core
  `space_service_test`: key-request answer bound to the listed epoch and commitment; rotation ends with
  the tracked pass (skipped device reported and served by the retry, nobody twice). App
  `companion_link_sync_test`: a link first seen by a sync whose space key pass ends unserved is retried
  without a sync or reconnect.
- Review 9: server `GroupEndpointsTests.Linking_a_device_leaves_its_business_group_rows_on_the_device`,
  `Linking_the_last_admin_to_a_bot_identity_is_refused_until_another_admin_exists`,
  `The_migration_skips_business_groups_and_keeps_a_last_admin_row_of_a_bot_companion`. Bot
  `delegation_flow_test`: the state leaves only through the identity-bound relay (a companion the
  server refuses gets nothing, old server = primary only). Core `space_service_test`: a rotation whose
  last refetch fails after the commit still runs the tracked own-device pass.
- Review 10: core `space_service_test` (own-device key request refused by the server or an old server
  answers nothing), `device_directory_test` (a pinned contact moves by its consent; no pin, other keys
  or own companions refuse). App `companion_link_sync_test` (such a request leaves the control queue
  and the next row is handled; a refused capability publication is repeated without a reconnect),
  `multi_device_flow_test` (a contact linked to another identity: the peer's group send passes the real
  fan-out and reaches every device), `device_service_test` (failed key deletion at a wipe, finished at
  the next start). Server `FanoutHubTests` (identity-bound send: business policy for the identities
  after a link in flight), `GroupEndpointsTests` (migration prunes the allowlists; a re-added device is
  not allowed again).
- Review 11: server `SpaceAdmissionCapacityTests` (group add and create decide the policy for the
  identity against a cached pre-link allowance; link, add and create over 256 devices of an ordinary
  group; a device whose rows moved is optional for a sender without `idmove1` only, never an unmarked
  companion, never for its own identity, marker not set by a link without rows),
  `GroupEndpointsTests` (migration marks). Core `device_directory_test` (never messaged contact:
  pinned by the refresh and moved; refused when the session cannot start or the served keys differ).
  App `multi_device_flow_test` (saved, never messaged contact linked to another identity: the group
  send passes the real fan-out and reaches every device).

### Review 13

- Own-device relay names the identity (server + core). New hub method
  `SendReliableOwnIdentityMessageSilent(identityId, recipientDeviceId, messageId, encryptedBodyBase64)`:
  the own-device relay, and sender AND recipient must both be devices of `identityId` in the current
  lists (checked under the shared list lock; else `not_own_device`, nothing stored). The stored row is
  bound to that identity as before. WHY: "one identity" did not say which. Two companions removed from
  A and linked to B while a send was in flight were one identity again, and A's key (the signing seed,
  a space key) was handed to a device of B. `HubSpaceControlSender` passes the identity the message
  was built for, for `identity-key` and for own `space-key`. The unnamed
  `SendReliableOwnDeviceMessageSilent` stays for apps before 1.5.0. A 1.5.0 app on a server without
  the named method: the identity key is not sent at all; a space key goes through the unnamed relay
  (the same envelope), as apps before 1.5.0 do.
- Identity key before the link is applied (core + app). `IdentityKeySync.handleMessage` throws (the
  control queue keeps the row) while the sender's identity is the one this device consented to join
  and the list is not applied yet (`DeviceService.expectsLinkTo`, the in-memory pending link). It
  happens when the device already has a session with the phone (a companion that was removed and is
  linked again): the inbox then decrypts without reading any list. Once the link is applied the row
  is judged by the unchanged rules (pin check); a link given up or timed out drops it at the next
  drain. No receipt, no new message.
- Group headers through "disconnect and link" (app). `resetForLinking` writes the id and title of the
  device's ordinary groups (not business groups, not channels) to `backup_state` `link_stash:groups`
  before it deletes the conversations; the device still counts as empty. `restoreLinkStash` puts the
  headers back and removes the stash:
  - when the link is applied, before `becameCompanion`: the identity is a member of these groups now
    (row move, review 8). `ContactSyncService.announceGroups` then sends the device's ordinary group
    headers to the other own devices over the existing contact sync snapshot (receiver unchanged, old
    apps included; a chat deleted there is not brought back). A transferred group is therefore listed
    on every device of the identity without waiting for a message;
  - when the user gives up linking ("start here", `OnboardingController.onLinkAbandoned`): the device
    is still a member itself. A link the server refused because of one of these groups
    (`companion_last_admin`, `business_conversation_required`, `group_device_limit`) can be resolved
    there (leave the group, appoint an admin) and tried again.
  Messages are not kept: deleting them is what the user confirmed. A wipe after a removal deletes a
  leftover stash.
- Group admin controls (app state): `GroupInfoController.isAdmin` and `BotTalkController.canEdit`
  count only the row of the IDENTITY, like the server. A leftover row that names a companion itself
  (a group the migration left alone) shows no controls.
- Tests: server `FanoutHubTests` (named relay: passes for the current identity, refused for the
  former one after both devices moved, refused for a companion's own id, bound to the named identity).
  Core `signalr_client_test` (named method, fallback for space keys only, remembered per connection),
  `identity_key_sync_test` (kept while the link is expected, dropped when given up, a stranger
  dropped). App `companion_link_sync_test` (a web linked again, list hint held back: the key waits in
  the control queue through the real inbox and is stored when the link is applied, no second send),
  `contact_sync_flow_test` (headers set aside, empty device, restored and announced to the phone at
  the link; restored when given up; business group, channel and 1:1 not kept), `bot_talk_test`,
  `group_info_controller_test`, `onboarding_link_first_test`.

### Review 14

- Sessions with a device that moved (core, `DeviceDirectory._retireSessionsOf`). A used device is
  emptied before it is linked and its Signal sessions go with that; everybody who talked to it keeps
  theirs, and a sender picks its active session by the lowest session id, so a new session opened by
  the device does not replace the dead one. The phone that linked it encrypted the identity signing
  key (C2), the space keys and the contact sync under the dead session and recorded them as served.
  Now: in the transaction that stores a list, the ACTIVE session row is deleted for every device the
  list adds that (a) enters our own identity or (b) was known here as a standalone identity (a
  contact, a stored list of its own). The next message to it starts a new handshake. The archived
  sessions (`<device>:<sid>`) stay: receiving goes by the session id in the envelope, so it also
  works when the device kept its sessions (removed and linked again) or opened a new one before we
  read the list, and both sides settle on the lowest id of the sessions both hold. Not for every
  added device: a companion first heard of through its own first message has a fresh session, and a
  session started by the review 11 pin in the same refresh is left in use. No wire change, no change
  to `SessionManager` or the vectors. Cost: one extra handshake per such device.
- "Disconnect and link" is refused while the device is in a space
  (`DeviceService.linkResetRefusal` -> `LinkResetRefusal.spaces`, also thrown by `resetForLinking` as
  `LinkResetRefused(reason)`; checked again inside the processing queue). The server refuses such a
  link (409 `companion_has_spaces`) only after the reset had deleted the space and channel keys, and
  for a space whose only key holder is that device nothing brings them back. Decided from the local
  space rows (what the reset would destroy). The link screen asks before the confirmation dialog; it
  shows the existing "cannot be linked" text until a text for spaces exists (ui-todo).
- Apps before 1.5.0, the identity as the unit (server, replaces the per-device rule of review 11):
  such an app refuses the WHOLE list that names its contact, so it also never learns that
  identity's other companions it had not verified before. The hub now lets a sender without
  `idmove1` leave out every companion of ANOTHER identity that has a device marked
  `FormerIdentity`. The primary stays required (it is the identity, no list needed), an identity
  without a marked device is unchanged, and so is a sender with `idmove1`.
- A former primary with stale companion rows (P2). `GET /devices/{id}/device-list?own=true` returns
  the list `id` itself signed as a primary, whatever identity it is in now (the row is kept when a
  device becomes a companion; 404 when it never signed one). `DeviceDirectory._settleFormerPrimaries`
  asks for it before a list is judged, for each listed device stored here as a primary WITH
  companions, and stores it when it verifies under that device's pinned signing key, is newer than
  the stored one and is EMPTY. Then the review 10 rule decides the move. A list that still has
  companions, a server before 1.5.0 (answers with the current list), no pin, or a list that would
  unlink this device: nothing changes and the new list stays refused, as before.
- Tests: server `SpaceAdmissionCapacityTests` (old app: primary alone accepted, primary never
  optional, an identity without a mark keeps its companions required, a 1.5.0 app must name all),
  `DeviceListEndpointsTests` (`own=true` after the move, 404 for a device without a list). Core
  `device_directory_test` (five session orders: emptied device, emptied device that wrote first,
  device that kept its sessions, own identity, fresh companion untouched; former primary: moved with
  the final list, refused for none, old server, non-empty, wrong signer, not newer). App
  `contact_sync_flow_test` (a web that had a two-way session with the phone, emptied and linked,
  receives the contact sync), `space_backup_test` (reset refused with a space, nothing deleted;
  allowed after leaving).

### Review 15

- A companion that missed its removal while its former primary joined another identity (core,
  `DeviceDirectory`). The companion asks for "the list of my primary" and is answered with the new
  identity's list, which does not name it (`unrelated_list`), and `_settleFormerPrimaries` skipped a
  former primary whose stored list contains this device. The removal was never applied: the device
  kept its companion state, the identity signing key copy and its space keys. Now, in both places
  (`_refresh` when the served list is not the one of the identity a companion was resolved to;
  `_settleFormerPrimaries` for a former primary that lists this device), the list the former primary
  signed itself (`?own=true`, review 14) is fetched and applied through the NORMAL path
  (`_applyOwnListOf` -> `_apply`): verified under the pinned key, newer than the stored one, change
  event included, so `DeviceService` wipes exactly as for an ordinary removal. Not limited to an
  empty list: any newer list the primary signed without this device is its removal. Old server,
  offline, wrong signer, not newer: nothing changes (as before).
- Own-device space keys are bound to the identity that held them (core, `SpaceService._sendOwn`).
  `shareKeysWithOwnDevices` reads the identity together with the refreshed list (no await between),
  `_sendKeys` and `_sendKeysToOwnDevices` read it before their first await; the in-queue check, the
  stored-list lookup and the named relay call all use that captured value, and a pass stops when the
  identity changed while it collected keys or waited for the capability query. Same rule as
  `IdentityKeySync`. Before, "our identity" was read again at the send: sender and recipient that
  moved together to another identity passed the local check and the named relay.
- A member added by the id of one of its LINKED devices gets the key (core `SpaceService.addMember`,
  `addChannelMember`). The server adds the identity; the client compared the refreshed roster with
  the id it had asked with and sent nothing. `PUT /spaces/{id}/members` already answers
  `{deviceId, role}` with the identity; `PUT /groups/{id}/members` on a channel now answers
  `{message, deviceId}` (additive). A server before 1.5.0 does not name it: the id asked with is
  used, as before (the member then asks for the key).
- `identity-key` from a sender that is no longer in the identity: see C2, condition 2.
- Tests: core `device_directory_test` (removed while offline then primary relinked, through the own
  refresh and through the new identity's list; old server, wrong signer, not newer stay linked),
  `space_service_test` (both devices move during the capability query: nothing sent; companion id at
  space and channel add, old channel answer), `identity_key_sync_test` (pinned key from a sender
  outside the identity stored, a wrong key from it dropped). Server `SpaceChannelsTests` (answer
  names the identity for a companion id).

### Review 16

- "Disconnect and link" and a space that is being created (app). `SpaceService.create` writes the
  key and its outbox entry first; the space row appears with the server's answer. When that answer
  was lost, the reset found no space row, deleted the only key and the entry that would finish the
  creation, and the server then refused the link (the device owns a space). Now a `create` entry in
  the space outbox refuses the reset like a space does (`LinkResetRefusal.spaces`), except for a
  space the user has left since. Key and entry are written in ONE database transaction, and the
  reset checks inside its own, so it sees both or neither.
- Sessions with a moved device, every peer (core, replaces the contact rule of review 14):
  `DeviceDirectory` drops the active session of EVERY device a list newly attributes to an
  identity, except one it started in the same refresh. A former group peer has a session with a
  device it never saved as a contact and kept encrypting group copies on it for the emptied
  device. Cost: a companion whose list could only be verified after its first message gets one
  more handshake. The usual first contact has no session yet when the list is stored (the inbox
  reads the list before it decrypts).
- A stale attribution to another identity (core). Before a list is judged, `DeviceDirectory` reads
  the CURRENT list of every identity that a listed device is still attributed to, through the
  normal verified path (newer, signed by that identity), or the list that identity signed last when
  it has become a companion itself (`?own=true`). A primary that had learned device D as a
  companion of A no longer refuses its own list after A removed D and D was linked to it. The
  refusal stays when A's list still names the device, does not verify, or cannot be read.
- `Devices.FormerIdentity` (server, P2; column in the unreleased data migration, still two EF
  migrations): set with `DeviceListMembers.FormerIdentity` at the link and by the migration, never
  cleared. A device that is unlinked and linked again has no rows left to move; its new list row
  takes the mark from the device, so apps before 1.5.0 that know it as a contact can still leave it
  out of a fan-out.

## Limits

- "Disconnect and link" still deletes the device's messages, contacts and sessions BEFORE the server
  decides about the link; only the group headers survive a refused link (review 13). The device being
  linked is not told why a link was refused: the reason is shown on the phone, and the device's wait
  ends by its timeout. A restored header can name a group the device was removed from while it waited.
- A key kept for a pending link (review 13) is kept in memory terms only: after an app restart during
  the wait the device no longer expects the link and drops it (repeated when the served marker
  expires or by a forced pass).
- On a server before 1.5.0 the identity signing key is not copied to linked devices (no relay that
  names the identity).

- Business conversations stay primary-only for sending.
- Invites made with a random secret (apps before 1.5.0; a 1.5.0 device that had no identity key at
  that moment) can be shown again and re-wrapped only on the device that created them. When another
  device rotates the space key, such an invite is stale until its creating device is online again.
  Before 1.5.0 only the primary could create invites, so these all live on the phone.
- A device without the identity key yet (a companion just linked, or linked to a primary on an older
  app) creates random-secret invites and cannot re-wrap the identity's derived ones.
- The 1.5.0 migration leaves a group alone that the move would put over 256 devices: its companion
  rows keep naming the device (it reads, and manages nothing, as before 1.5.0) until the device is
  linked again while the group fits. A group that is over the cap ALREADY (without any move) is not
  repaired by anything; its sends fail with `fanout_too_many_devices` until a member leaves.
- The migration does not apply the organization policy the link checks since review 12 (enrollments
  are in the other database): for stored memberships the hub refuses the affected sends, as for a
  policy switched on later.
- The devices of OTHER members learn an empty group only from its first message or topic.
- Applied to 1.5.0 only (C2 off), no longer true in 1.6.0: delegations are issued and revoked on the
  primary only; a companion reads the list.
  An invite link can be shown again and re-wrapped only by the device that made it (the primary rebuilds
  the secret of its own invites from its key, a companion keeps a random secret in its database). When a
  companion rotates the space key while the primary is away, the primary's invites are stale until it
  is online again, and the other way round. Every limit in this list that speaks about the identity key
  on a linked device applies from 1.6.0.
- No rotation of the identity signing key (see the security consequence).
- A companion linked to a primary that runs an older app cannot sign delegations.
- Revoking a companion does not rotate space keys FOR SECRECY: the device keeps every key it was handed
  while it was linked, also a replacement key that becomes current after the revocation. After the
  revocation it is handed no further key (live or from the queue). A message the server already handed
  over cannot be recalled. Whether every revocation should set `RekeyPending` is an open product
  decision. (A removed companion that SIGNED something does cause a rotation of those scopes, see
  "Signers that leave the list"; that is about verifiability, and the new key reaches the members only.)
- The identity key's served marker has no receipt: a copy lost inside the 30 days is repeated only when
  the marker expires, or at once by a forced pass (a new link).
- Own copies of ordinary 1:1 messages (fan-out, not a checked relay) are still deleted at a revocation
  only when their sender is on the list being replaced.
- The identity-bound relay trusts the server's current device lists, like every routing decision. A
  server that keeps a revoked device in its lists (or replays the old signed list to clients) is not
  detected by a client; that needs list transparency and is not part of 1.5.0.
- A 1.4.x client still sends keys for other members through the plain relay, which cannot refuse them
  (the server cannot tell a key from another message).
- When the sender's stored list is behind in the other direction (a device linked since), or on a
  server without the relay, that device gets the key from its own identity at its next sync, not at once.
- A rotation of a space with far more than 11 channels needs more than one request window (two requests
  per blob slot); it continues by itself after each window.
- Delegation drafts: the bot cannot check what a list was built on (the list carries a version, no
  parent hash). Since review 7 a list never has a higher version than "what the bot was known to hold
  + 1", so a stale edit loses against another device's accepted list. Left: two devices that sign the
  SAME version from the same confirmed list at the same moment; the first to arrive wins on each bot
  device, the other is rejected and shown as such (a bot with several devices can briefly hold both).
  Closing that needs a parent hash in the signed list (wire change, both bot runtimes).
- A second edit while the first is unconfirmed AND the bot is offline: both wait in the server queue at
  the same version, the bot applies the first and rejects the second. The app shows the rejection and
  the bot's list; the second change has to be made again. (Before review 7 the second one won, and so
  did a stale edit over another device's revocation.)
- A draft whose send failed is not resent while the bot does not answer; it stays `pending` until the
  next start, reconnect or manual resend finds the bot online.
- Nothing here was run by hand on real devices; see `docs/acceptance/any-device-management.md`.
- Identity transition (review 10) needs the peer's app at 1.5.0. A peer on an older app that has the
  linked device as a contact still refuses the list. Since review 11 its messages to a group that
  device brought along are delivered to the identity's OTHER devices; the linked device itself misses
  that peer's messages until the peer updates. An old peer whose stored list of that identity is only
  stale (it could verify the device) is not told to refresh it for that one device either; it learns
  the device from its first message. Not covered: a device that brought no group rows (it is not
  marked) and joins an identity the old peer already shares a group or 1:1 chat with; that peer's
  sends to this identity fail as on master. The 1:1 conversation with the former standalone
  identity is not moved or merged: it stays in the peer's list and sends to it are refused
  (`recipient_is_not_primary`), as before 1.5.0.
- A known primary whose STORED list still has companions moves only after the final empty list it
  signed was fetched (`?own=true`, review 14): not on a server before 1.5.0, and not while the peer
  has no pinned keys for it.
- A companion whose former primary joined another identity (review 15) learns its removal only from
  a server with `?own=true` (1.5.0). There is still no request for the identity signing key: a
  linked device whose copy was lost in the server queue (30 days) waits for the served markers of
  the holders to expire (30 days).
- Sessions with a moved device are renewed by every peer when it stores the list that names the
  device (review 16). A peer that has not read that list yet (offline, or its refresh failed) still
  sends on the old session until then.
- A device attributed to another identity moves only when that identity's newer list can be read
  and verified at that moment (review 16); offline or rate limited, the list is refused and the next
  refresh tries again.
- A space creation that never finishes (the device stays offline, or the server keeps failing)
  refuses "disconnect and link" until it is finished or abandoned; the text shown is the one for
  spaces (ui-todo).
- Old apps (no `idmove1`) and an identity with a marked device: the companions they leave out miss
  that sender's messages until the sender updates; nothing tells the old app to refresh that
  identity's list.
- The transition trusts the device's signing key like everything else it signs: whoever holds a copy
  of an identity's signing key (its linked devices, C2) could, together with a server that lists it,
  make peers attribute that identity's primary to another identity.
