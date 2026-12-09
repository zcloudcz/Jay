# Agent parity (CLI, JSON-RPC, MCP): acceptance status

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-agent-api.md` (epic G, R6).
Status values: `verified` = an automated test or a recorded manual run passed (who and when given);
`unverified` = not run yet (listed in the release notes `docs/acceptance/spaces-release-notes.md`);
`refused` = the feature is deliberately off where it was not verified (fail closed); `platform-disabled`
= the feature does not exist on that platform or provider. No row is blank (sign-off: package S31,
Hermes Dev, 2026-12-09). Automated rows ran on Ubuntu 26.04.1 LTS (kernel 7.0) in the owning package;
rows marked "re-run at the S31 gate" ran again on the integrated branch `feat/spaces`.

## Automated

| Criterion | What | Status | Evidence |
|---|---|---|---|
| AC-G1 | With only the `jay` CLI, an operator token, a running daemon and the explicit profile `AGENT_ALLOW=*`, an agent identity creates a space, a channel, an invite link, ... | verified (live, local API, 2026-12-09, Hermes Dev, S31) | `bots/jay_agent/test/cli_test.dart`; `bots/jay_agent/test/e2e/agent_parity_e2e_test.dart` (S31 live run against a local API, `JAY_E2E_API`). Run: `dotnet run --no-build` of CallType.Api on loopback (continuation run: 127.0.0.1:18880) with a local Postgres 17 and Azurite (no image build), auth rate limit at the production default of 10 per minute (the run makes 5 auth calls); the second identity is a HUMAN client (`jay_agent/test/e2e/human_client.dart`, the app composition of calltype_core without Flutter). Never against beta or production. |
| AC-G2 | `jay mcp` exposes exactly the methods the token may call, and each tool call has the same effect as the CLI command. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/mcp_test.dart` |
| AC-G3 | The MCP and CLI processes never open the bot store or the key file (they work with a store folder they cannot read; test runs them as the sandboxed child of epic D). | verified (automated, Linux, 2026-12-09) | `bots/llm_bridge/test/agent_tools_linux_test.dart` |
| AC-G4 | A run token of a turn started by a sender without scope `agent` cannot call any mutating method except in the conversation of the run, and cannot read anything outside ... | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/scope_test.dart` |
| AC-G5 | Management methods are refused with the default `AGENT_ALLOW`. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/cli_test.dart`, `bots/jay_agent/test/methods_test.dart`, `bots/jay_agent/test/scope_test.dart` |
| AC-G6 | Every mutating call leaves one audit line without message or canvas text. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/scope_test.dart` |
| AC-G7 | The agent's stored history is unreadable without the store key and contains no sensitive form values. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/units_test.dart` |
| AC-G8 | Each row of the parity floor has an automated test; the exclusion list with reasons is in the README. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/parity_test.dart` |
| AC-G9 | A bot cannot join a space through a link created without `allowBots`. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/parity_test.dart`, `server/CallType.Api.Tests/Endpoints/SpaceInvitesTests.cs` |
| AC-G10 | With scope `agent`, a run token still cannot read or write a conversation the initiator is not a member of, nor perform a management action the initiator could not ... | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/scope_mcp_test.dart`, `bots/jay_agent/test/scope_test.dart`, `bots/llm_bridge/test/agent_tools_linux_test.dart` |
| AC-G11 | When the run ends or the initiator's authorization is withdrawn, the token stops working at once and open event polls end. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/scope_test.dart` |
| AC-G12 | A run token cannot make the daemon read a file by path; a file is sent as bytes read by the client inside the model's view. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/scope_test.dart`, `bots/jay_agent/test/units_test.dart` |
| AC-G13 | In a turn with untrusted context, a mutating call outside the current conversation happens only after the initiator pressed Allow. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/scope_test.dart` |
| AC-G14 | The MCP server answers `initialize` with the pinned revision and serves `tools/list` and `tools/call` to the CLI versions recorded in the package README. | verified (automated, Linux, 2026-12-09) | `bots/jay_agent/test/mcp_test.dart` |

## Manual

Manual inventory recorded by Hermes Dev on 2026-12-09 (S31). Where a row names no other tester or
date, this is its recorder and date, not a claim that the manual scenario was executed.

| Scenario | Status | Who, when, notes |
|---|---|---|
| AC-G14 MCP with real Claude Code and Codex CLIs | verified | Hermes Dev, 2026-12-09 (S26): Claude Code 2.1.328 and Codex CLI 0.167.0, recorded in `src/bots/jay_agent/README.md` "Tested CLI versions". |
| Agent tools on macOS and Windows | refused | Tools need a `verified` isolation row (AC-D9 is `refused` on both), so no run token is minted there. |
| `jay run` on Windows | platform-disabled | No named-pipe listener (README "Platforms"). |
