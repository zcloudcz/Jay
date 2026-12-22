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
- Disk: segment files `<writer>-<start ms>.jsonl` in the app CACHE directory `diag/` (in no device backup, see 6c), 128 KiB each; budget 1.5 MiB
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
- OS: `Platform.operatingSystemVersion`; `web` in a browser. Device model (review 1): `device_info_plus`,
  hardware model only, as a code (`samsung_SM_G991B`, `iPhone14_5`; Android manufacturer + model, iOS
  `utsname.machine`, macOS model). Never the user-given device name, a serial or the browser user agent; web
  and the other desktops send none. Field `device` of the report, line `app/device` of the log.

Receiving side (review 1): a bridge answers only its allowed handles and drops everybody else before
decryption, so reports of ordinary users were lost. `calltype_bot` has a report intake (`BugReportIntake`,
`CallTypeBot.onBugReports`), `hermes_bridge` turns it on with `REPORT_INTAKE_DIR`:

| Rule | Value |
|------|-------|
| Who | a 1:1 message of a sender no other rule admits; never a group message |
| What is kept | a media file named `jay-report-<8 digits>T<6 digits>Z.json.gz`, 1 byte..4 MiB, that is a gzip (at most 32 MiB unpacked) of ONE JSON object with `v` = 1, `app` object, `log` list, `text` string |
| Where | `<dir>/<received utc>-<first 4 of the sender identity>-<n>.json.gz`, directory 700, file 600; the newest 500 files |
| Limits | per sender per hour: 6 reports, 40 decrypted messages; 120 reports per hour in total |
| What the sender gets | nothing: no turn, no handler, no answer, no reaction, no typing. Any other message or file is acknowledged and dropped |
| Server | the bot's inbound policy must be `open` (the hub drops strangers' 1:1 sends under `owners`); `REPORT_INTAKE_DIR` sets it. With an owner-signed delegation list the server follows that list: reports of people outside it do not arrive |

The support bot on the dev host (`CT-96NG-BRG4`) needs the new bridge build and `REPORT_INTAKE_DIR` before
reports of other users arrive: a deploy step of the release, not of the app.

## 6. Review round 1 (2026-12-21)

| Finding | Decision |
|---------|----------|
| Background hangup: the hub was parked before the hangup left | The class: a call that ended HERE still holds the hub while its last signal is on its way. `WebRTCManager.sendingFinalSignal` and `GroupCallManager.sendingFinalSignal` are counted BEFORE the cleanup notifies (the listener parks at once on iOS), `callHoldsHub` reads them, the send is bounded by 10 s, then the hub is parked. Media is released at once as before. Group `leave` had the same order and is fixed the same way. |
| A start without a screen never parks | An app started by a push (iOS VoIP launch, Android) gets no pause event. A start that is not `resumed` after 10 s counts as the background (`HubLifecycle.onBackground`), `onResume` undoes it. |
| C5: terminated iPhone | See D12b. |
| Peer text in the log | Signal type, hangup reason and push type are written only when they are one of the known words (`diagSignalTypes`, `diagHangupReasons`, `diagPushTypes`), else `other`. An exception contributes only a KNOWN error code (`diagErrorCodes`), never "a message that looks like a code". The report check drops stored lines with another `reason` or `msg`. |
| Retention on disk | Segments are closed by age (30 s) as well as by size and named after their first line; a segment whose first line is older than 15 min is deleted, by the writer on its next segment and by a one-minute pass that runs while anything is stored (also in a quiet app) and before every report. Price: the oldest 30 s of the window may already be gone. Web: the same pass over localStorage. |
| E1 | Below. |
| S1, S4, the E1 switch | UI (`ui-todo.md`). |
| S2, S3 | Below. |

### D12b. iOS: a call for a terminated app (UNVERIFIED until TestFlight)

Before: a VoIP push launches the app in the background without a scene; with the UIScene lifecycle the engine
is created by the first scene, so there was no engine, no plugin and no Dart: the call was ended at once.

Now `AppDelegate.startEngineForCall` runs in the PushKit callback when the plugin is missing: it asks the
`FlutterAppDelegate` (a plugin registry) for a registrar, which creates and RUNS the framework's launch engine
(`FlutterLaunchEngine`, the pre-scene path), registers the plugins and the app channel on it, and the push is
reported through flutter_callkit_incoming as for a running app. `main()` runs headless, the coordinator finds
the ringing or accepted CallKit call (`activeCalls`) and fetches the pending offer. When the user opens Jay, the
storyboard view controller takes the SAME engine (`takeLaunchEngine`); `didInitializeImplicitFlutterEngine`
skips the registration for an engine that already has the app's registry key.

Limits, to be said plainly:

- A LOCKED iPhone with Jay terminated: see D12c (review round 2). Until the first launch of 1.9.0 on an
  unlocked phone has moved the keychain items, such a call still gets the D12 notification.
- A locked iPhone with Jay suspended in the background (the usual case) rings through CallKit (D7).
- Framework behaviour this relies on (read from the Flutter 3.41.9 engine sources, not run): the storyboard
  view controller has a nib name, so it takes the launch engine instead of discarding it.

### E1. Audio output and echo diagnostics

`lib/core/network/call_audio.dart`, one `CallAudioRouter` for 1:1 and group calls (provider, phones only):

| Rule | Behaviour |
|------|-----------|
| Start | voice: earpiece; video: loudspeaker; a connected Bluetooth headset first in both |
| Platform calls | `Helper.setSpeakerphoneOn(false)` (system route: headset, else earpiece), `setSpeakerphoneOn(true)`, `setSpeakerphoneOnButPreferBluetooth()`; Android earpiece with a headset connected: `Helper.selectAudioOutput(<earpiece>)`; iOS earpiece with a headset connected: the built-in microphone as preferred input (6c) |
| When | at local media, again at the first connected state (CallKit activates the audio session at the answer), at every device change |
| Switch | `select(output)`; holds until the call ends, a headset connects (it takes the call) or the chosen headset disconnects (back to the default) |
| Failure | best effort; the call goes on where the system put it |
| Web, desktop | not supported, the switch is hidden |

Diagnostics: `call/audio_route` (`out`, `why`, `bt`, `video`, `ok`) at every routing; `call/echo` every 10 s of
a connected call with `erl`, `erle` (dB, from `echoReturnLoss` / `echoReturnLossEnhancement` of `getStats` when
the platform reports them), `mic` (level in thousandths), `out` and the call id; a platform without the metrics
says so once per call. With `app/device` (model) in the same log a report of echo names the phone and the route.
Native routing is UNVERIFIED until a phone test.

### S2. Creating a channel

Measured on the code path (requests the creator waited for, in line, `space_service.dart` before the change):

| Step | Open channel | Private channel |
|------|--------------|-----------------|
| `POST /spaces/{id}/channels` (`_runChannelCreateSteps`) | 1 | 1 |
| `refresh`: `GET /spaces/{id}`, plus a blob GET per changed state and key requests | 1+ | 1+ |
| `GET /groups/{id}/members` (`_channelCreated`) | - | 1 |
| key message per device of every picked member and bot, one hub send each, in line (`_deliverKey`) | - | n |
| own devices (`_serveOwnDevicesAfter`) | - | m |
| then the controller: the channel showed only after the hub's `SpaceChanged` caused another `GET /spaces/{id}` | 1 | 1 |

Now the creator waits for ONE request, the create. The channel is then listed locally with its name (and, for a
private channel, its promoted key), the controller shows local rows the server listing does not have yet, and
everything else runs behind the call from the same durable outbox entry (`created: true` in its payload, so a
resume does not create twice). A failure behind the call no longer fails the create; the entry stays and
`resumeOutbox` finishes it. `SpaceService.settled()` waits for the work behind (tests, the agent bot).
Guard: `space_service_test.dart`, "creating a channel waits for one request".

Server cost of that one request, measured on the real endpoint against the test Postgres
(`SpaceChannelCreateCostTests`, review round 2; a developer laptop, warm host, so the times are an order of
magnitude and not production figures):

| Space | Open channel | Private channel, 5 picked members |
|-------|--------------|-----------------------------------|
| 6 members | 18 SQL commands, about 150 ms | 19 SQL commands, about 85 ms |
| 30 members | 18 SQL commands, about 120 ms | 19 SQL commands, about 65 ms |

The command count does not grow with the members of the space (no N+1; the test asserts that), the endpoint
is one transaction (identity fence, space row lock, role, capacity, inserts, blob, event). Time to a visible
channel on the creator = this request plus local database work: `new_channel_test.dart` ("a channel created
from the header is in the list without a reload") drives the real controller and database from the header
button. Production timings (network, App Service, a loaded database) are not measured from this host; the
device log has no entry for it yet.

### S3. Member names

One rule (`MemberNames`: my nickname > profile name > handle) and one LIVE source: `LiveMemberNames` (provider)
follows the contacts table. Found and fixed: the space member list and the group info were snapshots of one load
(a nickname synced to a web or desktop companion after the screen was built, or renamed on the phone, never
showed: the reported case); group call tiles skipped the nickname altogether; the invite preview had its own
rule. Chat sender labels, mentions and reactions already read the watched contacts (`senderLabel`). Remaining
widget-level snapshots (invite list, bot talk screen, group create) are UI work.

## 6b. Review round 2 (2026-12-21)

| Finding | Decision |
|---------|----------|
| [P1] C5: terminated AND locked iPhone | D12c below. |
| [P1] Call ids in the log | The class: an id from outside is checked as a WHOLE before it is cut. `Diag.call` shortens only a full UUID, `Diag.id` only a full UUID or a user handle; anything else is written as `invalid` (the server relays any text of up to 64 characters as a call id, and "the first 8 characters" of it could be the start of a name). Every id in the log goes through these two. |
| [P2] Locked, suspended iPhone cannot renew its token | Same cause as D12c (device id and secret were "when unlocked" keychain items); fixed by it. |
| [P2] Bluetooth found by the word "bluetooth" in a label | The device TYPE is used, never the name: Android `deviceId` = AudioSwitch kind, iOS `groupId` = AVAudioSession port type. iOS lists only the current route as outputs, so a connected headset is also taken from the available inputs (it stays in the switch after choosing the loudspeaker). The switch shows the route the system reports after a change (iOS; Android through flutter_webrtc cannot tell and shows what was asked). `call_audio_test.dart`. |
| [P2] Preview, Share and Send built three reports | `BugReportService.prepare` returns the SAME report while the note is unchanged; a changed note or a finished send makes a new one. What was previewed is byte for byte what is sent. |
| [P2] A permanently failed report send looked "sent" | `ChatController.sendMedia` / `retryMessage` return the send outcome; `sendReportFile` throws on a permanent failure (the screen stays, Share is offered) and returns for "sent" and "waits for the automatic resend". Test through the real controller, upload and sender (`media_messaging_test.dart`). |
| [P2] The optimistic channel merge showed removed channels | Only a local channel that the listing lacks AND that is not marked lost is added (= created since the listing was taken). `SpaceChanged` now also replaces the controller's cached listing. Red/green: `space_flow_test.dart`, "a created channel is in the open space at once ...". |
| [P2] S2b widget test with a fake create | Added a test with the real controller, service and database (`new_channel_test.dart`); another member's open session is covered in `space_flow_test.dart`. |
| [P2] S2 measurement | Measured, see S2. |
| [P2] Android decline with no UI engine | NOT done, see section 7. |

### D12c. iOS: keychain items readable after the first unlock (UNVERIFIED until TestFlight)

Why a locked, terminated iPhone could not ring: `main()` needs the device secret (token), the database key and
the identity keys, and they were keychain items of the class "when unlocked" (the plugin's default). Since
1.9.0 `SecureStorage` reads and writes every item in the class "after first unlock" (`IosKeychainClass`), not
"this device only": the items stay in encrypted device backups exactly as before. Trade-off, stated plainly:
the keys are now readable by the app while the phone is locked (after its first unlock since boot), which is
what a messenger that rings on the lock screen needs and what the private push key already did since 1.6.0.

Move of an updated installation (first start of 1.9.0 on an unlocked phone, any kind of start):

1. flutter_secure_storage adds the class to every keychain query and the keychain refuses the same item name in
   two classes, so an item is parked under `ct_park_<name>` in the new class, read back, deleted, added in the
   new class, read back, and the parked copy is deleted.
2. A marker item `ct_keychain_class = 1` is written when every item was moved.
3. Until the marker exists every read falls back: new class, parked copy, old class. A locked phone fails on
   the old class exactly as before 1.9.0 (never "no such item", which the app start would take for "no
   identity"). A start that finds parked copies finishes the move first.
4. The move runs only while protected data is available; a failure at any step loses nothing
   (`ios_keychain_class_test.dart` fails every single write and delete in turn).

Native side: `AppDelegate.startEngineForCall` starts the engine on a locked phone when the marker is readable
(`IdentityKeychain.readableWhileLocked`: service `flutter_secure_storage_service`, account `ct_keychain_class`,
class after first unlock). Not readable (before the first unlock since boot, or the move has not run yet): the
D12 notification as before.

Not verified on a device: the Swift, the plugin's keychain behaviour as read from
flutter_secure_storage_darwin 0.3.2, and that nothing else in a headless `main()` needs an unlocked phone.
TestFlight scenarios M9, M9b and M9c in the acceptance document.

## 6c. Review round 3 (2026-12-21)

| Finding | Decision |
|---------|----------|
| [P1] E1: no Bluetooth on Android 12+ | Manifest: `BLUETOOTH` (up to Android 11) and `BLUETOOTH_CONNECT`. Before a call opens its microphone `CallAudioRouter.prepare()` (1:1 and group) asks the native side (`MainActivity`, channel `jay/call_audio`, method `ensureBluetooth` -> `granted` / `not_needed` / `denied`). The system prompt is shown only while a Bluetooth audio device is connected, at most once per app start and never on the lock screen (a call answered there must not wait for a dialog nobody sees). WHY before the media: AudioSwitch reads the permission when flutter_webrtc starts its audio management with the microphone. Denied, no answer within 30 s or no native side: the call goes on with earpiece and loudspeaker, `call/bluetooth_access` says why. Kotlin is UNCOMPILED on this host (no builds in this package): verified by the Android CI leg and M26c. |
| [P1] C5: decline on Android with Jay not running | New `POST /calls/pending/{callId}/decline` (device from the JWT, 204 always, rate policy `api`): the same decline as the hub's `DeclinePendingCall` (shared code), without a hub connection, so the device does not become online. The push isolate that shows the call (`handleRingPush`) listens to the system call screen (`watchRingInBackground`) and sends it (`declineRingHeadless`: identity read fail closed, stored token, 5 s limits). No extra engine: the plugin sends events to every engine that listens, and the firebase_messaging isolate is one. A living app also declines over its hub; the second of the two is a no-op. An older server answers 404 and the caller rings to its timeout as before. Server test `CallRingingTests.Decline_over_http_...`, app test `background_ring_decline_test.dart`. The native delivery of the event to the push isolate is UNVERIFIED until a phone test (M9f). |
| [P2] iOS earpiece with a headset connected | `forceEarpiece` on iOS: speaker override off, then the built-in microphone as preferred input (`Helper.selectAudioInput`; the route follows the input, the built-in microphone pairs with the receiver). Choosing Bluetooth again prefers the headset's hands-free input. The switch still shows the route the system reports. UNVERIFIED until a phone test (M26b). |
| [P2] Diagnostic files in device backups | The log moved from application support to the cache directory (`getApplicationCacheDirectory`: Android `cacheDir`, iOS `Library/Caches`), which neither Android auto backup / device transfer nor iCloud / computer backups copy. No native exclusion rules to keep in step. The system may clear a cache when storage runs out; a 15 minute log can afford that. No move of old files: no released version wrote them. |
| [P2] Group call diagnostics | `gcall/enter`, `joined` (others, rejoin, media), `media_ready`, `signal_out` / `signal_in` (type from the known list, 4 characters of the peer), `ice_state` per peer, `pair_repair`, `pair_dropped`, `ended` (reason from a known list), `end` (phase, error); errors `gcall_enter_failed` (hub code only), `gcall_media_failed`, `gcall_signal_failed`. 1:1: incoming `ice-candidate` signals are logged like outgoing ones (type only). No SDP, candidate or full id: `call_audio_test.dart`. |
| [P2] A note edited after the preview took a new log | `BugReportService.prepare` freezes the LOG at its first call until the report was sent (one service per visit of the screen); a changed note only rebuilds the file around the same log, name and time. The size and range the screen shows stay true. No widget change. |
| [P2] Retry of a private channel create restored the first name | `_channelVisible` on a retry (`created` already true) only inserts a missing row (`insertOrIgnore`) and no longer overwrites title, visibility and state version. Red/green: `space_service_test.dart`, "renamed while its first key distribution waits". |
| [P2] Mobile "Select text" for attachment captions | Widget work: ui-todo U10. |
| [P2] Report intake table full for good | Before the cap refuses a new sender every expired entry is removed (`maxSenders`, default 10000 within one hour). `report_intake_test.dart`. |
| [P3] Root-cause table without file:line per candidate | Not done in this round (document only). |

## 6d. Review round 5 (2026-12-22)

| Finding | Decision |
|---|---|
| [P1] A 1:1 call could send audio while the screen said muted | `WebRTCManager._applyLocalFlags`: the mute and camera switches are applied to newly acquired tracks BEFORE they are added to the peer connection and again when the stream is published, as `GroupCallManager` does. The switches are on the connecting screen while TURN, the Bluetooth prompt (up to 30 s) and the media permission are pending. Other acquisition paths checked: a 1:1 call acquires media once (`_prepare`; no camera switch, no reconnect, the audio output switch touches no track); the group call already passes `_prepareMedia` and `_openCamera` through its own `_applyLocalFlags`, and `_createPeer` only adds those tracks. |
| [P2] Default audio route looped on iOS | `CallAudioRouter._deviceChanged` routes only when the SET of outputs changed. The pinned plugin reports a device change for every speakerphone call, also our own; with the same outputs only the shown output follows the system. |
| [P2] Android parked the hub on a token the server never got | `pushCanRing`: `registered` AND a registered transport (Android: alert token, iOS: VoIP token). A failed or skipped PUT keeps the hub up; every reconnect registers again (unchanged). |
| [P2] `hasRing` false inside the notification of a new ring | `CallRingCoordinator._track` inserts the ring before `markSystemCall` notifies. |
| [P2] Account deletion left the iOS private push key | `deleteAllExceptDbKey` deletes `ct_push_key` under its own keychain class (`first_unlock_this_device`). |

Not in this round (known-findings list): accept near the ring deadline (needs a new `accepting` signal, wire
change), the support bot acknowledging a report before it is stored, a cleared nickname in an open reactions
or voters sheet (UI), and the [P3] file:line evidence in the root-cause table.

## 7. Open after this package

1. iOS, app terminated: D12b (unlocked) and D12c (locked) are unverified until TestFlight. A phone that was not
   unlocked since it started, or that has not started 1.9.0 once while unlocked, gets the D12 notification.
2. Android 14+: without the full-screen permission the plugin stops the ringtone when the screen turns off. Needs
   the Play Console full-screen-intent declaration, the in-app prompt (UI) and a phone test.
3. A 1:1 call rings one device id only (a phone that is a linked device does not ring).
4. Group call: the starter rings the others before its own media is ready.
5. The hub method awaits the push provider (a slow provider delays the caller's next signals).
6. A ring push can wait behind a running Android background sync.
7. Android, Jay swiped away, decline on the system call screen: implemented in 6c; whether the plugin delivers
   the event to the push isolate on every Android version, and whether the process lives long enough for the
   request, needs the phone test M9f. If not, the caller rings until its 60 s as in 1.8.1.
8. Android 12+ Bluetooth: implemented in 6c, Kotlin uncompiled and untested on a phone (M26c). A user who
   denied "Nearby devices" gets no hint in the app yet (optional UI, ui-todo U11).
