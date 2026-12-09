# Epic D: bot keys outside the model process (contract)

Status: spec, revised after the architecture review (see "Review log" in `README.md`). Requirement R3.
Decisions D14, D30 in `README.md`. No server change. One additive wire field: the isolation status in
`bot-delegation-state` (`arch-delegation.md` 3.2), for the owner's view.

Rule: only the bridge process holds the Jay identity keys, the ratchet sessions, the store key, the secrets
file and the provider API keys. A model process (Claude Code, Codex, Hermes, an action child, an MCP
server started by a model) can read none of them: not from its environment, not from disk, not from
another process.

## 1. Audit of today (verified in code)

| # | Finding | Source | OS | Severity |
|---|---|---|---|---|
| F1 | A CLI child gets the bridge's whole environment: `Process.start(..., environment: ...)` leaves `includeParentEnvironment` at its default `true`. `run.sh` exports all of `bot.env` (`set -a; . bot.env`), so the child has `BOT_STORE_KEY`, API keys, `BRIDGE_SEND_KEY`. | `src/bots/llm_bridge/lib/src/os_process.dart:39-44`, `infra/bots/jay-new-bot.sh:1030-1032` | all | critical |
| F2 | The Linux sandbox binds the WHOLE bot folder read-write (`--bind $DIR $DIR`): `bot.env` (store key), `data/bot.store`, `data/bot.store.sqlite` (plaintext sessions and pinned identities), `.secrets`, `.llm`. Without actions the bridge and the CLI share this one sandbox; with actions the CLI wrapper uses the same view. | `infra/bots/jay-new-bot.sh:604-660,799-808,1024-1052` | Linux | critical |
| F3 | `codex exec --sandbox read-only` cannot write but reads every file it can see, so F2 gives it the store and the key. | `llm_bridge/lib/src/cli_providers.dart:456-471`, spec `2026-11-09-bot-access.md` "Today" | all | critical with F2 |
| F4 | Claude Code runs with `--tools ""` (no file tools), which hides F1-F2 in practice today. Epic G gives models tools (MCP), so this protection must not be relied on. | `cli_providers.dart:319-342` | all | latent |
| F5 | The default CLI working directory `<store>.cli` is inside the data folder, next to the store. | `llm_bridge/lib/src/config.dart:395,402` | all | medium |
| F6 | macOS: no sandbox, only a warning. Windows: no sandbox, only a warning; the CLI runs as the same user and can read the whole profile. | `jay-new-bot.sh:830`, `jay-new-bot.ps1:428-437` | macOS, Windows | high |
| F7 | Action children (`LLM_ACTIONS`) inherit the environment too (secrets are merged on top) and get no working directory. | `llm_bridge/lib/src/actions.dart:312-336,368` | all | medium |
| F8 | In the non-split Linux mode the bridge is process 1 of the sandbox's PID namespace, so a child can read `/proc/1/environ` (the store key) even with a clean environment of its own. | `jay-new-bot.sh` `write_sandbox`, `run.sh` launcher | Linux | high |
| F9 | Docker image: the model CLI runs in the same container, as the same user `bot`, with the same environment and `/data`. | `src/bots/llm_bridge/Dockerfile:35-42` | Docker | high |
| F10 | `hermes_bridge`: Hermes is a separate process (HTTP), but when it runs as the same OS user its file tools can read the bridge's store folder and `bot.env`. The loopback `/send` endpoint is protected by `BRIDGE_SEND_KEY` (a capability, not key material). | `hermes_bridge/bin/hermes_bridge.dart:271-283,418-431` | all | high where the user is shared |
| F11 | `a2a_bridge`: the agent is remote; local state `<store>.a2a.json` is plaintext (context ids, no keys). No model process on this host. | `a2a_bridge/lib/src/state_store.dart:122-138` | all | low |
| F12 | `EncryptedFileStore` never sets a file mode; it relies on the installer's `umask 077` and folder mode 700. The secrets file does `chmod 600`. | `calltype_bot/lib/src/encrypted_file_store.dart`, `secrets.dart:102-109` | Unix | low |
| F13 | The store key sits in `bot.env` together with ordinary settings, and in the service environment (`/proc/<pid>/environ` of the bridge, readable by the same user). | `jay-new-bot.sh:233-234,857` | all | medium |

Not a finding: the API providers (`anthropic`, `openai`) send text over HTTP and have no local process.

## 2. Target architecture

```
bridge process (trusted)                         model child (untrusted)
  state/  store, .sqlite, secrets, key, history    work/<conversation>/  (only writable place)
  holds keys, signs, sends                         cwd = work dir, minimal env
  agent socket (epic G) <------ capability token ---- MCP client / jay CLI
```

### 2.0 Isolation modes (no bypass inside the protected mode)

A bridge runs in exactly one of two modes, reported at every start, by `--doctor` and to the owner
(`isolation.mode` in `bot-delegation-state`):

| Mode | When | Behaviour |
|---|---|---|
| `required` (protected) | Default for every NEW bot store, and whenever `ISOLATION=required` is set. Applies to every deployment with a local model process: CLI providers, actions, and `hermes_bridge` with a local Hermes. | Fail closed. The probe (K5) must pass or the bridge exits with code 78. There is NO switch that lets a protected bridge start a model that can read protected state. Owner-visible status `verified`. |
| `unisolated` (legacy) | Only for a bot store that an OLDER runtime created (it has no `isolation-epoch` marker) and whose probe fails, or when the operator writes `ISOLATION=unisolated` explicitly. It exists because an upgrade must not stop bots that run today (the Buzz bug "upgrade silently loses agents"), among them same-user Hermes installs. | The bridge starts and behaves as before this epic, with K1 and K2 still applied. It is never called protected: a warning at every start and in `/help` for owners, owner-visible status `unisolated`, and the features that would raise the damage stay OFF and cannot be switched on: agent tools (`AGENT_TOOLS`, epic G), sensitive forms and the secrets file for model-driven flows, and grants of `agent` or `secrets` to anybody but the root owner (`invalid_grant`, detail `unisolated`). Codex is refused in this mode (its read-only mode still reads files). |

A rerun of the installer moves an old bot to `required` when the probe passes on that machine and writes
the marker; it never writes `ISOLATION=unisolated` by itself. API-only bots (no local model process) report
`not_applicable`. The former `ALLOW_UNISOLATED_MODEL` idea is dropped: a flag that weakens the protected
mode does not exist.

### 2.1 Rules (all operating systems)

| # | Rule |
|---|---|
| K1 | Child environment is built from an allowlist, never inherited: `includeParentEnvironment: false`. Allowlist: `PATH`, `HOME`, `USER`, `LOGNAME`, `LANG`, `LC_*`, `TZ`, `TERM`, `TMPDIR`; Windows: `SystemRoot`, `SystemDrive`, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`, `ProgramData`, `ProgramFiles*`, `PATHEXT`, `ComSpec`, `TEMP`, `TMP`, `NUMBER_OF_PROCESSORS`, `PROCESSOR_ARCHITECTURE`. Plus what the launch plan adds on purpose (`CODEX_HOME`, `CLAUDE_CONFIG_DIR`, `JAY_BRIDGE_CMDLINE`, the per-run `JAY_AGENT_*` of epic G, action secrets). No variable whose name starts with `BOT_`, `LLM_`, `HERMES_`, `A2A_`, `BRIDGE_`, or ends with `_KEY`, `_TOKEN`, `_SECRET` unless the plan adds it. Implemented once in `calltype_bot/lib/src/child_env.dart` (`childEnvironment({required Map<String,String> parent, Map<String,String> extra})`) and used by `LaunchPlan`, actions and every other `Process.start` in `src/bots`. |
| K2 | Secrets come from files, not from the environment: `BOT_STORE_KEY_FILE` (path to a file with the base64 key), `LLM_API_KEY_FILE`, `HERMES_API_KEY_FILE`, `A2A_TOKEN_FILE`, `BRIDGE_SEND_KEY_FILE`. The `*_FILE` variant wins. The plain variables keep working (old installs, Docker secrets) with one warning line at start. The installer writes the files and no longer puts secrets into `bot.env`. |
| K3 | Folder layout of a native bot: `~/.jay-bots/<slug>/state/` (mode 700: `bot.store`, `bot.store.sqlite`, `bot.store.secrets`, `bot.store.llm`, `bot.key`, `provider.key`, `agent.sock`), `work/` (model working directories, one sub-folder per conversation key, wiped at start), `login/<cli>/` (the model CLI's own login, K9), `app/`, `bot.env` (no secrets), `run.sh`, `sandbox.sh`, `bot.log`. `LLM_CLI_WORKDIR` defaults to `<bot dir>/work`, never inside `state/`. A rerun of the installer moves an existing `data/` to `state/` and the key out of `bot.env`; the identity is kept (test with a store fixture). |
| K4 | The model child and every action child start through ONE launcher seam (`ModelLauncher` in `calltype_bot/lib/src/model_launcher.dart`) that wraps the command in the OS isolation of section 3. The bridge itself is not inside that isolation. |
| K5 | Start-up probe (fail closed). Before the first turn, for every CLI provider and when actions exist, the bridge runs a probe THROUGH the same launcher, with the same user, mounts and environment as a real model child. ONE function `protectedPaths(config)` returns everything that must be unreachable, from the ACTUAL configuration (also when the store lives outside the default layout): the store, its `.sqlite` with `-wal` and `-shm`, `bot.key`, `provider.key`, the secrets file, the LLM history, the steering queue file, `history.store`, `agent.token`, the operator socket, `agent-audit.log`, `bot.env`, `run.sh`, `bot.log`, and the `state/` folder itself. The probe (a) tries to open each path, a file nested below `state/`, and to list `state/`; (b) tries to create a file outside `work/`; (c) prints the NAMES of its environment variables; (d) checks the process boundary: reading `/proc/<bridge pid>/environ` and `/proc/<bridge pid>/mem` on Linux, attaching to the bridge process where the OS has such a call. Pass = every read, list, write and attach fails and no forbidden variable name is present. Fail = exit code 78 and a message that names what was reachable (mode `required`), or the legacy mode of 2.0 for an old store. The probe never prints file contents. The same list drives the tests and AC-D2, so the claim and the check cannot differ. |
| K6 | Files written by the bridge get mode 600 and folders 700 where the OS has modes (`EncryptedFileStore`, history, state JSON, logs); on Windows the bot folder ACL from the installer. |
| K7 | Logs and error texts never contain key material; existing scrubbing of secrets (`actions.dart`) is extended to the store key and API keys. |
| K8 | The agent socket and token given to a model (epic G) are capabilities limited by scopes; they are the only way a model can cause a signed Jay action. They are handed out only in mode `required` with a passed probe. |
| K9 | Separate credentials and mounts. The model CLI's own login (Claude Code, Codex) lives in a per-bot folder `<bot dir>/login/<cli>/` (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`), created by the installer (a fresh login, or a copy of the two credential files the operator names). The user's own `~/.claude` and `~/.codex` trees are never mounted or granted: they hold the operator's other projects. The provider API key of an API provider stays in `state/provider.key`, never in a model's view. |
| K10 | The launcher refuses a launch plan in which any mount, bind or ACL grant covers a protected path, is a parent of one, or lies below `state/` (checked on resolved real paths). A layout mistake therefore fails at start, not silently at run time. |

### 2.2 Bridge specifics

| Bridge | Change |
|---|---|
| `llm_bridge` CLI providers | K1-K5. Images for Codex and the system prompt file are written into the per-conversation work folder. |
| `llm_bridge` actions | K1, K4. Working directory = `work/actions`. `${secret:name}` and `${secret-env:name}` keep working: they are added by the plan on purpose. |
| `hermes_bridge` | K2, K6, and the modes of 2.0: Hermes is a model process with file tools, so a local Hermes counts exactly like a CLI child. At start the bridge decides whether Hermes can read its state: `HERMES_URL` is not loopback = remote, `not_applicable`; loopback = it compares the owner (uid) of the process listening on that port with its own (Linux `/proc`, macOS `lsof`; undeterminable = treated as shared). Shared user in mode `required`: exit code 78, naming the fix. The fix is the installer option `--bridge-user <name>` (Linux, macOS), which installs the bridge as a system service under its own OS user with a `state/` folder Hermes' user cannot read (default for new installs with a local Hermes), or containers: bridge and Hermes in separate containers with separate volumes (compose recipe). An existing same-user install keeps running in mode `unisolated` with the limits of 2.0 until the operator reruns the installer. Do not stop or restart the running `hermes-gateway` or `jay-bridge` services while developing this. |
| `a2a_bridge` | K2, K6. State file moves into `state/`. |
| `jay_archiver` | K2, K6. No model. |
| Docker images | The image has two users: `bot` (owns `/data`, mode 700) and `model` (no access to `/data`). The CLI is started as `model` through `sudo -u model` restricted by a sudoers line to the CLI binaries, with the K1 environment and `/work` as its only writable folder. API-only bots do not need it. The probe (K5) runs in the image test. |

`jay-bot doctor` (new sub-command of each bridge binary, `--doctor`): prints folder modes and owners,
whether secrets are still in the environment, the result of the probe per provider, the isolation backend
in use, and (hermes) whether a process of the same user listens on `HERMES_URL`'s port. Exit 0 only when
everything passes.

## 3. Isolation per operating system

The developer must verify each mechanism on a real machine of that OS with the probe before the claim is
documented. Where the first choice does not pass, use the next one; never document isolation that the
probe did not prove.

### 3.1 Linux (bubblewrap, exists)

`sandbox.sh` is rewritten to a MODEL view and always wraps only children (the "split" mode becomes the
only mode):

- An explicit filesystem ALLOWLIST on an empty root, never the whole host: `--tmpfs /`, then read-only
  binds of exactly `/usr`, `/bin`, `/sbin`, `/lib`, `/lib64` (those that exist), `/etc/ssl`,
  `/etc/ca-certificates`, `/etc/resolv.conf`, `/etc/hosts`, `/etc/nsswitch.conf`, `/etc/passwd`,
  `/etc/group`, `/etc/localtime`, `/etc/alternatives`, plus the resolved install folder of the CLI and of
  its interpreter (for example an `nvm` or `~/.local` path, bound read-only at the same path). `--dev /dev`,
  `--proc /proc`, `--tmpfs /tmp`, `--tmpfs /run`. Nothing else of `/home`, `/root`, `/var`, `/opt`, `/srv`,
  `/mnt` or other bot folders exists inside, so protection does not depend on where the operator keeps
  data. An extra read-only path needs an explicit `SANDBOX_RO_PATHS` entry, which K10 checks.
- `--bind <bot dir>/work <bot dir>/work` (read-write) and `--bind <bot dir>/login/<cli>
  <bot dir>/login/<cli>` (the per-bot CLI login of K9, read-write). The bot folder itself is NOT bound:
  `state/`, `bot.env`, `run.sh`, logs do not exist in the view.
- `--unshare-user --unshare-pid --unshare-ipc --die-with-parent --new-session`, and new: `--clearenv`
  followed by `--setenv` for the K1 allowlist (belt and braces with K1).
- The bridge runs outside bwrap under the systemd user unit with `NoNewPrivileges=yes` (works today).
  Because the child has its own PID namespace it cannot see the bridge's `/proc` entry (fixes F8).
- No bwrap available: CLI providers and actions refuse to start (K5, mode `required`).

### 3.2 macOS

1. First choice: `sandbox-exec -f <bot dir>/model.sb` with a generated profile: `(allow default)`,
   `(deny file-read* file-write* (subpath "<home>"))`, then allow rules for `<bot dir>/work`, the CLI
   install folder, the interpreter, the CLI login folders, and `(deny file-read* (subpath "<bot dir>/state"))`
   last. `sandbox-exec` is deprecated by Apple but present; verify on the target macOS versions.
2. Second choice: a dedicated OS user for the model (`sudo -u _jaymodel`, created by the installer with one
   elevation), `state/` mode 700 owned by the service user.
3. Neither passes the probe: K5 refuses CLI providers.

As built (package S14): see section 8. Status `refused` (no real Mac run yet).

### 3.3 Windows

No bwrap equivalent ships with Windows. Candidates, in order:

1. A dedicated local account for the model (`jaymodel_<slug>`, created by the installer with one
   elevation, random password kept with DPAPI for the service user). `state\` ACL: the service user only.
   `work\` ACL: both. The child is started with that account's token (`CreateProcessWithLogonW` through
   `dart:ffi`, in `ModelLauncher`), profile not loaded, K1 environment. The CLI login is the per-bot
   `login\<cli>\` folder of K9, granted to that account; the service user's profile is not.
2. A low-integrity or AppContainer launch with `state\` labelled so that the child cannot read it. Only if
   the CLIs work inside it; verify.
3. Neither passes: K5 refuses CLI providers on a new store. An old store falls to mode `unisolated`
   (2.0): Claude Code only with `--tools ""` and without MCP; Codex is refused always (its read-only mode
   still reads).

The CLI login folders are the per-bot ones of K9 on every OS (granted to the model account on Windows,
allowed in the profile on macOS); the user's profile folders are not granted.

Owner question Q8 covers the elevation.

As built (package S15): see section 9. Status `refused` (no real Windows run yet).

## 4. Threats covered and not covered

| Threat | Covered |
|---|---|
| Model reads the store key or API key from its environment | Yes (K1, K2) |
| Model with file tools reads the store, sessions, secrets file | Yes on Linux (3.1), macOS and Windows when the probe passes; refused otherwise |
| Model reads the bridge's memory or `/proc` | Linux: PID namespace. macOS, Windows: separate user where used; otherwise OS default (no debug rights across users) |
| Model sends Jay messages as the bot | Only through the scoped agent socket (epic G) |
| Model exfiltrates what it is shown (prompt, canvas, history) | Not covered: the model must see its input. Network is shared. |
| Operator-defined action misbehaves | Reduced: clean environment, isolation view, only its declared secrets |
| Root or the same-user attacker outside the sandbox | Not covered (host compromise) |
| Hermes on the same OS user | Refused in mode `required` (exit 78) until `--bridge-user` or containers separate them; an existing install runs as `unisolated`, visibly, with agent tools and secrets off |
| A model in mode `unisolated` | NOT covered, by definition: the mode says so to the operator and the owner, and the features that depend on isolation are off |

## 5. Tests

Unit (`calltype_bot`, `llm_bridge`): `childEnvironment` allowlist (forbidden prefixes and suffixes never
pass, `extra` passes, Windows names); `LaunchPlan.start` passes `includeParentEnvironment: false` (seam
test with a fake process starter); `*_FILE` settings win, plain variables warn; work folder default is not
under `state/`; probe logic with a fake launcher (pass, fail per protected path, nested path, folder
listing, write outside `work/`, a forbidden variable name, the process boundary); mode decision (new store
fails closed, old store falls to `unisolated`, `ISOLATION=required` on an old store fails closed, no
variable turns a failed probe into a protected start); features off in `unisolated`; K10 refuses a plan
that mounts a parent of a protected path or a path below `state/`; the store configured outside the
default layout is still in `protectedPaths`; file modes on Unix; secrets scrubbed from logs.

Integration with the REAL launcher (Linux CI, real `bwrap`, real processes): a fake CLI script, started
through the generated `sandbox.sh`, tries every entry of `protectedPaths`, a nested file, a listing of
`state/`, another bot's folder, `/home`, a write outside `work/`, and `/proc/<bridge pid>/environ` and
`/mem`: everything fails and the environment has no forbidden names; the same script outside the sandbox
succeeds (proves the test is able to fail); the per-bot login folder is writable, the user's `~/.claude`
does not exist inside.

Hermes: a fake local Hermes process under the same user makes a new-store bridge exit 78 and an old-store
bridge start as `unisolated`; a non-loopback URL reports `not_applicable`.

Installer (`infra/bots/test-scripts.sh` dry-run matrix): new layout, no secret in `bot.env`, `sandbox.sh`
has no bind of the bot folder and no `--ro-bind / /`, migration from the old layout keeps the identity
(store fixture), macOS profile generated, PowerShell script creates the ACLs. A dry run proves that the
CONFIGURATION is generated as specified; it is never counted as proof of isolation.

Docker: image test runs the real probe as user `model`.

Per OS status (recorded in `docs/acceptance/key-isolation.md`): each of Linux, Docker, macOS, Windows and
"Hermes with `--bridge-user`" is `verified` (the real launcher passed the real probe on that OS, by a test
or by a recorded manual run), or `refused` (not verified: CLI providers do not start in mode `required`
there). Nothing is described as isolated on the strength of a dry run.

## 6. Acceptance criteria

- AC-D1: The environment of a model or action child contains no variable that holds the store key, an API
  key or `BRIDGE_SEND_KEY` (test with a fake CLI on Linux and with the Windows launch plan).
- AC-D2: On Linux, a child started through the generated sandbox with the real launcher cannot read or
  list ANY entry of `protectedPaths(config)` (the same list the probe uses: store, SQLite sessions with
  `-wal` and `-shm`, key files, stored secrets, history, queue, tokens, logs, `bot.env`), nor a file nested
  below `state/`, nor the bridge's `/proc` entries, and can write only under `work/` and its own login
  folder.
- AC-D3: With an isolation backend that lets the probe reach any protected path, a bridge on a NEW store
  with a local model exits with code 78 and names the path, and no setting makes it start as protected. An
  OLD store starts in mode `unisolated`, warns, reports that mode to the owner, and has agent tools,
  model-driven secrets and third-party `agent` and `secrets` grants off.
- AC-D4: After a rerun of the installer on an old layout, the bot has the same device id and handle, the
  key is in `state/bot.key` and `bot.env` contains no secret.
- AC-D5: A bot configured only with `BOT_STORE_KEY` in the environment (old install, Docker) still starts
  and logs one warning.
- AC-D6: In the Docker image the CLI process runs as a user that cannot list `/data`.
- AC-D7: `--doctor` exits non-zero when a secret is in the environment, a protected file is group or world
  readable, or the probe fails.
- AC-D8: No log line, progress message or error text contains the store key, an API key or a stored secret
  value (test greps captured output for known values).
- AC-D9: macOS and Windows: the documented mechanism passes the real probe with the real launcher on a
  real machine and is recorded as `verified`, or the status is `refused` and the docs say plainly that CLI
  providers do not start there in the protected mode. A manual check that was not run stays `refused`.
- AC-D10: `hermes_bridge` on a new store with a local Hermes under the same OS user exits with code 78;
  with `--bridge-user` (or a remote Hermes) it starts and reports `verified` or `not_applicable`.
- AC-D11: The model's view contains no part of the operator's home folder: the user's `~/.claude`,
  `~/.codex` and other bot folders do not exist inside it; the CLI login it uses is the per-bot folder.
- AC-D12: A launch plan with a mount that covers a protected path is refused at start (K10), also when the
  store is configured outside the default layout.
- AC-D13: The owner's app receives the isolation mode of the bot (`verified`, `unisolated`,
  `not_applicable`) in `bot-delegation-state`.

## 7. Implementation notes (package S13, 2026-12-09)

Where the implementation had to be more specific than, or differ from, sections 2 and 3.1:

| Topic | As built | Why |
|---|---|---|
| Settings | `ISOLATION` (`required`/`unisolated`), `ISOLATION_BACKEND` (`bwrap`/`sudo`/`none`; default `bwrap` when `<bot>/sandbox.sh` exists on Linux), `SANDBOX_SCRIPT`, `SANDBOX_RO_PATHS` (`:`-separated), `MODEL_USER`, `JAY_BOT_DIR`. `LLM_API_KEY_FILE` is the PRIMARY provider's key (`state/provider.key`); a fallback API provider uses `<VAR>_FILE` (`state/<provider>.key`). Every secret `<NAME>` also accepts `<NAME>_FILE`. | One reader (`SecretSettings`) for all bridges; a chain can hold two API keys. |
| Bot folder | `JAY_BOT_DIR`, else the parent of a store folder named `state` or `data`, else the store folder itself; the work folder is then `<store folder>.work` so it is never inside the state folder. Docker: `/data` -> bot folder `/`, work `/work`. | Stores outside the default layout keep F5 closed. |
| Work folders | `work/cli` (CLI providers) and `work/actions` (actions), both emptied at start; an explicit `LLM_CLI_WORKDIR` is used as is and never wiped. Per-conversation sub-folders are NOT built yet: the provider interface carries no conversation key; they come with the per-key queues of S17/S18. | Keeps this package inside its scope. |
| Marker | `<store>.isolation-epoch` (content `1`). The bridge writes it before the first start of a new store; the installer writes it for an existing store through `llm_bridge --probe --write-marker` when the probe passes. | |
| `sandbox.sh` interface | `sandbox.sh [--action] [--work DIR] [--rw DIR]... [--ro PATH]... [--print] -- CMD ARGS`. The bridge passes the work folder, the CLI's login folder and `SANDBOX_RO_PATHS`; `--print` prints the bubblewrap argv (NUL-separated), which `BwrapIsolation.mounts` parses for K10. The script refuses (drops) a bind of the bot folder, `state/`, `data/`, `bot.env`, `run.sh`, logs, the home folder or a parent of it, and K10 checks the printed binds again. | One implementation of the view (the script), checked by the bridge. |
| Filesystem allowlist | As 3.1 plus `/lib32`, `/libx32`, `/etc/ld.so.cache`, `/etc/ld.so.conf(.d)`, `/etc/host.conf`, `/etc/gai.conf`. A symlinked top-level folder (`/bin -> usr/bin`) stays a symlink; a symlinked `/etc` entry (`resolv.conf -> /run/systemd/...`) is bound as its real file, because `/run` is empty inside. The command itself is exposed like a CLI (its real folder read-only), so an action can be a script outside `/usr`. | DNS and dynamic linking on current Ubuntu; actions with own scripts. |
| Action view | The model view plus `/run/user/<uid>` (read-write), `/etc/machine-id`, `/var/log/journal`, `/run/log/journal` (read-only); the plan adds `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` on purpose. | `systemctl --user` and `journalctl --user` of the rescue presets must keep working inside the sandbox. |
| Probe | A POSIX shell script run as `/bin/sh -c` through the launcher (works with bwrap and `sudo -u model`). A write outside `work/` counts only when the file reached the HOST folder: inside bubblewrap the parents of bound folders are an empty tmpfs, which is writable but not the host. The bridge creates `state/.probe/nested` before and removes it after, so "a nested file" is a real file. `/proc/<pid>/mem` is checked by opening it; under Yama `ptrace_scope=1` this fails even outside (a child cannot attach its parent), `environ` is the effective check. | |
| K10 vs. mode | A K10 violation is fatal (exit 78) also for an old store; it is a layout mistake, not a missing isolation. | |
| `unisolated` | Children start without an isolation backend (the old behaviour) but with the K1 environment. Codex as the primary provider: exit 78; Codex as a fallback is dropped with a warning. Stored secrets are not handed to actions or sensitive forms. `AGENT_TOOLS` set: a warning that it stays off. `IsolationDecision.allowsGrant` implements the `invalid_grant`/`unisolated` rule for S21. | |
| K6 | Every bridge sets its process umask to 077 at start (`restrictProcessUmask`, FFI); `EncryptedFileStore`, the secrets file and the a2a state file additionally `chmod 600` their temp file before the rename. | The service manager's umask (022) would otherwise leave store files world-readable. |
| K7 | Log lines and stderr of `llm_bridge` and `a2a_bridge` pass `scrubSecrets` with every key value read; provider errors pass `ScrubbingProvider` before they are logged or quoted to the user. | |
| K9 login | A first setup copies ONLY the credential file of the user's own login (`~/.claude/.credentials.json`, `$CODEX_HOME/auth.json`) into `login/<cli>/`; otherwise the script prints the sign-in command with `CLAUDE_CONFIG_DIR` / `CODEX_HOME`. macOS keeps Claude Code's login in the Keychain, so there it is always a fresh sign-in. | |
| Installer | A NEW bot with a CLI provider or actions is refused where nothing isolates it (macOS today, Linux without working bubblewrap), before anything is written. An existing bot continues with a warning. `--provider hermes` keeps its secrets in `bot.env` until `hermes_bridge` reads `*_FILE` settings (S16); its store still moves to `state/`. `CallTypeBot.start` reads `BOT_STORE_KEY_FILE` for every bridge. | |
| Docker | Group `jaywork` (members `bot`, `model`) owns `/work` (setgid, 2770); the bridge widens what the model must read with `IsolationBackend.share`. The sudoers line also allows `/bin/sh` (the probe); the boundary is the `model` user's lack of access to `/data`, not the command list. | |
| `--doctor` | `llm_bridge --doctor` and `a2a_bridge --doctor`; `jay_archiver` is no bridge and has none. | |

## 8. Implementation notes (package S14, macOS, 2026-12-09)

| Topic | As built | Why |
|---|---|---|
| Profile split | The setup script writes the static base `<bot>/model.sb` (resolved CLI and interpreter folders, home deny, state deny last). The bridge never runs `sandbox-exec -f`: `SandboxExecIsolation` reads `model.sb`, appends the launch's folders and then a `(deny file-read* file-write* (subpath ...))` for the state folder and every entry of `protectedPaths(config)` (given and real spelling), and passes the result with `sandbox-exec -p`. | 3.2 named `-f <bot dir>/model.sb`; only the bridge knows the work folder of a launch and the protected paths of the ACTUAL configuration (a store outside the default layout), so the final deny block must be the bridge's. |
| Writes | `(deny file-write*)` then allows for `/dev/null`, `/dev/zero`, `/dev/dtracehelper`, `/dev/tty*`, `/dev/fd/*`, `/private/var/folders` (per-user temp and cache folders of the OS) and, per launch, `work/` and the login folders. The child's `TMPDIR` is `<work>/.tmp`. | Stricter than `(allow default)` alone: the probe's "write outside `work/`" must fail beyond the probe's own targets. |
| Reads | `(allow default)` outside the home folder (system, Homebrew); the home folder denied except the CLI folders (npm: the `node_modules` root; a symlinked CLI also as a literal), the interpreter folders, metadata of their parents. | The CLI must start; the operator's `~/.claude`, `~/.codex` and other bots stay hidden (AC-D11). |
| K10 | `parseSandboxProfileMounts` lists every `allow file-read*`/`file-write*` on a `subpath`/`literal` of the final profile; `ModelLauncher.checkPlan` refuses one that is the state folder or a parent of a protected path. `(allow default)` and metadata allows are not mounts. | A layout mistake fails at start; the final deny block makes the profile safe even then. |
| Status rule | `IsolationBackend.verified`; `macosSandboxVerified` and `macosModelUserVerified` are `false`, `BwrapIsolation` is verified only for `os: linux`. `decideIsolation(backendVerified: false)` treats a passing probe as not passed: new store or marker or `ISOLATION=required` -> exit 78 naming "not verified", old store -> `unisolated`. `--probe` writes no marker with an unverified backend; `--doctor` fails. The setup script keeps refusing new macOS bots while `MACOS_ISOLATION_VERIFIED=0`. | AC-D9: one machine's pass is evidence to record, not a documented mechanism. |
| HostOs seam | `isolationBackendFromEnvironment(env, layout, os:)`, `isolationBackendFor(config, env, os: HostOs)` and `prepareIsolation(..., os:, starter:)`. Without `ISOLATION_BACKEND`: `sandbox-exec` when `SANDBOX_PROFILE` (default `<bot>/model.sb`) exists on macOS. | Unit tests of the macOS plan on Linux CI. |
| Second choice | `--model-user _name` (macOS only, role-account names): `sysadminctl -addUser -roleAccount`, group `jaywork_<slug>` with both users, `chmod +a search` on the folders from the home folder to the bot folder, bot folder 710, `work/` and `login/<cli>/` 2770, read ACLs on CLI and interpreter folders in the home folder, `/etc/sudoers.d/jay-bot-<slug>` = `<user> ALL=(<model user>) NOPASSWD:SETENV: ALL` (checked with `visudo -c`; removed by `--remove`). Bridge: `ISOLATION_BACKEND=sudo`, `MODEL_USER`. | Same boundary as the Docker image: the model user's lack of access to `state/`, not a command list (actions are arbitrary owner commands). |
| Not built | The macOS CLI start check of the setup script runs without the sandbox; Claude Code's Keychain login inside the sandbox is untested; no attach check in the probe on macOS. | To be settled by the real-Mac run. |

## 9. Implementation notes (package S15, Windows, 2026-12-09)

| Topic | As built | Why |
|---|---|---|
| Launch path | `WindowsLogonIsolation` (`ISOLATION_BACKEND=windows-user`, `MODEL_USER`, `MODEL_PASSWORD_FILE` default `state\model.pwd`) wraps a plan as `<bridge exe> --jay-logon-launch --user U --password-file F -- CMD ARGS`. The bridge binary in that mode (first argument, before any setting is read) decrypts the password, calls `CreateProcessWithLogonW` through `dart:ffi` (no profile, `CREATE_SUSPENDED`, Unicode environment block = its own environment, standard handles = its own), puts the child into a job object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, resumes it, waits and exits with its code (126 when it could not start it). | 3.3 placed the call "in `ModelLauncher`". The call returns raw handles, not a Dart `Process` with streams; a helper keeps every provider, timeout and kill path unchanged (the launcher starts an ordinary process). The job object is what ends the model tree on a kill: the child belongs to another account, so `taskkill /T` on the helper would not reach it. |
| Password | Random (24 bytes base64 plus one character of each class), set by the elevated part, stored as `ConvertFrom-SecureString` output (hex of a DPAPI CurrentUser blob). The helper refuses any other format. The elevated PowerShell (possibly another admin account) reads the password from a hand-off file in `state\` granted to Administrators and deletes it; never from a command line. | Only the service user can decrypt it; the model account cannot, even with the file. |
| Account | `jaymodel_<slug>`, cut to the 20 characters of a local account name (`jaymodel_<first 6>_<4 hex of SHA-256(slug)>`); member of Users (the interactive logon right `CreateProcessWithLogonW` needs), hidden from the sign-in screen (`SpecialAccounts\UserList`), password never expires. Created or reset only when it or `model.pwd` is missing, so a rerun asks for no elevation. `-Remove -Yes` removes its grants and the account. | |
| ACLs | Bot folder: inheritance off, service user (SID) and SYSTEM full. `state\`: inheritance off, service user only, explicit deny for the account. `bot.env.json`, `run.ps1`: deny for the account. `work\`, `login\<cli>\`: Modify for the account (inherited by `work\cli`, `work\actions`). CLI and interpreter folders INSIDE the user's profile (npm `%APPDATA%\npm`, a native `claude.exe` and its link target): read and execute, recorded in `SANDBOX_RO_PATHS` (`;`-separated on Windows) so K10 checks them; Program Files is readable by Users already. | Bypass-traverse checking (granted to Everyone by default) lets the account reach `work\` without grants on the parents. |
| Child environment | K1 (Windows allowlist) plus the plan's own variables, then `USERPROFILE`, `HOME`, `APPDATA`, `LOCALAPPDATA`, `TEMP`, `TMP` pointing into the work folder (`.appdata\Roaming`, `.appdata\Local`, `.tmp`). | The allowlist would otherwise hand over the service user's profile paths, which the account cannot open; the profile is never loaded. |
| K10 | `checkMounts(windows: true)` compares Windows path keys (`/` -> `\`, no case, dots resolved, junctions resolved on Windows). The mounts are the `SANDBOX_RO_PATHS` grants plus the work and login folders. | `realPathOf` is POSIX-only; the check must also hold in unit tests on Linux. |
| Probe | `runIsolationProbe` on a launcher with `windows: true` runs Windows PowerShell with `-EncodedCommand`: the same markers as the POSIX probe; the process boundary check is `P handle` (the bridge process opened with full access through `Process.Handle`). `protectedPaths` additionally lists `state\model.pwd`, `MODEL_PASSWORD_FILE`, `bot.env.json`, `run.ps1`, `bot.err.log`. | Windows has no `/bin/sh`; targets are embedded as literals, so no argument quoting can break them. |
| Installer layout | `jay-new-bot.ps1` now moves `data\` to `state\` and writes `state\bot.key`, `state\provider.key`, `state\<provider>.key` (K2, K3) for `llm_bridge`; `hermes_bridge` keeps its secrets inline until S16. The model account and `login\<cli>\` are created only when the bot is isolated (`$WindowsIsolationVerified = 1`, or `-IsolationOnly`). | An existing unverified bot runs `unisolated` anyway; creating its account would cost an elevation prompt for nothing, and a new empty `login\<cli>\` would cut the running bot off its CLI login. |
| Status rule | `windowsModelUserVerified = false`, `$WindowsIsolationVerified = 0`. A NEW Windows bot with a CLI provider or actions is refused by the installer before anything is written; `-IsolationOnly` sets everything up without registering the bot, for `llm_bridge/test/isolation_windows_test.dart` (`@TestOn('windows')`, `JAY_WINDOWS_BOT_DIR`). | AC-D9. |
| Not built | The second choice of 3.3 (AppContainer or low integrity). Rescue presets under the account (`schtasks /end` of the service user's task needs a grant on the task). Denying the account network and remote desktop logon rights (`secedit`). | To be settled by the real-Windows run. |

## 10. Implementation notes (package S16, Hermes, 2026-12-09)

| Topic | As built | Why |
|---|---|---|
| Listener owner | `hermes_bridge/lib/src/isolation.dart`: Linux reads `/proc/net/tcp` and `tcp6` (LISTEN sockets on the port whose address is the target, a wildcard or the IPv4-mapped form; the `uid` column), no scan of `/proc/<pid>/fd`. Several sockets on the port: ours or root wins. macOS: `lsof -nP -iTCP:<port> -sTCP:LISTEN -Fu`; nothing of ours listed but the port answers = another user. Windows: undeterminable. | `/proc/net/tcp` is readable by every user and needs no access to the other user's processes. |
| Local or remote | Loopback, OR a name/address that resolves to an address of one of this host's interfaces, is local. | 2.2 said "not loopback = remote"; `http://<own LAN IP>:8642` is the same same-user Hermes and must not bypass the check. |
| Separate means | Listener uid differs from ours AND is not 0, AND `state/` and every existing entry of `protectedPaths` have no group or other bits. As a `ProbeReport` through `decideIsolation`, backend `bridge-user`; same user / root / unknown = `ProbeReport.error`, backend `none`; remote = `not_applicable`, backend `remote`. | Root reads everything; a group-readable state folder would let Hermes' user in through the group. |
| Verified | Linux: the check above is the boundary (Unix ownership and modes), so `backendVerified` is true there; macOS `hermesMacosBridgeUserVerified = false` (no Mac run); Windows false. | Same rule as S14/S15: a mechanism counts only after a real run on that OS. |
| Start-up wait | A local Hermes that does not listen yet is polled for `HERMES_DETECT_SECONDS` (default 30) before "nobody listens" = unknown = shared. | With `--bridge-user` both start at boot; refusing a correct setup because Hermes came up 5 s later would be the "upgrade loses agents" bug. |
| Order | The decision runs before `CallTypeBot.start`, so a refused new store is never created (the test checks the file does not exist). | Fail closed means no identity next to a reader. |
| Marker | The bridge writes `<store>.isolation-epoch` after the first start of a NEW store (like `llm_bridge`). An old store is not moved to `required` automatically: the operator moves it with `--bridge-user`, and the bridge then reports `verified` with the probe passing; the marker is not written for it. | Writing the marker from the bridge on every verified start would make a temporary misconfiguration (Hermes restarted as the wrong user) stop an old bot for good. |
| `unisolated` | Forms carry no `secret`/`otp` fields (`HermesForms.secrets` null: no secrets file opened, a sensitive form is not sent, the hint never offers them), `AGENT_TOOLS` logs that it stays off, `allowsGrant` per S13. | 2.0. |
| K2, K6, K7 | `BOT_STORE_KEY`, `HERMES_API_KEY`, `BRIDGE_SEND_KEY`, `STT_ELEVENLABS_API_KEY`, `TTS_ELEVENLABS_API_KEY`, `ELEVENLABS_API_KEY` through `SecretSettings` (`<NAME>_FILE` wins, one warning for plain variables); umask 077 at start; every log line passes `scrubSecrets`. `--doctor` prints the shared doctor plus the listener verdict. | |
| `--bridge-user` (setup script) | Linux: `useradd --system --user-group`, `/var/lib/jay-bots/<slug>/` (700, `JAY_SYSTEM_BOTS_DIR`), system unit `/etc/systemd/system/jay-bot-<slug>.service` with `User=`, `UMask=0077`, `NoNewPrivileges=yes`, `ProtectHome=yes`, `ProtectSystem=full`, `RestartPreventExitStatus=78`. macOS: `sysadminctl -roleAccount`, `/usr/local/var/jay-bots/<slug>/`, LaunchDaemon with `UserName` and `Umask`. Settings, key files and `run.sh` are written to a private temp folder and installed with `sudo install -m 600/700 -o <user>`. Default for a NEW bot with a loopback `HERMES_URL`: `jaybot-<slug>` / `_jaybot_<slug>`. A rerun finds the bot by `~/.jay-bots/<slug>/bridge-user` and reads the old settings through `sudo`. An existing same-user bot moves only when `--bridge-user` is given: its `state/` (or `data/`) is copied, compared with `cmp` and then deleted from the home folder (a copy left there would defeat the move); the user unit is removed. `--remove --yes` deletes the folders and the user. | |
| Files with Hermes | `MEDIA_DIR=<bot>.exchange/media`, `MEDIA_SEND_ROOTS=<bot>.exchange` (owned by the bot user, default ACL for the operator on Linux, `chmod +a` on macOS). Files Hermes wants to send must be placed there; its own caches under `~/.hermes` are no longer readable for the bridge. | The bridge passes received files to Hermes as paths, and Hermes cannot open the bot folder any more. |
| Windows | `jay-new-bot.ps1` refuses a new bot with a loopback `-HermesUrl` and writes Hermes' key to `state\provider.key` (`HERMES_API_KEY_FILE`). | No verified separation on Windows; the bridge would exit 78 anyway. |
| Containers | `infra/bots/hermes-isolated.compose.yml`: bridge and Hermes in separate containers, the bridge's `bot-state` volume only in the bridge, an `exchange` volume shared, secrets as compose file secrets. A bridge in a container with `--network host` next to a same-user Hermes on the host is refused for a new store (the bridge cannot tell a volume from a bind mount). | |
| Status object | `IsolationDecision` carries `checkedAt` and `toStatus()` (the protocol's `BotIsolationStatus`); `CallTypeBot.isolation` is set by `llm_bridge`, `hermes_bridge` and `a2a_bridge` (`not_applicable`) right after start, `isolationStatus` is what S21 puts into `bot-delegation-state`. `jay_archiver` registers once and never connects, so it reports nothing. | AC-D13, bridge side. |
