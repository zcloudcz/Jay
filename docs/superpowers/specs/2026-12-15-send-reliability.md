# Send reliability: channel sends, automatic reconnect, automatic delivery

Status: built on `fix/send-reliability` (app 1.3.0). Owner bug report 2026-12-15, production 1.2.0 (web + iOS TestFlight 29):

1. "When I send a message in a channel it says not sent, and sending again fails too."
2. "The app sometimes shows that I am offline and I have to reconnect myself. The app must try to restore the connection by itself."
3. "The same for messages that failed: the user sends a message and the app must get it delivered by itself."

Extends `2026-11-09-auto-resend-read-sync.md` part 1 (rows R2, R3 and the list in R4 are replaced by D2, D3, D4 below; everything else there stays).

## Root causes

| # | Problem | Cause |
|---|---|---|
| B1 | Channel send ends "Not sent", retry too | A group whose only member is the sender had "no recipients". `MessageSender` threw the PERMANENT error `no_recipients` before anything was encrypted, so the bubble showed the failed state and every manual retry failed the same way. That is the normal state of a fresh space: the owner is alone in the default channel, and a bot added to the space joins the space, not its channels. The own other devices (the linked web app) never got the message either. The hub had the same gap: a fan-out with no payloads was rejected. |
| B2 | "Offline" until the user taps Reconnect | Reconnecting was left to the SignalR library with the delays 2, 5, 10, 20 s. After the fourth attempt (37 s) it closes for good and nothing connected again. A first connect that failed at app start was never retried at all. Nothing looked at the connection when the app came back to the foreground or the network changed. |
| B3 | Failed messages wait for the user | The automatic resend existed, but (a) a permanent classification such as B1 stops it by design, (b) while the connection stayed down (B2) nothing triggered it, (c) the steps were slow (5 s, 15 s, 1 min, 5 min, 15 min) and it gave up after 24 h, (d) a `sending` leftover of an app killed less than 2 minutes ago was skipped and then only looked at on the next reconnect. Also found: while offline with a failed message the resend timer re-armed itself with zero delay in a loop (it did nothing, but it burned CPU for as long as the device was offline). |

## B1: a group with no other member

| # | Decision |
|---|---|
| A1 | A non-business group whose member list is only the sender's identity is a valid place to send. The fan-out goes to the sender's own other devices. `no_recipients` stays a permanent error only for a 1:1 chat and a business conversation (a business group always has the auditor, KB2). |
| A2 | When the sender has no other device either, the envelope set is empty. The client STILL calls the hub (`SendReliableGroupFanout(groupId, messageId, [], {})`), because only the hub's completeness check can tell it about a companion it has not verified yet. `device_list_stale:<ids>` is then repaired like in any other send. |
| A3 | Hub (`FanoutAsync`): when the required device set is empty and the call carries no payloads, the call succeeds. Nothing is stored, delivered or pushed. Order of checks is unchanged: membership, `channel_archived`, business, device cap, completeness (`device_list_stale`), then A3, then "Fan-out payloads must target declared recipients" for a call without payloads whose required set is NOT empty. Applies to the plain and the `...Silent` method and to direct fan-out. |
| A4 | Old server, new app: a server before A3 answers the empty call with `Fan-out payloads must target declared recipients`. It gives that answer only after its completeness check passed, so the app reads it as "nobody has to get this message" and marks the row sent. No version check needed. |
| A5 | New server, old app: unchanged. The old app never makes the empty call (it fails locally with `no_recipients`); the fix needs the app update. |
| A6 | A thread reply in such a group: the split fan-out (arch-threads.md section 4) skips empty legs, so the empty case is handled before the split and makes one plain call (A2). |

Wire shapes: no new hub method, no new field, no migration.

## B2: connection

| # | Decision |
|---|---|
| C1 | The app's `SignalRClient` owns the reconnecting (core client, `autoReconnect: true`). The SignalR library's own automatic reconnect is switched off in the app: one loop, one place. Switching it off needs an EXPLICIT empty retry list (`withAutomaticReconnect(retryDelays: [])`): `signalr_netcore` 1.4.4 falls back to its default policy (0, 2, 10, 30 s) when none is given and reports the loss only after those attempts. A lost connection closes the transport, the client builds a new one (fresh negotiation, fresh token). Bots keep their transport's own reconnect (`retryDelaysMs`), unchanged. |
| C2 | Delays: 1 s, 2 s, then every 5 s, for ever, until `disconnect()` (account deletion) or dispose. A failed FIRST connect is retried the same way. The delays start again from 1 s after a connection that lasted at least 10 s; a connection that is accepted and closed at once keeps backing off (so a broken server is not hit every second). When the server refuses the connection itself (401/403 in the error: a deleted device, a token that cannot be renewed) the wait is 30 s, and the next attempt asks for a NEW token (`getToken(forceRefresh: true)`) until one connection works: the cached token only knows its own expiry, not that the server stopped accepting it (a rotated signing key). |
| C2a | One connection attempt (token exchange, negotiation, socket, handshake) may take at most 15 s. After that it fails like any other attempt (the next one is planned by C2) and its transport is detached and stopped; a start that completes later stays stopped. Without the limit a stalled token request or socket kept the client "connecting" for ever, and every trigger only joined that attempt. Closing an old transport is never waited for. |
| C3 | "Look now" triggers call `reconnectNow()`: app back in the foreground (all platforms), browser `online` event, tab visible, page restored from the back/forward cache (web), a change of the device's network addresses (iOS, Android, Windows, macOS, Linux; polled every 3 s with `NetworkInterface.list()`, no plugin; the baseline is read when the app starts, not at the first poll), and the manual Reconnect button. It resets the delays and connects at once. |
| C4 | `reconnectNow()` on a connection that claims to be connected sends one probe: the hub method `Ping()` (new, does nothing, 5 s timeout). An older server has no `Ping` and answers `Failed to invoke 'Ping'`, which is an answer too. WHY not `RequestPendingMessages`: it replays the whole pending batch, which on a slow network takes longer than the timeout and made a healthy connection look dead. No answer = a dead socket (typical after phone sleep or a network change): the transport is dropped and replaced now, instead of after the 30 s server timeout. A hub error is an answer; the connection stays. |
| C5 | UI: the offline banners say that the app reconnects by itself and that messages are sent after that. The Reconnect button in the chat list stays as an extra. |

## B3: automatic delivery

States of an own message (unchanged names): `sending` -> `sent`, or `failed`. A `failed` row is one of:

| Row | Shown as | Who acts |
|---|---|---|
| `failed`, no `sendfail:<id>` (transient) | "Sending, retry" (as before, R8) | The app, by itself |
| `failed` with `sendfail:<id>` = reason (permanent) | "Failed, retry" plus a line saying why (D5) | The user (manual retry always runs) |

| # | Decision |
|---|---|
| D1 | Triggers of the automatic resend: every transition of the hub to connected (also the first connect after app start, so messages that failed before the app was closed go out on start), app back in the foreground, and the per-message backoff timer. With C1-C4 the first one now really happens without the user. |
| D2 | Backoff per message while CONNECTED: 2 s, 5 s, 15 s, 30 s, 1 min, 2 min, then every 5 min. While the hub is disconnected nothing is tried and no timer is armed; the reconnect tries every message at once. A manual retry resets the steps. |
| D3 | No give-up by age (was 24 h): a transient failure is retried until the message is sent, also after weeks offline. The server's 30 day retention starts when it ACCEPTS a message and says nothing about one it never saw. The cost of an error this app wrongly takes for transient is one hub call every 5 minutes while connected (D2). Rows an older app already gave up on (`sendfail` = `expired`) stay as they are, with the manual button and their line (D5): the user saw them as failed, possibly for weeks, and may have written the message again, so they are not sent out of the blue. |
| D3a | Upgrade from 1.2.0: a row with the stored reason `no_recipients` in a NON-business group is a leftover of bug B1 (this app stores that reason only for 1:1 and business, A1). The resend pass removes the reason and sends the row in the same pass, so the messages the owner could not send go out on the first connect after the update, without a tap. No flag: the check is idempotent. |
| D4 | Classification. TRANSIENT (never needs the user): hub not connected, timeouts, connection closed during the call, HTTP without a response, 5xx, 401, 408, 429, `device_list_stale` after the repair rounds, `server_requires_unverified_device`, `auditor_unavailable`, any hub error not listed as permanent. PERMANENT (stored reason): `not_a_member` (left or removed), `channel_archived` (new), `recipient_is_not_primary` (new), `audit_recipient_missing`, `business_conversation_required`, `not_a_business_member`, `fanout_too_many_devices`, `too_many_members`, `invalid_payload`, `invalid_conversation`, `media_cancelled`, `http_4xx` other than 401/408/429 (e.g. the member list of a group the user was removed from), `conversation_missing`, `companion_business`, `no_recipients` (1:1 and business only, A1), `media_not_uploaded`, `invalid_poll`, `invalid_media`, `media_expired` (D8), the `ask:` denials. A user block is not an error: the hub drops the blocked copy silently and the send succeeds (go-live D2). |
| D5 | A permanent failure says why under the bubble: "you are no longer a member of this conversation" (`not_a_member`, `conversation_missing`, `http_403`, `http_404`), the archived-channel and device-limit texts, the missing-auditor text, "could not be delivered in time" (`expired`, rows of older apps only), "the attachment is no longer on the server, attach it again" (`media_expired`), otherwise "the server did not accept this message". No line for `media_cancelled` (the user did it) and `business_conversation_required` (has its own notice with an action). New strings `chatSendFailNotMember`, `chatSendFailRejected`, `chatSendFailExpired`, `chatSendFailMediaExpired` in all 19 languages. |
| D6 | A `sending` row younger than 2 minutes that no attempt of this process has seen fail may be a first send still running, so it is not taken over yet (unchanged), but it now gets its own timer for the moment it turns 2 minutes old instead of waiting for the next reconnect. |
| D7 | No duplicates: unchanged (R5). Same queue, same stored outbox, byte-identical envelopes, idempotent insert per recipient on the server. |
| D8 | Media whose upload finished but whose send did not: the server keeps the blob for its retention only (72 h by default), while D3 retries without limit. Before every attempt the sender looks at the `expiresAt` of the uploaded reference. With less than 1 h left (or already past) it uploads the file AGAIN from the local copy (new media id, new key), then seals the stored fan-out payload again for the same recipients with only its `media` object replaced. That is safe because nothing of the old envelopes was delivered; recipients only skip the unused message keys. When that is impossible the row fails for good with `media_expired` and nothing is sent: the local copy is gone (web after a reload), the outbox is a business or pre-fan-out one (no stored payload), or one leg of a split thread fan-out was already delivered (those devices hold the old reference, and the same message id again would be dropped as a duplicate). |

## Tests

- Server `FanoutHubTests`: only member with one device sends an empty fan-out (open and private channel, plain and silent; a bot in the space is not in the channel); only member with a companion gets `device_list_stale` for the empty call, the repaired call is queued for the companion, the companion's own send reaches the phone; an empty call with a non-empty required set and a non-member are still refused.
- Server `FanoutHubTests`: `Ping` answers, replays and stores nothing.
- App `test/features/spaces/channel_send_test.dart` (real pipeline: ChatController, MessageSender, FanoutSender, FakeMultiDeviceServer, inbox): alone with one device; phone + linked web both ways; thread reply alone; empty call answered stale and repaired; a server before A3; a seeded 1.2.0 `no_recipients` row in a channel goes out by itself, in a 1:1 chat it stays failed (D3a).
- Core `test/network/signalr_reconnect_test.dart`: delays, first connect, reset after a stable connection, `reconnectNow` (waiting, healthy with a `Ping`, dead socket, hub error), disconnect, refused connection, a connect that never completes (C2a) and dispose during it, a forced new token after a refusal, double close, bots (off), dispose.
- App `test/core/network/`: the app client reconnects and notifies; the network-change watcher; `signalr_netcore_transport_test.dart` runs the PRODUCTION transport against a local SignalR socket that drops the connection: the close is reported at once and the library does not negotiate again (C1).
- App `test/features/chat/auto_resend_test.dart`: new steps, sent after 60 days offline, an old `expired` row stays manual, media after the retention (same upload inside it; uploaded again and resealed after it; `media_expired` without a local copy), no timer offline and send on reconnect, failed message sent on the first connect after a restart, leftover timer, classification, reason texts. `send_failure_line_test.dart`: the line under the bubble.

## Limits

- Retries run only while the app runs. A closed or suspended app sends on its next start or return to the foreground; there is no background delivery.
- A hidden browser tab: browsers throttle its timers, so the reconnect loop can be late there; the tab reconnects at once when it becomes visible (C3).
- Native network changes are noticed by polling the addresses every 3 s, not by an OS callback, and internet that comes back WITHOUT an address change (a captive portal, an upstream outage) is not seen by the poll at all. Both cases are covered by the reconnect loop: while disconnected it tries at most every 5 s (C2), so the worst case is 5 s, not a wait for the user. A connectivity plugin (native code on five platforms that cannot be built or tested on the build host) was judged not worth those seconds.
- `media_expired` (D8) is the one case where an unsent message needs the user after a pure network outage: over the retention AND no way to upload again. On web the local copy does not survive a reload.
- The `...Silent` and plain empty fan-out are accepted alike (A3); nothing distinguishes them because nothing is stored.
- Bots (`calltype_bot`) have no local `no_recipients` check: a bot that is the only member of a group already makes the empty call, which the server now accepts (A3). They do not have the A4 reading of an old server's refusal; not needed, bots and server ship from the same release.
- iOS, Android, Windows and web builds were not run for this change on the build host (tests only); see `docs/acceptance/send-reliability.md` for the manual scenarios.
