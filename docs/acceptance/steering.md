# Steering, queue, stop and per-message model: acceptance status

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md` (epic E, R4).
Status values: `verified` = an automated test or a recorded manual run passed (who and when given);
`unverified` = not run yet (listed in the release notes `docs/acceptance/spaces-release-notes.md`);
`refused` = the feature is deliberately off where it was not verified (fail closed); `platform-disabled`
= the feature does not exist on that platform or provider. No row is blank (sign-off: package S31,
Hermes Dev, 2026-12-09). Automated rows ran on Ubuntu 26.04.1 LTS (kernel 7.0) in the owning package;
rows marked "re-run at the S31 gate" ran again on the integrated branch `feat/spaces`.

## Automated

| Criterion | What | Status | Evidence |
|---|---|---|---|
| AC-E1 | With a `native` provider, a second message from the run's initiator reaches the running provider process and gets 🧭; no second run starts. Proven with the fake CLI and ... | verified (automated, fake native provider); real provider: see Manual | `bots/calltype_bot/test/run_control_test.dart`, `bots/calltype_bot/test/steering_test.dart`, `bots/llm_bridge/test/steering_test.dart` |
| AC-E2 | With a `queue` provider, the second message gets ⏳, runs after the first finishes, and its answer arrives; nothing is dropped. | verified (automated, Linux, 2026-12-09; re-run at the S31 gate) | `bots/calltype_bot/test/run_control_test.dart`, `bots/calltype_bot/test/steering_test.dart`; `calltype/test/features/spaces/integrated_story_test.dart` (S31 whole story) (app level: queued result with position, stop, the queued message starts as the next run) |
| AC-E3 | A sender who is not the initiator and has no `steer` scope is always queued, also with `mode: interrupt`. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart`, `bots/calltype_bot/test/steering_test.dart` |
| AC-E4 | `/stop` and the Stop button end the run within the kill timeout, the first message gets 🛑, and the next queued message starts; a backend that does not stop is reported ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart`, `bots/calltype_bot/test/steering_test.dart`, `bots/llm_bridge/test/runtime_steering_test.dart` |
| AC-E5 | A message with `run.model` from a sender with scope `model` runs with that model for that run only; the next message without `run` uses the default again. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/steering_test.dart`, `bots/llm_bridge/test/runtime_steering_test.dart`, `bots/llm_bridge/test/steering_test.dart` |
| AC-E6 | A model that is not advertised, or not in the sender's `models`, is ignored with the note and the message is still answered. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/steering_test.dart`, `bots/llm_bridge/test/runtime_steering_test.dart`, `bots/llm_bridge/test/steering_test.dart` |
| AC-E7 | Queued messages survive a bridge restart and are answered in order, each under its own sender's authority. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart`, `bots/calltype_bot/test/steering_test.dart` |
| AC-E8 | An old app can talk to a new bot and a new app to an old bot with no error; the `run` key never reaches the server in clear (it is inside the encrypted payload); an old ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/steering_test.dart` |
| AC-E9 | `GET /devices/{id}/bot-commands` returns the advertised `run` object for a bot that published one and `run: null` otherwise. | verified (automated, Linux, 2026-12-09) | `server/CallType.Api.Tests/Endpoints/BotCommandsEndpointsTests.cs` |
| AC-E10 | Two threads of one channel have independent run states. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart` |
| AC-E11 | A `steer`, `interrupt` or `/stop` that names a run which has ended changes nothing in the run that follows it. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart` |
| AC-E12 | A steer from a sender whose scopes do not cover the running run's privileged scopes is not injected; it runs later as that sender's own turn. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart` |
| AC-E13 | A queued message whose sender lost `chat` or left the conversation before its turn is dropped with a reason the sender receives; it never starts a run. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart` |
| AC-E14 | With `ACK_REACTIONS=off`, and for a run started by another member, the app still knows busy, queue position and the result of the user's own message from the run state; ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/steering_test.dart` |
| AC-E15 | A run cancelled while a mutating action is in flight ends with `sideEffects: unknown`, names the method to the sender, and no reply of that run is sent after the stop. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/run_control_test.dart` |

## Manual (real providers, AC-E1)

Manual inventory recorded by Hermes Dev on 2026-12-09 (S31). Where a row names no other tester or
date, this is its recorder and date, not a claim that the manual scenario was executed.

| Provider | Status | Who, when, notes |
|---|---|---|
| Claude Code (`claude-cli`) native steer | refused | Hermes Dev, 2026-12-09 (S23 spike, Claude Code 2.1.328): a further stream-json user message is queued by the CLI, not consumed by the running turn (fixture `llm_bridge/test/fixtures/steer/claude-2.1.328-not-native.json`). `verifiedNativeSteer` is empty, so the provider ships as `restart`; the queue path stays correct. |
| Codex CLI | platform-disabled | `codex exec` is one-shot: `queue` by design (spec 3.3). |
| Anthropic and OpenAI HTTP | platform-disabled | `restart` by design (spec 3.3). |
| Hermes (`HERMES_STEER=native`) | unverified | S23 read the installed Hermes source (`/v1/runs/{id}/steer`, `/stop`, run id on every SSE frame); no live run against a running Hermes was recorded. Default stays `queue`. Listed in the release notes. |
| a2a | platform-disabled | `queue`; `/stop` maps to `CancelTask`. |
