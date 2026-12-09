// The device's private push key (arch-private-push.md 3.2, 6.2): 32 random
// bytes, sent to the API server at sealed registration, used to decrypt the
// push data `d`. It must be readable where pushes are handled while the app
// is not running:
// - Android: flutter_secure_storage (Keystore-backed) from the FCM
//   background isolate, which registers the plugins.
// - iOS: a keychain item of the app's own access group with "after first
//   unlock this device only", written by AppDelegate.swift (`setPushKey`) so
//   the PushKit handler reads it without the Flutter engine.
// - Web: IndexedDB of the push service worker (non-extractable AES key).
// The Dart copy below is the source of truth; the native copies are mirrors.

import 'dart:typed_data';

import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/push/gateway_keys.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where the push key lives on this device.
abstract class PushKeyStore {
  /// The stored key, null when there is none or it cannot be read now (iOS
  /// before the first unlock, Android Keystore error). Never throws.
  Future<Uint8List?> read();

  Future<void> write(Uint8List key);
}

/// A native copy of the push key for a handler that runs without Dart (iOS
/// PushKit, the web service worker). Implemented by the push providers.
abstract class PushKeyMirror {
  Future<void> mirrorPushKey(Uint8List key);
}

/// Loads the key or creates and stores a new one. Null when the store
/// cannot persist it: a key the device cannot read back later would make
/// every push undecryptable, so the caller registers legacy then.
Future<Uint8List?> loadOrCreatePushKey(PushKeyStore store) async {
  final existing = await store.read();
  if (existing != null) return existing;
  final key = newPushKey();
  try {
    await store.write(key);
  } catch (_) {
    return null;
  }
  final stored = await store.read();
  return stored != null && _same(stored, key) ? key : null;
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// [PushKeyStore] on flutter_secure_storage.
class SecurePushKeyStore implements PushKeyStore {
  SecurePushKeyStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  /// `ct_` prefix like every other key of SecureStorage, so account deletion
  /// (deleteAllExceptDbKey) removes it too.
  static const key = 'ct_push_key';

  /// iOS: readable after the first unlock (a push can arrive with the
  /// screen locked) and never synced or restored to another device: a key
  /// on a second device would decrypt the first device's pushes.
  static const _ios = IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  );

  @override
  Future<Uint8List?> read() async {
    try {
      final value = await _storage.read(key: key, iOptions: _ios);
      if (value == null) return null;
      final bytes = decodeBase64UrlLenient(value);
      return bytes.length == pushKeyLength ? bytes : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(Uint8List value) =>
      _storage.write(key: key, value: base64UrlNoPad(value), iOptions: _ios);
}
