import 'package:calltype_core/storage/database.dart';

import '../devices/device_service.dart' show companionOfKey;
import 'profile_store.dart';
import 'profile_types.dart';

/// The archive's own-record provenance is separate from the peer snapshot wire
/// format. A peer/own-device control must never request adoption as a new self.
Future<String?> _localIdentity(ProfileStore store) async {
  final device = await store.secrets.getDeviceId();
  if (device == null || !ProfileCipher.validId(device)) return null;
  final companion = await (store.db.select(
    store.db.backupState,
  )..where((s) => s.key.equals(companionOfKey))).getSingleOrNull();
  final identity = companion?.value ?? device;
  return ProfileCipher.validId(identity) ? identity : null;
}

Future<Map<String, Object?>> buildProfileArchive(AppDatabase db) async {
  final store = ProfileStore.of(db);
  final section = await store.export();
  // An installation without profiles has no ownership to archive. Do not
  // require a platform keychain just to back up ordinary chat history.
  if ((section['records'] as List).isEmpty) return section;
  final identity = await _localIdentity(store);
  return {...section, 'ownIdentity': ?identity};
}

/// Only an explicit cloud restore may schedule adoption onto a fresh identity.
/// History imports and incoming snapshots retain their original attribution.
Future<void> importProfileArchive(
  AppDatabase db,
  Object? section, {
  required bool adoptOwn,
}) async {
  final store = ProfileStore.of(db);
  await store.import(section);
  if (!adoptOwn || section is! Map || section['v'] != 1) return;
  final source = section['ownIdentity'];
  if (source is! String || !ProfileCipher.validId(source)) return;
  // Never infer ownership from a peer record, list order or a display name.
  // Require the self record in THIS archive, including authenticated bytes.
  final rows = section['records'];
  if (rows is! List) return;
  for (final row in rows.take(10000)) {
    if (row is! Map || row['owner'] != source) continue;
    final record = ProfileRecord.parse(row);
    if (record == null || record.grant.removed || record.ciphertext == null) {
      return;
    }
    try {
      if (await record.decrypt(source) == null) return;
    } on Object {
      return;
    }
    // Empty or unusable optional sections must not require keychain access.
    final target = await _localIdentity(store);
    if (target == null || source == target) return;
    if (await store.record(target) != null ||
        await store.read('pending:$target') != null ||
        await store.read('adopt:$target') != null) {
      return;
    }
    // Keep the original encrypted bytes until metadata can be reconciled.
    // Runtime checks the new identity's server tombstone before publication.
    await store.write('adopt:$target', {'owner': source, ...record.toJson()});
    return;
  }
}
