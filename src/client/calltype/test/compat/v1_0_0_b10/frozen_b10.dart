// Calls the frozen Jay 1.0.0 build 10 receiver (package S03 of the spaces
// work, see README.md next to this file) from today's test suite.
//
// WHY a child process: the frozen files import `package:calltype_core/...`
// and `package:calltype/...`. Inside this package those names are today's
// code, so the old receiver can only run in its own package (frozen/calltype,
// whose dependencies point at the frozen copies). Today's code writes the
// payloads and backup files; the old code reads them; JSON files carry them
// across.

import 'dart:convert';
import 'dart:io';

/// The harness package, relative to the app package root (the working
/// directory of `flutter test`).
const frozenHarnessDir = 'test/compat/v1_0_0_b10/frozen/calltype';

/// One receiver device of the old release and what happens to it, in order.
/// See `frozen/calltype/harness/scenario_runner.dart` for the step contract.
class FrozenScenario {
  FrozenScenario(this.name, {this.receiver = 'bob'});

  final String name;

  /// Device id of the old receiver (also its identity: a single device).
  final String receiver;
  final Map<String, Object?> _groups = {};
  final List<Map<String, Object?>> _steps = [];

  /// The server's view of a group: members (`GET /groups/{id}/members`)
  /// and the raw `GET /groups/{id}` record (topic checks).
  void group(
    String groupId, {
    required List<String> members,
    Map<String, Object?> details = const {},
  }) {
    _groups[groupId] = {'members': members, 'details': details};
  }

  /// [from] encrypts [plaintext] (the exact payload string a sender passes
  /// to the session; a map is JSON-encoded) and the hub delivers it.
  /// Returns the step index (for [redeliver]).
  int inbound({
    required String from,
    required String messageId,
    required Object plaintext,
    String? groupId,
    String? senderPrimaryId,
  }) => _add({
    'op': 'inbound',
    'from': from,
    'messageId': messageId,
    'plaintext': plaintext,
    'groupId': groupId,
    'senderPrimaryId': ?senderPrimaryId,
  });

  /// The delivery of step [step] again, byte for byte (a lost ack).
  int redeliver(int step) => _add({'op': 'redeliver', 'step': step});

  /// The release's `importBackup` on the receiver database.
  int importBackup(Object backup, {bool mergeContacts = false}) => _add({
    'op': 'importBackup',
    'backup': backup,
    'mergeContacts': mergeContacts,
  });

  /// Raw SQL on the receiver database (seeding state).
  int sql(String statement) => _add({'op': 'sql', 'statement': statement});

  int _add(Map<String, Object?> step) {
    _steps.add(step);
    return _steps.length - 1;
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'receiver': receiver,
    'groups': _groups,
    'steps': _steps,
  };
}

/// What the old receiver ended up with after one [FrozenScenario].
class FrozenResult {
  FrozenResult(this.json);

  final Map<String, dynamic> json;

  String get name => json['name'] as String;

  /// Per step: `op`, `messageId`, `acked` (inbound and redeliver) and
  /// `error` (the inbox error, or the importer's exception).
  List<Map<String, dynamic>> get steps =>
      (json['steps'] as List).cast<Map<String, dynamic>>();

  Map<String, dynamic> step(int index) => steps[index];

  /// Message ids acknowledged to the server, in order.
  List<String> get acks => (json['acks'] as List).cast<String>();

  /// Rows of a table of the release schema, as drift's `toJson` (camelCase
  /// keys, bytes base64, dates as epoch milliseconds).
  List<Map<String, dynamic>> rows(String table) =>
      ((json['tables'] as Map)[table] as List).cast<Map<String, dynamic>>();

  List<Map<String, dynamic>> get messages => rows('messages');
  List<Map<String, dynamic>> get conversations => rows('conversations');
  List<Map<String, dynamic>> get contacts => rows('contacts');

  Map<String, dynamic>? message(String id) =>
      messages.where((m) => m['id'] == id).firstOrNull;

  Map<String, dynamic>? conversation(String id) =>
      conversations.where((c) => c['id'] == id).firstOrNull;
}

/// Runs [scenarios] through the frozen receiver in ONE child `flutter test`
/// (each compile costs tens of seconds, so batch scenarios per test file).
Future<List<FrozenResult>> runFrozenB10(List<FrozenScenario> scenarios) async {
  final harness = Directory(frozenHarnessDir).absolute;
  if (!harness.existsSync()) {
    throw StateError(
      'Run from src/client/calltype: ${harness.path} does not exist',
    );
  }
  final flutter = _flutterExecutable();
  // Two test files may start the harness at the same time; pub get and the
  // build directory are not safe for parallel runs in one package.
  final lock = await File(
    '${harness.path}/.dart_tool/compat.lock',
  ).create(recursive: true).then((f) => f.open(mode: FileMode.write));
  await lock.lock(FileLock.blockingExclusive);
  final work = await Directory.systemTemp.createTemp('jay-compat-');
  try {
    await _ensurePubGet(flutter, harness);
    final input = File('${work.path}/in.json');
    final output = File('${work.path}/out.json');
    await input.writeAsString(
      jsonEncode({
        'format': 1,
        'scenarios': [for (final s in scenarios) s.toJson()],
      }),
    );
    final run = await Process.run(
      flutter,
      ['test', '--no-pub', 'harness/run_scenarios.dart'],
      workingDirectory: harness.path,
      environment: {'JAY_COMPAT_IN': input.path, 'JAY_COMPAT_OUT': output.path},
    );
    if (run.exitCode != 0 || !output.existsSync()) {
      throw StateError(
        'Frozen receiver failed (exit ${run.exitCode}):\n'
        '${run.stdout}\n${run.stderr}',
      );
    }
    final result = jsonDecode(await output.readAsString()) as Map;
    return [
      for (final r in result['results'] as List)
        FrozenResult((r as Map).cast<String, dynamic>()),
    ];
  } finally {
    await work.delete(recursive: true);
    await lock.unlock();
    await lock.close();
  }
}

String _flutterExecutable() {
  // The flutter tool exports FLUTTER_ROOT to the processes it starts.
  final root = Platform.environment['FLUTTER_ROOT'];
  final name = Platform.isWindows ? 'flutter.bat' : 'flutter';
  if (root != null && File('$root/bin/$name').existsSync()) {
    return '$root/bin/$name';
  }
  return name;
}

Future<void> _ensurePubGet(String flutter, Directory harness) async {
  final config = File('${harness.path}/.dart_tool/package_config.json');
  final lockFile = File('${harness.path}/pubspec.lock');
  if (config.existsSync() &&
      !lockFile.lastModifiedSync().isAfter(config.lastModifiedSync())) {
    return;
  }
  // Offline first: the locked versions are usually in the pub cache already.
  for (final args in [
    ['pub', 'get', '--offline'],
    ['pub', 'get'],
  ]) {
    final run = await Process.run(
      flutter,
      args,
      workingDirectory: harness.path,
    );
    if (run.exitCode == 0) return;
  }
  throw StateError('flutter pub get failed in ${harness.path}');
}
