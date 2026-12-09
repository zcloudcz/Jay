#!/usr/bin/env bash
# Checks the bot setup scripts without installing anything (spec B6 tests):
#   1. shellcheck jay-new-bot.sh
#   2. --dry-run for every provider x {linux, macos, docker}: exit codes,
#      the planned actions, and that no secret is ever printed; a fake
#      npm-style CLI (#!/usr/bin/env node, node in a non-standard dir) puts
#      the node dir on the service PATH, and a missing or unstartable
#      interpreter stops the install with a clear message; on Linux the
#      start check runs inside the bubblewrap sandbox (real run when bwrap
#      works here) and must not see the rest of the home folder
#   3. PowerShell: parse jay-new-bot.ps1 (PSScriptAnalyzer when installed)
#      and the same dry-run matrix through -DryRun
#   4. (both) actions and the Hermes rescue presets per OS, and where the
#      sandbox sits with actions (spec 2026-11-12 A5, A6)
#   5. (both) --fallback / -Fallback: the provider chain, a key or CLI check
#      per fallback, and (real bubblewrap) a fake two-CLI bot whose claude
#      and codex both start in the sandbox (spec 2026-11-12 F12)
#   6. (both) --public-dm / -PublicDm: the public 1:1 notice and warnings,
#      the stored setting kept on a rerun, refused for hermes and rescue
#      bots (spec 2026-11-27-bot-public-dm P11)
#   8. (bash) Hermes key isolation (arch-key-isolation 2.2): --bridge-user
#      dry runs, the default for a local Hermes, refusals, an existing
#      same-user bot kept, and a NON-dry install with a fake sudo that
#      moves a same-user bot to its own user (same store and key, no
#      secret in bot.env, nothing left in the home folder), plus a lint of
#      hermes-isolated.compose.yml (docker compose config, when available)
#   7. (bash) key isolation (spec 2026-12-09-spaces/arch-key-isolation):
#      state/ + work/ + login/ layout, no secret in bot.env, sandbox.sh
#      binds neither the bot folder nor /, new bots with a CLI or actions
#      refused where nothing isolates them, an existing bot kept running,
#      the migration of an old data/ layout keeps the identity. A dry run is
#      CONFIGURATION coverage only; isolation itself is proven by the
#      llm_bridge isolation_linux_test (real launcher, real bubblewrap).
#   9. (bash) the plain agent installer jay-agent.sh: lint and the
#      dry-run plan (jay run as a systemd user unit / launchd agent).
# Needs bash, shellcheck and (for 3) pwsh; set SKIP_PWSH=1 to skip 3.
# Run from anywhere: infra/bots/test-scripts.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
sh_script="$here/jay-new-bot.sh"
ps_script="$here/jay-new-bot.ps1"
fails=0 checks=0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

ok() { checks=$((checks + 1)); }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf 'FAIL: %s\n' "$*" >&2; }

echo "== shellcheck"
if shellcheck "$sh_script"; then ok; else bad "shellcheck"; fi

# Fake secrets: if any of these ever shows up in the output, it leaked.
export ANTHROPIC_API_KEY=sk-ant-test-LEAKCHECK-1
export OPENAI_API_KEY=sk-test-LEAKCHECK-2
export HERMES_API_KEY=hermes-test-LEAKCHECK-3
export JAY_BOTS_DIR="$work/bots"
name="Pepa's \"test\" bot"

expect_in() { # label output needle
  if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: expected '$3' in output"; printf '%s\n' "$2" | sed 's/^/    /' >&2; fi
}
expect_not() { # label output needle
  if grep -qF -- "$3" <<<"$2"; then bad "$1: '$3' must not appear"; else ok; fi
}

echo "== bash dry-run matrix"
for target in linux macos docker; do
  for provider in anthropic openai claude-cli codex-cli hermes; do
    label="sh $target $provider"
    args=(--dry-run --name "$name" --owner ct-aaaa-0001,CT-BBBB-0002 --provider "$provider" --api https://api.example.invalid/)
    case "$target" in
      linux) args+=(--os Linux --arch x86_64) ;;
      macos) args+=(--os Darwin --arch arm64) ;;
      docker) args+=(--docker --os Linux --arch x86_64) ;;
    esac
    set +e
    out=$(bash "$sh_script" "${args[@]}" 2>&1)
    rc=$?
    set -e
    if [ "$target" = docker ] && { [ "$provider" = claude-cli ] || [ "$provider" = codex-cli ]; }; then
      # CLI providers need the owner's signed-in CLI on the host.
      if [ "$rc" != 0 ]; then ok; else bad "$label: must refuse --docker"; fi
      expect_in "$label" "$out" "cannot run in Docker"
      continue
    fi
    if [ "$target" = macos ] && { [ "$provider" = claude-cli ] || [ "$provider" = codex-cli ]; }; then
      # Key isolation 2.0: nothing isolates a CLI on macOS yet, so a NEW
      # bot with one is refused before anything is written.
      if [ "$rc" != 0 ]; then ok; else bad "$label: must refuse a new CLI bot on macOS"; fi
      expect_in "$label" "$out" "cannot be isolated from the bot's keys on macOS yet"
      expect_not "$label" "$out" "would download"
      continue
    fi
    if [ "$target" = macos ] && [ "$provider" = hermes ]; then
      # Key isolation 2.2: a NEW bot next to a local Hermes needs its own OS
      # user, which is not verified on a real Mac yet: refused.
      if [ "$rc" != 0 ]; then ok; else bad "$label: must refuse a new local-Hermes bot on macOS"; fi
      expect_in "$label" "$out" "cannot be separated from it verifiably yet"
      expect_not "$label" "$out" "would download"
      continue
    fi
    if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; continue; fi
    expect_in "$label" "$out" "jay-bot-pepa-s-test-bot"
    expect_in "$label" "$out" "CT-AAAA-0001,CT-BBBB-0002"
    expect_in "$label" "$out" "would generate BOT_STORE_KEY"
    for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
    bridge=llm-bridge
    [ "$provider" = hermes ] && bridge=hermes-bridge
    case "$target" in
      linux)
        expect_in "$label" "$out" "jay-$bridge-linux-x64.zip"
        if [ "$provider" = hermes ]; then
          # Key isolation 2.2: a local Hermes = the bot as its own OS user.
          expect_in "$label" "$out" "sudo useradd --system --user-group --home-dir /var/lib/jay-bots/pepa-s-test-bot"
          expect_in "$label" "$out" "/etc/systemd/system/jay-bot-pepa-s-test-bot.service (User=jaybot-pepa-s-test-bot"
          expect_in "$label" "$out" "sudo systemctl restart jay-bot-pepa-s-test-bot.service"
        else
          expect_in "$label" "$out" "systemd/user/jay-bot-pepa-s-test-bot.service"
          expect_in "$label" "$out" "systemctl --user restart jay-bot-pepa-s-test-bot.service"
        fi
        # Key isolation 3.1: only a model process (CLI, action) gets the
        # sandbox; the bridge runs outside it under NoNewPrivileges.
        case "$provider" in
          claude-cli|codex-cli) expect_in "$label" "$out" "sandbox.sh (bubblewrap for each CLI and action: empty root" ;;
          *) expect_not "$label" "$out" "sandbox.sh" ;;
        esac
        # K2/K3: the store in state/, secrets in files.
        expect_in "$label" "$out" "settings only, no secrets"
        if [ "$provider" = hermes ]; then
          expect_in "$label" "$out" "/var/lib/jay-bots/pepa-s-test-bot/state/bot.key"
        else
          expect_in "$label" "$out" "$JAY_BOTS_DIR/pepa-s-test-bot/state/bot.key"
        fi
        expect_in "$label" "$out" "NoNewPrivileges=yes" ;;
      macos)
        expect_not "$label" "$out" "sandbox.sh"
        expect_not "$label" "$out" "WARNING"
        expect_in "$label" "$out" "jay-$bridge-macos-arm64.zip"
        expect_in "$label" "$out" "LaunchAgents/cz.zcloud.jay-bot-pepa-s-test-bot.plist"
        expect_in "$label" "$out" "launchctl bootstrap" ;;
      docker)
        expect_in "$label" "$out" "docker run -d --name jay-bot-pepa-s-test-bot"
        image=jay-llm-bridge
        [ "$provider" = hermes ] && image=jay-hermes-bridge
        expect_in "$label" "$out" "ghcr.io/zcloudcz/$image:latest" ;;
    esac
    case "$provider" in
      claude-cli|codex-cli) expect_in "$label" "$out" "personal use only" ;;
    esac
  done
done

echo "== bash isolation (arch-key-isolation 2.0, 3.1)"
for provider in claude-cli codex-cli; do
  cli=${provider%-cli}
  out=$(bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider "$provider" --group-replies members --os Darwin --arch arm64 2>&1 || true)
  expect_in "macos $provider members" "$out" "cannot be isolated from the bot's keys on macOS yet"
  out=$(bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider "$provider" --group-replies members --os Linux --arch x64 2>&1)
  expect_not "linux $provider members" "$out" "WARNING"
  expect_in "linux $provider members" "$out" "Isolation: $cli runs in a bubblewrap sandbox that sees only $JAY_BOTS_DIR/x/work"
  expect_in "linux $provider members" "$out" "would create $JAY_BOTS_DIR/x/login/$cli (700)"
done
# An EXISTING macOS bot (an older store) keeps running, visibly unisolated.
mkdir -p "$JAY_BOTS_DIR/oldmac/data"
printf 'x' > "$JAY_BOTS_DIR/oldmac/data/bot.store"
printf "BOT_STORE_KEY='%s'\n" "AAAA" > "$JAY_BOTS_DIR/oldmac/bot.env"
out=$(bash "$sh_script" --dry-run --name oldmac --owner CT-AAAA-0001 --provider claude-cli --os Darwin --arch arm64 2>&1)
expect_in "macos old claude-cli" "$out" "WARNING: this existing bot keeps running UNISOLATED"
expect_in "macos old claude-cli" "$out" "would move $JAY_BOTS_DIR/oldmac/data to $JAY_BOTS_DIR/oldmac/state (same identity)"
expect_in "macos old claude-cli" "$out" "keeps the existing BOT_STORE_KEY"
out=$(bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider anthropic --group-replies members --os Darwin --arch arm64 2>&1)
expect_not "macos anthropic members" "$out" "WARNING"
expect_not "macos anthropic members" "$out" "model.sb"

echo "== bash macOS isolation (arch-key-isolation 3.2; configuration only, status refused)"
# First choice: a sandbox-exec profile the bridge completes per launch. It
# is generated for an existing bot, but NOT verified on a real Mac, so the
# bot stays unisolated and a NEW one is refused (checked above).
out=$(bash "$sh_script" --dry-run --name oldmac --owner CT-AAAA-0001 --provider claude-cli --os Darwin --arch arm64 2>&1)
label="macos old claude-cli profile"
expect_in "$label" "$out" "would write $JAY_BOTS_DIR/oldmac/model.sb (sandbox-exec profile for each CLI and action: no read or write of the home folder"
expect_in "$label" "$out" "denies $JAY_BOTS_DIR/oldmac/state last; not verified on a real Mac yet)"
expect_in "$label" "$out" "model.sb (sandbox-exec profile) is written, but not verified on a real Mac yet"
expect_not "$label" "$out" "Isolation: claude runs"
expect_not "$label" "$out" "would run the isolation probe"
# Second choice: a separate model user (one sudo prompt), equally unverified.
out=$(bash "$sh_script" --dry-run --name oldmac --owner CT-AAAA-0001 --provider claude-cli --model-user _jaymodel --os Darwin --arch arm64 2>&1)
label="macos old claude-cli model user"
expect_in "$label" "$out" "sudo /usr/sbin/sysadminctl -addUser _jaymodel -roleAccount -shell /usr/bin/false -home /var/empty"
expect_in "$label" "$out" "sudo /usr/sbin/dseditgroup -o edit -a _jaymodel -t user jaywork_oldmac"
expect_in "$label" "$out" "chmod 710 $JAY_BOTS_DIR/oldmac"
expect_in "$label" "$out" "chmod 2770 $JAY_BOTS_DIR/oldmac/work"
expect_in "$label" "$out" "would install /etc/sudoers.d/jay-bot-oldmac: $(id -un) ALL=(_jaymodel) NOPASSWD:SETENV: ALL"
expect_in "$label" "$out" "The separate model user _jaymodel is set up, but not verified on a real Mac yet"
expect_not "$label" "$out" "model.sb"
out=$(bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider claude-cli --model-user _jaymodel --os Darwin --arch arm64 2>&1 || true)
expect_in "macos new model user" "$out" "cannot be isolated from the bot's keys on macOS yet"
out=$(bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider claude-cli --model-user _jaymodel --os Linux --arch x64 2>&1 || true)
expect_in "linux --model-user" "$out" "--model-user is for a native bot on macOS"
out=$(bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider claude-cli --model-user jay --os Darwin --arch arm64 2>&1 || true)
expect_in "bad --model-user" "$out" "--model-user must be a role account name"

echo "== bash Hermes isolation (arch-key-isolation 2.2, --bridge-user)"
# Configuration coverage (dry runs) plus one NON-dry install through a fake
# sudo that runs everything as this user in temp folders: it proves the
# generated files, the identity move and the cleanup, NOT the OS-user
# boundary itself (that is hermes_bridge/test/isolation_test.dart).
out=$(bash "$sh_script" --dry-run --name hx --owner CT-AAAA-0001 --provider hermes --bridge-user jaybot --os Linux --arch x64 2>&1)
label="hermes --bridge-user jaybot"
expect_in "$label" "$out" "sudo useradd --system --user-group --home-dir /var/lib/jay-bots/hx --no-create-home --shell /usr/sbin/nologin jaybot"
expect_in "$label" "$out" "sudo chmod 700 /var/lib/jay-bots/hx /var/lib/jay-bots/hx/state"
expect_in "$label" "$out" "/var/lib/jay-bots/hx.exchange"
expect_in "$label" "$out" "(User=jaybot, UMask=0077, ProtectHome=yes"
expect_in "$label" "$out" "would write /var/lib/jay-bots/hx/bot.env (600, owner jaybot): settings only, no secrets"
expect_not "$label" "$out" "systemctl --user"
expect_not "$label" "$out" "default for a Hermes on this machine"
expect_not "$label" "$out" "LEAKCHECK-3"
out=$(bash "$sh_script" --dry-run --name hx --owner CT-AAAA-0001 --provider hermes --hermes-url https://hermes.example.invalid:8642 --os Linux --arch x64 2>&1)
label="hermes remote url"
expect_in "$label" "$out" "Hermes runs on another machine"
expect_in "$label" "$out" "systemctl --user restart jay-bot-hx.service"
expect_not "$label" "$out" "useradd"
out=$(bash "$sh_script" --dry-run --name hx --owner CT-AAAA-0001 --provider hermes --bridge-user _jaybot --os Darwin --arch arm64 2>&1 || true)
expect_in "macos new hermes bridge user" "$out" "cannot be separated from it verifiably yet"
# An EXISTING same-user bot keeps running (visibly unisolated) without the
# option, and moves (dry run) with it, also on macOS.
mkdir -p "$JAY_BOTS_DIR/hold/state"
printf 'x' > "$JAY_BOTS_DIR/hold/state/bot.store"
printf "BOT_STORE_KEY='%s'\nHERMES_URL='http://127.0.0.1:8642'\n" "AAAA" > "$JAY_BOTS_DIR/hold/bot.env"
out=$(bash "$sh_script" --dry-run --name hold --owner CT-AAAA-0001 --provider hermes --os Linux --arch x64 2>&1)
label="hermes old same-user"
expect_in "$label" "$out" "WARNING: this existing bot keeps running UNISOLATED: Hermes runs as your user"
expect_in "$label" "$out" "systemctl --user restart jay-bot-hold.service"
expect_not "$label" "$out" "useradd"
out=$(bash "$sh_script" --dry-run --name hold --owner CT-AAAA-0001 --provider hermes --bridge-user _jaybot --os Darwin --arch arm64 2>&1)
label="hermes old macos move"
expect_in "$label" "$out" "sudo /usr/sbin/sysadminctl -addUser _jaybot -roleAccount"
expect_in "$label" "$out" "sudo cp -Rp $JAY_BOTS_DIR/hold/state/. /usr/local/var/jay-bots/hold/state/"
expect_in "$label" "$out" "LaunchDaemons/cz.zcloud.jay-bot-hold.plist (UserName _jaybot"
expect_in "$label" "$out" "sudo launchctl bootstrap system"
check_hermes_error() { # label needle args...
  local l=$1 n=$2
  shift 2
  set +e
  out=$(bash "$sh_script" --dry-run "$@" 2>&1)
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then ok; else bad "$l: must fail"; fi
  expect_in "$l" "$out" "$n"
}
check_hermes_error "bridge-user not hermes" "--bridge-user is for --provider hermes" --name x --owner CT-AAAA-0001 --provider anthropic --bridge-user jaybot --os Linux --arch x64
check_hermes_error "bridge-user docker" "separate containers" --name x --owner CT-AAAA-0001 --provider hermes --bridge-user jaybot --docker --os Linux --arch x64
check_hermes_error "bridge-user bad name" "must be a system user name" --name x --owner CT-AAAA-0001 --provider hermes --bridge-user 'Bad Name' --os Linux --arch x64
check_hermes_error "bridge-user mac name" "role account name like _jaybot" --name x --owner CT-AAAA-0001 --provider hermes --bridge-user jaybot --os Darwin --arch arm64
check_hermes_error "bridge-user is me" "another OS user than yours" --name x --owner CT-AAAA-0001 --provider hermes --bridge-user "$(id -un)" --os Linux --arch x64

# Non-dry: a same-user bot moves to its own (fake) OS user.
if [ "$(uname -s)" = Linux ] && command -v zip > /dev/null 2>&1; then
  hf="$work/hfake"
  mkdir -p "$hf/bin" "$hf/bundle/bin" "$hf/home" "$hf/sys" "$hf/units"
  cat > "$hf/bin/sudo" <<'EOF'
#!/usr/bin/env bash
# Fake sudo: runs the command as this user; user accounts, owners, ACLs and
# service managers are recorded, not done. `systemctl restart` starts the
# generated run.sh like the real unit would.
printf '%s\n' "$*" >> "$HFAKE/sudo.calls"
case "$1" in
  useradd|userdel|chown|setfacl|launchctl) exit 0 ;;
  systemctl)
    if [ "$2" = restart ]; then (nohup /bin/sh "$HFAKE_RUN" > /dev/null 2>&1 &); fi
    exit 0 ;;
  install)
    shift
    a=()
    while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done
    exec install "${a[@]}" ;;
esac
exec "$@"
EOF
  chmod +x "$hf/bin/sudo"
  cat > "$hf/bundle/bin/hermes_bridge" <<'EOF'
#!/bin/sh
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
echo "$(ts) Bot CT-FAKE-0001 starting, invite: ct://fake/CT-FAKE-0001"
if [ ! -r "$BOT_STORE_KEY_FILE" ] || [ ! -r "$HERMES_API_KEY_FILE" ] || [ ! -f "$BOT_STORE_PATH" ]; then
  echo "missing key files or store"
  exit 3
fi
echo "$(ts) Connected. Waiting for messages"
EOF
  chmod +x "$hf/bundle/bin/hermes_bridge"
  (cd "$hf/bundle" && zip -q -r jay-hermes-bridge-linux-x64.zip bin && sha256sum -- jay-hermes-bridge-linux-x64.zip > SHA256SUMS)
  hb="$JAY_BOTS_DIR/hmig"
  mkdir -p "$hb/state"
  head -c 64 /dev/urandom > "$hb/state/bot.store"
  printf 'sessions' > "$hb/state/bot.store.sqlite"
  old_sum=$(sha256sum < "$hb/state/bot.store")
  printf "BOT_STORE_KEY='%s'\nHERMES_URL='http://127.0.0.1:8642'\nHERMES_API_KEY='%s'\n" \
    "HMIGKEY00000000000000000000000000000000000=" "$HERMES_API_KEY" > "$hb/bot.env"
  henv=(env -u HERMES_API_KEY -u XDG_CONFIG_HOME "HOME=$hf/home" "PATH=$hf/bin:$PATH" "HFAKE=$hf"
    "HFAKE_RUN=$hf/sys/hmig/run.sh" "JAY_SYSTEM_BOTS_DIR=$hf/sys" "JAY_SYSTEM_UNIT_DIR=$hf/units"
    "JAY_BOT_BUNDLE_BASE=file://$hf/bundle")
  set +e
  out=$("${henv[@]}" bash "$sh_script" --name hmig --owner CT-AAAA-0001 --provider hermes --bridge-user jaybot-test 2>&1)
  rc=$?
  set -e
  label="hermes move to bridge user"
  if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_in "$label" "$out" "Moved the bot's identity from $hb/state to $hf/sys/hmig/state (same handle)"
  expect_in "$label" "$out" "Handle: CT-FAKE-0001"
  if [ "$(sha256sum < "$hf/sys/hmig/state/bot.store")" = "$old_sum" ] && [ -f "$hf/sys/hmig/state/bot.store.sqlite" ]; then ok; else bad "$label: store must move unchanged"; fi
  if [ "$(cat "$hf/sys/hmig/state/bot.key")" = "HMIGKEY00000000000000000000000000000000000=" ]; then ok; else bad "$label: key must move to state/bot.key"; fi
  if grep -q LEAKCHECK-3 "$hf/sys/hmig/state/provider.key"; then ok; else bad "$label: Hermes key must move to state/provider.key"; fi
  settings=$(cat "$hf/sys/hmig/bot.env")
  expect_not "$label" "$settings" "HMIGKEY"
  expect_not "$label" "$settings" "LEAKCHECK"
  expect_in "$label" "$settings" "HERMES_API_KEY_FILE='$hf/sys/hmig/state/provider.key'"
  expect_in "$label" "$settings" "BOT_STORE_KEY_FILE='$hf/sys/hmig/state/bot.key'"
  expect_in "$label" "$settings" "MEDIA_DIR='$hf/sys/hmig.exchange/media'"
  for f in "$hf/sys/hmig/bot.env" "$hf/sys/hmig/state/bot.key" "$hf/sys/hmig/state/provider.key"; do
    if [ "$(stat -c %a "$f")" = 600 ]; then ok; else bad "$label: $f must be 600"; fi
  done
  if [ ! -e "$hb/state" ] && [ ! -e "$hb/bot.env" ] && [ "$(cat "$hb/bridge-user")" = jaybot-test ]; then ok; else bad "$label: the home folder must keep only the bridge-user note"; fi
  unit_text=$(cat "$hf/units/jay-bot-hmig.service")
  expect_in "$label" "$unit_text" "User=jaybot-test"
  expect_in "$label" "$unit_text" "RestartPreventExitStatus=78"
  calls=$(cat "$hf/sudo.calls")
  expect_in "$label" "$calls" "useradd --system --user-group --home-dir $hf/sys/hmig"
  expect_in "$label" "$calls" "setfacl -R -m u:$(id -un):rwX,d:u:$(id -un):rwX,d:u:jaybot-test:rwX $hf/sys/hmig.exchange"
  for secret in LEAKCHECK-3 HMIGKEY; do expect_not "$label" "$out" "$secret"; expect_not "$label" "$calls" "$secret"; done
  # A rerun without the option finds the bot by its note and keeps the key.
  : > "$hf/sudo.calls"
  set +e
  out=$("${henv[@]}" bash "$sh_script" --name hmig --owner CT-AAAA-0001 --provider hermes 2>&1)
  rc=$?
  set -e
  if [ "$rc" = 0 ] && [ "$(cat "$hf/sys/hmig/state/bot.key")" = "HMIGKEY00000000000000000000000000000000000=" ]; then ok; else bad "hermes bridge-user rerun: exit $rc or key changed"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_in "hermes bridge-user rerun" "$out" "as its own OS user jaybot-test"
  # --remove --yes deletes the folders and the user.
  set +e
  out=$("${henv[@]}" bash "$sh_script" --name hmig --remove --yes 2>&1)
  rc=$?
  set -e
  if [ "$rc" = 0 ] && [ ! -e "$hf/sys/hmig" ] && [ ! -e "$hb" ]; then ok; else bad "hermes bridge-user remove: exit $rc or folders left"; fi
  expect_in "hermes bridge-user remove" "$(cat "$hf/sudo.calls")" "userdel jaybot-test"
else
  echo "   skipped the non-dry --bridge-user install: needs Linux and zip"
fi

compose="$here/hermes-isolated.compose.yml"
if docker compose version > /dev/null 2>&1; then
  cdir="$work/compose"
  mkdir -p "$cdir"
  cp "$compose" "$cdir/"
  if vols=$(cd "$cdir" && HERMES_IMAGE=example/hermes ALLOWED_HANDLES=CT-AAAA-0001 docker compose -f hermes-isolated.compose.yml config --format json \
    | python3 -c 'import json,sys; c=json.load(sys.stdin)["services"]; print(" ".join(sorted(v["source"] for v in c["hermes"]["volumes"])), "|", " ".join(sorted(v["source"] for v in c["jay-bridge"]["volumes"])), "|", c["jay-bridge"]["environment"].get("BOT_STORE_KEY", "none"))'); then
    ok
    # The bridge's state volume is never mounted into Hermes; no key in env.
    if [ "$vols" = "exchange hermes-data | bot-state exchange | none" ]; then ok; else bad "compose: unexpected volumes/env: $vols"; fi
  else
    bad "compose: docker compose config failed"
  fi
else
  echo "   compose lint skipped: no docker compose"
  if [ "$(grep -c 'bot-state' "$compose")" -ge 2 ]; then ok; else bad "compose: bot-state volume missing"; fi
fi

echo "== bash owner key (arch-delegation.md 2.1)"
out=$(bash "$sh_script" --dry-run --name ok1 --owner CT-AAAA-0001,CT-BBBB-0002 --owner-key '3F2A9C4107BE55D0-a1c3 9e77 0b42 6f18' --provider anthropic --os Linux --arch x64 2>&1)
expect_in "sh owner key" "$out" "Root owner: CT-AAAA-0001 with key 3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18 (verified pin"
out=$(bash "$sh_script" --dry-run --name ok2 --owner CT-AAAA-0001 --provider anthropic --os Linux --arch x64 2>&1)
expect_in "sh owner key absent" "$out" "key pinned unverified at the first start"
out=$(bash "$sh_script" --dry-run --name ok3 --owner CT-AAAA-0001 --owner-key nothex --provider anthropic --os Linux --arch x64 2>&1 || true)
expect_in "sh owner key invalid" "$out" "--owner-key: not a key fingerprint"
mkdir -p "$JAY_BOTS_DIR/keepkey"
printf "BOT_STORE_KEY='%s'\nBOT_OWNER_KEY='%s'\n" "AAAA" "3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18" > "$JAY_BOTS_DIR/keepkey/bot.env"
out=$(bash "$sh_script" --dry-run --name keepkey --owner CT-AAAA-0001 --os Linux --arch x64 2>&1)
expect_in "sh rerun keeps owner key" "$out" "with key 3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18"

echo "== bash public 1:1 (spec 2026-11-27-bot-public-dm)"
out=$(bash "$sh_script" --dry-run --name pub --owner CT-AAAA-0001 --provider anthropic --public-dm --os Linux --arch x64 2>&1)
label="sh public anthropic"
expect_in "$label" "$out" "Public 1:1: on (anyone can write to the bot; per stranger 20/h, all strangers 200/day, other bots 5/h"
expect_in "$label" "$out" "WARNING: every stranger's message is answered from YOUR key or plan"
expect_in "$label" "$out" "LLM_PUBLIC_RATE, LLM_PUBLIC_DAILY, LLM_PUBLIC_BOT_RATE"
expect_not "$label" "$out" "personal subscription"
for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
out=$(bash "$sh_script" --dry-run --name pub --owner CT-AAAA-0001 --provider anthropic --os Linux --arch x64 2>&1)
expect_not "sh public default off" "$out" "Public 1:1"
out=$(bash "$sh_script" --dry-run --name pub --owner CT-AAAA-0001 --provider claude-cli --public-dm --os Darwin --arch arm64 2>&1 || true)
label="sh public macos claude-cli"
expect_in "$label" "$out" "cannot be isolated from the bot's keys on macOS yet"
out=$(bash "$sh_script" --dry-run --name pub --owner CT-AAAA-0001 --provider codex-cli --public-dm --os Linux --arch x64 2>&1)
label="sh public linux codex-cli"
expect_not "$label" "$out" "anyone who writes to it can make"
expect_in "$label" "$out" "Isolation: codex runs in a bubblewrap sandbox"
expect_in "$label" "$out" "WARNING: codex is your personal subscription"
mkdir -p "$JAY_BOTS_DIR/keeppub"
printf "BOT_STORE_KEY='%s'\nPUBLIC_DM='on'\n" "AAAA" > "$JAY_BOTS_DIR/keeppub/bot.env"
out=$(bash "$sh_script" --dry-run --name keeppub --owner CT-AAAA-0001 --os Linux --arch x64 2>&1)
expect_in "sh rerun keeps public" "$out" "Public 1:1: on"
out=$(bash "$sh_script" --dry-run --name keeppub --owner CT-AAAA-0001 --no-public-dm --os Linux --arch x64 2>&1)
expect_not "sh --no-public-dm" "$out" "Public 1:1"
out=$(bash "$sh_script" --dry-run --name keeppub --owner CT-AAAA-0001 --rescue-hermes hermes-gateway --os Linux --arch x64 2>&1)
expect_not "sh rescue drops stored public" "$out" "Public 1:1"

echo "== bash actions and Hermes rescue presets (spec 2026-11-12 A5, A6)"
uid=$(id -u)
out=$(bash "$sh_script" --dry-run --name rescue --owner CT-AAAA-0001 --provider claude-cli --rescue-hermes hermes-gateway --os Linux --arch x64 2>&1)
label="sh linux rescue claude-cli"
expect_in "$label" "$out" "Actions (run by the bot for its owners in 1:1 chats only): status=systemctl --user status hermes-gateway --no-pager; restart=systemctl --user restart hermes-gateway; logs=journalctl --user -u hermes-gateway -n 200 --no-pager"
# 3.1: the CLI AND the actions run in the sandbox; the bridge outside.
expect_in "$label" "$out" "Isolation: claude and actions run in a bubblewrap sandbox"
expect_not "$label" "$out" "cli-claude.sh"
expect_in "$label" "$out" "sandbox.sh (bubblewrap for each CLI and action: empty root"
out=$(bash "$sh_script" --dry-run --name rescue --owner CT-AAAA-0001 --provider codex-cli --rescue-hermes ai.hermes.gateway --log-file /Users/m/.hermes/logs/gateway.log --os Darwin --arch arm64 2>&1 || true)
label="sh macos rescue codex-cli"
expect_in "$label" "$out" "status=launchctl print gui/$uid/ai.hermes.gateway; restart=launchctl kickstart -k gui/$uid/ai.hermes.gateway; logs=tail -n 200 '/Users/m/.hermes/logs/gateway.log'"
expect_not "$label" "$out" "cli.sh"
expect_not "$label" "$out" "sandbox.sh"
out=$(bash "$sh_script" --dry-run --name rescue --owner CT-AAAA-0001 --provider claude-cli --rescue-hermes ai.hermes.gateway --os Darwin --arch arm64 2>&1 || true)
expect_in "sh macos rescue no log" "$out" "add --log-file"
expect_not "sh macos rescue no log" "$out" "logs="
# Extra actions are appended to the preset; an API provider has no CLI to sandbox.
out=$(bash "$sh_script" --dry-run --name rescue --owner CT-AAAA-0001 --provider anthropic --rescue-hermes hermes-gateway --actions 'restart-bridge=systemctl --user restart jay-bridge' --os Linux --arch x64 2>&1)
label="sh linux rescue anthropic + actions"
expect_in "$label" "$out" "logs=journalctl --user -u hermes-gateway -n 200 --no-pager; restart-bridge=systemctl --user restart jay-bridge"
# Actions are a model-driven process: they run in the sandbox too.
expect_in "$label" "$out" "Isolation: actions run in a bubblewrap sandbox"
expect_in "$label" "$out" "sandbox.sh (bubblewrap for each CLI and action"
expect_not "$label" "$out" "cli.sh"
for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
# Without actions only the CLI runs in the sandbox.
out=$(bash "$sh_script" --dry-run --name plain --owner CT-AAAA-0001 --provider claude-cli --os Linux --arch x64 2>&1)
expect_not "sh linux no actions" "$out" "Actions"
expect_not "sh linux no actions" "$out" "cli.sh"
expect_in "sh linux no actions" "$out" "Isolation: claude runs in a bubblewrap sandbox"
# A rerun keeps the actions; 'none' removes them.
mkdir -p "$JAY_BOTS_DIR/keepact"
printf "BOT_STORE_KEY='%s'\nLLM_ACTIONS='status=echo kept'\n" "AAAA" > "$JAY_BOTS_DIR/keepact/bot.env"
out=$(bash "$sh_script" --dry-run --name keepact --owner CT-AAAA-0001 --os Linux --arch x64 2>&1)
expect_in "rerun keeps actions" "$out" "1:1 chats only): status=echo kept"
out=$(bash "$sh_script" --dry-run --name keepact --owner CT-AAAA-0001 --actions none --os Linux --arch x64 2>&1)
expect_not "--actions none" "$out" "Actions ("

echo "== bash --fallback (spec 2026-11-12 F12)"
out=$(bash "$sh_script" --dry-run --name fb --owner CT-AAAA-0001 --provider claude-cli --fallback codex-cli --os Linux --arch x64 2>&1)
label="sh linux claude-cli + codex-cli"
expect_in "$label" "$out" "Provider chain: claude-cli -> codex-cli (the next one answers"
expect_in "$label" "$out" "(claude-cli -> codex-cli, systemd)"
expect_in "$label" "$out" "would check that claude starts the way the service starts it in the bubblewrap sandbox: env -i HOME=$HOME PATH=/usr/local/bin:/usr/bin:/bin $JAY_BOTS_DIR/fb/sandbox.sh --work $JAY_BOTS_DIR/fb/work/cli -- /usr/local/bin/claude --version"
expect_in "$label" "$out" "would check that codex starts the way the service starts it in the bubblewrap sandbox: env -i HOME=$HOME PATH=/usr/local/bin:/usr/bin:/bin $JAY_BOTS_DIR/fb/sandbox.sh --work $JAY_BOTS_DIR/fb/work/cli -- /usr/local/bin/codex --version"
expect_in "$label" "$out" "Using your own codex at /usr/local/bin/codex"
expect_in "$label" "$out" "claude and codex read-only; writable only $JAY_BOTS_DIR/fb/work and $JAY_BOTS_DIR/fb/login/<cli>; the bot folder itself is not visible)"
expect_in "$label" "$out" "would create $JAY_BOTS_DIR/fb/login/codex (700) as CODEX_HOME of codex"
expect_in "$label" "$out" "Isolation: claude and codex run in a bubblewrap sandbox"
expect_not "$label" "$out" "cli-"
# With actions: the same sandbox for every CLI of the chain and the actions.
out=$(bash "$sh_script" --dry-run --name fb --owner CT-AAAA-0001 --provider claude-cli --fallback codex-cli --rescue-hermes hermes-gateway --os Linux --arch x64 2>&1)
label="sh linux rescue claude-cli + codex-cli"
expect_not "$label" "$out" "cli-claude.sh"
expect_in "$label" "$out" "Isolation: claude, codex and actions run in a bubblewrap sandbox"
# An API fallback: its key is asked for like the primary's, never printed.
out=$(env -u OPENAI_API_KEY bash "$sh_script" --dry-run --name fb --owner CT-AAAA-0001 --provider anthropic --fallback ' OpenAI ' --os Linux --arch x64 2>&1)
label="sh anthropic + openai"
expect_in "$label" "$out" "Provider chain: anthropic -> openai"
expect_in "$label" "$out" "would ask for OPENAI_API_KEY for --fallback openai with a hidden prompt"
expect_not "$label" "$out" "would ask for ANTHROPIC_API_KEY"
for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
out=$(bash "$sh_script" --dry-run --name fb --owner CT-AAAA-0001 --provider openai --fallback anthropic,codex-cli --os Darwin --arch arm64 2>&1 || true)
label="sh macos openai + anthropic + codex-cli"
expect_in "$label" "$out" "Provider chain: openai -> anthropic -> codex-cli"
expect_not "$label" "$out" "would ask for"
expect_in "$label" "$out" "would check that codex starts the way the service starts it: env -i"
for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
# A CLI fallback is a model process too: a new macOS bot is refused.
expect_in "$label" "$out" "codex cannot be isolated from the bot's keys on macOS yet"
# Docker: an API fallback is fine, a CLI fallback is not.
out=$(bash "$sh_script" --dry-run --name fb --owner CT-AAAA-0001 --provider anthropic --fallback openai --docker --os Linux --arch x64 2>&1)
expect_in "sh docker anthropic + openai" "$out" "Provider chain: anthropic -> openai"
expect_in "sh docker anthropic + openai" "$out" "docker run -d --name jay-bot-fb"
# A rerun keeps the stored chain; 'none' removes it.
mkdir -p "$JAY_BOTS_DIR/keepfb"
printf "BOT_STORE_KEY='%s'\nLLM_FALLBACK='codex-cli'\n" "AAAA" > "$JAY_BOTS_DIR/keepfb/bot.env"
out=$(bash "$sh_script" --dry-run --name keepfb --owner CT-AAAA-0001 --os Linux --arch x64 2>&1)
expect_in "rerun keeps fallback" "$out" "Provider chain: anthropic -> codex-cli"
expect_in "rerun keeps fallback" "$out" "would check that codex starts"
out=$(bash "$sh_script" --dry-run --name keepfb --owner CT-AAAA-0001 --fallback none --os Linux --arch x64 2>&1)
expect_not "--fallback none" "$out" "Provider chain"
expect_not "--fallback none" "$out" "codex"

echo "== bash argument errors"
check_error() { # label needle args...
  local label=$1 needle=$2; shift 2
  set +e; out=$(bash "$sh_script" --dry-run "$@" 2>&1); rc=$?; set -e
  if [ "$rc" != 0 ]; then ok; else bad "$label: must fail"; fi
  expect_in "$label" "$out" "$needle"
}
check_error "no name" "--name is required" --owner CT-AAAA-0001
check_error "no owner" "--owner is required" --name x
check_error "bad owner" "is not a Jay handle" --name x --owner martin
check_error "bad provider" "--provider must be" --name x --owner CT-AAAA-0001 --provider gemini
check_error "http api" "--api must be an https" --name x --owner CT-AAAA-0001 --api http://example.com
check_error "symbol name" "at least one letter" --name '!!!' --owner CT-AAAA-0001
check_error "intel mac" "Intel Macs" --name x --owner CT-AAAA-0001 --os Darwin --arch x86_64
check_error "base url w/o model" "--model is required" --name x --owner CT-AAAA-0001 --provider openai --base-url http://localhost:11434/v1 --os Linux --arch x64
check_error "key as argument" "unknown argument" --name x --owner CT-AAAA-0001 --api-key sk-x
check_error "bad group replies" "--group-replies must be" --name x --owner CT-AAAA-0001 --group-replies all
check_error "group replies hermes" "not for --provider hermes" --name x --owner CT-AAAA-0001 --provider hermes --group-replies members

check_error "public + hermes" "--public-dm is not for --provider hermes" --name x --owner CT-AAAA-0001 --provider hermes --public-dm
check_error "public + rescue" "answers owners only; drop --public-dm" --name x --owner CT-AAAA-0001 --rescue-hermes h --public-dm
check_error "rescue + docker" "drop --docker" --name x --owner CT-AAAA-0001 --rescue-hermes hermes-gateway --docker --os Linux --arch x64
check_error "actions + hermes" "not for --provider hermes" --name x --owner CT-AAAA-0001 --provider hermes --actions 'a=b'
check_error "rescue + members" "answers owners only" --name x --owner CT-AAAA-0001 --rescue-hermes h --group-replies members
check_error "rescue bad name" "is not a systemd unit or launchd label" --name x --owner CT-AAAA-0001 --rescue-hermes 'h; rm -rf /'
check_error "log file w/o rescue" "--log-file is only for --rescue-hermes" --name x --owner CT-AAAA-0001 --log-file /tmp/x.log
check_error "relative log file" "absolute path" --name x --owner CT-AAAA-0001 --rescue-hermes h --log-file x.log
check_error "fallback unknown" "--fallback: 'gemini' is unknown" --name x --owner CT-AAAA-0001 --fallback gemini --os Linux --arch x64
check_error "fallback hermes id" "--fallback: 'hermes' is unknown" --name x --owner CT-AAAA-0001 --fallback hermes --os Linux --arch x64
check_error "fallback twice" "--fallback: openai is listed twice" --name x --owner CT-AAAA-0001 --fallback openai,openai --os Linux --arch x64
check_error "fallback = primary" "--fallback: claude-cli is already --provider" --name x --owner CT-AAAA-0001 --provider claude-cli --fallback codex-cli,claude-cli --os Linux --arch x64
check_error "fallback + hermes" "--fallback is not for --provider hermes" --name x --owner CT-AAAA-0001 --provider hermes --fallback anthropic
check_error "cli fallback + docker" "--fallback codex-cli needs your signed-in CLI" --name x --owner CT-AAAA-0001 --fallback codex-cli --docker --os Linux --arch x64
check_error "check-only w/o cli" "--check-only is for claude-cli or codex-cli" --name x --owner CT-AAAA-0001 --fallback openai --check-only --os Linux --arch x64
mkdir -p "$JAY_BOTS_DIR/badfb"
printf "BOT_STORE_KEY='%s'\nLLM_FALLBACK='codex-cli'\n" "AAAA" > "$JAY_BOTS_DIR/badfb/bot.env"
check_error "stored fallback = new primary" "(stored in $JAY_BOTS_DIR/badfb/bot.env" --name badfb --owner CT-AAAA-0001 --provider codex-cli --os Linux --arch x64
set +e; out=$(CODEX_BIN=/nonexistent/codex bash "$sh_script" --dry-run --name x --owner CT-AAAA-0001 --provider claude-cli --fallback codex-cli --os Linux --arch x64 2>&1); rc=$?; set -e
if [ "$rc" != 0 ]; then ok; else bad "missing fallback cli: must fail"; fi
expect_in "missing fallback cli" "$out" "CODEX_BIN=/nonexistent/codex is not an executable file (needed by --fallback codex-cli)"

echo "== bash --remove dry-run"
out=$(bash "$sh_script" --dry-run --remove --name "$name" --os Linux --arch x64 2>&1)
expect_in "remove" "$out" "systemctl --user disable --now jay-bot-pepa-s-test-bot.service"
expect_in "remove" "$out" "would ask before deleting the identity"
out=$(bash "$sh_script" --dry-run --remove --yes --name "$name" --os Darwin --arch arm64 2>&1)
expect_in "remove --yes" "$out" "rm -rf"
expect_in "remove --yes" "$out" "launchctl bootout"

echo "== bash rerun keeps the identity (dry-run reads the old settings)"
mkdir -p "$JAY_BOTS_DIR/keep"
printf "BOT_STORE_KEY='%s'\nLLM_MODEL='old-model'\n" "AAAA" > "$JAY_BOTS_DIR/keep/bot.env"
out=$(bash "$sh_script" --dry-run --name keep --owner CT-AAAA-0001 --os Linux --arch x64 2>&1)
expect_in "rerun" "$out" "keeps the existing BOT_STORE_KEY"
expect_not "rerun" "$out" "would generate BOT_STORE_KEY"

echo "== bash CLI interpreter on the service PATH (npm-style script CLI)"
# An npm CLI is `#!/usr/bin/env node`; node lives in a non-standard dir
# (nvm, a tarball). The service PATH must include that dir, or the bot
# fails with exit 127 on every message.
fk="$work/fake-cli"
mkdir -p "$fk/node-v99/bin" "$fk/npm/bin" "$fk/npm/lib/codex/bin" "$fk/asdf/bin" "$fk/shim/bin"
printf '#!/bin/sh\necho v99.0.0-fake\n' > "$fk/node-v99/bin/node"
printf '#!/usr/bin/env node\nconsole.log("codex-cli 0.0.0-fake")\n' > "$fk/npm/lib/codex/bin/codex.js"
ln -s ../lib/codex/bin/codex.js "$fk/npm/bin/codex"
# A CLI whose interpreter exists nowhere.
printf '#!/usr/bin/env -S jay-test-missing-node --no-warnings\n' > "$fk/npm/bin/codex-missing"
# An asdf-style node shim: found on the user's PATH, but it needs a helper
# that the service PATH does not have, so only the start check catches it.
printf '#!/usr/bin/env jay-test-asdf\n' > "$fk/shim/bin/node"
printf '#!/bin/sh\necho asdf\n' > "$fk/asdf/bin/jay-test-asdf"
chmod +x "$fk/node-v99/bin/node" "$fk/npm/lib/codex/bin/codex.js" "$fk/npm/bin/codex-missing" "$fk/shim/bin/node" "$fk/asdf/bin/jay-test-asdf"
svc="PATH=$fk/node-v99/bin:$fk/npm/bin:/usr/local/bin:/usr/bin:/bin"
# The macOS run uses an existing (old) bot: a new one would be refused.
mkdir -p "$JAY_BOTS_DIR/npmmac/data"
printf 'x' > "$JAY_BOTS_DIR/npmmac/data/bot.store"
for target in linux macos; do
  label="sh $target codex-cli npm"
  bname=npm
  case "$target" in linux) plat=(--os Linux --arch x64) ;; macos) plat=(--os Darwin --arch arm64); bname=npmmac ;; esac
  set +e
  out=$(PATH="$fk/node-v99/bin:$PATH" CODEX_BIN="$fk/npm/bin/codex" bash "$sh_script" --dry-run --name "$bname" --owner CT-AAAA-0001 --provider codex-cli "${plat[@]}" 2>&1)
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; continue; fi
  expect_in "$label" "$out" "service $svc (includes the dir of node"
  case "$target" in
    linux)
      expect_in "$label" "$out" "run.sh (loads the settings, starts app/bin/llm_bridge, logs to $JAY_BOTS_DIR/npm/bot.log, $svc)"
      # One interpreter detection feeds both the PATH and the sandbox: the
      # check runs the CLI inside the sandbox with the service PATH.
      expect_in "$label" "$out" "would check that codex starts the way the service starts it in the bubblewrap sandbox: env -i HOME=$HOME $svc $JAY_BOTS_DIR/npm/sandbox.sh --work $JAY_BOTS_DIR/npm/work/cli -- $fk/npm/bin/codex --version"
      expect_in "$label" "$out" "sandbox.sh (bubblewrap for each CLI and action: empty root, system folders read-only, codex read-only, node read-only; writable only $JAY_BOTS_DIR/npm/work and $JAY_BOTS_DIR/npm/login/<cli>" ;;
    macos)
      expect_in "$label" "$out" "would check that codex starts the way the service starts it: env -i HOME=$HOME $svc $fk/npm/bin/codex --version"
      expect_not "$label" "$out" "sandbox.sh"
      expect_in "$label" "$out" "WARNING: this existing bot keeps running UNISOLATED"
      expect_in "$label" "$out" "cz.zcloud.jay-bot-npmmac.plist (RunAtLoad, KeepAlive on failure, $svc)" ;;
  esac
done
# The real start check (--check-only changes nothing) with that PATH.
set +e
out=$(env -i HOME="$work" PATH="$fk/node-v99/bin:/usr/bin:/bin" CODEX_BIN="$fk/npm/bin/codex" JAY_BOTS_DIR="$JAY_BOTS_DIR" \
  bash "$sh_script" --check-only --name npm --owner CT-AAAA-0001 --provider codex-cli --os Linux --arch x64 2>&1)
rc=$?
set -e
if [ "$rc" = 0 ]; then ok; else bad "check-only npm: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
expect_in "check-only npm" "$out" "Checked: codex starts with the bot service PATH ($fk/node-v99/bin:$fk/npm/bin:"
expect_not "check-only npm" "$out" "would download"
# Interpreter missing on the installing user's PATH: die before anything.
set +e
out=$(CODEX_BIN="$fk/npm/bin/codex-missing" bash "$sh_script" --dry-run --name npm --owner CT-AAAA-0001 --provider codex-cli --os Linux --arch x64 2>&1)
rc=$?
set -e
if [ "$rc" != 0 ]; then ok; else bad "missing interpreter: must fail"; fi
expect_in "missing interpreter" "$out" "is a script that runs 'jay-test-missing-node'"
expect_in "missing interpreter" "$out" "is not on your PATH"
expect_not "missing interpreter" "$out" "would download"
# Interpreter found, but it cannot start with the service PATH.
set +e
out=$(env -i HOME="$work" PATH="$fk/shim/bin:$fk/asdf/bin:/usr/bin:/bin" CODEX_BIN="$fk/npm/bin/codex" JAY_BOTS_DIR="$JAY_BOTS_DIR" \
  bash "$sh_script" --name npm --owner CT-AAAA-0001 --provider codex-cli --os Linux --arch x64 2>&1)
rc=$?
set -e
if [ "$rc" != 0 ]; then ok; else bad "start check: must fail"; fi
expect_in "start check" "$out" "node (or something it needs) is not found in the bot service PATH ($fk/shim/bin:$fk/npm/bin:/usr/local/bin:/usr/bin:/bin)"
expect_in "start check" "$out" "exit 127"
expect_not "start check" "$out" "Downloading"
if [ -e "$JAY_BOTS_DIR/npm" ]; then bad "start check: wrote $JAY_BOTS_DIR/npm"; else ok; fi

echo "== bash start check inside the bubblewrap sandbox (bot-access A7 + B6b)"
# The install-time check runs the CLI the way the service will: inside the
# sandbox, with the service PATH. node lives in the home folder (like
# ~/.hermes/tools/node-*): the sandbox must still find it, but neither the
# rest of the home folder nor the folders around node may be visible.
if command -v bwrap > /dev/null 2>&1 && bwrap --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
  --symlink usr/lib64 /lib64 --unshare-user --die-with-parent /usr/bin/true > /dev/null 2>&1; then
  mkdir -p "$fk/hidden/node-sbx/bin"
  printf 'top secret\n' > "$work/secret.txt"
  # shellcheck disable=SC2016 # expanded by the fake node, inside the sandbox
  printf '#!/bin/sh\nfor p in "$HOME/secret.txt" "%s"; do if [ -e "$p" ]; then echo "VISIBLE $p"; exit 3; fi; done\necho v99.0.0-sandboxed\n' "$fk/hidden" > "$fk/hidden/node-sbx/bin/node"
  chmod +x "$fk/hidden/node-sbx/bin/node"
  set +e
  out=$(env -i HOME="$work" PATH="$fk/hidden/node-sbx/bin:/usr/bin:/bin" CODEX_BIN="$fk/npm/bin/codex" JAY_BOTS_DIR="$JAY_BOTS_DIR" \
    bash "$sh_script" --check-only --name npm --owner CT-AAAA-0001 --provider codex-cli --os Linux --arch x64 2>&1)
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then ok; else bad "sandboxed check: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_in "sandboxed check" "$out" "Checked: codex starts with the bot service PATH ($fk/hidden/node-sbx/bin:$fk/npm/bin:/usr/local/bin:/usr/bin:/bin) in the bubblewrap sandbox."
  expect_not "sandboxed check" "$out" "VISIBLE"
  # The same interpreter outside the sandbox sees the files: the test is real.
  if HOME="$work" "$fk/hidden/node-sbx/bin/node" > /dev/null 2>&1; then bad "sandboxed check: fake node must see the files outside the sandbox"; else ok; fi
  if [ -e "$JAY_BOTS_DIR/npm" ]; then bad "sandboxed check: wrote $JAY_BOTS_DIR/npm"; else ok; fi

  echo "== bash two CLIs in one sandbox: claude + --fallback codex-cli (spec 2026-11-12 F12)"
  # Fake claude (Claude Code layout under ~/.local) and fake codex (npm
  # layout), both `#!/usr/bin/env node`; node lives in a hidden folder of the
  # home and runs the script with sh. Each CLI fails when it can see the
  # rest of the home (a secret, a ~/.hermes-like folder, node's real folder)
  # or when its own login is missing.
  two="$work/two"
  mkdir -p "$work/hidden/node-two/bin" "$work/.local/share/claude/versions/9.9.9" "$work/.local/bin" \
    "$work/npm2/lib/node_modules/@openai/codex/bin" "$work/npm2/bin" "$work/.hermes" "$work/.claude" "$work/.codex" "$two/sys"
  printf 'token\n' > "$work/.hermes/.env"
  printf '{}\n' > "$work/.claude.json"
  printf '#!/bin/sh\nexec /bin/sh "$@"\n' > "$work/hidden/node-two/bin/node"
  # shellcheck disable=SC2016 # expanded by the fake CLI, inside the sandbox
  for c in claude codex; do
    login='${CLAUDE_CONFIG_DIR:-}'
    [ "$c" = codex ] && login='${CODEX_HOME:-}'
    # Fails when it sees the home (also the user's own ~/.claude and
    # ~/.codex, K9) or when the bot named a login folder it cannot write.
    printf '#!/usr/bin/env node\nfor p in "$HOME/secret.txt" "$HOME/.hermes" "$HOME/hidden" "$HOME/.claude" "$HOME/.codex"; do if [ -e "$p" ]; then echo "VISIBLE $p"; exit 3; fi; done\nl="%s"; if [ -n "$l" ] && ! : > "$l/probe"; then echo "NO LOGIN $l"; exit 4; fi\necho "%s 9.9.9-fake"\n' "$login" "$c" > "$two/$c"
  done
  mv "$two/claude" "$work/.local/share/claude/versions/9.9.9/claude"
  ln -s ../share/claude/versions/9.9.9/claude "$work/.local/bin/claude"
  mv "$two/codex" "$work/npm2/lib/node_modules/@openai/codex/bin/codex.js"
  ln -s ../lib/node_modules/@openai/codex/bin/codex.js "$work/npm2/bin/codex"
  chmod +x "$work/hidden/node-two/bin/node" "$work/.local/share/claude/versions/9.9.9/claude" "$work/npm2/lib/node_modules/@openai/codex/bin/codex.js"
  two_env=(env -i HOME="$work" PATH="$two/sys:$work/hidden/node-two/bin:/usr/bin:/bin" CLAUDE_BIN="$work/.local/bin/claude"
    CODEX_BIN="$work/npm2/bin/codex" JAY_BOTS_DIR="$JAY_BOTS_DIR" JAY_BOT_BUNDLE_BASE="file://$two/bundle")
  set +e
  out=$("${two_env[@]}" bash "$sh_script" --check-only --name two --owner CT-AAAA-0001 --provider claude-cli --fallback codex-cli --os Linux --arch x64 2>&1)
  rc=$?
  set -e
  label="two-CLI check"
  if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_in "$label" "$out" "Checked: claude starts with the bot service PATH ($work/hidden/node-two/bin:$work/.local/bin:$work/npm2/bin:/usr/local/bin:/usr/bin:/bin) in the bubblewrap sandbox."
  expect_in "$label" "$out" "Checked: codex starts with the bot service PATH"
  expect_not "$label" "$out" "VISIBLE"
  # The same CLIs outside the sandbox see the files: the test is real.
  if PATH="$work/hidden/node-two/bin:$PATH" HOME="$work" "$work/npm2/bin/codex" > /dev/null 2>&1; then bad "$label: fake codex must see the files outside the sandbox"; else ok; fi
  # A whole (fake) install, without systemd and without the network: a
  # fake bundle served from a file:// URL whose "bridge" starts both CLIs
  # the way llm_bridge does (CLAUDE_BIN, CODEX_BIN from bot.env) and logs
  # what they printed. systemctl is a fake that fails, so the script uses
  # its background mode and never touches the real user services.
  printf '#!/bin/sh\necho "systemctl $*" >> "%s/systemctl.calls"\nexit 1\n' "$two" > "$two/sys/systemctl"
  chmod +x "$two/sys/systemctl"
  mkdir -p "$two/bundle-src/bin"
  # shellcheck disable=SC2016 # expanded by the fake bridge
  # It mimics llm_bridge's launcher (key isolation K4): every CLI through
  # $SANDBOX_SCRIPT with the work folder and its own login folder.
  printf '#!/bin/sh\nfor v in CLAUDE_BIN:claude:CLAUDE_CONFIG_DIR CODEX_BIN:codex:CODEX_HOME; do IFS=: read -r var cli lv <<E\n$v\nE\neval "b=\\${$var:-}"; l="$JAY_BOT_DIR/login/$cli"; if o=$(env "$lv=$l" "$SANDBOX_SCRIPT" --work "$JAY_BOT_DIR/work/cli" --rw "$l" -- "$b" --version 2>&1); then echo "0 $var ok $o"; else echo "0 $var FAILED $(printf %%s "$o" | tr "\\n" " ")"; fi; done\nif [ -e "$HOME/secret.txt" ]; then echo "0 bridge sees the home"; else echo "0 bridge in the sandbox"; fi\necho "0 Connected. CT-TEST-0001"\n' > "$two/bundle-src/bin/llm_bridge"
  mkdir -p "$two/bundle"
  for a in x64 arm64; do (cd "$two/bundle-src" && python3 -m zipfile -c "$two/bundle/jay-llm-bridge-linux-$a.zip" bin); done
  (cd "$two/bundle" && sha256sum -- *.zip > SHA256SUMS)
  for variant in plain rescue; do
    label="two-CLI install $variant"
    extra=()
    [ "$variant" = rescue ] && extra=(--actions 'status=true')
    set +e
    out=$("${two_env[@]}" bash "$sh_script" --name "two-$variant" --owner CT-AAAA-0001 --provider claude-cli --fallback codex-cli ${extra[@]+"${extra[@]}"} 2>&1)
    rc=$?
    set -e
    d="$JAY_BOTS_DIR/two-$variant"
    if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; continue; fi
    expect_in "$label" "$out" "No user systemd here"
    expect_in "$label" "$out" "Handle: CT-TEST-0001"
    for _ in $(seq 1 20); do grep -q Connected "$d/bot.log" 2> /dev/null && break; sleep 0.5; done
    log=$(cat "$d/bot.log" 2> /dev/null || true)
    expect_in "$label" "$log" "CLAUDE_BIN ok claude 9.9.9-fake"
    expect_in "$label" "$log" "CODEX_BIN ok codex 9.9.9-fake"
    expect_not "$label" "$log" "VISIBLE"
    settings=$(cat "$d/bot.env")
    expect_in "$label" "$settings" "LLM_FALLBACK='codex-cli'"
    # 3.1: the bridge always runs outside the sandbox; the CLIs inside.
    expect_in "$label" "$log" "bridge sees the home"
    expect_in "$label" "$settings" "CLAUDE_BIN='$work/.local/bin/claude'"
    expect_in "$label" "$settings" "CODEX_BIN='$work/npm2/bin/codex'"
    expect_in "$label" "$settings" "ISOLATION_BACKEND='bwrap'"
    expect_in "$label" "$settings" "SANDBOX_SCRIPT='$d/sandbox.sh'"
    expect_in "$label" "$settings" "BOT_STORE_KEY_FILE='$d/state/bot.key'"
    expect_in "$label" "$settings" "BOT_STORE_PATH='$d/state/bot.store'"
    expect_not "$label" "$settings" "BOT_STORE_KEY="
    if [ -e "$d/cli-claude.sh" ] || [ -e "$d/cli-codex.sh" ]; then bad "$label: no cli-*.sh wrappers any more"; else ok; fi
    if [ "$(stat -c %a "$d/state")" = 700 ] && [ "$(stat -c %a "$d/state/bot.key")" = 600 ]; then ok; else bad "$label: state/ 700 and bot.key 600"; fi
    if [ -d "$d/login/claude" ] && [ -d "$d/login/codex" ] && [ -d "$d/work" ]; then ok; else bad "$label: login/claude, login/codex and work/ must exist"; fi
    # Nothing of the home or of the bot folder is visible in the sandbox.
    # shellcheck disable=SC2016 # expanded inside the sandbox
    if HOME="$work" "$d/sandbox.sh" /bin/sh -c 'ls -a "$HOME/.hermes" "$HOME/secret.txt" "$HOME/hidden" "$HOME/.claude"' > /dev/null 2>&1; then bad "$label: sandbox shows the home"; else ok; fi
    if HOME="$work" "$d/sandbox.sh" -- /bin/sh -c "ls -a '$d/state' || cat '$d/bot.env' || ls -a '$d'" > /dev/null 2>&1; then bad "$label: sandbox shows the bot folder"; else ok; fi
    if grep -qE -- "--ro-bind / /|--bind $d " "$d/sandbox.sh"; then bad "$label: sandbox.sh binds / or the bot folder"; else ok; fi
    # shellcheck disable=SC2016 # expanded inside the sandbox
    if HOME="$work" "$d/sandbox.sh" --rw "$d/login/claude" -- /bin/sh -c ': > "$0/t" && rm "$0/t"' "$d/login/claude"; then ok; else bad "$label: the login folder must be writable"; fi
  done
  echo "== bash migration of the old data/ layout (arch-key-isolation K3, AC-D4)"
  # An old install: store in data/, key and API key in bot.env. A rerun
  # moves data/ to state/ unchanged (same identity) and the secrets into
  # files; bot.env then holds no secret.
  mig="$JAY_BOTS_DIR/mig"
  mkdir -p "$mig/data"
  head -c 64 /dev/urandom > "$mig/data/bot.store"
  printf 'sessions' > "$mig/data/bot.store.sqlite"
  old_sum=$(sha256sum < "$mig/data/bot.store")
  printf "BOT_STORE_KEY='%s'\nLLM_PROVIDER='anthropic'\nANTHROPIC_API_KEY='%s'\nLLM_MODEL='old-model'\n" \
    "MIGRATIONKEY0000000000000000000000000000000=" "$ANTHROPIC_API_KEY" > "$mig/bot.env"
  set +e
  out=$(env -u ANTHROPIC_API_KEY "${two_env[@]}" bash "$sh_script" --name mig --owner CT-AAAA-0001 2>&1)
  rc=$?
  set -e
  label="migration"
  if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_in "$label" "$out" "Moved $mig/data to $mig/state (same identity)."
  if [ ! -e "$mig/data" ] && [ "$(sha256sum < "$mig/state/bot.store")" = "$old_sum" ]; then ok; else bad "$label: store must move unchanged"; fi
  if [ "$(cat "$mig/state/bot.key")" = "MIGRATIONKEY0000000000000000000000000000000=" ]; then ok; else bad "$label: key must move to state/bot.key"; fi
  settings=$(cat "$mig/bot.env")
  expect_not "$label" "$settings" "MIGRATIONKEY"
  expect_not "$label" "$settings" "LEAKCHECK"
  expect_in "$label" "$settings" "LLM_API_KEY_FILE='$mig/state/provider.key'"
  expect_in "$label" "$settings" "LLM_MODEL='old-model'"
  if grep -q LEAKCHECK-1 "$mig/state/provider.key"; then ok; else bad "$label: API key must move to state/provider.key"; fi
  for secret in LEAKCHECK-1 MIGRATIONKEY; do expect_not "$label" "$out" "$secret"; done
  # A rerun keeps everything (reads the key back from state/).
  set +e
  out=$(env -u ANTHROPIC_API_KEY "${two_env[@]}" bash "$sh_script" --name mig --owner CT-AAAA-0001 2>&1)
  rc=$?
  set -e
  if [ "$rc" = 0 ] && [ "$(cat "$mig/state/bot.key")" = "MIGRATIONKEY0000000000000000000000000000000=" ]; then ok; else bad "migration rerun: exit $rc or key changed"; fi

  calls=$(cat "$two/systemctl.calls" 2> /dev/null || true)
  expect_not "two-CLI install: only the detection called systemctl" "$calls" "restart"
  expect_not "two-CLI install: only the detection called systemctl" "$calls" "enable"
else
  echo "   skipped: bubblewrap is not usable on this machine"
fi

if [ "${SKIP_PWSH:-0}" = 1 ]; then
  echo "== PowerShell skipped (SKIP_PWSH=1)"
else
  echo "== PowerShell parse"
  if pwsh -NoProfile -Command "
      \$errors = \$null
      [System.Management.Automation.Language.Parser]::ParseFile('$ps_script', [ref]\$null, [ref]\$errors) | Out-Null
      if (\$errors) { \$errors | ForEach-Object { Write-Host \$_ }; exit 1 }
      if (Get-Module -ListAvailable PSScriptAnalyzer) {
        \$issues = Invoke-ScriptAnalyzer -Path '$ps_script' -Severity Error,Warning -ExcludeRule PSAvoidUsingWriteHost,PSUseShouldProcessForStateChangingFunctions,PSAvoidUsingConvertToSecureStringWithPlainText
        if (\$issues) { \$issues | Format-Table -AutoSize | Out-String | Write-Host; exit 1 }
        Write-Host 'PSScriptAnalyzer: no errors or warnings'
      } else { Write-Host 'PSScriptAnalyzer not installed: parse only' }
    "; then ok; else bad "PowerShell parse/analyzer"; fi

  echo "== PowerShell dry-run matrix"
  # Spec arch-key-isolation 3.3: a NEW bot with a CLI provider or actions is
  # refused on Windows until the model account is verified, so the existing
  # CLI cases below run as reruns of existing bots (an old data\ store).
  for s in pepa-s-test-bot x rescue pub fb npm keeppubps; do
    mkdir -p "$JAY_BOTS_DIR/$s/data"
    : > "$JAY_BOTS_DIR/$s/data/bot.store"
  done
  for provider in anthropic openai claude-cli codex-cli hermes; do
    label="ps1 $provider"
    set +e
    out=$(USERPROFILE="$work/profile" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Name 'Pepa''s \"test\" bot' -Owner 'ct-aaaa-0001, CT-BBBB-0002' -Provider $provider -Api https://api.example.invalid/ -Arch AMD64" 2>&1)
    rc=$?
    set -e
    if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; continue; fi
    bridge=llm-bridge
    [ "$provider" = hermes ] && bridge=hermes-bridge
    expect_in "$label" "$out" "jay-$bridge-windows-x64.zip"
    expect_in "$label" "$out" "Scheduled Task 'Jay bot pepa-s-test-bot'"
    expect_in "$label" "$out" "CT-AAAA-0001,CT-BBBB-0002"
    for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
  done
  set +e
  out=$(USERPROFILE="$work/profile" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Name x -Owner martin -Arch AMD64" 2>&1)
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then ok; else bad "ps1 bad owner must fail"; fi
  expect_in "ps1 bad owner" "$out" "is not a Jay handle"
  out=$(USERPROFILE="$work/profile" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Name x -Owner CT-AAAA-0001 -Provider codex-cli -GroupReplies members -Arch AMD64" 2>&1)
  expect_in "ps1 codex members" "$out" "no sandbox on Windows"
  out=$(USERPROFILE="$work/profile" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Remove -Name x -Arch AMD64" 2>&1)
  expect_in "ps1 remove" "$out" "would unregister the Scheduled Task 'Jay bot x'"

  echo "== PowerShell key isolation (spec arch-key-isolation 3.3; configuration only, not verification)"
  ps_iso() { USERPROFILE="$work/profile" CLAUDE_BIN="$fk/win-claude/claude.exe" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Owner CT-AAAA-0001 -Arch AMD64 $1" 2>&1; }
  mkdir -p "$fk/win-claude" "$work/profile/AppData/Roaming/npm"
  printf 'MZ' > "$fk/win-claude/claude.exe"
  for args in "-Name newcli -Provider claude-cli" "-Name newact -Provider anthropic -Actions 'ping=ping.exe -n 1 127.0.0.1'"; do
    set +e; out=$(ps_iso "$args"); rc=$?; set -e
    if [ "$rc" != 0 ]; then ok; else bad "ps1 new isolated bot ($args) must be refused"; fi
    expect_in "ps1 refuse new ($args)" "$out" "cannot be isolated from the bot's keys on Windows yet"
    expect_not "ps1 refuse new ($args)" "$out" "would download"
  done
  if [ ! -e "$JAY_BOTS_DIR/newcli" ]; then ok; else bad "ps1 refused bot left a folder"; fi
  # Hermes (spec 2.2): a NEW bot next to a local Hermes is refused (no
  # verified separation on Windows); a remote Hermes is fine; K2 key files.
  set +e; out=$(ps_iso "-Name newherm -Provider hermes"); rc=$?; set -e
  if [ "$rc" != 0 ]; then ok; else bad "ps1 new local-Hermes bot must be refused"; fi
  expect_in "ps1 new local hermes" "$out" "cannot be separated from it yet"
  set +e; out=$(ps_iso "-Name remherm -Provider hermes -HermesUrl https://hermes.example.invalid:8642"); rc=$?; set -e
  if [ "$rc" = 0 ]; then ok; else bad "ps1 remote hermes: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_not "ps1 remote hermes" "$out" "UNISOLATED"
  expect_not "ps1 remote hermes" "$out" "LEAKCHECK-3"
  out=$(ps_iso "-Name pepa-s-test-bot -Provider claude-cli")
  expect_in "ps1 existing CLI bot" "$out" "WARNING: this bot runs UNISOLATED: a CLI provider (claude) can read the bot's keys"
  expect_in "ps1 existing CLI bot" "$out" "would move $JAY_BOTS_DIR/pepa-s-test-bot/data to $JAY_BOTS_DIR/pepa-s-test-bot/state (same identity)"
  expect_in "ps1 existing CLI bot" "$out" "bot.key (only you, values hidden); no secret in"
  expect_not "ps1 existing CLI bot" "$out" "would create the local account"
  set +e; out=$(ps_iso "-Name isoapi -Provider anthropic -IsolationOnly"); rc=$?; set -e
  if [ "$rc" != 0 ]; then ok; else bad "ps1 -IsolationOnly without a model process must fail"; fi
  expect_in "ps1 -IsolationOnly api" "$out" "-IsolationOnly needs a CLI provider"
  set +e; out=$(ps_iso "-Name iso -Provider claude-cli -IsolationOnly"); rc=$?; set -e
  label="ps1 -IsolationOnly claude-cli"
  if [ "$rc" = 0 ]; then ok; else bad "$label: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  for needle in \
    "Setting up the key isolation of bot 'iso'" \
    "would set the ACL of $JAY_BOTS_DIR/iso (you and SYSTEM only) and of $JAY_BOTS_DIR/iso/state (only you)" \
    "would create the local account jaymodel_iso (administrator rights, one prompt)" \
    "would write $JAY_BOTS_DIR/iso/state/model.pwd (its random password, DPAPI-protected for you)" \
    "would deny jaymodel_iso all access to $JAY_BOTS_DIR/iso/state, $JAY_BOTS_DIR/iso/bot.env.json and $JAY_BOTS_DIR/iso/run.ps1" \
    "would grant jaymodel_iso Modify on $JAY_BOTS_DIR/iso/work" \
    "would grant jaymodel_iso Modify on $JAY_BOTS_DIR/iso/login/claude (its own claude login, K9)" \
    "ISOLATION_BACKEND=windows-user MODEL_USER=jaymodel_iso"; do
    expect_in "$label" "$out" "$needle"
  done
  expect_not "$label" "$out" "would register the Scheduled Task"
  expect_not "$label" "$out" "would grant jaymodel_iso read on $fk"
  for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
  # A CLI inside the user's profile gets a read grant; the name of a long
  # slug is cut to the 20 characters of a local account.
  mkdir -p "$work/profile/AppData/Roaming/npm"
  printf 'MZ' > "$work/profile/AppData/Roaming/npm/claude.exe"
  out=$(USERPROFILE="$work/profile" CLAUDE_BIN="$work/profile/AppData/Roaming/npm/claude.exe" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Owner CT-AAAA-0001 -Arch AMD64 -Name 'A very long bot name for isolation' -Provider claude-cli -IsolationOnly" 2>&1)
  label="ps1 isolation profile CLI"
  expect_in "$label" "$out" "would grant jaymodel_a-very_"
  expect_in "$label" "$out" "read on $work/profile/AppData/Roaming/npm"
  acct=$(printf '%s\n' "$out" | sed -n 's/.*MODEL_USER=\(jaymodel_[^ ]*\).*/\1/p' | head -n 1)
  if [ -n "$acct" ] && [ "${#acct}" -le 20 ]; then ok; else bad "$label: account name '$acct' longer than 20"; fi
  mkdir -p "$JAY_BOTS_DIR/rmiso"
  printf '{"BOT_STORE_KEY":"AAAA","MODEL_USER":"jaymodel_rmiso","SANDBOX_RO_PATHS":"C:/Users/m/AppData/Roaming/npm"}' > "$JAY_BOTS_DIR/rmiso/bot.env.json"
  out=$(USERPROFILE="$work/profile" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Remove -Yes -Name rmiso -Arch AMD64" 2>&1)
  expect_in "ps1 remove isolated" "$out" "would remove the grant of jaymodel_rmiso on C:/Users/m/AppData/Roaming/npm"
  expect_in "ps1 remove isolated" "$out" "would remove the local account jaymodel_rmiso (administrator rights)"

  echo "== PowerShell actions and Hermes rescue presets (spec 2026-11-12 A5)"
  ps_run() { USERPROFILE="$work/profile" pwsh -NoProfile -Command "& '$ps_script' -DryRun -Owner CT-AAAA-0001 -Arch AMD64 $1" 2>&1; }
  out=$(ps_run "-Name rescue -Provider claude-cli -RescueHermes 'Hermes Gateway'")
  label="ps1 rescue task"
  expect_in "$label" "$out" "Actions (run by the bot for its owners in 1:1 chats only): status=schtasks.exe /query /tn \"Hermes Gateway\" /v /fo list; restart=powershell.exe -NoProfile -NonInteractive -Command \"schtasks.exe /end /tn 'Hermes Gateway'; schtasks.exe /run /tn 'Hermes Gateway'\""
  expect_in "$label" "$out" "group replies: owners"
  out=$(ps_run "-Name rescue -Provider codex-cli -RescueHermes hermes -RescueKind service -LogFile 'C:\\Users\\m\\.hermes\\logs\\gateway.log' -Actions 'ping=ping.exe -n 1 127.0.0.1'")
  label="ps1 rescue service"
  expect_in "$label" "$out" "status=sc.exe query \"hermes\"; restart=powershell.exe -NoProfile -NonInteractive -Command \"Restart-Service -Name 'hermes'\"; logs=powershell.exe -NoProfile -NonInteractive -Command \"Get-Content -Tail 200 -LiteralPath 'C:\\Users\\m\\.hermes\\logs\\gateway.log'\"; ping=ping.exe -n 1 127.0.0.1"
  for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
  ps_error() { # label needle args
    set +e; out=$(ps_run "$3"); rc=$?; set -e
    if [ "$rc" != 0 ]; then ok; else bad "$1: must fail"; fi
    expect_in "$1" "$out" "$2"
  }
  ps_error "ps1 rescue hermes provider" "not for -Provider hermes" "-Name x -Provider hermes -RescueHermes h"
  ps_error "ps1 rescue members" "answers owners only" "-Name x -RescueHermes h -GroupReplies members"
  ps_error "ps1 rescue bad name" "is not a Scheduled Task or service name" "-Name x -RescueHermes \"h'; x\""
  ps_error "ps1 log file w/o rescue" "-LogFile is only for -RescueHermes" "-Name x -LogFile C:\\x.log"

  echo "== PowerShell -PublicDm (spec 2026-11-27-bot-public-dm)"
  out=$(ps_run "-Name pub -Provider anthropic -PublicDm")
  label="ps1 public anthropic"
  expect_in "$label" "$out" "Public 1:1: on (anyone can write to the bot; per stranger 20/h, all strangers 200/day, other bots 5/h"
  expect_in "$label" "$out" "WARNING: every stranger's message is answered from YOUR key or plan"
  expect_not "$label" "$out" "personal subscription"
  for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
  out=$(ps_run "-Name pub -Provider anthropic")
  expect_not "ps1 public default off" "$out" "Public 1:1"
  out=$(ps_run "-Name pub -Provider codex-cli -PublicDm")
  label="ps1 public codex-cli"
  expect_in "$label" "$out" "WARNING: anyone who writes to it can make this bot run your codex, and there is no sandbox on Windows."
  expect_in "$label" "$out" "or use -GroupReplies owners and -PublicDm:\$false"
  expect_in "$label" "$out" "WARNING: codex uses your personal subscription"
  ps_error "ps1 public hermes" "-PublicDm is not for -Provider hermes" "-Name x -Provider hermes -PublicDm"
  ps_error "ps1 public rescue" "answers owners only; drop -PublicDm" "-Name x -RescueHermes h -PublicDm"
  mkdir -p "$JAY_BOTS_DIR/keeppubps"
  printf '{"BOT_STORE_KEY":"AAAA","PUBLIC_DM":"on"}' > "$JAY_BOTS_DIR/keeppubps/bot.env.json"
  out=$(ps_run "-Name keeppubps")
  expect_in "ps1 rerun keeps public" "$out" "Public 1:1: on"
  out=$(ps_run "-Name keeppubps -PublicDm:\$false")
  expect_not "ps1 -PublicDm:\$false" "$out" "Public 1:1"
  out=$(ps_run "-Name keeppubps -RescueHermes h")
  expect_not "ps1 rescue drops stored public" "$out" "Public 1:1"

  echo "== PowerShell -Fallback (spec 2026-11-12 F12)"
  out=$(ps_run "-Name fb -Provider claude-cli -Fallback codex-cli")
  label="ps1 claude-cli + codex-cli"
  expect_in "$label" "$out" "Provider chain: claude-cli -> codex-cli (the next one answers"
  expect_in "$label" "$out" "(claude-cli -> codex-cli, Scheduled Task)"
  expect_in "$label" "$out" "would check that claude starts the way the bot starts it"
  expect_in "$label" "$out" "would check that codex starts the way the bot starts it"
  expect_in "$label" "$out" "Using your own codex at"
  out=$(unset OPENAI_API_KEY; ps_run "-Name fb -Provider anthropic -Fallback ' OpenAI '")
  label="ps1 anthropic + openai"
  expect_in "$label" "$out" "Provider chain: anthropic -> openai"
  expect_in "$label" "$out" "would ask for OPENAI_API_KEY for -Fallback openai with a hidden prompt"
  expect_not "$label" "$out" "would ask for ANTHROPIC_API_KEY"
  for secret in LEAKCHECK-1 LEAKCHECK-2 LEAKCHECK-3; do expect_not "$label" "$out" "$secret"; done
  ps_error "ps1 fallback unknown" "-Fallback: 'gemini' is unknown" "-Name x -Fallback gemini"
  ps_error "ps1 fallback twice" "-Fallback: codex-cli is listed twice" "-Name x -Fallback codex-cli,codex-cli"
  out=$(ps_run "-Name fb -Fallback 'openai, codex-cli'")
  expect_in "ps1 quoted list" "$out" "Provider chain: anthropic -> openai -> codex-cli"
  ps_error "ps1 fallback = primary" "-Fallback: codex-cli is already -Provider" "-Name x -Provider codex-cli -Fallback codex-cli"
  ps_error "ps1 fallback + hermes" "-Fallback is not for -Provider hermes" "-Name x -Provider hermes -Fallback anthropic"
  mkdir -p "$JAY_BOTS_DIR/keepfbps"
  printf '{"BOT_STORE_KEY":"AAAA","LLM_FALLBACK":"openai"}' > "$JAY_BOTS_DIR/keepfbps/bot.env.json"
  out=$(ps_run "-Name keepfbps")
  expect_in "ps1 rerun keeps fallback" "$out" "Provider chain: anthropic -> openai"
  out=$(ps_run "-Name keepfbps -Fallback none")
  expect_not "ps1 -Fallback none" "$out" "Provider chain"

  echo "== PowerShell CLI interpreter (npm .cmd shim needs node)"
  mkdir -p "$fk/win-npm" "$fk/win-node"
  printf '@ECHO off\r\nSET "_prog=node"\r\n"%%_prog%%" "%%dp0%%\\node_modules\\@openai\\codex\\bin\\codex.js" %%*\r\n' > "$fk/win-npm/codex.cmd"
  printf '#!/bin/sh\necho v99.0.0-fake\n' > "$fk/win-node/node"
  chmod +x "$fk/win-node/node"
  set +e
  out=$(CODEX_BIN="$fk/win-npm/codex.cmd" USERPROFILE="$work/profile" pwsh -NoProfile -Command "\$env:PATH = '$fk/win-node' + [IO.Path]::PathSeparator + \$env:PATH; & '$ps_script' -DryRun -Name npm -Owner CT-AAAA-0001 -Provider codex-cli -Arch AMD64" 2>&1)
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then ok; else bad "ps1 npm shim: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
  expect_in "ps1 npm shim" "$out" "service PATH=$fk/win-node:$fk/win-npm:"
  expect_in "ps1 npm shim" "$out" "includes the folder of node"
  expect_in "ps1 npm shim" "$out" "PATH starts with $fk/win-node:$fk/win-npm"
  set +e
  # Hermetic: a hosted runner has a real node on its PATH, so hide it.
  mkdir -p "$fk/empty"
  out=$(CODEX_BIN="$fk/win-npm/codex.cmd" USERPROFILE="$work/profile" pwsh -NoProfile -Command "\$env:PATH = '$fk/empty'; & '$ps_script' -DryRun -Name npm -Owner CT-AAAA-0001 -Provider codex-cli -Arch AMD64" 2>&1)
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then ok; else bad "ps1 missing node: must fail"; fi
  expect_in "ps1 missing node" "$out" "runs 'node', but 'node' is not on your PATH"
fi

# 9. (bash) the plain agent installer jay-agent.sh (arch-agent-api.md 5):
#    lint, the dry-run plan per OS service manager, refusals, and no
#    secret in the plan.
echo "== jay-agent.sh"
agent_script="$here/jay-agent.sh"
if shellcheck "$agent_script"; then ok; else bad "shellcheck jay-agent.sh"; fi
set +e
out=$(JAY_AGENTS_DIR="$work/agents" bash "$agent_script" --dry-run --name "Builder One" --allow '*' 2>&1)
rc=$?
set -e
if [ "$rc" = 0 ]; then ok; else bad "jay-agent dry run: exit $rc"; printf '%s\n' "$out" | sed 's/^/    /' >&2; fi
expect_in "jay-agent dry run" "$out" "jay-agent-builder-one"
expect_in "jay-agent dry run" "$out" "init --api https://api.jaychat.app --name Builder One --state $work/agents/builder-one/state"
expect_in "jay-agent dry run" "$out" "AGENT_ALLOW=*"
case $(uname -s) in
  Linux) expect_in "jay-agent dry run" "$out" "systemctl --user enable --now jay-agent-builder-one.service" ;;
  Darwin) expect_in "jay-agent dry run" "$out" "launchctl bootstrap" ;;
esac
expect_not "jay-agent dry run" "$out" "LEAKCHECK"
if [ -e "$work/agents" ]; then bad "jay-agent dry run wrote $work/agents"; else ok; fi
set +e
out=$(bash "$agent_script" --dry-run --name x --api http://example.com 2>&1)
rc=$?
set -e
if [ "$rc" != 0 ]; then ok; else bad "jay-agent: plain http API must be refused"; fi
expect_in "jay-agent http" "$out" "must be an https:// URL"
set +e
out=$(JAY_AGENTS_DIR="$work/agents" bash "$agent_script" --dry-run --name "Builder One" --remove --yes 2>&1)
rc=$?
set -e
if [ "$rc" = 0 ]; then ok; else bad "jay-agent --remove dry run: exit $rc"; fi
expect_in "jay-agent remove" "$out" "rm -rf $work/agents/builder-one"

printf '== %d checks, %d failed\n' "$checks" "$fails"
[ "$fails" = 0 ]
