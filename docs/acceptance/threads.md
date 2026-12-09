# Threads: acceptance status

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-threads.md` (epic B, R1).
Status values: `verified` = an automated test or a recorded manual run passed (who and when given);
`unverified` = not run yet (listed in the release notes `docs/acceptance/spaces-release-notes.md`);
`refused` = the feature is deliberately off where it was not verified (fail closed); `platform-disabled`
= the feature does not exist on that platform or provider. No row is blank (sign-off: package S31,
Hermes Dev, 2026-12-09). Automated rows ran on Ubuntu 26.04.1 LTS (kernel 7.0) in the owning package;
rows marked "re-run at the S31 gate" ran again on the integrated branch `feat/spaces`.

## Automated

| Criterion | What | Status | Evidence |
|---|---|---|---|
| AC-B1 | A message with a valid `thread` key is stored with `threadRootId` and does not raise the conversation's main unread count. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_inbox_test.dart` |
| AC-B2 | An old app (frozen 1.0.0 build 10 receiver) stores a thread reply and a thread event as normal text messages and acks them. | verified (automated, Linux, 2026-12-09; re-run at the S31 gate) | `client/calltype/test/compat/v1_0_0_b10/threads_s10_test.dart`; `calltype/test/compat/v1_0_0_b10/integrated_s31_test.dart` (S31, frozen 1.0.0 build 10) (a bot answer inside a thread is a quoted reply for build 10) |
| AC-B3 | `rename` and `archive` from a member who is neither the creator nor a group admin change nothing and leave no system line. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_flow_test.dart`, `client/calltype/test/features/threads/thread_inbox_test.dart` |
| AC-B4 | Two `start` events for one root converge to the same title and creator on every device, whatever the arrival order, and so does every permutation of `rename`, `archive` ... | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_inbox_test.dart`, `client/calltype/test/features/threads/thread_log_test.dart` |
| AC-B5 | A reply sent by a new client into an archived thread is preceded by `unarchive` and reopens the thread on every device; a reply from an old client or old bot leaves it ... | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_flow_test.dart`, `client/calltype/test/features/threads/thread_inbox_test.dart` |
| AC-B6 | For a thread message the sender calls the loud fan-out only for devices of participants and mentioned identities and the silent fan-out for all other declared devices, ... | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_flow_test.dart` |
| AC-B7 | Opening a thread on one device clears its unread on the user's other new devices (`read-state` v2) and changes nothing on an old device. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_flow_test.dart`; `calltype/test/compat/v1_0_0_b10/integrated_s31_test.dart` (S31, frozen 1.0.0 build 10) (build 10 drops `read-state` v2: no row, unread unchanged) |
| AC-B8 | A bot answers inside the thread it was asked in, and two threads of one channel are handled concurrently with separate histories (`llm_bridge`) and separate sessions ... | verified (automated, Linux, 2026-12-09; re-run at the S31 gate) | `bots/hermes_bridge/test/spaces_context_test.dart`, `bots/llm_bridge/test/runtime_threads_test.dart`, `bots/llm_bridge/test/turn_context_test.dart`; `calltype/test/features/spaces/integrated_story_test.dart` (S31 whole story) (app level: the bot answers inside the thread, members see it in the thread, not in the timeline); `bots/jay_agent/test/e2e/agent_parity_e2e_test.dart` (S31 live run against a local API, `JAY_E2E_API`) (a human client receives the start event and the thread reply) |
| AC-B9 | In a thread whose root addressed the bot, a human's follow-up without a mention starts a turn; another bot's follow-up does not. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/threads_test.dart` |
| AC-B10 | The server sees no thread field: hub arguments and stored rows are identical in shape to a normal group message (test compares the captured calls). | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_flow_test.dart`, `client/calltype_core/test/network/signalr_client_test.dart` |
| AC-B11 | The offline push limits of section 4 hold exactly as stated (a participant with `notify = none` is pushed, a non-participant with `notify = all` is not, two threads ... | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_notifications_test.dart`, `server/CallType.Api.Tests/Services/PushDeliveryTests.cs` |
| AC-B12 | When the membership changes between the two legs of a split fan-out, every current device gets the message once and no device is pushed twice. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/threads/thread_flow_test.dart` |
| AC-B13 | With `BOT_MAX_PARALLEL_RUNS_PER_GROUP=2` a third thread's turn waits; one thousand messages that name different unknown roots without addressing the bot create no queue, ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/threads_test.dart` |

## Manual

Manual inventory recorded by Hermes Dev on 2026-12-09 (S31). Where a row names no other tester or
date, this is its recorder and date, not a claim that the manual scenario was executed.

| Scenario | Status | Who, when, notes |
|---|---|---|
| Offline push of a thread reply on a real phone (participant loud, others silent) | unverified | Not run on a device; the provider-level behaviour is covered by `PushDeliveryTests` and `thread_notifications_test.dart`. Listed in the release notes. |
