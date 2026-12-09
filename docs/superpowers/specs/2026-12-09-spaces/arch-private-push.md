# Epic H: privacy-preserving push (contract)

Status: spec, revised after the architecture review (see "Review log" in `README.md`). Requirement R6
(second half). Decisions D21, D34 in `README.md`. Independent of the other epics. Needs new
infrastructure (a second service) and native app changes, so it is last and behind configuration. Nothing
here may be deployed by a worker.

Goal: the party that talks to Apple and Google (the push gateway) cannot, from its own data, link a device
token to a Jay identity, and the party that knows identities (the API server) no longer holds device
tokens. Apple and Google stop seeing conversation ids. This is compartmentalization against the threats
of section 2.1, not unconditional unlinkability; the limits are part of the contract.

## 1. What Jay does today (verified)

| Step | Fact | Source |
|---|---|---|
| Registration | The device sends its raw FCM token, APNs token (hex), VoIP token or Web Push subscription JSON to `PUT /devices/{id}/push-token` / `voip-token`. Stored on the `Device` row next to the identity: `PushToken` (max 2048), `PushPlatform`, `PushLocale`, `VoipPushToken`, `PushRingCalls`. | `Endpoints/DeviceEndpoints.cs:43-46`, `Models/Device.cs` |
| Trigger | The hub pushes only when the recipient device is offline, the send is not silent and no mute applies. | `Hubs/MessengerHub.cs:386-405,329-337` |
| Sender | `PushNotificationService` runs inside the API process and calls FCM, APNs and Web Push directly with the provider credentials. | `Services/PushNotificationService.cs:61-81,255-275` |
| Ringing | A separate path: `RingRoute` picks the native sender from the OLD columns: the APNs VoIP token when present, else an FCM registration with `PushRingCalls`. `SendCallCancelledPushAsync` is Android only (a VoIP push must always be reported to CallKit as a new call). A dead VoIP token is cleared with a compare (`WHERE VoipPushToken == token`). | `Services/PushNotificationService.cs:160-290` |
| Payload | Generic localized text (no sender, no content). Data keys `type`, `conversationId`, `v`, `callId`. `conversationId` = the group id, or the SENDER'S IDENTITY ID for 1:1, or the channel id. | `Services/Push/PushContent.cs:197-217`, `PushPayloads.cs:136-149` |
| What FCM sees | Token, data keys in clear, `collapse_key` and `tag` = the raw `conversationId`. | `PushPayloads.cs:36-98` |
| What APNs sees | Token, `thread-id` and `apns-collapse-id` = the raw `conversationId`, data keys in clear. | `ApnsSender.cs:110-148` |
| What a Web Push service sees | Endpoint, encrypted body (RFC 8291), `Topic` = SHA-256 of the conversation id. | `Services/Push/WebPush.cs:267-271`, `PushContent.cs:304` |

Assessment: (1) one database row links identity, handle and device token, so a leak of the API database
or a legal request to one party yields "this Jay identity is this Apple or Google device". (2) Apple and
Google receive stable conversation identifiers, including the peer identity id of 1:1 chats: with their
account knowledge they can build a contact graph of token holders. (3) Text is already generic: good.

## 2. Target

```
device --(1) sealed token, push key--> API server --(3) {sealed token, kind, locale, collapse, d}--> push gateway --(4)--> FCM / APNs / Web Push
   ^                                      (knows identity, cannot open the token)                    (opens the token, knows no identity)
   +--(0) gateway public key: PINNED in the app; GET /push/gateway-key only says which pinned key is active
```

| Party | Knows | Does not know |
|---|---|---|
| API server | Identity, that a device has push, provider class (`fcm`, `apns`, `webpush`), locale, the per-device push key, when it pushes | The device token (sealed to the gateway's key) |
| Push gateway | Device token and platform, app id and environment, notification kind, locale, an opaque per-device collapse value, time | Device id, identity, handle, conversation id, group id, sender |
| FCM / APNs | Token, generic text, kind (through text, channel and priority), an opaque collapse value, an encrypted blob `d`; for ring pushes a random one-time `callId` | Conversation id, sender identity |
| Device | Everything it needs: decrypts `d` to `{type, conversationId, callId, v}` | |

### 2.1 Threat scope (what is claimed, what is not)

| Observer | In scope: this design protects | Not protected, stated in the privacy documentation |
|---|---|---|
| A leak of, or a legal request for, the API database or API logs | No provider token can be read (sealed to a key the API never has). | |
| A leak of, or a request for, the gateway's logs or memory | No identity, device id or conversation id is there. | The same sealed blob (and the same token inside) arrives at every dispatch for a device, so the gateway can count and time the pushes of ONE token and see how many different collapse values (conversations) it has. It sees locale and kind. |
| Apple, Google, a Web Push service | No conversation id, no peer identity. | Token, time, kind, locale class of the text, one opaque value per conversation and device. |
| Somebody who holds BOTH the API side and the gateway side (collusion, one operator, both log sets) | Nothing: joining the two by time or by the sealed blob restores today's knowledge. With one operator for both (owner question Q7) the gain is separate databases, credentials and logs, not a cryptographic wall. | Stated plainly. |
| An ACTIVE malicious API server | It cannot make a client seal to its own key (the key is pinned in the app, section 3.1). | It can answer "no gateway" and so move a client to the legacy registration for as long as the legacy path exists. Removing the legacy path (raising the minimum app version) closes this. |
| Traffic analysis of the network | Out of scope. | |

## 3. Cryptography (calltype_protocol `lib/crypto/push_seal.dart`, mirrored in C#)

### 3.1 Sealed token (device to gateway)

```
gwPub        = gateway X25519 public key (32 bytes), key id = first 8 bytes of SHA-256(gwPub), hex
eph          = fresh X25519 key pair per sealing
shared       = X25519(eph.private, gwPub)
key          = HKDF-SHA256(ikm = shared, salt = eph.public || gwPub, info = "CallType-PushSeal-v1", 32)
plaintext    = UTF-8(JSON {"v":1,"p":"fcm"|"apns"|"apns-voip"|"webpush","t":"<token or subscription JSON>",
                           "env":"prod"|"sandbox","app":"<bundle id or package>","pad":"<zeros>"})
               padded to 512 bytes (fcm, apns, apns-voip) or 2560 bytes (webpush)
sealed       = keyId(8 bytes) || eph.public(32) || nonce(12) || AES-256-GCM(key, nonce, plaintext) || tag(16)
on the wire  = base64url(sealed), at most 4096 characters
```

Trust anchor of `gwPub`: the app carries the gateway public keys it accepts
(`calltype_core/lib/push/gateway_keys.dart`: a list of `{keyId, publicKey}` per API base URL, with room
for the next key so a rotation ships in a release BEFORE the gateway switches; self-hosted builds set
their own with `--dart-define=JAY_PUSH_GATEWAY_KEYS=<keyId>:<base64url key>,...`). A client seals ONLY to
a pinned key. `GET /push/gateway-key` merely says which key id is active; a key id or key that is not
pinned is treated as "no gateway" and logged, never used. The API server therefore cannot substitute a
key it can open.

A device seals again with a fresh ephemeral key at every registration, so two registrations of one token
look unrelated to the API server. (Between registrations the stored blob is constant; see 2.1.)

### 3.2 Push data (API server to device, through everybody)

```
pushKey   = 32 random bytes generated by the device, sent to the API server at registration, kept where
            the NATIVE push handlers can read it without the Flutter engine (section 6.2)
d         = base64url( nonce(12) || AES-256-GCM(pushKey, nonce, UTF-8(JSON {"type","conversationId","callId"?,"v":1}),
                                               aad = "CallType-PushData-v1") || tag(16) )
collapse  = lowercase hex of the first 16 bytes of HMAC-SHA256(pushKey, "collapse|" || conversationId)
```

`collapse` is stable per device and conversation (notifications of one chat still replace each other) and
different on every device, so nobody can link two devices of one conversation.

Encoding fixed by package S02: every base64url value (`sealed`, `d`, keys in the vectors) is written
WITHOUT padding and decoders accept it with or without. `key id` is the 16-character hex form of the
8-byte prefix. An all-zero X25519 shared secret (low-order key) is refused on both sides. `pad` is ASCII
`0`. `PushData` key order is `type`, `conversationId`, `callId` (only when present), `v`; `type` matches
`^[a-z_]{1,32}$` and the ids are 1..64 characters.

Dart: `sealPushToken`, `PushDataCipher {encrypt, decrypt}`, `pushCollapse`, plus `openPushToken` (the
gateway's opener, used by the Dart tests and the vector generator; the C# gateway mirrors it),
`pushGatewayKeyId` and `PushSealException`. C#: `PushSeal.Open` (gateway),
`PushData.Encrypt`, `PushData.Collapse` (API). Swift and Kotlin: `PushData.decrypt` only (6.2). Shared
test vectors `test/vectors/push_seal_v1.json` checked by every implementation.
`docs/security/crypto-baseline.md` gets a section.

## 4. API server changes

Migration `AddSealedPush` (additive): `Devices.PushToken` max length 2048 to 4096; new
`Devices.PushKey bytea NULL` (32), `Devices.PushProviderClass varchar(10) NULL` (`fcm`, `apns`, `webpush`:
what the server knew as `PushPlatform` before, needed to route rings), `Devices.VoipPushSealed
varchar(1024) NULL`, `Devices.PushGatewayKeyId varchar(16) NULL`, `Devices.VoipGatewayKeyId varchar(16)
NULL`. `PushPlatform` gains the value `gateway`.

### 4.1 Registration (alert and VoIP are independent)

The APNs VoIP token (PushKit) arrives at its own time and rotates on its own, so it keeps its own
endpoint. Each of the two channels of a device is EITHER legacy OR sealed, never both.

| Endpoint | Contract |
|---|---|
| `GET /push/gateway-key` | Anonymous. 200 `{keyId, publicKey (base64url 32 bytes), platforms: ["fcm","apns","apns-voip","webpush"]}`; 404 when no gateway is configured (clients then use the legacy registration). The API server serves the key from its configuration; it never has the private key. |
| `PUT /devices/{id}/push-token` | Additive body: `{"platform":"gateway","class":"fcm"|"apns"|"webpush","token":"<sealed>","keyId":"...","pushKey":"<base64 32 bytes>","locale"?,"ringCalls"?}`. ONE UPDATE sets `PushToken` (sealed), `PushPlatform = gateway`, `PushProviderClass`, `PushKey`, `PushGatewayKeyId`, locale and `PushRingCalls`, replacing whatever was there: a raw token never survives next to a sealed one. 400 `invalid_token` (length, base64url), `invalid_push_key`, `invalid_class`, `unknown_gateway_key` (key id is not the configured one). A legacy body (`fcm`, `apns`, `webpush`) keeps working unchanged and, in its one UPDATE, clears `PushKey` when the VoIP channel is not sealed, `PushProviderClass` and `PushGatewayKeyId`. 204. |
| `PUT /devices/{id}/voip-token` | Additive body: `{"platform":"gateway","token":"<sealed apns-voip>","keyId":"...","pushKey":"<base64 32 bytes>"}`: ONE UPDATE sets `VoipPushSealed`, `VoipGatewayKeyId`, `PushKey` and clears the raw `VoipPushToken`. The legacy body sets `VoipPushToken` and clears `VoipPushSealed` and `VoipGatewayKeyId` in one UPDATE. Both registrations of a device send the same `pushKey`; the last one wins. |
| `DELETE /devices/{id}/push-token`, `DELETE .../voip-token` | Clear their channel completely (sealed and raw columns of that channel; `PushKey` when neither channel is sealed any more). |

### 4.2 Dispatch

`GatewayPushSender` (named `HttpClient` `pushgateway`) implements BOTH `IPushSender` (alerts) and
`IRingPushSender` (ring and cancel). Legacy devices keep the direct senders, so the server keeps the
provider credentials while old apps exist; when the minimum app version is raised, the direct senders and
their settings are removed and only the gateway holds them.

Alerts: chosen for `PushPlatform == "gateway"`.

Ringing, `RingRoute` in this order (the first that applies AND whose sender is configured; none = the
device cannot ring, `CanRingAsync` is false and the caller gets the existing "unavailable" path, never a
false "ringing"):

| # | Registration | Sender | Sealed value sent | Kind |
|---|---|---|---|---|
| 1 | `VoipPushSealed` present | gateway | `VoipPushSealed` | `call_ring` |
| 2 | `VoipPushToken` present (legacy) | APNs direct | | as today |
| 3 | `PushPlatform == gateway`, class `fcm`, `PushRingCalls` | gateway | `PushToken` | `call_ring` |
| 4 | `PushPlatform == fcm`, `PushRingCalls` (legacy) | FCM direct | | as today |

Cancellation (`SendCallCancelledPushAsync`): Android only, as today: route 3 with kind `call_cancelled`, or
route 4. NEVER to a VoIP registration (routes 1 and 2), sealed or not.

Dead and rejected tokens: compare-and-clear. A `dead` answer clears the channel that was used only
`WHERE` its column still holds the exact value that was sent (a token the device replaced in the meantime
must not be wiped); three consecutive `rejected` answers for the same stored value clear it the same way.
A background or silent delivery failure never clears a token.

Settings: `Push:Gateway:Url`, `Push:Gateway:ApiKey` (bearer, at least 32 characters, checked by
`ProductionConfigurationValidator` when the URL is set), `Push:Gateway:PublicKey`. Empty URL = feature
off, `GET /push/gateway-key` answers 404.

### 4.3 Disable and rollback (devices that are already sealed)

| Situation | Behaviour |
|---|---|
| The operator empties `Push:Gateway:Url` | Sealed rows are kept but cannot be used: alerts for them are skipped (counted in a log line, nothing cleared), `CanRingAsync` is false. A client's next start gets 404 on the key and registers legacy, which replaces the sealed columns atomically (4.1). Until that start the device gets no push; messages arrive on connect. |
| The gateway is switched on again | The next start of each client seals again. |
| The gateway private key is lost or replaced without the previous key | Stored blobs answer `rejected`; after three they are cleared; the device has no push until its next start. |
| The app is rolled back to a build without this epic | It registers legacy bodies; the server clears the sealed columns in the same UPDATE. Payload `v=1` is still what it receives. |
| The server is rolled back to a build without this epic | Sealed values sit in `PushToken` with `PushPlatform = gateway`, which the old dispatcher does not know: no push for those devices until their next registration. The migration is additive, so no data is lost. Documented for the ops agent. |

### 4.4 Implementation details (package S28)

Fixed while building the API server side. They refine 4.1 to 4.3; the device-facing wire shapes are
unchanged except where a row says "deviation".

| Topic | Decision |
|---|---|
| Migration | `AddSealedPush` is ADDITIVE: five nullable columns on `Devices` (`PushKey bytea`, `PushProviderClass varchar(10)`, `PushGatewayKeyId varchar(16)`, `VoipPushSealed varchar(1024)`, `VoipGatewayKeyId varchar(16)`). `PushToken` was already `text`, so its 4096 limit is a registration check, not a column change (deviation from "max length 2048 to 4096"). The ops agent backs up the DB before release as for any migration. |
| Sender shape (deviation from 4.2) | `GatewayPushSender` is NOT registered as `IPushSender` / `IRingPushSender`: those interfaces pass only a token string and have no "rejected" result, while a gateway send needs the device's `pushKey` and must tell `rejected` (counted) from `retry` (never clears). `PushNotificationService` calls it directly (`SendAlertAsync`, `SendRingAsync`) and owns the route table and the clearing. |
| Registration checks | Order: `invalid_class` (push-token only), `unknown_gateway_key` (also when no gateway is configured), `invalid_token`, `invalid_push_key`, `invalid_locale`. `invalid_token` also covers a blob shorter than the seal header and a blob whose embedded key id differs from `keyId` (the gateway could never open it). `pushKey` is accepted as base64 or base64url, padded or not. `voip-token` with a `platform` other than absent, `apns` or `gateway` = 400 `invalid_platform`; the sealed VoIP token is at most 1024 characters. `ringCalls` is stored only for class `fcm`. All four writes are single `UPDATE` statements with the "keep `PushKey` only while the other channel is sealed" rule evaluated in SQL, so concurrent alert and VoIP registrations cannot leave a mixed row. |
| DELETE push-token | Keeps its existing logout meaning: clears the alert AND the VoIP channel, raw and sealed, and `PushKey`. DELETE voip-token clears the VoIP channel and keeps `PushKey` while the alert channel is sealed. |
| `GET /push/gateway-key` | 404 body `{"error":"gateway_not_configured"}`. The gateway counts as configured only when `Url` is an absolute URI, `ApiKey` has at least 32 characters and `PublicKey` decodes to 32 bytes; anything less is "off" (logged as an error at startup when the URL is set). `ProductionConfigurationValidator` refuses a set URL that is not `https`, a shorter key or a bad public key, naming only the setting. |
| Request to the gateway | Alerts: `{sealed, kind, locale, collapse, d, ttl: 2419200}` with `kind` = the push type. Rings: `{sealed, kind: "call_ring" or "call_cancelled", locale, d, callId}`, no `collapse`, no `ttl`. `d` decrypts to the type the existing app handling knows (`incoming_call` with `callId` for a ring, `call_cancelled` for a cancel), so the v2 path continues on the v1 code (6.2); the `call_ring` type in the shared vector is only a cipher sample. HTTP client `pushgateway`, 15 s timeout; any non-200, unparsable body, network error or timeout = `retry`; logs carry kind and status or exception type only. |
| Ring routes | `CanRingAsync(deviceId, callId)`: the hub passes the offer's call id; a gateway route applies only when the device has a 32-byte `pushKey` and the call id is a UUID (the gateway accepts nothing else in clear), so a non-UUID call id falls through to the direct routes or to "unavailable", never to a false "ringing". A `call_ring` answered `retry` is sent once more after 2 s (section 7); cancels and alerts are not retried. |
| Rejected counter | In memory per device and channel (one API instance, like the channel push throttle), keyed by a hash of the stored value: three `rejected` in a row for the same value clear it with compare-and-clear; `sent` or `dead` resets the count, `retry` does not. A restart only delays the clearing. |
| Disabled gateway | Alerts for sealed rows are skipped with a warning that carries a running count since start; nothing is cleared. |

## 5. Gateway (`src/server/CallType.PushGateway`, new ASP.NET Core minimal API project)

Stateless: no database, no token cache keyed by anything, no request body in logs. The existing sender
code (`FcmSender`, `ApnsSender`, `WebPushSender`, `PushPayloads`, `WebPush`) moves to a shared library
`src/server/CallType.Push` used by both projects.

| Endpoint | Contract |
|---|---|
| `GET /health` | Liveness. |
| `POST /v1/push` | Auth: `Authorization: Bearer <Push:Gateway:ApiKey>` (constant-time compare). Body below. 200 `{"result":"sent"|"dead"|"retry"|"rejected"}`. `dead` = the provider says the token is gone (FCM 404 `UNREGISTERED`, APNs 410 or 400 `BadDeviceToken`/`Unregistered`, Web Push 404/410). `retry` = provider 5xx or timeout. `rejected` = the sealed token does not open, or it fails a check below. |

```json
{"sealed":"<base64url>","kind":"message","locale":"cs","collapse":"9f1c...","d":"<base64url>","ttl":2419200,
 "callId":null}
```

| Field | Rule |
|---|---|
| `kind` | `message`, `group_message`, `incoming_call`, `channel_post`, `call_ring`, `call_cancelled`. Decides text, Android channel, APNs push type and priority, as `PushPayloads` does today. |
| `locale` | Prefix `cs` = Czech text, else English (today's rule). |
| `collapse` | 32 hex characters: FCM `collapse_key` and `tag`, APNs `apns-collapse-id` and `thread-id`, Web Push `Topic`. |
| `d` | At most 1024 characters; passed through. |
| `callId` | Only for `call_ring` and `call_cancelled`: the random UUID of that one call, in clear, so a native handler can ring and cancel without the push key (6.2). It identifies no person and no conversation and is never reused. |
| `ttl` | Seconds, capped by the gateway per platform. |

Checks after opening the sealed token (any failure = `rejected`, nothing is sent):

- Allowlist of `(p, app, env)` tuples from `Gateway:Apps` (for example `apns / cz.zcloud.jay / prod`,
  `apns-voip / cz.zcloud.jay / prod`, `fcm / <package> / prod`, `webpush / app.jaychat.app / prod`). A
  freely chosen token for another app or environment is not delivered.
- Kind and platform agree: `call_ring` only to `apns-voip` or `fcm`; `call_cancelled` only to `fcm`; every
  other kind never to `apns-voip`.
- Web Push: the subscription endpoint is `https`, its host is in `Gateway:WebPushHosts` (suffix list of
  the known push services) and does not resolve to a private or loopback address.

Provider payloads (what leaves the gateway): generic title and body, `data: {"v":"2","d":"<d>"}`, collapse
fields = `collapse`. No `type`, no `conversationId` in clear. Ring kinds: data-only (FCM, high priority)
or VoIP (APNs) with `{"v":"2","k":"ring"|"cancel","callId":"...","d":"..."}`. Web Push: the RFC 8291 body
contains the same `{"v":"2","d":...}` plus the generic text.

Gateway settings: the provider settings of today (`Push:Fcm*`, `Push:Apns:*`, `Push:WebPush:*`),
`Gateway:ApiKey`, `Gateway:Apps`, `Gateway:WebPushHosts`, `Gateway:PrivateKey` (X25519, base64url;
rotation: a second key `Gateway:PreviousPrivateKey` is accepted for opening until devices re-register; the
key id in the sealed blob selects it). Rate limit per API key.

Logs and telemetry: kind, platform, result, latency. Never tokens, `sealed`, `collapse`, `d` or `callId`.
Provider URLs contain the token (APNs path, Web Push endpoint), so HTTP client logging, dependency
telemetry and exception messages are configured to drop request URLs and bodies; the request body of
`/v1/push` is never logged, also not by diagnostics middleware or on a 4xx.

Deployment (for the owner's ops agent, not for workers): a separate App Service (or container) and
resource group, its own secrets, no access to PostgreSQL or Blob storage; IaC file
`infra/push-gateway.bicep`; the API server's `Push:Gateway:*` settings. Private key generation:

```bash
openssl genpkey -algorithm X25519 -out gw.pem
openssl pkey -in gw.pem -outform DER | tail -c 32 | base64 -w0 | tr '/+' '_-' | tr -d '='      # Gateway:PrivateKey
openssl pkey -in gw.pem -pubout -outform DER | tail -c 32 | base64 -w0 | tr '/+' '_-' | tr -d '='  # Push:Gateway:PublicKey
rm gw.pem
```

The public key must also be pinned in the app build (3.1) before any client can use it.

### 5.1 Implementation details (package S27)

Fixed while building the gateway; they refine the tables above and do not change any wire shape that
the API server or a device depends on.

| Topic | Decision |
|---|---|
| Projects | `src/server/CallType.Push` (shared library: `FcmSender`, `ApnsSender`, `WebPushSender`, `PushPayloads`, `PushContent`, `WebPush`, `FcmTokenProvider`, `ApnsOptions`, `WebPushOptions`, `PushSeal`; namespace `CallType.Push`, the API imports it with a global using), `src/server/CallType.PushGateway`, `src/server/CallType.PushGateway.Tests` (no Docker). The gateway references only `CallType.Push`; a test asserts that no database, storage, `CallType.Api` or `CallType.Audit` assembly is reachable from it (AC-H8). |
| Auth | The bearer is `Gateway:ApiKey` at the gateway and `Push:Gateway:ApiKey` at the API server (same value). Empty or shorter than 32 characters = every call 401. Compared as SHA-256 hashes with a fixed-time compare. |
| Status codes besides 200 | 400 `{"error":"invalid_request"}` (body breaks the rules below or exceeds 16 KiB), 401 `{"error":"unauthorized"}`, 429 (rate limit), 503 `{"error":"not_configured"}` (no usable `Gateway:PrivateKey`). The API server treats every non-200 like `retry`. |
| Body rules | `sealed` 1..4096; `kind` from the list; `d` 1..1024 base64url characters; `collapse` exactly 32 lower-case hex characters, required for alert kinds, ignored for ring kinds; `callId` required for ring kinds and only a UUID (`8-4-4-4-12`), so no other identifier can ride in the one clear field; forbidden for alert kinds; `locale` the loose BCP-47 shape of the registration, at most 16; `ttl` an integer >= 0. Unknown keys are ignored. The body is parsed by hand, never by model binding (binding failures are logged with exception text). |
| Results | `rejected` = the token does not open, or the app tuple, kind/platform, token shape (APNs hex 64..200, a parseable `https` Web Push subscription) or Web Push host check fails; nothing is sent. `dead` = provider says the token is gone (unchanged rules). Everything else (5xx, timeout, other 4xx such as APNs `BadTopic`, a provider that is not configured at the gateway, a DNS failure) = `retry`: only the device's own token may ever be cleared, never because of the gateway's state. |
| `Gateway:Apps` | Strings `platform/app/env`, exact and case-sensitive (`Gateway__Apps__0=apns/cz.zcloud.jay/prod`). Empty = everything `rejected`. |
| `Gateway:WebPushHosts` | Suffixes matched on whole labels (`push.apple.com` matches `web.push.apple.com`, not `evilpush.apple.com`). Defaults in `appsettings.json`: `fcm.googleapis.com`, `push.services.mozilla.com`, `notify.windows.com`, `push.apple.com`. Private, loopback, link-local, CGNAT, multicast, unique-local, NAT64 and 6to4 addresses are refused before sending (all resolved addresses must be public), and again by the `webpush` HTTP handler on the address it connects to (DNS rebinding); redirects are not followed. |
| APNs addressing | Topic = the sealed `app` (`app + ".voip"` for `apns-voip`); `env` picks `api.push.apple.com` or `api.sandbox.push.apple.com` per token, so one gateway serves production and sandbox builds when both tuples are allowed. `Push:Apns:BundleId` and `Push:Apns:UseSandbox` are not used by the gateway path. |
| TTL | FCM alert: `android.ttl` = min(ttl, 28 days), omitted without `ttl`. APNs alert: `apns-expiration` = now + min(ttl, 28 days), omitted without `ttl`. Web Push: `TTL` = min(ttl, 1 day), 1 day without `ttl` (today's value). Rings ignore `ttl`: FCM `45s`, APNs VoIP `apns-expiration: 0`. |
| Payload keys | FCM alert `data: {"v":"2","d"}`; APNs alert `{"aps":{...,"thread-id":collapse},"v":"2","d"}`; Web Push plaintext `{"title","body","v":"2","d","tag":collapse}`; ring data in the order `v`, `k`, `callId`, `d` (FCM data-only, APNs VoIP next to an empty `aps`). |
| Rate limit | `Gateway:RateLimitPerMinute` (default 6000) for callers with the key; callers without it share a separate bucket of 60 per minute so they cannot starve the API server. |
| Redaction | One log line per push: `Push {Kind} {Platform} {Result} in {LatencyMs} ms`. `IHttpClientFactory` loggers removed and `System.Net.Http` categories off; HttpClient activities (which carry `url.full`) switched off both in code and as a runtime option in the csproj; the shared senders log exception TYPES only (this also applies to the API server's direct sends, whose exception text could carry the APNs path or a Web Push endpoint); `PushSealedToken`, `GatewayRequest` and `PushSealException` never print a token. The test captures every logger at Trace, every Activity and metric tag and the responses. |
| Seal in C# | `PushSeal.Open` (gateway) plus `PushSeal.Seal` for tests and tooling; both reproduce `push_seal_v1.json` byte for byte. X25519 comes from BouncyCastle (constant time; .NET has no X25519 API). `PushData.Encrypt` and `PushData.Collapse` belong to the API server package (S28). |

## 6. Client changes

### 6.1 Registration (Dart)

`calltype_core`: `ApiClient.getPushGatewayKey()`, `registerSealedPush(...)`, `registerSealedVoip(...)`,
`PushDataCipher`, the pinned key list.

1. At push registration: `GET /push/gateway-key`. 404, or a key that is not pinned = legacy registration
   as today. Otherwise generate or load `pushKey`, seal the platform token, register with
   `platform: "gateway"` and the provider class. Re-register when the token changes or the active key id
   changes.
2. iOS VoIP: when PushKit delivers or rotates its token (at any time, independent of step 1), seal it as
   `apns-voip` and call `voip-token` with the same `pushKey`; legacy body when there is no usable gateway.
3. Local notification collapse and tags keep using the real conversation id (they never leave the device).

### 6.2 Reception (native contracts)

`pushKey` storage, readable by the handler that runs when the app is not: Android: Keystore-backed
storage readable by the background isolate and by the call-ring service; iOS: keychain, access group
shared by the app (and a later notification service extension), accessibility "after first unlock";
web: IndexedDB of the service worker.

| Platform, push | Contract |
|---|---|
| Any, tap on an alert or a background data message | `v == "2"`: decrypt `d` with `pushKey`, continue with the existing handling of `{type, conversationId, callId}`. `v == "1"`: legacy handling (kept for the transition and for rollback). `d` cannot be decrypted: the notification still shows; a tap opens the chat list. |
| iOS VoIP (PushKit), `k: ring` | The native handler reports the call to CallKit INSIDE the PushKit callback, using the clear `callId`, before any asynchronous work (iOS ends an app that does not). It then decrypts `d` natively (AES-GCM with the keychain key) to learn the conversation and shows the caller's local name; when the key is not readable (device not unlocked since boot) or decryption fails, the call is shown with the generic caller text and the app learns the rest from the pending offer once connected. Routing fields the existing handler expects (`callId`, type) are always present in clear. |
| Android, `k: ring` | Data-only high priority. The existing call-ring service starts from the clear `callId`; the caller name comes from decrypting `d`, generic text when that fails. |
| Android, `k: cancel` | Stops the ring for the clear `callId`; needs no key. iOS never receives it. |
| Web, `push` and `notificationclick` | The service worker decrypts `d`; failure = generic notification, click opens the app. |

Bots do not use push.

### 6.3 Implementation details (package S29)

Fixed while building the client side. Wire shapes to the server are those of 4.1 and 4.4; the rows marked
"deviation" refine 6.1 or 6.2.

| Topic | Decision |
|---|---|
| Pinned list | `calltype_core/lib/push/gateway_keys.dart`: `builtInPinnedGatewayKeys` (per normalized API base URL) is EMPTY until the production gateway key exists, so a release of this package behaves exactly as before for every user. `JAY_PUSH_GATEWAY_KEYS` replaces the built-in list (never merged with it). Entries whose key id is not the key's id are dropped. With nothing pinned the client does not call `GET /push/gateway-key` at all. |
| Selection | `selectPinnedGatewayKey`: 404 or nothing pinned = no gateway; offered key id not pinned = `notPinned`; pinned id with other bytes = `keyMismatch` (both logged without key material); platform missing from `platforms` = that channel registers legacy. The seal always uses the pinned copy. |
| Transient failure (addition) | A `GET /push/gateway-key` that fails other than 404 (network, 5xx, 429) registers NOTHING in that round, for both channels: treating it as "no gateway" would replace a sealed registration with a raw token. The next reconnect retries. |
| Re-registration | Every `register()` (each hub reconnect, as today) asks for the key again and seals again with a fresh ephemeral key, so a changed token or active key id is picked up without extra state. A token refresh between reconnects uses the gateway answer of the last round. |
| VoIP order (deviation from today's code, not from the contract) | The VoIP token is registered BEFORE the alert token and also when the alert token cannot be obtained; before this package a failed APNs registration skipped VoIP. Both use the same stored `pushKey`. |
| `pushKey` | 32 random bytes per install in flutter_secure_storage `ct_push_key` (iOS `first_unlock_this_device`), created on the first sealed registration; a store that cannot read the key back = legacy registration. Mirrors: iOS keychain item `cz.zcloud.jay.push`/`pushKey` written natively through `cz.zcloud.jay/apns` method `setPushKey`; web IndexedDB `jay-push`/`keys`/`push` as a non-extractable AES-GCM key. The mirror is written before the sealed PUT. |
| iOS keychain access group (deviation) | The app's own default access group, not a shared group: no notification service extension exists and a shared group needs a new entitlement and provisioning change. Add both with the extension. |
| Decoding | `PushDataDecoder` (app `core/network/push/`) turns every push map into the v1 shape before `onOpened` and `onForegroundPush`: v1 passes through unchanged; v2 alerts become `{type, conversationId, callId?, v: "2"}`; an undecryptable v2 alert becomes `{"v":"2"}` (no type: routing falls back to the chat list, no hook acts). `DecodedPush` is the decoded target for the router wiring of S30. |
| Ring data (Android, iOS) | `k: ring` continues as `incoming_call`, `k: cancel` as `call_cancelled`, both from the CLEAR `callId`. The decrypted `d` only adds `conversationId`, and only when its `type` is the expected one and its `callId` equals the clear one; otherwise it is ignored. |
| Caller name (deviation) | The ring shows the generic "Jay" / "Incoming call" texts as before (call ringing spec R4), also when `d` decrypts: the native handlers have no access to the encrypted contact database, so "the caller's local name" of 6.2 is not shown. The decrypted conversation id is put into the CallKit / call notification `extra` for the app. |
| iOS report order (deviation in wording) | The handler reads the keychain and decrypts `d` synchronously (no dispatch, no I/O beyond `SecItemCopyMatching`) and then reports to CallKit in the same callback, because the plugin takes `extra` only with the report. Any failure yields the generic call. A `k: cancel` that reaches a VoIP token anyway is reported and ended at once (iOS requires a report). |
| Android ring | Stays in Dart (`handleRingPush` in the FCM background isolate, `ringActionFor`): no Kotlin change. |
| Web | `push-sw.js` decrypts `d` with WebCrypto; the notification `tag` is the gateway's collapse value; the click data holds only `{type, conversationId, v}`. |
| Environment and app | `app` = `cz.zcloud.jay` (`JAY_PUSH_APP_ID` overrides) on Android and iOS, the origin host on the web. `env` = `sandbox` only for non-release iOS builds (`JAY_PUSH_ENV` overrides). |
| Transport state | `PushService.alertTransport` / `voipTransport` and `NotificationService.pushTransport` (`none`, `standard`, `sealed`) for the settings surface of S30. |

## 7. Failure modes

| Failure | Behaviour |
|---|---|
| Gateway down | `retry` or timeout: the push is lost, the message still arrives on connect (store and forward), as for any provider outage today. The API server retries once after 2 s for `call_ring`. |
| Gateway key rotated | Devices re-seal at the next registration; the previous private key opens old blobs meanwhile. A key that is not pinned in the installed app is not used by it. |
| `pushKey` lost on the device (reinstall) | New registration with a new key; old pushes cannot be decrypted and show the generic text without navigation. |
| `pushKey` not readable when a ring arrives | The call still rings (clear `callId`), with generic caller text. |
| VoIP token arrives before, after or without the alert token | Independent registrations (4.1); either can be sealed while the other is legacy. |
| Old app | Legacy path, unchanged. |
| New app, server without a gateway | 404 on the key: legacy path. |
| Gateway disabled or rolled back with sealed devices | Section 4.3. |
| Tampered sealed token, wrong app tuple, kind and platform mismatch | `rejected`; cleared after 3 in a row, with compare-and-clear. |
| Token replaced while a push was in flight | The stale `dead` answer does not clear the new token (compare-and-clear). |
| Wrong `d` (cannot decrypt) | The notification shows; a tap opens the chat list. |

## 8. Tests

Unit: Dart and C# seal/open round trip, tamper cases, padding sizes, shared vectors; push data encrypt
and decrypt across languages (and the Swift and Kotlin decrypt against the same vectors where the
platform test targets exist); collapse value differs per device and is stable per conversation; pinned
key selection (a server-offered key that is not pinned is refused and the client registers legacy).
API integration (`SharedContainers`, fake gateway handler like `PushFakes`): gateway registration and its
errors; atomic replacement in both directions for both channels (no row ever holds a raw and a sealed
value of one channel); independent VoIP registration and rotation; a push for a `gateway` device calls the
gateway with no device id, no conversation id and no token in clear (assert on the captured request);
every ring route of 4.2 in order, including mixed installations (sealed VoIP with legacy alert, legacy
VoIP with sealed alert, sealed FCM with `ringCalls`); cancel goes only to FCM routes and never to a VoIP
registration; `CanRingAsync` false when the route's sender is not configured; `dead` and three `rejected`
clear with compare-and-clear, a token replaced in flight survives; disable and re-enable (4.3); legacy
devices still use the direct senders; mutes and silent sends unchanged.
Gateway tests (fake provider handlers): each kind and platform produces the provider request with only
`d`, `v=2`, the collapse value and, for ring kinds, `k` and `callId`; app tuple allowlist; kind and
platform mismatch; Web Push host allowlist and private address refusal; dead-token mapping; bad API key
401; unopenable token `rejected`; redaction: no token, sealed blob, collapse, `d`, `callId` or provider
URL in application logs, HTTP client logs, exception text or the diagnostics of a failed request
(capture every logger and the telemetry channel).
App: registration flow (key pinned, key not pinned, 404 fallback, token change, key id change), VoIP token
arriving first, data v2 decrypt and navigation, v1 still handled, web service worker unit test for
decrypt.
Native (where the platform test targets exist; otherwise recorded as manual): iOS handler reports to
CallKit synchronously with and without a readable key; Android ring and cancel from clear `callId`.
Manual (store builds, `docs/acceptance/private-push.md`, each row `verified`, `unverified` or
`platform-disabled`, never left implicit): Android killed app, iOS alert and VoIP ring (also before first
unlock), web push, each with a tap that opens the right chat; ring and cancel on Android.

## 9. Acceptance criteria

- AC-H1: For a device registered through the gateway, the API database holds no value from which the
  provider token can be read (the test opens the stored blob only with the gateway private key), and no
  raw token of that channel remains in any column.
- AC-H2: The request from the API server to the gateway contains no device id, identity id, handle, group
  id or conversation id.
- AC-H3: The request from the gateway to FCM and APNs contains no `conversationId` or `type` in clear;
  collapse fields carry the per-device value.
- AC-H4: Two devices in the same conversation get different collapse values; one device gets the same
  value for two messages of that conversation.
- AC-H5: A tap on a v2 notification opens the right conversation on Android, iOS and web (automated for
  the decrypt and routing code; on devices a manual row with an explicit status).
- AC-H6: A legacy registration (old app) still receives pushes, rings and cancellations exactly as before.
- AC-H7: A dead token reported by the gateway clears the device's registration only when the stored value
  is still the one that was sent.
- AC-H8: The gateway process has no database connection and logs no token, sealed blob or provider URL
  (test and code review item).
- AC-H9: With `Push:Gateway:Url` empty the server behaves exactly as before this epic.
- AC-H10: The privacy documentation contains the table of section 2.1: what each party sees, that the
  gateway can profile one token over time, that one operator or anybody with both log sets can link, and
  that an active API server can force the legacy path while it exists.
- AC-H11: A client never seals a token to a key that is not pinned in its build.
- AC-H12: The gateway refuses a sealed token whose app, environment or platform is not allowlisted or
  does not fit the kind.
- AC-H13: A device with a sealed VoIP registration rings through the gateway, a sealed Android
  registration rings and is cancelled through the gateway, and no cancellation is ever sent to a VoIP
  registration; a call rings also when the push key cannot be read.
- AC-H14: Switching the gateway off and on again, and rolling the app back, leaves every device with a
  consistent registration (one kind per channel) after its next start, and no state in which the server
  reports "ringing" without a usable route.
