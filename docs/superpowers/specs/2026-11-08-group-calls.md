# Group calls (voice + video, regular groups) - design + contract

Status: implemented on branch `feat/group-calls` (from `origin/master` 3628fcc), not merged, not deployed, never run on real devices. Prepared by Hermes
Dev 2026-11-08. Server and app code against this file. Manual acceptance: `docs/acceptance/group-calls.md` (NOT_RUN).

## Why

Only 1:1 calls exist (`CallSignal`, plus `BusinessCallSignal` for the two-person business chat). The owner expected
group calls in groups. `chat_screen.dart` said "a larger group has no group calls".

## Decisions

| # | Decision | Why |
|---|---|---|
| G1 | **Full mesh WebRTC**: every pair of participants has its own `RTCPeerConnection`. No media server. | Media stay end-to-end encrypted by DTLS-SRTP exactly like 1:1 today (the TURN relay, if used, only forwards SRTP). No new infrastructure. An SFU would terminate DTLS and needs insertable streams / SFrame to stay E2E: a separate project (a parallel agent writes the screen-share / SFU analysis). |
| G2 | **Caps: 6 participants in a voice call, 4 in a video call** (server settings, section 5). The kind (voice or video) is fixed by whoever starts the call. | Mesh cost grows with N-1 per participant (section 6): 4-way video = 3 video encoders and 3 uplink streams on every phone. |
| G3 | **Server keeps an in-memory roster** per group (`GroupCallService`, singleton, like `OnlineDevices` and the call-ringing `PendingCallStore`; single B1 instance). One call per group at a time; one call per device at a time. The call ends when the last participant leaves. Nothing is written to the DB. | Calls are ephemeral; a restart ends every call, same as 1:1 calls (their SignalR connections drop too). |
| G4 | **Only members of the group** may start, join, see or receive anything of its call. Signals are relayed only between two current participants of the same call. Removing a member (`DELETE /groups/{id}/members/{deviceId}`) removes them from the call at once. | Server-enforced membership like group messages. |
| G5 | **Regular (anonymous) groups only.** Business groups (`OrganizationId != null`) keep the existing per-member `BusinessCallSignal` path, untouched; `StartGroupCall` on one fails with `group_call_business_unsupported`. | KB2/H1 auditor archive rules are defined per call between two members; a group call needs its own archive design. |
| G6 | **Bots never ring and never take part**: no `ring`/`state`/`ended` event and no push to a bot member, a bot cannot start or join (`group_call_bot`). | Bots have no WebRTC stack. |
| G7 | **Primary devices only** (multi-device v1 rule): group membership rows are primaries, so a companion is never a member, never rings, cannot join (`not_a_group_member`) and shows no call button. | Keeps "calls ring the primary only". |
| G8 | **New hub methods and new event names**; `CallSignal`/`BusinessCallSignal` and their events are unchanged. | Old clients have no handler for `GroupCall` / `GroupCallSignal`; SignalR clients log and ignore unknown methods, so an old client never breaks and never sees a half-understood 1:1 call. |
| G9 | **Glare-free offer rule: the newcomer offers.** On join the server tells the joiner who is already in the call; the joiner sends an `offer` to each of them; existing participants never offer to a newcomer. An `offer` from a peer always replaces any existing connection with that peer. | The server serializes joins, so for every pair exactly one side offers. Rejoining after an app restart is the same path. |
| G10 | **Ringing**: online human members get a `GroupCall {type:"ring"}` event; offline ones get the existing generic `incoming_call` alert push with `conversationId` = group id. A group mute in mode `all` suppresses both ring and push for that member (they still see the "call in progress" banner). | Notifications N2/N5: no group name or caller leaves the server. |
| G11 | **Join late**: every online member gets `GroupCall {type:"state"}` on each roster change, and `RequestGroupCalls()` replays the state of every running call in the caller's groups (app start, reconnect). The chat shows "Group call in progress" with **Join**. | Missing the ring must not mean missing the call. |
| G12 | **Reconnect grace 20 s**: when a participant's SignalR connection drops, it stays in the roster for `ReconnectGraceSeconds`; a `JoinGroupCall` within that time keeps it in (peer connections may have survived). After that it is removed like a leave. | Mobile networks blip; WebRTC media can survive a SignalR reconnect. |
| G13 | **No call-event line in the chat.** 1:1 anonymous calls have none either (only business calls write `call-event`, for the archive). | Consistency; a group line would be a new message type old clients do not render (they throw on unknown types and the message would stay queued 30 days). |
| G14 | **One call at a time per device across kinds**: during a group call an incoming 1:1 `offer` is answered with the existing `hangup` "busy"; a group ring is ignored while a 1:1 call runs; starting one kind while the other is active is refused locally ("Finish the current call first"). | One microphone, one call screen. |

## 1. Hub methods (client -> server)

All return nothing (the client transport `HubTransport.invoke` is `Future<void>`); results come as events (section 2).
Errors are `HubException` messages (the client sees the code in the exception text).

| Method | Args | Effect | Errors |
|---|---|---|---|
| `StartGroupCall` | `Guid groupId, bool video` | If the group has no call: create one (`callId` = new random Guid, kind = `video`), caller is the first participant, ring (G10). If a call is already running: same as `JoinGroupCall` with its id (no ring, the existing kind wins). Caller receives `joined`; every online human member receives `state`. Leaves any other group call of the caller first. | `not_a_group_member`, `group_call_business_unsupported`, `group_call_bot`, `group_call_full`, `business_conversation_required` (P1 policy, caller vs each human member) |
| `JoinGroupCall` | `Guid groupId, Guid callId` | Adds the caller (idempotent: a participant rejoining is kept, its disconnect grace is cancelled). Caller receives `joined` with the other participants; online members receive `state`. | `not_a_group_member`, `group_call_bot`, `group_call_business_unsupported`, `group_call_not_found` (ended or wrong id), `group_call_full`, `business_conversation_required` (caller vs each participant) |
| `LeaveGroupCall` | `Guid groupId, Guid callId` | Removes the caller; last one out ends the call (`ended`, reason `empty`). No-op when not a participant. | - |
| `GroupCallSignal` | `Guid groupId, Guid callId, Guid targetDeviceId, string signalType, string payload` | Relays to the target's live connection as event `GroupCallSignal`. Dropped silently when the target is offline. `signalType` is `offer`, `answer` or `ice-candidate`; payload max 64 KiB (opaque to the server). | `not_in_group_call` (caller or target not a participant of that call), `invalid_group_call_signal` |
| `RequestGroupCalls` | - | Sends the caller one `state` event per running call in a group it is a (human) member of. | - |

Declining a ring is local only (no server call): the ring has no server state, and a 1:1-style "declined" reply would
tell the caller nothing useful in a group.

## 2. Events (server -> client)

`GroupCall` (one method, discriminated by `type`; unknown `type` values must be ignored by clients):

```json
{"type":"ring",   "groupId":"g", "callId":"c", "callerId":"d", "video":false, "startedAt":"2026-11-08T10:00:00+00:00"}
{"type":"joined", "groupId":"g", "callId":"c", "video":false, "startedBy":"d", "startedAt":"...", "participants":["other ids, without the caller"], "maxParticipants":6, "rejoined":false}
{"type":"state",  "groupId":"g", "callId":"c", "video":false, "startedBy":"d", "startedAt":"...", "participants":["all ids"], "maxParticipants":6, "rejoined":false}
{"type":"ended",  "groupId":"g", "callId":"c", "reason":"empty"|"removed"}
```

- `ring`: to online human members not in the call, not muted `all` (G10). Not repeated.
- `joined`: only to the device that started/joined, before the `state` broadcast. `participants` = who to offer to (G9).
  `rejoined: true` = the device was still in the roster (reconnect inside the grace): the others kept their peer
  connections, so it offers only to participants it has no live connection with. `false` = a fresh join: the others
  dropped any old connection to it, so it closes its old ones and offers to everybody. (`state` always says `false`.)
- `state`: to every online human member of the group (participants included) on every roster change.
- `ended`: `empty` to every online human member when the last participant left (or was dropped after the grace);
  `removed` only to a device removed from the group while in (or rung for) the call.

`GroupCallSignal`: `{"groupId":"g","callId":"c","senderId":"d","signalType":"offer","payload":"..."}`.

## 3. Signal payloads (client <-> client, opaque to the server)

- `offer` / `answer`: the SDP string as is (no envelope: the call id travels as a hub argument).
- `ice-candidate`: `"<candidate>|<sdpMid>|<sdpMLineIndex>"`, same text format as 1:1.
- A client ignores signals whose `callId` is not its active call, and signals from a device not in the last roster
  it saw, except an `offer` from a device that just joined (the `state` may arrive after the offer).

## 4. Push

Offline human members (not muted `all`): existing `PushNotification.ForCall(groupId)` = data
`{"type":"incoming_call","conversationId":"<groupId>","v":"1"}`, generic "Incoming call" text, channel `calls`.
Tapping opens `/chats/<groupId>`, where the banner offers Join. Old apps open the group chat too (they route every
`conversationId`). No new push type.

### Combining with call ringing (`feat/call-ringing*`, unmerged)

The ringing branches add `PendingCallStore`, VoIP (iOS PushKit) and Android data-only ring pushes for 1:1 offers to
an offline callee. Group calls deliberately use **only the alert push** above, never the ring push:

- iOS requires every VoIP push to be reported to CallKit as a call; the ringing app's `CallRingCoordinator` would then
  wait for a 1:1 `offer` with that `callId` that never comes. Ringing a closed app for a group call needs its own
  coordinator path (accept -> `JoinGroupCall`), a later step: the push would carry `type: incoming_call`,
  `callId` = group call id and a new key `callKind: "group"`; old ring-capable apps would mis-handle it, so that change
  needs a `callKind`-aware app released first.
- The hub changes do not overlap in behaviour: `CallSignal` / `RelayCallSignalAsync` are not touched here. Textual
  merge points: the `MessengerHub` constructor (both add one service), `OnConnectedAsync` (ringing adds pending call
  delivery) and `OnDisconnectedAsync` (this branch adds the group-call grace). Resolve by keeping both.
- App: when the ringing coordinator accepts a 1:1 CallKit call while a group call is active, it must leave the group
  call first (`GroupCallManager.leave()`); until that is wired, G14's "busy" reply covers the foreground case.

## 5. Settings (`GroupCalls` section, env `GroupCalls__X`)

| Setting | Default | Meaning |
|---|---|---|
| `GroupCalls:MaxAudioParticipants` | 6 | Participants in a voice group call |
| `GroupCalls:MaxVideoParticipants` | 4 | Participants in a video group call |
| `GroupCalls:ReconnectGraceSeconds` | 20 | How long a participant whose SignalR connection dropped stays in the roster |

## 6. Limits and numbers

Mesh: each participant sends its media N-1 times and receives N-1 streams, and runs N-1 encoders (libwebrtc encodes
per peer connection when there is no simulcast/SFU).

- Voice: Opus at 24-40 kbit/s for wideband/fullband speech (RFC 7587, section 3.1.1 recommended bitrates), about
  50 kbit/s per stream with RTP/UDP/IP overhead. 6 participants: 5 x 50 = 250 kbit/s up and down. CPU is trivial.
- Video: capture 480x360 @ 15 fps in group calls (1:1 keeps 640x480 @ 24), and each video sender is capped at
  **500 kbit/s** (`RTCRtpSender.setParameters`, `maxBitrate`, best-effort). 4 participants: 3 x (500 + 50) =
  1.65 Mbit/s uplink and the same downlink, 3 encoders + 3 decoders. Planning target: a 2 Mbit/s mobile uplink;
  5-6 video participants would exceed it (2.2-2.75 Mbit/s) and the encoder load on mid-range phones.
- TURN: with relay (forced or symmetric NAT) every pair is relayed separately, so Cloudflare TURN egress grows with
  N x (N-1) streams per call.
- Larger calls, screen share, recording-free archive of business group calls: need an SFU (separate analysis).
- No CallKit / full-screen ringing for group calls (section 4), no per-participant mute indicators (no signalling of
  mute state in v1), no ICE restart (a failed pair shows "connection failed" on its tile; leaving and rejoining
  rebuilds it), the roster lives in one server instance (scale-out would need a backplane).

## 7. App

- `GroupCallManager` (ChangeNotifier, app-wide, `lib/core/network/group_call_manager.dart`): ongoing calls per group
  (from `state`/`ended`), the incoming ring (45 s local timeout), the active call (local media, one peer per remote
  participant, mute/camera, error codes). A starter alone for 60 s leaves with "Nobody joined". On every SignalR
  (re)connect: `RequestGroupCalls()` and, if in a call, `JoinGroupCall` again (G12).
- Chat header of a regular group (not business, not companion, at least one other human member): voice and video
  call buttons -> `StartGroupCall` -> `/group-call/<groupId>`. A banner "Group call in progress" with Join (or Back to
  call) when a call runs in that group.
- `/group-call/<groupId>`: incoming view (group name, who calls, Join / Decline) or the in-call grid (one tile per
  participant: video or avatar + name + connecting/failed state), toggles mic / sound / camera, Leave.
- `SessionOverlay` opens `/group-call/<groupId>` on a ring (same rules as 1:1: not while locked); a background ring
  shows the local "Incoming call" notification titled with the group name.
- `WebRTCManager`: 1:1 offers get `hangup` "busy" while a group call is active (G14).

## 8. Tests

Server (Testcontainers, `Hubs/GroupCallHubTests.cs`): start rings online humans only (not bots, not the caller, not
muted `all`), offline human gets one `incoming_call` push with the group id, joined/state rosters, join cap, signal
relay only between participants (non-participant and non-member rejected), leave ends on last, removed member gets
`ended removed` and drops from the roster, business group rejected, bot caller rejected, companion rejected,
`RequestGroupCalls` replays state, disconnect grace removes after the timeout and a rejoin within it keeps the
participant (`rejoined: true`). The unchanged 3-argument `CallSignal` stays covered by the existing
`MessengerHubTests` (`Anonymous_call_signal_still_works_with_exactly_three_arguments`).

App: manager unit tests with fake SignalR/peers (newcomer offers to every listed participant, existing participant
answers an offer, ICE buffering, roster change closes a peer, `ended removed` tears down with an error, ring timeout,
1:1 busy while in a group call), widget tests for the call screen (incoming, grid, leave, removed), the chat banner,
the button visibility rule and the overlay opening a ring once, l10n guards. Real WebRTC cannot run in tests: media,
TURN relay and iOS are covered only by `docs/acceptance/group-calls.md` (all NOT_RUN).
