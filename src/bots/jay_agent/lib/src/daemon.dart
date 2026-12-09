// ---------------------------------------------------------------------------
// daemon.dart - `jay init` and `jay run`
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2 and 5.
//
// `jay init` creates the agent's state folder (epic D layout: `state/`,
// mode 700, store key in `state/bot.key` mode 600), registers the identity
// as a bot device (`isBot: true`, BOT label) and prints the handle.
//
// `jay run` is the daemon: the only process that holds the identity and
// session keys. It keeps the hub connection, records events (and history
// when on) and serves the operator socket `state/agent.sock`. It mints NO
// run token: there is no model under it (AgentToolsGate.off). The CLI and
// `jay mcp` are clients of the socket and hold no key.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/network/hub_transport.dart'
    show HubTransportFactory;

import 'agent_service.dart';
import 'bot_backend.dart';
import 'exposure.dart';
import 'guards.dart';
import 'history_store.dart';
import 'socket_server.dart';

/// `state/agent.json`: what `jay run` needs besides the key.
class AgentStateConfig {
  const AgentStateConfig({required this.apiUrl, required this.displayName});

  final String apiUrl;
  final String displayName;

  static String pathIn(String stateDir) => _join(stateDir, 'agent.json');

  static AgentStateConfig read(String stateDir) {
    final f = File(pathIn(stateDir));
    final Object? json;
    try {
      json = jsonDecode(f.readAsStringSync());
    } on FileSystemException {
      throw StateError(
        'no agent in $stateDir (run: jay init --api URL --name NAME)',
      );
    } on FormatException {
      throw StateError('${f.path} is not valid JSON');
    }
    if (json is! Map || json['apiUrl'] is! String) {
      throw StateError('${f.path} has no apiUrl');
    }
    return AgentStateConfig(
      apiUrl: json['apiUrl'] as String,
      displayName: (json['displayName'] as String?) ?? 'Agent',
    );
  }

  Future<void> write(String stateDir) async {
    final path = pathIn(stateDir);
    await File(path).writeAsString(
      '${const JsonEncoder.withIndent('  ').convert({'apiUrl': apiUrl, 'displayName': displayName})}\n',
      flush: true,
    );
    await restrictMode(path);
  }
}

String _join(String a, String b) => '$a${Platform.pathSeparator}$b';

/// The store key of [stateDir] (`bot.key`, base64 of 32 bytes), created
/// with mode 600 when missing.
Future<String> loadOrCreateStoreKey(String stateDir) async {
  final f = File(_join(stateDir, 'bot.key'));
  if (await f.exists()) return (await f.readAsString()).trim();
  final r = Random.secure();
  final key = base64Encode(List<int>.generate(32, (_) => r.nextInt(256)));
  await f.writeAsString(key, flush: true);
  await restrictMode(f.path);
  return key;
}

Future<void> _stateFolder(String stateDir) async {
  await Directory(stateDir).create(recursive: true);
  await restrictMode(stateDir, mode: '700');
}

/// `jay init`: creates the store and registers the identity. Returns the
/// started bot's handle and device id (the bot is closed again).
Future<({String handle, String deviceId})> jayInit({
  required String apiUrl,
  required String displayName,
  required String stateDir,
  HubTransportFactory? transportFactory,
  void Function(String line)? log,
}) async {
  await _stateFolder(stateDir);
  final key = await loadOrCreateStoreKey(stateDir);
  await AgentStateConfig(
    apiUrl: apiUrl,
    displayName: displayName,
  ).write(stateDir);
  final bot = await CallTypeBot.start(
    apiBaseUrl: apiUrl,
    storePath: _join(stateDir, 'bot.store'),
    storeKeyBase64: key,
    displayName: displayName,
    transportFactory: transportFactory,
    log: log ?? (_) {},
  );
  try {
    return (handle: bot.handle, deviceId: bot.deviceId);
  } finally {
    await bot.close();
  }
}

/// A running `jay run`.
class AgentDaemon {
  AgentDaemon._(
    this.bot,
    this.backend,
    this.service,
    this.server,
    this.history,
  );

  final CallTypeBot bot;
  final BotAgentBackend backend;
  final AgentService service;
  final AgentSocketServer server;
  final HistoryStore? history;
  final _subs = <StreamSubscription<Object?>>[];
  Timer? _prune;

  /// Starts the daemon over the agent in [stateDir]. Settings from [env]:
  /// `AGENT_ALLOW`, `AGENT_CONFIRM`, `AGENT_DM`, `AGENT_FILE_*`,
  /// `AGENT_HISTORY` (default on), `AGENT_HISTORY_DAYS` (default 30).
  static Future<AgentDaemon> start({
    required String stateDir,
    required Map<String, String> env,
    HubTransportFactory? transportFactory,
    void Function(String line)? log,
  }) async {
    if (Platform.isWindows) {
      // dart:io serves no named pipe; the FFI listener with the
      // service-user ACL is not built (arch-agent-api.md 6.2).
      throw UnsupportedError(
        'jay run is not available on Windows yet (no named-pipe listener). '
        'Run the agent on Linux or macOS, or in WSL.',
      );
    }
    log ??= (_) {};
    final config = AgentStateConfig.read(stateDir);
    final agentConfig = AgentConfig.fromEnvironment(env);
    final historyOn = switch (env['AGENT_HISTORY']?.trim().toLowerCase()) {
      null || '' || 'on' || '1' || 'true' => true,
      'off' || '0' || 'false' => false,
      final v => throw FormatException('AGENT_HISTORY: "$v" is not on or off'),
    };
    final days = int.tryParse(env['AGENT_HISTORY_DAYS'] ?? '') ?? 30;
    final key = await loadOrCreateStoreKey(stateDir);
    final bot = await CallTypeBot.start(
      apiBaseUrl: config.apiUrl,
      storePath: _join(stateDir, 'bot.store'),
      storeKeyBase64: key,
      displayName: config.displayName,
      transportFactory: transportFactory,
      log: log,
    );
    // No model process runs under `jay run`.
    bot.isolation = decideIsolation(
      hasModelProcess: false,
      newStore: false,
      markerPresent: false,
      setting: null,
      probe: null,
      backend: 'none',
      backendVerified: false,
    );
    HistoryStore? history;
    if (historyOn) {
      history = await HistoryStore.open(
        _join(stateDir, 'history'),
        EncryptedFileStore.parseKey(key),
        retentionDays: days,
      );
      await history.prune();
    }
    final backend = BotAgentBackend(
      bot: bot,
      apiUrl: config.apiUrl,
      history: history,
      log: log,
    );
    final service = AgentService(
      backend: backend,
      config: agentConfig,
      audit: FileAuditLog(_join(stateDir, 'agent-audit.log')),
      history: history,
      exposure: const AgentToolsGate.off(),
      log: log,
    );
    await service.tokens.loadOperatorToken(_join(stateDir, 'agent.token'));
    final server = await AgentSocketServer.bind(
      _join(stateDir, 'agent.sock'),
      service,
    );
    final d = AgentDaemon._(bot, backend, service, server, history);
    attachAgentEvents(bot, backend, onSubscription: d._subs.add);
    await bot.onMessage(backend.recordMessage, receiveFiles: true);
    if (history != null) {
      d._prune = Timer.periodic(
        const Duration(days: 1),
        (_) => unawaited(history!.prune()),
      );
    }
    log('Agent ${bot.handle} running; socket ${server.path}.');
    return d;
  }

  Future<void> close() async {
    _prune?.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    await server.close();
    await service.close();
    await backend.close();
    await bot.close();
  }
}

/// Feeds the runtime's events into [backend] (the daemon's events and the
/// run-token re-checks). [onAction] sees a button press first (a bridge's
/// confirmer); returning true consumes it. [buttons] false leaves button
/// presses to the bridge's message handler.
///
/// Bridges that own some handlers themselves call the `record*` methods
/// from their own handlers instead; this is for `jay run`.
void attachAgentEvents(
  CallTypeBot bot,
  BotAgentBackend backend, {
  bool Function(BotMessage press)? onAction,
  void Function(StreamSubscription<Object?> sub)? onSubscription,
  bool buttons = true,
}) {
  bot.onReaction(backend.recordReaction);
  bot.onFormResponse(backend.recordFormResponse);
  if (buttons) {
    bot.onAction((press) async {
      if (onAction?.call(press) ?? false) return;
      final action = press.action;
      if (action == null) return;
      backend.recordAction(
        conversation: press.conversationId,
        messageId: action.messageId,
        actionId: action.id,
        senderId: press.senderId,
      );
    });
  }
  final sub = bot.spaceChanges.listen(backend.recordSpaceChanged);
  onSubscription?.call(sub);
}
