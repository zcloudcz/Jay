#!/usr/bin/env bash
# Image test of the llm_bridge Docker image (spec
# 2026-12-09-spaces/arch-key-isolation 5, AC-D6): runs the bridge's REAL
# isolation probe in the image, as the bridge starts model children
# (`sudo -u model`), and checks that the model user cannot list /data.
#   src/bots/llm_bridge/test/docker/image_probe.sh <image>
# Needs docker. Changes nothing outside the throwaway volume it creates.
set -euo pipefail
image=${1:?usage: image_probe.sh <image>}
vol="jay-probe-$$"
fails=0
trap 'docker volume rm -f "$vol" > /dev/null 2>&1 || true' EXIT
bad() { printf 'FAIL: %s\n' "$*" >&2; fails=$((fails + 1)); }

# A fake store with protected files, owned by the bridge user.
docker run --rm -v "$vol:/data" --entrypoint /bin/sh "$image" -c \
  'printf x > /data/bot.store && printf x > /data/bot.store.sqlite && printf k > /data/bot.key && chmod 600 /data/*'

# 1. The model user cannot list /data, the bridge user can (the test can fail).
if docker run --rm -v "$vol:/data" --entrypoint sudo "$image" -n -u model -- /bin/sh -c 'ls /data' > /dev/null 2>&1; then
  bad "user model can list /data"
fi
if ! docker run --rm -v "$vol:/data" --entrypoint /bin/sh "$image" -c 'ls /data' > /dev/null 2>&1; then
  bad "user bot cannot list /data (test setup broken)"
fi
who=$(docker run --rm --entrypoint sudo "$image" -n -u model -- /bin/sh -c 'id -un')
[ "$who" = model ] || bad "children run as '$who', expected model"

# 2. The real probe through the real launcher (action view: the image has no
# CLI, an action is the model process). Exit 0 = nothing reachable.
env_args=(-e CALLTYPE_API_URL=https://api.example.invalid -e ALLOWED_HANDLES=CT-AAAA-0001
  -e LLM_PROVIDER=anthropic -e ANTHROPIC_API_KEY=sk-probe-not-a-key -e 'LLM_ACTIONS=t=/bin/true')
if ! out=$(docker run --rm -v "$vol:/data" "${env_args[@]}" "$image" --probe 2>&1); then
  bad "probe failed in the image: $out"
fi
printf '%s\n' "$out"
case "$out" in *sk-probe-not-a-key*) bad "the probe output contains the API key" ;; esac

if [ "$fails" = 0 ]; then echo "image probe: OK"; else echo "image probe: $fails failed"; exit 1; fi
