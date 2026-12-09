# Private push: acceptance status

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md` (epic H, R6). Threat scope:
`docs/security/private-push.md`. Status values (spec section 8): `verified` = an automated test or a recorded manual
run passed; `unverified` = not run yet (who and when must be added when it is); `platform-disabled` = the feature is
off on that platform. No row may stay blank at sign-off (package S31).

Feature state at the time of writing (2026-12-09, package S29): no gateway is deployed and no gateway key is pinned
in `calltype_core/lib/push/gateway_keys.dart`, so every installed and new app registers the legacy way. The sealed
path is reachable only in builds with `--dart-define=JAY_PUSH_GATEWAY_KEYS=...` against a server with
`Push:Gateway:*` set.

## Automated

| Criterion | Part | Status | Evidence |
|---|---|---|---|
| AC-H1 | server | verified (S28, server integration tests) | `CallType.Api.Tests/Services/PrivatePushTests.cs` |
| AC-H2 | server | verified (S28, server integration tests) | `PrivatePushTests.cs` (captured gateway request) |
| AC-H3, AC-H8, AC-H12 | gateway | verified (S27, gateway tests) | `CallType.PushGateway.Tests` (`GatewayEndpointTests`, `GatewayRedactionTests`, `PushSealTests`) |
| AC-H4 | protocol, server | verified (S02 vectors, S28) | `calltype_protocol` push seal tests and vectors, `PushDataTests.cs` |
| AC-H5 | client: decrypt and target decoding | verified (2026-12-09, S29, Linux) | `calltype/test/core/network/private_push_test.dart` group "reception (6.2)": tapped v2 push (live and launching) reaches `onOpened` as `{type, conversationId, v: "2"}` and `NotificationTarget.routeFor` gives the chat or channel route; undecryptable or keyless v2 = `{"v":"2"}` = `/chats`; v1 passes unchanged; foreground v2 reaches the channel-sync and ring hooks decrypted. Web: `calltype/test/web/push_sw.test.mjs` (run by `push_sw_test.dart`): v2 decrypt with the IndexedDB key (CryptoKey and raw), click opens the conversation; no key, no IndexedDB or tampered `d` = generic notification, click opens `/chats`; shared vectors. |
| AC-H5 | client: router | verified (S30, Flutter widget and Node tests) | `calltype/test/app/notification_routes_test.dart` covers an encrypted tap through the app router resolution path, a local thread target, call alert and fallback. The web worker tests cover cold launch URLs and warm tab tap messages. Physical device and browser delivery remain unverified below. |
| AC-H6, AC-H7, AC-H9 | server | verified (S28, server integration tests) | `PrivatePushTests.cs` |
| AC-H10 | docs | verified (2026-12-09, S29, review) | Table of spec 2.1 in `docs/security/private-push.md` and `web/legal/privacy-en.html#private-push`, `privacy-cs.html#private-push`: per-party view, the gateway can profile one token over time, one operator or both log sets can link, an active API server can force the legacy path while it exists. |
| AC-H11 | client | verified (2026-12-09, S29, Linux) | `calltype_core/test/push/gateway_keys_test.dart` (pinned list parsing, define replaces built-in, unpinned key id refused, pinned id with other bytes refused, platform not offered, the returned key is the pinned copy, seal opens only with the gateway key) and `private_push_test.dart` (an unpinned server key leads to the legacy body and no push key; nothing pinned = no key request). |
| AC-H13 | client: Android ring and cancel from the clear `callId` | verified (2026-12-09, S29, Linux; Dart handler) | `private_push_test.dart` group "Android ring and cancel": `ringActionFor` rings with a readable key (adds the conversation), rings without a key or decoder, cancels without a key, ignores a `d` about another call, v1 ring and cancel unchanged. The Android ring runs in Dart (`handleRingPush` in the FCM background isolate), so no Kotlin test target is needed. |
| AC-H13 | client: iOS VoIP handler | unverified | `ios/RunnerTests/RunnerTests.swift`: `PushDataCrypto` against the shared vectors, tamper and wrong key, `voipRing` with and without a readable key, v1 unchanged, cancel recognised. Written but NOT compiled or run: the developer host is Linux (no Xcode). Run `xcodebuild test -workspace ios/Runner.xcworkspace -scheme Runner -destination 'platform=iOS Simulator,name=iPhone 16'` on a Mac and record it here. The ring fixture `ringD` is cross-checked in Dart (`private_push_test.dart`, "the iOS RunnerTests ring fixture decodes the same in Dart"). |
| AC-H14 | client | verified (2026-12-09, S29, Linux) | `private_push_test.dart`: gateway switched off (404) = next start registers legacy; a failed key request registers nothing (no downgrade of a sealed device); key id change re-seals to the new pinned key; VoIP sealed or legacy independently of the alert channel; app rollback = legacy bodies unchanged ("without sealing the legacy bodies are unchanged"). Server part: S28. |

## Manual (store builds)

None of these has been run: no gateway is deployed and no key is pinned (see above). Each needs a build with a pinned
key against a server and gateway with `Push:Gateway:*` set, NEVER beta or production by a worker.

| Scenario | Status | Recorder, date, notes |
|---|---|---|
| Android, app killed: v2 message push shows, tap opens the right chat | unverified | Hermes Dev, 2026-12-09 (S31 inventory); not run: no configured local gateway and device build. |
| Android, app killed: ring through the gateway (full-screen call) and cancel by the caller (missed-call notification) | unverified | Hermes Dev, 2026-12-09 (S31 inventory); not run: no configured local gateway and device build. |
| Android: ring with the push key unreadable (e.g. key deleted) still rings with the generic text | unverified | Hermes Dev, 2026-12-09 (S31 inventory); not run: no configured local gateway and device build. |
| iOS, app killed: v2 alert, tap opens the right chat | unverified | Hermes Dev, 2026-12-09 (S31 inventory); not run: no configured local gateway and device build. |
| iOS, app killed: VoIP ring through the gateway, CallKit reported inside the PushKit callback | unverified | Needs TestFlight. |
| iOS: VoIP ring before the first unlock after boot (key not readable) rings with the generic text | unverified | Hermes Dev, 2026-12-09 (S31 inventory); not run: no configured local gateway and device build. |
| Web (Chrome, Firefox, Safari): v2 push shows, click opens the right chat; with the IndexedDB record deleted the notification is generic and the click opens the chat list | unverified | Hermes Dev, 2026-12-09 (S31 inventory); not run: no configured local gateway and device build. |
| Settings shows the transport state (sealed or standard) | unverified | Widget checks cover mixed registration, standard delivery and no delivery. |

## Sign-off (package S31)

Hermes Dev, 2026-12-09: every automated row above has a status; every manual row above is `unverified`
because no push gateway is deployed and no gateway key is pinned in an app build (the feature is off by
configuration, so installed and new apps register the legacy way and keep working). All of them are
listed in the release notes `docs/acceptance/spaces-release-notes.md`. AC-H13 iOS (RunnerTests.swift) is
`unverified` until it runs on a Mac. Ring rows (S29, S30): Android ring and cancel from the clear
`callId` are `verified` in the Dart handler; the device rows (full-screen ring, CallKit inside the
PushKit callback, ring before the first unlock) are `unverified` and need store builds.
