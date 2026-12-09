/// The additive `run` key: per-message model, effort and busy mode for ONE
/// bot (docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md
/// section 2.1).
///
/// It travels on `type: text` messages addressed to a bot, inside the E2E
/// payload (the server never sees it). Old bots, people and bots it does not
/// name ignore it.
///
/// WHY parsing never throws and an invalid object means "no run options":
/// the key is written by another client, and an invalid one must leave an
/// ordinary message that the bot still answers with its defaults.
/// [RunRequest.toJson] DOES throw for a value a receiver would ignore.
library;

import 'dart:convert';

/// Payload key of the run object.
const runKey = 'run';

/// Version of the run object. Another value: the key is ignored.
const runRequestVersion = 1;

/// Largest compact JSON of the whole `run` object, in UTF-8 bytes.
const maxRunObjectBytes = 512;

/// A model id: the value passed to the provider (`sonnet`, `gpt-5:mini`).
final runModelIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');

/// An effort id (`low`, `high`).
final runEffortPattern = RegExp(r'^[a-z0-9_-]{1,16}$');

/// A run id: random, from the run state (`bot-run-state`), used in button
/// ids and controls.
final runIdPattern = RegExp(r'^[a-z0-9]{8,16}$');

final _canonicalUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// True for a lower-case dashed UUID, the one spelling of an identity id on
/// the run wire formats.
bool isCanonicalRunId(Object? value) =>
    value is String && _canonicalUuid.hasMatch(value);

/// What a message does while the bot is busy with this conversation key.
enum RunMode {
  /// Deliver into the running task when the sender may (default).
  steer,

  /// Wait behind the running task.
  queue,

  /// Stop the running task and start this one (needs the right to control).
  interrupt;

  static RunMode? fromWire(Object? value) {
    for (final m in values) {
      if (m.name == value) return m;
    }
    return null;
  }
}

/// The parsed `run` object.
class RunRequest {
  const RunRequest({
    required this.bot,
    this.model,
    this.effort,
    this.mode,
    this.runId,
  });

  /// Identity id of the bot the options are for.
  final String bot;

  /// An advertised model id; null = the bot's default.
  final String? model;

  /// An advertised effort; null = the bot's default.
  final String? effort;

  /// Null = `steer` (the default; only matters while the bot is busy).
  final RunMode? mode;

  /// The run a `steer`, `interrupt` or `/stop` is meant for. A control with
  /// a run id acts ONLY on that run, so a late control never hits a
  /// successor run.
  final String? runId;

  /// [mode] with its default applied.
  RunMode get effectiveMode => mode ?? RunMode.steer;

  /// Whether this object asks for anything beyond naming the bot.
  bool get hasChoice =>
      model != null || effort != null || mode != null || runId != null;

  /// The compact wire object. Throws [ArgumentError] for a value a receiver
  /// would ignore (bad bot id, model, effort, run id, or above 512 bytes).
  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'v': runRequestVersion,
      'bot': bot,
      if (model != null) 'model': model,
      if (effort != null) 'effort': effort,
      if (mode != null) 'mode': mode!.name,
      if (runId != null) 'runId': runId,
    };
    if (parseRunRequest(json) != this) {
      throw ArgumentError.value(toString(), 'run', 'not a valid run request');
    }
    return json;
  }

  @override
  bool operator ==(Object other) =>
      other is RunRequest &&
      other.bot == bot &&
      other.model == model &&
      other.effort == effort &&
      other.mode == mode &&
      other.runId == runId;

  @override
  int get hashCode => Object.hash(bot, model, effort, mode, runId);

  @override
  String toString() =>
      'RunRequest($bot, model: $model, effort: $effort, '
      'mode: ${mode?.name}, runId: $runId)';
}

/// Parses the value of the `run` key; null = no run options (an ordinary
/// message). Never throws. Unknown keys are ignored; a present but invalid
/// `model`, `effort`, `mode` or `runId` makes the whole key ignored.
RunRequest? parseRunRequest(Object? raw) {
  if (raw is! Map) return null;
  if (raw['v'] != runRequestVersion) return null;
  try {
    if (utf8.encode(jsonEncode(raw)).length > maxRunObjectBytes) return null;
  } on JsonUnsupportedObjectError {
    return null;
  }
  final bot = raw['bot'];
  if (!isCanonicalRunId(bot)) return null;

  String? optional(String key, RegExp pattern) {
    final value = raw[key];
    if (value == null) return null;
    if (value is! String || !pattern.hasMatch(value)) throw const _Invalid();
    return value;
  }

  try {
    final model = optional('model', runModelIdPattern);
    final effort = optional('effort', runEffortPattern);
    final runId = optional('runId', runIdPattern);
    final rawMode = raw['mode'];
    RunMode? mode;
    if (rawMode != null) {
      mode = RunMode.fromWire(rawMode);
      if (mode == null) return null;
    }
    return RunRequest(
      bot: bot as String,
      model: model,
      effort: effort,
      mode: mode,
      runId: runId,
    );
  } on _Invalid {
    return null;
  }
}

class _Invalid implements Exception {
  const _Invalid();
}
