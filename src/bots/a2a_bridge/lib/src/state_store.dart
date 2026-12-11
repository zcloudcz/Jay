import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart' show restrictMode;

/// What the bridge remembers per Jay conversation key (the conversation id,
/// or `<conversationId>#<rootId>` for a thread: every thread has its own
/// agent context and open task, arch-threads.md section 5).
class ConversationState {
  const ConversationState({this.contextId, this.taskId, this.askTaskId});

  /// The agent's conversation (A2A `contextId`): keeps the agent's memory of
  /// this chat across messages and bridge restarts.
  final String? contextId;

  /// An `input-required` task waiting for the user's next ORDINARY message.
  final String? taskId;

  /// The task of an `ask:` turn that is in flight or was cut off by a
  /// crash. WHY its own slot: an `ask:` runs as a new task beside a waiting
  /// ordinary one, and its bookkeeping must never share a field with
  /// [taskId]. A crash at any point of an ask then leaves [taskId] exactly
  /// as it was, and the next ordinary message can never resume the ask's
  /// task (which would feed it into an action the excerpt started). Never
  /// resumed; cleared when the ask ends and by the next ordinary turn.
  final String? askTaskId;

  bool get isEmpty => contextId == null && taskId == null && askTaskId == null;

  Map<String, dynamic> toJson() => {
    'contextId': ?contextId,
    'taskId': ?taskId,
    // Additive key: an older bridge ignores it.
    'askTaskId': ?askTaskId,
  };

  static ConversationState fromJson(Object? json) {
    if (json is! Map) return const ConversationState();
    String? s(Object? v) => v is String && v.isNotEmpty ? v : null;
    return ConversationState(
      contextId: s(json['contextId']),
      taskId: s(json['taskId']),
      askTaskId: s(json['askTaskId']),
    );
  }
}

/// Conversation id -> [ConversationState], persisted as one JSON file
/// (`A2A_STATE_PATH`).
///
/// WHY a file and not the bot's SQLite: the runtime owns that schema
/// (calltype_core's drift tables); a sidecar JSON keeps the bridge
/// independent of it and is trivially inspectable or deletable by an
/// operator ("forget all agent conversations" = delete the file).
///
/// WHY atomic writes (temp file + rename): a crash or `docker stop` in the
/// middle of a plain overwrite would leave a truncated file, and every
/// conversation would silently lose its agent context.
class StateStore {
  StateStore._(this.path, this._data, this._announced);

  final String path;
  final Map<String, ConversationState> _data;

  /// Conversation key -> context item kind -> the version the agent was
  /// last told (group topic, space and channel canvas; see calltype_bot's
  /// `ContextAnnouncer`). Versions only, never text. Separate from
  /// [ConversationState] so every write of the task state keeps it
  /// untouched.
  final Map<String, Map<String, int>> _announced;

  /// Writes are chained so two conversations finishing at once cannot
  /// interleave their temp-file writes.
  Future<void> _writes = Future.value();

  /// Loads [path]; a missing file is an empty store. A corrupt file is moved
  /// aside (`.corrupt`) rather than crashing the bridge in a restart loop.
  static Future<StateStore> open(
    String path, {
    void Function(String) log = _noLog,
  }) async {
    final file = File(path);
    final data = <String, ConversationState>{};
    final announced = <String, Map<String, int>>{};
    if (await file.exists()) {
      try {
        final json = jsonDecode(await file.readAsString());
        final conversations = json is Map ? json['conversations'] : null;
        if (conversations is Map) {
          conversations.forEach((key, value) {
            final state = ConversationState.fromJson(value);
            if (key is String && !state.isEmpty) data[key] = state;
          });
        }
        // Additive key: a file of an older bridge has none (its `topics`
        // key is ignored), which only means the context is told once more.
        final sent = json is Map ? json['announced'] : null;
        if (sent is Map) {
          sent.forEach((key, value) {
            if (key is! String || value is! Map) return;
            final versions = <String, int>{
              for (final e in value.entries)
                if (e.key is String && e.value is int) e.key as String: e.value,
            };
            if (versions.isNotEmpty) announced[key] = versions;
          });
        }
      } on FormatException catch (e) {
        log(
          'A2A state $path is corrupt ($e); starting empty, old file kept as .corrupt.',
        );
        await file.rename('$path.corrupt');
      }
    }
    return StateStore._(path, data, announced);
  }

  static void _noLog(String _) {}

  static String _key(String conversationId) => conversationId.toLowerCase();

  ConversationState get(String conversationId) =>
      _data[_key(conversationId)] ?? const ConversationState();

  /// Replaces the state of [conversationId] and persists.
  Future<void> set(String conversationId, ConversationState state) {
    final key = _key(conversationId);
    state.isEmpty ? _data.remove(key) : _data[key] = state;
    return _persist();
  }

  /// The write of an `ask:` turn: the agent context and the ask's own task
  /// slot change, the ordinary [ConversationState.taskId] is carried over
  /// from the current state in the SAME atomic file write. There is no
  /// moment in which the file holds the ask's task as the resumable one or
  /// lacks the ordinary one.
  Future<void> setAsk(
    String conversationId, {
    required String? contextId,
    required String? askTaskId,
  }) => set(
    conversationId,
    ConversationState(
      contextId: contextId,
      taskId: get(conversationId).taskId,
      askTaskId: askTaskId,
    ),
  );

  /// Forgets [conversationId] (the `/reset` command, a dropped thread
  /// key), also what context the agent heard: a new agent context has to
  /// hear it again.
  Future<void> reset(String conversationId) {
    _announced.remove(_key(conversationId));
    return set(conversationId, const ConversationState());
  }

  /// The context versions last told to the agent in [conversationId], or
  /// null when none.
  Map<String, int>? announced(String conversationId) =>
      _announced[_key(conversationId)];

  Future<void> setAnnounced(String conversationId, Map<String, int> versions) {
    final key = _key(conversationId);
    versions.isEmpty
        ? _announced.remove(key)
        : _announced[key] = Map.of(versions);
    return _persist();
  }

  Future<void> _persist() {
    // Snapshot NOW so the chained write stores this call's view.
    final snapshot = jsonEncode({
      'version': 1,
      'conversations': {for (final e in _data.entries) e.key: e.value.toJson()},
      if (_announced.isNotEmpty) 'announced': Map.of(_announced),
    });
    final next = _writes.then((_) async {
      final tmp = File('$path.tmp');
      await tmp.parent.create(recursive: true);
      await tmp.writeAsString(snapshot, flush: true);
      // K6: owner-only, also under a service manager's 022 umask.
      await restrictMode(tmp.path);
      await tmp.rename(path);
    });
    // A failed write must not poison every later one.
    _writes = next.catchError((Object _) {});
    return next;
  }
}
