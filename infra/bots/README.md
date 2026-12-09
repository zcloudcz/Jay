# Bot setup scripts

One command that creates a Jay bot on any computer (spec
`docs/superpowers/specs/2026-11-09-bot-factory.md`, B6). The Jay app prints it
under Settings > Bots > New bot with your handle and API already filled in.

| File | Served as | For |
| --- | --- | --- |
| `jay-new-bot.sh` | `https://app.jaychat.app/bots/new-bot.sh` | Linux (systemd --user), macOS (launchd), any Docker host (`--docker`) |
| `jay-new-bot.ps1` | `https://app.jaychat.app/bots/new-bot.ps1` | Windows (Scheduled Task at logon) |
| `test-scripts.sh` | | shellcheck, the `--dry-run` matrix, PowerShell parse + `-DryRun` matrix (CI job `bot-scripts`) |
| `hermes-isolated.compose.yml` | | `hermes_bridge` and Hermes in separate containers with separate volumes (key isolation 2.2) |

The web app serves them through symlinks in `src/client/calltype/web/bots/`
(one source of truth; `flutter build web` copies the content, `deploy.yml`
checks it, `staticwebapp.config.json` keeps `/bots/*` out of the SPA fallback
and serves `.sh`/`.ps1` as UTF-8 text). Keep both scripts ASCII: Windows
PowerShell 5.1 reads BOM-less files as ANSI.

```bash
# Linux / macOS
curl -fsSL https://app.jaychat.app/bots/new-bot.sh | bash -s -- --name 'My bot' --owner CT-XXXX-XXXX --provider anthropic
# any Docker host (API providers only)
curl -fsSL https://app.jaychat.app/bots/new-bot.sh | bash -s -- --name 'My bot' --owner CT-XXXX-XXXX --provider openai --docker
```

```powershell
# Windows PowerShell
& ([scriptblock]::Create((irm https://app.jaychat.app/bots/new-bot.ps1))) -Name 'My bot' -Owner CT-XXXX-XXXX -Provider anthropic
```

`--owner` is unchanged: the handles that may talk to the bot, the first one
being the root owner who can later sign a delegation list in the app
(arch-delegation.md). `--owner-key FP` (`-OwnerKey` on Windows) adds the root
owner's key fingerprint from the app as `BOT_OWNER_KEY`: the bot then pins
exactly that key and refuses to start on a mismatch. A rerun keeps it.

What it sets up (per bot, `~/.jay-bots/<name>/`, Windows
`%USERPROFILE%\.jay-bots\<name>\`):

- `app/`: the `llm_bridge` (or `hermes_bridge` for `--provider hermes`) bundle
  from the rolling release `llm-bridge-latest` (`llm-bridge-release.yml`),
  checked against `SHA256SUMS` before anything running is touched.
- `bot.env` (600) / `bot.env.json` (ACL: you only): settings. On Linux and
  macOS (`llm_bridge`) it holds NO secret: the store key is in `state/bot.key`
  and API keys in `state/provider.key` / `state/<provider>.key` (600), named
  by `BOT_STORE_KEY_FILE`, `LLM_API_KEY_FILE`, `<NAME>_API_KEY_FILE`. The store
  key is generated once and never printed; the API key comes from the
  environment (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `HERMES_API_KEY`) or a
  hidden prompt, never from an argument. Windows (`llm_bridge`) does the same
  with `state\bot.key` and `state\provider.key`; `hermes_bridge` too
  (`HERMES_API_KEY_FILE` = `state/provider.key`). Docker still keeps them
  in the `--env-file` (the plain variables keep working with one warning
  line at start).
- `state/` (700): the bot identity (`bot.store`), sessions
  (`bot.store.sqlite`), stored secrets, encrypted chat history, key files.
  Only the bridge process reads it. Rerunning the same command updates the
  binary and settings and keeps this, so the handle and the contacts stay;
  an older install's `data/` is moved to `state/` and its keys out of
  `bot.env` (same identity). `--remove` stops the service and asks before
  deleting it (`--yes` deletes without asking).
- `work/` (700): the only folder a model CLI or an action may write
  (`work/cli`, `work/actions`, emptied at every start).
- `login/<cli>/` (700): the bot's OWN Claude Code / Codex login
  (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`). A first setup copies only the
  credential file of your login (`~/.claude/.credentials.json`,
  `~/.codex/auth.json`); otherwise sign in once with the command the script
  prints. Your `~/.claude` and `~/.codex` (other projects, history) are never
  shown to the bot.
- `run.sh` / `run.ps1`: loads the settings and starts the bridge; logs go to
  `bot.log` (Windows: `bot.log` + `bot.err.log`). Exit code 78 (bad settings,
  or a model process that could reach the keys) is not restarted.

Key isolation (spec `docs/superpowers/specs/2026-12-09-spaces/arch-key-isolation.md`,
status per OS in `docs/acceptance/key-isolation.md`):

- The bridge alone holds the keys. Every model CLI and every action starts
  through ONE launcher with an allowlisted environment (no `BOT_*`, `LLM_*`,
  `*_KEY`, `*_TOKEN`, `*_SECRET` variable reaches it) and, on Linux, inside
  `sandbox.sh` (bubblewrap): an empty root with only `/usr`, `/bin`, `/lib*`,
  a few files of `/etc`, the CLI with its interpreter, `work/` and the CLI's
  `login/<cli>/` (read-write). The bot folder, `state/`, `bot.env`, the rest
  of the home folder and other bots do not exist inside; the child has its
  own PID namespace, so it cannot read the bridge's `/proc` entry either.
  Actions additionally see `/run/user/<uid>` (the service manager) and the
  journal; an extra read-only path needs `SANDBOX_RO_PATHS` (the rescue
  `--log-file` is added for you). Check it:
  `~/.jay-bots/<name>/sandbox.sh -- /bin/sh -c 'ls -a ~; ls ~/.jay-bots'`.
- At every start the bridge runs a probe through that launcher: it tries to
  read every protected path, list `state/`, write outside `work/`, read the
  bridge's `/proc` entries and looks for forbidden variable names. A NEW bot
  that fails it exits with code 78 and names what was reachable; no setting
  turns that into a protected start. `llm_bridge --doctor` prints folder
  modes, secrets left in the environment and the probe result (exit 0 only
  when everything passes).
- An EXISTING bot (created by an older version, no `state/bot.store.isolation-epoch`
  marker) whose probe fails keeps running in the visible mode `unisolated`:
  a warning at every start, no agent tools, no model-driven secrets, no Codex.
  Rerunning the setup command on a machine where the probe passes moves it to
  the protected mode. `ISOLATION=unisolated` in `bot.env` is the operator's
  explicit choice; the script never writes it.
- WHY bubblewrap and not systemd's `TemporaryFileSystem=`/`BindPaths=`:
  Ubuntu's default AppArmor rule against unprivileged user namespaces blocks
  mounts in user units (`226/NAMESPACE`, or the option is silently ignored);
  Ubuntu ships an AppArmor profile for bwrap. The unit adds `NoNewPrivileges=yes`.
- Without bubblewrap nothing isolates a CLI: a NEW bot with a CLI provider or
  actions is refused (use an API provider, or Linux); an existing one keeps
  running unisolated. Docker: the CLI would run as the separate user `model`,
  which cannot read `/data`.
- Windows: CLIs and actions run as a separate local account
  `jaymodel_<slug>` (at most 20 characters; long names are cut and get a
  short hash). `jay-new-bot.ps1` creates it with ONE elevation prompt (member
  of Users, hidden from the sign-in screen, profile never loaded), keeps its
  random password DPAPI-protected for you in `state\model.pwd`, sets the bot
  folder to you and SYSTEM, `state\` to you only with an explicit deny for
  the account, and grants the account Modify on `work\` and `login\<cli>\`
  and read on the CLI/interpreter folders in your profile
  (`SANDBOX_RO_PATHS`, `;`-separated). The bridge starts each child through
  itself as a helper (`llm_bridge.exe --jay-logon-launch`,
  `CreateProcessWithLogonW`, a kill-on-close job object) with the account's
  profile variables pointing into `work\` (`ISOLATION_BACKEND=windows-user`,
  `MODEL_USER`, `MODEL_PASSWORD_FILE`). This has NOT passed the probe on a
  real Windows machine yet (status `refused`): a NEW Windows bot with a CLI
  provider or actions is refused and an existing one runs unisolated, and the
  script only creates the account with `-IsolationOnly` (no bot started), for
  that verification: run `dart test test/isolation_windows_test.dart` in
  `src/bots/llm_bridge` with `JAY_WINDOWS_BOT_DIR` set and record it in
  `docs/acceptance/key-isolation.md`. `-Remove -Yes` removes the account
  and its grants.
- macOS: the script writes `~/.jay-bots/<name>/model.sb`, a `sandbox-exec`
  profile (no read or write of the home folder, the CLI and its interpreter
  read-only, `state/` and the settings denied last); the bridge adds the
  work and login folders and every protected path of its actual
  configuration per launch (`ISOLATION_BACKEND=sandbox-exec`). The second
  choice is `--model-user _jaymodel`: CLIs and actions run as a separate
  role account through `sudo -n -u` (one sudo prompt creates the account,
  a shared work group, ACLs and `/etc/sudoers.d/jay-bot-<name>`). Neither
  has passed the probe on a real Mac yet (status `refused`), so a NEW macOS
  bot with a CLI provider or actions is still refused and an existing one
  runs unisolated, even when its own probe passes. To verify: run
  `dart test test/isolation_macos_test.dart` in `src/bots/llm_bridge` on a
  Mac and record it in `docs/acceptance/key-isolation.md`.
- Hermes (`--provider hermes`, spec 2.2): Hermes is a model with file tools
  that the bot does not start, so the boundary is the OS user. With a Hermes
  on this machine (`--hermes-url` on loopback, the default) a NEW bot is
  installed as its own OS user (`--bridge-user NAME`, default
  `jaybot-<name>` on Linux): a system user, `/var/lib/jay-bots/<name>/`
  (700, `JAY_SYSTEM_BOTS_DIR`), a system unit with `User=`, `UMask=0077`,
  `ProtectHome=yes`; received files and files to send go through
  `/var/lib/jay-bots/<name>.exchange` (ACL for you). One sudo prompt. A rerun
  finds it by `~/.jay-bots/<name>/bridge-user`. An EXISTING same-user bot
  keeps running unisolated (warning, no form secrets) until you rerun with
  `--bridge-user`: its `state/` is copied, compared and removed from your
  home (same handle). The bridge checks the listener's owner at every start
  and exits 78 for a new store next to a same-user Hermes. macOS: the role
  account path (`_jaybot_<name>`, LaunchDaemon with `UserName`) is written
  but not verified on a real Mac, so a new macOS bot next to a local Hermes
  is refused; Windows (`jay-new-bot.ps1`) refuses it too. Containers:
  `hermes-isolated.compose.yml` (separate containers and volumes; the
  bridge reports `not_applicable`).

Who can reach a bot: its owners; members of a group that has an owner in it,
when they mention the bot (`--group-replies members`, default for API keys;
their questions are paid from the owner's key or plan); other bots only in
groups whose "Bot conversation" setting allows it. The server enforces the
owner rules too (the bot publishes its policy at start).

Public bot (`--public-dm`, Windows `-PublicDm`, spec
`2026-11-27-bot-public-dm`): the bot answers ANYONE in 1:1 (`PUBLIC_DM=on`,
open server policy) within limits per stranger, for all strangers and per
other bot; strangers never run actions or get generated images; groups keep
the owner rules. A rerun keeps it, `--no-public-dm` (`-PublicDm:$false`)
turns it off; refused for `--provider hermes` and rescue bots. The scripts
warn that strangers are paid from the owner's key or plan (and, with a CLI
provider, that a subscription is for personal use). Demo bot for reviewers:

    curl -fsSL https://app.jaychat.app/bots/new-bot.sh | bash -s -- \
      --name 'Jay Demo' --owner CT-XXXX-XXXX --provider anthropic --public-dm

Options: `--model`, `--prompt`, `--base-url` (any OpenAI-compatible endpoint),
`--group-replies members|owners`, `--actions 'name=command; ...'` (`none`
removes them; kept on a rerun like the other options), `--rescue-hermes <unit
or label>` with `--log-file <path>` (Windows: `-Actions`, `-RescueHermes
<task or service>`, `-RescueKind task|service`, `-LogFile`): a rescue bot with
`status`/`restart`/`logs` presets per OS, owners only (see
`src/bots/llm_bridge/README.md`, "Rescue bot"), `--fallback <ids>` (Windows
`-Fallback`): providers tried in order when the one before fails before it
sent any text (`LLM_FALLBACK`), e.g. `--provider claude-cli --fallback
codex-cli`; each fallback gets its own key prompt (or env variable) or CLI
start check like `--provider`, a rerun keeps them, `none` removes them; a CLI
fallback cannot run with `--docker`. Recommended rescue bot for Hermes on
Linux (Codex answers when Claude is down or out of quota):

    curl -fsSL https://app.jaychat.app/bots/new-bot.sh | bash -s -- \
      --name 'Hermes rescue' --owner CT-XXXX-XXXX --provider claude-cli \
      --fallback codex-cli --rescue-hermes hermes-gateway

`--hermes-url`, `--api` (another Jay server), `--dry-run`. `claude-cli` and
`codex-cli` use your own installed and signed-in CLI (personal use, see
`src/bots/llm_bridge/README.md` for the vendor terms); they cannot run in
Docker. Test hooks: `JAY_BOT_BUNDLE_BASE` (another bundle location, e.g.
`file:///path`), `JAY_BOTS_DIR`, `--os` / `--arch` (dry-run matrix).

## A plain agent: `jay-agent.sh` (spec `2026-12-09-spaces/arch-agent-api.md` 5)

```
curl -fsSL https://app.jaychat.app/bots/jay-agent.sh | bash -s -- --name "Builder" [--allow '*']
jay-agent.sh --name "Builder" --remove
```

Installs the `jay` agent CLI (`jay-agent-<os>-<arch>.zip` from the bundle
release, checked against `SHA256SUMS`) to `~/.jay-agents/<slug>/app`, creates
the identity (`jay init`, a bot device) in `~/.jay-agents/<slug>/state` (700,
key file 600) and runs `jay run` as a service: a systemd user unit on Linux,
a launchd LaunchAgent on macOS. Settings in `agent.env` (no secret):
`AGENT_HISTORY`, and `AGENT_ALLOW` from `--allow` (default: no management).
Windows is refused (no named-pipe listener for `jay run` yet; use WSL).
Unlike the bridges there is no model process under the daemon, so nothing
is sandboxed: the OS user that runs it is the operator. `test-scripts.sh`
section 9 covers the dry-run plan.
