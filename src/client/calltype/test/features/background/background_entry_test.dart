// The Android background push entry (spec 2026-12-19-background-sync):
// which pushes start a sync, and the fail-closed read of the identity.
import 'package:calltype/core/network/push_service.dart';
import 'package:calltype/features/background/background_entry_io.dart';
import 'package:calltype/features/calls/call_ring.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

class _BrokenStorage extends InMemorySecureStorage {
  @override
  Future<String?> read(String key) async => throw StateError('keystore locked');
}

class _CountingStorage extends InMemorySecureStorage {
  var writes = 0;
  @override
  Future<void> write(String key, String value) {
    writes++;
    return super.write(key, value);
  }
}

void main() {
  const conversation = '3f2b7c1e-9a4d-4c55-8f10-6d2e1a7b9c01';
  const callId = '8c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f';
  final decoder = PushDataDecoder(null);

  group('dispatch', () {
    for (final type in ['message', 'group_message']) {
      test('a $type push starts one sync for its conversation', () async {
        final synced = <Map<String, String>>[];
        final handled = await handleMessagePush(
          {'type': type, 'conversationId': conversation, 'v': '1'},
          decoder: decoder,
          sync: (push) async => synced.add(push),
        );
        expect(handled, isTrue);
        expect(synced, [
          {'type': type, 'conversationId': conversation},
        ]);
      });
    }

    test('a ring push is left to the ring handler and still rings', () async {
      final data = {
        'type': 'incoming_call',
        'callId': callId,
        'conversationId': conversation,
        'v': '1',
      };
      var synced = 0;
      expect(
        await handleMessagePush(
          data,
          decoder: decoder,
          sync: (_) async => synced++,
        ),
        isFalse,
      );
      expect(synced, 0);
      expect(await ringActionFor(data, decoder), isA<RingPushShow>());
    });

    test(
      'a channel post and an unreadable sealed push start nothing',
      () async {
        var synced = 0;
        for (final data in [
          {'type': 'channel_post', 'conversationId': conversation, 'v': '1'},
          {'v': '2', 'd': 'AAAA'},
          <String, Object?>{},
        ]) {
          expect(
            await handleMessagePush(
              data,
              decoder: decoder,
              sync: (_) async => synced++,
            ),
            isFalse,
          );
        }
        expect(synced, 0);
      },
    );

    test('a failing sync never escapes the push handler', () async {
      expect(
        await handleMessagePush(
          {'type': 'message', 'conversationId': conversation, 'v': '1'},
          decoder: decoder,
          sync: (_) async => throw StateError('boom'),
        ),
        isTrue,
      );
    });
  });

  group('identity is read fail closed', () {
    test('a complete identity answers the device id', () async {
      final device = await TestDevice.create('bob');
      addTearDown(device.close);
      await device.secureStorage.setDeviceId('device-1');
      await device.secureStorage.setDeviceSecret('secret');
      expect(
        await readHeadlessIdentity(device.secureStorage, device.keys),
        'device-1',
      );
    });

    test('nothing stored: stops and creates NO key', () async {
      final storage = _CountingStorage();
      final keys = KeyManager(secureStorage: storage);
      expect(await readHeadlessIdentity(storage, keys), isNull);
      await storage.setDeviceId('device-1');
      await storage.setDeviceSecret('secret');
      final before = storage.writes;
      expect(
        await readHeadlessIdentity(storage, keys),
        isNull,
        reason: 'no identity key pair',
      );
      expect(storage.writes, before, reason: 'a wake never generates keys');
      expect(await keys.hasIdentityKeyPair(), isFalse);
    });

    test('no device secret: stops', () async {
      final device = await TestDevice.create('bob');
      addTearDown(device.close);
      await device.secureStorage.setDeviceId('device-1');
      expect(
        await readHeadlessIdentity(device.secureStorage, device.keys),
        isNull,
      );
    });

    test('an unreadable secret store (locked phone): stops', () async {
      final storage = _BrokenStorage();
      expect(
        await readHeadlessIdentity(storage, KeyManager(secureStorage: storage)),
        isNull,
      );
    });
  });
}
