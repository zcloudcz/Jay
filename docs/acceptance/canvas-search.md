# Shared canvas, search filters and `ask:`: acceptance status

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-canvas-search-ask.md` (epic F, R5).
Status values: `verified` = an automated test or a recorded manual run passed (who and when given);
`unverified` = not run yet (listed in the release notes `docs/acceptance/spaces-release-notes.md`);
`refused` = the feature is deliberately off where it was not verified (fail closed); `platform-disabled`
= the feature does not exist on that platform or provider. No row is blank (sign-off: package S31,
Hermes Dev, 2026-12-09). Automated rows ran on Ubuntu 26.04.1 LTS (kernel 7.0) in the owning package;
rows marked "re-run at the S31 gate" ran again on the integrated branch `feat/spaces`.

## Automated

| Criterion | What | Status | Evidence |
|---|---|---|---|
| AC-F1 | The canvas text never appears in a server request or column in clear; the stored blob opens only with the scope key. | verified (automated, Linux, 2026-12-09) | `client/calltype_protocol/test/crypto/space_crypto_test.dart` |
| AC-F2 | Two members who edit different lines at the same time both keep their change (automatic merge). | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/canvas/canvas_flow_test.dart`, `client/calltype_core/test/spaces/canvas_service_test.dart` |
| AC-F3 | Overlapping edits return `conflict` with both texts; nothing is overwritten silently. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/canvas/canvas_flow_test.dart`, `client/calltype_core/test/spaces/canvas_service_test.dart` |
| AC-F4 | With `canvasEdit = admins` a member's publish is refused by the server (403) and a forged blob from that member is refused by every receiver. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/canvas/canvas_flow_test.dart`, `client/calltype_core/test/spaces/canvas_service_test.dart`, `server/CallType.Api.Tests/Endpoints/SpaceBlobsTests.cs` |
| AC-F5 | A bot's turn in a channel of a space carries the current space canvas and channel canvas, and a canvas change reaches the next turn without a bot restart. | verified (automated, Linux, 2026-12-09; re-run at the S31 gate) | `bots/a2a_bridge/test/spaces_context_test.dart`, `bots/calltype_bot/test/spaces_test.dart`, `bots/hermes_bridge/test/spaces_context_test.dart`, `bots/llm_bridge/test/turn_context_test.dart`; `calltype/test/features/spaces/integrated_story_test.dart` (S31 whole story) (app level: the bot reads a channel canvas through the shared reader, and an edit after a key rotation without a restart); `bots/jay_agent/test/e2e/agent_parity_e2e_test.dart` (S31 live run against a local API, `JAY_E2E_API`) (a human client reads the canvas an agent set, verified against the agent key) |
| AC-F6 | Each filter of section 2.1 returns exactly the expected rows of the test database, alone and combined; `before:` and `after:` use local day boundaries. | verified (automated, Linux, 2026-12-09) | `client/calltype_core/test/search/message_search_test.dart` |
| AC-F7 | Search results never contain sensitive form values, control rows or thread event lines. | verified (automated, Linux, 2026-12-09) | `client/calltype_core/test/search/message_search_test.dart` |
| AC-F8 | `ask:` builds an excerpt of at most 50 messages, 20 sources and 16 KiB, shows the actual lines and the bot's data note before sending, always asks for the disclosure ... | verified (automated, Linux, 2026-12-09; re-run at the S31 gate) | `client/calltype/test/features/search/ask_controller_test.dart`, `client/calltype_core/test/search/ask_builder_test.dart`; `calltype/test/features/spaces/integrated_story_test.dart` (S31 whole story) (a source where the bot is not a member is off by default, nothing is sent before the confirmation, the switched-on source reaches the bot in the `ask` object and the body) |
| AC-F9 | An old bot answers an `ask:` message using only the body; a new bridge keeps the excerpt out of its stored history. | verified (automated, Linux, 2026-12-09) | `bots/llm_bridge/test/runtime_threads_test.dart`, `bots/llm_bridge/test/turn_context_test.dart` |
| AC-F10 | `ask:` never includes content of business conversations. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/search/ask_controller_test.dart`, `client/calltype_core/test/search/ask_builder_test.dart` |
| AC-F11 | A member who joins by link while everybody is offline can read the canvas. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/canvas/canvas_flow_test.dart`; `bots/jay_agent/test/e2e/agent_parity_e2e_test.dart` (S31 live run against a local API, `JAY_E2E_API`) |
| AC-F12 | A canvas whose serialized content exceeds 240 KiB (multibyte text, heavy escaping) is refused on the device with `tooLong`; the largest accepted canvas always fits the ... | verified (automated, Linux, 2026-12-09) | `client/calltype_core/test/spaces/canvas_service_test.dart`, `client/calltype_protocol/test/crypto/space_crypto_test.dart` |
| AC-F13 | What is sent by `ask:` is exactly the confirmed selection minus rows that became excluded since the preview; a source the user did not switch on, a business conversation ... | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/search/ask_controller_test.dart`, `client/calltype_core/test/search/ask_builder_test.dart` |
| AC-F14 | An `ask` turn and a turn with a member-written canvas cannot cause a mutating Jay action without the starter's confirmation: the `ask` turn has no tools at all, the ... | verified (automated, Linux, 2026-12-09) | `bots/hermes_bridge/test/spaces_context_test.dart`, `bots/llm_bridge/test/agent_tools_linux_test.dart`, `bots/llm_bridge/test/runtime_threads_test.dart`, `bots/llm_bridge/test/turn_context_test.dart` |
| AC-F15 | After a provider session reset in `hermes_bridge` or `a2a_bridge`, the next turn of that conversation key carries the canvas again. | verified (automated, Linux, 2026-12-09) | `bots/a2a_bridge/test/spaces_context_test.dart`, `bots/calltype_bot/test/group_context_test.dart`, `bots/hermes_bridge/test/spaces_context_test.dart` |

## Manual

Manual inventory recorded by Hermes Dev on 2026-12-09 (S31). Where a row names no other tester or
date, this is its recorder and date, not a claim that the manual scenario was executed.

| Scenario | Status | Who, when, notes |
|---|---|---|
| `ask:` against a real bot with a real provider (data note shown, answer uses the excerpt) | unverified | Not run (needs a beta build with S20 and a bridge release). Listed in the release notes. |
