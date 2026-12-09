# jay_agent: the Jay agent API (`jay` CLI, `jay mcp`, `jay run`)

Contract: `docs/superpowers/specs/2026-12-09-spaces/arch-agent-api.md`.

Everything a person can do in the Jay app, an agent can do for ITS OWN Jay
identity (a bot device with the BOT label): create a space, a channel, a
thread; invite; add a bot; set a topic or the canvas; send, react, send
forms; search. Three ways in, one rule set (`AgentService`):

| Way | Who | Token |
|---|---|---|
| `jay <noun> <verb>` | the operator of the host, scripts | operator token (`state/agent.token`) |
| `jay mcp` (MCP stdio) | MCP clients: Claude Code, Codex, Hermes, ... | operator token, or a RUN token from a bridge |
| JSON-RPC on the socket / hermes_bridge `POST /rpc` | anything that speaks NDJSON JSON-RPC | either |

The daemon (`jay run`, or a bridge that embeds the service) is the only
process that holds the identity keys, sessions and space keys. The CLI and
the MCP server hold NO key and never open the bot store or the key file:
they read at most the operator token file, and a model's MCP server gets
only `JAY_AGENT_SOCKET` (or `JAY_AGENT_URL`) and `JAY_AGENT_TOKEN`.

## A plain agent

```
jay init --api https://api.jaychat.app --name "Builder" [--state DIR]   # prints the handle
jay run [--state DIR]                                                   # the daemon
jay --state DIR spaces create --name "Release" --json
jay --state DIR channels create --space <id> --name notes --visibility open
jay --state DIR invite create --space <id> --expires 168 --max-uses 25
jay --state DIR send --to <handle|groupId> [--thread <rootId>] "text"   # stdin without text
jay --state DIR react --message <id> --conversation <id> 👍
jay --state DIR canvas set <scopeId> --file notes.md
jay --state DIR search 'from:me in:#release has:link after:7d' --json
jay --state DIR events --follow --json                                 # NDJSON stream
jay --state DIR doctor
```

Default state folder: `~/.jay-agent/state` (or `JAY_STATE_DIR`). As a service:
`infra/bots/jay-agent.sh --name "Builder" [--allow '*']` (systemd user unit on
Linux, launchd agent on macOS; Windows: not yet, see below).

Every command is exactly one method of `lib/src/methods.dart`. Flags are the
params in kebab case (`--max-uses` -> `maxUses`), lists are comma separated,
objects are JSON. `--json` prints the JSON-RPC result. Exit codes: 0 ok,
2 usage, 3 forbidden or unauthorized, 4 not found, 5 conflict, 6 offline
(`agent is not running (jay run)`), 1 other.

Settings of `jay run` (environment): `AGENT_ALLOW` (default: read and write
only, NO management; `*` for everything), `AGENT_CONFIRM`, `AGENT_DM`,
`AGENT_HISTORY` (default `on` here, an encrypted `state/history`),
`AGENT_HISTORY_DAYS` (30), `AGENT_FILE_ROOT`, `AGENT_FILE_MAX_BYTES`.

## MCP

`jay mcp` speaks MCP over stdio, pinned revision `2025-06-18` (also answers
`2025-03-26` and `2024-11-05` as asked). Tools: exactly the methods the
token may call now (`jay_messages_send`, `jay_spaces_create`, ...);
`notifications/tools/list_changed` when that changes (a run scope that lost
`agent`, a token that died). Results are `content: [{type: text, text:
<JSON>}]`, failures `isError: true` with `{code, error, detail}`.

A plain agent in an MCP client:

```json
{"mcpServers": {"jay": {"command": "/path/to/jay", "args": ["mcp", "--state", "/path/to/state"]}}}
```

### Tested CLI versions (AC-G14)

| Client | Version | How | Result |
|---|---|---|---|
| Claude Code | 2.1.328 | `claude -p --tools "" --mcp-config <file> --strict-mcp-config --allowedTools mcp__jay__jay_messages_send,...` against the daemon (2026-12-09) | tool call delivered the message; `${VAR}` in the config env is expanded, the CLI's environment is inherited |
| Codex CLI | 0.167.0 | `codex exec -c mcp_servers.jay.{command,args,env_vars,enabled_tools,default_tools_approval_mode="approve"}` (2026-12-09) | tool call delivered the message; without `default_tools_approval_mode` exec denies every MCP call ("requires approval") |

Bridge wiring (`AGENT_TOOLS`) is in `llm_bridge` (CLI providers),
`hermes_bridge` (`POST /rpc`), and refused in `a2a_bridge` (remote agent).
Tools exist only where key isolation is `verified` for the platform and the
bridge (Linux today); in mode `unisolated` or on a `refused` platform
`AGENT_TOOLS=on` is refused at start and no run token is minted.

## Exclusions (parity floor, owner question Q12)

| App action | Why not in v1 |
|---|---|
| Voice and video calls | No media stack in the daemon. |
| Device linking, account registration, backup, MFA | Interactive ceremonies of a person; an agent identity is one device without an account. |
| Business mode administration, operator moderation | Separate roles with their own rules. |
| Blocking and reporting | Next step. |
| Bot delegation management (grant, revoke) | Needs the root owner's primary device and a person's decision; an agent must not extend its own or another bot's rights. |
| Public one-way channels beyond `postToChannel` | Not part of this request. |
| `spaces.moveGroup` (A13) | In the table, but the daemon answers `server_error` / `not_supported` until calltype_core has the client flow (new channel key, sealed state). |

## Platforms

- Linux, macOS: Unix socket `state/agent.sock` (mode 600, folder 700).
- Windows: `jay run` refuses to start (dart:io serves no named pipe; the
  FFI listener with a service-user ACL is not built). The CLI and `jay mcp`
  work there only against an HTTP endpoint (`JAY_AGENT_URL`, hermes_bridge
  `/rpc`). Use WSL for a plain agent.

## Tests

`dart test` in this folder: `methods_test`, `units_test`, `scope_test` (direct
JSON-RPC) and `scope_mcp_test` (the SAME scope tests through the MCP server),
`parity_test`, `mcp_test` (initialize per revision, tools/list, tools/call,
list_changed, the real binary over stdio), `cli_test` (parsing, exit codes,
AC-G1 against the fakes), `daemon_test`, `exposure_test`. The sandboxed
end-to-end run (fake Claude, real `jay mcp`, real bubblewrap) is
`llm_bridge/test/agent_tools_linux_test.dart`.
