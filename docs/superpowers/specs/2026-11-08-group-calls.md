# Group calls (voice + video, groups and channels) - design + contract

Status: v2 of the contract, for release 1.7.0. Ported on branch `feat/group-calls-v2` to master of 1.6.0 (identities
with several devices, spaces and channels, call ringing, send reliability). Not deployed, never run on real devices.
First version by Hermes Dev 2026-11-08 on `feat/group-calls`; nothing of it was ever released, so v2 changed the
wire shapes freely. Server and app code against this file. Manual acceptance: `docs/acceptance/group-calls.md`
(all NOT_RUN).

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
| G7 | **Any device of a member identity** (since 1.5.0 a member row is an identity and every device of it has its rights): the phone and every linked device (web, desktop) may start, join, ring and see the banner. **One device per identity in a call** (`group_call_elsewhere`; a sibling whose connection is in its disconnect grace is replaced). The starter's own other devices are never rung; a ring stops on the other devices of an identity once one of them joined (G11 `state`). 1:1 calls on linked devices are a separate, deferred topic (G19). | The owner wants no "primary only" rule. One seat and one tile per person keeps the caps (G2) meaningful. |
| G8 | **New hub methods and new event names**; `CallSignal`/`BusinessCallSignal` and their events are unchanged. | Old clients have no handler for `GroupCall` / `GroupCallSignal`; SignalR clients log and ignore unknown methods, so an old client never breaks and never sees a half-understood 1:1 call. |
| G9 | **Glare-free offer rule: the newcomer offers.** On join the server tells the joiner who is already in the call; the joiner sends an `offer` to each of them; existing participants never offer to a newcomer. An `offer` from a peer always replaces any existing connection with that peer. | The server serializes joins, so for every pair exactly one side offers. Rejoining after an app restart is the same path. |
| G10 | **Ringing**: online human members get a `GroupCall {type:"ring"}` event; offline ones get the existing generic `incoming_call` alert push with `conversationId` = group id. A group mute in mode `all` suppresses both ring and push for that member (they still see the "call in progress" banner). Online devices are rung first, all at once and without waiting for any push; the pushes go out at most `PushConcurrency` at a time, and one that is still waiting when the call ended or the person joined on another device is not sent. | Notifications N2/N5: no group name or caller leaves the server. A stalled push provider (10 s and more per request) must not cost an online member the ring. |
| G11 | **Join late**: every online device of the audience gets `GroupCall {type:"state"}` on each roster change, and on every membership change of the group, channel or space while a call runs (somebody just added, or added back, sees the banner without waiting for the next join or leave). `RequestGroupCalls()` (app start, every reconnect) answers with ONE `sync` event listing every running call of the caller's groups and channels; the client REPLACES what it knew with it (an empty list too). The chat shows "Group call in progress" with **Join**. | Missing the ring must not mean missing the call, and a call that ended while the device was offline (or died with a server restart, i.e. every deploy) must not leave a banner for ever. |
| G12 | **Reconnect grace 20 s**: when a participant's SignalR connection drops, it stays in the roster for `ReconnectGraceSeconds`; a `JoinGroupCall` within that time keeps it in (peer connections may have survived). After that it is removed like a leave. The grace belongs to the CONNECTION that joined (or rejoined) last: only its closing starts it, another connection of the same device closing changes nothing. | Mobile networks blip; WebRTC media can survive a SignalR reconnect. Two browser tabs share a device id. |
| G13 | **No call-event line in the chat.** 1:1 anonymous calls have none either (only business calls write `call-event`, for the archive). | Consistency; a group line would be a new message type old clients do not render (they throw on unknown types and the message would stay queued 30 days). |
| G14 | **One call at a time per device across kinds**: during a group call an incoming 1:1 `offer` is answered with the existing `hangup` "busy"; a group ring is ignored while a 1:1 call runs; starting one kind while the other is active is refused locally ("Finish the current call first"). | One microphone, one call screen. |
| G15 | **Channels of a space are groups**: a call follows the CHANNEL's member rows. An open channel = every human of the space, a private channel = its members only (a space owner or admin who is not in it gets `not_a_group_member` and sees nothing). An archived channel is read only: `channel_archived`, a running call ends with reason `closed`. Deleting the channel or the space ends its calls the same way. | No space-specific code in the call path: the audience function reads `GroupMembers`, which is authoritative for both kinds. |
| G16 | **Versions**: every call has a `version` that grows with each roster change; `joined`, `state`, `ended` and the `sync` entries carry it. A client drops a `state` older than the last one it applied for that call, and never lets an ended call come back. `ended` with reason `removed` is not the end of the call (only this device left the audience): the client drops the banner and keeps the version, and a later `state`, `sync` or `joined` of the same call (the person was added back) is applied. The server always broadcasts the roster as it is at send time. | Two people answering a ring at the same moment is the normal case; their two broadcasts can overtake each other, and a client that applied the older one last closed a live peer connection for good. |
| G17 | **Blocks**: no ring and no push to somebody who blocked the starter. Between two participants of whom EITHER blocked the other, `offer`, `answer` and `ice-candidate` are accepted and dropped in BOTH directions (no oracle, like messages). Both may be in the same call, without media between them. The pair is decided by each session description (a DB query) and recorded in the roster; the ICE candidates after it follow that record. A block made DURING a call (`PUT /blocks/{id}`, from any device of the blocker) sets that record at once in every call both are in and sends `GroupCall {type:"drop"}` to the blocker's participating device, which closes its connection to the other; the blocked side is told nothing and sees a connection that failed. | Same rule as messages. Refusing the join would tell the blocked person about the block. ICE too, because a candidate carries network addresses: the blocker's must not reach the person they blocked. |
| G18 | **Ghost participants heal**: a client that sees ITS OWN device listed in a call it is not in (a leave that never reached the server, an app restart, a page reload) sends `LeaveGroupCall`. The server honours a leave from another connection than the one the call lives on only when that connection is gone (in its grace); until the server saw it close, the grace removes the ghost. | Otherwise the ghost holds a seat and keeps the call and everybody's banner alive while that device stays online. A second browser tab of the same device sees the same roster and sends the same leave: it must not end the first tab's call. |
| G19 | **1:1 calls are unchanged in 1.7.0**: they still ring and run on the phone (primary) only. "Ring every device of the callee, first answer wins" needs a server-side fork of the released ringing path (pending calls, CallKit, PushKit cancel); it is the next package, see section 9. | Stated as a limit, not hidden: it edits the 1:1 relay and cannot be proven on a host without an iOS build. |

## 1. Hub methods (client -> server)

All return nothing (the client transport `HubTransport.invoke` is `Future<void>`); results come as events (section 2).
Errors are `HubException` messages (the client sees the code in the exception text). The app sends all five through
the hub call deadline of 1.3.0 (a hung socket ends in a `TimeoutException`, never in "joining" for ever).

| Method | Args | Effect | Errors |
|---|---|---|---|
| `StartGroupCall` | `Guid groupId, bool video` | If the group has no call: create one (`callId` = new random Guid, kind = `video`), caller is the first participant, ring (G10). If a call is already running: same as `JoinGroupCall` with its id (no ring, the existing kind wins). Caller receives `joined`; every online device of the audience receives `state`. Leaves any other group call of the calling device first. | `not_a_group_member` (also an unknown group; checked first, so an outsider learns nothing else), `group_call_bot`, `group_call_business_unsupported`, `channel_archived`, `group_call_full`, `group_call_elsewhere`, `business_conversation_required` (P1 policy: the caller against the participants, or against the people about to be rung) |
| `JoinGroupCall` | `Guid groupId, Guid callId` | Adds the caller (idempotent: a participant rejoining is kept, its disconnect grace is cancelled). Caller receives `joined` with the other participants; the audience receives `state`. | as above, plus `group_call_not_found` (ended or wrong id) |
| `LeaveGroupCall` | `Guid groupId, Guid callId` | Removes the caller; last one out ends the call (`ended`, reason `empty`). No-op when not a participant, and from a connection the call does not live on while that one is live (G18). | - |
| `GroupCallSignal` | `Guid groupId, Guid callId, Guid targetDeviceId, string signalType, string payload` | Relays to the target DEVICE's live connection as event `GroupCallSignal`. Dropped silently when the target is offline or there is a block between the two (either way, G17). `signalType` is `offer`, `answer` or `ice-candidate`; payload max 64 KiB (opaque to the server). An `offer` reconciles the roster with the membership first (G4); ICE candidates are checked against the roster only (membership and the pair's block record, no DB query per candidate). | `not_in_group_call` (caller or target not a participant of that call), `invalid_group_call_signal` |
| `RequestGroupCalls` | - | Answers the caller with one `sync` event (G11). Nothing for a bot. | - |

Declining a ring is local only (no server call): the ring has no server state, and a 1:1-style "declined" reply would
tell the caller nothing useful in a group.

## 2. Events (server -> client)

`GroupCall` (one method, discriminated by `type`; unknown `type` values must be ignored by clients):

```json
{"type":"ring",   "groupId":"g", "callId":"c", "callerId":"device", "callerIdentityId":"identity", "video":false, "startedAt":"2026-11-08T10:00:00+00:00"}
{"type":"joined", "groupId":"g", "callId":"c", "version":3, "video":false, "startedBy":"device", "startedByIdentityId":"identity", "startedAt":"...", "participants":[{"deviceId":"d","identityId":"i"}], "maxParticipants":6, "rejoined":false, "rang":true}
{"type":"state",  "groupId":"g", "callId":"c", "version":3, "video":false, "startedBy":"device", "startedByIdentityId":"identity", "startedAt":"...", "participants":[{"deviceId":"d","identityId":"i"}], "maxParticipants":6, "rejoined":false, "rang":null}
{"type":"ended",  "groupId":"g", "callId":"c", "version":4, "reason":"empty"|"removed"|"closed"|"moved"|"switched"}
{"type":"sync",   "calls":[ <state objects> ]}
{"type":"drop",   "groupId":"g", "callId":"c", "deviceId":"other participant"}
```

- `ring`: G10. Not repeated.
- `joined`: only to the device that started/joined, before the `state` broadcast. `participants` = the OTHER
  participants = whom to offer to (G9). `rejoined: true` = the device was still in the roster (reconnect inside the
  grace): the others kept their peer connections, so it offers only to participants it has no CONNECTED pair with
  (a pair that was still being set up is offered again: its answer may have been lost with the connection).
  `false` = a fresh join: the others dropped any old connection to it, so it closes its old ones and offers to
  everybody. `rang` (only on the `joined` of a new call): `false` = the group is above the ring limit, nobody was rung.
- `state`: to every online device of the audience (participants included) on every roster change and on every
  membership change while the call runs (G11); all participants. May repeat the same version.
- `ended`: `empty` when the last participant left (or was dropped after the grace); `removed` only to a device that
  is no longer in the audience (removed member, unlinked device) while in, rung for or shown the call; `closed` when
  the group was deleted, archived or became a business group. Clients treat an unknown reason as a plain end.
  `moved` goes to ONE connection, the one a call lived on, when another live connection of the same device (a second
  browser tab that pressed a call button or Join) took the seat: the call goes on with this device in it, the
  receiver stops its media, sends no leave and keeps the banner. The new connection gets `joined` with
  `rejoined: true`. A refusal instead is not possible: a reconnect overlaps its dying socket and looks the same.
  `switched` also goes to ONE connection, the one a call lived on, when another connection of the same device
  entered a call of ANOTHER group (one call per device, so the device left this one): the call goes on for the
  others, the receiver stops its media, sends no leave, shows that it left and keeps the banner (it may join again).
  Not sent when the same connection switches calls (it tore the old one down itself).
- `sync`: G11. Each entry has the shape of `state`.
- `drop`: G17, only to the participating device of somebody who just blocked another participant. The client
  closes its peer connection to `deviceId` at once, shows that tile as failed and does not repair the pair; both
  stay in the call. Lifting the block does not rebuild the pair (leave and rejoin). Sent again after a `joined`
  with `rejoined: true` for every participant the rejoining person blocks (a block made while its call connection
  was down lost the first one); the server also cuts the signals of every blocked pair of that device then.
- Delivery: `GroupCallSignal` goes to the connection the target's call lives on (the one that started, joined or
  rejoined last), never to another connection of the same device. `GroupCall` events go to EVERY live connection of
  the device (each open tab rings and shows the banner) and to the connection its call lives on (an evicted device:
  the one it lived on). The server tracks all live connections per device; when the newest closes, the newest
  surviving one is the device's connection again (messages and 1:1 signals too), so an older tab is never offline
  while it is open. A push still waiting for a provider slot is not sent once its device left the audience (the
  audience is read again after every membership change of the group and at least every 5 s).
- `version`: G16.

`GroupCallSignal`: `{"groupId":"g","callId":"c","senderId":"device","signalType":"offer","payload":"..."}`.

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

### Call ringing (merged since 1.2) and group calls

Call ringing (`PendingCallStore`, iOS VoIP push, Android data-only ring push, `CallRingCoordinator`) is for 1:1
offers to an offline callee. Group calls deliberately use **only the alert push** above, never the ring push:

- iOS requires every VoIP push to be reported to CallKit as a call; `CallRingCoordinator` would then wait for a 1:1
  `offer` with that `callId` that never comes. Ringing a closed app for a group call needs its own coordinator path
  (accept -> `JoinGroupCall`) and a `callKind`-aware app released first. Not in 1.7.0.
- `CallSignal` / `RelayCallSignalAsync` and the pending call store are not touched by group calls.
- A 1:1 offer that arrives during a group call is answered `busy` (G14), also when it comes through the ring push.
- An alert push cannot be recalled: a device that was offline at the ring keeps its "Incoming call" notification
  after somebody of the same identity answered elsewhere; tapping it opens the chat, whose banner says so.

## 5. Settings (`GroupCalls` section, env `GroupCalls__X`)

| Setting | Default | Meaning |
|---|---|---|
| `GroupCalls:MaxAudioParticipants` | 6 | Participants in a voice group call |
| `GroupCalls:MaxVideoParticipants` | 4 | Participants in a video group call |
| `GroupCalls:ReconnectGraceSeconds` | 20 | How long a participant whose SignalR connection dropped stays in the roster |
| `GroupCalls:MaxRingIdentities` | 12 | A new call rings and pushes the other members only while there are at most this many of them (G10) |
| `GroupCalls:PushConcurrency` | 8 | Call pushes of one ring sent to the providers at the same time (G10) |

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
  mute state in v1), no ICE restart: a pair that is not connected 10 s after its last offer (crossed offers, a lost offer or
  answer, failed ICE) is offered again by the device with the LOWER id, up to 3 times, then its tile shows
  "connection failed" (leaving and rejoining rebuilds it). The device with the higher id waits the same rounds
  and then shows "connection failed" too (about 40 s on both sides; an offer that arrives later still connects); the roster lives in one server instance (scale-out would need a backplane).
- Removal: the server evicts a removed participant from the roster and refuses every new offer with it, and the
  other apps close their connection to it on the resulting `state`. The server cannot cut an established
  peer-to-peer stream; between two modified clients media could continue. Same limit as any mesh call.
- Signalling (offer, answer, ICE, roster) is relayed by the server in the clear and is not authenticated end to end
  with the Signal identity keys, exactly like 1:1 calls today: a malicious server could put itself between two
  devices. Media between honest devices are DTLS-SRTP.
- Membership checks and the in-memory roster are not one transaction: a join and a removal at the same instant can
  admit the removed device for a moment; the next roster event or offer evicts it (G4).
- Two browser tabs share a device id. A second tab does not end the first tab's call, and signals and call events
  keep reaching the tab the call lives on (section 2, Delivery). The banner in the second tab offers no Join; a
  call button pressed there MOVES the call to that tab (`ended moved` stops the first one), and a call of another
  group entered there takes the device out of the first tab's call (`ended switched` stops it). Messages go to the
  newest live connection only; when that tab closes, the older one takes over.
- A block during a call stops the media as soon as the blocker's device handled `drop`. The blocked side keeps
  sending into a closed connection until its ICE times out (nothing is received). A modified client of the BLOCKED
  person cannot keep the pair alive alone; a modified client of the blocker could ignore `drop` (their own choice).
- A group row from before 1.5.0 that still names a companion (the migration left groups alone that would pass the
  fan-out cap) admits that one device only, as for messages. A bot device linked to a human member is outside.
- A server restart (every deploy) ends all running calls; the apps learn it at their reconnect (`sync`, G11).
- Everybody in the call needs 1.7.0: an older app in the same group sees and hears nothing of the call.

## 7. App

- `GroupCallManager` (ChangeNotifier, app-wide, `lib/core/network/group_call_manager.dart`): ongoing calls per group
  (from `state`/`ended`), the incoming ring (45 s local timeout), the active call (local media, one peer per remote
  participant, mute/camera, error codes). A starter alone for 60 s leaves with "Nobody joined"; the 60 s run from
  the admission (`joined`), not from the media, so an unanswered permission prompt cannot keep an empty call alive. On every SignalR
  (re)connect: `RequestGroupCalls()` and, if in a call, `JoinGroupCall` again (G12).
  Identities: names and "is this me" go by `identityId`, the mesh by `deviceId`; the ring stops when a device of
  the same identity appears in the roster, and `joinedElsewhere(group)` drives the banner "in this call on another
  device". Every peer gets a renderer, voice calls too (flutter_webrtc on the web plays remote audio only through
  one). The app publishes capability `gcall1`.
  Camera and microphone: the running call's kind wins (G2), the camera does not. Whoever pressed the telephone
  button and landed in a running video call joins by VOICE: only the microphone is requested (a desktop without a
  webcam or a denied camera permission must still be able to join). The camera is opened when the user turns it on;
  the device then offers again to everybody (a fresh offer replaces the pair). A camera that cannot be opened leaves
  the switch off (`cameraUnavailable`). A device without a local video track in a video call adds a receive-only
  video transceiver to every offer it makes, so it sees the cameras of the others from the first negotiation. The mic and camera switches are applied to every local track when it is
  acquired (they are on screen while TURN and the media permission are still pending). A pending media request is
  abandoned when the user leaves (the event queue never waits for an unanswered permission prompt; tracks that
  arrive later are stopped). Every closed peer connection is also disposed (native resources).
  `joinedElsewhere(group)` is also true for this device listed while the call is not here (another browser tab).
- Chat header of a group or a channel (not business, not read only, at least one other human member; also on a
  linked device): voice and video
  call buttons -> `StartGroupCall` -> `/group-call/<groupId>` (when the chat was left while the server call was
  pending, the entry is undone with a leave: no call without a call screen). A banner "Group call in progress" with Join (or Back to
  call) when a call runs in that group.
- `/group-call/<groupId>`: incoming view (group name, who calls, Join / Decline) or the in-call grid (one tile per
  participant: video or avatar + name + connecting/failed state), toggles mic / sound / camera, Leave.
- `SessionOverlay` opens `/group-call/<groupId>` on a ring (same rules as 1:1: not while locked); a background ring
  shows the local "Incoming call" notification titled with the group name.
- `WebRTCManager`: 1:1 offers get `hangup` "busy" while a group call is active (G14).
- Notification tap (`resolveNotificationRoute`): a channel this identity is a member of opens without a local
  conversation row (a call stores no message, so a quiet channel has none); spaces are rebuilt from local rows on a
  cold start and the server is asked once before the tap ends in "not available". An ordinary group nobody wrote in
  yet (a call is the first thing that happened in it) gets its conversation row from `GET /groups/{id}`, which
  answers only to a member (`ensureGroupConversation`); the same on a ring and on entering a call.
  `SessionOverlay` opens the ring screen only when that ring is still the current one at the frame.

## 8. Tests

Server (shared Postgres, `Hubs/GroupCallHubTests.cs`): ring rules (every device of the other identities, not the
starter's own, bots, muted, blockers, apps without `gcall1`; offline -> one `incoming_call` push), ring limit and a
start that does not wait for a hanging push provider, hanging pushes that neither delay an online ring nor go out
after the call ended, a blocked pair in both directions and all three signal types, a member added (and added
back) during a call gets the roster, joined/state rosters with identities, join cap, relay only
between participants, blocked pair, last leave + `sync` (also empty), versions and joins at the same moment, removal
through `DELETE /groups/..`, a member row deleted behind the server's back (healed by the next offer and join),
business group and bot refused, a linked device starts and joins, second device `group_call_elsewhere`, private
channel vs space owner, leaving the space, archived channel, grace / rejoin / takeover by a sibling device; review 2: a second connection of
the device (leave ignored while the call's connection lives, honoured once it closed, grace only for that connection),
a bot linked to a human member, a companion row from before 1.5.0; review 3: signals and a removal reach the tab
the call lives on after a second tab was opened, a block during a call (`drop` to the blocker only, ICE cut both
ways), a companion left behind by its deleted primary leaves the call; review 4: a call button in a second tab
moves the seat and stops the first tab (`ended moved`), a block made while the blocker's connection was down is
replayed on its rejoin, every open tab hears of calls also after the newer one closed, a waiting push is not sent
to a former member; review 5: a call of another group entered in a second tab stops the tab of the call it
leaves (`ended switched`, through join and through start). The
unchanged 3-argument `CallSignal` stays covered by `MessengerHubTests`.

Core (`signalr_client_test`): the five hub methods end in a `TimeoutException` at the deadline.

App: manager unit tests with fake SignalR/peers (newcomer offers, answers, ICE buffering, roster change closes a
peer, `ended removed`, ring timeout, 1:1 busy; v2: stale `state` ignored, `sync` replaces, ended call never comes
back, ghost leave, renderer per peer in a voice call, ring stopped by a sibling device, names by identity, new error
codes; review 1: voice request into a video call joins camera off, toggles pressed before the media exist, removed
and added back, peer connections disposed; notification tap into a channel without a conversation row;
review 2: voice entry requests no camera and the camera opens on request with a new offer, camera unavailable,
leave with the permission prompt open, rejoin offers again to unconnected pairs, pair repair by the lower id, tap
into a new group without a row, a ring that is over before its frame; review 3: receive-only video on a voice
entry into a video call, both sides of a pair end in failed, the alone timer with the permission prompt open,
`drop` closes one pair without repair; review 4: roster, signals and a removal while the permission prompt is
open, `ended moved`, no offer to a cut pair on a rejoin, a ring that stopped during the notification's name
lookup; review 5: a call first heard of through `state` or `sync` reports its group once so the app creates the
missing conversation row, `ended switched` stops media and peers without a leave and a reconnect does not rejoin),
widget tests for the call screen, the banner, the buttons and the overlay. Real WebRTC cannot run in tests:
media, TURN relay, web audio and iOS are covered only by `docs/acceptance/group-calls.md` (all NOT_RUN).

## 9. Not in 1.7.0: 1:1 calls on linked devices

Today a 1:1 call rings the callee's phone only and the call buttons of a 1:1 chat are hidden on a linked device.
Design for the next package (analysis of 2026-12-19):

- New hub method `CallSignalToIdentity(targetIdentityId, signalType, payload)` (own name; old servers answer "Failed
  to invoke" and the app falls back to `CallSignal(primary)`).
- Server fork store (in memory, like `PendingCallStore`): per call the rung devices and the winner. The offer goes to
  every device of the callee (a companion only with a new capability); ONE aggregated reply to the caller.
- First `answer` wins atomically; the other devices get `cancelled` (and Android `call_cancelled`), a later answer is
  not relayed. `declined` on one device declines for the person; `busy` only when no device is left.
- The legacy `CallSignal` path stays byte for byte; `CallRingingTests` must pass unchanged.
- Open: native dismissal on iOS (PushKit / CallKit) when another device answered, which needs a TestFlight build to
  prove.
