# Test vectors

Deterministic vectors generated from the Dart implementation, committed in
`src/client/calltype_protocol/test/vectors/`:

| File | Covers |
|---|---|
| `session_v2.json` | X3DH with a one-time pre-key, two pre-key messages, replies, out-of-order delivery over skipped keys, two DH ratchet steps, two rejected header tamperings |
| `device_list_v1.json` | Device-link consents, the canonical list payload and the primary's signature |
| `space_v1.json` | Space key derivation, key commitments and signatures, three sealed blobs (space state, open channel state, private channel canvas), invite link, auth token and wrapped grant, key messages |
| `bot_delegation_v1.json` | The owner key and fingerprint, a signed list with both grantee kinds, its payload hash, three signed lists that must be rejected with their reason, and the three delegation control message bodies |
| `push_seal_v1.json` | The gateway key and key id, three sealed tokens (fcm, apns-voip, webpush) with their ephemeral keys, shared secrets and nonces, push data `d` for a message and a call, collapse values for two devices and two conversations |

Generator: `dart run tool/generate_vectors.dart [out dir]` in
`calltype_protocol`. Replays: `test/vectors/*_test.dart` (memory store) and
`calltype_core/test/vectors/session_vectors_test.dart` (drift store). The
tests also regenerate all files and require them byte for byte, so a change
of the wire format or the key schedule cannot slip in unnoticed.

All binary values are standard base64 with padding.

## session_v2.json

- `devices.alice`, `devices.bob`: fixed long-term keys. `identityKey` and
  `signedPreKey` are X25519 pairs (`privateKey` = 32-byte seed),
  `signingKey.seed` is the Ed25519 seed, `oneTimePreKeys` Bob's one-time
  pre-keys (`keyId` 1 and 2). Alice has none.
- `bobBundle`: the key bundle the server would serve for Bob (identity
  bundle + one-time pre-key 1). Its `signature` is deterministic (Ed25519).
- `x3dh`: values computed directly from the primitives, independently of the
  session code: `ephemeralPublicKey`, `dh1`..`dh4`, `sk`, `firstRatchetDh`,
  `rootKey` and `sendingChainKey` after the initiator's first KDF_RK, and
  `sid`. The generator fails if the session code disagrees with them.
- `steps`: the conversation, in order. Every step has `op`, `by` and
  `draws`.
  - `draws`: the random bytes the implementation consumed during the step,
    in consumption order. 32-byte draws are X25519 private keys (in `initiate`:
    first EK, then the first ratchet key; in a decrypt that performs a DH
    ratchet step: the new ratchet key), 12-byte draws are AES-GCM nonces (one
    per `encrypt`). An implementation under test must take exactly these
    values instead of its random source.
  - `initiate` (Alice): `stateAfter` summarises Alice's session.
  - `encrypt`: `label` (e.g. `A0`, `B2`), `plaintext`, `envelope` = the
    exact envelope JSON string (byte-for-byte target), `stateAfter`.
  - `decrypt`: decrypts the envelope of the encrypt step with the same
    `label`; `plaintext` is the expected result.
  - `decrypt-rejects`: `envelope` is the labelled envelope with `tamper`
    (`pn` or `n`) incremented by one; decryption must fail and must not
    change the stored state (the following genuine `decrypt` still works).
    These steps may still consume a draw: the receiver performs the DH
    ratchet step in memory before the AEAD check fails.
  - `stateAfter`: `sid`, `rk`, `dhsPub`, `dhr`, `cks`, `ckr`, `ns`, `nr`,
    `pn`, `skippedKeys` (count) and `pending` (prologue still sent) of the
    acting device's active session for the peer. The field names follow the
    Dart state; their meaning is in crypto.md ("State").

How to replay in another implementation:

1. Load both devices' fixed keys. For Bob, also the one-time pre-keys.
2. Walk `steps`. Before each step, queue its `draws` as the only random
   source.
3. `initiate`: run X3DH as Alice with `bobBundle`; compare with `x3dh` and
   `stateAfter`.
4. `encrypt`: encrypt `plaintext`; your envelope must equal `envelope` as a
   string (key order, compact JSON). If you cannot control key order,
   compare parsed JSON and the AAD bytes instead (envelope.md).
5. `decrypt` / `decrypt-rejects`: feed the recorded envelope; compare the
   plaintext or the rejection, then `stateAfter`.
6. Check that every step consumed exactly its draws.

## device_list_v1.json

- `primary`: device id, Ed25519 `signingSeed` and public `signingKey`.
- `companions[]`: device id, Ed25519 `signingSeed`, X25519
  `identityPrivateKey`, and `entry` = the list entry (`deviceId`,
  `identityKey`, `signingKey`, `consentSig`).
- `payloadText`: the canonical payload JSON as text; `signed.payload` is its
  base64, `signed.signature` the primary's signature (devices.md).

An implementation must reproduce `consentSig`, `payloadText` and
`signature` exactly (Ed25519 is deterministic), accept the list with
`expectedPrimaryDeviceId = primary.deviceId`, and reject it with
`minVersion` 4 or with any payload byte flipped.

## space_v1.json

Layout: crypto.md, section "Spaces". Fixed values come from labelled
SHA-256 seeds; AES-GCM nonces are fixed here ONLY for the vectors
(production draws a random nonce per seal).

- `ids`: space, one open and one private channel, the owner (author and
  signer) and the invite id.
- `owner`: Ed25519 `signingSeed` and public `signingKey`.
- `keys.space` / `keys.privateChannel`: `epoch`, `key`, `commitment`,
  `signature`, `signerRole`; `keys.openChannel.derivedKey` = the open
  channel key derived from the space key.
- `blobs.*`: `aad` fields and `aadText` (the exact AAD bytes as text),
  `authorRole`, `blobKey`, `canonicalContent` (signed content, with
  non-ASCII text and escapes), `nonce`, `ciphertext`.
- `invite`: `secret`, `link`, `appLink`, `authToken`, `authTokenHash`,
  `wrapKey`, `keyEpoch`, `nonce`, `wrappedKey`.
- `messages`: the `space-key` and `space-key-request` bodies.

An implementation must reproduce the derived keys, commitments, signatures,
`aadText`, ciphertexts and `wrappedKey` exactly, verify both keys with
`signerRole`, open every blob with its own key only, and unwrap the grant
with the link's secret. `test/vectors/space_vectors_test.dart` also checks
the derivations against an independent HKDF written from RFC 5869.

## bot_delegation_v1.json

Layout: crypto.md, section "Bot delegation". The owner key comes from a
labelled SHA-256 seed; Ed25519 is deterministic, so every signature is
reproduced exactly.

- `ids`, `nowMs` (the time every list is verified at).
- `owner`: `signingSeed`, `signingKey`, `keyFp`.
- `list`: `payloadText` (canonical JSON with non-ASCII text), `payload`,
  `signature`, `payloadHash`.
- `rejections[]`: `name`, `list`, `rootVerified`, expected `reason` and
  `detail` (non-canonical whitespace, 50 identity grantees, `agent` for a
  third party while the root is unverified).
- `messages`: the `bot-delegation`, `bot-delegation-request` and
  `bot-delegation-state` bodies.

An implementation must reproduce `payloadText` from the list fields and the
signature byte for byte, verify the list with `expectedBotId`,
`expectedOwnerId`, `minVersion` 1 and `nowMs`, and reject each rejection with
its reason and detail.

## push_seal_v1.json

Layout: crypto.md, section "Private push". All binary values are base64url
without padding. Ephemeral seeds and nonces are fixed ONLY for the vectors.

- `gateway`: `privateSeed` (X25519), `publicKey`, `keyId`.
- `sealed.{fcm,apnsVoip,webpush}`: the token fields, `ephemeralSeed`,
  `ephemeralPublic`, `sharedSecret`, `nonce`, `sealed`.
- `pushData`: `pushKey`, `aad`, and per case `plaintext`, `nonce`, `d`.
- `collapse`: two push keys, two conversation ids, the four values.

The gateway must open every `sealed` value with `privateSeed`; the API
server must reproduce `d` from `plaintext` with the fixed nonce and every
collapse value; the device decryptors must open every `d`.
`test/vectors/push_seal_vectors_test.dart` checks the seal key against an
independent HKDF written from RFC 5869.
