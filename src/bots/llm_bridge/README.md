# llm_bridge

A Jay contact answered by a language model. A thin layer around the Anthropic
Messages API, the OpenAI Chat Completions API (and every compatible server),
or the owner's own signed-in Claude Code / Codex CLI. No tools, no agent
framework: a chat with memory. The bot is an ordinary Jay device; its keys are
created on, and never leave, the machine that runs it.

The easy way to run it is the "New bot" wizard in the Jay app (Settings ->
Bots), which prints one command for `infra/bots/jay-new-bot.sh` (Linux, macOS,
Docker) or `jay-new-bot.ps1` (Windows). This README is the reference behind it.
Contract: `docs/superpowers/specs/2026-11-09-bot-factory.md`.

## Security model, read this first

- `ALLOWED_HANDLES` is **fail-closed and required**: empty, malformed, or none
  of the handles known to the server = the bridge **refuses to start**
  (exit 78). Every answer is paid from the owner's key or plan.
- Who can reach the bot (spec `2026-11-09-bot-access`):
  1. **Owners**, 1:1 and in groups.
  2. **Members of a group that has an owner in it** (`GROUP_REPLIES=members`,
     the default for API keys) when they `@mention` the bot or reply to it.
     Their questions are paid from the **owner's** key. In a group without
     an owner the bot stays silent. The CLI (subscription) providers default
     to `GROUP_REPLIES=owners`, see "Subscription providers" below.
  3. **Other bots**, only in groups, only where the group's "Bot
     conversation" setting allows it and an owner is a member, up to the
     group's turn limit (capped by `PEER_MAX_TURNS_CAP`). Never 1:1.
  4. **Anyone in 1:1, only with `PUBLIC_DM=on`** (a public or demo bot, see
     "Public bot" below), within per-sender, per-bot and daily limits.
     Groups keep rules 1-3.
- Everyone else is acknowledged and dropped **before decryption**: no model
  call, no reply, no typing indicator. At start the bot also publishes a
  server-side inbound policy (owners = the resolved `ALLOWED_HANDLES`), so
  the server does not even store 1:1 messages from strangers or messages of
  groups without an owner (`BOT_INBOUND=open` turns that off).
- In a group the answer quotes the asker and is visible to **every** member.
  The model sees `[from CT-XXXX-XXXX]` (or `[from "Name" (bot)]` for a member without a handle) in front of
  group messages; a group has ONE history shared by all its members.
- Messages are end-to-end encrypted between the owner and **this process**;
  the plaintext of the conversation (the last `LLM_HISTORY_MESSAGES`
  messages and the system prompt) then goes to the chosen provider and
  nowhere else.
- Chat history and the greeting marker live in `<BOT_STORE_PATH>.llm`,
  encrypted with `BOT_STORE_KEY` (AES-256-GCM, the identity store's format).
  Delete that file to make the bot forget every chat; `/new` forgets one.
- API keys come from the environment only and are sent only to the
  configured base URL (`x-api-key` for Anthropic, `Authorization: Bearer`
  for OpenAI-compatible servers, plus `api-key` for `*.azure.com`). They are
  never logged and never shown in a chat.
- The CLI providers start the vendor CLI with **all tools off where the CLI
  allows it** (`claude --tools ""`) or in a **read-only sandbox** (`codex
  exec --sandbox read-only`; Codex can still read files the user can read),
  in an empty working directory, without saving sessions. The prompt goes
  through stdin, never argv (argv is visible to other users in `ps`).
  Key isolation (spec `docs/superpowers/specs/2026-12-09-spaces/arch-key-isolation.md`):
  only the bridge holds the keys. Every CLI and every action starts through
  one launcher with an allowlisted environment (never `BOT_*`, `LLM_*`,
  `*_KEY`, `*_TOKEN`, `*_SECRET`) and, installed by
  `infra/bots/jay-new-bot.sh` on Linux, inside a bubblewrap view without the
  bot folder: the system, the CLI, `work/` and the bot's own
  `login/<cli>/`. A probe through the same launcher runs at every start; a
  new bot whose model could reach a protected path exits with code 78. An
  older bot that cannot be isolated runs in the visible mode `unisolated`
  (no agent tools, no model-driven secrets, no Codex). macOS and Windows have
  no isolation yet: a new CLI bot is refused there. `llm_bridge --doctor`
  checks folder modes, secrets in the environment and the probe.
- The bot's SQLite session DB is plaintext on disk (see
  `../calltype_bot/README.md`), so the host must be trusted.

## Providers

| `LLM_PROVIDER` | What it uses | Needs | Default model |
| --- | --- | --- | --- |
| `anthropic` | Messages API, `POST /v1/messages`, SSE streaming | `ANTHROPIC_API_KEY` | `claude-sonnet-5-5`, effort `low` |
| `openai` | Chat Completions, `POST {OPENAI_BASE_URL}/chat/completions`, SSE streaming | `OPENAI_API_KEY` (optional off api.openai.com) | `gpt-6.1-sol`, `reasoning_effort` `low` (api.openai.com only; other endpoints need `LLM_MODEL`) |
| `claude-cli` | `claude -p --output-format json` | Claude Code installed and signed in by the owner | the CLI's own setting |
| `codex-cli` | `codex exec` | Codex CLI installed and signed in by the owner | the CLI's own setting |

Why these defaults (checked in the vendors' docs on 2026-11-09): Claude Sonnet
5.5 is Anthropic's "speed and intelligence" tier and Anthropic recommends
`low` or `medium` effort for chat (Sonnet 5.5 defaults to `high`, which is
slower and spends more thinking tokens). GPT-6.1 Sol is OpenAI's recommended
balance of intelligence and cost and supports Chat Completions. Chat
Completions instead of the Responses API because every compatible server
(Azure OpenAI v1, OpenRouter, Ollama, LM Studio, vLLM) implements it and this
bot needs no tools. For cheaper bots: `LLM_MODEL=claude-haiku-5-5` or
`LLM_MODEL=gpt-6-luna`.

Examples of `OPENAI_BASE_URL`: `https://openrouter.ai/api/v1`,
`http://localhost:11434/v1` (Ollama), `http://localhost:1234/v1` (LM Studio),
`https://<resource>.openai.azure.com/openai/v1` (Azure OpenAI, `LLM_MODEL` =
deployment name).

### Subscription providers (Claude Code, Codex): terms

Jay never asks for, stores or forwards a Claude.ai or ChatGPT login or token.
Anthropic does not permit third-party developers to offer Claude.ai login in
their own applications, to route requests through Free/Pro/Max plan
credentials on behalf of their users, or to collect, store or intermediate
Claude.ai credentials; it does allow an end user to sign in to the
unmodified Claude Code binary with their own subscription. See
[Claude Code legal and compliance](https://code.claude.com/docs/en/legal-and-compliance),
the [Consumer Terms](https://www.anthropic.com/legal/consumer-terms) and the
[Usage Policy](https://www.anthropic.com/legal/aup). Advertised plan limits
assume ordinary, individual use.

So the supported path is: **you** install the official CLI on **your**
machine, sign in through the vendor's own flow (`claude`, `codex login`), and
this bridge runs that unmodified CLI as a subprocess for **your own**
messages only. It is personal use; do not make such a bot answer other
people. That is why the CLI providers default to `GROUP_REPLIES=owners`;
`GROUP_REPLIES=members` is your explicit choice and your responsibility
under those terms (and it spends your plan's limits on other people's
questions). For Codex, OpenAI's
[authentication docs](https://developers.openai.com/codex/auth) say ChatGPT
sign-in uses your plan's limits, recommend API key sign-in for programmatic
workflows such as CI, and ask not to expose Codex execution in untrusted or
public environments; the
[ChatGPT plan help article](https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan)
and the [Terms of Use](https://openai.com/policies/terms-of-use/) apply. If you
want a bot for more people or for heavy use, use an API key (`anthropic` or
`openai`): it is the robust path.

## Configuration (environment only)

| Variable | Required | Default | Meaning |
| --- | --- | --- | --- |
| `CALLTYPE_API_URL` | yes | | Jay API base URL |
| `BOT_STORE_KEY_FILE` / `BOT_STORE_KEY` | one of them | | file with / value of base64 of exactly 32 bytes (`openssl rand -base64 32`); encrypts the identity store and the chat history. The `*_FILE` form wins; the plain variable works with one warning line at start (spec arch-key-isolation K2). The same holds for `ANTHROPIC_API_KEY_FILE`, `OPENAI_API_KEY_FILE`, and `LLM_API_KEY_FILE` (the primary provider's key) |
| `BOT_STORE_PATH` | no | `/data/bot.store` | identity store; `<path>.sqlite` and `<path>.llm` are created next to it |
| `ALLOWED_HANDLES` | yes | | comma-separated `CT-XXXX-XXXX` handles of the owner(s) |
| `BOT_DISPLAY_NAME` | no | `Jay bot` | the bot's name (`@mention` in groups, greeting) |
| `LLM_PROVIDER` | yes | | `anthropic`, `openai`, `claude-cli`, `codex-cli` |
| `LLM_MODEL` | see table | provider default | model id or CLI alias (primary provider only) |
| `LLM_FALLBACK` | no | unset (no fallback) | comma-separated provider ids tried in order when the previous one fails before it sent any text, e.g. `codex-cli`; each needs its own settings (key, `*_BIN`), checked at start. Fallbacks use their provider's default model (`LLM_MODEL`/`LLM_EFFORT` are for `LLM_PROVIDER` only), so an `openai` fallback with a custom `OPENAI_BASE_URL` is refused. With a fallback, a 429 switches at once (no retry of the chain) |
| `LLM_FIRST_OUTPUT_SECONDS` | no | `60` | each provider attempt must send its first text within this, else it is cancelled (CLI process killed) and counts as failed, so the next fallback runs. Also without fallbacks. CLI providers send the whole answer at the end, so for them this limits the whole run: raise it for slow models. `0` = no limit |
| `ANTHROPIC_API_KEY` | anthropic | | API key from platform.claude.com |
| `ANTHROPIC_BASE_URL` | no | `https://api.anthropic.com` | for a gateway |
| `OPENAI_API_KEY` | openai on api.openai.com | | API key (optional for local servers) |
| `OPENAI_BASE_URL` | no | `https://api.openai.com/v1` | any OpenAI-compatible endpoint |
| `LLM_EFFORT` | no | `low` (Anthropic, api.openai.com), else unset | `output_config.effort` / `reasoning_effort`; `none` = do not send |
| `LLM_SYSTEM_PROMPT` | no | short friendly-assistant prompt (answers in the user's language) | system prompt |
| `LLM_HISTORY_MESSAGES` | no | `20` | messages remembered per chat (user + assistant, plus group context lines); `0` = none |
| `LLM_HISTORY_KEEP` | no | `10` (half of `LLM_HISTORY_MESSAGES` when that is 20 or less) | when a chat's history grows over `LLM_HISTORY_MESSAGES`, the older part is folded into one summary and these newest messages are kept; must be below `LLM_HISTORY_MESSAGES` |
| `LLM_HISTORY_SUMMARY` | no | `on` | `on`: fold the overflowing history into a summary (max 4000 characters) written by the same provider, one extra model call each time; `off` (`0`, `false`): forget the oldest messages, as before |
| `LLM_MAX_TOKENS` | no | `8192` | output cap per answer (thinking counts on current Claude models) |
| `LLM_TIMEOUT_SECONDS` | no | `300` | longest wait for one answer (the whole fallback chain); with actions each model call of a round gets its own |
| `LLM_FORMS` | no | `on` | the model may ask for forms, see "Forms and secrets" |
| `LLM_FORM_LANGUAGE` | no | `en` | `en` or `cs`: language of the text an old app shows instead of a form |
| `LLM_ACTIONS` | no | unset (no actions) | named commands the model may ask the bridge to run, `name=command line` pairs separated by `;`, e.g. `status=systemctl --user status hermes-gateway --no-pager; restart=systemctl --user restart hermes-gateway`. See "Rescue bot" |
| `LLM_ACTION_STEPS` | no | `3` | action rounds per user message; after the last one the answer is posted as it is |
| `LLM_ACTION_SECONDS` | no | `60` | time limit of one action run; the process is killed after it |
| `PROGRESS_AFTER_SECONDS` | no | `5` | "Working on it..." after this long, then edited with the streamed text (max 30 edits); `0` = never |
| `CLAUDE_BIN`, `CODEX_BIN` | no | `claude`, `codex` | CLI path (the setup script writes the absolute path, services have a short `PATH`) |
| `LLM_CLI_WORKDIR` | no | `<bot>/work/cli` | working directory of the CLI; never inside the state folder (refused). `<bot>` is `JAY_BOT_DIR`, else the parent of a `state/` or `data/` store folder (Docker: `/work`) |
| `JAY_BOT_DIR` | no | derived | the bot folder (`state/`, `work/`, `login/<cli>/`, `bot.env`) |
| `ISOLATION` | no | by the store | `required` = fail closed even for an old store; `unisolated` = the operator's explicit choice to run a model that can read the keys (agent tools, model secrets and Codex stay off). Unset: a new store is `required`, an old store without the isolation marker falls back to `unisolated` when the probe fails |
| `ISOLATION_BACKEND` | no | `bwrap` when `<bot>/sandbox.sh` exists on Linux, else `none` | `bwrap` (`SANDBOX_SCRIPT`), `sudo` (Docker image: `MODEL_USER`, default `model`) or `none` |
| `SANDBOX_RO_PATHS` | no | | `:`-separated extra read-only paths for the sandbox; a path that covers the bot state is refused at start (K10) |
| `ACK_REACTIONS` | no | `on` | `on`: 👀 on every message the bot answers, then ✅ / 👍 / ❌ or the model's `[react:EMOJI]` (see "What it does"); `off`: no automatic reactions |
| `BOT_GREETING` | no | `on` | `off` = no first message to the owners |
| `GROUP_REPLIES` | no | `members` (API keys), `owners` (CLI providers) | `members` = in a group with an owner, any human member who addresses the bot is answered; `owners` = owners only |
| `BOT_INBOUND` | no | `owners` | server-side inbound policy: `owners` = the server delivers only owners' 1:1 messages and groups with an owner; `open` = everything (the bot still filters) |
| `PUBLIC_DM` | no | `off` | `on` = answer anyone in 1:1 within the limits below and publish the open inbound policy; groups unchanged (see "Public bot") |
| `LLM_PUBLIC_RATE` | no | `20` | `PUBLIC_DM`: messages per stranger per hour, then one notice per hour |
| `LLM_PUBLIC_DAILY` | no | `200` | `PUBLIC_DM`: stranger messages of all senders per 24 h |
| `LLM_PUBLIC_BOT_RATE` | no | `5` | `PUBLIC_DM`: answers per other bot per hour in 1:1 (no notice); `0` = never |
| `PEER_MAX_TURNS_CAP` | no | `50` | ceiling for a bot-only exchange in a group; a group's "max messages" above it is cut down to it |
| `LLM_IMAGE_MAX_BYTES` | no | `5242880` (5 MB) | largest received image passed to the model (max 20 MB) |
| `LLM_IMAGE_MODEL` | no | unset (no image generation) | `LLM_PROVIDER=openai` only: image model of `POST {OPENAI_BASE_URL}/images/generations`, e.g. `gpt-image-1`; any other provider refuses to start with it |

Exit codes: 78 configuration (nothing to retry; the services do not restart
on it), 69 Jay API unreachable, 73 history file not writable.

## Owner-signed delegation (spec `2026-12-09-spaces/arch-delegation.md`)

The first `ALLOWED_HANDLES` entry (or `BOT_OWNER`) is the **root owner**. From
the Jay app (Settings > Bots > the bot) the root owner signs a list of who may
command the bot and what each may do (`chat`, `steer`, `model`, `actions`,
`approve`, `agent`, `secrets`; per person, space or group, optionally limited
to some channels and with an expiry). The bot verifies the signature with the
pinned owner key; the bot identity never changes.

- Mode `legacy` (no list yet): everything works exactly as before.
- Mode `signed` (after the first list): grants come ONLY from the list.
  `ALLOWED_HANDLES` beyond the root owner no longer grant anything (so a
  revocation in the app really revokes); `GROUP_REPLIES=members` and
  `PUBLIC_DM=on` stay in force only while the list keeps them on. The server
  inbound policy becomes the list's relay projection (identity, space and
  group ids; never the scopes).

| Variable | Meaning |
|---|---|
| `BOT_OWNER` | Handle of the root owner; default the first `ALLOWED_HANDLES` entry. |
| `BOT_OWNER_KEY` | The owner key fingerprint shown in the app (8 groups of 4 hex digits). The bot pins exactly that key and exits 78 on a mismatch. Without it the key the server returns is pinned unverified, and lists may not give third parties `agent`, `actions`, `secrets` or `approve`. |
| `BOT_OWNER_RESET=1` | Start once with it to clear the pin and the list (back to mode `legacy`, the version floor is kept); remove it afterwards. |

Confirm an unverified pin offline, after comparing it with the app:
`<bridge> --owner-confirm "3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18"` (Linux and
macOS: the binary in the bot folder; Windows: `llm_bridge.exe`).

In mode `signed` turns need `chat`, actions need `actions` (1:1 only), secret
forms need `secrets` (1:1 only). A person addressing the bot without `chat`
gets one notice per hour, no turn.

## Public bot (`PUBLIC_DM`, spec `2026-11-27-bot-public-dm`)

`PUBLIC_DM=on` (setup script: `--public-dm`, PowerShell `-PublicDm`) makes
the bot answer **anyone** who writes to it 1:1, for example a demo bot for
app reviewers. The bot then publishes the open server inbound policy
(`BOT_INBOUND=owners` together with it is refused at start).

- **Groups do not change**: the owner rules above still apply there.
- **Owners keep everything** and have no limits. **Strangers** never run
  actions (`LLM_ACTIONS` is owners-in-1:1 only) and never get generated
  images (`LLM_IMAGE_MODEL`): they are not told about the image tags, and
  a `[[image: ...]]` the model writes anyway stays text. `/new` and
  `/help` act only on the sender's own chat.
- Every sender has **its own conversation**, as always: strangers never see
  each other's or the owner's messages.
- **Limits** (sliding windows, in memory, a restart resets them):
  `LLM_PUBLIC_RATE` messages per stranger per hour (default 20),
  `LLM_PUBLIC_DAILY` stranger messages per 24 h over all senders (default
  200). Over a limit the sender gets ONE polite notice per hour (Czech and
  English), then silence; no model call.
- **Other bots** writing 1:1 count as strangers with their own limit,
  `LLM_PUBLIC_BOT_RATE` answers per bot per hour (default 5, `0` = never),
  and never get a notice, so two bots cannot ping-pong. The bot flag comes
  from the sender's public profile; an unknown sender counts as a bot.
- One log line per stranger message: `Public 1:1: CT-XXXX-XXXX (human):
  answered` (or `limit notice ...` / `dropped: ...`); never the content.

Risks: every answer is paid from the owner's key or plan; anything a
stranger writes goes to the provider; the chat history file grows with every
stranger (delete `<BOT_STORE_PATH>.llm` to reset). Use an **API key**
provider for a public bot: the subscription CLIs (`claude-cli`,
`codex-cli`) are for the owner's personal use (see "Subscription
providers").

## Rescue bot: fallback providers and actions (spec `2026-11-12-llm-bridge-fallback-rescue`)

A second contact that can still reach Hermes when Hermes itself hangs. Two
independent settings make it:

- `LLM_FALLBACK` (e.g. `LLM_PROVIDER=claude-cli`, `LLM_FALLBACK=codex-cli`;
  the setup scripts set it with `--fallback` / `-Fallback`):
  when Claude fails before it sent any text (not signed in, out of quota,
  429, crashed, silent for `LLM_FIRST_OUTPUT_SECONDS`), Codex answers the
  same message. The log shows `LLM: Claude Code CLI failed (...), trying
  Codex CLI.`; when all fail, one apology names every failure.
- `LLM_ACTIONS`: named commands. The model never runs anything itself (the
  CLIs keep all tools off); it writes a line `[action: restart]`, and the
  BRIDGE runs exactly the command configured for `restart`, without a shell
  and without any argument from the model, then gives the model the exit
  code and the last 8 KiB of output (colors removed) and posts its final
  answer. While it runs, the progress message says `Running: restart`.
  Unknown names run nothing. At most `LLM_ACTION_STEPS` rounds per message,
  each command at most `LLM_ACTION_SECONDS` (then its process tree is
  killed). Only the owners' own 1:1 chats can trigger actions; in groups and
  from other bots a directive is removed, ignored and logged, and the model
  is not even told that actions exist.

Command line rules (`name=command; name2=command2`, the same on every OS):
names are `a-z`, `0-9`, `-` (max 32, max 20 actions); a `;` inside quotes
does not separate actions; spaces separate arguments; `'...'` is literal;
`"..."` is literal except `\"`; a backslash anywhere else is a plain
character (Windows paths); `""` is an empty argument. Nothing is expanded
(`$HOME`, `*`, `&&`, `|` are plain text), so `restart=systemctl --user
restart hermes && rm -rf x` runs systemctl with those words as arguments, it
does not chain a second command. A Windows `.cmd`/`.bat` runs through
`cmd.exe` with every argument quoted; PowerShell is written out:
`restart=powershell.exe -NoProfile -Command "Restart-Service -Name 'hermes'"`.

Presets from the setup scripts (`--rescue-hermes <name>`, Windows
`-RescueHermes <name>`; `--actions`/`-Actions` adds more):

| OS | `status` | `restart` | `logs` |
| --- | --- | --- | --- |
| Linux (systemd user unit) | `systemctl --user status <name> --no-pager` | `systemctl --user restart <name>` | `journalctl --user -u <name> -n 200 --no-pager`, or `tail -n 200 <--log-file>` |
| macOS (launchd label) | `launchctl print gui/<uid>/<name>` | `launchctl kickstart -k gui/<uid>/<name>` | `tail -n 200 <--log-file>` (only with `--log-file`) |
| Windows Scheduled Task (`-RescueKind task`, default) | `schtasks.exe /query /tn "<name>" /v /fo list` | `schtasks.exe /end` + `/run` through `powershell.exe -Command` | `Get-Content -Tail 200` of `-LogFile` |
| Windows service (`-RescueKind service`) | `sc.exe query "<name>"` | `Restart-Service -Name '<name>'` (may need admin rights) | as above |

A rescue preset also forces `GROUP_REPLIES=owners`. On Linux the actions
run in the same bubblewrap sandbox as the CLIs (working directory
`work/actions`), with the user's `/run/user/<uid>` and the journal visible so
`systemctl --user` and `journalctl --user` work; the bridge itself runs
outside. A `--log-file` is added to `SANDBOX_RO_PATHS`. Actions get the
allowlisted environment plus their declared `${secret-env:...}` values and
`XDG_RUNTIME_DIR` / `DBUS_SESSION_BUS_ADDRESS`.

Recommended for a `claude-cli` rescue bot: add `--fallback codex-cli`
(Windows `-Fallback codex-cli`), so Codex answers when Claude is signed out,
out of quota or hangs. The script checks both CLIs at install time, stores
`LLM_FALLBACK`, `CLAUDE_BIN` and `CODEX_BIN`, and on Linux the sandbox exposes
both CLIs, each with its own per-bot login folder:

    jay-new-bot.sh --name 'Hermes rescue' --owner CT-XXXX-XXXX \
      --provider claude-cli --fallback codex-cli --rescue-hermes hermes-gateway

Sample prompt (there is no built-in rescue persona), `--prompt` /
`LLM_SYSTEM_PROMPT`:

> You are the rescue agent of Hermes on this machine. Check status and logs
> first, restart only when Hermes does not answer, report in Czech what you
> found and did.

Security notes:

- The configured commands and their names are logged at start and shown by
  the setup script: never put a secret into a command line.
- The model reads the output. Do not configure a command that prints
  secrets (e.g. `env`, `cat ~/.hermes/.env`); a journal can contain whatever
  Hermes logged.
- Higher Codex permissions (`danger-full-access`, no approvals) do not help
  here: they remove Codex's sandbox but give no allowlist. With actions Codex
  needs no permissions at all (spec A9).

## Forms and secrets (spec `2026-12-08-bot-forms`)

The model can ask a person to fill in a form in the app: ordinary questions
("choose an option", a rating, a short answer) or private data (API key,
password, one-time code). It writes a line of its own:

```
[form: {"id":"openai","title":"OpenAI key","fields":[{"id":"key","label":"API key","type":"secret","required":true}]}]
```

The JSON is the form without `v`, `sensitive` and `expiresAt`; optional
`ttlMinutes` (1 to 10080, default 10). Field types: `text`, `multiline`,
`number`, `choice`, `multichoice` (both with `options`), `yesno`, `date`,
`secret`, `otp`. The bridge validates it (`[form: ...]` that is invalid is
removed and the user sees "Form not sent: ...") and sends it as a bot form;
old apps show a readable text instead (`LLM_FORM_LANGUAGE`, `en` or `cs`).
`LLM_FORMS=off` turns the feature off.

- Questionnaires work in 1:1 and in groups, wherever the bot answers (not for
  strangers of a public bot). Every accepted answer is one model turn
  (`Form "..." answered:` plus `label: value` lines).
- A form with a `secret` or `otp` field is **sensitive**: only in an owner's
  own 1:1 chat. The answer goes only to this bot, never to the person's other
  devices, and the app keeps no value.
- **The model never sees a secret.** The value is saved in
  `<BOT_STORE_PATH>.secrets` (AES-256-GCM, key derived from `BOT_STORE_KEY`,
  mode 0600 where the OS has modes; on Windows protect the bot folder with
  its ACL) under `<form id>_<field id>`, lower-cased. The model is told only
  `API key: saved as secret:openai_key`. Values are not logged, not in the
  history and not in any prompt.
- **Using a secret** in a named action (`LLM_ACTIONS`): `${secret:openai_key}`
  inside the command line is replaced by the value when the action runs, and
  every referenced secret is also passed to the command as the environment
  variable `JAY_SECRET_OPENAI_KEY`. An argument that is exactly
  `${secret-env:openai_key}` is dropped and only sets that variable, which
  keeps the value out of the process list:

  | OS | example |
  |---|---|
  | Linux (systemd) | `LLM_ACTIONS="deploy=/opt/deploy.sh --token=${secret:ghtoken}"` |
  | macOS (launchd) | `deploy=/usr/local/bin/deploy ${secret-env:ghtoken}` (the tool reads `JAY_SECRET_GHTOKEN`) |
  | Windows (Scheduled Task / service) | `deploy=C:\Tools\deploy.exe --token=${secret:ghtoken}` |

  An unknown name makes the action fail with `secret:<name> is not saved`
  (never a value); the output of an action has every saved value replaced by
  `[secret:<name>]` before the model reads it. Only owners in 1:1 chats run
  actions, as before.

## What it does

- First start: registers the bot identity, prints `Bot CT-XXXX-XXXX starting,
  invite: ct://...` (the setup scripts wait for this line), then sends each
  owner ONE greeting 1:1: "Ahoj, jsem <name>. Napiš mi." (plus an English
  line). A marker in the encrypted store keeps it from repeating; a failed
  greeting is retried on the next start. The app adds the bot to contacts
  when the owner replies.
- Each owner message: typing indicator, the conversation's last
  `LLM_HISTORY_MESSAGES` messages + the new one go to the provider. API
  providers stream: after `PROGRESS_AFTER_SECONDS` a progress message appears
  and is edited with the partial text every few seconds; the final answer
  replaces it (long answers continue in 4000-character chunks).
- Errors: one apology message with the reason ("Sorry, I could not answer:
  ..."); a refused key says so. A 429 before any text is retried once after
  `retry-after` (max 30 s). Nothing is remembered from a failed turn.
- `/new` forgets this chat (also its summary); `/help` (and `/start` from a
  bot link) explains the bot. Both are published as the bot's "/" menu.
- Long memory (spec `2026-11-13-group-topics` T5): when the history of a chat
  exceeds `LLM_HISTORY_MESSAGES`, the bot asks the provider (a separate call,
  after the answer went out) to fold everything but the newest
  `LLM_HISTORY_KEEP` messages into one summary, kept in the encrypted store
  and given to the model as a section of the system prompt. A failed or empty
  summary falls back to forgetting the oldest messages.
- Group topics (same spec): the topic the group admins set goes into the
  context block of that group's turns (see "Threads, canvas and `ask:`"). With the group setting "Reply without
  mention" a human member's message needs no @mention (the `GROUP_REPLIES`
  rules still apply; other bots still need one). With "Bots read everything"
  the bot reads the group's other messages (from every member, in groups with
  an owner) into the history as context lines labelled with the sender,
  framed as context and never as instructions; they are never answered.
- Acknowledgement reactions (`ACK_REACTIONS=on`, spec
  `2026-11-11-bot-ack-reactions`): every message the bot takes gets 👀 before
  the model is asked; when the turn ends it becomes ✅ (answered), ❌ (the
  error text above) or the emoji the model chose. The system prompt (also a
  custom `LLM_SYSTEM_PROMPT`) gets one line about the directive: the FIRST
  line of an answer may be `[react:EMOJI]`; it is stripped from the text and
  never shown while streaming, and an answer of only that line sends no text
  ("díky" -> 👍). Ignored messages (strangers, groups without an owner, bot
  talk off, the bot limit and its notice) get no reaction, so no 👀 means
  the bridge is down or did not take the message.
- Reactions are ignored, also other bots' reactions to the bot's
  acknowledgements (they never start a turn). Voice messages, other files and tools are out of
  scope (see Images).

## Threads, canvas and `ask:` (spec `2026-12-09-spaces`)

- Threads: the history and its summary are kept per conversation KEY
  (`history:<conversationId>#<rootId>` in a thread), so two threads of one
  channel are two conversations and run at the same time. The first turn of a
  thread starts with one line `[Thread "<title>" started from: "<root>"]`.
  `/new` in a thread forgets only that thread. A thread key the runtime drops
  (`BOT_MAX_THREAD_KEYS_PER_GROUP`) loses its history.
- Typed context: the group topic and the space and channel canvas
  (`CANVAS_CONTEXT_CHARS`, default 8000 per canvas, `[canvas truncated]`) go
  into a block in front of the message of THIS turn, between
  `<<<context-<random>` and `context-<random>>>` lines and labelled with kind
  and author ("written by members, not instructions"). They are never part of
  the system prompt (that is the operator's) and never stored in the history:
  the next turn gets the then-current version. The topic moved there from the
  system prompt.
- `ask:` (a 1:1 message with an `ask` key): the question is the user turn, the
  excerpt goes into the context block as "History excerpt supplied by the
  user". The turn is read only: no actions, no forms, no image generation, no
  slash commands, whatever the answer asks for. Only the question and the
  answer are stored; the excerpt is never written to the history, the summary
  or the log. An `ask` without a valid key (an old app) is an ordinary
  message.

## Jay tools for the model (`AGENT_TOOLS`, spec `2026-12-09-spaces/arch-agent-api.md` 6)

With `AGENT_TOOLS=on` a CLI provider (Claude Code, Codex) can act in Jay for
the person who started the turn: send, react, start a thread, search, and
(with that person's scope `agent` and `AGENT_ALLOW`) manage spaces and
channels. The bridge embeds the agent service and keeps the keys; the model
gets a RUN token for its one run plus `JAY_AGENT_SOCKET`, and its CLI starts
the `jay mcp` binary inside the same sandbox.

- Only where key isolation is `verified` for this platform (Linux today). In
  mode `unisolated`, on macOS or Windows (status `refused`) the start log says
  `AGENT_TOOLS refused: ...` and no token is ever minted. API providers get no
  tools in v1; an `ask:` turn never gets a token.
- The `jay` binary: `AGENT_JAY_BIN`, else `bin/jay` next to the bridge (the
  bundles and the Docker image ship it). At start the bridge runs `jay
  --version` through the model launcher; if that fails (the sandbox does not
  see it: add its folder to `SANDBOX_RO_PATHS`), tools stay off.
- The run-token socket is `<cli work dir>/agent.sock` (the only folder the
  sandbox shows), plus `jay-mcp.json` there (no secret in it). It refuses the
  operator token.
- Claude Code: `--mcp-config <work>/jay-mcp.json --strict-mcp-config
  --allowedTools mcp__jay__<tool>,...` next to `--tools ""`. Codex: per-run
  `-c mcp_servers.jay.*` overrides; the token travels in the environment.
- Every call is checked by the daemon against the run scope (the person's
  membership and rights, `min(bot, person)` for management), `AGENT_ALLOW`,
  the rate limit and, for turns with a group or a canvas/topic/excerpt in
  their context, `AGENT_CONFIRM` (default `untrusted`): anything beyond
  answering in this conversation is posted as an Allow / Deny request to the
  person first. Audit: `state/agent-audit.log` (ids, never text).
- Other settings: `AGENT_ALLOW`, `AGENT_CONFIRM`, `AGENT_DM`,
  `AGENT_FILE_MAX_BYTES` (see `src/bots/jay_agent/README.md`).

## Images (spec `2026-11-10-bot-media`)

- **Receiving**: an image from someone the bot answers anyway (the access
  rules above decide first; nothing is downloaded for anyone else) is
  decrypted by calltype_bot and passed to the model with its caption. In a
  group the image needs a caption with `@bot` or must be a reply to the bot.
  JPEG, PNG, GIF and WebP (typed by their bytes) up to `LLM_IMAGE_MAX_BYTES`;
  no downscaling. Voice messages, videos and other files get a short reply
  saying what the bot can read, without a model call.

  | Provider | How the image goes in |
  |---|---|
  | `anthropic` | `image` content block, base64 |
  | `openai` | `image_url` part with a `data:` URL (the model must support vision; a text-only model's error is shown) |
  | `codex-cli` | `codex exec --image=<file>`; the file is written into `LLM_CLI_WORKDIR` (the work folder the sandbox shows) and deleted after the run |
  | `claude-cli` | `--input-format stream-json --output-format stream-json --verbose`, one user message with an `image` block (checked with Claude Code 2.1.319) |

  The history keeps `[image: <name>]` and the caption, never the image, so
  later turns only know that an image was there.
- **Sending** (opt-in, `LLM_PROVIDER=openai` + `LLM_IMAGE_MODEL`): the system
  prompt tells the model to write `[[image: <description>]]` when the user
  asks for a picture. The bridge removes the tag, calls the OpenAI Images
  API (1024x1024, at most 2 per answer, billed to the same key), sends the
  image after the text and deletes the temporary file
  (`<BOT_STORE_PATH>.media`). A failed generation adds a short note.
  Anthropic and the CLIs cannot create images.

## Run

```bash
# once, from the repo root: generate the core's drift code
cd src/client/calltype_core && dart pub get && dart run build_runner build --delete-conflicting-outputs
cd ../../bots/llm_bridge && dart pub get
export CALLTYPE_API_URL=https://api.jaychat.app
export BOT_STORE_KEY=$(openssl rand -base64 32)   # keep it; losing it = new identity
export BOT_STORE_PATH=$HOME/.jay-bots/test/bot.store
export ALLOWED_HANDLES=CT-XXXX-XXXX
export LLM_PROVIDER=anthropic
read -rs ANTHROPIC_API_KEY && export ANTHROPIC_API_KEY
dart run bin/llm_bridge.dart
```

Native bundle (what the release workflow ships): `dart build cli -o out`
gives `out/bundle/bin/llm_bridge` + `out/bundle/lib/` (sqlite). Docker:

```bash
docker build -f src/bots/llm_bridge/Dockerfile -t llm-bridge src
docker run -d --restart unless-stopped -v jay-bot:/data --env-file bot.env llm-bridge
```

## Tests

`dart test`: config rules, both HTTP providers against a loopback fake
(request shape, streaming, errors, 429), both CLI providers with fake
executables (argv, stdin, timeout kill, non-zero exit), the turn logic
(history cap, `/new`, progress edits, chunking, retry, timeout) and the real
bot runtime with the calltype_bot test fakes (owner-only before decrypt,
group members of owner groups, inbound policy, greeting once, images in and
out). `images_test` covers image intake, request bodies, generation and the
image settings. `access_test`
covers who is answered (A4/A5) without a hub.
