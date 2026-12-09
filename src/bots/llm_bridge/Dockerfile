# Build context MUST be the repository's src/ directory, because the bridge
# depends on sibling packages by path:
#   docker build -f src/bots/llm_bridge/Dockerfile -t llm-bridge src
# Base images come through mirror.gcr.io (Google's Docker Hub mirror): the
# GitHub runner repeatedly timed out on auth.docker.io (run 37993841440).
FROM mirror.gcr.io/library/dart:stable AS build
WORKDIR /src
# Every path dependency of llm_bridge, dev_dependencies included (`dart pub
# get` resolves them too): calltype_core depends on calltype_protocol.
COPY client/calltype_protocol client/calltype_protocol
COPY client/calltype_core client/calltype_core
COPY bots/calltype_bot bots/calltype_bot
# The embedded agent service (arch-agent-api.md 2).
COPY bots/jay_agent bots/jay_agent
COPY bots/llm_bridge bots/llm_bridge

# The drift schema's *.g.dart is not committed, generate it first.
RUN cd client/calltype_core \
 && dart pub get \
 && dart run build_runner build --delete-conflicting-outputs

# `dart build cli` (not `dart compile exe`): package:sqlite3 ships its native
# library through a build hook, which only `dart build` runs. The bundle is
# bin/llm_bridge + lib/libsqlite3.so.
RUN cd bots/llm_bridge \
 && dart pub get \
 && dart build cli -o /out
# The `jay` agent CLI next to the bridge: AGENT_TOOLS starts `jay mcp`
# from /app/bin/jay inside the model's view (arch-agent-api.md 6).
RUN cd bots/jay_agent \
 && dart pub get \
 && dart build cli -o /jayout \
 && cp /jayout/bundle/bin/jay /out/bundle/bin/jay

# glibc base: the AOT binary and the bundled libsqlite3 are dynamically linked.
# Two users (spec 2026-12-09-spaces/arch-key-isolation 2.2, Docker row):
# `bot` runs the bridge and alone owns /data (700: keys, store, sessions);
# `model` runs every model or action child through `sudo -u model` and can
# reach only /work (group `jaywork`, setgid, shared with `bot`). The sudoers
# line allows nothing but running the listed programs AS `model`, which has
# no access to /data; SETENV lets the bridge hand over its allowlisted
# environment (K1) with --preserve-env.
FROM mirror.gcr.io/library/debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates sudo \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd jaywork \
 && useradd --create-home bot \
 && useradd --create-home --shell /usr/sbin/nologin model \
 && usermod -aG jaywork bot \
 && usermod -aG jaywork model \
 && mkdir /data /work \
 && chown bot:bot /data && chmod 700 /data \
 && chown bot:jaywork /work && chmod 2770 /work \
 && printf '%s\n' \
   'Defaults:bot !requiretty' \
   'bot ALL=(model) NOPASSWD:SETENV: /bin/sh, /usr/bin/sh, /usr/local/bin/claude, /usr/local/bin/codex, /app/bin/jay' \
   > /etc/sudoers.d/jay-model \
 && chmod 440 /etc/sudoers.d/jay-model
COPY --from=build /out/bundle /app
USER bot
# Identity store, SQLite and the encrypted chat history live here. Mount a
# volume, or every restart registers a brand-new bot identity.
# The image serves the API providers (anthropic, openai). The CLI providers
# need the owner's signed-in `claude` / `codex` on the host, so they run
# from the native bundle, not from this image; an image that adds them
# installs them at the paths of the sudoers line above.
VOLUME /data
ENV BOT_STORE_PATH=/data/bot.store \
    ISOLATION_BACKEND=sudo \
    MODEL_USER=model
ENTRYPOINT ["/app/bin/llm_bridge"]
