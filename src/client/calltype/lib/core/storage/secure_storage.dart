import 'dart:convert';
import 'dart:math';

import 'dart:async';

import 'package:calltype_core/storage/secret_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../diag/diag.dart';
import '../network/push/push_key_store.dart';

/// Moves Jay's iOS keychain items from "readable while the phone is
/// unlocked" to "readable after the first unlock" (spec
/// 2026-12-21-call-ring-fix-and-bug-report, D12c), once per installation.
///
/// WHY: a call that reaches a LOCKED iPhone with Jay swiped away starts
/// the app without a screen. Answering needs the device secret (token),
/// the database key and the identity keys, and up to 1.8.1 they were
/// keychain items of the class "when unlocked": unreadable exactly then,
/// so the call could only be turned into a notification. The same class
/// stopped a suspended, locked app from renewing an expired token.
/// "After first unlock" is what messengers that ring on the lock screen
/// use; the items stay in encrypted device backups as before (not
/// "this device only": a phone restored from a backup must keep opening
/// its restored database).
///
/// HOW, and why so carefully: flutter_secure_storage adds the class to
/// every keychain query, so an item of the old class is "not found" under
/// the new options, and the keychain refuses a second item with the same
/// name in another class. An item therefore has to be deleted and added
/// again. A crash in between must never lose the identity, so each value
/// is first parked under a second name in the new class, read back, and
/// only then moved; a later start finishes an interrupted move from the
/// parked copy. Until the marker item says the move is complete, every
/// read falls back to the parked copy and then to the old class, where a
/// locked phone fails exactly as it did before (never a silent "no such
/// item", which the app would take for "no identity").
///
/// The marker is also what the native VoIP push handler checks before it
/// starts the engine on a locked phone (AppDelegate, IdentityKeychain).
///
/// Other platforms: nothing happens, [run] calls straight through.
class IosKeychainClass {
  IosKeychainClass({
    FlutterSecureStorage? storage,
    bool? ios,
    Future<bool> Function()? unlocked,
  }) : _storage = storage ?? const FlutterSecureStorage(),
       _iosOverride = ios,
       _unlockedOverride = unlocked;

  /// One per isolate: every [SecureStorage] of the app shares the state.
  static final shared = IosKeychainClass();

  final FlutterSecureStorage _storage;
  final bool? _iosOverride;
  final Future<bool> Function()? _unlockedOverride;

  bool get _ios =>
      _iosOverride ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);

  /// Marker item; the same name and class are read in AppDelegate.swift.
  static const markerKey = 'ct_keychain_class';
  static const parkPrefix = 'ct_park_';

  /// The class of every item since 1.9.0 (ignored off iOS).
  static const now = IOSOptions(
    accessibility: KeychainAccessibility.first_unlock,
  );

  /// The class up to 1.8.1: the plugin's default.
  static const before = IOSOptions(
    accessibility: KeychainAccessibility.unlocked,
  );

  bool _moved = false;
  Future<void> _tail = Future.value();

  /// Runs [op], telling it whether every item is in the new class. While
  /// that is not so, operations run one at a time behind the next attempt
  /// to move, so a fallback read never sees a half-moved item.
  Future<T> run<T>(Future<T> Function(bool moved) op) async {
    if (_moved) return op(true);
    final previous = _tail;
    final gate = Completer<void>();
    _tail = gate.future;
    await previous;
    try {
      if (!_moved) _moved = await _move();
      return await op(_moved);
    } finally {
      gate.complete();
    }
  }

  Future<bool> _unlocked() async {
    final override = _unlockedOverride;
    if (override != null) return override();
    // Null off the method channel implementation: treated as locked.
    return await _storage.isCupertinoProtectedDataAvailable() ?? false;
  }

  Future<bool> _move() async {
    if (!_ios) return true;
    var count = 0;
    try {
      if (await _storage.read(key: markerKey, iOptions: now) == '1') {
        return true;
      }
      // Only on an unlocked phone: that is when the old class can be
      // listed for certain. A locked phone keeps the fallback reads for
      // this run and the next operation tries again.
      if (!await _unlocked()) return false;
      // 1. Finish what an earlier run started.
      final current = await _storage.readAll(iOptions: now);
      for (final entry in current.entries) {
        if (!entry.key.startsWith(parkPrefix)) continue;
        final key = entry.key.substring(parkPrefix.length);
        if (!current.containsKey(key)) {
          await _storage.delete(key: key, iOptions: now);
          await _put(key, entry.value);
        }
        await _storage.delete(key: entry.key, iOptions: now);
      }
      // 2. Move every item of the old class.
      final old = await _storage.readAll(iOptions: before);
      for (final entry in old.entries) {
        await _put('$parkPrefix${entry.key}', entry.value);
        // Deletes the item whatever its class (the plugin drops the
        // class from a delete query).
        await _storage.delete(key: entry.key, iOptions: now);
        await _put(entry.key, entry.value);
        await _storage.delete(key: '$parkPrefix${entry.key}', iOptions: now);
        count++;
      }
      await _put(markerKey, '1');
      Diag.log('app', 'keychain_moved', {'items': count});
      return true;
    } on Object catch (e, stack) {
      // Nothing is lost at any step above; the fallback reads serve this
      // run. Type and stack only, as everywhere in the log.
      Diag.error('keychain_move_failed', e, stack);
      return false;
    }
  }

  /// Writes and reads back: a value that did not arrive must stop the move
  /// before the next delete.
  Future<void> _put(String key, String value) async {
    await _storage.write(key: key, value: value, iOptions: now);
    if (await _storage.read(key: key, iOptions: now) != value) {
      throw StateError('keychain write not confirmed');
    }
  }
}

/// Wrapper around platform-secure key-value storage (Keychain on iOS,
/// EncryptedSharedPreferences on Android, libsecret on Linux).
///
/// Stores small, sensitive values that must not live in the regular
/// SQLite database: the database encryption key, device identity,
/// and user PIN hash. For larger structured data use [AppDatabase].
///
/// All keys are prefixed with 'ct_' to avoid collisions if the
/// secure storage namespace is shared with other Flutter plugins.
///
/// Extends the core's [SecretStore] so the pure-Dart KeyManager/AuthService
/// (package calltype_core) can use the keychain without knowing Flutter. The
/// device id/secret accessors are inherited from there.
class SecureStorage extends SecretStore {
  SecureStorage({FlutterSecureStorage? storage, IosKeychainClass? keychain})
    : _storage = storage ?? const FlutterSecureStorage(),
      _keychain = keychain ?? IosKeychainClass.shared;

  final FlutterSecureStorage _storage;
  final IosKeychainClass _keychain;

  static const _ios = IosKeychainClass.now;
  static const _park = IosKeychainClass.parkPrefix;

  // Every access goes through these three: see [IosKeychainClass] for the
  // fallbacks of an installation whose items are not moved yet.

  Future<String?> _read(String key) => _keychain.run((moved) async {
    final value = await _storage.read(key: key, iOptions: _ios);
    if (value != null || moved) return value;
    final parked = await _storage.read(key: '$_park$key', iOptions: _ios);
    if (parked != null) return parked;
    // Throws on a locked phone, as every read did up to 1.8.1.
    return _storage.read(key: key, iOptions: IosKeychainClass.before);
  });

  Future<void> _write(String key, String value) => _keychain.run((moved) async {
    if (!moved && await _storage.read(key: key, iOptions: _ios) == null) {
      // An item of the old class blocks the add (same name): the new
      // value replaces it and any parked copy of the old one.
      await _storage.delete(key: '$_park$key', iOptions: _ios);
      await _storage.delete(key: key, iOptions: _ios);
    }
    await _storage.write(key: key, value: value, iOptions: _ios);
  });

  Future<void> _delete(String key) => _keychain.run((moved) async {
    if (!moved) await _storage.delete(key: '$_park$key', iOptions: _ios);
    await _storage.delete(key: key, iOptions: _ios);
  });

  // -- Key constants -------------------------------------------------------

  static const _keyDbKey = 'ct_db_key';
  static const _keyPinHash = 'ct_pin_hash';

  // -- Database encryption key ---------------------------------------------

  /// Returns the 32-byte database encryption key, generating and
  /// persisting a new one on first call.
  ///
  /// The key is stored as a base64 string in the platform keychain.
  /// Once created it must never change — doing so would make the
  /// encrypted database unreadable.
  Future<List<int>> getOrCreateDbKey() async {
    final existing = await _read(_keyDbKey);
    if (existing != null) {
      return base64Decode(existing);
    }

    // Cryptographically secure random 32-byte key.
    final rng = Random.secure();
    final key = List<int>.generate(32, (_) => rng.nextInt(256));

    await _write(_keyDbKey, base64Encode(key));
    return key;
  }

  // -- PIN / biometric lock ------------------------------------------------

  /// Retrieves the stored PIN hash, or null if no PIN is set.
  /// The hash is computed client-side (e.g. SHA-256) before storage
  /// so the raw PIN never touches disk.
  Future<String?> getPinHash() => _read(_keyPinHash);

  /// Stores a new PIN hash, overwriting any previous value.
  Future<void> setPinHash(String hash) => _write(_keyPinHash, hash);

  /// Removes the PIN hash, effectively disabling PIN lock.
  Future<void> deletePinHash() => _delete(_keyPinHash);

  Future<String?> getAccountId() => _read('ct_account_id');

  /// Account deletion (spec 2026-11-14-go-live D12): removes every key
  /// (identity keys, device secret, account id, PIN, preferences) except the
  /// database key. That one stays because the encrypted database file is
  /// still open and is reused, emptied, by the next onboarding.
  Future<void> deleteAllExceptDbKey() => _keychain.run((moved) async {
    final keys = {...(await _storage.readAll(iOptions: _ios)).keys};
    if (!moved) {
      // Items an unfinished move left in the old class (iOS only).
      keys.addAll(
        (await _storage.readAll(iOptions: IosKeychainClass.before)).keys,
      );
    }
    for (final key in keys) {
      // The database key in either form, and the marker: the items that
      // stay are still in the new class.
      if (key == _keyDbKey ||
          key == '$_park$_keyDbKey' ||
          key == IosKeychainClass.markerKey) {
        continue;
      }
      await _storage.delete(key: key, iOptions: _ios);
    }
    // The private push key lives in its own keychain class (this device
    // only), so the listing above never sees it on iOS. Left behind, the
    // next identity on this phone would reuse the old identity's key.
    await _storage.delete(
      key: SecurePushKeyStore.key,
      iOptions: SecurePushKeyStore.ios,
    );
  });

  Future<void> setAccountId(String id) => _write('ct_account_id', id);

  // -- Generic access ------------------------------------------------------

  /// Read an arbitrary key from secure storage.
  @override
  Future<String?> read(String key) => _read(key);

  /// Write an arbitrary key-value pair to secure storage.
  @override
  Future<void> write(String key, String value) => _write(key, value);

  /// Delete an arbitrary key from secure storage.
  @override
  Future<void> delete(String key) => _delete(key);
}
