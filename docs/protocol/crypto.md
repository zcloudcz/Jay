# Key agreement and ratchet

Source of truth: `src/client/calltype_protocol/lib/crypto/session_manager.dart`,
`signal_protocol.dart` (primitives) and `key_manager.dart` (long-term keys,
identity bundle). The primitive inventory with parameters and the known
limits are in `docs/security/crypto-baseline.md`; this file gives the exact
steps so they can be reimplemented, and does not repeat the inventory.

The design follows Signal's X3DH and Double Ratchet specifications with the
differences listed at the end. It is a custom implementation, not libsignal.

## Primitives

| Name here | Definition |
|---|---|
| `DH(priv, pub)` | X25519 (RFC 7748), 32-byte private key used as given (the scalar is clamped by X25519 itself), 32-byte output |
| `HKDF(ikm, salt, info, L)` | HKDF-SHA256 (RFC 5869), extract with `salt`, expand with `info` (UTF-8) to `L` bytes |
| `HMAC(key, data)` | HMAC-SHA256 |
| `AEAD(key, nonce, pt, aad)` | AES-256-GCM, 12-byte random nonce, 16-byte tag; wire form `nonce || ct || tag` |
| `Sign` / `Verify` | Ed25519 (RFC 8032), 32-byte seed as private key |

## Long-term keys of a device

- `IK`: X25519 identity key pair.
- `SPK`: X25519 signed pre-key pair, key id 1. Never rotated (known limit).
  It is also the responder's first ratchet key pair.
- `OPK_i`: one-time X25519 pre-keys, key ids 1..100. The server hands out
  one per key-bundle fetch.
- `SK_sig`: Ed25519 signing key. It signs the identity bundle, the device
  list and the device-link consent.

### Identity bundle

```
identityBundle = { "identityKey": b64(IK.pub), "signedPreKey": b64(SPK.pub),
                   "signingKey": b64(SK_sig.pub), "signature": b64(sig) }
sig = Sign(SK_sig, UTF-8("CallType-SignedIdentity-v1") || 0x00 || IK.pub || SPK.pub)
```

`verifyIdentityBundle` requires all four fields, lengths 32/32/32/64, and a
valid signature. An unsigned (legacy) bundle is rejected.

The server's key bundle for a device is the identity bundle plus an
optional `"oneTimePreKey": {"keyId": int, "publicKey": b64}`.

### Identity pinning

On first use the receiver pins `peer_identity:<deviceId> = identityKey|signingKey`
(both base64). Any later bundle or prologue for that device with a different
pair is rejected ("Contact identity changed"). If the local contact entry
already holds an identity key, it must equal `identityKey` too. There is no
safety-number check yet (trust on first use).

## X3DH

Constants: `F = 32 bytes of 0xFF`, `salt0 = 32 bytes of 0x00`,
`info = "CallType-X3DH-v1"`.

Initiator A, with B's verified key bundle:

```
EK  = fresh X25519 key pair
DH1 = DH(IK_A.priv, SPK_B.pub)
DH2 = DH(EK.priv,   IK_B.pub)
DH3 = DH(EK.priv,   SPK_B.pub)
DH4 = DH(EK.priv,   OPK_B.pub)          only if the bundle had a one-time pre-key
SK  = HKDF(F || DH1 || DH2 || DH3 [|| DH4], salt0, "CallType-X3DH-v1", 32)
```

Responder B, from a `pk` envelope (`ik` = IK_A.pub, `ek` = EK.pub, `pkid`):

```
DH1 = DH(SPK_B.priv, IK_A.pub)
DH2 = DH(IK_B.priv,  EK.pub)
DH3 = DH(SPK_B.priv, EK.pub)
DH4 = DH(OPK_B[pkid].priv, EK.pub)      only if pkid is present
SK  = same HKDF as above
```

If `pkid` is present but that pre-key is unknown or already marked consumed,
the message is refused (replay protection). The private one-time key is
erased only after the receiving transaction committed; until then a durable
marker `consumed_prekey:<id>` makes a retry refuse a second use while still
being able to finish the erase.

## Double Ratchet

```
KDF_RK(rk, dh) = HKDF(dh, rk, "CallType-DR-Root-v1", 64)  ->  (rk' = bytes 0..31, ck = bytes 32..63)
KDF_CK(ck)     = (mk = HMAC(ck, 0x01), ck' = HMAC(ck, 0x02))
```

### State

`rk` root key, `DHs` own ratchet key pair, `DHr` peer ratchet public key,
`CKs`/`CKr` sending/receiving chain keys, `Ns`/`Nr` message numbers, `PN`
length of the previous sending chain, `skipped` map
`"<ratchet pub b64>|<n>" -> message key`, `pending` X3DH prologue.

### Initialisation

Initiator, right after X3DH:

```
DHs        = fresh X25519 key pair
DHr        = SPK_B.pub
(rk, CKs)  = KDF_RK(SK, DH(DHs.priv, SPK_B.pub))
CKr = none, Ns = Nr = PN = 0
pending    = { identityBundle, ik: IK_A.pub, ek: EK.pub, pkid }
```

Responder, after X3DH: `rk = SK`, `DHs = SPK_B`, `DHr = none`, no chains,
`Ns = Nr = PN = 0`, `pending = none`.

### Encrypt

```
(mk, CKs) = KDF_CK(CKs)
header    = (rk: DHs.pub, pn: PN, n: Ns);  Ns += 1
c         = AEAD(mk, random nonce, UTF-8(payload), AAD(header, sid, pending))
t         = "pk" if pending else "m"
```

AAD is defined in envelope.md.

### Decrypt (header `rk`, `pn`, `n`)

1. If `skipped` holds `"<rk>|<n>"`: remove it, decrypt with that key, save
   the state (without the used key), done. This path does not clear
   `pending`.
2. If `rk != DHr`: skip message keys of the current receiving chain up to
   `pn` (step "Skip"), then do a DH ratchet step:
   ```
   PN = Ns; Ns = 0; Nr = 0; DHr = rk
   (rk, CKr) = KDF_RK(rk, DH(DHs.priv, DHr))
   DHs       = fresh X25519 key pair
   (rk, CKs) = KDF_RK(rk, DH(DHs.priv, DHr))
   ```
3. Skip message keys of the receiving chain up to `n`.
4. `(mk, CKr) = KDF_CK(CKr)`, `Nr += 1`, decrypt with `mk`.
5. Only if decryption succeeded: clear `pending`, persist the new state.

Skip(until): if there is no receiving chain yet, do nothing. If
`until - Nr > 256` (`MAX_SKIP`), refuse the message. Otherwise for each
`Nr < until` store `skipped["<DHr>|<Nr>"] = mk` and advance `CKr`. At most
512 skipped keys are kept per session; the oldest are evicted first, so a
very old out-of-order message can become unreadable.

A failed decryption (tampered header or ciphertext, wrong key) leaves the
stored state untouched, so a valid retry still works.

## Spaces: keys, commitments, blobs, invites

Source of truth: `src/client/calltype_protocol/lib/crypto/space_crypto.dart`
(keys, commitments, blob AEAD, invite grant),
`lib/messaging/space_state.dart` and `lib/messaging/canvas.dart` (blob
contents), `lib/messaging/space_key.dart` (key messages, payloads.md) and
`lib/messaging/space_invite.dart` (link codec). Design and server contract:
`docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md` section 5
and `arch-canvas-search-ask.md` section 1.1. Vectors: `space_v1.json`
(vectors.md).

`uuid_bytes(id)` = the 16 bytes of a canonical (lower-case, dashed) UUID, as
in devices.md; any other spelling is refused. `u32be` = 4-byte big-endian
unsigned. `||` = concatenation; strings are UTF-8; `0x00` is one zero byte.

### Keys and commitments

```
spaceKey(e)       = 32 random bytes per space and space epoch e
channelKey open   = HKDF(spaceKey(e), salt = empty,
                         info = "CallType-SpaceChannel-v1" 0x00 uuid_bytes(groupId), 32)
channelKey priv   = 32 random bytes per private channel and channel epoch
blobKey           = HKDF(scopeKey, salt = empty, info = "CallType-SpaceBlob-v1" 0x00 kind, 32)
                    kind = "state" | "canvas"
commitment        = HMAC(scopeKey, "CallType-SpaceKeyCommit-v1" 0x00
                         uuid_bytes(spaceId) uuid_bytes(scopeId) u32be(epoch))
keySig            = Sign(SK_sig of the generating device, "CallType-SpaceKeySig-v1" 0x00
                         uuid_bytes(spaceId) uuid_bytes(scopeId) u32be(epoch) commitment)
```

`scopeKey` is the space key for the space scope (`scopeId = spaceId`) and
the channel key for a channel scope (`scopeId = groupId`). An empty HKDF
salt equals 32 zero bytes (RFC 5869). Key kinds bound into every blob:
`s` (space key, space scope only), `o` (open channel, derived; its epoch is
the space epoch), `p` (private channel key; its own epoch).

A key is usable only after `verifySpaceKey`: the recomputed commitment equals
the server-listed one (constant-time compare), `keySig` verifies with the
signer's signing key (resolved and pinned by the client, never taken from
the server unverified), and the signer's recorded role may sign that scope
(space: `owner`, `admin`; private channel: `owner`, `admin`, `manager`).
Open channel keys have no commitment of their own.

### Blob (`state`, `canvas`)

```
aad        = UTF-8(compact JSON ["sb2", spaceId, scopeId, kind, keyKind, keyEpoch, version])
plaintext  = UTF-8(JSON {"v":1,"author":"<device id>","sig":"<base64 64 bytes>",
                         "content":{...},"pad":"000..."})
sig        = Sign(author SK_sig, "CallType-SpaceBlobSig-v1" 0x00 || aad || SHA-256(canonical(content)))
ciphertext = nonce(12) || AES-256-GCM(blobKey, nonce, plaintext, aad) || tag(16)
```

- `version` = the server's `baseVersion + 1`, so the AAD binds slot, kind,
  key kind, epoch and version. Ids are canonical UUIDs; epoch and version
  are integers >= 1.
- `canonical(content)` = the compact JSON of `content` as the Dart encoder
  writes it: keys in insertion order, non-ASCII characters as UTF-8 (never
  `\u` escapes), `"`, `\` and control characters escaped. The receiver
  re-encodes the PARSED content and verifies over that, so the sender must
  write content that survives a parse and re-encode unchanged.
- `pad` is a string of ASCII `0` that makes the plaintext a multiple of
  1024 bytes (the shortest such pad). A receiver refuses any other length or
  pad character.
- Limits (bytes of ciphertext): `state` 64 KiB, `canvas` 256 KiB. Content
  limits: space state 32 KiB, channel state 8 KiB, canvas content 240 KiB of
  canonical JSON with at most 192 KiB of `text` (payloads.md has the content
  shapes).

Receiver order (any failure keeps the stored state, error `SpaceBlobError`):
1. slot valid; `version` > stored version (lower = `rollback`, equal =
   `unchanged`); size within the limit;
2. AEAD opens with the key of `keyKind` and `keyEpoch` (`decrypt`);
3. plaintext a multiple of 1024 and `pad` only zeros (`badPadding`),
   envelope v1 with a canonical `author` and a 64-byte `sig`
   (`badEnvelope`); `author` equals the server's `updatedBy`
   (`wrongAuthor`); the server's `authorRole` may write the kind
   (`roleNotAllowed`: space `state` owner/admin; channel `state`
   owner/admin/manager; `canvas` owner/admin, `member`/`manager` when the
   space allows members, `bot` when it allows bots); the signature verifies
   with the author's resolved signing key (`unknownAuthor`, `badSignature`);
4. content validates for the slot (`invalidContent`).

### Invite grant

```
link       = https://app.jaychat.app/join/<inviteId>#<secret>   (QR: calltype://space/<inviteId>#<secret>)
secret     = base64url(32 bytes), no padding (43 characters), only in the URL fragment;
             random for a version 4 inviteId, for a version 8 inviteId
             HKDF(identity signing seed, salt = empty,
                  info = "CallType-SpaceInviteSecret-v1" 0x00 inviteId(16 bytes), 32)
             (test vector in space_messages_test.dart)
authToken  = HKDF(secret, salt = empty, info = "CallType-SpaceInvite-v1" 0x00 "auth", 32)
wrapKey    = HKDF(secret, salt = empty, info = "CallType-SpaceInvite-v1" 0x00 "wrap", 32)
authTokenHash = SHA-256("CallType-SpaceInvite-v1" 0x00 authToken)      (stored by the server)
grant      = UTF-8(JSON {"v":1,"key":"<base64 spaceKey>","inviter":"<identity id>",
                         "inviterSigKey":"<base64 32 bytes>","pad":"000..."}), exactly 256 bytes
wrappedKey = nonce(12) || AES-256-GCM(wrapKey, nonce, grant, aad = UTF-8(spaceId "|" keyEpoch)) || tag(16)
```

`wrappedKey` is always 284 bytes. The link parser accepts the web form (also
on the legacy host `jay.zcloud.cz`) and the app form, lower-cases the invite
id, and refuses a fragment that is not exactly the unpadded encoding of 32
bytes (so one secret has one spelling).

## Bot delegation

Source of truth: `src/client/calltype_protocol/lib/crypto/bot_delegation.dart`;
the control messages that carry it are in payloads.md. Design:
`docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md` section 3.
Vectors: `bot_delegation_v1.json` (vectors.md).

```
payload   = UTF-8 compact JSON, keys in this order:
            {"v":1,"botId","ownerId","version","issuedAt",
             "policy":{"groupMembers","publicDm"},
             "grants":[{"grantee":{"kind","id"},"scopes":[...],"models"?,"in"?,
                        "direct"?,"expiresAt"?,"label"?}]}
signature = Ed25519(root owner SK_sig, "CallType-BotDelegation-v1" 0x00 || payload)
wire      = {"payload": base64(payload), "signature": base64(signature)}
keyFp     = lower-case hex of the first 16 bytes of SHA-256(owner Ed25519 public key),
            in 8 groups of 4 separated by one space
```

Canonical form: optional keys are omitted when absent (`direct` only as
`true`), `scopes` are written in the order `chat`, `steer`, `model`,
`actions`, `approve`, `agent`, `secrets`, ids are lower-case UUIDs, the
payload is at most 16 KiB. The verifier re-encodes the parsed list and
compares bytes, so one list has exactly one encoding.

Verification order (`verifyBotDelegation`, reason in brackets): payload
base64 and size (`not_canonical`); signature with the PINNED owner key
(`bad_signature`); a v1 object with `botId`, `ownerId`, `version` >= 1,
`issuedAt`, `policy` and `grants` (`not_canonical`); `botId`, `ownerId`
(`wrong_bot`, `wrong_owner`); `version` against the floor and the stored
list: lower, or equal with other bytes (`stale_version`; equal bytes are an
idempotent replay); `issuedAt` at most 10 minutes ahead (`clock_skew`);
grant shape (`invalid_grant`/`malformed`: kind, ids, 1..7 distinct scopes
without `delegate`, 1..20 models, 1..20 `in` group ids, `direct` only for
kind `space`, label 1..40 characters, expiry); the canonical re-encoding
(`not_canonical`); limits (`invalid_grant`/`limit`: 100 grants, 49 distinct
identity grantees besides the root owner, 20 spaces, 20 groups, 40 group
ids together with every `in` id); with an unverified root, no privileged
scope (`actions`, `approve`, `agent`, `secrets`) for anybody but the root
owner (`invalid_grant`/`root_unverified`). Membership details
(`not_a_member`, `bad_in`) are decided by the bot runtime afterwards.

## Private push

Source of truth: `src/client/calltype_protocol/lib/crypto/push_seal.dart`
(mirrored in C# by the gateway and the API server; decrypt only in Swift and
Kotlin). Design: `docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md`
section 3. Vectors: `push_seal_v1.json` (vectors.md). Binary values on the
wire are base64url WITHOUT padding (decoders accept padding).

```
keyId     = first 8 bytes of SHA-256(gwPub)          (text form: 16 lower-case hex characters)
eph       = fresh X25519 key pair per sealing
shared    = X25519(eph.private, gwPub)               (all zeros = refused)
key       = HKDF-SHA256(ikm = shared, salt = eph.public || gwPub, info = "CallType-PushSeal-v1", 32)
plaintext = UTF-8 JSON {"v":1,"p":"fcm"|"apns"|"apns-voip"|"webpush","t":"<token>",
                        "env":"prod"|"sandbox","app":"<bundle id, package or web host>","pad":"000..."}
            exactly 512 bytes (fcm, apns, apns-voip) or 2560 bytes (webpush); pad = ASCII "0"
sealed    = keyId(8) || eph.public(32) || nonce(12) || AES-256-GCM(key, nonce, plaintext) || tag(16)

d         = nonce(12) || AES-256-GCM(pushKey, nonce, UTF-8 JSON {"type","conversationId","callId"?,"v":1},
                                     aad = "CallType-PushData-v1") || tag(16)        (at most 1024 characters)
collapse  = lower-case hex of the first 16 bytes of HMAC-SHA256(pushKey, "collapse|" || conversationId)
```

`gwPub` must be one of the keys pinned in the app build, never a key the
server offers. The opener selects the private key by `keyId` (current or
previous), and refuses a size other than the platform's padded size, a pad
that is not only `0`, an unknown `p` or `env`, and an empty token or app.
`pushKey` is 32 random bytes per device. `collapse` is stable per device and
conversation and different on every device.

## Persistence and atomicity

The protocol keeps exactly three kinds of state (`lib/store/protocol_store.dart`):
sessions (active under `<peer>`, all under `<peer>:<sid>`), identity pins,
and consumed one-time pre-key markers. Long-term private keys live in a
separate secret store. A receiver must commit "ratchet advanced" and "message
recorded as seen" in ONE transaction, or a crash in between either loses
the message (key spent, nothing stored) or processes it twice.

## Differences from Signal

- Header encryption is not used: `rk`, `pn`, `n` are plaintext, protected
  as AAD only.
- The KDF info strings are CallType-specific (`CallType-X3DH-v1`,
  `CallType-DR-Root-v1`); KDF_CK uses the constants 0x01 and 0x02 as in the
  Signal spec.
- Envelope v2 adds the session id `sid` and puts the whole X3DH prologue,
  including the signed identity bundle, into the AAD.
- The signed pre-key is not rotated; there is no PQ (PQXDH) step.
- Groups have no Sender Keys: every group message is encrypted pairwise
  per member device (devices.md).
