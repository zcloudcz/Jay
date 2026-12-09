/// Run state of a bot (`type: bot-run-state`, bot to app) and the query for
/// it (`type: bot-run-query`, app to bot)
/// (docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md
/// section 2.3).
///
/// Both are single-device silent control messages, sent only to devices that
/// published the capability `runs1`, never by group fan-out. The state is the
/// authoritative feedback of a run: reactions are optional and exist only on
/// the sender's own message, the run state also works with reactions off and
/// for runs another member started.
///
/// WHY decode returns null instead of throwing: the body comes from another
/// device. An invalid state is dropped (the app keeps the previous one and may
/// query again). Result entries with an outcome this client does not know are
/// skipped, so a newer bot does not blank the whole state.
library;

import 'dart:convert';

import 'run_options.dart';

/// Payload `type` of a run state (bot to app).
const botRunStateType = 'bot-run-state';

/// Payload `type` of a run state query (app to bot).
const botRunQueryType = 'bot-run-query';

/// Largest `bot-run-state` body in UTF-8 bytes.
const maxBotRunStateBytes = 4 * 1024;

/// Largest `bot-run-query` body in UTF-8 bytes.
const maxBotRunQueryBytes = 512;

/// Most entries in `results` (only the recipient's own messages).
const maxBotRunResults = 10;

/// Largest `queued` and `position` value accepted.
const maxBotRunQueue = 1000;

/// Most model ids in `you.models`.
const maxBotRunModels = 20;

/// Longest conversation key part (thread root, message id).
const _maxIdLength = 64;

/// Largest integer a JSON number keeps exactly in JavaScript.
const _maxSafeInt = 9007199254740991;

final _reasonPattern = RegExp(r'^[a-z_]{1,32}$');

/// Reasons of `refused`, `dropped` and of a control that did not apply.
/// A reason outside this list is kept as text (a newer bot), so the app can
/// fall back to a generic explanation.
abstract final class BotRunReason {
  static const queueFull = 'queue_full';
  static const notAllowed = 'not_allowed';
  static const leftConversation = 'left_conversation';
  static const staleRun = 'stale_run';
  static const alreadyEnded = 'already_ended';
  static const modelNotAllowed = 'model_not_allowed';
  static const unknownModel = 'unknown_model';

  /// Dropped from the queue by `/stop all` (added by package S23).
  static const stopAll = 'stop_all';

  static const all = {
    queueFull,
    notAllowed,
    leftConversation,
    staleRun,
    alreadyEnded,
    modelNotAllowed,
    unknownModel,
    stopAll,
  };
}

T? _byWire<T extends Enum>(
  List<T> values,
  Object? value,
  String Function(T) w,
) {
  for (final v in values) {
    if (w(v) == value) return v;
  }
  return null;
}

/// What a steer would do NOW (also the levels a provider advertises).
/// The bot runtime (`calltype_bot`) uses this enum for `RunControl` too.
enum SteerSupport {
  /// The running provider takes the message.
  native,

  /// The run is restarted with both messages (initiator only, no side
  /// effects yet).
  restart,

  /// The message waits for its own run.
  queue;

  static SteerSupport? fromWire(Object? value) =>
      _byWire(values, value, (e) => e.name);
}

/// `run.state`.
enum BotRunPhase {
  running,
  stopping,
  ended;

  static BotRunPhase? fromWire(Object? value) =>
      _byWire(values, value, (e) => e.name);
}

/// `run.outcome` of an ended run.
enum BotRunOutcome {
  done('done'),
  failed('failed'),
  stopped('stopped'),

  /// The backend did not stop within the kill timeout.
  stopFailed('stop_failed'),

  /// The bridge stopped listening; the backend may continue.
  detached('detached');

  const BotRunOutcome(this.wire);
  final String wire;

  static BotRunOutcome? fromWire(Object? value) =>
      _byWire(values, value, (e) => e.wire);
}

/// `run.sideEffects` of an ended run.
enum BotRunSideEffects {
  /// No reply sent, no mutating call or action completed.
  none,

  /// At least one completed.
  some,

  /// A mutating call or action was in flight when the run was cancelled.
  unknown;

  static BotRunSideEffects? fromWire(Object? value) =>
      _byWire(values, value, (e) => e.name);
}

/// `results[].outcome`: what happened to one of the recipient's messages.
enum BotMessageOutcome {
  started,
  steered,
  restarted,
  queued,
  interrupted,
  done,
  refused,
  dropped;

  static BotMessageOutcome? fromWire(Object? value) =>
      _byWire(values, value, (e) => e.name);
}

bool _validId(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.length <= _maxIdLength &&
    value.trim() == value;

bool _int(Object? value, int min, int max) =>
    value is int && value >= min && value <= max;

/// The run in progress (or just ended) for one conversation key.
class BotRunInfo {
  const BotRunInfo({
    required this.id,
    required this.phase,
    required this.initiator,
    required this.startedAt,
    required this.steer,
    this.outcome,
    this.sideEffects,
  });

  final String id;
  final BotRunPhase phase;

  /// Identity id of the person whose message started the run.
  final String initiator;

  /// Bot clock, ms since epoch.
  final int startedAt;
  final SteerSupport steer;

  /// Set exactly when [phase] is [BotRunPhase.ended].
  final BotRunOutcome? outcome;
  final BotRunSideEffects? sideEffects;

  Map<String, dynamic> toJson() => {
    'id': id,
    'state': phase.name,
    'initiator': initiator,
    'startedAt': startedAt,
    'steer': steer.name,
    'outcome': outcome?.wire,
    'sideEffects': sideEffects?.name,
  };

  static BotRunInfo? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final phase = BotRunPhase.fromWire(raw['state']);
    final initiator = raw['initiator'];
    final startedAt = raw['startedAt'];
    final steer = SteerSupport.fromWire(raw['steer']);
    if (id is! String || !runIdPattern.hasMatch(id)) return null;
    if (phase == null || steer == null) return null;
    if (!isCanonicalRunId(initiator) || !_int(startedAt, 0, _maxSafeInt)) {
      return null;
    }
    BotRunOutcome? outcome;
    BotRunSideEffects? sideEffects;
    if (phase == BotRunPhase.ended) {
      outcome = BotRunOutcome.fromWire(raw['outcome']);
      sideEffects = BotRunSideEffects.fromWire(raw['sideEffects']);
      if (outcome == null || sideEffects == null) return null;
    }
    // A running or stopping run has no outcome yet: stray values are
    // ignored rather than shown as a result.
    return BotRunInfo(
      id: id,
      phase: phase,
      initiator: initiator as String,
      startedAt: startedAt as int,
      steer: steer,
      outcome: outcome,
      sideEffects: sideEffects,
    );
  }
}

/// What happened to one of the recipient's own messages.
class BotRunResult {
  const BotRunResult({
    required this.messageId,
    required this.outcome,
    this.reason,
    this.position,
  });

  final String messageId;
  final BotMessageOutcome outcome;

  /// One of [BotRunReason] (or a newer code); null when there is none.
  final String? reason;

  /// Queue position (1 = next), only for [BotMessageOutcome.queued].
  final int? position;

  Map<String, dynamic> toJson() => {
    'messageId': messageId,
    'outcome': outcome.name,
    'reason': reason,
    'position': position,
  };

  /// Null for an entry this client cannot use (skipped by the decoder).
  static BotRunResult? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final messageId = raw['messageId'];
    final outcome = BotMessageOutcome.fromWire(raw['outcome']);
    if (!_validId(messageId) || outcome == null) return null;
    final rawReason = raw['reason'];
    final reason = rawReason is String && _reasonPattern.hasMatch(rawReason)
        ? rawReason
        : null;
    int? position;
    if (outcome == BotMessageOutcome.queued) {
      final p = raw['position'];
      if (!_int(p, 1, maxBotRunQueue)) return null;
      position = p as int;
    }
    return BotRunResult(
      messageId: messageId as String,
      outcome: outcome,
      reason: reason,
      position: position,
    );
  }
}

/// The recipient's own effective rights for this bot in this conversation.
class BotRunRights {
  const BotRunRights({
    required this.chat,
    required this.steer,
    required this.stop,
    required this.model,
    this.models,
  });

  /// May start turns.
  final bool chat;

  /// May steer or interrupt somebody else's run.
  final bool steer;

  /// May stop the current run.
  final bool stop;

  /// May choose a model and effort.
  final bool model;

  /// The models the recipient may choose; null = every advertised model.
  final List<String>? models;

  Map<String, dynamic> toJson() => {
    'chat': chat,
    'steer': steer,
    'stop': stop,
    'model': model,
    if (models != null) 'models': models,
  };

  static BotRunRights? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final chat = raw['chat'];
    final steer = raw['steer'];
    final stop = raw['stop'];
    final model = raw['model'];
    if (chat is! bool || steer is! bool || stop is! bool || model is! bool) {
      return null;
    }
    final rawModels = raw['models'];
    List<String>? models;
    if (rawModels != null) {
      if (rawModels is! List || rawModels.length > maxBotRunModels) return null;
      models = [];
      for (final m in rawModels) {
        if (m is! String || !runModelIdPattern.hasMatch(m)) return null;
        if (!models.contains(m)) models.add(m);
      }
    }
    return BotRunRights(
      chat: chat,
      steer: steer,
      stop: stop,
      model: model,
      models: models,
    );
  }
}

Map? _decodeObject(Object? body, int maxBytes) {
  if (body is! String || body.length > maxBytes) return null;
  if (utf8.encode(body).length > maxBytes) return null;
  try {
    final json = jsonDecode(body);
    return json is Map ? json : null;
  } on FormatException {
    return null;
  }
}

/// `type: bot-run-state`: the state of one conversation key of one bot, as
/// one bot device sees it, addressed to one recipient.
class BotRunState {
  const BotRunState({
    required this.bot,
    required this.conversation,
    required this.seq,
    required this.at,
    required this.queued,
    required this.you,
    this.threadRoot,
    this.run,
    this.results = const [],
  });

  /// Identity id of the bot.
  final String bot;

  /// Conversation id: the group id, or the peer identity for 1:1.
  final String conversation;

  /// Thread root of the conversation key; null = main timeline.
  final String? threadRoot;

  /// Grows per bot device and conversation key; keep only the highest.
  final int seq;

  /// Bot clock, ms since epoch.
  final int at;

  /// Null = idle.
  final BotRunInfo? run;

  /// Messages waiting for this key.
  final int queued;

  /// Only the recipient's own messages, at most 10.
  final List<BotRunResult> results;

  final BotRunRights you;

  /// `conversation`, or `<conversation>#<threadRoot>` (the bot runtime's
  /// conversation key).
  String get conversationKey =>
      threadRoot == null ? conversation : '$conversation#$threadRoot';

  /// The `body` string. Throws [ArgumentError] when a receiver would drop
  /// it or any part of it (too many results, above 4 KiB, invalid values).
  String encode() {
    final body = jsonEncode({
      'v': 1,
      'bot': bot,
      'conversation': conversation,
      'threadRoot': threadRoot,
      'seq': seq,
      'at': at,
      'run': run?.toJson(),
      'queued': queued,
      'results': [for (final r in results) r.toJson()],
      'you': you.toJson(),
    });
    final decoded = decode(body);
    if (decoded == null ||
        decoded.results.length != results.length ||
        (decoded.run == null) != (run == null)) {
      throw ArgumentError.value(body.length, 'body', 'not a valid run state');
    }
    return body;
  }

  /// Parses a received `body`; null when it is not a valid run state.
  static BotRunState? decode(Object? body) {
    final json = _decodeObject(body, maxBotRunStateBytes);
    if (json == null || json['v'] != 1) return null;
    final bot = json['bot'];
    final conversation = json['conversation'];
    final threadRoot = json['threadRoot'];
    final seq = json['seq'];
    final at = json['at'];
    final queued = json['queued'];
    if (!isCanonicalRunId(bot) || !isCanonicalRunId(conversation)) return null;
    if (threadRoot != null && !_validId(threadRoot)) return null;
    if (!_int(seq, 1, _maxSafeInt) || !_int(at, 0, _maxSafeInt)) return null;
    if (!_int(queued, 0, maxBotRunQueue)) return null;
    final rawRun = json['run'];
    BotRunInfo? run;
    if (rawRun != null) {
      run = BotRunInfo.fromJson(rawRun);
      if (run == null) return null;
    }
    final rawResults = json['results'] ?? const [];
    if (rawResults is! List || rawResults.length > maxBotRunResults) {
      return null;
    }
    final results = [for (final r in rawResults) ?BotRunResult.fromJson(r)];
    final you = BotRunRights.fromJson(json['you']);
    if (you == null) return null;
    return BotRunState(
      bot: bot as String,
      conversation: conversation as String,
      threadRoot: threadRoot as String?,
      seq: seq as int,
      at: at as int,
      run: run,
      queued: queued as int,
      results: results,
      you: you,
    );
  }
}

/// `type: bot-run-query`: asks the bot for the current state of one
/// conversation key. The bot answers the sending device (also when idle).
class BotRunQuery {
  const BotRunQuery({required this.conversation, this.threadRoot});

  final String conversation;
  final String? threadRoot;

  /// The `body` string; throws [ArgumentError] when a receiver would drop it.
  String encode() {
    final body = jsonEncode({
      'v': 1,
      'conversation': conversation,
      'threadRoot': threadRoot,
    });
    if (decode(body) == null) {
      throw ArgumentError.value(conversation, 'conversation', 'invalid query');
    }
    return body;
  }

  /// Parses a received `body`; null when invalid.
  static BotRunQuery? decode(Object? body) {
    final json = _decodeObject(body, maxBotRunQueryBytes);
    if (json == null || json['v'] != 1) return null;
    final conversation = json['conversation'];
    final threadRoot = json['threadRoot'];
    if (!isCanonicalRunId(conversation)) return null;
    if (threadRoot != null && !_validId(threadRoot)) return null;
    return BotRunQuery(
      conversation: conversation as String,
      threadRoot: threadRoot as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is BotRunQuery &&
      other.conversation == conversation &&
      other.threadRoot == threadRoot;

  @override
  int get hashCode => Object.hash(conversation, threadRoot);
}
