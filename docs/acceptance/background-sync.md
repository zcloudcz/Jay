# Acceptance: background message sync (1.8.0)

Spec: `docs/superpowers/specs/2026-12-19-background-sync.md`. Manual, on real phones, release
builds, against a server that has `GET /messages/pending`. Status per row: PASS / FAIL / NOT_RUN,
with device, OS and build. Nothing below has been run yet.

How to prove a background sync (not just a fetch at launch): after the notification appears, turn
airplane mode ON, then open Jay. The message must already be in the chat.

| # | Scenario | Expected | Android | iOS |
|---|----------|----------|---------|-----|
| 1 | App swiped away from recents, a 1:1 message arrives | Generic "New message" is replaced by one notification with sender and text; airplane-mode check passes; tap opens the chat | NOT_RUN | NOT_RUN (iOS: generic alert stays, airplane-mode check only if iOS woke the app) |
| 2 | Same with a group message and with a thread reply in a followed thread | Group name + "sender: text"; thread reply opens the thread | NOT_RUN | NOT_RUN |
| 3 | Phone locked, screen off | As 1; lock screen shows what the settings allow | NOT_RUN | NOT_RUN (pre-key message may stay queued) |
| 4 | Reboot, unlock, do NOT open Jay, send a message | As 1 | NOT_RUN | NOT_RUN |
| 5 | Airplane mode on, message sent, airplane mode off | Notification arrives after reconnect; message synced without opening | NOT_RUN | NOT_RUN |
| 6 | Push arrives with no network for the fetch (captive Wi-Fi) | Generic notification stays; opening the app later shows the message | NOT_RUN | NOT_RUN |
| 7 | Muted chat B has a queued message, chat A gets a message | Only A notifies; B's message is in the chat, no notification | NOT_RUN | NOT_RUN |
| 8 | Chat muted "bots only", a bot and a person write | Only the person notifies | NOT_RUN | NOT_RUN |
| 9 | Previews off in Settings > Notifications | Chat name, generic text, no message text | NOT_RUN | n/a (generic alert) |
| 10 | App lock (PIN) set | "Jay" + generic text, no names, also while the app is in the background but alive | NOT_RUN | NOT_RUN |
| 11 | App in the background but not killed | Exactly one notification with content, no second generic one | NOT_RUN | NOT_RUN |
| 12 | Open the app while a sync runs (tap the launcher right after the push) | App starts (at most a short wait), no duplicate message, next message both ways works | NOT_RUN | n/a |
| 13 | Call right after a message | The call rings (at most a few seconds late) | NOT_RUN | NOT_RUN |
| 14 | A reaction to somebody else's message is the only new thing | Generic notification disappears | NOT_RUN | n/a |
| 15 | Second device reads the chat (or deletes it) while Jay is closed on this one | The notification, with its text, goes at the next push sync without opening the app (Android), at the latest on the next hub connect | NOT_RUN | NOT_RUN (iOS cannot remove a delivered alert) |
| 16 | Old app (1.7.0) on the new server | Behaviour of 1.7.0, one notification | NOT_RUN | NOT_RUN |
| 17 | New app on a server without the endpoints | Generic notification, messages on open | NOT_RUN | NOT_RUN |
| 18 | Linked web companion asks the closed phone for contacts | After the phone app is opened the companion gets the snapshot | NOT_RUN | NOT_RUN |
| 19 | Settings > Force stop (Android), force quit (iOS) | Expected: no background sync; Android shows nothing until the app is opened, iOS shows the generic alert | NOT_RUN | NOT_RUN |
| 20 | iOS: Background App Refresh off, Low Power Mode | Generic alert, messages on open | n/a | NOT_RUN |
| 21 | iOS: TestFlight build starts, push tap, VoIP ring unchanged | No regression from the new AppDelegate callback | n/a | NOT_RUN |
| 22 | Ten or more messages within a minute while the app is closed | Every one is synced and shown; opening the app right after signs in normally (no 429) | NOT_RUN | NOT_RUN |
| 23 | App in the background but alive; a muted chat, an unfollowed thread reply or a reaction to somebody else's message arrives | The generic "New message" disappears, nothing else is shown | NOT_RUN | n/a |
| 24 | Device registered through the sealed push gateway (when deployed): scenarios 1, 11 and 14 | Exactly one notification, the generic one is gone | NOT_RUN | n/a |
| 25 | Two messages a moment apart while the app is closed | Both are in the chat and notified without opening the app | NOT_RUN | NOT_RUN |
| 28 | Offline start (airplane mode on, open Jay, put it in the background, airplane mode off), a muted chat B has a queued message, chat A gets one | Only A notifies; no text of B | NOT_RUN | n/a |
| 29 | iOS: make and end a 1:1 call, put the app in the background, receive three messages a minute apart | Every one gets its alert (the hub is parked again after the call) | n/a | NOT_RUN |
| 30 | App in the background but alive, one message | One sound, not two | NOT_RUN | n/a |
| 26 | B5: in a group call leave the call screen, delete or leave the chat, open Settings | The call bar is on every screen; hang-up there ends the call and the microphone indicator of the OS goes off (phone and web) | NOT_RUN | NOT_RUN |
| 27 | B5: 1:1 call, go back to the chat list, tap the bar | Returns to the call screen; the bar is not shown on the call screen itself | NOT_RUN | NOT_RUN |
| 31 | Message arrives and is notified while the app is closed; the sender then deletes it for everyone | The notification with its text disappears without opening the app | NOT_RUN | n/a |
| 32 | A contact links a new device and writes from it while Jay is closed; open the chat | The chat shows the "added a device" line before that message | NOT_RUN | NOT_RUN |
| 33 | Group message from a member who is not a saved contact, app closed | The notification names the sender (profile name or handle) | NOT_RUN | n/a |
| 34 | B5 with app PIN: minimize a call, background the app, return to the lock screen | The call can be ended from the lock screen without the PIN; returning to it needs the PIN | NOT_RUN | NOT_RUN |

Automated coverage (run on the branch): server `MessagePendingEndpointsTests`, `PushPayloadsTests`,
`PushDeliveryTests`, gateway `GatewayEndpointTests`; core `pending_messages_api_test.dart`; app
`test/features/background/*` (scenario 15: "read on another device" and "a thread read, or the
chat deleted"; 28: "mutes never loaded"; 30: "without a second sound"; 31: "deleted for everyone"; 33: "a
sender who is no contact"), `test/features/devices/device_service_test.dart` (32: "stored by a
headless run"),
`test/features/notifications/notification_service_test.dart` (8 with a failed profile lookup:
"bots mute with a sender nobody can tell"), `test/features/calls/active_call_test.dart` (29: `callHoldsHub`).
