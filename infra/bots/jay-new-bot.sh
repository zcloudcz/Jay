#!/usr/bin/env bash
# Jay: create, update or remove a bot on this computer with ONE command.
#
#   curl -fsSL https://app.jaychat.app/bots/new-bot.sh | bash -s -- \
#     --name 'My bot' --owner CT-XXXX-XXXX --provider anthropic
#
# Spec: docs/superpowers/specs/2026-11-09-bot-factory.md (B6). The Jay app
# (Settings > Bots > New bot) prints this command with your handle filled in.
#
# What it does: downloads the bot bundle (no Dart or Docker needed) to
# ~/.jay-bots/<name>/, generates the bot's store key (never printed), asks
# for the provider API key with a hidden prompt (or reads it from the
# environment; never from an argument, so it stays out of shell history),
# writes a 600 settings file, installs a user service (systemd --user on
# Linux, launchd on macOS), starts it and waits until the bot is connected.
# The bot then writes to you in Jay. Rerun with the same --name to update:
# the identity (handle, contacts) is kept. --remove stops and deletes it.
#
# The bot's private keys are created on THIS machine and never leave it; the
# Jay server never sees them. The bot runs only while this machine runs.
set -euo pipefail
umask 077

DEFAULT_API=https://api.jaychat.app
BUNDLE_BASE=${JAY_BOT_BUNDLE_BASE:-https://github.com/zcloudcz/Jay/releases/download/llm-bridge-latest}
IMAGE_LLM=ghcr.io/zcloudcz/jay-llm-bridge:latest
IMAGE_HERMES=ghcr.io/zcloudcz/jay-hermes-bridge:latest
BOTS_DIR=${JAY_BOTS_DIR:-$HOME/.jay-bots}
# Spec 2026-12-09-spaces/arch-key-isolation 3.2 and 5 (AC-D9): 1 only after
# the REAL bridge passed the REAL probe through model.sb (or the model
# user) on a real Mac, recorded with the macOS and CLI versions in
# docs/acceptance/key-isolation.md; flip it together with
# macosSandboxVerified in calltype_bot. While 0, a NEW macOS bot with a CLI
# provider or actions is refused and an existing one runs unisolated.
MACOS_ISOLATION_VERIFIED=0

usage() {
  cat <<'EOF'
Usage: new-bot.sh --name NAME --owner CT-XXXX-XXXX[,CT-...] [options]

  --name NAME          bot name shown in Jay (also the folder/service name)
  --owner HANDLES      your Jay handle(s); only they can talk to the bot
                       (the first one is the root owner who may later sign
                       who else may command the bot, from the Jay app)
  --owner-key FP       the root owner's key fingerprint from the Jay app
                       (8 groups of 4 hex digits, BOT_OWNER_KEY): the bot
                       pins exactly that key and refuses to start on a
                       mismatch. Without it the key the server returns is
                       pinned unverified; confirm later with
                       <bridge> --owner-confirm FP. A rerun keeps it
  --provider P         anthropic (default) | openai | claude-cli | codex-cli | hermes
  --api URL            Jay API (default https://api.jaychat.app)
  --model ID           model id or CLI alias (default: provider's default)
  --prompt TEXT        system prompt (default: friendly assistant)
  --base-url URL       openai: any OpenAI-compatible endpoint (Ollama, OpenRouter, Azure)
  --hermes-url URL     hermes: Hermes API server (default http://127.0.0.1:8642)
  --fallback IDS       providers tried in order when the one before fails
                       before it sent any text (LLM_FALLBACK), comma-separated:
                       anthropic, openai, claude-cli, codex-cli; e.g.
                       --provider claude-cli --fallback codex-cli. Each gets
                       its own key or CLI check like --provider; a rerun keeps
                       them, 'none' removes them
  --group-replies M    members | owners: who besides you the bot answers in a
                       group that you are in (default: members for API keys,
                       owners for claude-cli/codex-cli)
  --public-dm          public bot: ANYONE may write to it in 1:1 (PUBLIC_DM=on;
                       e.g. a demo bot). Limits per stranger (20/h), for all
                       strangers (200/day) and per other bot (5/h); strangers
                       never run actions or generate images; groups stay as
                       above. A rerun keeps it, --no-public-dm turns it off
  --actions VALUE      named commands the bot may run for you (LLM_ACTIONS):
                       'name=command; name2=command2'; 'none' removes them
  --rescue-hermes NAME make this a rescue bot for Hermes: actions status,
                       logs and restart for the systemd user unit (Linux) or
                       launchd label (macOS) NAME; forces --group-replies owners
  --log-file PATH      with --rescue-hermes: 'logs' reads this file (macOS
                       needs it; on Linux it replaces journalctl)
  --model-user NAME    macOS: run every CLI and action as this separate OS
                       user (a role account like _jaymodel, created with one
                       sudo prompt) instead of the sandbox-exec profile
  --bridge-user NAME   hermes: run the bot as this separate OS user (created
                       with one sudo prompt; Linux: a system user like
                       jaybot, macOS: a role account like _jaybot) as a system
                       service in $JAY_SYSTEM_BOTS_DIR (default /var/lib/jay-bots
                       on Linux, /usr/local/var/jay-bots on macOS), so Hermes,
                       which runs as you, cannot read the bot's keys. Default
                       for a NEW bot with a Hermes on this machine
                       (jaybot-<name> / _jaybot_<name>); an existing bot moves
                       there, same identity, when you give it
  --docker             run as a Docker container instead of a native service
  --remove             stop and remove the bot (asks before deleting its identity)
  --yes                with --remove: also delete the identity without asking
  --dry-run            print what would be done, change nothing
  --check-only         claude-cli/codex-cli (also as --fallback): only check that
                       every CLI starts the way the bot service starts it,
                       change nothing
  -h, --help           this help

API keys are read from ANTHROPIC_API_KEY / OPENAI_API_KEY / HERMES_API_KEY if
set, otherwise asked for with a hidden prompt. claude-cli and codex-cli use your
own signed-in Claude Code / Codex CLI (personal use, see the vendors' terms);
CLAUDE_BIN / CODEX_BIN pick a CLI other than the one on your PATH. The same
holds for the providers given with --fallback.

Who can reach the bot: you (the owners); members of a group you are in when
they mention the bot (their questions cost YOUR key or plan); other bots only
in groups whose bot conversation setting allows it; with --public-dm also
anyone in 1:1 (paid from YOUR key or plan, within the limits above).

Key isolation: the bot keeps its keys in ~/.jay-bots/<name>/state/ and is
the only process that can read them. On Linux every CLI and action runs in
a bubblewrap sandbox that sees only the bot's work/ folder, the CLI's own
login folder and the system. A NEW bot with a CLI provider or actions needs
that sandbox (machines without bubblewrap: refused). On macOS the script
writes a sandbox-exec profile (model.sb) instead; it has not passed the
isolation probe on a real Mac yet, so a NEW macOS bot with a CLI provider
or actions is refused for now. An existing bot keeps running, visibly
unisolated, until it can be isolated.

Hermes (--provider hermes) is a model with file tools that the bot does not
start, so the boundary is the OS user: with a Hermes on this machine the bot
runs as its own user (--bridge-user), and it refuses to start a NEW identity
next to a Hermes of the same user. Received files are shared with Hermes
through <bot folder>.exchange (an ACL for you); files Hermes wants to send
must be put there too. Or run both in separate containers:
infra/bots/hermes-isolated.compose.yml. An existing same-user bot keeps
running, visibly unisolated (no form secrets), until you rerun this with
--bridge-user.
EOF
}

die() { printf 'jay-new-bot: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

name='' owner='' provider=anthropic api=$DEFAULT_API model='' prompt=''
base_url='' hermes_url='' remove=0 dry=0 docker=0 yes=0 group_replies='' check_only=0
model_set=0 prompt_set=0 base_url_set=0 hermes_url_set=0 group_replies_set=0
actions='' actions_set=0 rescue='' log_file_arg='' fallback='' fallback_set=0
os_override='' arch_override='' public_dm='' public_dm_set=0 sandbox_only=0
model_user='' bridge_user='' bridge_user_default=0
owner_key='' owner_key_set=0

need_value() { if [ $# -lt 2 ] || [ -z "$2" ]; then die "$1 needs a value (see --help)"; fi; }
while [ $# -gt 0 ]; do
  case "$1" in
    --name) need_value "$@"; name=$2; shift 2 ;;
    --owner) need_value "$@"; owner=$2; shift 2 ;;
    --owner-key) need_value "$@"; owner_key=$2; owner_key_set=1; shift 2 ;;
    --provider) need_value "$@"; provider=$2; shift 2 ;;
    --api) need_value "$@"; api=$2; shift 2 ;;
    --model) need_value "$@"; model=$2; model_set=1; shift 2 ;;
    --prompt) need_value "$@"; prompt=$2; prompt_set=1; shift 2 ;;
    --base-url) need_value "$@"; base_url=$2; base_url_set=1; shift 2 ;;
    --hermes-url) need_value "$@"; hermes_url=$2; hermes_url_set=1; shift 2 ;;
    --group-replies) need_value "$@"; group_replies=$2; group_replies_set=1; shift 2 ;;
    --actions) need_value "$@"; actions=$2; actions_set=1; shift 2 ;;
    --rescue-hermes) need_value "$@"; rescue=$2; shift 2 ;;
    --fallback) need_value "$@"; fallback=$2; fallback_set=1; shift 2 ;;
    --public-dm) public_dm=on; public_dm_set=1; shift ;;
    --no-public-dm) public_dm=off; public_dm_set=1; shift ;;
    --log-file) need_value "$@"; log_file_arg=$2; shift 2 ;;
    --model-user) need_value "$@"; model_user=$2; shift 2 ;;
    --bridge-user) need_value "$@"; bridge_user=$2; shift 2 ;;
    --docker) docker=1; shift ;;
    --remove) remove=1; shift ;;
    --yes) yes=1; shift ;;
    --dry-run) dry=1; shift ;;
    --check-only) check_only=1; shift ;;
    # Test hooks for the dry-run matrix (infra/bots/test-scripts.sh).
    --os) need_value "$@"; os_override=$2; shift 2 ;;
    --arch) need_value "$@"; arch_override=$2; shift 2 ;;
    # Test hook (llm_bridge isolation tests): write only sandbox.sh, exit.
    --write-sandbox-only) sandbox_only=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

# --- validation -------------------------------------------------------------
[ -n "$name" ] || die "--name is required"
[ "${#name}" -le 40 ] || die "--name is longer than 40 characters"
case "$name" in *[[:cntrl:]]*) die "--name must not contain control characters" ;; esac
# Folder and service name: lower-case letters, digits and dashes only, so it
# never needs quoting in a unit file, a plist or a container name. Common
# accented letters become their base letter first ("Muj bot", not "m-j-bot"),
# the same result as the PowerShell script's Unicode decomposition. The
# letters are written as UTF-8 bytes so this file stays ASCII.
ascii_name=$name
accents=($'\xc3\xa1'a $'\xc3\x81'A $'\xc4\x8d'c $'\xc4\x8c'C $'\xc4\x8f'd $'\xc4\x8e'D $'\xc3\xa9'e $'\xc3\x89'E $'\xc4\x9b'e $'\xc4\x9a'E
  $'\xc3\xad'i $'\xc3\x8d'I $'\xc5\x88'n $'\xc5\x87'N $'\xc3\xb3'o $'\xc3\x93'O $'\xc5\x99'r $'\xc5\x98'R $'\xc5\xa1's $'\xc5\xa0'S
  $'\xc5\xa5't $'\xc5\xa4'T $'\xc3\xba'u $'\xc3\x9a'U $'\xc5\xaf'u $'\xc5\xae'U $'\xc3\xbd'y $'\xc3\x9d'Y $'\xc5\xbe'z $'\xc5\xbd'Z
  $'\xc3\xa4'a $'\xc3\x84'A $'\xc3\xb6'o $'\xc3\x96'O $'\xc3\xbc'u $'\xc3\x9c'U $'\xc4\xbe'l $'\xc4\xbd'L $'\xc4\xba'l $'\xc4\xb9'L
  $'\xc3\xb4'o $'\xc3\x94'O $'\xc5\x95'r $'\xc5\x94'R $'\xc3\xa0'a $'\xc3\x80'A $'\xc3\xa2'a $'\xc3\x82'A $'\xc3\xa8'e $'\xc3\x88'E
  $'\xc3\xaa'e $'\xc3\x8a'E $'\xc3\xab'e $'\xc3\x8b'E $'\xc3\xae'i $'\xc3\x8e'I $'\xc3\xaf'i $'\xc3\x8f'I $'\xc3\xbb'u $'\xc3\x9b'U
  $'\xc3\xb9'u $'\xc3\x99'U $'\xc3\xa7'c $'\xc3\x87'C $'\xc3\xb1'n $'\xc3\x91'N)
for pair in "${accents[@]}"; do
  ascii_name=${ascii_name//"${pair%?}"/"${pair: -1}"}
done
slug=$(printf '%s' "$ascii_name" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-*//' -e 's/-*$//' | cut -c1-32)
slug=${slug%-}
[ -n "$slug" ] || die "--name must contain at least one letter or digit (a-z, 0-9)"
service="jay-bot-$slug"

case "$provider" in
  anthropic|openai|claude-cli|codex-cli|hermes) ;;
  *) die "--provider must be anthropic, openai, claude-cli, codex-cli or hermes" ;;
esac

if [ "$remove" = 0 ]; then
  [ -n "$owner" ] || die "--owner is required (your handle: Jay > Settings > Identity)"
  owner=$(printf '%s' "$owner" | LC_ALL=C tr '[:lower:]' '[:upper:]' | tr -d ' ')
  IFS=',' read -r -a owners <<<"$owner"
  [ "${#owners[@]}" -gt 0 ] || die "--owner is empty"
  for h in "${owners[@]}"; do
    [[ "$h" =~ ^CT-[A-Z0-9]{4}-[A-Z0-9]{4}$ ]] || die "--owner: '$h' is not a Jay handle (CT-XXXX-XXXX)"
  done
  if [ "$owner_key_set" = 1 ]; then
    # arch-delegation.md 2.1: 32 hex digits; spaces, dashes and case are
    # tolerated and normalised to the app's 'xxxx xxxx ...' form.
    fp_hex=$(printf '%s' "$owner_key" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -d ' :-')
    [[ "$fp_hex" =~ ^[0-9a-f]{32}$ ]] || die "--owner-key: not a key fingerprint (32 hex digits, from Jay > Settings > Bots)"
    owner_key=$(printf '%s' "$fp_hex" | LC_ALL=C sed -e 's/\(....\)/\1 /g' -e 's/ $//')
  fi
  case "$api" in
    https://*|http://localhost*|http://127.0.0.1*) api=${api%/} ;;
    *) die "--api must be an https:// URL" ;;
  esac
  case "$prompt" in *$'\n'*) [ "$docker" = 0 ] || die "--prompt must be one line with --docker" ;; esac
  if [ "$docker" = 1 ]; then
    case "$provider" in
      claude-cli|codex-cli) die "--provider $provider needs your signed-in CLI on this machine; it cannot run in Docker. Drop --docker." ;;
    esac
  fi
  if [ "$base_url_set" = 1 ]; then
    [ "$provider" = openai ] || die "--base-url is only for --provider openai"
    case "$base_url" in http://*|https://*) base_url=${base_url%/} ;; *) die "--base-url must be an http(s) URL" ;; esac
  fi
  if [ "$hermes_url_set" = 1 ]; then
    [ "$provider" = hermes ] || die "--hermes-url is only for --provider hermes"
  fi
  if [ "$group_replies_set" = 1 ]; then
    [ "$provider" != hermes ] || die "--group-replies is not for --provider hermes (Hermes answers owners only)"
    case "$group_replies" in members|owners) ;; *) die "--group-replies must be members or owners" ;; esac
  fi
  # Spec 2026-11-27-bot-public-dm P11: the public mode lives in llm_bridge.
  if [ "$public_dm" = on ] && [ "$provider" = hermes ]; then
    die "--public-dm is not for --provider hermes (Hermes answers owners only)"
  fi
  if [ "$fallback_set" = 1 ] && [ "$provider" = hermes ]; then
    die "--fallback is not for --provider hermes (Hermes falls back between its models itself)"
  fi
  # Spec 2026-11-12-llm-bridge-fallback-rescue A5: actions run commands on
  # THIS machine, so neither Hermes (no actions) nor a container fits.
  if [ "$actions_set" = 1 ] || [ -n "$rescue" ]; then
    [ "$provider" != hermes ] || die "--actions and --rescue-hermes are not for --provider hermes"
    [ "$docker" = 0 ] || die "--actions and --rescue-hermes run commands on this machine; drop --docker"
  fi
  case "$actions" in *$'\n'*) die "--actions must be one line" ;; esac
  if [ -n "$log_file_arg" ]; then
    [ -n "$rescue" ] || die "--log-file is only for --rescue-hermes"
    case "$log_file_arg" in /*) ;; *) die "--log-file must be an absolute path" ;; esac
    case "$log_file_arg" in *"'"*|*'"'*|*';'*) die "--log-file must not contain quotes or ;" ;; esac
  fi
  if [ -n "$rescue" ]; then
    [[ "$rescue" =~ ^[A-Za-z0-9@._:-]{1,128}$ ]] || die "--rescue-hermes: '$rescue' is not a systemd unit or launchd label name (letters, digits, @ . _ : -)"
    if [ "$group_replies_set" = 1 ] && [ "$group_replies" != owners ]; then
      die "--rescue-hermes answers owners only; drop --group-replies $group_replies"
    fi
    [ "$public_dm" != on ] || die "--rescue-hermes answers owners only; drop --public-dm"
    # A rescue bot must never act for anyone but its owners.
    group_replies=owners group_replies_set=1 public_dm=off public_dm_set=1
  fi
fi

# --- platform -----------------------------------------------------------------
os=${os_override:-$(uname -s)}
arch=${arch_override:-$(uname -m)}
case "$os" in
  Linux|linux) os=linux ;;
  Darwin|macos|darwin) os=macos ;;
  *) [ "$docker" = 1 ] || die "unsupported system '$os': use --docker, or on Windows the PowerShell command" ;;
esac
case "$arch" in
  x86_64|amd64|x64) arch=x64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) [ "$docker" = 1 ] || die "unsupported CPU '$arch': use --docker" ;;
esac
if [ "$docker" = 0 ] && [ "$os" = macos ] && [ "$arch" != arm64 ]; then
  die "Intel Macs have no native bundle yet: use --docker"
fi
if [ -n "$model_user" ]; then
  [ "$os" = macos ] && [ "$docker" = 0 ] || die "--model-user is for a native bot on macOS (Linux uses the bubblewrap sandbox, Docker its own model user)"
  [ "$provider" != hermes ] || die "--model-user is not for --provider hermes"
  # A role account name: no quoting needed in sudoers, dscl or an ACL.
  [[ "$model_user" =~ ^_[a-z][a-z0-9_]{0,30}$ ]] || die "--model-user must be a role account name like _jaymodel (starts with _, then a-z, 0-9, _)"
fi

if [ -n "$bridge_user" ]; then
  [ "$provider" = hermes ] || die "--bridge-user is for --provider hermes (other bots isolate their model with the sandbox instead)"
  [ "$docker" = 0 ] || die "--bridge-user is for a native bot; with Docker run the bot and Hermes in separate containers (infra/bots/hermes-isolated.compose.yml)"
  if [ "$os" = macos ]; then
    [[ "$bridge_user" =~ ^_[a-z][a-z0-9_]{0,30}$ ]] || die "--bridge-user on macOS must be a role account name like _jaybot (starts with _, then a-z, 0-9, _)"
  else
    [[ "$bridge_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--bridge-user must be a system user name like jaybot (a-z, 0-9, _ and -, at most 32)"
  fi
  [ "$bridge_user" != "$(id -un)" ] || die "--bridge-user must be another OS user than yours: Hermes runs as you"
fi

bot_dir="$BOTS_DIR/$slug"
env_file="$bot_dir/bot.env"
log_file="$bot_dir/bot.log"
bridge=llm_bridge
[ "$provider" = hermes ] && bridge=hermes_bridge
if [ "$docker" = 1 ]; then
  mode=docker
elif [ "$os" = macos ]; then
  mode=launchd
elif [ -n "$os_override" ]; then
  mode=systemd # dry-run matrix: assume a normal desktop/server
elif command -v systemctl > /dev/null 2>&1 && systemctl --user show-environment > /dev/null 2>&1; then
  mode=systemd
else
  mode=background # no user systemd (WSL1, minimal containers)
fi
plist="$HOME/Library/LaunchAgents/cz.zcloud.$service.plist"
unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$service.service"

# Prints a command (shell-quoted) in dry-run, runs it otherwise.
run() {
  if [ "$dry" = 1 ]; then
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}
note() { if [ "$dry" = 1 ]; then printf '[dry-run] %s\n' "$*"; fi; }

tty_ok() { [ -r /dev/tty ] && [ -w /dev/tty ] && { : < /dev/tty; } 2> /dev/null; }

# Single-quotes $1 for a POSIX sh file: ' -> '\''
shq() { local v=${1//\'/\'\\\'\'}; printf "'%s'" "$v"; }

# Joins dirs into a PATH value, skipping empty and repeated ones.
path_join() {
  local out='' d
  for d in "$@"; do
    [ -n "$d" ] || continue
    case ":$out:" in *":$d:"*) ;; *) out=${out:+$out:}$d ;; esac
  done
  printf '%s' "$out"
}

# Follows symlinks to the real file (portable: no `readlink -f` on older macOS).
resolve_path() {
  local p=$1 link n=0
  while [ -L "$p" ] && [ "$n" -lt 40 ]; do
    link=$(readlink "$p")
    case "$link" in /*) p=$link ;; *) p="$(dirname "$p")/$link" ;; esac
    n=$((n + 1))
  done
  printf '%s/%s' "$(cd "$(dirname "$p")" && pwd -P)" "$(basename "$p")"
}

# Sets interp (the interpreter a script CLI names in its shebang, empty for
# a native binary), interp_bin (its path), interp_env (1 = found via PATH,
# `#!/usr/bin/env`; 0 = an absolute #! path) and interp_dirs (its dir as found on this user's PATH,
# then its real dir if that differs: the first survives a version upgrade,
# the second a removed symlink). Dies when the interpreter is missing.
find_interpreter() { # cli_path
  interp='' interp_dirs=() interp_bin='' interp_env=0
  local line found w
  local -a words
  [ -f "$1" ] && [ -r "$1" ] || return 0 # dry-run matrix: no such file
  [ "$(head -c 2 "$1" 2> /dev/null || true)" = '#!' ] || return 0
  line=$(head -n 1 "$1" | tr -d '\r') # head follows the symlink
  read -r -a words <<<"${line#\#!}"
  [ "${#words[@]}" -gt 0 ] || return 0
  if [ "$(basename "${words[0]}")" = env ]; then
    # `#!/usr/bin/env node`, `#!/usr/bin/env -S node --flag`
    for w in "${words[@]:1}"; do
      case "$w" in
        -S*) w=${w#-S}; [ -n "$w" ] || continue ;;
        -*|*=*) continue ;;
      esac
      interp=$w
      break
    done
    [ -n "$interp" ] || return 0
    found=$(type -P "$interp" || true)
    [ -n "$found" ] || die "$cli at $1 is a script that runs '$interp' (#!${line#\#!}), but '$interp' is not on your PATH. Install it (node: https://nodejs.org) so that '$interp' works in this terminal, then run this command again."
    case "$found" in /*) ;; *) found="$(cd "$(dirname "$found")" && pwd)/$(basename "$found")" ;; esac
    interp_env=1
  else
    found=${words[0]}
    interp=$(basename "$found")
    [ -x "$found" ] || die "$cli at $1 needs the interpreter $found, which does not exist. Reinstall $cli, then run this command again."
  fi
  interp_bin=$found
  interp_dirs=("$(dirname "$found")")
  w=$(dirname "$(resolve_path "$found")")
  [ "$w" = "${interp_dirs[0]}" ] || interp_dirs+=("$w")
}

# Escapes text for an XML element (launchd plist).
xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# Prints a file of this bot. A bot that runs as its own OS user
# (--bridge-user) keeps its files in a folder only that user can open, so
# they are read through sudo (not in a dry run).
read_file() {
  if [ -r "$1" ]; then cat -- "$1"
  elif [ -n "$bridge_user" ] && [ "$dry" = 0 ] && sudo test -f "$1"; then sudo cat -- "$1"; fi
}
file_exists() {
  [ -e "$1" ] || { [ -n "$bridge_user" ] && [ "$dry" = 0 ] && sudo test -e "$1"; }
}

# Reads KEY from the existing settings file (rerun = update). The file is
# ours, 600, and written with shq(), so evaluating it in a subshell is safe.
# A bot that moves to its own OS user still finds the settings of its old
# same-user folder ($user_env_file).
old_value() {
  local text v=''
  text=$(read_file "$env_file" || true)
  if [ -n "$text" ]; then
    v=$( set +u; eval "$text"; printf '%s' "${!1:-}" )
  fi
  if [ -z "$v" ] && [ "${user_env_file:-$env_file}" != "$env_file" ] && [ -f "$user_env_file" ]; then
    # shellcheck disable=SC1090
    v=$( set +u; . "$user_env_file"; printf '%s' "${!1:-}" )
  fi
  printf '%s' "$v"
}

# --- Hermes: the bot as its own OS user (arch-key-isolation 2.2) -------------
# Hermes runs as the operator and has file tools: in the same OS user it
# could read the bot's keys, and the bot cannot sandbox a process it does
# not start. So with a Hermes on this machine the bot runs as another OS
# user, as a system service, in a folder Hermes' user cannot open. A NEW
# bot gets that by default; an EXISTING same-user bot keeps running
# (unisolated, visibly) until the operator gives --bridge-user.
if [ "$os" = macos ]; then SYSTEM_BOTS_DIR=${JAY_SYSTEM_BOTS_DIR:-/usr/local/var/jay-bots}
else SYSTEM_BOTS_DIR=${JAY_SYSTEM_BOTS_DIR:-/var/lib/jay-bots}; fi
# 1 only after a real Mac run recorded in docs/acceptance/key-isolation.md
# (flip together with hermesMacosBridgeUserVerified in hermes_bridge): while
# 0 a NEW macOS bot next to a local Hermes is refused (the bot would exit 78).
HERMES_MACOS_BRIDGE_USER_VERIFIED=0
user_bot_dir=$bot_dir
user_env_file=$env_file
bridge_user_file="$user_bot_dir/bridge-user"
hermes_local=0 hermes_same_user_store=0
# --remove needs no --provider: the note alone says where the bot lives.
if [ "$docker" = 0 ] && [ -z "$bridge_user" ] && [ "$remove" = 1 ]; then
  bridge_user=$(cat "$bridge_user_file" 2> /dev/null || true)
fi
if [ "$provider" = hermes ] && [ "$docker" = 0 ]; then
  [ -n "$bridge_user" ] || bridge_user=$(cat "$bridge_user_file" 2> /dev/null || true)
  h_url=$hermes_url
  [ "$hermes_url_set" = 1 ] || h_url=$(old_value HERMES_URL)
  [ -n "$h_url" ] || h_url=http://127.0.0.1:8642
  h_host=${h_url#*://}
  h_host=${h_host%%/*}
  case "$h_host" in
    \[*) h_host=${h_host%%]*}; h_host=${h_host#\[} ;;
    *) h_host=${h_host%:*} ;;
  esac
  case "$h_host" in localhost|127.*|::1|0.0.0.0) hermes_local=1 ;; esac
  { [ -f "$user_bot_dir/state/bot.store" ] || [ -f "$user_bot_dir/data/bot.store" ]; } && hermes_same_user_store=1
  if [ -z "$bridge_user" ] && [ "$hermes_local" = 1 ] && [ "$hermes_same_user_store" = 0 ] && [ "$remove" = 0 ]; then
    if [ "$os" = macos ]; then bridge_user="_jaybot_${slug//-/_}"; else bridge_user="jaybot-$slug"; fi
    bridge_user=${bridge_user:0:32}
    bridge_user_default=1
  fi
fi
if [ -n "$bridge_user" ]; then
  bot_dir="$SYSTEM_BOTS_DIR/$slug"
  env_file="$bot_dir/bot.env"
  log_file="$bot_dir/bot.log"
  exchange_dir="$SYSTEM_BOTS_DIR/$slug.exchange"
  if [ "$os" = macos ]; then mode=daemon; else mode=system; fi
fi
# Test hooks (infra/bots/test-scripts.sh installs into a temp folder).
sys_unit="${JAY_SYSTEM_UNIT_DIR:-/etc/systemd/system}/$service.service"
daemon_plist="${JAY_LAUNCH_DAEMONS_DIR:-/Library/LaunchDaemons}/cz.zcloud.$service.plist"

# --- remove -------------------------------------------------------------------
stop_service() {
  case "$mode" in
    systemd)
      if [ -f "$unit" ] || [ "$dry" = 1 ]; then
        run systemctl --user disable --now "$service.service" || true
      fi ;;
    launchd)
      if [ -f "$plist" ] || [ "$dry" = 1 ]; then
        run launchctl bootout "gui/$(id -u)" "$plist" 2> /dev/null || true
      fi ;;
    background)
      if [ -f "$bot_dir/bot.pid" ]; then
        run kill "$(cat "$bot_dir/bot.pid")" 2> /dev/null || true
        run rm -f "$bot_dir/bot.pid"
      fi ;;
    docker)
      run docker rm -f "$service" > /dev/null 2>&1 || true ;;
    system)
      if [ -f "$sys_unit" ] || [ "$dry" = 1 ]; then
        run sudo systemctl disable --now "$service.service" || true
      fi ;;
    daemon)
      if [ -f "$daemon_plist" ] || [ "$dry" = 1 ]; then
        run sudo launchctl bootout system "$daemon_plist" 2> /dev/null || true
      fi ;;
  esac
}

if [ "$remove" = 1 ]; then
  say "Removing bot '$name' ($service)."
  stop_service
  case "$mode" in
    systemd) run rm -f "$unit"; run systemctl --user daemon-reload ;;
    launchd) run rm -f "$plist" ;;
    system) run sudo rm -f "$sys_unit"; run sudo systemctl daemon-reload ;;
    daemon) run sudo rm -f "$daemon_plist" ;;
  esac
  # The macOS model user's sudoers rule (spec 3.2): it only ever served
  # this bot. The role account itself is left: other bots may use it.
  if [ -f "/etc/sudoers.d/$service" ]; then run sudo rm -f "/etc/sudoers.d/$service"; fi
  delete=0
  if [ "$yes" = 1 ]; then
    delete=1
  elif [ "$dry" = 0 ] && tty_ok; then
    printf 'Also delete its identity and chat history (%s)? The handle stops working for good. [y/N] ' "$bot_dir" > /dev/tty
    read -r answer < /dev/tty || answer=''
    case "$answer" in y|Y|yes|YES|a|A|ano) delete=1 ;; esac
  else
    note "would ask before deleting the identity in $bot_dir"
  fi
  if [ "$delete" = 1 ]; then
    if [ -n "$bridge_user" ]; then
      # The bot's own OS user served only this bot.
      run sudo rm -rf "$bot_dir" "$exchange_dir"
      if [ "$os" = macos ]; then run sudo /usr/sbin/sysadminctl -deleteUser "$bridge_user" || true
      else run sudo userdel "$bridge_user" || true; fi
      run rm -rf "$user_bot_dir"
    fi
    run rm -rf "$bot_dir"
    [ "$mode" = docker ] && { run docker volume rm "$service" > /dev/null 2>&1 || true; }
    say "Deleted. The bot's identity is gone."
  else
    say "Service removed. Identity kept in $bot_dir$([ "$mode" = docker ] && printf ' and Docker volume %s' "$service")."
    say "Run the setup command again with --name '$name' to bring the same bot back."
  fi
  exit 0
fi

# --- provider chain (spec 2026-11-12-llm-bridge-fallback-rescue F1, F2, F12) --
# --provider first, then every --fallback in order. Same rules as the
# bridge's LLM_FALLBACK check (a known id, no duplicate, not the primary),
# so a bad list stops here instead of the bot exiting with 78 later.
fallbacks=()
if [ "$provider" != hermes ]; then
  fb_hint=''
  if [ "$fallback_set" = 0 ]; then
    fallback=$(old_value LLM_FALLBACK)
    fb_hint=" (stored in $env_file: give --fallback again, or --fallback none)"
  fi
  fallback=$(printf '%s' "$fallback" | LC_ALL=C tr '[:upper:]' '[:lower:]' | tr -d ' \t')
  [ "$fallback" != none ] || fallback=''
  IFS=',' read -r -a fb_parts <<<"$fallback"
  for f in ${fb_parts[@]+"${fb_parts[@]}"}; do
    [ -n "$f" ] || continue
    case "$f" in
      anthropic|openai|claude-cli|codex-cli) ;;
      *) die "--fallback: '$f' is unknown; use anthropic, openai, claude-cli or codex-cli$fb_hint" ;;
    esac
    [ "$f" != "$provider" ] || die "--fallback: $f is already --provider; list only the providers to try after it$fb_hint"
    for g in ${fallbacks[@]+"${fallbacks[@]}"}; do
      [ "$g" != "$f" ] || die "--fallback: $f is listed twice$fb_hint"
    done
    if [ "$docker" = 1 ]; then
      case "$f" in
        claude-cli|codex-cli) die "--fallback $f needs your signed-in CLI on this machine; it cannot run in Docker. Drop --docker or that fallback." ;;
      esac
    fi
    fallbacks+=("$f")
  done
fi
fallback=''
for f in ${fallbacks[@]+"${fallbacks[@]}"}; do fallback=${fallback:+$fallback,}$f; done
chain=("$provider" ${fallbacks[@]+"${fallbacks[@]}"})
chain_text=$provider
for f in ${fallbacks[@]+"${fallbacks[@]}"}; do chain_text="$chain_text -> $f"; done
has_cli=0
for p in "${chain[@]}"; do
  case "$p" in claude-cli|codex-cli) has_cli=1 ;; esac
done
if [ "$check_only" = 1 ] && [ "$has_cli" = 0 ]; then
  die "--check-only is for claude-cli or codex-cli (as --provider or --fallback)"
fi
# Not secret, so shown (also in dry-run): which provider answers when.
if [ -n "$fallback" ]; then
  say "Provider chain: $chain_text (the next one answers when the one before fails before it sent any text)"
fi

# --- secrets --------------------------------------------------------------------
key_of() {
  case "$1" in
    anthropic) printf ANTHROPIC_API_KEY ;;
    openai) printf OPENAI_API_KEY ;;
    hermes) printf HERMES_API_KEY ;;
  esac
}

# K2/K3 (spec 2026-12-09-spaces/arch-key-isolation): the key lives in
# state/bot.key; an older install kept it in bot.env. Either keeps the
# identity.
old_file() { # path: prints the trimmed content of an existing file
  read_file "$1" | tr -d ' \t\r\n'
}
store_key=$(old_value BOT_STORE_KEY)
[ -n "$store_key" ] || store_key=$(old_file "$bot_dir/state/bot.key")
# A same-user bot moving to its own OS user keeps its key (same identity).
[ -n "$store_key" ] || [ "$user_bot_dir" = "$bot_dir" ] || store_key=$(old_file "$user_bot_dir/state/bot.key")
if [ -z "$store_key" ] && [ -n "$bridge_user" ] && { [ "$hermes_same_user_store" = 1 ] || file_exists "$bot_dir/state/bot.store"; }; then
  [ "$dry" = 1 ] || die "the existing bot store has no readable key (bot.key or BOT_STORE_KEY); refusing to create a new identity over it"
fi
if [ -z "$store_key" ]; then
  if [ "$dry" = 1 ]; then
    note "would generate BOT_STORE_KEY (32 random bytes, never printed)"
  elif command -v openssl > /dev/null 2>&1; then
    store_key=$(openssl rand -base64 32)
  else
    store_key=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
  fi
else
  note "keeps the existing BOT_STORE_KEY (same identity)"
fi

# The API key of every API provider in the chain: from the environment, the
# stored settings, or a hidden prompt (never an argument). key_vars/key_vals
# are parallel lists; a fallback needs its key exactly like --provider (F2).
key_vars=() key_vals=() key_provs=()
for p in "${chain[@]}"; do
  key_var=$(key_of "$p")
  [ -n "$key_var" ] || continue
  role=''
  [ "$p" = "$provider" ] || role=" for --fallback $p"
  api_key=${!key_var:-}
  [ -n "$api_key" ] || api_key=$(old_value "$key_var")
  if [ -z "$api_key" ]; then
    # provider.key belongs to the stored primary only: a switched provider
    # must not inherit another vendor's key.
    if [ "$p" = "$provider" ] && [ "$p" = hermes ] && [ -n "$(old_value HERMES_URL)" ]; then
      api_key=$(old_file "$bot_dir/state/provider.key")
      [ -n "$api_key" ] || api_key=$(old_file "$user_bot_dir/state/provider.key")
    elif [ "$p" = "$provider" ] && [ "$(old_value LLM_PROVIDER)" = "$p" ]; then api_key=$(old_file "$bot_dir/state/provider.key")
    elif [ "$p" != "$provider" ]; then api_key=$(old_file "$bot_dir/state/$p.key"); fi
  fi
  if [ -z "$api_key" ]; then
    optional=0
    # A local OpenAI-compatible server (Ollama, LM Studio) needs no key.
    [ "$p" = "$provider" ] && [ "$provider" = openai ] && [ "$base_url_set" = 1 ] && optional=1
    if [ "$dry" = 1 ]; then
      note "would ask for $key_var$role with a hidden prompt"
    elif tty_ok; then
      hint=''
      case "$p" in
        anthropic) hint=' (https://platform.claude.com > API keys)' ;;
        openai) [ "$optional" = 1 ] && hint=' (empty if the server needs none)' || hint=' (https://platform.openai.com/api-keys)' ;;
        hermes) hint=" (Hermes' API_SERVER_KEY)" ;;
      esac
      printf '%s%s%s: ' "$key_var" "$role" "$hint" > /dev/tty
      IFS= read -rs api_key < /dev/tty || api_key=''
      printf '\n' > /dev/tty
    fi
    if [ -z "$api_key" ] && [ "$optional" = 0 ] && [ "$dry" = 0 ]; then
      die "$key_var is needed$role: set it in the environment or run this in a terminal"
    fi
  fi
  key_vars+=("$key_var")
  key_vals+=("$api_key")
  key_provs+=("$p")
done

# Keep earlier optional settings on a rerun unless given again.
[ "$model_set" = 1 ] || model=$(old_value LLM_MODEL)
[ "$prompt_set" = 1 ] || prompt=$(old_value LLM_SYSTEM_PROMPT)
[ "$base_url_set" = 1 ] || base_url=$(old_value OPENAI_BASE_URL)
# Only for --provider openai: with an openai fallback a stored custom
# endpoint would make the bridge refuse to start (spec F3).
[ "$provider" = openai ] || base_url=''
[ "$group_replies_set" = 1 ] || group_replies=$(old_value GROUP_REPLIES)
[ "$public_dm_set" = 1 ] || public_dm=$(old_value PUBLIC_DM)
[ "$owner_key_set" = 1 ] || owner_key=$(old_value BOT_OWNER_KEY)
[ "$provider" != hermes ] || public_dm=''
# Limits the owner tuned by hand in bot.env survive a rerun (no options).
public_rate=$(old_value LLM_PUBLIC_RATE)
public_daily=$(old_value LLM_PUBLIC_DAILY)
public_bot_rate=$(old_value LLM_PUBLIC_BOT_RATE)
if [ "$provider" = hermes ]; then
  [ "$hermes_url_set" = 1 ] || hermes_url=$(old_value HERMES_URL)
  [ -n "$hermes_url" ] || hermes_url=http://127.0.0.1:8642
fi
if [ "$provider" = openai ] && [ -n "$base_url" ] && [ -z "$model" ]; then
  die "--model is required with --base-url (the endpoint decides which models exist)"
fi

# --- actions (spec 2026-11-12-llm-bridge-fallback-rescue A5) -----------------
# The bridge runs these commands itself, without a shell; the model can only
# name them. Presets per OS for a Hermes rescue bot; --actions adds more.
[ "$actions_set" = 1 ] || actions=$(old_value LLM_ACTIONS)
[ "$actions" != none ] || actions=''
if [ -n "$rescue" ]; then
  if [ "$os" = macos ]; then
    target="gui/$(id -u)/$rescue"
    preset="status=launchctl print $target; restart=launchctl kickstart -k $target"
    if [ -n "$log_file_arg" ]; then
      preset="$preset; logs=tail -n 200 '$log_file_arg'"
    else
      say "Note: launchd keeps no log of its own; add --log-file <Hermes log> for a 'logs' action."
    fi
  else
    preset="status=systemctl --user status $rescue --no-pager; restart=systemctl --user restart $rescue"
    if [ -n "$log_file_arg" ]; then
      preset="$preset; logs=tail -n 200 '$log_file_arg'"
    else
      preset="$preset; logs=journalctl --user -u $rescue -n 200 --no-pager"
    fi
  fi
  if [ "$actions_set" = 1 ] && [ -n "$actions" ]; then
    actions="$preset; $actions"
  else
    actions=$preset
  fi
fi
# Not secret by contract (the bridge logs them too), so shown here.
[ -z "$actions" ] || say "Actions (run by the bot for its owners in 1:1 chats only): $actions"

# --- isolation (spec 2026-12-09-spaces/arch-key-isolation 3.1) ------------------
# On Linux every model CLI and every action of the bot runs under bubblewrap
# in a view that contains only the system folders, the CLI with its
# interpreter, the bot's work/ folder and the CLI's own login folder. The
# bridge runs OUTSIDE it and alone holds the keys (state/). WHY bubblewrap
# and not systemd's TemporaryFileSystem=/BindPaths=: Ubuntu's default
# AppArmor rule against unprivileged user namespaces stops a user unit from
# setting up mounts (226/NAMESPACE, or the setting is silently ignored),
# while Ubuntu ships an AppArmor profile that lets bwrap do exactly this.
# Decided here, before the CLI check, because that check starts the CLI the
# way the bridge will: inside the sandbox.
sandbox=0
if [ "$os" = linux ] && [ "$docker" = 0 ]; then
  if [ -n "$os_override" ] && [ "$dry" = 1 ] && [ "$check_only" = 0 ]; then
    sandbox=1 # dry-run matrix: assume bubblewrap is installed
  elif command -v bwrap > /dev/null 2>&1 \
    && bwrap --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
      --unshare-user --die-with-parent /usr/bin/true > /dev/null 2>&1; then
    sandbox=1
  fi
fi
# macOS (spec 3.2): first choice a sandbox-exec profile (model.sb) that the
# bridge completes per launch; second choice a dedicated model user
# (--model-user). Neither is verified yet (MACOS_ISOLATION_VERIFIED).
macsb=0
if [ "$os" = macos ] && [ "$docker" = 0 ] && [ -z "$model_user" ]; then
  if [ -n "$os_override" ] && { [ "$dry" = 1 ] || [ "$sandbox_only" = 1 ]; } && [ "$check_only" = 0 ]; then
    macsb=1 # dry-run matrix: assume sandbox-exec is present
  elif [ -x /usr/bin/sandbox-exec ] && /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true > /dev/null 2>&1; then
    macsb=1
  fi
fi

# The real path of a folder that may not exist yet: its nearest existing
# parent resolved (pwd -P), the rest appended. The sandbox matches real
# paths (/var is /private/var on macOS).
real_dir() {
  local p=$1 tail=''
  while [ ! -d "$p" ] && [ "$p" != / ] && [ "$p" != . ]; do
    tail="/$(basename "$p")$tail"
    p=$(dirname "$p")
  done
  printf '%s%s' "$(cd "$p" && pwd -P)" "$tail"
}

# $1 as an SBPL string literal ("..." with \ and \" escaped).
sb_str() { local v=${1//\\/\\\\}; v=${v//\"/\\\"}; printf '"%s"' "$v"; }

# Writes $1 (the bot's model.sb, spec 3.2): the base sandbox-exec profile
# of every model and action child on macOS. The bridge reads it and appends
# per launch the work folder and the CLI login folder (read-write),
# SANDBOX_RO_PATHS, and LAST a deny of every protected path of its actual
# configuration; it passes the result with sandbox-exec -p. SBPL applies
# the last matching rule. Paths are resolved now: a CLI or interpreter that
# moves (a new node version under nvm) needs a rerun of this command.
write_macos_profile() {
  local i home_real bot_real r d out='' meta=''
  home_real=$(real_dir "$HOME")
  bot_real=$(real_dir "$bot_dir")
  allow_ro() { # path filter
    case "$1/" in "$home_real"/*|"$HOME"/*) ;; *) return 0 ;; esac # outside home: readable by default
    out="$out(allow file-read* ($2 $(sb_str "$1")))"$'\n'
    d=$(dirname "$1")
    while [ "$d" != / ] && [ "$d" != . ]; do
      case "$meta" in *"<$d>"*) ;; *) meta="$meta<$d>" ;; esac
      d=$(dirname "$d")
    done
  }
  for ((i = 0; i < ncli; i++)); do
    r=${cl_paths[$i]}
    [ -e "$r" ] && r=$(resolve_path "$r")
    case "$r" in
      */node_modules/*) allow_ro "${r%%/node_modules/*}/node_modules" subpath ;;
      *) allow_ro "$(dirname "$r")" subpath ;;
    esac
    [ "$r" = "${cl_paths[$i]}" ] || allow_ro "${cl_paths[$i]}" literal
    if [ -n "${cl_ibin[$i]}" ]; then
      allow_ro "$(dirname "${cl_ibin[$i]}")" subpath
      [ -z "${cl_ireal[$i]}" ] || allow_ro "$(dirname "${cl_ireal[$i]}")" subpath
    fi
  done
  {
    printf ';; Generated by jay-new-bot.sh (spec 2026-12-09-spaces/arch-key-isolation\n'
    printf ';; 3.2): base sandbox-exec profile of every model and action child of the\n'
    printf ';; bot on macOS. The bot runs outside it and alone holds its keys; it adds\n'
    printf ';; the work and login folders per launch and denies its state LAST.\n'
    printf ';; NOT VERIFIED on a real Mac yet: CLI providers and actions do not start\n'
    printf ';; in the protected mode until docs/acceptance/key-isolation.md says so.\n'
    printf '(version 1)\n(allow default)\n'
    printf ';; Writes: nowhere but devices and the per-user temp folder; the bot adds\n'
    printf ';; the work folder and the CLI login folder of each launch.\n'
    printf '(deny file-write*)\n'
    printf '(allow file-write* (literal "/dev/null"))\n'
    printf '(allow file-write* (literal "/dev/zero"))\n'
    printf '(allow file-write* (literal "/dev/dtracehelper"))\n'
    printf '(allow file-write* (regex #"^/dev/tty"))\n'
    printf '(allow file-write* (regex #"^/dev/fd/"))\n'
    printf '(allow file-write* (subpath "/private/var/folders"))\n'
    printf ';; The home folder does not exist for the model (~/.claude, ~/.codex,\n'
    printf ';; other bots, this bot folder): no read, no write.\n'
    printf '(deny file-read* file-write* (subpath %s))\n' "$(sb_str "$home_real")"
    [ "$home_real" = "$HOME" ] || printf '(deny file-read* file-write* (subpath %s))\n' "$(sb_str "$HOME")"
    printf ';; The provider CLIs and their interpreters (read-only).\n'
    printf '%s' "$out"
    local rest=$meta m
    while [ -n "$rest" ]; do
      m=${rest#<}; m=${m%%>*}; rest=${rest#<"$m">}
      printf '(allow file-read-metadata (literal %s))\n' "$(sb_str "$m")"
    done
    printf ';; The bot state and settings: LAST, so no rule above can open them.\n'
    for d in state data bot.env run.sh bot.log bot.log.1; do
      printf '(deny file-read* file-write* (subpath %s))\n' "$(sb_str "$bot_real/$d")"
    done
  } > "$1"
  chmod 600 "$1"
}

# Writes $1 (the bot's sandbox.sh): runs ONE child ("$@") under bubblewrap
# (see "isolation"). Knows EVERY CLI of the provider chain (spec F12: a
# fallback CLI must start in the same sandbox), each with its interpreter.
# The CLIs' and interpreters' real locations are resolved at EVERY start, so
# a CLI update that moves its files keeps working after a restart. Uses the
# cl_* lists filled in "CLI providers".
write_sandbox() {
  local i clis='' interps='' ireals='' ienvs=''
  for ((i = 0; i < ncli; i++)); do
    clis="$clis $(shq "${cl_paths[$i]}")"
    interps="$interps $(shq "${cl_ibin[$i]}")"
    ireals="$ireals $(shq "${cl_ireal[$i]}")"
    ienvs="$ienvs ${cl_ienv[$i]}"
  done
  cat > "$1" <<EOF
#!/usr/bin/env bash
# Generated by jay-new-bot.sh (spec 2026-12-09-spaces/arch-key-isolation
# 3.1): runs ONE model or action child of the bot under bubblewrap. The bot
# itself runs outside and alone holds its keys. The view is an explicit
# allowlist on an empty root: system folders read-only, the provider CLIs
# with their interpreters, the work folder and the login folder the bot
# names (read-write). The bot folder (state/, bot.env, run.sh, logs) and the
# rest of the home folder do not exist inside.
#   sandbox.sh [--action] [--work DIR] [--rw DIR]... [--ro PATH]... [--print] -- CMD ARGS
# --print prints the bubblewrap argument list (NUL-separated) instead of
# running it: the bot checks it against its protected paths (K10).
# Try it: sandbox.sh -- /bin/sh -c 'ls -a ~'
set -eu
DIR=$(shq "$bot_dir")
# Every CLI of the provider chain (LLM_PROVIDER, then LLM_FALLBACK); per CLI
# the interpreter of a script CLI (npm: node) as found on the PATH, its real
# file at install time, and 1 when the CLI finds it via PATH.
CLIS=(${clis# })
INTERPS=(${interps# })
INTERP_REALS=(${ireals# })
INTERP_ENVS=(${ienvs# })
action=0 print=0 work='' rw=() ro=()
while [ \$# -gt 0 ]; do
  case "\$1" in
    --action) action=1; shift ;;
    --print) print=1; shift ;;
    --work) work=\$2; shift 2 ;;
    --rw) rw+=("\$2"); shift 2 ;;
    --ro) ro+=("\$2"); shift 2 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
if [ \$# = 0 ]; then echo 'sandbox.sh: no command' >&2; exit 64; fi
real() { readlink -f -- "\$1" 2> /dev/null || printf '%s' "\$1"; }
# Never expose the bot folder, its state or the whole home folder (or more)
# by accident; the bot checks the same again (K10).
ok() {
  local r
  r=\$(real "\$1")
  case "\$r" in "\$HOME"|"\$HOME/"|/|"") return 1 ;; esac
  case "\$HOME/" in "\$r"/*) return 1 ;; esac
  case "\$DIR/" in "\$r"/*) return 1 ;; esac
  case "\$r" in "\$DIR"/state|"\$DIR"/state/*|"\$DIR"/data|"\$DIR"/data/*|"\$DIR"/bot.env|"\$DIR"/run.sh|"\$DIR"/bot.log*) return 1 ;; esac
}
a=(--tmpfs /)
# Top-level system folders (a symlink like /bin -> usr/bin stays one).
for p in /usr /bin /sbin /lib /lib32 /lib64 /libx32; do
  if [ -L "\$p" ]; then a+=(--symlink "\$(readlink "\$p")" "\$p")
  elif [ -d "\$p" ]; then a+=(--ro-bind "\$p" "\$p"); fi
done
# The few files of /etc a CLI needs; a symlink (resolv.conf ->
# /run/systemd/...) is bound as its real file, /run is empty inside.
for p in /etc/ssl /etc/ca-certificates /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/passwd /etc/group \\
  /etc/localtime /etc/alternatives /etc/ld.so.cache /etc/ld.so.conf /etc/ld.so.conf.d /etc/host.conf /etc/gai.conf; do
  if [ -e "\$p" ]; then a+=(--ro-bind "\$(real "\$p")" "\$p"); fi
done
a+=(--dev /dev --proc /proc --tmpfs /tmp --tmpfs /run --tmpfs "\$HOME")
ro() { if [ -e "\$1" ] && ok "\$1"; then a+=(--ro-bind "\$1" "\$1"); fi; }
rw() { if [ -e "\$1" ] && ok "\$1"; then a+=(--bind "\$1" "\$1"); fi; }
# An executable and the folder it really lives in (npm: the node_modules
# tree, Claude Code: its versions folder); a symlink is recreated as such.
exe() {
  local r
  r=\$(real "\$1")
  case "\$r" in
    */node_modules/*) ro "\${r%%/node_modules/*}/node_modules" ;;
    /usr/*|/bin/*|/sbin/*|/lib*) ;; # visible already
    *) ro "\$(dirname "\$r")" ;;
  esac
  if [ -L "\$1" ]; then a+=(--symlink "\$(readlink "\$1")" "\$1"); fi
}
seen='' ipath='' n=0 i=0
while [ "\$i" -lt "\${#CLIS[@]}" ]; do
  exe "\${CLIS[\$i]}"
  INTERP=\${INTERPS[\$i]}
  if [ -n "\$INTERP" ]; then
    # The path found on the PATH survives an upgrade, the real one a
    # removed symlink.
    if [ -e "\$INTERP" ]; then r=\$(real "\$INTERP"); else r=\${INTERP_REALS[\$i]}; fi
    case "\$r" in
      /usr/*|/bin/*|/sbin/*|/lib*) ;; # visible already
      "\$HOME"/*)
        if [ "\${INTERP_ENVS[\$i]}" = 1 ]; then
          # In the home folder (nvm, a tarball under ~/.hermes): bind only
          # its folder, at a neutral path first on PATH, so the folders
          # around it (and their names) stay hidden. One per distinct folder.
          d=\$(dirname "\$r")
          case "\$seen" in
            *"<\$d>"*) ;;
            *)
              seen="\$seen<\$d>"
              n=\$((n + 1))
              t="\$HOME/.jay-interp/bin"
              if [ "\$n" != 1 ]; then t="\$t\$n"; fi
              a+=(--ro-bind "\$d" "\$t")
              ipath="\${ipath:+\$ipath:}\$t" ;;
          esac
        else
          exe "\$INTERP" # an absolute #! path must stay where it is
        fi ;;
      *) exe "\$INTERP" ;;
    esac
  fi
  i=\$((i + 1))
done
# The command itself (an action's own script, a CLI given by path).
c=\$(command -v -- "\$1" 2> /dev/null || true)
case "\$c" in /*) exe "\$c" ;; esac
# The work folder and the CLI login folders: the only writable places.
if [ -n "\$work" ]; then mkdir -p -- "\$work"; rw "\$work"; fi
for d in \${rw[@]+"\${rw[@]}"}; do mkdir -p -- "\$d"; rw "\$d"; done
for d in \${ro[@]+"\${ro[@]}"}; do ro "\$d"; done
if [ "\$action" = 1 ]; then
  # An action may talk to the user's service manager and read its journal.
  u=/run/user/\$(id -u)
  if [ -d "\$u" ]; then a+=(--bind "\$u" "\$u"); fi
  for p in /etc/machine-id /var/log/journal /run/log/journal; do
    if [ -e "\$p" ]; then a+=(--ro-bind "\$p" "\$p"); fi
  done
fi
# Belt and braces with the bot's own allowlist (K1): only these names.
a+=(--clearenv)
for v in \$(compgen -e); do
  case "\$v" in
    PATH|HOME|USER|LOGNAME|LANG|LC_*|TZ|TERM|CLAUDE_CONFIG_DIR|CODEX_HOME|JAY_*) a+=(--setenv "\$v" "\${!v}") ;;
    XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS) if [ "\$action" = 1 ]; then a+=(--setenv "\$v" "\${!v}"); fi ;;
  esac
done
a+=(--setenv TMPDIR /tmp)
if [ -n "\$ipath" ]; then a+=(--setenv PATH "\$ipath:\${PATH:-/usr/bin:/bin}"); fi
if [ -n "\$work" ]; then a+=(--chdir "\$work"); fi
cmd=(bwrap "\${a[@]}" --unshare-user --unshare-pid --unshare-ipc --die-with-parent --new-session -- "\$@")
if [ "\$print" = 1 ]; then printf '%s\0' "\${cmd[@]}"; exit 0; fi
exec "\${cmd[@]}"
EOF
  chmod 700 "$1"
}

# Joins words as "a", "a and b", "a, b and c".
and_join() {
  local out='' i=0
  for w in "$@"; do
    i=$((i + 1))
    if [ "$i" = 1 ]; then out=$w
    elif [ "$i" = "$#" ]; then out="$out and $w"
    else out="$out, $w"; fi
  done
  printf '%s' "$out"
}

# --- CLI providers: the owner's own, signed-in CLIs --------------------------------
# One entry per CLI of the chain (primary and fallbacks, spec F12), the same
# detection for each: cl_names (claude|codex), cl_vars (CLAUDE_BIN|CODEX_BIN),
# cl_paths, cl_interp (interpreter name), cl_ibin, cl_ienv, cl_ireal (see
# find_interpreter). Their dirs form one service PATH.
cl_names=() cl_vars=() cl_paths=() cl_interp=() cl_ibin=() cl_ienv=() cl_ireal=() svc_dirs=()
service_path='' interp='' interp_bin='' interp_env=0
for p in "${chain[@]}"; do
  case "$p" in
    claude-cli) cli_var=CLAUDE_BIN; cli=claude ;;
    codex-cli) cli_var=CODEX_BIN; cli=codex ;;
    *) continue ;;
  esac
  role=''
  [ "$p" = "$provider" ] || role=" (needed by --fallback $p)"
  if [ -n "${!cli_var:-}" ]; then
    cli_path=${!cli_var} # an explicit choice, e.g. a second install
    if [ ! -f "$cli_path" ] || [ ! -x "$cli_path" ]; then die "$cli_var=$cli_path is not an executable file$role"; fi
  elif [ -n "$os_override" ]; then
    cli_path="/usr/local/bin/$cli" # dry-run matrix on a machine without it
  else
    cli_path=$(command -v "$cli" || true)
  fi
  if [ -z "$cli_path" ]; then
    if [ "$cli" = claude ]; then
      die "Claude Code (claude) is not installed$role. Install it (https://code.claude.com/docs/en/setup), run 'claude' once and sign in with your Claude account, then run this command again."
    else
      die "Codex CLI (codex) is not installed$role. Install it (https://developers.openai.com/codex/cli), run 'codex login', then run this command again."
    fi
  fi
  # A service has a minimal PATH, so the bot gets the absolute path.
  case "$cli_path" in /*) ;; *) cli_path="$(cd "$(dirname "$cli_path")" && pwd)/$(basename "$cli_path")" ;; esac
  # ...and the interpreter of a script CLI: npm installs claude/codex as
  # `#!/usr/bin/env node` scripts, and node often lives in a non-standard
  # dir (nvm, a tarball), so the service would fail with exit 127.
  find_interpreter "$cli_path"
  cl_names+=("$cli")
  cl_vars+=("$cli_var")
  cl_paths+=("$cli_path")
  cl_interp+=("$interp")
  cl_ibin+=("$interp_bin")
  cl_ienv+=("$interp_env")
  if [ -n "$interp_bin" ]; then cl_ireal+=("$(resolve_path "$interp_bin")"); else cl_ireal+=(''); fi
  svc_dirs+=(${interp_dirs[@]+"${interp_dirs[@]}"} "$(dirname "$cli_path")")
done
ncli=${#cl_names[@]}
clis_text=$(and_join ${cl_names[@]+"${cl_names[@]}"})
# Distinct interpreter names, e.g. "node".
interps_text=''
for ((i = 0; i < ncli; i++)); do
  [ -n "${cl_interp[$i]}" ] || continue
  case " $interps_text " in *" ${cl_interp[$i]} "*) ;; *) interps_text="${interps_text:+$interps_text }${cl_interp[$i]}" ;; esac
done
# shellcheck disable=SC2086 # split the distinct names on purpose
interps_text=$(and_join $interps_text)
if [ "$sandbox_only" = 1 ]; then
  mkdir -p "$bot_dir"
  if [ "$os" = macos ]; then
    write_macos_profile "$bot_dir/model.sb"
  else
    write_sandbox "$bot_dir/sandbox.sh"
  fi
  exit 0
fi
if [ "$ncli" -gt 0 ]; then
  service_path=$(path_join "${svc_dirs[@]}" /usr/local/bin /usr/bin /bin)
  # The check runs every CLI the way the bot will: with the service PATH,
  # an empty environment and, on Linux, inside the same bubblewrap sandbox
  # (a CLI or interpreter the sandbox does not bind fails here, not later).
  where=''
  [ "$sandbox" = 1 ] && where=' in the bubblewrap sandbox'
  if [ "$dry" = 1 ] && [ "$check_only" = 0 ]; then
    needs='needs'
    [ "$ncli" = 1 ] || needs='need'
    note "service PATH=$service_path${interps_text:+ (includes the dir of $interps_text, which $clis_text $needs)}"
    for ((i = 0; i < ncli; i++)); do
      check_cmd=(env -i "HOME=$HOME" "PATH=$service_path")
      [ "$sandbox" = 1 ] && check_cmd+=("$bot_dir/sandbox.sh" --work "$bot_dir/work/cli" --)
      check_cmd+=("${cl_paths[$i]}" --version)
      note "would check that ${cl_names[$i]} starts the way the service starts it$where:$(printf ' %q' "${check_cmd[@]}")"
    done
  else
    # Before anything is written or started: a bot that cannot start its
    # CLI would only answer every message with an error.
    check_dir=''
    if [ "$sandbox" = 1 ]; then
      check_dir=$(mktemp -d "${TMPDIR:-/tmp}/jay-bot-check.XXXXXX")
      write_sandbox "$check_dir/sandbox.sh"
    fi
    for ((i = 0; i < ncli; i++)); do
      cli=${cl_names[$i]} interp=${cl_interp[$i]}
      check_cmd=(env -i "HOME=$HOME" "PATH=$service_path")
      [ -z "$check_dir" ] || check_cmd+=("$check_dir/sandbox.sh" --work "$check_dir/work" --)
      check_cmd+=("${cl_paths[$i]}" --version)
      check_rc=0
      check_out=$("${check_cmd[@]}" 2>&1) || check_rc=$?
      if [ "$check_rc" != 0 ]; then
        [ -z "$check_dir" ] || rm -rf "$check_dir"
        check_out=$(printf '%s\n' "$check_out" | head -n 3 | tr '\n' ' ')
        if [ -n "$interp" ] && { [ "$check_rc" = 127 ] || [ "$check_rc" = 126 ] || grep -qiE 'no such file|not found' <<<"$check_out"; }; then
          die "$interp (or something it needs) is not found in the bot service PATH ($service_path): '$cli --version' failed with exit $check_rc: $check_out. Install $interp in a standard place (/usr/local/bin or /usr/bin), or make sure '$interp' and what it needs work from that PATH, then run this command again."
        fi
        die "$cli at ${cl_paths[$i]} does not start with the bot service PATH ($service_path)$where: '$cli --version' failed with exit $check_rc: $check_out"
      fi
      say "Checked: $cli starts with the bot service PATH ($service_path)$where."
    done
    [ -z "$check_dir" ] || rm -rf "$check_dir"
  fi
  for ((i = 0; i < ncli; i++)); do
    say "Using your own ${cl_names[$i]} at ${cl_paths[$i]} (personal use only; Jay never sees your login)."
  done
  if [ "$check_only" = 1 ]; then exit 0; fi
fi

# --- isolation mode (spec 2026-12-09-spaces/arch-key-isolation 2.0) -----------
# A bot with a local model process (a CLI provider or actions) runs in the
# protected mode: the bridge probes the sandbox at every start and refuses
# to start when the model could reach its keys. A NEW bot on a machine
# without that sandbox is therefore refused here, before anything is
# written. An EXISTING bot (its store was created by an older version)
# keeps running, visibly unisolated, so an update never stops it.
model_proc=0
{ [ "$ncli" -gt 0 ] || [ -n "$actions" ]; } && model_proc=1
old_store=0
{ [ -f "$bot_dir/state/bot.store" ] || [ -f "$bot_dir/data/bot.store" ]; } && old_store=1
# Whether a VERIFIED mechanism isolates the model here (spec 5: a generated
# but unverified macOS profile does not count).
isolated=$sandbox
if [ "$os" = macos ] && { [ "$macsb" = 1 ] || [ -n "$model_user" ]; } && [ "$MACOS_ISOLATION_VERIFIED" = 1 ]; then
  isolated=1
fi
if [ "$model_proc" = 1 ] && [ "$docker" = 0 ] && [ "$isolated" = 0 ] && [ "$provider" != hermes ]; then
  what=$clis_text
  [ -z "$actions" ] || what=$(and_join ${cl_names[@]+"${cl_names[@]}"} actions)
  if [ "$old_store" = 0 ]; then
    if [ "$os" = linux ]; then
      die "$what need the protected sandbox (bubblewrap), which does not work here. Install it (e.g. 'sudo apt install bubblewrap') and run this command again, or use an API provider (--provider anthropic or openai) without --actions."
    fi
    die "$what cannot be isolated from the bot's keys on macOS yet (the sandbox-exec profile and the separate model user have not passed the isolation probe on a real Mac), so a new bot with them is refused. Use an API provider (--provider anthropic or openai) without --actions, or run the bot on Linux (see infra/bots/README.md, 'Key isolation')."
  fi
  say "WARNING: this existing bot keeps running UNISOLATED: its $what can read the bot's keys. Agent tools and model-driven secrets stay off, and Codex does not run."
  if [ "$os" = linux ]; then
    say "  Install bubblewrap (e.g. 'sudo apt install bubblewrap') and run this command again to protect it."
  elif [ "$macsb" = 1 ]; then
    say "  $bot_dir/model.sb (sandbox-exec profile) is written, but not verified on a real Mac yet. Check it on this Mac: $bot_dir/app/bin/llm_bridge --probe (with the settings of $env_file)."
  elif [ -n "$model_user" ]; then
    say "  The separate model user $model_user is set up, but not verified on a real Mac yet. Check it on this Mac: $bot_dir/app/bin/llm_bridge --probe (with the settings of $env_file)."
  fi
fi

# Hermes (spec arch-key-isolation 2.0, 2.2): what protects this bot's keys.
if [ "$provider" = hermes ] && [ "$docker" = 0 ] && [ "$remove" = 0 ]; then
  if [ -n "$bridge_user" ]; then
    if [ "$os" = macos ] && [ "$HERMES_MACOS_BRIDGE_USER_VERIFIED" = 0 ] \
      && [ "$hermes_same_user_store" = 0 ] && ! file_exists "$bot_dir/state/bot.store"; then
      die "a new bot next to a Hermes on this Mac cannot be separated from it verifiably yet (the separate bot user has not passed the check on a real Mac). Use a Hermes on another machine (--hermes-url), the container recipe infra/bots/hermes-isolated.compose.yml, or Linux."
    fi
    say "Isolation: the bot runs as its own OS user $bridge_user in $bot_dir; Hermes (your user) cannot read its keys. Files are shared with Hermes through $exchange_dir."
    if [ "$bridge_user_default" = 1 ]; then
      say "  ($bridge_user is the default for a Hermes on this machine; choose another name with --bridge-user NAME.)"
    fi
  elif [ "$hermes_local" = 1 ]; then
    say "WARNING: this existing bot keeps running UNISOLATED: Hermes runs as your user and can read the bot's keys. Form secrets and agent tools stay off. Rerun this command with --bridge-user NAME (e.g. jaybot) to move it to its own OS user, same identity."
  else
    say "Isolation: Hermes runs on another machine ($hermes_url); nothing local can read the bot's keys through it (not_applicable)."
  fi
fi

# Spec F8: owners only by default when ANY provider of the chain is a CLI.
effective_replies=$group_replies
if [ -z "$effective_replies" ] && [ "$provider" != hermes ]; then
  effective_replies=members
  [ "$ncli" -gt 0 ] && effective_replies=owners
fi
if [ "$isolated" = 1 ] && [ "$sandbox" = 0 ] && [ "$model_proc" = 1 ]; then
  verb=run
  if [ -n "$actions" ]; then what=$(and_join ${cl_names[@]+"${cl_names[@]}"} actions)
  else what=$clis_text; [ "$ncli" = 1 ] && verb=runs; fi
  if [ -n "$model_user" ]; then how="as the separate user $model_user"; else how="in a sandbox-exec profile ($bot_dir/model.sb)"; fi
  say "Isolation: $what $verb $how that cannot read $bot_dir/state; the bot runs outside it and alone holds its keys."
elif [ "$sandbox" = 1 ] && [ "$model_proc" = 1 ]; then
  verb=run
  if [ -n "$actions" ]; then what=$(and_join ${cl_names[@]+"${cl_names[@]}"} actions)
  else what=$clis_text; [ "$ncli" = 1 ] && verb=runs; fi
  say "Isolation: $what $verb in a bubblewrap sandbox that sees only $bot_dir/work and $([ "$ncli" -gt 0 ] && printf 'their own login folder' || printf 'the system'); the bot runs outside it and alone holds its keys ($bot_dir/state)."
elif [ "$sandbox" = 1 ] && [ "$provider" != hermes ]; then
  say "Isolation: none needed for $chain_text (no local model process)."
fi
# Delegation (arch-delegation.md 2.1): which owner key the bot will pin.
if [ -n "$owner_key" ]; then
  say "Root owner: ${owners[0]} with key $owner_key (verified pin; the bot refuses to start if the server returns another key)."
else
  say "Root owner: ${owners[0]} (key pinned unverified at the first start; compare with Jay and confirm with: llm_bridge --owner-confirm <fingerprint>, or rerun with --owner-key)."
fi
# Spec 2026-11-27-bot-public-dm: say plainly what a public bot costs.
if [ "$public_dm" = on ]; then
  say "Public 1:1: on (anyone can write to the bot; per stranger 20/h, all strangers 200/day, other bots 5/h; strangers never run actions or generate images; groups unchanged)."
  say "WARNING: every stranger's message is answered from YOUR key or plan. Change the limits in $env_file (LLM_PUBLIC_RATE, LLM_PUBLIC_DAILY, LLM_PUBLIC_BOT_RATE; kept on a rerun)."
  if [ "$ncli" -gt 0 ]; then
    say "WARNING: $clis_text $([ "$ncli" = 1 ] && printf is || printf are) your personal subscription; the vendors' terms cover your own use, not strangers. Use an API key (--provider anthropic or openai) for a public bot."
  fi
fi

# --- settings file ------------------------------------------------------------------
# K2 (spec 2026-12-09-spaces/arch-key-isolation): a native bot reads its
# secrets from files in state/ (bot.key, provider.key, <provider>.key), so
# bot.env holds no secret. A Docker --env-file keeps them inline.
secret_files=0
[ "$mode" != docker ] && secret_files=1
state_dir="$bot_dir/state"
# The file name (in state/) of API key number $1 of the chain.
key_file_of() {
  if [ "${key_provs[$1]}" = "$provider" ]; then printf provider.key; else printf '%s.key' "${key_provs[$1]}"; fi
}
# An operator's own ISOLATION choice survives a rerun; the script never
# writes ISOLATION=unisolated by itself (spec 2.0).
isolation_setting=$(old_value ISOLATION)
sandbox_ro=''
[ -n "$rescue" ] && [ -n "$log_file_arg" ] && sandbox_ro=$log_file_arg
write_secret_files() { # [dir]: state/ (default) or a staging folder
  local k f dir=${1:-$state_dir}
  mkdir -p "$dir"
  chmod 700 "$dir"
  printf '%s\n' "$store_key" > "$dir/bot.key.tmp"
  chmod 600 "$dir/bot.key.tmp"
  mv -f "$dir/bot.key.tmp" "$dir/bot.key"
  for ((k = 0; k < ${#key_vars[@]}; k++)); do
    [ -n "${key_vals[$k]}" ] || continue
    f="$dir/$(key_file_of "$k")"
    printf '%s\n' "${key_vals[$k]}" > "$f.tmp"
    chmod 600 "$f.tmp"
    mv -f "$f.tmp" "$f"
  done
}
write_settings() {
  local tmp="$env_file.tmp" store_path=$1 quote=$2
  emit() { # KEY VALUE
    [ -n "$2" ] || return 0
    if [ "$quote" = 1 ]; then printf '%s=%s\n' "$1" "$(shq "$2")"; else printf '%s=%s\n' "$1" "$2"; fi
  }
  {
    if [ "$secret_files" = 1 ]; then
      printf '# Jay bot settings, written by jay-new-bot.sh. No secrets: the keys are in state/ (600).\n'
    elif [ "$quote" = 1 ]; then
      printf '# Jay bot settings, written by jay-new-bot.sh. Contains secrets: keep it private (600).\n'
    fi
    emit CALLTYPE_API_URL "$api"
    emit BOT_STORE_PATH "$store_path"
    if [ "$secret_files" = 1 ]; then emit BOT_STORE_KEY_FILE "$state_dir/bot.key"; else emit BOT_STORE_KEY "$store_key"; fi
    emit ALLOWED_HANDLES "$owner"
    # Delegation (arch-delegation.md 2.1): the pinned root owner key.
    if [ -n "$owner_key" ]; then emit BOT_OWNER_KEY "$owner_key"; fi
    emit BOT_DISPLAY_NAME "$name"
    if [ "$provider" = hermes ]; then
      emit HERMES_URL "$hermes_url"
      if [ "$secret_files" = 1 ]; then emit HERMES_API_KEY_FILE "$state_dir/provider.key"
      else emit HERMES_API_KEY "${key_vals[0]:-}"; fi
      if [ "$mode" != docker ]; then
        emit JAY_BOT_DIR "$bot_dir"
        emit ISOLATION "$isolation_setting"
      fi
      if [ -n "$bridge_user" ]; then
        # Hermes cannot open the bot's folder: received files and files to
        # send go through the shared exchange folder instead.
        emit MEDIA_DIR "$exchange_dir/media"
        emit MEDIA_SEND_ROOTS "$exchange_dir"
      fi
    else
      emit LLM_PROVIDER "$provider"
      emit LLM_FALLBACK "$fallback"
      emit LLM_MODEL "$model"
      emit LLM_SYSTEM_PROMPT "$prompt"
      for ((k = 0; k < ${#key_vars[@]}; k++)); do
        [ -n "${key_vals[$k]}" ] || continue
        if [ "$secret_files" = 0 ]; then emit "${key_vars[$k]}" "${key_vals[$k]}"
        elif [ "${key_provs[$k]}" = "$provider" ]; then emit LLM_API_KEY_FILE "$state_dir/$(key_file_of "$k")"
        else emit "${key_vars[$k]}_FILE" "$state_dir/$(key_file_of "$k")"; fi
      done
      emit OPENAI_BASE_URL "$base_url"
      emit GROUP_REPLIES "$group_replies"
      for ((k = 0; k < ncli; k++)); do emit "${cl_vars[$k]}" "${cl_paths[$k]}"; done
      emit LLM_ACTIONS "$actions"
      if [ "$public_dm" = on ]; then
        emit PUBLIC_DM on
        emit LLM_PUBLIC_RATE "$public_rate"
        emit LLM_PUBLIC_DAILY "$public_daily"
        emit LLM_PUBLIC_BOT_RATE "$public_bot_rate"
      fi
      if [ "$mode" != docker ]; then
        # K3 layout and the isolation of 3.1 (read by the bridge).
        emit JAY_BOT_DIR "$bot_dir"
        emit ISOLATION "$isolation_setting"
        if [ "$sandbox" = 1 ]; then
          emit ISOLATION_BACKEND bwrap
          emit SANDBOX_SCRIPT "$bot_dir/sandbox.sh"
          emit SANDBOX_RO_PATHS "$sandbox_ro"
        elif [ -n "$model_user" ] && [ "$model_proc" = 1 ]; then
          emit ISOLATION_BACKEND sudo
          emit MODEL_USER "$model_user"
        elif [ "$macsb" = 1 ] && [ "$model_proc" = 1 ]; then
          emit ISOLATION_BACKEND sandbox-exec
          emit SANDBOX_PROFILE "$bot_dir/model.sb"
          emit SANDBOX_RO_PATHS "$sandbox_ro"
        fi
      fi
    fi
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$env_file"
}

# K9: each CLI gets its own login folder <bot>/login/<cli>, never the
# user's ~/.claude or ~/.codex (they hold the operator's other projects).
# A first setup copies only the credential file of the user's own login
# (Claude Code: .credentials.json, Codex: auth.json); without one the
# owner signs in once with the command printed below.
setup_logins() {
  local i cli dir src var
  for ((i = 0; i < ncli; i++)); do
    cli=${cl_names[$i]}
    dir="$bot_dir/login/$cli"
    if [ "$cli" = claude ]; then src="$HOME/.claude/.credentials.json" var=CLAUDE_CONFIG_DIR
    else src="${CODEX_HOME:-$HOME/.codex}/auth.json" var=CODEX_HOME; fi
    if [ "$dry" = 1 ]; then
      note "would create $dir (700) as $var of $cli, with a copy of $src if it exists"
      continue
    fi
    mkdir -p "$dir"
    chmod 700 "$dir"
    if [ -z "$(ls -A "$dir" 2> /dev/null)" ] && [ -f "$src" ]; then
      cp "$src" "$dir/$(basename "$src")"
      chmod 600 "$dir/$(basename "$src")"
      say "Copied your $cli login into $dir (the bot's own login folder; your other $cli settings stay private)."
    fi
    if [ "$cli" = claude ]; then
      env "CLAUDE_CONFIG_DIR=$dir" "${cl_paths[$i]}" auth status > /dev/null 2>&1 \
        || say "Warning: the bot's Claude Code is not signed in. Run once: CLAUDE_CONFIG_DIR=$(shq "$dir") ${cl_paths[$i]}  (then /login)"
    else
      env "CODEX_HOME=$dir" "${cl_paths[$i]}" login status > /dev/null 2>&1 \
        || say "Warning: the bot's Codex is not signed in. Run once: CODEX_HOME=$(shq "$dir") ${cl_paths[$i]} login"
    fi
  done
}

say "Setting up bot '$name' for $owner ($chain_text, $mode) in $bot_dir"
# A bot with its own OS user gets its folder from sudo below.
if [ -z "$bridge_user" ]; then
  run mkdir -p "$bot_dir"
  run chmod 700 "$bot_dir"
fi

# --- docker ---------------------------------------------------------------------------
wait_ready() { # $1 = function printing the log since the start
  local out=''
  for _ in $(seq 1 90); do
    out=$("$1" 2>&1 || true)
    if printf '%s\n' "$out" | grep -q 'Connected\.'; then
      printf '%s\n' "$out"
      return 0
    fi
    # Every normal log line starts with a timestamp; anything else is an
    # error the bridge printed before exiting.
    if printf '%s\n' "$out" | grep -q '^[^0-9]'; then
      printf '%s\n' "$out" | tail -n 15 >&2
      return 1
    fi
    sleep 1
  done
  printf '%s\n' "$out" | tail -n 15 >&2
  return 1
}

report() { # $1 = log text
  local handle invite
  handle=$(printf '%s\n' "$1" | grep -o 'CT-[A-Z0-9]\{4\}-[A-Z0-9]\{4\}' | head -n 1 || true)
  invite=$(printf '%s\n' "$1" | grep -o 'ct://[^ ]*' | head -n 1 || true)
  say ""
  say "Bot '$name' is running."
  [ -n "$handle" ] && say "  Handle: $handle"
  [ -n "$invite" ] && say "  Invite: $invite"
  if [ "$provider" = hermes ]; then
    say "Open Jay and add the bot by its handle (or paste the invite)."
  else
    say "Check Jay: the bot just wrote to you (first start only). Reply to it to start chatting."
  fi
  say "Update: run the same command again. Remove: add --remove."
}

if [ "$mode" = docker ]; then
  command -v docker > /dev/null 2>&1 || [ "$dry" = 1 ] || die "docker is not installed"
  image=$IMAGE_LLM
  [ "$provider" = hermes ] && image=$IMAGE_HERMES
  if [ "$dry" = 1 ]; then
    note "would write $env_file (600) for --env-file: settings and secrets, values hidden"
  else
    # Docker's --env-file takes raw KEY=value lines (no quoting); the store
    # path is the image's /data/bot.store on the named volume.
    write_settings /data/bot.store 0
  fi
  run docker pull "$image"
  run docker rm -f "$service" > /dev/null 2>&1 || true
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  run docker run -d --name "$service" --restart unless-stopped \
    --env-file "$env_file" -v "$service:/data" "$image"
  if [ "$dry" = 1 ]; then
    note "would wait for 'Connected.' in docker logs $service and print the handle"
    exit 0
  fi
  # shellcheck disable=SC2317,SC2329 # called through wait_ready
  docker_log() { docker logs --since "$since" "$service" 2>&1; }
  out=$(wait_ready docker_log) || die "the bot did not start; see 'docker logs $service'"
  report "$out"
  exit 0
fi

# --- native bundle -------------------------------------------------------------------
asset="jay-${bridge//_/-}-$os-$arch.zip"
url="$BUNDLE_BASE/$asset"

download() { # url file
  if command -v curl > /dev/null 2>&1; then curl -fsSL --retry 3 -o "$2" "$1"
  elif command -v wget > /dev/null 2>&1; then wget -q -O "$2" "$1"
  else die "curl or wget is needed"; fi
}
sha256() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
unpack() { # zip dir
  if command -v unzip > /dev/null 2>&1; then unzip -q -o "$1" -d "$2"
  elif command -v bsdtar > /dev/null 2>&1; then bsdtar -xf "$1" -C "$2"
  elif command -v python3 > /dev/null 2>&1; then python3 -m zipfile -e "$1" "$2"
  else die "unzip (or bsdtar or python3) is needed"; fi
}

# --- Hermes bot as its own OS user (spec arch-key-isolation 2.2) ------------
# Everything is prepared in a private temp folder and installed with sudo
# (one password prompt): the bot's folder is 700 and owned by $bridge_user,
# so neither this user nor Hermes can open it afterwards. A same-user bot
# that moves here keeps its identity: its state/ is copied, compared and
# then deleted from the home folder (a copy left there would defeat this).
if [ -n "$bridge_user" ]; then
  me=$(id -un)
  say "Installing '$name' as the OS user $bridge_user (asks for your password once)."
  if [ "$os" = macos ]; then
    if [ "$dry" = 1 ] || ! id "$bridge_user" > /dev/null 2>&1; then
      run sudo /usr/sbin/sysadminctl -addUser "$bridge_user" -roleAccount -shell /usr/bin/false -home /var/empty
    fi
  elif [ "$dry" = 1 ] || ! id "$bridge_user" > /dev/null 2>&1; then
    run sudo useradd --system --user-group --home-dir "$bot_dir" --no-create-home --shell /usr/sbin/nologin "$bridge_user"
  fi
  run sudo mkdir -p "$bot_dir/state" "$bot_dir/work" "$exchange_dir/media"
  run sudo chown -R "$bridge_user" "$bot_dir" "$exchange_dir"
  run sudo chmod 700 "$bot_dir" "$bot_dir/state" "$bot_dir/work" "$exchange_dir"
  # Hermes (this user) reads received files and drops files to send here.
  if [ "$os" = macos ]; then
    run sudo chmod -R +a "user:$me allow list,add_file,search,add_subdirectory,delete_child,read,write,append,readattr,writeattr,readextattr,readsecurity,file_inherit,directory_inherit" "$exchange_dir"
  else
    run sudo setfacl -R -m "u:$me:rwX,d:u:$me:rwX,d:u:$bridge_user:rwX" "$exchange_dir"
  fi

  # Migration of a same-user bot (old layout state/ or data/).
  old_state=''
  if [ -f "$user_bot_dir/state/bot.store" ]; then old_state="$user_bot_dir/state"
  elif [ -f "$user_bot_dir/data/bot.store" ]; then old_state="$user_bot_dir/data"; fi
  if [ -n "$old_state" ]; then
    if [ "$os" = macos ]; then
      if [ -f "$plist" ] || [ "$dry" = 1 ]; then
        run launchctl bootout "gui/$(id -u)" "$plist" 2> /dev/null || true
        run rm -f "$plist"
      fi
    elif [ -f "$unit" ] || [ "$dry" = 1 ]; then
      run systemctl --user disable --now "$service.service" || true
      run rm -f "$unit"
      run systemctl --user daemon-reload
    fi
    run sudo cp -Rp "$old_state/." "$bot_dir/state/"
    run sudo chown -R "$bridge_user" "$bot_dir/state"
    if [ "$dry" = 0 ] && ! sudo cmp -s "$old_state/bot.store" "$bot_dir/state/bot.store"; then
      die "copying the bot's identity to $bot_dir/state failed; the old bot is untouched in $old_state"
    fi
    run rm -rf "$old_state" "$user_bot_dir/bot.env" "$user_bot_dir/run.sh" "$user_bot_dir/app" "$user_bot_dir/work" "$user_bot_dir/bot.log" "$user_bot_dir/bot.log.1"
    say "Moved the bot's identity from $old_state to $bot_dir/state (same handle); your home folder no longer holds its keys."
  fi

  if [ "$dry" = 1 ]; then
    note "would download $url and check it against $BUNDLE_BASE/SHA256SUMS"
    stop_service
    note "would install it to $bot_dir/app (owner $bridge_user)"
    note "would write $env_file (600, owner $bridge_user): settings only, no secrets"
    note "would write $state_dir/bot.key and $state_dir/provider.key (600, owner $bridge_user, values hidden)"
    note "would write $bot_dir/run.sh (loads the settings, starts app/bin/$bridge, logs to $log_file)"
  else
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/jay-bot.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    say "Downloading $asset ..."
    download "$url" "$tmp/$asset" || die "download failed: $url"
    download "$BUNDLE_BASE/SHA256SUMS" "$tmp/SHA256SUMS" || die "download failed: $BUNDLE_BASE/SHA256SUMS"
    want=$(grep " \*\{0,1\}$asset\$" "$tmp/SHA256SUMS" | cut -d' ' -f1 || true)
    [ -n "$want" ] || die "$asset is not listed in SHA256SUMS"
    [ "$(sha256 "$tmp/$asset")" = "$want" ] || die "checksum mismatch for $asset (download damaged?); nothing was changed"
    mkdir -p "$tmp/app" "$tmp/stage"
    unpack "$tmp/$asset" "$tmp/app"
    chmod +x "$tmp/app/bin/"*
    if [ "$os" = macos ]; then xattr -dr com.apple.quarantine "$tmp/app" 2> /dev/null || true; fi
    stop_service
    sudo rm -rf "$bot_dir/app"
    sudo cp -R "$tmp/app" "$bot_dir/app"
    sudo chown -R "$bridge_user" "$bot_dir/app"
    # Settings and keys: written to the private staging folder, then
    # installed for the bot user (the values never touch a shared place).
    final_env=$env_file
    env_file="$tmp/stage/bot.env"
    write_settings "$state_dir/bot.store" 1
    env_file=$final_env
    write_secret_files "$tmp/stage/state"
    {
      printf '#!/bin/sh\n'
      printf "# Generated by jay-new-bot.sh: starts the bot '%s' as the OS user\n" "$slug"
      printf '# %s (spec 2026-12-09-spaces/arch-key-isolation 2.2).\n' "$bridge_user"
      printf 'DIR=%s\n' "$(shq "$bot_dir")"
      # shellcheck disable=SC2016 # expanded by run.sh
      printf '%s\n' 'set -a' '. "$DIR/bot.env"' 'set +a' \
        'if [ -f "$DIR/bot.log" ] && [ "$(wc -c < "$DIR/bot.log")" -gt 5000000 ]; then' \
        '  mv -f "$DIR/bot.log" "$DIR/bot.log.1"' 'fi' \
        "exec \"\$DIR/app/bin/$bridge\" >> \"\$DIR/bot.log\" 2>&1"
    } > "$tmp/stage/run.sh"
    sudo install -m 600 -o "$bridge_user" "$tmp/stage/bot.env" "$env_file"
    sudo install -m 700 -o "$bridge_user" "$tmp/stage/run.sh" "$bot_dir/run.sh"
    for f in "$tmp/stage/state/"*; do
      sudo install -m 600 -o "$bridge_user" "$f" "$state_dir/$(basename "$f")"
    done
    rm -rf "$tmp/stage"
  fi

  start_offset=0
  if [ "$dry" = 0 ] && sudo test -f "$log_file"; then start_offset=$(sudo wc -c "$log_file" | awk '{print $1}'); fi
  if [ "$os" = macos ]; then
    if [ "$dry" = 1 ]; then
      note "would write $daemon_plist (UserName $bridge_user, Umask 077, RunAtLoad, KeepAlive on failure)"
    else
      {
        printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
          '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
          '<plist version="1.0">' '<dict>'
        printf '  <key>Label</key><string>cz.zcloud.%s</string>\n' "$service"
        printf '  <key>UserName</key><string>%s</string>\n' "$bridge_user"
        printf '  <key>Umask</key><integer>63</integer>\n'
        printf '  <key>ProgramArguments</key>\n  <array><string>/bin/sh</string><string>%s</string></array>\n' "$(xml_escape "$bot_dir/run.sh")"
        printf '%s\n' '  <key>RunAtLoad</key><true/>' \
          '  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>' \
          '  <key>ThrottleInterval</key><integer>10</integer>' '</dict>' '</plist>'
      } > "$tmp/daemon.plist"
      sudo install -m 644 -o root -g wheel "$tmp/daemon.plist" "$daemon_plist"
    fi
    run sudo launchctl bootstrap system "$daemon_plist"
  else
    if [ "$dry" = 1 ]; then
      note "would write $sys_unit (User=$bridge_user, UMask=0077, ProtectHome=yes, Restart=on-failure, no restart on exit 78, NoNewPrivileges=yes)"
    else
      {
        printf '[Unit]\nDescription=Jay bot %s (as %s)\n' "$slug" "$bridge_user"
        printf 'After=network-online.target\nWants=network-online.target\n\n[Service]\n'
        printf 'User=%s\nExecStart=/bin/sh "%s"\n' "$bridge_user" "$bot_dir/run.sh"
        printf 'Restart=on-failure\nRestartSec=10\n'
        printf '# 78 = configuration error (also: Hermes could read the keys).\n'
        printf 'RestartPreventExitStatus=78\nUMask=0077\nNoNewPrivileges=yes\n'
        printf '# Nothing from home folders: Hermes files come through %s.\n' "$exchange_dir"
        printf 'ProtectHome=yes\nProtectSystem=full\n\n[Install]\nWantedBy=multi-user.target\n'
      } > "$tmp/unit"
      sudo install -m 644 -o root -g root "$tmp/unit" "$sys_unit"
    fi
    run sudo systemctl daemon-reload
    run sudo systemctl enable "$service.service"
    run sudo systemctl restart "$service.service"
  fi
  # Not secret: tells a rerun (and --remove) where this bot lives.
  if [ "$dry" = 1 ]; then
    note "would record $bridge_user in $bridge_user_file"
    note "would wait for 'Connected.' in $log_file and print the handle and invite"
    exit 0
  fi
  mkdir -p "$user_bot_dir"
  chmod 700 "$user_bot_dir"
  printf '%s\n' "$bridge_user" > "$bridge_user_file"
  say "Starting ..."
  # shellcheck disable=SC2329 # called through wait_ready
  sys_log() { sudo tail -c "+$((start_offset + 1))" "$log_file" 2> /dev/null; }
  if ! out=$(wait_ready sys_log); then
    die "the bot did not start (log: sudo tail $log_file)"
  fi
  report "$out"
  exit 0
fi

if [ "$dry" = 1 ]; then
  note "would download $url and check it against $BUNDLE_BASE/SHA256SUMS"
  stop_service
  note "would unpack it to $bot_dir/app (replacing an older version)"
else
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/jay-bot.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  say "Downloading $asset ..."
  download "$url" "$tmp/$asset" || die "download failed: $url"
  download "$BUNDLE_BASE/SHA256SUMS" "$tmp/SHA256SUMS" || die "download failed: $BUNDLE_BASE/SHA256SUMS"
  want=$(grep " \*\{0,1\}$asset\$" "$tmp/SHA256SUMS" | cut -d' ' -f1 || true)
  [ -n "$want" ] || die "$asset is not listed in SHA256SUMS"
  [ "$(sha256 "$tmp/$asset")" = "$want" ] || die "checksum mismatch for $asset (download damaged?); nothing was changed"
  mkdir -p "$tmp/app"
  unpack "$tmp/$asset" "$tmp/app"
  chmod +x "$tmp/app/bin/"*
  # Only now, with a verified bundle, stop a running bot (an update keeps
  # the old bot running when the download fails).
  stop_service
  rm -rf "$bot_dir/app.old"
  [ -d "$bot_dir/app" ] && mv "$bot_dir/app" "$bot_dir/app.old"
  mv "$tmp/app" "$bot_dir/app"
  rm -rf "$bot_dir/app.old"
  # curl sets no quarantine flag, but a copied folder might carry one.
  if [ "$os" = macos ]; then xattr -dr com.apple.quarantine "$bot_dir/app" 2> /dev/null || true; fi
fi

# --- macOS model user (spec arch-key-isolation 3.2, second choice) ------------
# Every CLI and action runs as the role account $model_user through
# `sudo -n -u $model_user` (the bridge's ISOLATION_BACKEND=sudo). state/
# (700) and bot.env (600) stay owned by this user, so the model user cannot
# read them. The bot folder becomes 710 with a group of both users (enter,
# not list); work/ and login/<cli>/ are group-writable (2770). ACLs give the
# model user `search` on the folders above the bot folder and read on the
# CLI and interpreter folders in the home folder. One sudo prompt.
# WHY sudoers allows ALL as $model_user (like the Docker image): the
# boundary is that user's lack of access to state/, not a command list,
# and actions are arbitrary commands of the owner.
setup_model_user() {
  local me grp tmp d i
  me=$(id -un)
  grp="jaywork_$(printf '%s' "$slug" | tr '-' '_')"
  grp=${grp:0:31}
  say "Setting up the separate model user $model_user for $service (asks for your password once)."
  if [ "$dry" = 1 ] || ! id "$model_user" > /dev/null 2>&1; then
    run sudo /usr/sbin/sysadminctl -addUser "$model_user" -roleAccount -shell /usr/bin/false -home /var/empty
  fi
  if [ "$dry" = 1 ] || ! dscl . -read "/Groups/$grp" > /dev/null 2>&1; then
    run sudo /usr/sbin/dseditgroup -o create -r "Jay bot $slug work" "$grp"
  fi
  run sudo /usr/sbin/dseditgroup -o edit -a "$me" -t user "$grp"
  run sudo /usr/sbin/dseditgroup -o edit -a "$model_user" -t user "$grp"
  # Enter (not list) the folders from the home folder down to the bot
  # folder; folders outside the home folder are world-searchable already.
  d=$bot_dir
  while d=$(dirname "$d"); do
    case "$d/" in "$HOME"/*) run chmod +a "user:$model_user allow search" "$d" ;; *) break ;; esac
    [ "$d" != "$HOME" ] || break
  done
  run mkdir -p "$bot_dir/work"
  run chgrp "$grp" "$bot_dir" "$bot_dir/work"
  run chmod 710 "$bot_dir"
  run chmod 2770 "$bot_dir/work"
  for ((i = 0; i < ncli; i++)); do
    run mkdir -p "$bot_dir/login/${cl_names[$i]}"
    run chgrp -R "$grp" "$bot_dir/login" "$bot_dir/login/${cl_names[$i]}"
    run chmod 710 "$bot_dir/login"
    run chmod -R g+rwX "$bot_dir/login/${cl_names[$i]}"
    run chmod 2770 "$bot_dir/login/${cl_names[$i]}"
    for d in "$(dirname "$(resolve_path "${cl_paths[$i]}")")" "$(dirname "${cl_paths[$i]}")" \
      ${cl_ibin[$i]:+"$(dirname "${cl_ibin[$i]}")"} ${cl_ireal[$i]:+"$(dirname "${cl_ireal[$i]}")"}; do
      case "$d/" in "$HOME"/*) run chmod +a "user:$model_user allow read,execute,search,list,readattr,readextattr,readsecurity,file_inherit,directory_inherit" "$d" ;; esac
    done
  done
  if [ "$dry" = 1 ]; then
    note "would install /etc/sudoers.d/$service: $me ALL=($model_user) NOPASSWD:SETENV: ALL (checked with visudo -c first)"
    return 0
  fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/jay-sudoers.XXXXXX")
  printf '# Jay bot %s (jay-new-bot.sh): CLIs and actions run as %s.\n%s ALL=(%s) NOPASSWD:SETENV: ALL\n' \
    "$slug" "$model_user" "$me" "$model_user" > "$tmp"
  sudo /usr/sbin/visudo -cf "$tmp" > /dev/null || { rm -f "$tmp"; die "the sudoers rule for $model_user did not pass visudo -c"; }
  sudo install -m 440 -o root -g wheel "$tmp" "/etc/sudoers.d/$service"
  rm -f "$tmp"
}

# --- layout (K3) and migration of an older install ---------------------------
# state/ (keys, store, sessions, history; 700), work/ (the only folder a
# model writes), login/<cli>/, app/, bot.env (no secrets), run.sh,
# sandbox.sh, bot.log. An older install kept the store in data/ and the key
# in bot.env: both move, the identity (device id, handle) stays.
migrate_layout() {
  if [ -d "$bot_dir/data" ] && [ ! -e "$state_dir" ]; then
    if [ "$dry" = 1 ]; then
      note "would move $bot_dir/data to $state_dir (same identity)"
    else
      mv "$bot_dir/data" "$state_dir"
      say "Moved $bot_dir/data to $state_dir (same identity)."
    fi
  fi
  if [ "$dry" = 0 ]; then
    # The old CLI working folder lay next to the store; the old wrappers
    # started the CLIs in a sandbox that showed the whole bot folder.
    rm -rf "$state_dir/bot.store.cli" "$bot_dir/cli.sh" "$bot_dir/cli-claude.sh" "$bot_dir/cli-codex.sh"
  fi
}

if [ "$dry" = 1 ]; then
  migrate_layout
  if [ "$secret_files" = 1 ]; then
    note "would write $env_file (600): settings only, no secrets"
    note "would write $state_dir/bot.key$([ "${#key_vars[@]}" -gt 0 ] && printf ' and the API key files') (600, values hidden)"
  else
    note "would write $env_file (600): settings and secrets, values hidden"
  fi
  note "would write $bot_dir/run.sh (loads the settings, starts app/bin/$bridge, logs to $log_file${service_path:+, PATH=$service_path})"
  setup_logins
  if [ "$sandbox" = 1 ] && [ "$model_proc" = 1 ]; then
    note "would write $bot_dir/sandbox.sh (bubblewrap for each CLI and action: empty root, system folders read-only${clis_text:+, $clis_text read-only}${interps_text:+, $interps_text read-only}; writable only $bot_dir/work${clis_text:+ and $bot_dir/login/<cli>}; the bot folder itself is not visible)"
  fi
  if [ "$model_proc" = 1 ] && [ "$isolated" = 1 ] && [ "$old_store" = 1 ]; then
    note "would run the isolation probe; when it passes, this existing bot moves to the protected mode"
  fi
  if [ "$macsb" = 1 ] && [ "$model_proc" = 1 ]; then
    note "would write $bot_dir/model.sb (sandbox-exec profile for each CLI and action: no read or write of the home folder${clis_text:+, $clis_text read-only}${interps_text:+, $interps_text read-only}; the bot adds $bot_dir/work${clis_text:+ and $bot_dir/login/<cli>} per launch and denies $bot_dir/state last; not verified on a real Mac yet)"
  fi
  if [ -n "$model_user" ] && [ "$model_proc" = 1 ]; then
    setup_model_user
  fi
else
  migrate_layout
  mkdir -p "$state_dir" "$bot_dir/work"
  chmod 700 "$state_dir" "$bot_dir/work"
  [ "$secret_files" = 0 ] || write_secret_files
  write_settings "$state_dir/bot.store" 1
  setup_logins
  path_line=''
  # The CLI providers start a CLI (and its interpreter): give them the
  # PATH checked above instead of the service manager's minimal one.
  [ -n "$service_path" ] && path_line="PATH=$(shq "$service_path"); export PATH"
  cat > "$bot_dir/run.sh" <<EOF
#!/bin/sh
# Generated by jay-new-bot.sh: starts the bot '$slug' with its settings. The
# bot runs outside the sandbox; it starts each CLI and action through
# sandbox.sh itself (spec 2026-12-09-spaces/arch-key-isolation 3.1).
DIR=$(shq "$bot_dir")
$path_line
set -a
. "\$DIR/bot.env"
set +a
# Keep one old log, so the log cannot grow without bound.
if [ -f "\$DIR/bot.log" ] && [ "\$(wc -c < "\$DIR/bot.log")" -gt 5000000 ]; then
  mv -f "\$DIR/bot.log" "\$DIR/bot.log.1"
fi
exec "\$DIR/app/bin/$bridge" >> "\$DIR/bot.log" 2>&1
EOF
  chmod 700 "$bot_dir/run.sh"
  if [ "$sandbox" = 1 ] && [ "$model_proc" = 1 ]; then
    write_sandbox "$bot_dir/sandbox.sh"
  else
    rm -f "$bot_dir/sandbox.sh"
  fi
  if [ "$macsb" = 1 ] && [ "$model_proc" = 1 ]; then
    write_macos_profile "$bot_dir/model.sb"
  else
    rm -f "$bot_dir/model.sb"
  fi
  if [ -n "$model_user" ] && [ "$model_proc" = 1 ]; then
    setup_model_user
  fi
  # Spec 2.0: a rerun moves an existing bot to the protected mode when the
  # bridge's own probe passes here (it writes the isolation-epoch marker).
  if [ "$model_proc" = 1 ] && [ "$isolated" = 1 ] && [ "$old_store" = 1 ] && [ "$bridge" = llm_bridge ] \
    && [ ! -f "$state_dir/bot.store.isolation-epoch" ]; then
    # shellcheck disable=SC2016 # expanded by the inner shell
    if (cd "$bot_dir" && env -i "HOME=$HOME" "PATH=${service_path:-/usr/local/bin:/usr/bin:/bin}" \
      /bin/sh -c 'set -a; . ./bot.env; set +a; exec ./app/bin/llm_bridge --probe --write-marker') >> "$log_file" 2>&1; then
      say "Isolation: the probe passed; this bot now runs in the protected mode."
    else
      say "WARNING: the isolation probe failed (see $log_file); this existing bot keeps running UNISOLATED."
    fi
  fi
fi

start_offset=0
[ -f "$log_file" ] && start_offset=$(wc -c < "$log_file")

case "$mode" in
  systemd)
    if [ "$dry" = 1 ]; then
      note "would write $unit (Restart=on-failure, no restart on exit 78 = config error, NoNewPrivileges=yes)"
    else
      mkdir -p "$(dirname "$unit")"
      cat > "$unit" <<EOF
[Unit]
Description=Jay bot $slug
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/bin/sh "$bot_dir/run.sh"
Restart=on-failure
RestartSec=10
# 78 = configuration error: restarting cannot fix it.
RestartPreventExitStatus=78
# Hardening that works in a user unit everywhere. File isolation is done by
# sandbox.sh (bubblewrap): mount options here (TemporaryFileSystem=,
# BindPaths=) fail or are ignored under Ubuntu's AppArmor userns rule.
NoNewPrivileges=yes

[Install]
WantedBy=default.target
EOF
    fi
    run systemctl --user daemon-reload
    run systemctl --user enable "$service.service"
    run systemctl --user restart "$service.service"
    linger=$(loginctl show-user "$(id -un)" --property=Linger 2> /dev/null || true)
    if [ "$linger" != "Linger=yes" ]; then
      say "Note: the bot stops when you log out. To keep it running (also after a reboot without login), run once:"
      say "  sudo loginctl enable-linger $(id -un)"
    fi
    ;;
  launchd)
    if [ "$dry" = 1 ]; then
      note "would write $plist (RunAtLoad, KeepAlive on failure${service_path:+, PATH=$service_path})"
    else
      mkdir -p "$(dirname "$plist")"
      env_xml=''
      [ -n "$service_path" ] && env_xml="  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$(xml_escape "$service_path")</string></dict>"
      cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>cz.zcloud.$service</string>
  <key>ProgramArguments</key>
  <array><string>/bin/sh</string><string>$bot_dir/run.sh</string></array>
$env_xml
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
</dict>
</plist>
EOF
    fi
    run launchctl bootstrap "gui/$(id -u)" "$plist"
    ;;
  background)
    say "No user systemd here: starting the bot in the background. It will NOT start again after a reboot."
    if [ "$dry" = 0 ]; then
      nohup /bin/sh "$bot_dir/run.sh" > /dev/null 2>&1 &
      echo $! > "$bot_dir/bot.pid"
    fi
    ;;
esac

if [ "$dry" = 1 ]; then
  note "would wait for 'Connected.' in $log_file and print the handle and invite"
  exit 0
fi

say "Starting ..."
# shellcheck disable=SC2329 # called through wait_ready
native_log() { tail -c "+$((start_offset + 1))" "$log_file" 2> /dev/null; }
if ! out=$(wait_ready native_log); then
  # A config error would only loop under launchd; stop it there.
  if [ "$mode" = launchd ]; then launchctl bootout "gui/$(id -u)" "$plist" 2> /dev/null || true; fi
  die "the bot did not start (log: $log_file)"
fi
report "$out"
