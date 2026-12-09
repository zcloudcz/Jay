# Key isolation: acceptance status per OS

Spec: `docs/superpowers/specs/2026-12-09-spaces/arch-key-isolation.md` (epic D, R3). Status values (spec section 5):
`verified` = the REAL launcher passed the REAL probe on that OS (a test or a recorded manual run); `refused` = not
verified, CLI providers and actions do not start in mode `required` there (a NEW bot is refused, an existing bot runs
in the visible mode `unisolated`). A dry run of the setup scripts is configuration coverage only and never counts.

| Platform | Mechanism | Status | Evidence |
| --- | --- | --- | --- |
| Linux | `sandbox.sh` (bubblewrap): explicit filesystem allowlist on an empty root, `work/` and `login/<cli>/` the only writable binds, own user, PID and IPC namespaces, `--clearenv` + K1 allowlist; the bridge outside | verified | `src/bots/llm_bridge/test/isolation_linux_test.dart` (5 tests): the installer generates `sandbox.sh`, `ModelLauncher` + `BwrapIsolation` start a fake CLI that tries every entry of `protectedPaths` (store, SQLite with `-wal`/`-shm`, key files, secrets, history, queue, agent token and socket, audit log, `bot.env`, `run.sh`, logs, `state/`), a nested file, a listing of `state/`, another bot's folder and store, the user's `~/.claude`, writes into the bot folder and `state/`, and the bridge's `/proc/<pid>/environ` and `/mem`: all fail, no forbidden variable name, `work/` and the login folder writable; the same CLI outside the sandbox reaches all of them; the real probe passes in the model and the action view. Run 2026-12-09 on Ubuntu 26.04.1 LTS, kernel 7.0, bubblewrap 0.11.1. |
| Docker (`llm_bridge` image) | separate users `bot` (owns `/data`, 700) and `model` (`sudo -u model`, sudoers limited to the listed programs, `/work` shared through group `jaywork`) | refused (until the image test has run) | `src/bots/llm_bridge/test/docker/image_probe.sh`: runs the bridge's real `--probe` in the image and checks that `model` cannot list `/data` (AC-D6). Wired into `llm-bridge-image.yml` before the push; not run by the developer (no image builds on the dev host). Set to `verified` with the run id once it passes. The image ships no CLI today, so the mode only matters for actions. |
| macOS | `sandbox-exec` profile or a dedicated model user (package S14) | refused | Not implemented yet. The setup script refuses a NEW bot with a CLI provider or actions on macOS; an existing one keeps running `unisolated`. |
| Windows | dedicated local model account with ACLs (package S15) | refused | Not implemented yet. `jay-new-bot.ps1` is unchanged by S13; its bots run with the K1 environment (the bridge code is shared) but without a filesystem boundary. |
| Hermes with `--bridge-user` | separate OS user for `hermes_bridge` (package S16) | refused | Not implemented yet. `hermes_bridge` reads `BOT_STORE_KEY_FILE` for its identity store through the shared runtime, but the setup script still writes its secrets into `bot.env`. |

Owner-visible status: every bridge decides `verified`, `unisolated` or `not_applicable` at start
(`IsolationDecision.toJson()` in `calltype_bot`); delivering it in `bot-delegation-state` is package S16/S21.
