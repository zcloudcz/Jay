# Owner-signed bot delegation: acceptance status

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md` (epic C, R2).
Status values: `verified` = an automated test or a recorded manual run passed (who and when given);
`unverified` = not run yet (listed in the release notes `docs/acceptance/spaces-release-notes.md`);
`refused` = the feature is deliberately off where it was not verified (fail closed); `platform-disabled`
= the feature does not exist on that platform or provider. No row is blank (sign-off: package S31,
Hermes Dev, 2026-12-09). Automated rows ran on Ubuntu 26.04.1 LTS (kernel 7.0) in the owning package;
rows marked "re-run at the S31 gate" ran again on the integrated branch `feat/spaces`.

## Automated

| Criterion | What | Status | Evidence |
|---|---|---|---|
| AC-C1 | A list signed by anyone but the pinned root owner changes nothing on the bot and gets no answer. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_flow_test.dart` |
| AC-C2 | After the owner publishes a grant `chat` for identity X, X's 1:1 message starts a turn without a bot restart; after the owner revokes it, X's next message starts none. | verified (automated, Linux, 2026-12-09; re-run at the S31 gate) | `bots/calltype_bot/test/delegation_flow_test.dart`, `bots/calltype_bot/test/delegation_test.dart`, `bots/llm_bridge/test/delegation_test.dart`; `calltype/test/features/spaces/integrated_story_test.dart` (S31 whole story) (app level over the real inbox and hub fake: enrollment answer, signed grant verified by the bot side with the owner key, `applied`, revoke = version 2 without the grant) |
| AC-C3 | X with `chat` only cannot run an action, press an approval button, steer another person's run or choose a model. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart`, `bots/hermes_bridge/test/delegation_test.dart`, `bots/llm_bridge/test/delegation_test.dart` |
| AC-C4 | A rejected list returns a reason code and detail; with `clock_skew` the answer carries the bot's time. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart`, `client/calltype_protocol/test/messaging/bot_delegation_messages_test.dart` |
| AC-C5 | A bot with no signed list (mode `legacy`) behaves exactly as before this epic for every existing test of the three bridges. | verified (automated, Linux, 2026-12-09) | `bots/a2a_bridge/test/delegation_test.dart`, `bots/hermes_bridge/test/delegation_test.dart`, `bots/llm_bridge/test/delegation_test.dart` |
| AC-C6 | The bot identity (device id, handle, keys) is unchanged by any number of list changes. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_flow_test.dart`, `bots/calltype_bot/test/delegation_test.dart` |
| AC-C7 | The list and its scopes never appear in a server request body, URL or column (only the inbound policy ids do). | verified (automated, Linux, 2026-12-09) | `server/CallType.Api.Tests/Endpoints/BotCommandsEndpointsTests.cs` |
| AC-C8 | A grant for a space lets every current member of that space start turns in that space's OPEN channels where the bot is a member, not in its private channels and not in ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart` |
| AC-C9 | A lower `version`, or an equal one with different bytes, is rejected with `stale_version`; the same bytes again are answered `applied` without any change. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart`, `client/calltype_protocol/test/crypto/bot_delegation_test.dart` |
| AC-C10 | The app refuses to show a list returned by the bot whose signature does not verify with the owner's own key. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/bots/bot_delegation_service_test.dart` |
| AC-C11 | In mode `signed`, a handle that is only in `ALLOWED_HANDLES` has no access, and switching `policy.groupMembers` or `policy.publicDm` off stops the corresponding implicit ... | verified (automated, Linux, 2026-12-09) | `bots/a2a_bridge/test/delegation_test.dart`, `bots/calltype_bot/test/delegation_flow_test.dart`, `bots/calltype_bot/test/delegation_test.dart`, `bots/hermes_bridge/test/delegation_test.dart`, `bots/llm_bridge/test/delegation_test.dart` |
| AC-C12 | A list that names more grantees than the relay can admit, or a space or group the bot is not in, is rejected with `invalid_grant` and nothing is stored. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart`, `client/calltype_protocol/test/crypto/bot_delegation_test.dart` |
| AC-C13 | The answer `applied` carries the relay state; with the server unreachable the app shows `applied_delivery_pending`, and after a bot restart the relay policy is published ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart`, `client/calltype/test/features/bots/bot_delegation_service_test.dart` |
| AC-C14 | With `BOT_OWNER_KEY` set to another fingerprint the bot refuses to start; without it the state reports `verified: false` and a list that grants `agent` to a third party ... | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_test.dart` |
| AC-C15 | A state answer with no list still carries `root.ownerId` and the fingerprint, and the app offers delegation only when both match the own identity. | verified (automated, Linux, 2026-12-09) | `bots/calltype_bot/test/delegation_flow_test.dart`, `client/calltype/test/features/bots/bot_delegation_service_test.dart` |
| AC-C16 | With two bot devices of which one is offline, the app reports `partial`, never `applied`. | verified (automated, Linux, 2026-12-09) | `client/calltype/test/features/bots/bot_delegation_service_test.dart` |
| AC-C17 (live since 1.6.0) | A linked device that was handed the identity signing key issues and revokes a delegation, and the bot's check with the pinned owner key accepts it; a device without the key, or with a copy that is not the identity's key, shows the list read only. | verified (automated, Linux, 2026-12-18) | `client/calltype/test/features/bots/bot_delegation_service_test.dart`, `client/calltype_core/test/devices/identity_key_sync_test.dart`, `client/calltype/test/features/spaces/companion_link_sync_test.dart` |
| AC-C18 (off mode, as 1.5.0 shipped) | With the switch off: a linked device shows the list read only and every signing call is refused (`notPrimary`), also when a pre-release build left it a copy of the identity key; no device sends or accepts `identity-key`, the app does not publish `idkey1`, and the copy and its served markers are deleted at start. | verified (automated, Linux, 2026-12-18) | `client/calltype/test/features/bots/bot_delegation_service_test.dart`, `client/calltype_core/test/devices/identity_key_sync_test.dart`, `client/calltype/test/features/spaces/companion_link_sync_test.dart` |
| AC-C19 (1.6.0) | A linked device signs only after its own device list was confirmed in that call: offline it is refused (`cannotVerify`), removed while offline it is refused and its copy of the key is deleted; nothing is signed or sent. Grant lists and requests go through the identity-bound relay only: a device the bot removed gets neither. | verified (automated, Linux, 2026-12-18) | `client/calltype/test/features/bots/bot_delegation_service_test.dart`, `client/calltype_core/test/devices/identity_key_sync_test.dart`, `client/calltype_core/test/devices/fanout_sender_test.dart`, `server/CallType.Api.Tests/Hubs/FanoutHubTests.cs` |

## Manual

Manual inventory recorded by Hermes Dev on 2026-12-09 (S31). Where a row names no other tester or
date, this is its recorder and date, not a claim that the manual scenario was executed.

| Scenario | Status | Who, when, notes |
|---|---|---|
| Owner grants and revokes a person from a LINKED WEB app against a real bot | unverified | Not run. Needs a 1.6.0 build on phone and web. |
| 1.5.0: a LINKED WEB app shows the owner's delegation list read only while the phone grants and revokes | unverified | Not run. Needs a 1.5.0 build on phone and web. |
| Owner grants and revokes a person from the app against a real bot on this host | unverified | Not run (no beta build with S22). Listed in the release notes. |
