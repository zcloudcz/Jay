import 'dart:convert';

import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';

import '../../core/storage/secure_storage.dart';
import 'profile_types.dart';
import 'profile_groups.dart';

const profileStorePrefix = 'profile:';
const profileBackupKey = 'profiles';

/// The SQLite file is plaintext. Only authenticated ciphertext goes into it;
/// the independent wrapping key lives in the platform keychain, not in backups.
class ProfileStore {
  ProfileStore(this.db, this.secrets);
  static final _stores = Expando<ProfileStore>();
  static ProfileStore of(AppDatabase db, {SecretStore? secrets}) =>
      _stores[db] ??= ProfileStore(db, secrets ?? SecureStorage());

  final AppDatabase db;
  final SecretStore secrets;
  static const wrappingKey = 'ct_profile_store_key';
  static final _aes = AesGcm.with256bits();
  Future<SecretKey>? _key;
  int generation = 0;

  Future<SecretKey> _getKey() async {
    final pending = _key ??= _loadKey();
    try {
      return await pending;
    } on Object {
      // Keychain access can fail while locked; retry after unlock instead of
      // memoizing the failure for the rest of the app's lifetime.
      if (identical(_key, pending)) _key = null;
      rethrow;
    }
  }

  Future<SecretKey> _loadKey() async {
    final saved = await secrets.read(wrappingKey);
    if (saved != null) {
      final bytes = base64Decode(saved);
      if (bytes.length != 32) throw const FormatException('Profile store key');
      return SecretKey(bytes);
    }
    final key = await _aes.newSecretKey();
    final encoded = base64Encode(await key.extractBytes());
    await secrets.write(wrappingKey, encoded);
    if (await secrets.read(wrappingKey) != encoded) {
      throw StateError('Profile store key write not confirmed');
    }
    return key;
  }

  Future<Map<String, dynamic>?> read(String name) async {
    final row =
        await (db.select(db.backupState)
              ..where((s) => s.key.equals('$profileStorePrefix$name')))
            .getSingleOrNull();
    if (row == null) return null;
    if (row.value.length > 400000) {
      throw const FormatException('Profile record too large');
    }
    final bytes = base64Decode(row.value);
    if (bytes.length < 29 || bytes[0] != 1) {
      throw const FormatException('Profile store format');
    }
    final plain = await _aes.decrypt(
      SecretBox(
        bytes.sublist(13, bytes.length - 16),
        nonce: bytes.sublist(1, 13),
        mac: Mac(bytes.sublist(bytes.length - 16)),
      ),
      secretKey: await _getKey(),
      aad: utf8.encode('jay-profile-store-v1|$name'),
    );
    return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
  }

  Future<void> write(String name, Map<String, Object?> value) async {
    final plain = utf8.encode(jsonEncode(value));
    if (plain.length > 280000) throw ArgumentError('Profile record too large');
    final box = await _aes.encrypt(
      plain,
      secretKey: await _getKey(),
      aad: utf8.encode('jay-profile-store-v1|$name'),
    );
    await db
        .into(db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: '$profileStorePrefix$name',
            value: base64Encode([
              1,
              ...box.nonce,
              ...box.cipherText,
              ...box.mac.bytes,
            ]),
          ),
        );
  }

  Future<void> delete(String name) async {
    await (db.delete(
      db.backupState,
    )..where((s) => s.key.equals('$profileStorePrefix$name'))).go();
  }

  Future<ProfileRecord?> record(String owner) async =>
      ProfileRecord.parse(await read('record:$owner'));

  /// Caller serializes updates with the inbox transaction or runtime queue.
  /// Equal versions never overwrite keys, so a replay cannot replace a photo.
  Future<bool> accept(String owner, ProfileRecord record) async {
    if (!ProfileCipher.validId(owner) || !await record.valid()) return false;
    return db.transaction(() async {
      final existing = await this.record(owner);
      if (existing != null && existing.grant.version >= record.grant.version) {
        // A descriptor may arrive before the same revision's own ciphertext.
        // Enrich it without letting an equal-version replay replace its key.
        if (existing.grant.encode() != record.grant.encode() ||
            existing.ciphertext != null ||
            record.ciphertext == null) {
          return false;
        }
      }
      if (record.ciphertext != null) {
        try {
          if (await record.decrypt(owner) == null) return false;
        } on SecretBoxAuthenticationError {
          return false;
        } on FormatException {
          return false;
        }
      }
      await write('record:$owner', record.toJson());
      return true;
    });
  }

  Future<Map<String, Object?>> export() async {
    final rows = await (db.select(
      db.backupState,
    )..where((s) => s.key.like('${profileStorePrefix}record:%'))).get();
    return {
      'v': 1,
      'records': [
        for (final row in rows)
          if (await record(
                row.key.substring('${profileStorePrefix}record:'.length),
              )
              case final record?)
            {
              'owner': row.key.substring('${profileStorePrefix}record:'.length),
              ...record.toJson(),
            },
      ],
    };
  }

  /// Optional additive backup/history section. Pending publications and served
  /// markers never travel: restored state must reconcile with the server first.
  Future<void> import(Object? section) async {
    if (section is! Map || section['v'] != 1 || section['records'] is! List) {
      return;
    }
    for (final row in (section['records'] as List).take(10000)) {
      if (row is! Map || row['owner'] is! String) continue;
      try {
        final record = ProfileRecord.parse(row);
        if (record != null) await accept(row['owner'] as String, record);
      } on FormatException {
        // Bad optional rows do not prevent restoring conversation history.
      } on SecretBoxAuthenticationError {
        // The rest of the archive can still be useful.
      }
    }
  }

  Future<void> wipe() async {
    generation++;
    await (db.delete(db.backupState)..where(
          (s) =>
              s.key.like('$profileStorePrefix%') |
              s.key.like('$profileGroupPrefix%'),
        ))
        .go();
    // Forget the memoized key too: account deletion can clear the keychain.
    _key = null;
  }
}
