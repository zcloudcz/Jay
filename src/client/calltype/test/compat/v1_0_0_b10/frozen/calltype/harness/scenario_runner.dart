// NOT frozen: the wrapper that drives the frozen 1.0.0 build 10 code. It is
// compiled inside the harness package, so every `package:calltype*` import
// below resolves to the vendored release files, never to today's code.
//
// Contract (also in ../../../README.md): the NEW side writes a scenario file,
// this runner plays it against a fresh receiver device of the old release
// and writes what the old app ended up with. Payloads cross the boundary as
// the plaintext JSON string a new sender encrypts; the frozen side encrypts
// it with the release's own Double Ratchet code, so the receiver decrypts,
// decodes and applies it exactly as an installed build 10 would.

import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

import '../test/helpers/test_device.dart';

/// Version of the scenario/result JSON shape. Bump only additively.
const harnessFormat = 1;

/// The server as the old receiver sees it: group members and the
/// `GET /groups/{id}` record (topic checks), from the scenario's `groups`.
class ScenarioApi extends ApiClient {
  ScenarioApi(this.groups) : super(baseUrl: 'http://unused');

  final Map<String, dynamic> groups;

  Map<String, dynamic> _group(String groupId) =>
      (groups[groupId] as Map?)?.cast<String, dynamic>() ?? const {};

  @override
  Future<List<String>> getGroupMembers(String groupId) async => [
    for (final m in (_group(groupId)['members'] as List? ?? const [])) '$m',
  ];

  @override
  Future<GroupDetails> getGroup(String groupId) async => GroupDetails.fromJson(
    groupId,
    (_group(groupId)['details'] as Map?)?.cast<String, dynamic>() ?? const {},
  );

  @override
  Future<Map<String, dynamic>?> getDeviceList(String deviceId) async => null;
}

/// Runs every scenario of [input] (`{"format":1,"scenarios":[...]}`) and
/// returns `{"format":1,"results":[...]}` in the same order.
Future<Map<String, dynamic>> runScenarios(Map<String, dynamic> input) async {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final results = <Map<String, dynamic>>[];
  for (final scenario in (input['scenarios'] as List)) {
    results.add(await runScenario((scenario as Map).cast<String, dynamic>()));
  }
  return {'format': harnessFormat, 'results': results};
}

/// One scenario: a fresh receiver (`receiver`, default `bob`) and fresh
/// sender devices, then `steps` in order:
///
/// - `{"op":"inbound","from","messageId","plaintext","groupId"?,
///   "senderPrimaryId"?}`: `from` encrypts `plaintext` (a string, or a JSON
///   object that is encoded) to the receiver, which gets it from the hub
///   stream exactly as a live delivery.
/// - `{"op":"redeliver","step":<index of an inbound step>}`: the same
///   delivery again (a lost ack).
/// - `{"op":"importBackup","backup":<object or string>,
///   "mergeContacts"?}`: the release's `importBackup` on the receiver.
/// - `{"op":"sql","statement"}`: raw SQL on the receiver (seeding).
Future<Map<String, dynamic>> runScenario(Map<String, dynamic> scenario) async {
  final receiverId = scenario['receiver'] as String? ?? 'bob';
  final receiver = await TestDevice.create(receiverId);
  final senders = <String, TestDevice>{};
  final api = ScenarioApi(
    (scenario['groups'] as Map?)?.cast<String, dynamic>() ?? const {},
  );
  final transport = StreamController<Map<String, dynamic>>();
  final acks = <String>[];
  final errors = <String>[];
  final inbox = MessageInboxService(
    database: receiver.db,
    sessionManager: receiver.sessions,
    directory: () => receiver.directory,
    incomingMessages: transport.stream,
    apiClient: api,
    acknowledge: (sender, id) async => acks.add(id),
  );
  final errorSub = inbox.errors.listen((e) => errors.add(e.toString()));
  inbox.start();

  Future<TestDevice> sender(String id) async {
    final existing = senders[id];
    if (existing != null) return existing;
    final device = await TestDevice.create(id);
    await device.sessions.initiateSession(
      receiverId,
      await receiver.keyBundle(),
    );
    return senders[id] = device;
  }

  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(receiver.db).run(() async {});
  }

  final steps = (scenario['steps'] as List? ?? const [])
      .map((s) => (s as Map).cast<String, dynamic>())
      .toList();
  final deliveries = <int, Map<String, dynamic>>{};
  final outcomes = <Map<String, dynamic>>[];
  for (var i = 0; i < steps.length; i++) {
    final step = steps[i];
    final acksBefore = acks.length;
    final errorsBefore = errors.length;
    final outcome = <String, dynamic>{'step': i, 'op': step['op']};
    switch (step['op']) {
      case 'inbound':
        final from = await sender(step['from'] as String);
        final plaintext = step['plaintext'];
        final envelope = await from.sessions.encryptMessage(
          receiverId,
          plaintext is String ? plaintext : jsonEncode(plaintext),
        );
        final delivery = {
          'messageId': step['messageId'],
          'senderId': from.id,
          'encryptedBody': base64Encode(utf8.encode(envelope)),
          'groupId': step['groupId'],
          if (step['senderPrimaryId'] != null)
            'senderPrimaryId': step['senderPrimaryId'],
        };
        deliveries[i] = delivery;
        transport.add(delivery);
        await settle();
        outcome['messageId'] = step['messageId'];
      case 'redeliver':
        final delivery = deliveries[step['step'] as int]!;
        transport.add(delivery);
        await settle();
        outcome['messageId'] = delivery['messageId'];
      case 'importBackup':
        final backup = step['backup'];
        try {
          await importBackup(
            receiver.db,
            backup is String ? jsonDecode(backup) : backup,
            mergeContacts: step['mergeContacts'] == true,
          );
        } catch (e) {
          outcome['error'] = e.toString();
        }
      case 'sql':
        await receiver.db.customStatement(step['statement'] as String);
      default:
        throw ArgumentError('Unknown step op: ${step['op']}');
    }
    // An inbox failure is reported on `errors`, the message stays unacked.
    if (step['op'] == 'inbound' || step['op'] == 'redeliver') {
      outcome['acked'] = acks.length > acksBefore;
      if (errors.length > errorsBefore) {
        outcome['error'] = errors.sublist(errorsBefore).join('; ');
      }
    }
    outcomes.add(outcome);
  }

  final tables = await dumpTables(receiver.db);
  await errorSub.cancel();
  await inbox.dispose();
  await transport.close();
  for (final device in senders.values) {
    await device.close();
  }
  await receiver.close();
  return {
    'name': scenario['name'],
    'receiver': receiverId,
    'steps': outcomes,
    'acks': acks,
    'errors': errors,
    'tables': tables,
  };
}

/// Every table of the release schema as JSON rows (drift's `toJson`; bytes
/// as base64, dates as drift serializes them).
Future<Map<String, dynamic>> dumpTables(AppDatabase db) async {
  final out = <String, dynamic>{};
  for (final table in db.allTables) {
    final rows = await db.select(table).get();
    out[table.actualTableName] = [
      for (final row in rows)
        _jsonSafe((row as DataClass).toJson()) as Map<String, dynamic>,
    ];
  }
  return out;
}

Object? _jsonSafe(Object? value) => switch (value) {
  Uint8List bytes => base64Encode(bytes),
  DateTime date => date.toUtc().toIso8601String(),
  Map map => {for (final e in map.entries) '${e.key}': _jsonSafe(e.value)},
  List list => [for (final e in list) _jsonSafe(e)],
  _ => value,
};
