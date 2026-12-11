# Epic E: steering and per-message model choice (contract)

Status: spec, revised after the architecture review (see "Review log" in `README.md`). Requirement R4.
Decisions D15, D16, D31 in `README.md`. Depends on epic C for the scopes `steer` and `model` (in mode
`legacy` the owners have both).

1. A message sent while the bot works on the same conversation (or thread) is delivered into the running
   task when the provider can take it; otherwise it is queued and the sender sees that.
2. The sender may choose a model and an effort for ONE message, from options the bot advertises.

## 1. Today (verified)

- One handler queue per conversation, chained futures: a message during a turn waits silently
  (`calltype_bot.dart:652-654,1875-1885`). Button presses (`onAction`) run outside the queue (`:929-935`).
- Feedback: receipt reaction and final reaction (spec `2026-11-11-bot-ack-reactions.md`), typing every
  4 s, a progress message that is edited.
- No cancel command. Timeouts only. A CLI process is killed when the bridge cancels the stream
  (`cli_providers.dart:140-157`).
- Model and effort are static configuration (`LLM_MODEL`, `LLM_EFFORT`, `config.dart:317-335`); effort is
  not passed to a CLI. No advertised options, no `/model`.

## 2. Wire shapes

### 2.1 `run` key (additive, on `type: text` messages addressed to a bot)

Codec: `calltype_protocol/lib/messaging/run_options.dart`.

```json
{"v":1,"id":"...","type":"text","body":"@Builder also update the changelog","groupId":"91aa...",
 "mentions":["77f0..."],
 "run":{"v":1,"bot":"77f0...","model":"opus","effort":"high","mode":"steer","runId":"r8fk2m1q"}}
```

| Key | Rule |
|---|---|
| `v` | 1; another value: the key is ignored. |
| `bot` | Identity id of the bot the options are for (a group may have several bots). Required. Other bots ignore the key. |
| `model` | Optional, `^[A-Za-z0-9_.:-]{1,64}$`, an `id` from the bot's advertised models. |
| `effort` | Optional, `^[a-z0-9_-]{1,16}$`, from the advertised efforts. |
| `mode` | Optional: `steer` (default), `queue`, `interrupt`. Only matters while the bot is busy. |
| `runId` | Optional, `^[a-z0-9]{8,16}$`: the run this control is meant for (from the run state, 2.3). A `steer` or `interrupt` with a `runId` acts ONLY on that run; when another run is current, the message is an ordinary new message (result reason `stale_run`). A late or delayed control can therefore never hit a successor run. |
| whole object | Compact JSON at most 512 bytes. Invalid object: ignored, the message is a normal message. |

```dart
enum RunMode { steer, queue, interrupt }
class RunRequest { const RunRequest({required this.bot, this.model, this.effort, this.mode, this.runId});
  final String bot; final String? model, effort, runId; final RunMode? mode; Map<String, dynamic> toJson(); }
RunRequest? parseRunRequest(Object? raw);   // never throws
```

Old bots ignore the key (they answer with their default model). Old apps never send it. People and
non-addressed bots ignore it. It is inside the E2E payload: the server does not see it.

### 2.2 Advertised options (server, public plaintext like the command menu)

Migration `AddBotRunOptions` (additive): `Devices.BotRunOptionsJson text NULL`.

- `PUT /devices/{id}/bot-run-options` (self, bot only: 403, 403 `not_a_bot`; rate `api`). Body:

```json
{"models":[{"id":"sonnet","label":"Sonnet (fast)"},{"id":"opus","label":"Opus (thorough)"}],
 "efforts":["low","medium","high"],
 "defaultModel":"sonnet","defaultEffort":"low",
 "steer":"native","stop":true,
 "data":{"processing":"remote","retention":"session"}}
```

  `models` 0..20 (ids unique, pattern above, label 1..40); `efforts` 0..6 distinct (one list per bot, not
  per model); defaults must be listed when present; `steer` one of `native`, `restart`, `queue`; `stop`
  bool; `data` optional, the operator's own declaration for the `ask:` disclosure of epic F: `processing`
  = `local`, `remote` or `unknown`, `retention` = `none`, `session`, `stored` or `unknown` (both required
  when `data` is present). `steer` and `stop` are optional and default to `queue` and `false` (the
  conservative promise). A body with no models, no efforts, no defaults and none of `steer`, `stop`, `data`
  (for example `{}`) = clear: the column is set to null and GET shows `run: null` (S06: a bot with no model
  choice can still advertise `steer`/`stop`, so only a fully empty body clears). 400
  `invalid_bot_run_options` (also for a wrongly typed field). 200 the stored object.
- `GET /devices/{id}/bot-commands` gains an additive `run` field with that object (or `null`). No separate
  GET, so the app's existing 10 minute cache (`BotCommandsCache`) covers both with one request.
- `calltype_core`: `BotRunOptions` DTO in `bot_dtos.dart`, `ApiClient.setBotRunOptions` (null clears),
  `ApiClient.getBotMenu` returns `BotMenu {commands, run}`; `getBotCommands` keeps returning the plain list
  (S06: a new method instead of a changed return type, so existing callers and generated mocks stay
  untouched).
- `calltype_bot`: `CallTypeBot.setRunOptions(BotRunOptions?)`; a 404 from an old server is logged and
  ignored.

The options are plain public data set by the operator: not signed, visible to every device that knows the
bot and to the server (README metadata table).

### 2.3 Run state (authoritative feedback, independent of reactions)

Reactions are a preference (`ACK_REACTIONS=off`), exist only on the user's own message and can be missed.
The state of a run therefore has its own bounded contract. Codec:
`calltype_protocol/lib/messaging/run_state.dart`. Both types are single-device silent sends
(`SendReliableMessageSilent`) to devices with the capability `runs1` only (the pattern of space key
messages, so an old app never receives an unknown type); the bot runtime publishes `runs1` too, which is
how the app knows it will get them.

`type: "bot-run-state"` (bot to app):

```json
{"v":1,"bot":"77f0...","conversation":"91aa...","threadRoot":null,"seq":12,"at":1765270805000,
 "run":{"id":"r8fk2m1q","state":"running","initiator":"8a1d...","startedAt":1765270790000,
        "steer":"native","outcome":null,"sideEffects":null},
 "queued":2,
 "results":[{"messageId":"5e1f...","outcome":"queued","reason":null,"position":2}],
 "you":{"chat":true,"steer":false,"stop":false,"model":true,"models":["sonnet"]}}
```

| Key | Rule |
|---|---|
| `conversation`, `threadRoot` | The conversation key the state is about (the peer for 1:1). |
| `seq`, `at` | `seq` grows per bot device and conversation key; the app keeps only the highest. `at` = the bot's clock. |
| `run` | `null` = idle. `state`: `running`, `stopping`, `ended`. For `ended`: `outcome` = `done`, `failed`, `stopped`, `stop_failed` (the backend did not stop within the timeout), `detached` (the bridge stopped listening, the backend may continue), and `sideEffects` = `none`, `some`, `unknown` (section 3.6). `steer` = what a steer would do NOW (`native`, `restart`, `queue`). |
| `queued` | Number of messages waiting for this key. |
| `results` | Only the RECIPIENT's own messages: `outcome` = `started`, `steered`, `restarted`, `queued` (with `position`), `interrupted`, `done`, `refused`, `dropped`; `reason` for the last two and for a control that did not apply: `queue_full`, `not_allowed`, `left_conversation`, `stale_run`, `already_ended`, `model_not_allowed`, `unknown_model`. At most 10 entries. |
| `you` | The recipient's own effective rights for this bot in this conversation now: may start turns, steer others' runs, stop the current run, choose a model (and which). This is the only way a non-owner learns its rights before sending. |
| whole body | At most 4 KiB. |

Who gets it: the capable devices of the run's initiator, of every identity with a message steered into or
queued behind the run, and of everybody who sent a query for that key in the last 15 minutes; at most 20
identities per key (initiator and queued senders first). When: at every transition (run started, a message
steered or queued or refused, stopping, ended, queue changed), coalesced to at most one message per second
per device. Nothing is sent to anybody else, and nothing in groups by fan-out.

Codec details fixed by package S02 (`run_state.dart`): `bot` and `conversation` are lower-case UUIDs,
`threadRoot` and `messageId` 1..64 characters, `seq` >= 1, `queued` and `position` 0..1000 (`position`
required for `queued`), `run.id` follows the `runId` pattern, `outcome` and `sideEffects` are required for
`ended` and ignored otherwise. A `results` entry with an outcome the receiver does not know (a newer bot) is
SKIPPED instead of dropping the whole state; `reason` is any code `^[a-z_]{1,32}$` (the known ones are in
`BotRunReason`), so a newer code reaches the app as text. `you.models` absent = every advertised model. The
enum `SteerSupport` lives in `calltype_protocol` (`run_state.dart`); `calltype_bot` reuses it for
`RunControl` instead of declaring its own.

`type: "bot-run-query"` (app to bot): `{"v":1,"conversation":"91aa...","threadRoot":null}` (at most 512 bytes). The bot answers
the sending device with the current state (also when idle: it carries `you`). At most 6 answers per
identity per minute; a sender the bot would not admit gets no answer. Used when a chat with a `runs1` bot
is opened and after a reconnect.

Freshness on the app: a state with `run.state != ended` and no update for 15 minutes is `stale` (shown as
unknown, a query is sent). Both types are control types in the app (no row, no unread, no notification).

## 3. Bot runtime

### 3.1 API (`calltype_bot`)

```dart
enum SteerSupport { native, restart, queue }
enum BusyOutcome { steered, restarted, queued, interrupted, refused }

/// Registered by a bridge when a turn starts; unregistered when it ends.
class RunHandle {
  String get id;                          // random, used in button ids, the run state and run tokens
  String get conversationKey;             // thread-aware (epic B)
  String get initiatorId;                 // identity that started the run
  RunAuthority get authority;             // section 3.6
  DateTime get startedAt;
  bool get hasSideEffects;                // a reply was sent or an action ran
}
class RunControl {
  RunControl({required SteerSupport support,
              Future<bool> Function(BotMessage message)? inject,   // native: true = accepted by the provider
              required Future<void> Function() cancel});
}
RunHandle BotMessage.beginRun(RunControl control);   // called by the bridge handler; ended by the runtime
Future<void> onMessage(handler, {..., BusyPolicy busy = const BusyPolicy()});
class BusyPolicy { final int maxQueued; /* default 10 */ final bool enabled; /* default true */ }
```

The runtime decides about a message that arrives for a `conversationKey` with a registered `RunHandle`
OUTSIDE the conversation queue (the same mechanism as `onAction`), after the normal admission and
addressing checks. A message for a key without a run goes into the queue as today.

### 3.2 State machine (per `conversationKey`)

```
IDLE --message M1--> RUNNING(run R, initiator = sender of M1, authority of 3.6)
RUNNING + message M2 (admitted, addressed):
  M2.run.runId present and != R.id  -> M2 is an ordinary message: go to 4 (reason stale_run)
  requested mode = M2.run.mode ?? steer
  may control = sender(M2) == R.initiator,
                or sender has scope `steer` AND passes the authority rule of 3.6
  1. mode interrupt and may control:
        cancel R -> R ends (final reaction of M1 = 🛑) -> M2 starts a new run        => interrupted
  2. mode steer and may control:
        support native  -> inject(M2): true                                           => steered
                           false (provider refused, run is ending)                    => go to 4
        support restart -> if sender(M2) == R.initiator and !R.hasSideEffects:
                           cancel R, start a new run whose input is M1 + M2
                           (both in history, one answer)                              => restarted
                           else                                                       => go to 4
        support queue                                                                 => go to 4
  3. mode steer or interrupt without permission                                       => go to 4
  4. queue: FIFO per key, max BusyPolicy.maxQueued                                    => queued
        full: reply "The bot is busy and its queue is full. Try again later."         => refused
RUNNING --R ends--> the next queued message is RE-AUTHORIZED (3.6) and starts, or is dropped
                    (IDLE when none)
/stop (section 3.4) --> cancel R; queue kept            /stop all --> cancel R and drop the queue
```

Every outcome is reported in the run state (2.3). In addition, as a visible trace in the chat and for old
apps, the bot reacts silently on M2 (reactions exist, old apps render them):

| Outcome | Reaction on M2 | Then |
|---|---|---|
| `steered` | 🧭 | When R ends, M2 gets the same final emoji as M1 (✅, 👍 or ❌). |
| `restarted` | 🧭 | The single answer quotes M2 in groups; M1 and M2 both get the final emoji. |
| `queued` | ⏳ | When its own run starts: 👀, then the final emoji (normal turn). |
| `interrupted` | 👀 on M2, 🛑 on M1 | Normal turn for M2. |
| `refused`, `dropped` | ❌ | Notice text. |

`AckReactions` gains `steered = '🧭'`, `queued = '⏳'`, `stopped = '🛑'`. With `ACK_REACTIONS=off` no
reactions are sent; the run state is sent regardless. A steered message is added to the conversation
history as a user turn (labelled with the speaker in groups) even when the provider consumed it natively.

A message steered into a run cannot change that run's model or effort: `run.model` and `run.effort` of M2
are ignored for `steered`, and honoured for `restarted`, `queued` and `interrupted` (they start a run).

### 3.3 Provider support (verified, never assumed)

A provider advertises `native` ONLY when its capability was verified for the installed version; otherwise
it advertises the safe level. The queue path is correct for every provider, so a wrong or missing
capability can only lose the convenience, never a message.

| Provider | `steer` | `inject` | `cancel` |
|---|---|---|---|
| `claude-cli` | `native` only when the installed Claude Code version is in `verifiedNativeSteer`, a list in the bridge that the spike of package S23 fills with the versions for which "a further user message on stdin in `-p --input-format stream-json --output-format stream-json` mode is consumed by the run in progress" was observed and recorded (transcript fixture + the documentation reference). Any other version: `restart`. An empty list is a valid result of the spike: the provider then ships as `restart`. | Write one more user message line to stdin. | Kill the process tree (existing kill path). |
| `codex-cli` | `queue` (`codex exec` is one-shot). | none | Kill the process tree. |
| `anthropic`, `openai` (HTTP) | `restart` | none | Abort the HTTP stream. |
| `hermes_bridge` | `HERMES_STEER` = `queue` (default), `native` or `interrupt`. `native` and a real cancel only if the Hermes API of the installed version documents an endpoint for it; the developer must read that API and must not guess endpoint names. Without a cancel endpoint, `cancel` stops listening to the stream and reports `detached` (Hermes may finish in the background; late output is dropped by run id). | per Hermes API | per Hermes API |
| `a2a_bridge` | `queue`. | none | `CancelTask` (`tasks/cancel` on v0.3 servers); an agent that answers "not cancelable" keeps running: `stop_failed`. |

Results of package S23 (2026-12-09):

- `claude-cli`: `verifiedNativeSteer` is EMPTY. Spike on Claude Code 2.1.328, transcript fixture
  `src/bots/llm_bridge/test/fixtures/steer/claude-2.1.328-not-native.json`: a second user line written
  while the first turn was streaming was not consumed by that turn; the CLI finished the first turn and
  then ran the second line as a separate turn (own `system init` and `result`). That is queueing inside
  the CLI, so the provider ships as `restart`. Add a version only with a new fixture that shows the
  line consumed by the running turn.
- `hermes_bridge`: checked against the installed Hermes source (Hermes Agent v0.21.6,
  `gateway/platforms/api_server.py` and `api_server_runs.py`): every SSE frame of
  `POST /api/sessions/{id}/chat/stream` carries the turn's `run_id`; `POST /v1/runs/{run_id}/steer`
  `{"input": text}` injects guidance (200 `{"accepted": true}`, 409 `run_not_accepting_steer` /
  `steer_not_accepted`, then the message is queued); `POST /v1/runs/{run_id}/stop` interrupts the run
  (200 `{"status": "stopping"}` or the terminal status). The one-off model and effort are the chat body
  fields `model` and `model_options.reasoning.effort`, not persisted on the session without
  `require_model_lock`. An older Hermes that answers 404/405 falls back to the queue, and a stop then
  only stops listening (`detached`).
- `a2a_bridge`: `CancelTask` answered with JSON-RPC error -32002 (`TaskNotCancelableError`, "task not
  cancelable") maps to `stop_failed` (the task keeps running); other errors or an unreachable agent map
  to `detached`.

### 3.4 Stop

- Command `stop` published in the bot menu by `llm_bridge` and `a2a_bridge` (and by `hermes_bridge` when
  `BOT_COMMANDS` does not define it): `/stop` cancels the run of the current `conversationKey`,
  `/stop all` also clears its queue. Allowed for the run's initiator and for senders with scope `steer`;
  others get the "not allowed" notice of epic C. Handled outside the queue.
- Which run: a new app attaches `run: {bot, runId}` to `/stop`, and the Stop button id carries the run id
  (`{"id":"run:stop:<runId>","label":"Stop"}`, cs: "Zastavit"): both act only on THAT run; when it already
  ended the result is `already_ended` and nothing else is touched. A typed `/stop` without a run id (old
  app) stops the current run only when the message's `createdAt` is not older than the run's start minus
  two minutes; an older one is answered "That task has already ended." (this one rule reads the sender's
  clock; documented).
- The button is on the progress message ("Working on it..."), handled by `onAction` with the same
  permission rule, and removed when the run ends.
- When an A2A agent publishes its own `stop` skill, the bridge routes the slash command to that skill.
  The runtime's progress button still cancels the scoped run.
- Results, in the run state and as text: `stopped` (the backend ended within the kill timeout of 10 s),
  `stop_failed` (it did not; the key stays busy until the process exits, at most 60 s, then `detached`),
  `detached`, `already_ended`. A stopped run posts no apology; M1 gets 🛑; partial text already streamed
  into the progress message stays, marked "(stopped)", with "an action may have completed" when
  `sideEffects` is `some` or `unknown`. While the backend is still running after a stop timeout,
  the immediate `stop_failed` result is sent as text. The run state stays `stopping` until the backend
  ends or the bridge detaches, when the final outcome is included.

### 3.5 Per-message model and effort

- Configuration: `LLM_MODELS=sonnet:Sonnet (fast);opus:Opus (thorough)` (id = the value passed to the
  provider, label for people; default = only `LLM_MODEL`), `LLM_EFFORTS=low,medium,high` (default: empty
  for CLI providers that cannot take an effort, the provider's list for API providers). Published with
  `setRunOptions` at start together with `steer` and `stop`.
- A `run` with `bot` = this bot on a message that starts a run: the sender needs scope `model`; `model`
  must be advertised and, when the sender's grants carry `models`, in that list; `effort` must be
  advertised. Not allowed or unknown: the run uses the defaults, the result carries the reason
  (`model_not_allowed`, `unknown_model`) and the answer starts with one line "(Model choice ignored: not
  allowed)" or "(... unknown model)". Never an error that loses the message. The check runs when the run
  STARTS (for a queued message: at dequeue), with the rights of that moment.
- The choice applies to that run only. It is not stored as a conversation setting. Summaries and the
  fallback chain use the configured defaults; a per-message model applies to the primary provider only.
- `hermes_bridge`: advertises `HERMES_MODELS` only when the Hermes chat API accepts a model per request
  (verify, do not guess); otherwise no models are advertised and `run.model` is ignored with the note.
- `a2a_bridge`: no models; `run.model` ignored with the note.
- Logging: one line per run with the chosen model id, never content.

### 3.6 Run authority, re-authorization and serialization

A run acts with the rights of ONE identity, fixed when it starts:

```dart
class RunAuthority { final String initiatorId; final Set<BotScope> scopes; final String conversationKey; }
```

| Rule | Contract |
|---|---|
| Whose rights | Tools, actions, approvals and the agent token of a run (epic G) come from `authority`: the initiator's effective scopes in that conversation when the run started. |
| Steering by somebody else | A message from S (not the initiator) is injected into R only when S has `steer` AND S's own effective scopes there include every privileged scope R holds (`agent`, `actions`, `approve`, `secrets`). Otherwise it would ride on more authority than its sender has: it is queued as S's own turn instead (isolation, outcome `queued`). |
| Restart merge | Only the initiator's own follow-up may be merged into a restarted run (3.2). |
| Dequeue | A queued message is re-authorized when it is taken from the queue, with the state of THAT moment: the sender is still a member of the conversation (and space), still has `chat` under the list now in force, and its `run.model` is still allowed. Failure: `dropped` with the reason, ❌, and the notice of epic C; the next message is taken. |
| Authorization changes while running | A new delegation list or a membership change re-evaluates the running run: the initiator lost `chat` or left = the run is cancelled; lost `agent` = its agent token is narrowed to replying (epic G 2.3); queued messages are judged at dequeue. |
| Bridge restart | The durable queue (section 5) stores every message with its own sender. After a restart each one starts as its OWN run under its OWN sender's authority, re-authorized as above; nothing is replayed under another message's authority. The run that was in progress: without side effects its message goes back to the head of the queue; with side effects it is not run again and its sender gets `failed` ("interrupted by a restart"). |
| Serialization | One state machine per conversation key, guarded by one lock: `running -> stopping -> ended`. Cancel, completion and every reply effect take the lock. Order of a cancel: revoke the run's agent token (no new tool call), cancel the provider, wait for the kill timeout. Output that arrives after `stopping` is dropped by run id. When completion wins the race, the stop request gets `already_ended` and the run is reported `done`. |
| Ambiguous tool outcome | `sideEffects` of an ended run: `none` (no reply sent, no mutating agent call or action completed), `some` (at least one completed), `unknown` (a mutating call or action was in flight when the run was cancelled, or it was handed to the relay and failed there, so nobody knows whether it was stored; its method name is in the audit log and in the stopped notice). |

## 4. App rules (state, not screens)

- `BotMenu.run` per bot from the existing cache. Offer model and effort pickers only for advertised choices.
  A bot with a known run ID can receive a scoped run control even if its menu is unavailable.
  A reaction-only legacy bot with no menu or run ID continues to receive ordinary messages.
- `ChatController.send(..., RunRequest? run)`: the key is attached only when the target bot is addressed
  (1:1 with the bot, or a mention of or reply to that bot in a group) and at least one field is set. The
  model and effort choice resets after the send ("for one message"). When a run of that bot is known, a
  `steer` or `interrupt` (and `/stop`) carries its `runId`.
- Busy state per bot and conversation key: `BotBusyState {busy, runId, initiatorIsMe, queuedCount, canStop,
  steer, myResults, you, source, stale}`.
  - `source: state` for a bot with `runs1`: taken from the newest `bot-run-state` (2.3), queried when the
    chat opens and after a reconnect. It also reflects runs started by OTHER members that this user steered
    or queued behind, and works with `ACK_REACTIONS=off`.
  - `source: reactions` for an older bot: derived as before (the newest own message addressed to the bot
    has a bot reaction 👀, 🧭 or ⏳ and no final reaction ✅ 👍 ❌ 🛑, or a progress message with a Stop
    button is visible). Marked approximate: `you` is unknown, `queuedCount` is unknown.
- The outcome of a steer or interrupt is decided by the BOT after the message was sent. The app shows it
  after the fact from `myResults` (steered, restarted, queued with position, interrupted, refused, dropped
  with the reason); there is no pre-send confirmation and no draft to return to.
- While busy the user may pick `mode` (steer, queue, interrupt) for the next message; default `steer`.
  `you.steer` and `you.stop` say whether a steer of somebody else's run or a stop will be honoured.
- Reactions 🧭 and ⏳ from a bot never notify (existing rule N3: bot reactions do not notify).

Data for the UI: `BotMenu.run` (models with labels, efforts, defaults, `steer`, `stop`, `data`),
`BotBusyState`. Actions: pick model, pick effort, pick send mode while busy, press Stop, send `/stop`.

## 5. Failure modes

| Failure | Behaviour |
|---|---|
| Provider refuses the injected message (run just ended) | Falls to the queue; the message runs next; result `queued`. |
| Bridge restarts while messages are queued | A queued message is already acked to the server, so the queue must be durable: each queued message (id, sender, payload) is written to an ENCRYPTED per-bot file `<store>.queue` (`EncryptedFileStore`, same key derivation pattern as the secrets file, max 10 per key) BEFORE the ⏳ reaction and the state are sent, removed when its run starts, and replayed in order at start under the rules of 3.6. It never goes into the plaintext SQLite. |
| The queue file cannot be written (disk full) | The message stays queued in memory and is NOT acked; its turn acks it when it ends. A failed write is never reported as delivered. |
| An `ask:` message (arch-canvas-search-ask.md 3.3) | Always its own read-only turn: never steered into a run, never merged by a restart, and an ordinary message never steers or merges into a running `ask:` (it queues). An `interrupt` stays allowed (no merge). Its excerpt never reaches `<store>.queue`: the record keeps only id and route (`askLost`), the message is acked when its turn ends, and after a restart its sender gets "ask again" instead of a replay (sent after the bridge connected). An `ask:` carries no button action and is never read as `/stop`: it goes straight to its own turn. |
| The relay re-delivers a turn (reconnect, lost ack) | Handling stays at most once (the id row). A turn that is still held only in memory (running, or queued with a failed queue write, or an `ask:`) is NOT acked on re-delivery: its own path acks it when it ends. A turn the previous process admitted but neither finished nor kept in `<store>.queue` (id row status `turn`) cannot be decrypted again: its conversation gets the notice "Your earlier request was interrupted by a restart of the bot." once, then it is acked. |
| Crash safety of a turn taken from the queue | Its record stays in `<store>.queue` until ONE step moves it to `running` (or drops it). Every mutating call and every final answer (text, file, form; not progress) writes an in-flight marker before it runs, one per concurrent call; a restart with a marker or a recorded side effect never runs the turn again. A restart steer is allowed only with no side effect and nothing in flight, and it stops the run before the queue file is written. Messages a restart had merged are recovered as turns of their own and re-authorized like every recovered message. |
| Crash while a mutation of the run is in flight | Before every mutating call the run's durable record gets `inFlight: <method>` (written before the call starts; a failed write refuses the call), cleared when the call resolves. A restart that finds it treats the turn like one with side effects: not run again, its sender gets `failed` naming the method. |
| A mutating call fails | Recorded per STEP, by how far each got. One call can make several changes (`groups.create` = the request that creates the group, the request for the topic version, the topic message), and every step has its own boundary: the relay send routine for messages, the HTTP client for every changing API request (not GET/HEAD/OPTIONS; the space API shares the client). Nothing left the bot (lookup, encryption), the server refused the request (an answer below 500 other than 408) or the connection was never made = nothing happened, the marker is cleared; a step accepted (relay, or 2xx) and a later step or local code threw = a side effect; a step submitted whose outcome is unknown (failed relay submission, 5xx, timeout or lost connection after the request left) = UNCERTAIN, `inFlight` stays on disk until the run ends, so a crash later in the turn is not replayed. A later accepted attempt with the same message id settles an uncertain send; a request replayed by the client (401 retry) is one step. The marker is cleared only when no step of the call had or may have had an effect. A named action (`LLM_ACTIONS`) is a step too, and its boundary is the process launch: a command that could not be started (unknown name, missing secret, isolation refusal, start error) = nothing happened, no side effect is recorded and a recovered turn may ask for it again; from the moment the process exists the step is open until its exit is observed (also the kill at the time limit) = a side effect; a failure between launch and exit (a broken output pipe, an error while waiting) is thrown, the command is killed best effort and the step stays UNCERTAIN, so recovery never runs the command again and tells the owner the outcome of that action is unknown. The A2A `SendMessage` of `a2a_bridge` is a step as well (method name "the message to the agent"): the marker is on disk before the request; the step is open from the moment the connection to the agent stands; the agent's answer (a message or a task) = accepted, a side effect, so a crash while the task is polled never sends again; a timeout, a lost connection, a 5xx or a stop after submission = UNCERTAIN, recovery does not send the instruction again and tells the sender; a JSON-RPC error on a normal answer, an HTTP answer below 500 other than 408, or a connection that was never made = nothing happened. |
| Duplicate answers after an uncertain send | Every final answer of a turn (text, file; not progress) has a stable message id: UUID from HMAC-SHA-256 over bot device id, turn message id, kind and answer number, keyed with a secret derived from the bot's store key (the relay cannot link an answer to its turn). A failed attempt gives its number back, so the bridge's retry and a second run of the turn reuse the id. The relay keeps one row per (recipient, sender, message id) and every client and bot drops a known message id before decrypting: the answer is never shown twice. |
| Start order after a restart (startup gate) | 1. restore the queue file into memory (nothing dispatched, nothing sent; a key with restored messages is busy), 2. connect the hub, with no timeout, 3. only then dispatch the recovered turns and send the restart notices (`failed` by restart, a lost `ask:`). A bot that cannot connect keeps its queue on disk. |
| A late `/stop all` (the run ended while the sender's scopes were read) | `already_ended`; the queue, now a successor's, is kept. The queue is dropped only after the run is `stopping`. |
| Cancel does not stop the backend (Hermes, A2A, a stuck process) | `stop_failed` or `detached`, stated in the run state and in the chat; late output of that run is dropped by run id. |
| Two people steer at once | Each is judged by 3.6 and injected or queued in arrival order. |
| `interrupt` from a sender without `steer` | Treated as `queue`. |
| A control for a run that already ended (`runId` mismatch, late `/stop`) | Never touches the successor: ordinary message, or `already_ended`. |
| Sender lost access while queued | `dropped` at dequeue with the reason. |
| Unknown `mode`, bad `model` pattern | The `run` key is ignored. |
| The app missed state messages | Query on open and reconnect; a state older than 15 minutes is `stale`. |
| Old server (no run options endpoint) | Nothing is advertised; `run` is never sent; `/stop`, steering and the run state still work. |

## 6. Tests

Unit (`calltype_protocol`): `parseRunRequest` valid and invalid, size, unknown mode, `runId` pattern; run
state and query codecs, size, unknown values.
Server: `PUT bot-run-options` (valid, each invalid case, `data`, non-bot, other device, clear), additive
`run` in `GET bot-commands`, old response shape for bots without options.
Runtime (`calltype_bot`, fake hub): state machine of 3.2 for each support level and each outcome;
permission (initiator, scope `steer`, neither); the authority rule (a steerer with fewer privileged scopes
than the run is queued, one with the same is injected); `runId` mismatch and a late `/stop` never affect a
successor run; queue order, limit and persistence across a restart; re-authorization at dequeue (grant
revoked while queued, sender left the group, model no longer allowed); restart replay under each
message's own authority, with and without side effects; delegation change during a run; race of cancel
and completion (both orders); ambiguous tool outcome (`unknown`); stop results (`stopped`, `stop_failed`,
`detached`, `already_ended`); run state recipients, coalescing, bound of 20, `you`; query rate limit and
no answer for a stranger; reactions per outcome and with `ACK_REACTIONS=off` (state still sent); `/stop`,
`/stop all`, Stop button; thread keys run independently; a message for an idle key is unaffected.
`llm_bridge`: fake CLI that reads a second stdin line (native) and one that does not (falls back); the
recorded transcript fixture of each version in `verifiedNativeSteer`; a version outside the list
advertises `restart`; restart merges M1 and M2 into one call (fake HTTP server sees one final request with
both); model and effort passed to each provider; refused choice note; options published.
`hermes_bridge`, `a2a_bridge`: queue mode, cancel path, `detached`, persisted queue.
App: `run` attached only when addressed; `runId` attached to controls; reset after send; busy state from
run state (a run started by another member, reactions off, missed final state, stale, reconnect query) and
the reaction fallback for an old bot.
Flow: person A starts a long run (fake provider), person B without `steer` is queued and sees position 1,
A steers, the owner revokes B while queued (B's message is dropped with the reason), A stops.

## 7. Acceptance criteria

- AC-E1: With a `native` provider, a second message from the run's initiator reaches the running provider
  process and gets 🧭; no second run starts. Proven with the fake CLI and with the recorded fixture of every
  version in `verifiedNativeSteer`; a real-provider run is a manual acceptance row. When the list is empty
  the provider advertises `restart` and this criterion applies to the fake only.
- AC-E2: With a `queue` provider, the second message gets ⏳, runs after the first finishes, and its answer
  arrives; nothing is dropped.
- AC-E3: A sender who is not the initiator and has no `steer` scope is always queued, also with
  `mode: interrupt`.
- AC-E4: `/stop` and the Stop button end the run within the kill timeout, the first message gets 🛑, and
  the next queued message starts; a backend that does not stop is reported `stop_failed` or `detached`,
  never `stopped`.
- AC-E5: A message with `run.model` from a sender with scope `model` runs with that model for that run
  only; the next message without `run` uses the default again.
- AC-E6: A model that is not advertised, or not in the sender's `models`, is ignored with the note and the
  message is still answered.
- AC-E7: Queued messages survive a bridge restart and are answered in order, each under its own sender's
  authority.
- AC-E8: An old app can talk to a new bot and a new app to an old bot with no error; the `run` key never
  reaches the server in clear (it is inside the encrypted payload); an old app receives no run state
  message.
- AC-E9: `GET /devices/{id}/bot-commands` returns the advertised `run` object for a bot that published one
  and `run: null` otherwise.
- AC-E10: Two threads of one channel have independent run states.
- AC-E11: A `steer`, `interrupt` or `/stop` that names a run which has ended changes nothing in the run
  that follows it.
- AC-E12: A steer from a sender whose scopes do not cover the running run's privileged scopes is not
  injected; it runs later as that sender's own turn.
- AC-E13: A queued message whose sender lost `chat` or left the conversation before its turn is dropped
  with a reason the sender receives; it never starts a run.
- AC-E14: With `ACK_REACTIONS=off`, and for a run started by another member, the app still knows busy,
  queue position and the result of the user's own message from the run state; after a reconnect one query
  restores it.
- AC-E15: A run cancelled while a mutating action is in flight ends with `sideEffects: unknown`, names the
  method to the sender, and no reply of that run is sent after the stop.
