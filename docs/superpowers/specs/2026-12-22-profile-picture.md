# Profile pictures, 1.10.0

Status: server relay and standalone protocol primitives implemented and tested.
NOT ENABLED in the app: encrypted local store, publication/reconciliation,
audience distribution, inbox handling, backup/history and avatar UI remain.
Do not advertise profile1 until those handlers and lifecycle tests exist.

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

## Protocol primitives, not yet published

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
objects. Type names profile and profile-sync, capability profile1 are reserved,
not published. Authenticated route identity must be authoritative when wired.

## Required remaining acceptance

Checked own/identity silent relays only, capability gating, no bubbles/unread,
wrapped local storage (the DB is NOT SQLCipher), proactive late-companion sync,
current human contact/group/space audience, block/removal rotation, durable
publication and restore reconciliation, image validation and Codex UI.
System ringing/push remains generic. Cached copies cannot be recalled.

Implemented tests: ProfileAvatarTests (real PostgreSQL), protocol
profile_test.dart. They do NOT establish any of the remaining client flows.
