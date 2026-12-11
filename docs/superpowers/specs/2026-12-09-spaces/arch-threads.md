# Epic B: threads (contract)

Status: spec, revised after the architecture review (see "Review log" in `README.md`). Requirement R1
(threads). Decisions D6, D7, D8, D28 in `README.md`. Server: NO change, no migration. Works in every group
conversation (space channels and standalone groups). Not in 1:1 chats and not in business conversations
in v1.

A thread is a side conversation that starts from one message of a group. Thread id = the id of that root
message. A thread has a title, a reply count, an archive flag, its own unread count and notification mode.
Bots keep a separate context per thread.

## 1. Wire shape

An additive top-level key `thread` on ordinary messages (`type: text`, including media, poll, file and form
messages that travel as `text`, and on `type: file`). Everything else in the payload is unchanged
(`docs/protocol/payloads.md`). Codec: `calltype_protocol/lib/messaging/thread.dart`.

```json
{"v":1,"id":"5e1f...","type":"text","body":"I will take the Android part.",
 "groupId":"91aa...","groupName":"release","createdAt":"2026-12-09T10:20:00.000Z",
 "replyTo":{"id":"3f0c...","senderId":"8a1d...","preview":"Who does the release?"},
 "thread":{"v":1,"root":"3f0c..."}}
```

Thread events are ordinary text messages with a readable body (the sender's language, `cs` or `en`, like
form fallbacks) and an `event`:

```json
{"v":1,"id":"77ab...","type":"text","body":"Vlákno: Release 1.1","groupId":"91aa...","groupName":"release",
 "createdAt":"2026-12-09T10:19:00.000Z",
 "replyTo":{"id":"3f0c...","senderId":"8a1d...","preview":"Who does the release?"},
 "thread":{"v":1,"root":"3f0c...","event":"start","title":"Release 1.1","seq":1}}
```

| Key | Rule |
|---|---|
| `v` | 1. Another value: the key is ignored (plain message). |
| `root` | Id of the root message, 1..64 characters, same conversation. |
| `event` | Optional: `start`, `rename`, `archive`, `unarchive`. Unknown value: the key is ignored. |
| `title` | Required for `start` and `rename`: 1..80 characters after trim. Forbidden otherwise (ignored). |
| `seq` | Required with `event`: integer 1..2147483646, a Lamport counter per thread (section 2). `start` always carries 1 (another value: the key is ignored). Missing or out of range: the `thread` key is ignored. Forbidden without `event`: a stray `seq` (or `title`) on a plain reply is ignored and the reply stays in the thread; senders never write it. |
| whole object | Compact JSON at most 512 bytes. |

Fallback bodies of events (old apps show them as text): `Vlákno: <title>` / `Thread: <title>`;
`Vlákno přejmenováno: <title>` / `Thread renamed: <title>`; `Vlákno archivováno` / `Thread archived`;
`Vlákno obnoveno` / `Thread reopened`.

Sender rules:
- Every thread message carries `replyTo`: the root for a plain reply, or the quoted message when the user
  replies to a message inside the thread. Old apps then show a reply quote.
- `mentions`, `actions`, `media`, `poll`, `form`, `forwarded`, `run`, `ask` combine with `thread` freely.
- Control messages (`reaction`, `edit`, `delete`, `pin`, `poll-vote`) carry NO `thread` key: they address a
  message id, and the target row knows its thread.
- An invalid `thread` object never drops the message: the message is stored as a main-timeline message.

Dart:

```dart
const maxThreadTitleLength = 80;
enum ThreadEvent { start, rename, archive, unarchive }
class ThreadRef {
  const ThreadRef({required this.root, this.event, this.title, this.seq});
  final String root; final ThreadEvent? event; final String? title; final int? seq;
  Map<String, dynamic> toJson();            // throws ArgumentError for a value a receiver would ignore
}
ThreadRef? parseThreadRef(Object? raw);      // never throws; null = no thread
String threadEventFallback(ThreadEvent event, String? title, {required String language}); // 'cs' | 'en'
```

Implemented in package S02 (`calltype_protocol/lib/messaging/thread.dart`): also `threadKey`,
`maxThreadSeq`, `maxThreadObjectBytes` (measured on the received object, unknown keys included) and
`threadEventMessageType = 'thread-event'`. `parseThreadRef` returns the TRIMMED title; `toJson` throws when
the value would not parse back to itself (so a sender must pass a trimmed title). Any language starting with
`cs` gets the Czech fallback, every other one English. `ReadStatePayload` v2 (section 4) is in
`read_state.dart`: `encode` writes `v: 1` byte for byte as before when `threadRoot` is null.

## 2. Receiver rules (app inbox and `calltype_bot`)

For a message with a valid `thread` in a group conversation (direct or business: key ignored):

1. Resolve the root: if a stored message with id `root` itself has `threadRootId`, use that (threads do
   not nest). The root does not have to be stored locally (late joiner, deleted history).
2. Store the message row with `threadRootId = root`. A message WITH `event` is stored with local type
   `thread-event` (a system line inside the thread: no unread, no notification, not a reply source, not
   searchable, exported as `text` with its body and `thread` key).
3. Ensure a `Threads` row `(conversationId, root)`, subject to the bound of section 7. When none exists it
   is created with: `title` = the event title for `start`, else the first 40 characters of
   `replyTo.preview` when `replyTo.id == root`, else empty (the UI shows a localized "Thread");
   `createdBy` = the sender identity for `start`, else null (unknown); `createdAt` = the message
   `createdAt` (display only).
4. Apply the event (tables below). A refused event leaves no system line: the row is deleted again and the
   message is acked (so a forged rename does not show).
5. Counters: `replyCount` + 1 and `lastActivityAt` for a non-event message; unread per section 4.

Thread state never depends on a clock. It is three registers, each ordered by a key that every device
computes identically, so any arrival order converges:

| Register | Value | Order key | Written by |
|---|---|---|---|
| Start | `createdBy`, and the title while the title register is empty | The SMALLEST message id among the accepted `start` events wins (ids compared as lower-case strings) | `start` |
| Title | `title` | Greatest `(seq, messageId)` wins, kept in `titleSeq`, `titleEventId` | `rename` |
| Archive | `archived` | Greatest `(seq, messageId)` wins, kept in `archiveSeq`, `archiveEventId` | `archive`, `unarchive` |

| Event | Who may send it | Effect |
|---|---|---|
| `start` | Any member | No row, or an implicit row (`createdBy == null`): fills `createdBy` and, when no `rename` was applied, `title`. A row that already has a creator: the start with the smaller message id wins; the winner's creator (and its title, when no `rename` was applied) replace the stored ones, and only the WINNER's system line is kept. The creator is thus neither "first to arrive" nor immutable: it is the deterministic winner, the same on every device. |
| `rename` | Thread creator or a group admin | Applied when its key is greater than the stored title key. |
| `archive` | Thread creator or a group admin | Applied when its key is greater than the stored archive key. |
| `unarchive` | Any member (as built, S10: a receiver cannot verify that the member's reply follows, and reopening is what any member achieves by replying anyway) | Applied when its key is greater than the stored archive key. |

- Sender side: `seq` of a new event = 1 + the greatest `seq` this device has applied for that thread in
  either register.
- A reply does not reopen a thread by itself (that rule needed clocks). A new client that sends into an
  archived thread sends `unarchive` first and then the reply: replying reopens, for every member. A reply
  from an old app or an old bot (no `unarchive`) leaves the thread archived; it is shown there and counts
  as unread.
- Replay: events are idempotent by message id; applying the same event twice, or after newer ones, changes
  nothing.
- A member could win the start register on purpose by choosing a small message id. The prize is the right
  to rename and archive one thread, and a group admin can always override it. Accepted and documented.

Authority: the sender is the authenticated identity, never a body field. "Group admin" = role `admin` in
`GET /groups/{id}/members`. The receiver uses its cached roster only when it was fetched less than 60
seconds ago and no `GroupChanged` or `SpaceChanged` (reason `members`) arrived since; otherwise it
refetches before it decides, for a positive answer as much as for a negative one. Residual, documented: an
event sent around the moment of a demotion may be applied by one device and refused by another; the next
valid event converges all devices (greatest key wins). Own copies (multi-device) apply the same rules under
the own identity.

Deleting the root message for everyone does not delete the thread: the root shows as deleted, the thread
stays. Deleting a chat locally deletes its threads.

## 3. Client storage (drift schema 11, package S07)

`Messages.threadRootId` (nullable text). New table `Threads`:

| Column | Type | Meaning |
|---|---|---|
| conversationId, rootId | text, PK | |
| title | text | May be empty |
| createdBy | text? | Identity id, null = implicit |
| createdAt | datetime | Display only |
| startEventId | text? | Message id of the winning `start` |
| titleSeq, titleEventId | int, text | Order key of the applied `rename` (0 and empty = none) |
| archived, archiveSeq, archiveEventId | bool, int, text | Archive register |
| provisional | bool | Root not stored locally and no `start` seen (section 7) |
| replyCount | int | Non-event, non-deleted thread messages |
| lastActivityAt | datetime? | |
| unreadCount | int | Section 4 |
| notify | text | `default`, `all`, `none` (local) |
| participating | bool | Section 4 |
| readUpTo | int ms | Highest read `createdAt` in this thread |

Backup and history transfer: `Threads` as an additive section `threads` (lenient import, keep the row with
the greater register keys), messages carry `thread: {v, root, event?, title?, seq?}`.

## 4. Unread, notifications, push

Participant of a thread (per identity): the root author, everyone who posted a non-event message in it,
everyone listed in `mentions` of a thread message, the creator. Every client derives the set from the
messages it has; `Threads.participating` is the local identity's flag. Participation is automatic, it is
not a setting; the user's setting is `notify`.

| Message | Conversation `unreadCount` | Thread `unreadCount` | `threadUnreadCount` of the conversation |
|---|---|---|---|
| Main timeline | +1 (as today) | | |
| Thread, receiver participates or `notify = all` | 0 | +1 | +1 |
| Thread, receiver does not participate, `notify = default` | 0 | +1 | 0 |
| Thread, `notify = none` | 0 | +1 | 0 |
| Own copy, `thread-event` | 0 | 0 | 0 |

Local notification (app running): shown for the cases that raise `threadUnreadCount`, never for
`notify = none`; conversation mute rules (`notificationSkip`) apply first. Notification tag = conversation
id + root id, so a thread collapses separately.

Push for offline devices (no server change): the sender splits the fan-out of a thread message into two
hub calls with the SAME `messageId` and the SAME declared recipient set:
`SendReliableGroupFanout` with the payloads of the devices of participants it knows (plus every identity in
this message's `mentions`), and `SendReliableGroupFanoutSilent` with the payloads of all other devices.
The hub checks completeness on the declared set and allows payloads to be split over calls
(`MessengerHub.cs` `FanoutAsync`), and inserts are idempotent per recipient.

- An EMPTY leg is skipped (the hub rejects a call without payloads): everybody is a participant = one loud
  call; nobody is = one silent call.
- Order: the silent call first, made without the client's loud fallback. Reason: a connection that has not
  yet learned that the server lacks the silent twin would otherwise send the loud leg, then repeat the quiet
  leg as a second normal call (two normal fan-outs). An unknown silent method queues nothing, so the client
  then sends the whole message as ONE normal fan-out. The hub recomputes the member devices on each call,
  so the second call can fail with `device_list_stale` after the first succeeded. Recovery: refresh the
  device lists, encrypt for the NEW complete set and send both legs again with the same message id; every
  device that was in a loud leg that already SUCCEEDED (an earlier attempt) moves to the silent leg of the
  retry (its envelope is stored, the insert is idempotent, and it must not be pushed twice). A device that
  left the group is simply no longer declared.
- Any other failure: the same split is retried with the same message id (automatic resend).
- A thread EVENT is sent silent to everybody.
- A server without the silent twin (an older self-hosted build): the message is sent as ONE normal
  fan-out. It then notifies like a main-timeline message; that cannot be narrowed without the silent call
  and is documented. The fallback never produces two copies.

Notification contract of v1 (stated in the UI data and in acceptance, not hidden):

| Situation | Behaviour |
|---|---|
| Device online | The local rules above decide exactly (`notify`, participation, mutes). |
| Offline participant with `notify = none` | Still gets the generic push "New message in a group": only the SENDER decides loud or silent, and it does not know the setting. After the app opens, that thread raises no badge. |
| Offline non-participant with `notify = all` | Gets no push (nobody knows the setting); the unread shows at the next connect. |
| Two threads of one channel | Their offline pushes share the provider collapse key of the conversation (the server knows no thread), so the second replaces the first. Local notifications collapse per thread. |

A per-thread push would need the server to learn thread ids or per-member thread settings. That is not
done in v1 (D8, metadata) and is listed as a later option that needs its own privacy review.

Reading: opening a thread sets `unreadCount = 0`, lowers the conversation's `threadUnreadCount`, and sends
an own-device `read-state` with `v: 2`:
`{"v":2,"conversationId":"<group id>","threadRoot":"<root id>","readUpTo":<ms>}`. Old own devices drop
`v: 2` silently (their decoder accepts only `v: 1`), so they never lower the wrong counter. `v: 1`
keeps meaning "main timeline". `ReadStatePayload` gains `threadRoot` (null for v1); `decode` accepts 1 and 2.
Rules for v2: `readUpTo` only grows (a late or replayed state with a lower or equal value changes nothing);
it never raises an unread count; a state for a thread the device does not know yet is kept as a pending
marker (at most 200 per conversation, oldest dropped) and applied when the thread row appears.

## 5. Bots

`calltype_bot`:

```dart
class BotThread { final String rootId; final String title; final bool startedByBot; final String? rootPreview; }
class BotMessage {
  ...existing...
  final BotThread? thread;             // null in the main timeline
  String get conversationKey;          // conversationId, or '<conversationId>#<rootId>' in a thread
}
Future<BotSentMessage> CallTypeBot.send({required String to, required String text, String? threadRoot, ...});
Future<BotSentMessage> CallTypeBot.startThread({required String groupId, required String rootMessageId,
    required String title, String language = 'en'});
```

- `BotMessage.reply`, `replyFile`, `sendForm`, progress edits and reactions stay in the thread of the
  incoming message (same `thread.root`, `replyTo` = the incoming message as today).
- The handler queue is keyed by `conversationKey`: threads of one channel run in parallel, one thread is
  serialized, within the budgets of section 7. Ack reactions unchanged.
- The runtime publishes the capability `threads1` (A20), so the app can tell a bot that keeps thread
  context from an old one that answers in the main timeline.
- Addressing: the existing rules (mention, reply to the bot, `replyWithoutMention`). In addition, in a BOT
  THREAD (the root message was sent by this bot, or the root message addressed this bot) every message of
  a human whom the bridge admits counts as addressed. Other bots still need a mention and pass bot talk.
- Thread events are never handed to handlers and never become context.
- Context (`botsReadAll`): a context message keeps its `conversationKey`, so thread chatter is context of
  that thread only.
- Bot store: thread rows are not needed. The runtime keeps `thread-root:<conversationId>:<rootId>` in
  `backupState` only for bot threads (value `{title, startedByBot}`), so a restart keeps the bot thread rule.

Bridges:

| Bridge | Per-thread context |
|---|---|
| `llm_bridge` | `HistoryStore` keys use `conversationKey` (`history:<conversationId>#<rootId>`, same for `summary:`). The first turn of a thread gets one framed line `[Thread "<title>" started from: "<root preview>"]`. Group topic and canvas apply in threads too. `/new` clears only the current key. |
| `hermes_bridge` | Session `calltype-<conversationId>-t-<rootId>` (main timeline keeps `calltype-<conversationId>`). Topic announcer and context buffer are keyed by `conversationKey`. |
| `a2a_bridge` | State map keyed by `conversationKey` (own `contextId` and open `taskId` per thread). |
| `jay_archiver` | Unchanged: business groups have no threads; the extra key is ignored. |

## 6. Data for the UI and user actions

Data: per conversation the list of threads (title, root preview, creator, reply count, last activity,
archived, unread, participating, notify, provisional), per message whether it is a thread root (with its
thread summary) and its `threadRootId`, thread messages in order including `thread-event` lines,
`threadUnreadCount` per conversation and per space, permission flags `canRename`, `canArchive`, whether a
bot in the conversation has `threads1`, and the fixed notification limits of section 4 (so the UI can say
that "all replies" gives no push while offline before the user has posted).

Actions: start a thread from a message (title), reply in a thread (reopens an archived one), reply in a
thread quoting a message, rename, archive, reopen, set notify mode (`default`, `all`, `none`), mark read,
open the root in the main timeline.
Services: `ThreadService` (app-wide, like `GroupTopicService`): `start`, `rename`, `setArchived`,
`setNotify`, `markRead`; `ChatController` gains a thread scope (`threadRootId`) for sending.

## 7. Limits and failure modes

- Title 80 characters; no nesting.
- Thread state is clock-free (section 2). A device that missed the `start` (joined later) has an implicit
  thread with a derived title until the next `start` or `rename` it receives.
- Two clients starting a thread on the same root at once converge on the start with the smaller id.
- A non-member cannot inject: thread messages are group messages (hub membership check).
- Old bots answer in the main timeline (no `thread` on their reply). The app shows such an answer in the
  main timeline; nothing is lost.

Bounds on thread keys (any admitted member can name a root that nobody has seen):

| Where | Bound |
|---|---|
| App, root reference | A root is AUTHENTIC when a message with that id is stored in this conversation. Otherwise the thread row is `provisional`. |
| App, provisional rows | At most 200 per conversation. Beyond that, a message for a new unknown root gets no thread row and is stored WITHOUT `threadRootId` (as built, S10: one rule for every query, `threadRootId != null` exactly when the message is in a thread row, so it can never count in both timelines or in none): it shows in the main timeline as a reply and counts there. A `start` is not bounded (it makes the row non-provisional). A provisional row becomes normal when its root or a `start` arrives. |
| Bot runtime, concurrency | `BOT_MAX_PARALLEL_RUNS` (default 4 per bot identity) and `BOT_MAX_PARALLEL_RUNS_PER_GROUP` (default 2) cap provider concurrency across ALL conversation keys, whatever the access policy (owners, members, public). Further addressed messages wait in their key's queue; the queue rules and feedback of epic E apply. |
| Bot runtime, context keys | At most `BOT_MAX_THREAD_KEYS_PER_GROUP` (default 50) thread keys with stored history or a provider session per group; the least recently used idle key is dropped (the next message of that thread starts fresh). |
| Bot runtime, unknown roots | A thread key is created only by a message that ADDRESSES the bot. Context-only chatter (`botsReadAll`) of a thread the bot has no key for is not stored under any key, so unseen roots cannot grow state. |

### As built (package S10, app state)

- Registers are recomputed from a per-thread event log (`BackupState`
  `threadstate:<conversationId>:<rootId>` = `{events, mentioned}`, at most
  100 events, the effective ones kept). WHY: the creator is the winner of
  the start register and can change when a smaller `start` arrives late;
  applying a creator's rename in place could then never converge with a
  device that saw the winning start first. Each event records whether its
  sender was a group admin when it arrived (the documented demotion
  residual); the creator authority is evaluated against the current
  winner. Refused events stay in the log (no line), so a later winner
  change can make them effective. System lines are exactly the winning
  start and every authorized rename / archive / unarchive.
- Receiver: `features/threads/thread_inbox.dart` (`ThreadInbox.place`
  before the row is stored, `afterReply` after it); an event is only an
  event on a plain `text` message. Every event message gets a `control:`
  marker (replay is a no-op even when it left no line).
- Sender: `MessageSender` adds `thread` and, when the row quotes nothing,
  `replyTo` = the root; an own reply counts in its own thread when its
  outbox is written; a reply into an archived thread sends `unarchive`
  first in the same attempt (its failure fails the reply too; both are
  resent). The outbox carries `split: {loud: [identity], done: [device]}`;
  `done` is persisted after a successful loud leg, so an automatic resend
  never pushes a device twice either. Core: `SignalRClient.sendGroupFanoutPart`
  (same hub method and argument shape, declared full set) and
  `silentUnsupported`. A server found WITHOUT the silent twin at the second
  leg of the first message on a connection gets that message as two plain
  calls (every device stored and pushed once, i.e. one normal fan-out in
  effect); later messages go as one call.
- Unread: `threadUnreadCount` is recomputed as the sum of thread unread
  counts that count toward the badge (participating or `all`, never
  `none`). A thread message whose `createdAt` is not after the thread's
  `readUpTo` (an own device read it already) raises nothing.
- Read state v2: pending markers in `threadread:<conversationId>` (one JSON
  object per conversation, insertion ordered, at most 200). `v: 1` now
  counts and picks the newest message in the main timeline only.
- Notification decision: `ThreadNotificationDecision` (show or skip
  reason, tag `<conversationId>#<rootId>`, offline limit) per stored thread
  message, `MessageInboxService.threadDecisionOf(id)`;
  `NotificationService.onMessage(message, thread:)` shows a thread message
  only when the decision says so and never a `thread-event` line. Texts and
  tap targets are S12.
- Data and actions: `ThreadService` (`start`, `rename`, `setArchived`,
  `setNotify`, `markRead`, `threads`/`watchThreads`, `thread`,
  `watchMessages`, `permissions`, `threadAwareBots`, `offlinePushLimits`),
  `ChatController(threadRootId:, threads:)` for the thread scope (the main
  timeline never lists thread messages).
- Backup: top-level `threads` = `[{conversationId, rootId, title,
  createdBy, createdAt, provisional, notify, participating,
  lastActivityAt, readUpTo, log}]`; unread counts are not exported. Import
  unites logs, recomputes, keeps the local `notify`, and gives every
  restored thread message a row even when the section is missing.

### As built (package S17, bot runtime)

- `BotMessage.thread` (`BotThread`), `conversationKey`, `freshConversationKey` (the message created the key),
  `addressedByThread`; `CallTypeBot.send(threadRoot:)`, `startThread`, `threadKeys(groupId)`,
  `onConversationKeyDropped(callback)` (a bridge deletes history or session of a dropped key), `runLoad`.
- Bot thread roots: the runtime never stores messages, so "the root was sent by this bot or addressed it" is
  answered from its own records only (never from the sender's `replyTo` claim): `thread-cand:<conversationId>:<id>`
  in `backupState` for every main-timeline group message the bot sent and every addressed one it handled (newest
  500 kept), and `thread-root:<conversationId>:<rootId>` = `{title, startedByBot, createdBy?, rootSender?,
  rootPreview?}` once such a thread is seen or started. Nested roots are not resolved (no message rows).
- Events: never a handler or context. A `start` sets the title of a bot thread that has none; a `rename` is applied
  only from the recorded starter (the bot tracks neither group admins nor the start register); `archive` and
  `unarchive` are ignored (a bot reply into an archived thread stays an "old bot" reply, section 2).
- Bot replies in a thread go out as ONE normal fan-out (no participant split: the bot does not track
  participation), so offline members are pushed as for a main-timeline message; `start` is sent silent.
  `send(threadRoot:)` quotes the root only when the bot recorded its author.
- Queues: an unaddressed thread message is triaged in the conversation's MAIN queue unless its thread already has a
  key or is a bot thread, so unknown roots never get a queue entry; a turn decided there is moved to its key's
  queue. `replyWithoutMention` counts as addressing (it may create keys, bounded by the key limit).
- Budgets: a turn takes its run slot after the receipt reaction and before typing/handler (button presses too;
  form-answer handlers and context handlers are not budgeted). Waiters are served in order, but a waiter of a full
  group does not block another group. Thread keys per group persist in `thread-keys:<groupId>` (LRU order).

### As built (package S18, bridges)

- `llm_bridge`: history and summary per conversation key as specified; the thread line is
  `[Thread "<title>" started from: "<root preview>"]` with missing parts left out (`[Thread]` when neither is known),
  written only when the key has no history and no summary, and kept in the history. A key the runtime drops
  (`onConversationKeyDropped`) loses its history and summary. Context messages (`botsReadAll`) go to their key.
- `hermes_bridge`: session `calltype-<conversationId>-t-<rootId>`, characters outside `[A-Za-z0-9-]` in the root id
  replaced by `_`. Directive hints, the context announcer and the context buffer are per key. A dropped key deletes
  its Hermes session (`DELETE /api/sessions/{id}`, which the Hermes API server has; a 404 is fine).
- `a2a_bridge`: state file keyed by conversation key; a dropped key is reset.
- Not threaded: answers to forms (`BotFormResponse` carries no thread) run in the main-timeline key, and Hermes
  reaction turns use the main session.
- `jay_archiver`: a test pins that `thread`, `ask`, `run` and `mentions` keys change nothing in the archived
  metadata (kind, size, hash) and never reach the log.

## 8. Tests

Unit (`calltype_protocol`): `parseThreadRef` valid and invalid (wrong `v`, missing root, unknown event,
title too long, event without title, title without event, event without `seq`, `seq` out of range, `seq`
without event, oversize, non-map); `toJson` round trip; fallback texts; `ReadStatePayload` v1 and v2.

App: inbox apply table of section 2 (start, duplicate start, competing starts in every arrival order,
rename by creator, by admin, by a plain member (refused, line dropped), every permutation of archive,
unarchive, rename and reply over three devices converging, reply into an archived thread with and without
`unarchive`, demotion between send and receive (roster refetch), nested root resolution, unknown root and
the provisional bound, direct chat ignores the key, business ignores the key); unread table of section 4;
notification skip; split fan-out (participants loud, others silent, same message id; empty loud leg; empty
silent leg; membership change between the legs: no double push, no lost device; server without the silent
twin: one call, no duplicate); read-state v2 to own devices (late replay, unknown thread, never raises
unread); backup round trip; old-app fixture: a payload with `thread` is stored as a plain message by the
frozen 1.0.0 build 10 receiver (package S03).

Push (server integration with the fake providers, two threads in one channel, old and new recipients
mixed): the loud leg pushes only its devices, the silent leg none, the collapse key is the conversation's
(pins the documented limit).

Bots: `conversationKey`, per-thread queue runs in parallel up to the configured budget (with a small
budget the third thread waits), repeated unknown roots create no state, least recently used key
eviction, reply stays in the thread, bot thread rule, events not handed over, per-thread history in
`llm_bridge`, session name in `hermes_bridge`, state key in `a2a_bridge`, old runtime fixture ignores the
key.

Flow (`FakeMultiDeviceServer`): three members and a bot; start, reply, rename, archive across devices and
a companion; a member who joins later sees an implicit thread on the next reply.

## 9. Acceptance criteria

- AC-B1: A message with a valid `thread` key is stored with `threadRootId` and does not raise the
  conversation's main unread count.
- AC-B2: An old app (frozen 1.0.0 build 10 receiver) stores a thread reply and a thread event as normal
  text messages and acks them.
- AC-B3: `rename` and `archive` from a member who is neither the creator nor a group admin change nothing
  and leave no system line.
- AC-B4: Two `start` events for one root converge to the same title and creator on every device,
  whatever the arrival order, and so does every permutation of `rename`, `archive` and `unarchive` events
  (no clock is read).
- AC-B5: A reply sent by a new client into an archived thread is preceded by `unarchive` and reopens the
  thread on every device; a reply from an old client or old bot leaves it archived and still counts as
  unread.
- AC-B6: For a thread message the sender calls the loud fan-out only for devices of participants and
  mentioned identities and the silent fan-out for all other declared devices, with one message id, and
  never sends an empty call.
- AC-B7: Opening a thread on one device clears its unread on the user's other new devices (`read-state`
  v2) and changes nothing on an old device.
- AC-B8: A bot answers inside the thread it was asked in, and two threads of one channel are handled
  concurrently with separate histories (`llm_bridge`) and separate sessions (`hermes_bridge`).
- AC-B9: In a thread whose root addressed the bot, a human's follow-up without a mention starts a turn;
  another bot's follow-up does not.
- AC-B10: The server sees no thread field: hub arguments and stored rows are identical in shape to a
  normal group message (test compares the captured calls).
- AC-B11: The offline push limits of section 4 hold exactly as stated (a participant with `notify = none`
  is pushed, a non-participant with `notify = all` is not, two threads share one collapse key), and the
  app data exposes them so the UI can say so.
- AC-B12: When the membership changes between the two legs of a split fan-out, every current device gets
  the message once and no device is pushed twice.
- AC-B13: With `BOT_MAX_PARALLEL_RUNS_PER_GROUP=2` a third thread's turn waits; one thousand messages that
  name different unknown roots without addressing the bot create no queue, history or session.
