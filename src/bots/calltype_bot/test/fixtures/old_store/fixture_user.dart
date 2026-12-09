// A human device whose keys and sessions live in files, so a fixture can
// keep it across runs. Used by make_old_store_test.dart (run against the
// PREVIOUS runtime, see README.md) and by old_store_test.dart.
import 'dart:convert';
import 'dart:io';

import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:drift/native.dart';

class FileBackedStore extends SecretStore {
  FileBackedStore(this.values);

  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class FixtureUser {
  FixtureUser._(this.id, this.dir, this.store, this.db)
    : keys = KeyManager(secureStorage: store) {
    sessions = SessionManager(store: DriftProtocolStore(db), keyManager: keys);
  }

  final String id;
  final Directory dir;
  final FileBackedStore store;
  final AppDatabase db;
  final KeyManager keys;
  late final SessionManager sessions;

  /// Opens (or starts) the user kept in `alice.json` / `alice.sqlite` of
  /// [dir].
  static Future<FixtureUser> open(String id, Directory dir) async {
    final json = File('${dir.path}/alice.json');
    final values = await json.exists()
        ? (jsonDecode(await json.readAsString()) as Map).cast<String, String>()
        : <String, String>{};
    return FixtureUser._(
      id,
      dir,
      FileBackedStore(values),
      AppDatabase(NativeDatabase(File('${dir.path}/alice.sqlite'))),
    );
  }

  /// The hub's ReceiveMessage payload of a message to the bot (as in the
  /// helpers' FakeUser.messageTo).
  Future<Map<String, dynamic>> messageTo(
    String botId,
    Map<String, dynamic> botBundle,
    String text, {
    required String messageId,
    String? groupId,
    Map<String, dynamic> extra = const {},
  }) async {
    if (!await sessions.hasSession(botId)) {
      await sessions.initiateSession(botId, botBundle);
    }
    final envelope = await sessions.encryptMessage(
      botId,
      jsonEncode({
        'v': 1,
        'id': messageId,
        'body': text,
        'type': 'text',
        'groupId': groupId,
        'groupName': groupId == null ? null : 'Team',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        ...extra,
      }),
    );
    return {
      'senderId': id,
      'messageId': messageId,
      'groupId': groupId,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
    };
  }

  Future<void> close() async {
    await File(
      '${dir.path}/alice.json',
    ).writeAsString(jsonEncode(store.values));
    await db.close();
  }
}
