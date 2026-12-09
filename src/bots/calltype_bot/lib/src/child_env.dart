/// The environment of every child process a bridge starts (model CLIs,
/// actions, the isolation probe, helper tools), spec
/// `2026-12-09-spaces/arch-key-isolation.md` rule K1.
///
/// WHY an allowlist and never the inherited environment: the bridge's own
/// environment may carry the store key, provider API keys or the loopback
/// send key (old installs export all of `bot.env`). A model process that
/// inherits it can read them without touching the disk.
library;

/// Names every POSIX child may get from the parent.
const posixEnvAllowlist = {
  'PATH',
  'HOME',
  'USER',
  'LOGNAME',
  'LANG',
  'TZ',
  'TERM',
  'TMPDIR',
};

/// Names a Windows child may get from the parent (compared without case,
/// like Windows does). `ProgramFiles*` is matched as a prefix.
const windowsEnvAllowlist = {
  'SystemRoot',
  'SystemDrive',
  'USERPROFILE',
  'APPDATA',
  'LOCALAPPDATA',
  'ProgramData',
  'PATHEXT',
  'ComSpec',
  'TEMP',
  'TMP',
  'NUMBER_OF_PROCESSORS',
  'PROCESSOR_ARCHITECTURE',
};

const _forbiddenPrefixes = ['BOT_', 'LLM_', 'HERMES_', 'A2A_', 'BRIDGE_'];
const _forbiddenSuffixes = ['_KEY', '_TOKEN', '_SECRET'];

/// True for a name that may hold key material or bridge configuration:
/// `BOT_`, `LLM_`, `HERMES_`, `A2A_`, `BRIDGE_` prefixes and `_KEY`,
/// `_TOKEN`, `_SECRET` suffixes (any case). Such a name reaches a child only
/// when the launch plan adds it on purpose.
bool isForbiddenEnvName(String name) {
  final n = name.toUpperCase();
  return _forbiddenPrefixes.any(n.startsWith) ||
      _forbiddenSuffixes.any(n.endsWith);
}

/// True when [name] may be copied from the parent environment.
bool isAllowedEnvName(String name, {required bool windows}) {
  if (isForbiddenEnvName(name)) return false;
  if (name.startsWith('LC_') || posixEnvAllowlist.contains(name)) {
    // Windows spells PATH as `Path`; handled below.
    return true;
  }
  if (!windows) return false;
  final upper = name.toUpperCase();
  if (upper == 'PATH' || upper.startsWith('PROGRAMFILES')) return true;
  return windowsEnvAllowlist.any((a) => a.toUpperCase() == upper);
}

/// The environment of a child: the allowlisted names of [parent] plus
/// [extra] (what the launch plan adds on purpose: `CODEX_HOME`,
/// `CLAUDE_CONFIG_DIR`, `JAY_BRIDGE_CMDLINE`, action secrets, ...).
///
/// Always start the child with `includeParentEnvironment: false`, or the
/// operating system merges the whole parent environment back in.
Map<String, String> childEnvironment({
  required Map<String, String> parent,
  Map<String, String> extra = const {},
  bool windows = false,
}) => {
  for (final e in parent.entries)
    if (isAllowedEnvName(e.key, windows: windows)) e.key: e.value,
  ...extra,
};
