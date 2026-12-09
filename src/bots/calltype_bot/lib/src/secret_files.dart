/// Secrets from files instead of the environment (spec
/// `2026-12-09-spaces/arch-key-isolation.md` K2), file modes (K6) and log
/// scrubbing (K7), shared by every bridge.
library;

import 'dart:ffi';
import 'dart:io';

import 'child_env.dart';

/// Reads secret settings: `<NAME>_FILE` (a path to a file holding the
/// value) wins over the plain `<NAME>` variable. A plain variable still
/// works (old installs, Docker `--env-file`) and is remembered, so the
/// bridge can print ONE warning line at start ([warning]).
class SecretSettings {
  SecretSettings(this.env, {String Function(String path)? readFile})
    : _readFile = readFile ?? ((p) => File(p).readAsStringSync());

  final Map<String, String> env;
  final String Function(String path) _readFile;

  /// Plain variables that were used (names only).
  final List<String> plainUsed = [];

  /// Every value read (for [scrubSecrets]).
  final Set<String> values = {};

  /// Paths of the `*_FILE` settings that were read.
  final Set<String> files = {};

  /// The value of [name]: from `<NAME>_FILE`, then from each of
  /// [fileAliases] (also `*_FILE` names, e.g. `LLM_API_KEY_FILE` for the
  /// primary provider's key), then the plain variable. Null when none is
  /// set. Throws [StateError] when a named file cannot be read or is empty:
  /// a configured but broken file must not silently fall back to nothing.
  String? read(String name, {List<String> fileAliases = const []}) {
    for (final fileVar in ['${name}_FILE', ...fileAliases]) {
      final path = env[fileVar]?.trim() ?? '';
      if (path.isEmpty) continue;
      final String raw;
      try {
        raw = _readFile(path);
      } on FileSystemException catch (e) {
        throw StateError('$fileVar: cannot read $path (${e.osError ?? e}).');
      }
      final value = raw.trim();
      if (value.isEmpty) throw StateError('$fileVar: $path is empty.');
      files.add(path);
      values.add(value);
      return value;
    }
    final plain = env[name]?.trim() ?? '';
    if (plain.isEmpty) return null;
    if (!plainUsed.contains(name)) plainUsed.add(name);
    values.add(plain);
    return plain;
  }

  /// One line for the start log, or null when every secret came from a
  /// file.
  String? get warning => plainUsed.isEmpty
      ? null
      : 'Warning: secrets come from environment variables '
            '(${plainUsed.join(', ')}). Move each into a file readable only '
            'by the bot and set <NAME>_FILE instead (rerun the setup command '
            'to do it for you).';
}

/// [text] with every value of [secrets] (8+ characters) replaced by
/// `[redacted]`, longest first so a value that contains another is hidden
/// whole. For log lines and error texts (K7).
String scrubSecrets(String text, Iterable<String> secrets) {
  final list = secrets.where((s) => s.length >= 8).toSet().toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  var out = text;
  for (final s in list) {
    out = out.replaceAll(s, '[redacted]');
  }
  return out;
}

/// Sets the process umask to 077 on Linux and macOS, so every file the
/// bridge creates from now on (store, SQLite, history, logs, state JSON)
/// is 600 and every folder 700, whatever umask the service manager or a
/// container started it with (K6). No-op on Windows, where the bot
/// folder's ACL applies. Returns false when it could not be set.
bool restrictProcessUmask() {
  if (Platform.isWindows) return false;
  try {
    final umask = DynamicLibrary.process()
        .lookupFunction<Uint32 Function(Uint32), int Function(int)>('umask');
    umask(0x3f); // 077
    return true;
  } catch (_) {
    return false;
  }
}

/// `chmod <mode> <path>` with a clean environment (K1); no-op on Windows.
/// Errors are swallowed: callers use it as belt and braces next to the
/// umask, and a missing `chmod` binary (minimal container) must not stop
/// a write.
Future<void> restrictMode(String path, {String mode = '600'}) async {
  if (Platform.isWindows) return;
  try {
    await Process.run(
      'chmod',
      [mode, path],
      environment: childEnvironment(parent: Platform.environment),
      includeParentEnvironment: false,
    );
  } on ProcessException {
    // No chmod: the umask set at start still applies.
  }
}

/// True when [path] is readable or writable by group or others (Unix
/// permission bits); false on Windows or when it does not exist.
bool isGroupOrWorldAccessible(String path) {
  if (Platform.isWindows) return false;
  final stat = FileStat.statSync(path);
  if (stat.type == FileSystemEntityType.notFound) return false;
  return stat.mode & 0x3f != 0;
}
