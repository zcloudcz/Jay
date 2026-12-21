# Jay 1.9.0: call ring fix, device diagnostic log, report a bug

Status: implemented on `fix/call-ring` (base 1.8.1). Dart, server and bot-neutral parts are covered by tests.
Swift (`AppDelegate.swift`) was not compiled: UNVERIFIED until the iOS CI leg and TestFlight. The screens and
strings of C3 and the Android permission prompt are a separate UI package.
Acceptance: `docs/acceptance/call-ring-1.9.0.md`. Related contract: `2026-11-06-call-ringing.md`.

## 1. Reported problems

- C1: "At the recipient it rings and after about 3-5 s the call ends." Android <-> iPhone, 1:1.
- C5: "When I am in another app and somebody calls me, Jay does not activate at all."

## 2. Root cause record

No timer, signal or controller ends a ringing 1:1 call after 3-5 s by itself. Candidates of the requirement:

| Candidate | Verdict | Evidence (1.8.1) |
|-----------|---------|------------------|
| (a) another device of the callee ends the call | Ruled out | 1:1 offers go to ONE device id (`MessengerHub.RelayCallSignalAsync`); a hangup is accepted only from that device and call id (`webrtc_manager.dart`) |
| (b) background sync consumes the call or opens a second hub | Ruled out | the headless inbox has an empty hub stream and uses REST only; a pending call leaves `PendingCallStore` only over the hub |
| (c) timeouts | Confirmed defect | one 45 s clock armed at `startCall`, before TURN, permission and media; it ran through ringing, answer and ICE. An offer that left late rang only for the rest (41 s of setup = 4 s of ringing), and a call accepted near the end was cut by "no answer" |
| (d) 1.4.1 <-> 1.8.x signals | Ruled out | envelope, signal types and hub methods unchanged |
| (e) call bar / navigation | Ruled out for the bar; one UI defect confirmed | a tap on the "Incoming call" notification replaced the call screen for good (`router.go`), and the overlay opens it once per call. NOT confirmed: "no frame is scheduled for a 1:1 ring" from the analysis; the manager is provided through `ChangeNotifierProvider`, which schedules a frame on every notification (a test written for it passed on 1.8.1) |
| (f) CallKit / ConnectionService deadline | Ruled out; a different iOS defect confirmed | without a Flutter engine (terminated app) the VoIP push is reported to CallKit and ended at once as `failed` |

Further confirmed causes:

- Background = online (C5): a backgrounded phone app kept its socket, the server relayed the offer over the hub and
  sent no ring push; the app could only show a plain local notification, and a frozen or suspended process showed
  nothing.
- Silent local ends: a signal handler error, ICE `failed`, a failed offer invoke and `dispose` ended the call locally
  without a `hangup`; the peer stayed in the call. One rejected ICE candidate ended the call.
- A push wake could park the hub while CallKit rang and the offer was still on its way.
- The ring coordinator trusted a socket that said "connected" but was dead; the hub call waited 60 s.

Which of these the owner hit in each test cannot be told from code. The device log (section 4) answers it.

## 3. Decisions (C1, C5)

| # | Decision |
|---|----------|
| D1 | Call phases have their own watchdogs: setup 60 s (`cannotStart`), ring 60 s from the moment the offer is sent (caller) or received (callee), connect 45 s from answer / accept (`connectionFailed`). |
| D2 | One ring window: 60 s in the app, `PendingCallStore.RingTimeout`, FCM ring `ttl` (direct and gateway), CallKit / Android ring duration, group call ring. |
| D3 | Every local end sends `hangup`. A timeout or failure sends an empty payload; `declined` only when the user declined. A rejected or empty ICE candidate is skipped. A failed busy reply does not touch the running call. |
| D4 | A hangup of a business call goes through `BusinessCallSignal` (the scope is read before cleanup); a busy reply uses the scope of the offer it answers. |
| D5 | A notification route opened while a call rings in the app pushes `/call/<peer>` back on top. Back on an incoming call still declines. |
| D7 | Phones (Android, iOS) with a ring push route disconnect the hub in the background unless a call, a ring or a running media upload holds it (looked at again every 15 s): iOS at once, Android after 5 s. On resume they connect again. An offer that still arrives over the hub while the app is not resumed rings in the system call UI. Desktop and web are unchanged. |
| D8 | A system ring that waits for its offer holds the hub. |
| D9 | Before `RequestPendingCalls` / `DeclinePendingCall` a "connected" socket is probed (`reconnectNow`). Accept waits 20 s for the offer (was 10 s). A call still listed by the system UI is stale after 75 s. |
| D10 | An offer that arrives after the accept timeout or after the system ring timed out is ended at once with a plain hangup. |
| D12 | iOS without an engine: besides the required CallKit report, a local notification "Incoming call. Tap to open Jay." is posted (Czech on a `cs` device). Opening Jay within the ring time rings in the app. NOT a phone-like ring; see section 6. |
| D13 | The Android full-screen permission state is logged with every ring. Prompt and battery hint: UI package. |

### Wire and compatibility

Nothing new on the wire. `hangup` with an empty payload is what every client already sends for a normal hangup.

| Pair | Behaviour |
|------|-----------|
| 1.9.0 caller, older callee | rings up to 60 s; the old callee stops its own ring at 45 s and sends `declined` (its old behaviour) |
| older caller, 1.9.0 callee | the old caller hangs up at 45 s from its tap; the hangup cancels the pending call |
| 1.9.0 app, old server | pending call expires at 45 s; the server is deployed first |
| old app in the background | stays connected as before (no ring push while its socket lives) |

No EF migration, no drift schema change.

## 4. C2: device diagnostic log

- API `Diag.log(category, event, fields)` / `Diag.error(where, error, stack)` in `lib/core/diag/`. A no-op until
  opened; opened in `main()` (writer `ui`) and in the Android background isolate (writer `bg`).
- A field is a bool, a number or a short code (`^[A-Za-z][A-Za-z0-9]*([_.:-][A-Za-z0-9]+)*$`, max 48 characters,
  no run of 33+ letters and digits). A full UUID or user handle is cut to 4 characters; call ids are logged with 8.
  Anything else is written as `invalid`. There is no free text.
- Errors: type, a message only when it is itself a short code (hub error codes), and up to 20 code locations
  (`member@package:path.dart:line`). Exception messages are never stored.
- Line: `{"t":"<utc>","i":"ui","n":17,"c":"call","e":"state","d":{...},"st":[...]}`.
- Disk: segment files `<writer>-<start ms>.jsonl` in the app support directory `diag/`, 128 KiB each; budget 1.5 MiB
  for `ui`, 384 KiB for `bg`; a segment not written for 15 min is deleted. Web: localStorage, 512 KiB. Reading
  drops lines older than 15 min, lines from the future and every line that fails the format check.
- Recorded: call state changes, signals in/out (type, 8 characters of the call id, 4 of the peer), timers, ICE
  state, end cause; system call UI events; group call ring / leave; push type; hub connect, close, retry, probe,
  park; background sync start and end; app lifecycle; uncaught errors.
- Not recorded: message text, file names, names, keys, tokens, SDP, ICE candidates, addresses.
- The log is local. It leaves the device only inside a bug report the user sends or shares.

Limits: iOS native code does not write to the log (the engine-less VoIP fallback is visible as the notification of
D12 instead). `flutter_callkit_incoming` reports no Telecom callbacks, so ConnectionService events appear only as
the plugin events (accepted, declined, ended, timed out).

## 5. C3: report a bug

- `BugReportService` (`lib/features/bug_report/`): `prepare(note)` freezes the log into
  `jay-report-<utc>Z.json.gz` = gzip of `{"v":1,"created","app":{"version","platform"},"os","range":{"from","to"},
  "text","log":[...]}`. The screen shows `events`, `logBytes`, `from`, `to`, versions and can show `json`.
- `send(report)`: `GET /devices/by-handle/{SUPPORT_HANDLE}` (default `CT-96NG-BRG4`, build define
  `SUPPORT_HANDLE`); the answer must be that handle, a bot and not this device, else `supportUnavailable`. Then
  the contact and 1:1 chat are created and the file goes through encrypted media (`sendMedia`, kind file).
  One report a minute. Results: `queued`, `tooSoon`, `supportUnavailable`, `failed`.
- `shareBugReport(report)`: share sheet on phones, download on web, save dialog on desktop. Only when the user
  asks for it; the file is readable outside Jay.
- No server change. The report is an ordinary message in the support chat (it stays there and syncs like any
  other).
- OS: `Platform.operatingSystemVersion`; `web` in a browser. No device model (no new native plugin in 1.9.0).

Limit on the receiving side: the support bot's bridge answers only its allowed handles, so a report from any other
user is dropped until the bridge gets an intake mode that stores report files without passing them to the agent.

## 6. Open after this package

1. iOS, app terminated: CallKit does not ring (D12 is a notification). The fix is a Flutter engine that exists
   without a scene; it changes every iOS launch and needs a Mac / TestFlight loop.
2. Android 14+: without the full-screen permission the plugin stops the ringtone when the screen turns off. Needs
   the Play Console full-screen-intent declaration, the in-app prompt (UI) and a phone test.
3. A 1:1 call rings one device id only (a phone that is a linked device does not ring).
4. Group call: the starter rings the others before its own media is ready.
5. The hub method awaits the push provider (a slow provider delays the caller's next signals).
6. A ring push can wait behind a running Android background sync.
