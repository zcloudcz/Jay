#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# jay-agent.sh - install a plain Jay agent: `jay run` as a user service
# ---------------------------------------------------------------------------
# Contract: docs/superpowers/specs/2026-12-09-spaces/arch-agent-api.md 2, 5.
#
#   curl -fsSL https://app.jaychat.app/bots/jay-agent.sh | bash -s -- \
#     --name "Builder" [--api https://api.jaychat.app] [--allow '*']
#   jay-agent.sh --name "Builder" --remove      # stop and delete the service
#   jay-agent.sh ... --dry-run                  # print the plan, change nothing
#
# A plain agent is a Jay identity (a bot device, BOT label) driven by the
# `jay` CLI or by an MCP client on this host, without a bridge. The daemon
# `jay run` alone holds the keys (state/, 700); `jay <command>` and
# `jay mcp` only talk to its socket with the operator token. No model runs
# under the daemon, so there is nothing to sandbox here: whoever can run
# commands as this OS user can use the agent (that is the operator).
#
# Per OS: Linux = systemd user unit, macOS = launchd LaunchAgent. Windows:
# `jay run` has no named-pipe listener yet, so this script refuses there
# (use WSL); the PowerShell installer is not offered for the same reason.
# ---------------------------------------------------------------------------
set -euo pipefail

DEFAULT_API=https://api.jaychat.app
BUNDLE_BASE=${JAY_BOT_BUNDLE_BASE:-https://github.com/zcloudcz/Jay/releases/download/llm-bridge-latest}

say() { printf '%s\n' "$*"; }
die() { printf 'jay-agent: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: jay-agent.sh --name NAME [options]

  --name NAME      Display name of the agent (shown with the BOT label)
  --api URL        Jay API (default https://api.jaychat.app)
  --allow LIST     AGENT_ALLOW for the daemon (default: read and write only,
                   no management; '*' allows creating spaces, invites, ...)
  --history on|off Keep an encrypted message history for search (default on)
  --remove         Stop and delete the service (asks before deleting the
                   identity unless --yes)
  --yes            Do not ask
  --dry-run        Print what would be done, change nothing
EOF
}

name='' api=$DEFAULT_API allow='' history=on remove=0 yes=0 dry=0
need_value() {
  if [ $# -lt 2 ] || [ -z "$2" ]; then die "$1 needs a value"; fi
}
while [ $# -gt 0 ]; do
  case $1 in
    --name) need_value "$@"; name=$2; shift 2 ;;
    --api) need_value "$@"; api=$2; shift 2 ;;
    --allow) need_value "$@"; allow=$2; shift 2 ;;
    --history) need_value "$@"; history=$2; shift 2 ;;
    --remove) remove=1; shift ;;
    --yes) yes=1; shift ;;
    --dry-run) dry=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done
[ -n "$name" ] || { usage >&2; die "--name is required"; }
case $api in
  https://*|http://localhost*|http://127.0.0.1*) api=${api%/} ;;
  *) die "--api must be an https:// URL (or http://localhost for a local server)" ;;
esac
case $history in on|off) ;; *) die "--history must be on or off" ;; esac

# The slug names the folder and the service; only [a-z0-9-].
slug=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-' | sed 's/--*/-/g; s/^-//; s/-$//')
[ -n "$slug" ] || die "--name needs at least one letter or digit"
root=${JAY_AGENTS_DIR:-$HOME/.jay-agents}
dir="$root/$slug"
state="$dir/state"
service="jay-agent-$slug"

case $(uname -s) in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  MINGW*|MSYS*|CYGWIN*) die "Windows: 'jay run' has no named-pipe listener yet. Run the agent in WSL." ;;
  *) die "unsupported OS: $(uname -s)" ;;
esac
case $(uname -m) in
  x86_64|amd64) arch=x64 ;;
  arm64|aarch64) arch=arm64 ;;
  *) die "unsupported CPU: $(uname -m)" ;;
esac
[ "$os/$arch" != macos/x64 ] || die "macOS on Intel: no jay-agent bundle is built (only macos-arm64)"

run() {
  if [ "$dry" = 1 ]; then printf '[dry-run] %s\n' "$*"; else "$@"; fi
}
note() { if [ "$dry" = 1 ]; then printf '[dry-run] %s\n' "$*"; fi; }

unit="$HOME/.config/systemd/user/$service.service"
plist="$HOME/Library/LaunchAgents/cz.zcloud.$service.plist"

if [ "$remove" = 1 ]; then
  say "Removing the agent '$name' ($dir)."
  if [ "$os" = linux ]; then
    run systemctl --user disable --now "$service.service" || true
    run rm -f "$unit"
    run systemctl --user daemon-reload
  else
    run launchctl bootout "gui/$(id -u)" "$plist" 2> /dev/null || true
    run rm -f "$plist"
  fi
  if [ "$yes" = 1 ]; then
    run rm -rf "$dir"
  elif [ "$dry" = 0 ] && [ -r /dev/tty ]; then
    printf 'Also delete its identity and history (%s)? The handle stops working for good. [y/N] ' "$dir" > /dev/tty
    read -r answer < /dev/tty || answer=n
    case $answer in y|Y|yes) rm -rf "$dir"; say "Deleted $dir." ;; *) say "Kept $dir." ;; esac
  fi
  exit 0
fi

# --- the bundle ---------------------------------------------------------------
asset="jay-agent-$os-$arch.zip"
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
  elif command -v python3 > /dev/null 2>&1; then python3 -m zipfile -e "$1" "$2"
  else die "unzip (or python3) is needed"; fi
}

say "Installing the Jay agent '$name' ($dir, service $service)."
if [ "$dry" = 1 ]; then
  note "would download $BUNDLE_BASE/$asset, check it against SHA256SUMS and unpack it to $dir/app"
else
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  download "$BUNDLE_BASE/SHA256SUMS" "$tmp/SHA256SUMS"
  download "$BUNDLE_BASE/$asset" "$tmp/$asset"
  want=$(grep -F " $asset" "$tmp/SHA256SUMS" | cut -d' ' -f1 || true)
  [ -n "$want" ] || die "$asset is not listed in SHA256SUMS"
  [ "$(sha256 "$tmp/$asset")" = "$want" ] || die "$asset does not match SHA256SUMS (download damaged?)"
  mkdir -p "$dir"
  chmod 700 "$dir"
  rm -rf "$dir/app"
  unpack "$tmp/$asset" "$dir/app"
  chmod 755 "$dir/app/bin/jay"
fi
jay="$dir/app/bin/jay"

# --- identity -----------------------------------------------------------------
if [ -f "$state/agent.json" ]; then
  say "Existing identity kept ($state)."
else
  run "$jay" init --api "$api" --name "$name" --state "$state"
fi

# --- settings: no secret in them (the key is state/bot.key, mode 600) ---------
env_file="$dir/agent.env"
if [ "$dry" = 1 ]; then
  note "would write $env_file: AGENT_HISTORY=$history${allow:+, AGENT_ALLOW=$allow}"
else
  {
    printf 'AGENT_HISTORY=%s\n' "$history"
    if [ -n "$allow" ]; then printf 'AGENT_ALLOW=%s\n' "$allow"; fi
  } > "$env_file"
  chmod 600 "$env_file"
fi

# --- the service ----------------------------------------------------------------
if [ "$os" = linux ]; then
  if [ "$dry" = 1 ]; then
    note "would write $unit (ExecStart=$jay run --state $state, EnvironmentFile=$env_file)"
  else
    mkdir -p "$(dirname "$unit")"
    cat > "$unit" <<EOF
[Unit]
Description=Jay agent $name (jay run)
After=network-online.target
Wants=network-online.target

[Service]
EnvironmentFile=$env_file
ExecStart=$jay run --state $state
Restart=on-failure
RestartSec=10
UMask=0077
NoNewPrivileges=yes

[Install]
WantedBy=default.target
EOF
  fi
  run systemctl --user daemon-reload
  run systemctl --user enable --now "$service.service"
else
  if [ "$dry" = 1 ]; then
    note "would write $plist (ProgramArguments=$jay run --state $state)"
  else
    mkdir -p "$(dirname "$plist")"
    env_xml=''
    while IFS='=' read -r k v; do
      [ -n "$k" ] && env_xml="$env_xml<key>$k</key><string>$v</string>"
    done < "$env_file"
    cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>cz.zcloud.$service</string>
  <key>ProgramArguments</key><array><string>$jay</string><string>run</string><string>--state</string><string>$state</string></array>
  <key>EnvironmentVariables</key><dict>$env_xml</dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$dir/agent.log</string>
  <key>Umask</key><integer>63</integer>
</dict></plist>
EOF
  fi
  run launchctl bootout "gui/$(id -u)" "$plist" 2> /dev/null || true
  run launchctl bootstrap "gui/$(id -u)" "$plist"
fi

say "Done. Use it: $jay --state $state identity"
say "MCP clients: command '$jay', args ['mcp', '--state', '$state']."
