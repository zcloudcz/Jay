import 'package:calltype/core/storage/secure_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
// The plugin's own test seam (FlutterSecureStorage.setMockInitialValues
// sets the same instance); a transitive package of flutter_secure_storage.
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// The iOS keychain as flutter_secure_storage_darwin 0.3.2 drives it
/// (FlutterSecureStorage.swift): every query carries the accessibility
/// class, so an item of another class is "not found"; the item name is
/// unique across classes, so adding it in a second class is refused; a
/// delete ignores the class; an item of the "unlocked" class cannot be
/// read while the phone is locked.
class _Keychain extends FlutterSecureStoragePlatform {
  final items = <String, ({String cls, String value})>{};
  bool locked = false;

  /// The n-th write or delete from now fails (a crash at that step).
  int? failAt;
  int calls = 0;

  static const old = 'unlocked';
  static const moved = 'first_unlock';

  void put(String key, String value, [String cls = old]) =>
      items[key] = (cls: cls, value: value);

  String _cls(Map<String, String> options) => options['accessibility'] ?? old;

  void _guard(String cls) {
    if (locked && cls == old) {
      throw PlatformException(code: '-25308', message: 'interaction');
    }
  }

  void _step() {
    calls++;
    final at = failAt;
    if (at == null) return;
    if (at <= 1) {
      failAt = null;
      throw PlatformException(code: 'crash');
    }
    failAt = at - 1;
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    calls++;
    final item = items[key];
    if (item == null || item.cls != _cls(options)) return null;
    _guard(item.cls);
    return item.value;
  }

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) async {
    calls++;
    final cls = _cls(options);
    final found = {
      for (final e in items.entries)
        if (e.value.cls == cls) e.key: e.value.value,
    };
    if (found.isNotEmpty) _guard(cls);
    return found;
  }

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) async => items[key]?.cls == _cls(options);

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    _step();
    final cls = _cls(options);
    final item = items[key];
    if (item != null && item.cls != cls) {
      throw PlatformException(code: '-25299', message: 'duplicate');
    }
    _guard(cls);
    items[key] = (cls: cls, value: value);
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    _step();
    items.remove(key);
  }

  @override
  Future<void> deleteAll({required Map<String, String> options}) async =>
      items.clear();
}

void main() {
  late _Keychain keychain;

  setUp(() {
    // FlutterSecureStorage picks iOptions by the target platform.
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    keychain = _Keychain();
    FlutterSecureStoragePlatform.instance = keychain;
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // A new object = a new app start.
  SecureStorage start() => SecureStorage(
    keychain: IosKeychainClass(
      ios: true,
      unlocked: () async => !keychain.locked,
    ),
  );

  const identity = {
    'ct_device_id': 'device',
    'ct_device_secret': 'secret',
    'ct_db_key': 'ZGI=',
    'ct_identity_key': 'private',
    'ct_token_cache': '{}',
  };
  void installed181() => identity.forEach(keychain.put);

  Future<void> expectAllReadable(SecureStorage storage) async {
    for (final e in identity.entries) {
      expect(await storage.read(e.key), e.value, reason: e.key);
    }
  }

  test('an update moves every item, and a locked phone then reads the '
      'credentials a call or a token renewal needs', () async {
    installed181();
    // The push key has its own class since 1.6.0: not touched.
    keychain.put('ct_push_key', 'push', 'first_unlock_this_device');

    await expectAllReadable(start());
    for (final key in identity.keys) {
      expect(keychain.items[key]!.cls, _Keychain.moved, reason: key);
    }
    expect(keychain.items[IosKeychainClass.markerKey]!.cls, _Keychain.moved);
    expect(keychain.items['ct_push_key']!.cls, 'first_unlock_this_device');
    expect(keychain.items.keys.where((k) => k.startsWith('ct_park_')), isEmpty);

    // Jay swiped away, the phone locked, a call starts the app.
    keychain.locked = true;
    final headless = start();
    expect(await headless.getDeviceId(), 'device');
    expect(await headless.getDeviceSecret(), 'secret');
    await expectAllReadable(headless);
    // A renewed token is stored on the locked phone too.
    await headless.write('ct_token_cache', '{"token":"new"}');
    expect(await headless.read('ct_token_cache'), '{"token":"new"}');
  });

  test('a first start on a locked phone moves nothing and fails as before, '
      'never with "no such item"', () async {
    installed181();
    keychain.locked = true;
    final storage = start();
    await expectLater(storage.getDeviceId(), throwsA(isA<PlatformException>()));
    await expectLater(storage.getOrCreateDbKey(), throwsA(isA<Object>()));
    expect(keychain.items['ct_db_key'], (cls: _Keychain.old, value: 'ZGI='));
    expect(keychain.items.containsKey(IosKeychainClass.markerKey), isFalse);

    // Unlocked later in the same run: the next read moves the items.
    keychain.locked = false;
    await expectAllReadable(storage);
    expect(keychain.items[IosKeychainClass.markerKey]?.value, '1');
    expect(keychain.items['ct_device_secret']!.cls, _Keychain.moved);
  });

  test('a failure at any step of the move loses no item', () async {
    installed181();
    keychain.failAt = null;
    await expectAllReadable(start());
    final steps = keychain.calls;

    for (var step = 1; step <= steps; step++) {
      keychain = _Keychain();
      FlutterSecureStoragePlatform.instance = keychain;
      installed181();
      keychain.failAt = step;
      // One read: the move stops at the failing step, the read itself is
      // served by the fallbacks.
      expect(
        await start().read('ct_device_id'),
        'device',
        reason: 'step $step',
      );
      // A crash right here, then a start on a locked phone: every item is
      // either read correctly or fails as a locked item did before. Never
      // "no such item", never another value.
      keychain.failAt = null;
      keychain.locked = true;
      final lockedRun = start();
      for (final e in identity.entries) {
        try {
          expect(
            await lockedRun.read(e.key),
            e.value,
            reason: 'step $step: ${e.key}',
          );
        } on PlatformException catch (error) {
          expect(error.code, '-25308', reason: 'step $step: ${e.key}');
        }
      }
      // The next unlocked start finishes the move.
      keychain.locked = false;
      await expectAllReadable(start());
      expect(keychain.items[IosKeychainClass.markerKey]?.value, '1');
      expect(
        keychain.items.values.where((i) => i.cls == _Keychain.old),
        isEmpty,
        reason: 'step $step',
      );
      expect(
        keychain.items.keys.where((k) => k.startsWith('ct_park_')),
        isEmpty,
        reason: 'step $step',
      );
    }
  });

  test('a write before the move replaces the item of the old class', () async {
    installed181();
    // The move cannot run (locked), a first-unlock write still can.
    keychain.locked = true;
    final storage = start();
    await storage.write('ct_token_cache', 'fresh');
    expect(keychain.items['ct_token_cache'], (
      cls: _Keychain.moved,
      value: 'fresh',
    ));
    expect(await storage.read('ct_token_cache'), 'fresh');
    keychain.locked = false;
    expect(await start().read('ct_token_cache'), 'fresh');
    expect(await start().getDeviceId(), 'device');
  });

  test('a fresh installation writes in the new class', () async {
    final storage = start();
    expect(await storage.getDeviceId(), isNull);
    final key = await storage.getOrCreateDbKey();
    expect(await start().getOrCreateDbKey(), key);
    expect(keychain.items['ct_db_key']!.cls, _Keychain.moved);
  });

  test('account deletion keeps the database key and the marker', () async {
    installed181();
    final storage = start();
    await storage.getDeviceId();
    await storage.deleteAllExceptDbKey();
    expect(keychain.items.keys.toSet(), {
      'ct_db_key',
      IosKeychainClass.markerKey,
    });
  });

  test('account deletion removes the private push key, which lives in its '
      'own keychain class', () async {
    final storage = start();
    await storage.getOrCreateDbKey();
    keychain.put('ct_push_key', 'key', 'first_unlock_this_device');
    await storage.deleteAllExceptDbKey();
    expect(keychain.items.keys, isNot(contains('ct_push_key')));
    expect(keychain.items.keys, contains('ct_db_key'));
  });

  test('other platforms: no marker, no extra keychain calls', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final storage = SecureStorage(keychain: IosKeychainClass());
    await storage.write('ct_x', '1');
    expect(await storage.read('ct_x'), '1');
    expect(keychain.items.keys, ['ct_x']);
    expect(keychain.calls, 2);
  });
}
