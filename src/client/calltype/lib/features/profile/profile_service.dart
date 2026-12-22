import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'profile_api.dart';
import 'profile_image.dart';
import 'profile_store.dart';
import 'profile_types.dart';

/// Publication and viewing API, independent of Flutter widgets. A failed network
/// attempt leaves the exact immutable candidate on disk for a later retry.
class ProfileService extends ChangeNotifier {
  ProfileService({required this.store, required this.api, required this.self});
  final ProfileStore store;
  final ProfileApi api;
  final String Function() self;
  Future<void> _tail = Future.value();
  final _cache = <String, Uint8List>{};
  int _cachedBytes = 0;
  static const maxCachedBytes = 4 * 1024 * 1024;
  static const maxCachedPhotos = 64;
  int get cachedPhotoCount => _cache.length;
  int get cachedPhotoBytes => _cachedBytes;

  Future<T> _run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  String _owner() {
    final owner = self();
    if (!ProfileCipher.validId(owner)) throw StateError('No profile identity');
    return owner;
  }

  Future<ProfileRecord?> own() => store.record(_owner());
  Future<bool> hasPending() => _hasPending(_owner());

  Future<bool> _hasPending(String owner) async =>
      await store.read('pending:$owner') != null ||
      await store.read('adopt:$owner') != null;

  /// A cloud archive can belong to a prior primary identity. Adoption is only
  /// allowed onto an unused identity; a server photo OR removal always wins.
  /// Original bytes stay wrapped until online reconciliation can finish.
  Future<void> _adopt(String owner, int generation) async {
    final raw = await store.read('adopt:$owner');
    if (raw == null) return;
    final source = raw['owner'];
    final record = ProfileRecord.parse(raw);
    Uint8List? jpeg;
    try {
      if (source is String && ProfileCipher.validId(source) && record != null) {
        jpeg = await record.decrypt(source);
      }
    } on Object {
      // A damaged optional own-profile record must not stall normal sync.
    }
    _assertCurrent(owner, generation);
    if (jpeg == null || !validProfileJpeg(jpeg)) {
      await store.delete('adopt:$owner');
      return;
    }
    final head = await api.head();
    _assertCurrent(owner, generation);
    if (head.version != 0 ||
        head.id != null ||
        await store.record(owner) != null ||
        await store.read('pending:$owner') != null) {
      await store.delete('adopt:$owner');
      return;
    }
    // Never reuse the previous identity's key/object binding or revision.
    final id = const Uuid().v4();
    final key = await ProfileCipher.newKey();
    final bytes = await ProfileCipher.encrypt(
      owner: owner,
      avatarId: id,
      key: key,
      jpeg: jpeg,
    );
    final candidate = ProfileRecord(
      ProfileGrant(
        version: 1,
        key: key,
        avatarId: id,
        size: bytes.length,
        digest: Uint8List.fromList(sha256.convert(bytes).bytes),
      ),
      ciphertext: bytes,
    );
    await store.db.transaction(() async {
      _assertCurrent(owner, generation);
      if (await store.record(owner) == null &&
          await store.read('pending:$owner') == null) {
        await store.write('pending:$owner', candidate.toJson());
      }
      await store.delete('adopt:$owner');
    });
  }

  void _assertCurrent(String owner, int generation) {
    if (self() != owner || store.generation != generation) {
      throw StateError('Profile identity changed or was wiped');
    }
  }

  Future<void> _persistPending(
    String owner,
    int generation,
    ProfileRecord record,
  ) => store.db.transaction(() async {
    _assertCurrent(owner, generation);
    await store.write('pending:$owner', record.toJson());
  });

  Future<void> setPhoto(Uint8List input, {ProfileGrant? expected}) async {
    final owner = _owner();
    final generation = store.generation;
    await _run(() async {
      _assertCurrent(owner, generation);
      final jpeg = await prepareProfileImage(input);
      _assertCurrent(owner, generation);
      if (await _hasPending(owner)) {
        throw StateError('Retry or discard the pending profile first');
      }
      final int version;
      if (expected == null) {
        version = await _candidateVersion(owner, generation);
      } else {
        final head = await api.head();
        final local = await store.record(owner);
        _assertCurrent(owner, generation);
        if (head.version != expected.version ||
            head.id != expected.avatarId ||
            local?.grant.encode() != expected.encode()) {
          throw ProfileConflict();
        }
        // CAS in _retry also covers a companion edit after this check.
        version = expected.version + 1;
        if (version > 9007199254740991) {
          throw StateError('Profile revision exhausted');
        }
      }
      final id = const Uuid().v4();
      final key = await ProfileCipher.newKey();
      final bytes = await ProfileCipher.encrypt(
        owner: owner,
        avatarId: id,
        key: key,
        jpeg: jpeg,
      );
      final record = ProfileRecord(
        ProfileGrant(
          version: version,
          key: key,
          avatarId: id,
          size: bytes.length,
          digest: Uint8List.fromList(sha256.convert(bytes).bytes),
        ),
        ciphertext: bytes,
      );
      await _persistPending(owner, generation, record);
      await _retry(owner);
    });
  }

  Future<void> removePhoto() {
    final owner = _owner();
    final generation = store.generation;
    return _run(() async {
      _assertCurrent(owner, generation);
      if (await _hasPending(owner)) {
        throw StateError('Retry or discard the pending profile first');
      }
      final record = ProfileRecord(
        ProfileGrant(version: await _candidateVersion(owner, generation)),
      );
      await _persistPending(owner, generation, record);
      await _retry(owner);
    });
  }

  Future<int> _candidateVersion(String owner, int generation) async {
    var serverVersion = 0;
    try {
      serverVersion = (await api.head()).version;
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status != null && status < 500 && status != 408 && status != 429) {
        rethrow;
      }
      // Offline metadata is not a reason to lose a selected photo. Stage from
      // our last known revision; retry uses CAS and refuses a newer companion
      // edit instead of silently rebasing the offline candidate over it.
    }
    _assertCurrent(owner, generation);
    return _nextVersion(owner, serverVersion);
  }

  Future<int> _nextVersion(String owner, int serverVersion) async {
    final local = (await store.record(owner))?.grant.version ?? 0;
    final version = (local > serverVersion ? local : serverVersion) + 1;
    if (version > 9007199254740991) {
      throw StateError('Profile revision exhausted');
    }
    return version;
  }

  Future<void> retryPending() {
    final owner = _owner();
    final generation = store.generation;
    return _run(() async {
      _assertCurrent(owner, generation);
      await _adopt(owner, generation);
      await _retry(owner);
    });
  }

  Future<void> discardPending() {
    final owner = _owner();
    final generation = store.generation;
    return _run(() async {
      _assertCurrent(owner, generation);
      await store.db.transaction(() async {
        await store.delete('pending:$owner');
        await store.delete('adopt:$owner');
      });
    });
  }

  Future<void> _retry(String owner) async {
    final generation = store.generation;
    final raw = await store.read('pending:$owner');
    if (raw == null) return;
    final record = ProfileRecord.parse(raw);
    if (record == null ||
        !await record.valid() ||
        (!record.grant.removed && record.ciphertext == null)) {
      throw const FormatException('Pending profile record');
    }
    final head = await api.head();
    _assertCurrent(owner, generation);
    final grant = record.grant;
    final accepted = head.version == grant.version && head.id == grant.avatarId;
    if (!accepted && head.version >= grant.version) {
      // Do not silently overwrite an edit on another companion. The UI can
      // explain the conflict and ask the user to select the photo again.
      await store.delete('pending:$owner');
      throw ProfileConflict();
    }
    if (!accepted) {
      try {
        if (grant.removed) {
          await api.remove(grant.version);
        } else {
          await api.put(record);
        }
      } on ProfileConflict {
        // A CAS failure is not a network retry. Never rebase stale bytes.
        await store.delete('pending:$owner');
        rethrow;
      }
    }
    _assertCurrent(owner, generation);
    await store.db.transaction(() async {
      _assertCurrent(owner, generation);
      await store.accept(owner, record);
      await store.delete('pending:$owner');
    });
    _evict(owner);
    notifyListeners();
  }

  /// Called with an authenticated sender identity, never an owner supplied by
  /// the profile body. Controls contain descriptors, not plaintext image data.
  Future<bool> receive(String owner, String body) async {
    final grant = ProfileGrant.decode(body);
    if (grant == null || !ProfileCipher.validId(owner)) return false;
    final changed = await store.accept(owner, ProfileRecord(grant));
    if (changed) {
      _evict(owner);
      notifyListeners();
    }
    return changed;
  }

  void _evict(String owner) {
    for (final name
        in _cache.keys.where((k) => k.startsWith('$owner:')).toList()) {
      _cachedBytes -= _cache.remove(name)!.length;
    }
  }

  /// Only the bounded in-memory cache contains decoded plaintext. A missing or
  /// corrupt remote image is a placeholder, never a failed message delivery.
  Future<Uint8List?> photo(String owner) async {
    try {
      return await _photo(owner);
    } on Object {
      // A locked keychain or a corrupt optional local record is a placeholder,
      // not a broken chat/member list.
      return null;
    }
  }

  Future<Uint8List?> _photo(String owner) async {
    final record = await store.record(owner);
    if (record == null || record.grant.removed) return null;
    final name = '$owner:${record.grant.version}:${record.grant.avatarId}';
    final cached = _cache.remove(name);
    if (cached != null) {
      _cache[name] = cached;
      return Uint8List.fromList(cached);
    }
    try {
      final bytes =
          record.ciphertext ?? await api.fetch(record.grant.avatarId!);
      final downloaded = ProfileRecord(record.grant, ciphertext: bytes);
      final jpeg = await downloaded.decrypt(owner);
      if (jpeg == null || !validProfileJpeg(jpeg)) return null;
      final latest = await store.record(owner);
      if (latest?.grant.encode() != record.grant.encode()) return null;
      if (owner == self() && record.ciphertext == null) {
        await store.accept(owner, downloaded);
      }
      // Concurrent misses can finish for the same revision. Replacing an LRU
      // entry must remove its old contribution before checking either budget.
      _cachedBytes -= _cache.remove(name)?.length ?? 0;
      while (_cache.length >= maxCachedPhotos ||
          _cachedBytes + jpeg.length > maxCachedBytes) {
        _cachedBytes -= _cache.remove(_cache.keys.first)!.length;
      }
      _cache[name] = jpeg;
      _cachedBytes += jpeg.length;
      return Uint8List.fromList(jpeg);
    } on Object {
      return null;
    }
  }

  /// Sync contains only committed own state and peer grants. The receiving
  /// own-device gate lives in the inbox, not in this unauthenticated JSON.
  Future<String> companionSnapshot() async => jsonEncode(await store.export());

  Future<void> receiveCompanionSnapshot(String body) async {
    if (body.length > 4 * 1024 * 1024) return;
    try {
      await store.import(jsonDecode(body));
      clearCache();
      notifyListeners();
    } on FormatException {
      // Malformed optional control data is dropped, not retried as a chat.
    }
  }

  /// Database watchers call this after the inbox/restore transaction commits.
  void refreshLocal() {
    clearCache();
    notifyListeners();
  }

  void clearCache() {
    _cache.clear();
    _cachedBytes = 0;
  }

  Future<void> wipe() => _run(() async {
    clearCache();
    await store.wipe();
    notifyListeners();
  });
}
