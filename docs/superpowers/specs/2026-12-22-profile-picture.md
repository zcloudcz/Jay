# Profile pictures, 1.10.0

Status: server relay, protocol primitives and non-widget client runtime are
implemented. The common foreground/headless inbox now handles profile controls,
and the app advertises profile1. Targeted client tests pass, including real
pairwise-session late-companion delivery. The identity editor and live avatar widgets are implemented.
Full device and transport acceptance remains. Same-identity
backup/history and provenance-based adoption onto a fresh primary identity are
implemented and targeted-tested. Adoption never replaces an existing server
photo or removal tombstone.

## Decisions and exact implemented contract

- Persistent PostgreSQL ciphertext, one object per primary identity, not /media
  (72-hour TTL). Any current device may edit. This follows Fable rather than
  Codex's primary-only policy because companions have equal identity rights.
- PUT /profile/avatar?id=UUID&version=positive-safe-int, authenticated, raw
  ciphertext 30..131072 bytes. Non-bot caller resolves to its current primary
  under the shared list lock. The identity row lock serializes writers.
  Success 200 {id,version}; an identical id/version/body retry succeeds without
  quota. A different object requires a higher version and a new random id.
- GET /profile/avatar returns {id,version,size,updatedAt}, with id and updatedAt
  nullable and version 0 when never set. Removed rows retain version with null
  id and zero size. This replaces the analyses' ambiguous absent-photo 404:
  a companion needs the deletion revision to avoid resurrecting a backup.
- DELETE /profile/avatar?version=positive-safe-int removes bytes, advances the
  revision, retains a tombstone; 204. Repeating the same removal is idempotent.
  Stale writes/removals: 409 {code:stale_version,current}. Versions fit a JS-safe
  integer (1..9007199254740991), rather than all int64, for identical web behavior.
- PUT additionally answers 400 invalid_avatar, 413 avatar_too_large,
  409 avatar_exists for a currently used id, 429 avatar_rate_limited.
  Bots cannot write (403 not_allowed). Deleted credentials cannot write (401).
- GET /avatars/{id}, authenticated, returns application/octet-stream and
  Cache-Control: no-store; removed/replaced/unknown id returns 404
  avatar_not_found. Read policy media; own metadata/writes use policy api.
- Profile:MaxAvatarBytes default 131072 (hard maximum 131072).
  Profile:MaxAvatarChangesPerDay default 20 successful uploads per anchored
  24-hour window, stored in the same row. Deletion never spends/reset quota.
  This is Fable's ChangeWindowStart/ChangeCount design, NOT a rolling log.
- FK to the primary device cascades on identity deletion. Removing a companion
  does not remove its primary's photo. Privacy exports add profileAvatars
  metadata, not content/key. Migration AddProfileAvatars needs a DB backup
  before any future deployment; none was requested or deployed by this package.
- Server association, size, update timing and fetch relationships are metadata.
  The server cannot prove encryption or validate JPEG: clients must encrypt,
  bound dimensions, strip metadata and authenticate before displaying.

## Protocol primitives and client controls

ProfileCipher uses an independent random 32-byte profile key and standard
AES-256-GCM: 0x01 || 12-byte random nonce || ciphertext || 16-byte tag.
AAD is UTF-8 jay-profile-avatar-v1|ownerUUID|avatarUUID, both canonical lowercase.
Plaintext bound 96 KiB. Binding to an immutable random object id avoids
key/version ambiguity. Direct standard AES-GCM was selected instead of the
analysis's extra HKDF derivation; these are independent profile keys, not
ratchet or signing keys. No existing cryptographic wire format was changed.

ProfileGrant body (string JSON) is {v:1,version,key,avatar:{id,size,sha256}}.
key and sha256 are padded base64 of exactly 32 bytes. sha256 identifies the
ENCRYPTED object (Codex decision). Removal is {v:1,version,avatar:null}, no key.
Decoder rejects invalid/oversized input with null; encoder rejects invalid
objects. Type profile carries this grant directly; profile-sync carries
{v:1,records:[{owner,grant,ciphertext?}]} between verified own devices only.
Distribution sends one record per sync control to bound its envelope size.
Profile and profile-sync are capability-gated by profile1. A direct profile is
attributed to the authenticated route identity, never an owner supplied by its
body. A sync snapshot is accepted only from an authenticated own identity.

## Implemented non-widget client runtime

- ProfileStore seals every profile: backup_state value using an independent
  32-byte platform-keychain key ct_profile_store_key and standard AES-GCM.
  Local framing is 1 || nonce[12] || ciphertext || tag[16], with AAD
  jay-profile-store-v1|recordName. Raw keys/photos never enter plaintext SQLite.
  No table, schema version or dependency was added.
- ProfileService exposes setPhoto, removePhoto, own, photo, hasPending,
  retryPending and discardPending. It persists an immutable encrypted candidate
  before PUT/DELETE, recovers a lost reply using GET own metadata, keeps removal
  revisions, and refuses to rebase stale companion edits. Fully offline edits
  stage from the last local revision, then use CAS after reconnect.
- Input preparation runs off-isolate: at most 16 MiB encoded, 8192 per side,
  24 million pixels, one frame. It bakes orientation, center-crops, resizes to
  512x512, removes metadata via a fresh RGB image and emits JPEG <=96 KiB.
  The editor offers an upright, draggable square preview with zoom before Save.
- Downloads are cancelled at Dio ingress if the declared or received body is
  too large, then checked against the grant's ciphertext digest and AAD before
  a bounded JPEG decode. Only a 64-entry / 4 MiB memory LRU holds plaintext.
  Own fetched ciphertext can enrich the durable same-revision record; peer
  records remain descriptors and fetch their images independently.
- Audience is the union of human contacts and freshly fetched group/space
  memberships, excluding current server blocks, cached local blocks, bots and
  business auditors. Non-consuming device profile endpoints confirm human
  recipients. Network failures do not fall back to stale membership caches.
- Every target must advertise profile1. HubProfileControlSender serializes
  ratchet work with the inbox and only uses the identity-bound silent relay,
  or the named own-identity silent relay with namedOnly=true. Neither primary
  nor companion has a plain-relay fallback on an older server.
- Effective audience loss rotates key and immutable object id when the source
  image is available. Overlapping group/space membership retains eligibility.
  Quota/offline failures leave durable work pending, not a pretend revocation.
  Already cached copies cannot be recalled; a pending rotation does not revoke
  the old server object until the replacement succeeds.
- Profile controls commit their encrypted state with ratchet and control marker,
  without chat/contact/message rows, unread changes or push. Blocks, malformed
  grants, group delivery and peer-originated own-sync snapshots are dropped.
- Missing delivery receipts are served proactively to current verified own
  devices, including known peer descriptors and durable own ciphertext.
  Startup/reconnect, link/list/roster changes and committed local changes trigger
  passes. Missing own capabilities and failures retry every 30 seconds while
  connected. No peer or companion request is required for the initial handoff.
- Additive profiles backup/history section contains committed own and peer
  records, never pending candidates, audience baselines, or served receipts.
  Imports validate rows, preserve newer revisions and tolerate absent sections.
  Reset-for-linking and verified-revocation wipes clear all profile rows;
  account deletion quiesces runtime work before wiping and clearing keychain.

## Review 3 recovery rules

- GET /groups is an authenticated, api-rate-limited discovery endpoint returning
  a JSON array of standalone group UUIDs for the caller's current identity.
  Companions see their primary's memberships; strangers see only their own.
  Space channels remain discoverable through GET /spaces. No names or other
  members are returned; response Cache-Control is no-store. No schema change.
- Profile audience passes query discovery before live membership rosters, so
  cold starts, initial group creation and missed hub events do not require a
  local conversation. GroupChanged.groupId is persisted as a discovery hint
  before triggering distribution. Identity wipe drains queued hint writes and
  removes profile-group: as well as profile: rows in one delete statement.
- Successful relay receipts contain sentAt and suppress an unchanged grant for
  seven days, not forever. The next eligible distribution pass retries expired,
  legacy or future-dated receipts after refreshing the live audience and device
  capabilities. This covers silently blocked/expired queued deliveries without
  granting access to a departed peer. It is not a recipient acknowledgement or
  an exact seven-day background-delivery guarantee; normal foreground/startup,
  reconnect, roster and profile events drive passes.
- Concurrent photo fetches replace an existing LRU entry's byte contribution
  before accounting and eviction, keeping both entry and byte bounds exact.

## Required remaining acceptance

The cloud archive adds optional ownIdentity provenance, resolved from local
credentials and the companion marker, not inferred from record order. Only an
explicit cloud restore can stage adoption of that archive's authenticated own
ciphertext onto a different, unused identity. Original ciphertext stays wrapped
while offline. Retry first checks metadata: any existing server revision (photo
or removal), local own state or explicit pending edit wins. Otherwise publication
uses a fresh key, random object id and new identity binding. A peer/own snapshot
or history import cannot schedule adoption. Archives without provenance remain
readable but do not guess an own record. Pending adoption is never exported.

Full app composition/device acceptance and real backup-account/history-
transfer transport acceptance remain. System ringing/push remains generic.

Implemented tests: ProfileAvatarTests (real PostgreSQL), protocol
profile_test.dart, and the added app profile_*_test.dart files, including
profile_restore_test.dart for cross-identity provenance/adoption. The app
checks cover publication/offline/restart/CAS, wrapped storage, bounded input and
cache, streamed HTTP cancellation, actual E2E inbox/relay handling, live audience
HTTP rosters, proactive late-companion ciphertext/peer descriptors, additive
backup/history helpers, retry scheduling and linking wipe. No full suites,
native builds, deployment or device acceptance were run in this package.
