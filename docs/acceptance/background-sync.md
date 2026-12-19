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
| 15 | Second device reads the chat | Notification goes on the next sync or hub connect | NOT_RUN | NOT_RUN |
| 16 | Old app (1.7.0) on the new server | Behaviour of 1.7.0, one notification | NOT_RUN | NOT_RUN |
| 17 | New app on a server without the endpoints | Generic notification, messages on open | NOT_RUN | NOT_RUN |
| 18 | Linked web companion asks the closed phone for contacts | After the phone app is opened the companion gets the snapshot | NOT_RUN | NOT_RUN |
| 19 | Settings > Force stop (Android), force quit (iOS) | Expected: no background sync; Android shows nothing until the app is opened, iOS shows the generic alert | NOT_RUN | NOT_RUN |
| 20 | iOS: Background App Refresh off, Low Power Mode | Generic alert, messages on open | n/a | NOT_RUN |
| 21 | iOS: TestFlight build starts, push tap, VoIP ring unchanged | No regression from the new AppDelegate callback | n/a | NOT_RUN |

Automated coverage (run on the branch): server `MessagePendingEndpointsTests`, `PushPayloadsTests`,
`PushDeliveryTests`, gateway `GatewayEndpointTests`; core `pending_messages_api_test.dart`; app
`test/features/background/*`.
