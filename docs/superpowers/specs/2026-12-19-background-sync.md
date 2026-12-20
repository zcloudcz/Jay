# Background message sync (Jay 1.8.0)

Status: implemented on `feat/bg-sync` (server, core, app, Android entry, iOS glue). iOS native part
and every phone scenario are NOT verified yet, see section 9 and
`docs/acceptance/background-sync.md`.

Owner requirement (2026-12-19): messages must sync in the background, not only when the app is
opened. Before 1.8.0 the server sent a visible generic push and the app fetched queued messages
only over its live hub connection.

## 1. Decisions

| # | Decision | Why |
|---|----------|-----|
| D1 | The FCM message stays visible (`notification` + `data`, high priority). A chat message gains the constant `android.notification.proxy: "DENY"`, and the app's manifest turns notification delegation off. | Android shows the generic "New message" itself and hands the same message to the app's background handler. If the app's code never runs (battery manager, crash), the user still gets the notification. Without DENY, Google Play services may show the notification on the app's behalf WITHOUT starting the app: nothing is synced after a swipe-away or a reboot. With DENY the app's own FCM SDK shows it, which starts the handler. |
| D2 | The background fetch uses two REST endpoints, never a hub connection. | A hub connection makes the device "online": it would take live messages and call offers away from push and ring, and a socket that dies silently hides the next pushes. REST on an old server is a plain 404 and the feature switches itself off. |
| D3 | Identity-bound queue rows (space keys and other per-identity secrets) never leave through REST. | They may leave only under the device-list lock held from the membership check until the frame is sent (`MessengerHub.SendPendingAsync`). They are silent sends (no push) and arrive at the next hub connect. |
| D4 | One inbox path: `MessageInboxService.process`. | Hub stream and background sync share decrypt, ratchet transaction, dedup and acknowledgement rules. |
| D5 | Single writer across isolates: the UI isolate owns the inbox whenever it lives. | `MessageProcessingQueue` is per isolate; two isolates stepping one ratchet session break it. |
| D6 | iOS: `content-available: 1` on the visible alert, only for devices with capability `bgsync1`. | An older iOS app woken that way would notify twice and leave a socket behind. No migration needed. |
| D7 | With an app lock (PIN) a message notification names nobody and shows no text. | The lock screen must not show what the app hides. Applies in the foreground path too. |
| D8 | iOS push wake: fetch only, no local notification. | The APNs alert is on screen; iOS cannot remove it. |
| D9 | Nothing new goes to Apple/Google except the constant flag of D6. The sealed push gateway is not required. | B3. |

## 2. Server API

### GET /messages/pending?after=<cursor>&limit=<1..50>

Auth: device JWT (self only, the device comes from the token). Rate policy `api`.

200:
```json
{"messages":[{"cursor":"41","messageId":"<uuid>","senderId":"<uuid>","senderPrimaryId":"<uuid>",
  "encryptedBody":"<base64>","createdAt":"<iso>","groupId":"<uuid>|null"}],"more":false}
```
- Field names equal the hub's `ReceiveMessage`; `cursor` is opaque (the queue row id).
- Order: row id (insertion order). `after` skips everything up to that cursor, also rows the
  client could not process, so a failing message cannot make a page return itself for ever.
- Only unacknowledged, unexpired rows of the caller with `BoundIdentityId` null (D3).
- A page holds at most `limit` rows (default 50) and about 4 MiB of ciphertext, always at least
  one row; `more` is true when it was cut.
- Read only: nothing is deleted, the device does not become online, no push is skipped.
- 400 `invalid_request` (limit, cursor), 401 without auth.

### POST /messages/ack

Body `{"items":[{"senderId":"<uuid>","messageId":"<uuid>"}]}`, 1..100 items. 204. Same effect as
the hub's `AcknowledgeMessage` per item (ciphertext emptied, receipt kept until TTL), idempotent,
scoped to the caller. 400 `invalid_request`, 401.

### APNs body

For `message` / `group_message` to a device whose `Capabilities` contain `bgsync1`:
`aps` gains `"content-available": 1` after `mutable-content`. Push type stays `alert`, priority 10,
alert, sound, `thread-id` unchanged. Never for `incoming_call` or `channel_post`. Web Push, FCM
ring and VoIP bodies are unchanged byte for byte.

### FCM body

For `message` / `group_message`: `android.notification` gains `"proxy": "DENY"` after
`channel_id` (D1), on the direct path and through the gateway (`PushPayloads.AndroidNotification`
builds both). `incoming_call` and `channel_post` are unchanged byte for byte. The value is a
constant; nothing about the message reaches Google with it. The app says the same for itself in
`AndroidManifest.xml` (`firebase_messaging_notification_delegation_enabled` = `false`), which
covers a server or gateway that does not send the field.

Gateway (`CallType.PushGateway`, not deployed): the API adds `"bg": true` to `POST /v1/push` for the
same case; the gateway adds the same flag to its APNs alert. Only a JSON boolean is accepted. An
older gateway ignores the field.

## 3. Client: sync run (`BackgroundSync`)

```
deadline = now + budget - reserve
loop:
  stop (incomplete) when deadline passed or the app asked for the inbox
  page = GET /messages/pending?after=cursor      404 -> unsupported; other error -> incomplete
  per message: stop check; cursor = message.cursor; outcome = inbox.process(message)
  POST /messages/ack for what the inbox committed
until !more
notification step, result
```
- Ordering is the inbox's: decrypt + rows + ratchet step in one transaction, then the
  acknowledgement. A kill between commit and acknowledgement is a redelivery, recognised by the
  row or the `control:` marker and acknowledged without decrypting. The budget is checked only
  between messages.
- A run ends `complete` only inside its budget: the notification of each message is waited for
  at most until the end of the budget (it goes on by itself, nobody reads its outcome), and a run
  whose last message, notification or acknowledgement passed the end of the budget is
  `incomplete`, so nothing is withdrawn after its time.
- A redelivered message (`duplicate`) is told to the notification step (`finish(redelivered:)`):
  the run that committed it may have died before it notified.
- A failing message stays queued (as over the hub) and makes the run `incomplete`.
- Budgets: Android 10 s with 2 s reserve; iOS 22 s (native completion at 25 s). The Android
  deadline is set ONCE, when the push handler starts: asking the UI isolate, reading the identity,
  opening the database and loading mutes all draw on it, and the sync gets what is left. The page
  fetch is cut at the deadline and the acknowledgement at the end of the budget (a lost
  acknowledgement is a redelivery); one headless HTTP exchange, the token exchange included, has
  5 s.
- One run at a time per isolate, and no wake is lost (`CoalescedWakes`): a push that arrives
  during a run gets ONE more run after it, because its message may have been queued after the
  running sync read its last page. Callers complete with the last run. The follow-up run carries
  the chats of ALL wakes that came meanwhile (`mergePushes`, `pushedConversations`), so each of
  their generic notifications is settled, not only the last one's.
- A run of the UI isolate has a DEADLINE set when its push arrived, not a fresh budget when it
  starts: what runs before it (parking the hub, loading mutes, a run that is still busy) draws on
  the same window.
- Token: the headless `AuthService` keeps its JWT in the secret store (`ct_auth_token_cache`,
  bound to the device id, next to the device secret that mints it), so a burst of pushes spends
  one `POST /auth/token` and not one per wake (the `auth` policy allows 10 a minute per address).
  The running app does not read or write it.

## 4. Single writer (`InboxOwnership`)

Named ports in `IsolateNameServer`: `jay.inbox.ui`, `jay.inbox.bg`.

- App start (Android), BEFORE the database is opened: registers `jay.inbox.ui`; if `jay.inbox.bg` is
  registered it sends `yield` and waits for `released` (at most 15 s = the run's one deadline plus
  a margin, then the registration is removed). A run that was only slow sees the removed (or
  replaced) registration at its next message and stops like after a `yield`.
- Push handler: sends `sync` to `jay.inbox.ui`. The UI answers `accepted` from its port handler at
  once, runs the same `BackgroundSync` with ITS inbox and queue and answers `done`; the handler
  only waits. A UI that accepted is never taken over.
- No answer within 2 s (no UI isolate, or a dead port of a destroyed engine): the handler registers
  `jay.inbox.bg`, looks for a UI port once more (start race), then works itself. It stops between
  messages when asked to yield, closes its database, then sends `released`.
- The database is opened per isolate; the rules above keep the two connections from working at the
  same time.

Limit (known finding K1): a UI isolate that is alive but blocked for more than 2 s while a push
arrives. The inbox transaction and redelivery rules keep received messages safe; a send in flight
at that moment could lose a ratchet step.

## 5. Headless start (Android background isolate)

Entry: the existing top-level `ringPushBackgroundHandler` (same callback handle, so it works after
an update and after a reboot before the app was opened). `message` / `group_message` (v1, or v2
after `PushDataDecoder`) start a sync, everything else goes to the ring handler as before.

Fail closed: device id, device secret and the identity key pair are read first
(`KeyManager.hasIdentityKeyPair`, no get-or-create); anything missing or an unreadable secret store
ends the run before the database is opened. None of the app start's cleanup branches run here, and
`AuthService` gets no `onCredentialsRejected`.

Composition: same classes as the app (`SessionManager` on `DriftProtocolStore`, `DeviceDirectory`,
`MessageInboxService`, `SpaceControlQueue` with the identity-key seal, `BotDelegationStateQueue`,
`ThreadRoster`, an explicit `MediaService`). The queues have no handler here: key and delegation
messages are stored in the inbox transaction and wait for the app.

Own-device control messages (`contact-sync-request`, `history-transfer`, `history-transfer-done`)
are journaled in the inbox transaction (`backup_state` key `owncontrol:<messageId>`). A listener
takes them at once (row deleted); otherwise `replayOwnControls()` hands them over at the next app
start. Ephemeral history-transfer keys are never persisted: a transfer whose key is gone needs a
new pairing, as before.

Device-list changes: the headless `DeviceDirectory` runs with `journalChanges`. Every verified list
it stores (a contact linked or removed a device, this device was linked or removed, a new own
device) also writes the change to `backup_state` key `devicechange:<order>` IN the transaction that
stores the list (`{identityId, added, removed, firstList, at}`). Nothing listens to the directory's
`changes` in a push wake, and the app would later find the list unchanged. At its next start the
app replays the rows in order through the same handler as a live change
(`DeviceService.replayDeviceChanges`, after the consumers of the link events listen): the "added a
device" line in the chat (dated `at`, so it stands before the messages that followed), the
companion marker or wipe, keys for a new own device. A row is deleted after it was applied.

## 6. Notification rules

All through `NotificationService` (mute, own device, bot rules, previews, thread decision).

| Case | Result |
|------|--------|
| Sender (or 1:1 peer) who is no contact, e.g. met in a group | Named from the server's public profile (`GET /devices/{id}/profile`: display name, else handle), the lookup that already answers `isBot`; once per identity and run. A failed lookup names nobody and leaves the bot flag unknown (below). |
| Message stored, not muted | Local notification with sender and text, without sound in a push sync, headless or handed over (the generic one already alerted); the OS-posted generic one is cancelled at the END of a complete run (below), not per message. Android: id 0 and BOTH possible tags (`serverPushTags`): the conversation id (direct FCM) and the collapse value `HMAC(pushKey, "collapse|" + id)` the sealed gateway uses. |
| Previews off | Chat name + generic text (as before). |
| Settings unreadable (secret store throws) | Fail closed. Headless: nothing is shown and the generic one stays. Running app: previews count as off. |
| App lock (PIN) set | "Jay" + generic text, no names. |
| Muted chat (`all`, or `bots` for a bot sender) | Stored, no notification. |
| Chat muted `bots`, sender neither a contact nor answered by the server (`GET /devices/{id}/profile` failed) | The bot flag is UNKNOWN (`contact().isBot == null`), never "not a bot": nothing with sender and text is shown, outcome `failed`, the generic one stays. Same in the running app. A reaction of such a sender is `failed` in a push sync (a bot's reaction never notifies), shown as before in the running app unless the chat is muted `bots`. |
| Reaction to my reply in a thread | Follows that thread, in a push sync and in the running app alike: the inbox reads the thread's `notify` with the reaction (`AppliedReaction.threadNotify`); `none`, or a thread whose row is unknown, shows nothing (`suppressed`); `default` and `all` show it (the author of the reply takes part) under the thread's tag (`threadRoot`), so a tap opens the thread and the open-thread rule applies. Chat mute, previews off and the app lock apply as for a thread message (generic text "New reply in a thread"). |
| Mutes: fresh `GET /mutes`, else snapshot `mutes:snapshot`, else UNKNOWN | Unknown = no notification with content at all; the generic one stays. |
| Thread reply | Only with a `show` decision of the inbox (tag per thread). |
| Run complete, nothing shown for the pushed chat (control message, unfollowed thread) | The generic notification of that chat is withdrawn. |
| Run incomplete, failed, out of budget, old server, platform refused a notification, or a notification that could not be built (a failed lookup: outcome `failed`) | The generic notification stays. |
| The queue held a redelivered message (committed by an earlier run, acknowledgement lost) | Every generic notification stays, headless and handed over: that run may have died before it showed the message, and this one shows nothing for a known row. |
| Thread read on another device (`read-state` v2 that leaves the thread read), or a chat deleted there | The inbox's `threadsReadElsewhere` names conversation and root; the headless run and the running app cancel that thread's notification (own tag `conversation#root`, which the conversation's cancel does not name). A `chat-deleted` names the root of every thread that lost a message (`ChatDeletion.threadRoots`); deleting a chat on this device does the same (`NotificationService.onConversationDeleted`). |
| Read or deleted on another device (control message in the run) | The headless run listens to the inbox's `readElsewhere` and removes the chat's LOCAL notification before it ends (`LocalNotifier.cancelLocal`): it acknowledges the control, so the app never sees it again. In order with the messages of the run: a later message of the same chat is shown after the removal. The GENERIC one is only named for the end of the run, like after a message shown: a read state for an older message may be followed by a newer message that fails or misses the budget, and the generic one is then its only alert. Same in a handed-over run. |
| Deleted for everyone (`delete` control), and nothing newer from somebody else was stored in the same chat or thread | The inbox's `previewsDeleted` names the conversation (and thread root); the headless run and the running app cancel the LOCAL notification of that target, whose text was the deleted message. Derived from the database (stored later = rowid), not from a record of what was shown: the notification usually comes from an earlier push wake. With a newer message the notification shows that one and stays. |
| Local notification shown, run NOT complete (a later message failed, out of budget) | The generic notification stays next to it: it is the only alert for what the run did not reach. |
| Hand-over with a mute cache that was never filled (offline start, failed `GET /mutes`) | `MuteController.ensureKnown` first: the server (3 s), else the snapshot. Still unknown: nothing is shown in this run, outcome `failed`, the generic one stays. An unfilled cache is never stored as a snapshot. |
| Sync run by the UI isolate (Android hand-over) | The app's ordinary listeners notify. The push's conversation id is handed over with it, and after a complete run the same withdrawal rule applies (`HandoverNotifications`): a message the listeners deliberately do not show (muted chat, unfollowed thread, reaction to somebody else's message) takes the generic one away. |
| iOS push wake | No local message notification (D8). |

Push sync mode: for the length of a headless or handed-over run the service is in
`replacingServerPush` mode, read when a message enters it: no sound, the generic notifications
collected instead of cancelled, unknown mutes show nothing. `settleServerPushes` ends it: after a
complete run with no `failed` outcome the generic notification goes for every chat a local one was
shown for and for every pushed chat; otherwise all of them stay.

Bounded end: the last step of a run (`finish`) waits for notification work still in hand only
until the run's deadline (at least 500 ms), then 500 ms more for the withdrawal itself. Work that
is later (a profile lookup, a platform call that does not answer) goes on by itself, still without
sound, withdraws nothing, and the generic notifications stay. The database is closed and the inbox
released without waiting for it.

Outcomes: `NotificationService.onMessage` / `onReaction` answer `shown`, `suppressed` (a rule
decided) or `failed` (nothing known) and the service keeps their history (`outcomeMark`,
`failedSince`, `settled`). Withdrawal needs a complete run with no `failed` outcome since it
began; a swallowed exception is never read as "nothing to show".

## 7. iOS

- Capability `bgsync1` is published by the iOS app only (full list at every start, so an older
  build withdraws it).
- `AppDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`: no channel
  (no engine) -> `.noData`; else channel method `backgroundPush`; answer `newData` / `noData` /
  `failed`; a 25 s timer completes when Dart did not; the handler is called exactly once; `super` is
  not called.
- Dart (`UiPushSync.onIosBackgroundPush`): resumed -> only a reconnect look; otherwise the hub is
  stopped until the app is resumed (never during a call), message notifications are suppressed,
  one sync runs. One deadline (22 s) from the moment the callback enters Dart: stopping the hub
  waits at most 3 s (`iosHubParkLimit`), then the sync goes on with what is left.
- "During a call" is `callHoldsHub`: a group call, or a 1:1 call that rings, connects or is
  connected. A finished 1:1 call rests in `ended` (never back in `idle`) and does not count:
  otherwise the first call of an app run would keep the hub from being parked for good, every
  later wake would leave a suspended socket "online" and the server would stop pushing.
- `UIBackgroundModes` already contains `remote-notification`; no entitlement exists for it.

## 8. Compatibility

| Combination | Behaviour |
|-------------|-----------|
| New server, old Android app | FCM body as before plus `proxy: DENY` on chat messages: the notification is shown by the app's SDK as before delegation existed; the old handler ignores message pushes. |
| New server, old iOS app | No capability, no `content-available`. |
| New Android app, old server | 404 on the first fetch: nothing written, generic notification stays. |
| New iOS app, old server | Capability ignored; no wake. |
| Sealed gateway on | v2 data decoded on the device first; `bg` passed through. |
| Bots, web, desktop | Untouched. |

Database: no server migration, no client `schemaVersion` bump. New local `backup_state` keys
`owncontrol:<messageId>`, `devicechange:<order>` and `mutes:snapshot`, never part of a backup (the export is a whitelist).
Deploy order: server first.

## 9. Call in progress (B5)

`ActiveCallController` (`features/calls/active_call.dart`, app-wide provider) is the state behind
the persistent "call in progress" bar. It reads ONLY `WebRTCManager` and `GroupCallManager`: no
chat row, no member profiles, no database, so it also holds after the chat was deleted or left and
after a failed members request, on every platform.

- `current`: kind (`direct` / `group`), id, `video`, `connected`, `route` (`/call/<id>`,
  `/group-call/<id>`); null without a call. An incoming call that still rings is not one (its ring
  screen owns accept and decline).
- Back on a running call screen minimizes the call and leaves its media active.
- While checking the lock or waiting for unlock, show only a generic call label and hang-up button. Returning to the call requires unlocking.
- `visibleOn(path)`: true on every screen except the call's own.
- `hangUp()`: ends whatever runs in both managers; they release microphone, camera and peer
  connections before the signalling, so a dead hub cannot keep media alive. Never throws.

The bar widget in the app shell renders this state (owner rule: Flutter UI by Codex).

## 10. Limits and what is unverified

- iOS, until a TestFlight build on a phone: the Swift callback compiles and is called exactly once;
  whether iOS starts the engine on a COLD background launch (expected: no, then `.noData`); locked
  phone (keychain items are `unlocked` only: a pre-key message or a token refresh fails closed and
  stays queued); iOS throttling (Low Power Mode, a force-quit app gets no wake).
- Android: not run on a phone yet (FCM delivery to the background isolate, plugin registration in
  the background engine, OEM battery managers). Settings > Force stop blocks FCM entirely.
  `proxy: DENY` and the manifest key are taken from the Firebase documentation; that they start
  the handler on a phone with delegation is acceptance scenarios 1 and 4.
- A run that is not complete leaves the generic notification NEXT to the local ones already shown
  (two for a chat until it is opened). The same after a redelivery: the generic one stays, and a
  message whose first run died between commit and notification is not shown with its text (it is
  in the chat and counted as unread).
- A notification whose message was EDITED keeps the old text until the next message; one that shows
  a reaction is withdrawn with the deleted message it stands next to (same tag).
- Device-change journal: a crash between applying a row and deleting it repeats one "added a
  device" line at the next start.
- A thread notification of a thread this device has no row for (a pending read marker) is not
  cancelled by a read elsewhere.
- Single writer by ports, not by an OS lock: an isolate that is blocked for longer than the bounded
  waits (UI 2 s to answer, background 15 s to release) can overlap with the other for the message
  in hand (K1). A slow run now stops at its next message, it does not keep going.
- The Android tag of a gateway push is computed (HMAC under the push key), not read from the push;
  a push key replaced between the push and the sync leaves the old generic notification.
- Bound key rows wait for the next hub connect (D3).
- `bot-run-state` handled without the app does not reach the in-memory run store.
- A future drift schema bump must keep the headless start from running the migration (today
  nothing is pending in 1.8.0).
- Known, older and unchanged: the conversation id is visible to Apple/Google on the direct push
  path; a dead socket keeps a device "online" for up to 30 s; the local database is not encrypted
  although the stack table says SQLCipher.
