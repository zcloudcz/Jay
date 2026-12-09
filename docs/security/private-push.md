# Private push: threat scope and key storage

Contract: `docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md` (epic H). Crypto definitions:
`docs/security/crypto-baseline.md`, section "Soukromé push notifikace". Acceptance status per row:
`docs/acceptance/private-push.md`. User-facing version of the table below: `/legal/privacy-en.html#private-push`
and `/legal/privacy-cs.html#private-push` (AC-H10).

## Threat scope (spec section 2.1)

This is compartmentalization, not unconditional unlinkability. The table is the ceiling of what any user-facing
text may claim.

| Observer | Protected | Not protected |
|---|---|---|
| A leak of, or a legal request for, the API database or API logs | No provider token can be read: it is sealed to a gateway key the API server never has. | |
| A leak of, or a request for, the gateway's logs or memory | No identity, device id or conversation id is there. | The same sealed blob (and the same token inside) arrives at every dispatch for a device, so the gateway can count and time the pushes of ONE token and see how many different collapse values (conversations) it has. It sees locale and kind. |
| Apple, Google, a Web Push service | No conversation id, no peer identity. | Token, time, kind, locale class of the text, one opaque collapse value per conversation and device. |
| Somebody who holds BOTH the API side and the gateway side (collusion, one operator, both log sets) | Nothing: joining the two by time or by the sealed blob restores today's knowledge. With one operator for both (ZCLOUD in v1, owner question Q7) the gain is separate databases, credentials and logs, not a cryptographic wall. | Stated plainly. |
| An ACTIVE malicious API server | It cannot make a client seal to its own key: the gateway keys are pinned in the app build (AC-H11). | It can answer "no gateway" and so keep a client on the legacy registration for as long as the legacy path exists. Raising the minimum app version and removing the legacy path closes this. |
| Traffic analysis of the network | Out of scope. | |

## Trust anchor (client side, package S29)

- Pinned keys: `calltype_core/lib/push/gateway_keys.dart`, `builtInPinnedGatewayKeys` per API base URL. It is
  EMPTY until the production gateway key exists; with no pinned key the app never asks `GET /push/gateway-key` and
  registers the legacy way. Self-hosted builds pin their own with
  `--dart-define=JAY_PUSH_GATEWAY_KEYS=<keyId>:<base64url key>,...`, which replaces the built-in list.
- An entry whose key id is not `pushGatewayKeyId(key)` is dropped. An offered key id that is not pinned, or a
  pinned id with other key bytes, is refused and logged (`Push: gateway key refused (<reason>)`, no key material).
  The client always seals to its PINNED copy of the key, never to the server's bytes.
- A failed `GET /push/gateway-key` (network, 5xx) registers nothing in that round: treating it as "no gateway"
  would replace a sealed registration with a raw token.
- Key rotation: the next key is pinned in a release BEFORE the gateway switches to it.

## Push key storage per platform (spec 6.2)

| Platform | Where | Readable by | Notes |
|---|---|---|---|
| Android | flutter_secure_storage `ct_push_key` (Keystore-backed) | the app and the FCM background isolate (ring handler) | Deleted with the other `ct_` keys on account deletion. |
| iOS | flutter_secure_storage `ct_push_key` (Dart copy, `first_unlock_this_device`) plus a keychain item service `cz.zcloud.jay.push`, account `pushKey`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, written by `AppDelegate.swift` (`setPushKey`) | the app; the PushKit handler without the Flutter engine | App's own access group. A shared access group for a later notification service extension needs a `keychain-access-groups` entitlement and is not set up (no extension exists). Before the first unlock after boot the key is not readable: the call rings with the generic text. Never synced or restored to another device. |
| Web | flutter_secure_storage (page) plus IndexedDB `jay-push` / `keys` / `push` as a NON-EXTRACTABLE AES-GCM `CryptoKey` (usage `decrypt`) | the page and `web/push-sw.js` | Script of the same origin can use the key to decrypt but cannot export it. |

The push key is 32 random bytes per install, shared by the alert and the VoIP registration. It only decrypts push
data (`type`, `conversationId`, `callId`) and derives collapse values; it protects no message content. A lost key
(reinstall) means the next registration sends a new one; pushes encrypted under the old key show the generic text
and a tap opens the chat list.
