// Steering, stop and per-message model of the Hermes bridge
// (docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md 3.3,
// 3.4, 3.5).
//
// Verified against the Hermes API server of the installed version (source
// `gateway/platforms/api_server.py` and `api_server_runs.py`), never
// guessed:
// - every SSE frame of `POST /api/sessions/{id}/chat/stream` carries the
//   turn's `run_id` (`_SessionEventQueue.payload`), and the run is
//   registered for the `/v1/runs/{run_id}` control routes under the same
//   API key;
// - `POST /v1/runs/{run_id}/steer {"input": text}` injects guidance into
//   the running agent: 200 `{"accepted": true}`, 409
//   `run_not_accepting_steer` / `steer_not_accepted` when it cannot;
// - `POST /v1/runs/{run_id}/stop` interrupts it: 200 `{"status":
//   "stopping"}` (or the terminal status when it already ended);
// - the session chat body takes a one-off `model` and
//   `model_options.reasoning.effort` that are NOT persisted on the session
//   unless `require_model_lock` is set (`_persist_session_runtime_lock`).
// An older Hermes without these routes answers 404/405: steering falls back
// to the queue and a stop only stops listening (`detached`).
import 'dart:async';

import 'package:calltype_bot/calltype_bot.dart';

/// `HERMES_STEER`: what a message for a busy conversation does.
enum HermesSteer {
  /// Default: it waits for the running turn (always correct).
  queue,

  /// Injected into the running Hermes run (`/v1/runs/{id}/steer`).
  native,

  /// The initiator's follow-up stops the run and one new turn answers both
  /// (the runtime's `restart`).
  interrupt,
}

/// Parses `HERMES_STEER`; unset = [HermesSteer.queue]. A typo is refused
/// (a silent fallback would hide the operator's intent).
HermesSteer parseHermesSteer(String? raw) {
  final v = raw?.trim().toLowerCase() ?? '';
  if (v.isEmpty) return HermesSteer.queue;
  for (final s in HermesSteer.values) {
    if (s.name == v) return s;
  }
  throw FormatException(
    'HERMES_STEER must be queue, native or interrupt, not "$raw".',
  );
}

/// The steering level the runtime and the app see for [steer].
SteerSupport steerSupportOfHermes(HermesSteer steer) => switch (steer) {
  HermesSteer.queue => SteerSupport.queue,
  HermesSteer.native => SteerSupport.native,
  HermesSteer.interrupt => SteerSupport.restart,
};

/// `HERMES_MODELS=id:Label;id:Label` (3.5). Unset = no model choice. The
/// label follows the LAST colon (a model id may contain one).
List<BotRunModel> parseHermesModels(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return const [];
  final models = <BotRunModel>[];
  for (final part in value.split(';')) {
    final item = part.trim();
    if (item.isEmpty) continue;
    final cut = item.lastIndexOf(':');
    final id = (cut < 0 ? item : item.substring(0, cut)).trim();
    final label = (cut < 0 ? item : item.substring(cut + 1)).trim();
    if (!runModelIdPattern.hasMatch(id)) {
      throw FormatException('HERMES_MODELS: "$id" is not a valid model id.');
    }
    if (label.isEmpty || label.length > BotRunOptions.maxLabelLength) {
      throw FormatException(
        'HERMES_MODELS: the label of "$id" must have 1 to '
        '${BotRunOptions.maxLabelLength} characters.',
      );
    }
    if (models.any((m) => m.id == id)) {
      throw FormatException('HERMES_MODELS: "$id" is listed twice.');
    }
    models.add(BotRunModel(id: id, label: label));
  }
  if (models.length > BotRunOptions.maxModels) {
    throw FormatException(
      'HERMES_MODELS: at most ${BotRunOptions.maxModels} models.',
    );
  }
  return models;
}

/// `HERMES_EFFORTS=low,medium,high` (3.5); unset = none.
List<String> parseHermesEfforts(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return const [];
  final efforts = <String>[];
  for (final part in value.split(',')) {
    final e = part.trim();
    if (e.isEmpty) continue;
    if (!runEffortPattern.hasMatch(e)) {
      throw FormatException('HERMES_EFFORTS: "$e" is not a valid effort.');
    }
    if (!efforts.contains(e)) efforts.add(e);
  }
  if (efforts.length > BotRunOptions.maxEfforts) {
    throw FormatException(
      'HERMES_EFFORTS: at most ${BotRunOptions.maxEfforts} efforts.',
    );
  }
  return efforts;
}

/// What the bridge publishes with `setRunOptions` (2.2): models and
/// efforts only from the operator's lists, `stop` always (the runtime
/// handles `/stop`), the default model = the first listed.
BotRunOptions hermesRunOptions({
  required HermesSteer steer,
  List<BotRunModel> models = const [],
  List<String> efforts = const [],
  BotRunDataNote? data,
}) => BotRunOptions(
  models: models,
  efforts: efforts,
  defaultModel: models.isEmpty ? null : models.first.id,
  steer: steerSupportOfHermes(steer),
  stop: true,
  data: data,
);

/// The run control routes of the Hermes API ([HermesClient] in production,
/// a fake in tests).
abstract interface class HermesRunApi {
  /// The Hermes run id of the turn now streaming for [conversationKey]
  /// (from its first SSE frame), or null (not started yet, no streaming).
  String? runIdOf(String conversationKey);

  /// Model and effort for the NEXT turn of [conversationKey] only.
  void chooseNext(String conversationKey, {String? model, String? effort});

  /// `POST /v1/runs/{runId}/steer`: true = accepted by the running agent.
  Future<bool> steer(String runId, String text);

  /// `POST /v1/runs/{runId}/stop`: true = Hermes took the stop (the stream
  /// then ends); false = no such route or run (only stop listening).
  Future<bool> stop(String runId);
}

/// One turn's cancel bookkeeping: a cancel either asked Hermes to stop
/// (the stream ends by itself) or, without a run id or a stop route, only
/// stops listening, which the runtime reports as `detached`.
class HermesTurnCancel {
  HermesTurnCancel(this._api, this._key, {void Function(String)? log})
    : _log = log ?? ((_) {});

  final HermesRunApi? _api;
  final String _key;
  final void Function(String) _log;
  final _stopListening = Completer<void>();

  /// True once a cancel could only stop listening (Hermes may finish the
  /// turn in the background; its late output is dropped by run id).
  bool get detached => _detached;
  bool _detached = false;

  /// Completes when the turn must stop reading the stream.
  Future<void> get stopListening => _stopListening.future;

  /// [RunControl.cancel] of the turn.
  Future<void> cancel() async {
    final runId = _api?.runIdOf(_key);
    var stopped = false;
    if (runId != null) {
      try {
        stopped = await _api!.stop(runId);
      } catch (e) {
        _log('Hermes stop of run $runId failed: ${e.runtimeType}');
      }
    }
    if (!stopped) {
      _detached = true;
      if (!_stopListening.isCompleted) _stopListening.complete();
    }
  }

  /// [RunControl.inject] for `native`: false (the runtime queues the
  /// message) without a run id or when Hermes refuses.
  Future<bool> inject(String text) async {
    final runId = _api?.runIdOf(_key);
    if (runId == null) return false;
    try {
      return await _api!.steer(runId, text);
    } catch (e) {
      _log('Hermes steer of run $runId failed: ${e.runtimeType}');
      return false;
    }
  }
}

/// [events] until [stop] completes: the subscription is cancelled then
/// (for the SSE stream that closes the connection).
Stream<T> untilStopped<T>(Stream<T> events, Future<void> stop) {
  late final StreamController<T> out;
  StreamSubscription<T>? sub;
  out = StreamController<T>(
    onListen: () {
      sub = events.listen(
        out.add,
        onError: out.addError,
        onDone: () {
          if (!out.isClosed) out.close();
        },
      );
      stop.then((_) {
        if (out.isClosed) return;
        unawaited(sub?.cancel());
        unawaited(out.close());
      });
    },
    onPause: () => sub?.pause(),
    onResume: () => sub?.resume(),
    onCancel: () => sub?.cancel(),
  );
  return out.stream;
}

/// The `stop` entry of the "/" menu (3.4).
const stopBotCommand = BotCommand(
  command: 'stop',
  description: 'Stop the current task (/stop all: also the queue)',
);

/// True when the operator's `BOT_COMMANDS` defines its own `/stop`: the
/// runtime then leaves `/stop` to Hermes (`BusyPolicy.stopCommand` false).
bool definesStop(List<BotCommand> commands) =>
    commands.any((c) => c.command == 'stop');

/// [commands] plus [stopBotCommand] unless the operator defined `stop`.
List<BotCommand> withStopCommand(List<BotCommand> commands) =>
    definesStop(commands) ? commands : [...commands, stopBotCommand];
