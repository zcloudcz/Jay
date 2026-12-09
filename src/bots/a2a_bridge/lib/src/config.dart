/// Environment configuration of the bridge (contract section 7), parsed in
/// pure Dart so the fail-closed rules are unit-tested.
library;

import 'package:calltype_bot/calltype_bot.dart'
    show BotRunDataNote, SecretSettings, dataNoteFromEnv;

/// A configuration error: the process exits with EX_CONFIG and this text.
class ConfigException implements Exception {
  const ConfigException(this.message);
  final String message;
  @override
  String toString() => message;
}

final _handlePattern = RegExp(r'^CT-[A-Z0-9]{4}-[A-Z0-9]{4}$');

class BridgeConfig {
  const BridgeConfig({
    required this.apiUrl,
    required this.storePath,
    required this.allowedHandles,
    required this.agentUrl,
    required this.statePath,
    this.endpointUrl,
    this.token,
    this.displayName,
    this.timeout = const Duration(seconds: 300),
    this.pollInterval = const Duration(seconds: 3),
    this.ackReactions = true,
    this.secretWarning,
    this.secretValues = const {},
    this.dataNote,
  });

  /// `BOT_DATA_PROCESSING` / `BOT_DATA_RETENTION`: the operator's data note
  /// for the `ask:` disclosure (arch-canvas-search-ask.md 3.3); null = not
  /// published (the app says "unknown").
  final BotRunDataNote? dataNote;

  /// One start-log line when a secret came from a plain variable instead
  /// of `<NAME>_FILE` (spec 2026-12-09-spaces/arch-key-isolation K2).
  final String? secretWarning;

  /// Secret values read (for log scrubbing, K7).
  final Set<String> secretValues;

  final String apiUrl;
  final String storePath;
  final Set<String> allowedHandles;
  final String agentUrl;
  final String? endpointUrl;
  final String? token;

  /// Null = use the card's `name`.
  final String? displayName;
  final Duration timeout;
  final Duration pollInterval;
  final String statePath;

  /// `ACK_REACTIONS` (on/off, default on): 👀 on every accepted message,
  /// then ✅ / 👍 / ❌ (spec 2026-11-11-bot-ack-reactions).
  final bool ackReactions;

  /// Reads the environment; throws [ConfigException] on anything unusable.
  ///
  /// WHY refuse to start on an empty `ALLOWED_HANDLES` (stricter than the
  /// Hermes bridge, which runs and answers nobody): this bridge has no other
  /// purpose than relaying owners' messages, and the agent behind it may hold
  /// tools and data. A running bot that silently ignores everyone looks like
  /// a bug; a refused start with a clear message is the safer failure.
  ///
  /// `A2A_TOKEN_FILE` wins over `A2A_TOKEN` (K2); [readFile] is a test seam.
  static BridgeConfig fromEnvironment(
    Map<String, String> env, {
    String Function(String path)? readFile,
  }) {
    final secrets = SecretSettings(env, readFile: readFile);
    final String? token;
    try {
      token = secrets.read('A2A_TOKEN');
    } on StateError catch (e) {
      throw ConfigException(e.message);
    }
    String? opt(String name) {
      final v = env[name]?.trim() ?? '';
      return v.isEmpty ? null : v;
    }

    String required(String name) =>
        opt(name) ??
        (throw ConfigException('Missing required environment variable $name.'));

    Duration seconds(String name, int fallback) {
      final raw = opt(name);
      if (raw == null) return Duration(seconds: fallback);
      final v = int.tryParse(raw);
      if (v == null || v <= 0) {
        throw ConfigException('$name must be a positive integer, got "$raw".');
      }
      return Duration(seconds: v);
    }

    final agentUrl = required('A2A_AGENT_URL');
    final agent = Uri.tryParse(agentUrl);
    if (agent == null ||
        !(agent.scheme == 'http' || agent.scheme == 'https') ||
        agent.host.isEmpty) {
      throw ConfigException(
        'A2A_AGENT_URL must be an http(s) URL, got "$agentUrl".',
      );
    }
    final endpointUrl = opt('A2A_ENDPOINT_URL');
    if (endpointUrl != null) {
      final e = Uri.tryParse(endpointUrl);
      if (e == null || !(e.scheme == 'http' || e.scheme == 'https')) {
        throw ConfigException('A2A_ENDPOINT_URL must be an http(s) URL.');
      }
    }
    final storePath = opt('BOT_STORE_PATH') ?? '/data/bot.store';
    final ackRaw = (opt('ACK_REACTIONS') ?? 'on').toLowerCase();
    if (!const {'on', 'off', 'true', 'false', '1', '0'}.contains(ackRaw)) {
      throw ConfigException('ACK_REACTIONS must be on or off, got "$ackRaw".');
    }
    final BotRunDataNote? dataNote;
    try {
      dataNote = dataNoteFromEnv(env);
    } on FormatException catch (e) {
      throw ConfigException(e.message);
    }
    return BridgeConfig(
      dataNote: dataNote,
      apiUrl: required('CALLTYPE_API_URL'),
      storePath: storePath,
      allowedHandles: parseAllowedHandles(env['ALLOWED_HANDLES']),
      agentUrl: agentUrl,
      endpointUrl: endpointUrl,
      token: token,
      displayName: opt('BOT_DISPLAY_NAME'),
      timeout: seconds('A2A_TIMEOUT_SECONDS', 300),
      pollInterval: seconds('A2A_POLL_SECONDS', 3),
      statePath: opt('A2A_STATE_PATH') ?? '$storePath.a2a.json',
      ackReactions: const {'on', 'true', '1'}.contains(ackRaw),
      secretWarning: secrets.warning,
      secretValues: secrets.values,
    );
  }
}

/// `ALLOWED_HANDLES` -> upper-case handle set. Throws when empty or when an
/// entry is not a `CT-XXXX-XXXX` handle (a typo must not silently shrink
/// the list to "nobody" or, worse, be mistaken for someone else).
Set<String> parseAllowedHandles(String? raw) {
  final handles = <String>{};
  for (final part in (raw ?? '').split(',')) {
    final h = part.trim().toUpperCase();
    if (h.isEmpty) continue;
    if (!_handlePattern.hasMatch(h)) {
      throw ConfigException(
        'ALLOWED_HANDLES: "$h" is not a Jay handle (CT-XXXX-XXXX).',
      );
    }
    handles.add(h);
  }
  if (handles.isEmpty) {
    throw const ConfigException(
      'ALLOWED_HANDLES is empty: refusing to start. Set it to your own Jay '
      'handle(s), e.g. ALLOWED_HANDLES=CT-XXXX-XXXX (Jay: Settings -> Identity).',
    );
  }
  return handles;
}

/// Resolves handles to device ids once at start (incoming messages carry
/// ids, not handles). Unknown handles are logged and skipped; if NONE
/// resolves the start is refused, same fail-closed rule as an empty list.
Future<Map<String, String>> resolveAllowedHandles(
  Set<String> handles,
  Future<String?> Function(String handle) lookup, {
  void Function(String) log = _noLog,
}) async {
  final ids = <String, String>{}; // device id (lower-case) -> handle
  for (final handle in handles) {
    final id = await lookup(handle);
    if (id == null) {
      log('ALLOWED_HANDLES: $handle is unknown to the server, ignored.');
    } else {
      ids[id.toLowerCase()] = handle;
    }
  }
  if (ids.isEmpty) {
    throw const ConfigException(
      'ALLOWED_HANDLES: none of the handles is known to the server; refusing '
      'to start (the bot would answer nobody).',
    );
  }
  return ids;
}

void _noLog(String _) {}
