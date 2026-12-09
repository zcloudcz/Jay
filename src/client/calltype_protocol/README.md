# calltype_protocol

The Jay (CallType) end-to-end protocol as a small, pure Dart package:

- `lib/crypto/`: X3DH + Double Ratchet sessions (`SessionManager`), the
  primitives (`SignalProtocol`: X25519, Ed25519, HKDF-SHA256,
  AES-256-GCM, HMAC-SHA256), long-term keys (`KeyManager`), signed device
  lists, pairwise group fan-out (`GroupCipher`), backup encryption and
  space crypto (`space_crypto.dart`: space and channel keys, key
  commitments, sealed `state`/`canvas` blobs, invite grants), signed bot
  delegation lists (`bot_delegation.dart`) and private push
  (`push_seal.dart`: sealed provider tokens, push data, collapse values).
- `lib/store/`: the only state the protocol keeps, as interfaces
  (`ProtocolStore` = sessions + identity pins + one-time pre-key markers,
  `SecretStore` for key material) plus `MemoryProtocolStore`.
- `lib/messaging/`: payload codecs carried inside encrypted messages
  (agent payload, reactions, pins, polls, bot forms, contact sync, history
  transfer, read state v1/v2, space state, canvas content, space key
  messages, invite links, threads, run options, run state, `ask:`, bot
  delegation messages).
- `lib/testing/`: test support only (the deterministic vector scenario),
  so `calltype_core` can replay the same vectors over its drift store.

Language-independent specification of the wire format and the key
schedule: [`docs/protocol/`](../../../docs/protocol/README.md).

It has no network, no database and no Flutter. Dependencies are `crypto`
and `cryptography` only; `test/dependency_rule_test.dart` fails on any
`dio`, `drift`, `signalr`, `flutter`, `sqlite3` or `calltype_core`
dependency or import (and CI runs it).

The client (`calltype_core`: REST, SignalR, auth, devices, drift schema)
builds on this package and implements `ProtocolStore` over its existing
tables (`DriftProtocolStore`). For now `calltype_core` re-exports these
libraries under its old `crypto/` and `messaging/` paths, so bots and the
app did not have to change their imports.

## Test

```bash
dart pub get
dart analyze
dart test
```

`test/vectors/session_v2.json`, `test/vectors/device_list_v1.json`,
`test/vectors/space_v1.json`, `test/vectors/bot_delegation_v1.json` and
`test/vectors/push_seal_v1.json` hold
deterministic test vectors (fixed keys, recorded random draws, exact
envelopes and signatures; format in `docs/protocol/vectors.md`). Regenerate
them only on purpose with `dart run tool/generate_vectors.dart`; a test
fails when the code no longer reproduces the committed files byte for
byte.
