# Any linked device manages: spaces, groups, delegation (Jay 1.5.0)

Implemented on branch `feat/companion-admin`, including Flutter UI. Not released.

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
| C2 | Identity signing key | Option B: the identity signing key (the primary's Ed25519 key, the bot "owner key") is copied to every verified linked device over the end-to-end encrypted own-device channel. A device that holds it issues and revokes delegations. |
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
| `PUT /groups/{id}/members`, `DELETE /groups/{id}/members/{id}`, `PUT .../members/{id}/role`, `PUT /groups/{id}/bot-talk`, `PUT /groups/{id}/topic` | raw caller device must hold the admin row | `AuthorizeIdentityAsync`: the caller's identity holds the admin row. The added member is stored as its identity; a member named by a companion id is found by its identity. |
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

Rows from before 1.5.0: `POST /groups` used to store ids as supplied, and a device could be linked as a
companion after it joined a group. Such a row still authorizes THAT device (and only it; its primary gains
nothing), still answers 409 `non_primary_members` on a move into a space, and can be removed by its id.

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
- Before the replacement key is sent (step c), the device list of EVERY member is fetched and verified
  again (`refreshDevicesOf`, app: `DeviceDirectory.refresh` in the inbox queue). A stored list may still
  name a device its owner revoked. A list that does not verify limits that member to its primary device
  (its other devices are served by it over the own-device relay); a list that cannot be fetched fails
  the step, and the rotation resumes from the outbox at the next refresh. Bots keep no lists and never
  rotate. NOT done: the server's plain relay does not check that the recipient device belongs to a
  member (it cannot tell a key message from any other 1:1 message); see Limits.
- Invites: the link secret lives only on the device that created the invite. An invite created on the
  web can be shared and re-wrapped only from the web; the phone lists it without a secret. Unchanged
  rule, now reachable from companions.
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
  for them. A group created on a companion reaches the identity's other devices with its first message,
  like a group created on the phone reaches the web today.

## C2 Identity signing key on every linked device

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
`SendReliableOwnDeviceMessageSilent` only (no push, never by fan-out; `HubSpaceControlSender` throws for
any other recipient identity). Capability token `idkey1`: published by 1.5.0 apps, and the key is sent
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
   key that was sent, written after the hub accepted the message. A device that left the list loses its
   marker. Markers are not in backups and are deleted by wipe and `resetForLinking`.
5. Never to the primary (it is the origin), never to a device outside the own identity.

### Receiver (`IdentityKeySync.handleMessage`)

The inbox hands the message to the durable control queue (no row, no unread, no notification, marker
`control:<id>`). It is stored only when ALL hold; otherwise it is acknowledged and dropped:

1. this device is a companion (a primary never takes a key);
2. the AUTHENTICATED sender identity is the own identity, and `identityId` in the body is too;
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
- Removing a device from the list does not take the key back. The honest device deletes its copy in the
  wipe; a hostile one that kept the bytes can still sign lists that every bot accepts, until each bot's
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

## Compatibility

| Combination | Behaviour |
|---|---|
| Old companion app (up to 1.4.x), new server | Still shows its notice and refuses locally. Nothing breaks. |
| Old primary app, new server | Works as before. It receives keys from a 1.5.0 companion that rotated (`space-key` from an own device was always accepted) and reads state blobs authored by a companion (the author is resolved through its own signed device list). |
| Old primary app, new companion app | Spaces and groups: full management on the companion. Delegation: the old primary never sends the identity key, so the companion shows the list read only until the phone is updated. |
| New app, old server | Management from a companion answers 403 `companion_cannot_manage_groups`; the app maps it to `SpaceError.companion` (mapping kept). The identity key needs the own-device relay; without it nothing is sent. |
| Old bot runtime | No change: bots verify the list with the pinned owner key, whichever device signed. |
| Mixed topics | A topic set from a companion carries `updatedBy` = identity, which is what receivers of every version compare. |

## Tests

- Server (Testcontainers): `GroupEndpointsTests` (companion of an admin manages, creates for its identity,
  legacy device row), `SpaceEndpointsTests.Companion_manages_everything_its_identity_may_and_nothing_more`,
  `SpaceRekeyTests.Companion_of_the_owner_rotates_the_space_key_and_signs_as_itself`, adjusted cases in
  `SpaceInvitesTests`, `SpaceMembersTests`, `SpaceChannelsTests`, `SpaceBlobsTests`,
  `GroupTopicsAndRolesTests`, `GroupBotTalkAndMuteEndpointsTests`.
- Server, review 2: `SpaceEndpointsTests.Companion_removed_while_its_request_waits_for_the_lock_no_longer_acts_for_the_identity`
  (settings under the space row lock, create under the identity lock; the request is seen waiting in
  `pg_stat_activity` before the removal commits).
- Core, review 2: `space_service_test.dart` (no begin without the current key, rotation after it
  arrived; replacement key against fresh lists), `identity_key_sync_test.dart` (forced markers).
- App, review 2: `bot_delegation_service_test.dart` (`staleBase`, status after a collision,
  `signingKeyChanged`).
- Protocol: `test/messaging/identity_key_test.dart`.
- Core: `test/devices/identity_key_sync_test.dart`, `test/spaces/space_service_test.dart`.
- App: `companion_link_sync_test.dart` (key handed at the link, tablet served by the web while the phone
  does nothing, removed and linked again), `space_flow_test.dart` (companion creates a space and manages
  a roster, names), `bot_delegation_service_test.dart` (companion issues and revokes),
  `group_info_controller_test.dart`, `bot_talk_test.dart`.

## Limits

- Business conversations stay primary-only for sending.
- An invite's secret is not synced between devices.
- No rotation of the identity signing key (see the security consequence).
- A companion linked to a primary that runs an older app cannot sign delegations.
- The replacement key of a rotation is sent to the device lists as the rotating device verified them
  just before; a device revoked between that refresh and the send can still be sent the key. Closing
  it needs a relay that knows the space (a hub method that checks the recipient's identity against the
  member list), which is a wire change and is not part of 1.5.0. The same window existed for a rotating
  primary before 1.5.0.
- Nothing here was run by hand on real devices; see `docs/acceptance/any-device-management.md`.
