import 'dart:convert';
import 'package:calltype_core/storage/database.dart';
import 'profile_store.dart';
import 'profile_types.dart';

/// Runs inside the inbox transaction, after sender keys and identity routing
/// have been verified. No plaintext control body is journaled in backup_state.
Future<void> applyProfileControl({
  required AppDatabase db,
  required String type,
  required String body,
  required String senderIdentity,
  required bool own,
  required String? groupId,
}) async {
  if (groupId != null) return;
  final store = ProfileStore.of(db);
  if (type == profileSyncType) {
    if (!own || body.length > 4 * 1024 * 1024) return;
    try {
      await store.import(jsonDecode(body));
    } on FormatException {
      // A malformed optional snapshot is acknowledged, not a chat message.
    }
    return;
  }
  if (type != profileType || own) return;
  final blocked = await (db.select(
    db.backupState,
  )..where((s) => s.key.equals('block:$senderIdentity'))).getSingleOrNull();
  if (blocked != null) return;
  final contact = await (db.select(
    db.contacts,
  )..where((c) => c.deviceId.equals(senderIdentity))).getSingleOrNull();
  if (contact?.isBot == true) return;
  final grant = ProfileGrant.decode(body);
  if (grant != null) await store.accept(senderIdentity, ProfileRecord(grant));
}
