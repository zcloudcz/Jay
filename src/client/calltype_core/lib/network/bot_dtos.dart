/// Bot command list (`PUT/GET /devices/{id}/bot-commands`), see
/// docs/superpowers/specs/2026-11-05-agent-messaging-contract.md section 4,
/// and the bot's advertised run options (spaces arch-steering-model.md 2.2).
library;

import 'package:calltype_protocol/messaging/run_options.dart'
    show runEffortPattern, runModelIdPattern;
import 'package:calltype_protocol/messaging/run_state.dart' show SteerSupport;

export 'package:calltype_protocol/messaging/run_state.dart' show SteerSupport;

/// One "/" command a bot offers, public metadata like its display name.
class BotCommand {
  const BotCommand({required this.command, required this.description});

  /// `^[a-z0-9_]{1,32}$`, without the leading slash.
  final String command;

  /// 1..100 characters after trim.
  final String description;

  static final commandPattern = RegExp(r'^[a-z0-9_]{1,32}$');

  /// Same rules the server enforces; lets a sender fail early and lets the
  /// app skip a bad entry instead of trusting the server blindly.
  bool get isValid {
    final d = description.trim();
    return commandPattern.hasMatch(command) && d.isNotEmpty && d.length <= 100;
  }

  Map<String, dynamic> toJson() => {
    'command': command,
    'description': description,
  };

  /// Null for a malformed entry. WHY lenient: the list is display-only
  /// metadata; one bad row must not hide the others.
  static BotCommand? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final command = raw['command'];
    final description = raw['description'];
    if (command is! String || description is! String) return null;
    return BotCommand(command: command, description: description);
  }

  /// Reads `{"commands": [...]}`; anything else is an empty list.
  static List<BotCommand> listFromJson(Object? body) {
    final list = body is Map ? body['commands'] : null;
    if (list is! List) return const [];
    return [for (final row in list) ?BotCommand.fromJson(row)];
  }

  @override
  bool operator ==(Object other) =>
      other is BotCommand &&
      other.command == command &&
      other.description == description;

  @override
  int get hashCode => Object.hash(command, description);

  @override
  String toString() => '/$command: $description';
}

/// Operator's declaration where a bot processes data (`data.processing`).
enum BotDataProcessing {
  local,
  remote,
  unknown;

  static BotDataProcessing? fromWire(Object? value) {
    for (final v in values) {
      if (v.name == value) return v;
    }
    return null;
  }
}

/// Operator's declaration how long a bot keeps data (`data.retention`).
enum BotDataRetention {
  none,
  session,
  stored,
  unknown;

  static BotDataRetention? fromWire(Object? value) {
    for (final v in values) {
      if (v.name == value) return v;
    }
    return null;
  }
}

/// One model a bot offers for a single message (`run.model`).
class BotRunModel {
  const BotRunModel({required this.id, required this.label});

  /// `runModelIdPattern`, the value the bot passes to its provider.
  final String id;

  /// 1..40 characters, shown in the picker.
  final String label;

  Map<String, dynamic> toJson() => {'id': id, 'label': label};

  @override
  bool operator ==(Object other) =>
      other is BotRunModel && other.id == id && other.label == label;

  @override
  int get hashCode => Object.hash(id, label);
}

/// The operator's own, unverified data note for the `ask:` disclosure
/// (arch-canvas-search-ask.md). Not a guarantee: the app must label it as
/// "declared by the bot's operator".
class BotRunDataNote {
  const BotRunDataNote({required this.processing, required this.retention});

  final BotDataProcessing processing;
  final BotDataRetention retention;

  Map<String, dynamic> toJson() => {
    'processing': processing.name,
    'retention': retention.name,
  };

  @override
  bool operator ==(Object other) =>
      other is BotRunDataNote &&
      other.processing == processing &&
      other.retention == retention;

  @override
  int get hashCode => Object.hash(processing, retention);
}

/// Run options a bot advertises (`PUT /devices/{id}/bot-run-options`, read
/// as the `run` field of `GET /devices/{id}/bot-commands`), see
/// docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md 2.2.
/// Public plaintext metadata set by the bot's operator, not signed.
class BotRunOptions {
  const BotRunOptions({
    this.models = const [],
    this.efforts = const [],
    this.defaultModel,
    this.defaultEffort,
    this.steer = SteerSupport.queue,
    this.stop = false,
    this.data,
  });

  /// At most [maxModels], ids unique.
  final List<BotRunModel> models;

  /// At most [maxEfforts] distinct `runEffortPattern` ids, one list per bot.
  final List<String> efforts;

  /// One of [models] when set.
  final String? defaultModel;

  /// One of [efforts] when set.
  final String? defaultEffort;

  /// What a steer does while the bot is busy (the server default is
  /// `queue`, the conservative promise).
  final SteerSupport steer;

  /// Whether the bot can stop a running turn.
  final bool stop;

  final BotRunDataNote? data;

  static const maxModels = 20;
  static const maxEfforts = 6;
  static const maxLabelLength = 40;

  /// Same rules the server enforces, so a bot fails before publishing.
  bool get isValid {
    if (models.length > maxModels || efforts.length > maxEfforts) {
      return false;
    }
    final ids = <String>{};
    for (final m in models) {
      final label = m.label.trim();
      if (!runModelIdPattern.hasMatch(m.id) || !ids.add(m.id)) return false;
      if (label.isEmpty || label.length > maxLabelLength) return false;
    }
    if (efforts.toSet().length != efforts.length ||
        !efforts.every(runEffortPattern.hasMatch)) {
      return false;
    }
    if (defaultModel != null && !ids.contains(defaultModel)) return false;
    if (defaultEffort != null && !efforts.contains(defaultEffort)) {
      return false;
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
    'models': [for (final m in models) m.toJson()],
    'efforts': efforts,
    'defaultModel': ?defaultModel,
    'defaultEffort': ?defaultEffort,
    'steer': steer.name,
    'stop': stop,
    if (data != null) 'data': data!.toJson(),
  };

  /// Null for anything that is not an object. WHY lenient (bad rows are
  /// skipped, an unknown steer level reads as `queue`): this is display
  /// metadata, and a newer server or bot may add values; one bad entry must
  /// not hide the model picker. A default that is not listed is dropped.
  static BotRunOptions? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final models = <BotRunModel>[];
    final ids = <String>{};
    final rawModels = raw['models'];
    if (rawModels is List) {
      for (final m in rawModels) {
        if (m is! Map) continue;
        final id = m['id'];
        final label = m['label'];
        if (id is! String || label is! String) continue;
        if (!runModelIdPattern.hasMatch(id) || !ids.add(id)) continue;
        models.add(BotRunModel(id: id, label: label));
      }
    }
    final efforts = <String>[];
    final rawEfforts = raw['efforts'];
    if (rawEfforts is List) {
      for (final e in rawEfforts) {
        if (e is String &&
            runEffortPattern.hasMatch(e) &&
            !efforts.contains(e)) {
          efforts.add(e);
        }
      }
    }
    final defaultModel = raw['defaultModel'];
    final defaultEffort = raw['defaultEffort'];
    final data = raw['data'];
    BotRunDataNote? note;
    if (data is Map) {
      final processing = BotDataProcessing.fromWire(data['processing']);
      final retention = BotDataRetention.fromWire(data['retention']);
      if (processing != null && retention != null) {
        note = BotRunDataNote(processing: processing, retention: retention);
      }
    }
    return BotRunOptions(
      models: models,
      efforts: efforts,
      defaultModel: defaultModel is String && ids.contains(defaultModel)
          ? defaultModel
          : null,
      defaultEffort: defaultEffort is String && efforts.contains(defaultEffort)
          ? defaultEffort
          : null,
      steer: SteerSupport.fromWire(raw['steer']) ?? SteerSupport.queue,
      stop: raw['stop'] == true,
      data: note,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is BotRunOptions &&
      _listEquals(other.models, models) &&
      _listEquals(other.efforts, efforts) &&
      other.defaultModel == defaultModel &&
      other.defaultEffort == defaultEffort &&
      other.steer == steer &&
      other.stop == stop &&
      other.data == data;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(models),
    Object.hashAll(efforts),
    defaultModel,
    defaultEffort,
    steer,
    stop,
    data,
  );
}

/// `GET /devices/{id}/bot-commands`: the "/" menu plus the additive run
/// options ([run] null: none published, or an old server).
class BotMenu {
  const BotMenu({this.commands = const [], this.run});

  final List<BotCommand> commands;
  final BotRunOptions? run;

  static BotMenu fromJson(Object? body) => BotMenu(
    commands: BotCommand.listFromJson(body),
    run: body is Map ? BotRunOptions.fromJson(body['run']) : null,
  );
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
