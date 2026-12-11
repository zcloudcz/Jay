// ---------------------------------------------------------------------------
// private_push_test.dart: sealed push registration and v2 push data in the
// app (arch-private-push.md 6.1, 6.2; AC-H5 decode part, AC-H11, AC-H13 and
// AC-H14 client parts). The real ApiClient talks to a recording Dio adapter,
// so the request bodies are the wire bodies. The test plays the gateway:
// it holds the X25519 private key and opens what the client sealed.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:calltype/core/network/push/push_key_store.dart'
    show loadOrCreatePushKey;
import 'package:calltype/core/network/push_service.dart';
import 'package:calltype/features/calls/call_ring.dart';
import 'package:calltype/features/calls/callkit_ring_platform.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:calltype/features/notifications/notification_content.dart';
import 'package:calltype/features/notifications/notification_platform.dart';
import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/push/gateway_keys.dart';
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Request = ({String method, String path, Map<String, dynamic>? data});

/// Answers `GET /push/gateway-key` with [offer] (null = 404, or [keyStatus]),
/// every write with 204, and records the requests.
class _Server implements HttpClientAdapter {
  Map<String, Object?>? offer;
  int keyStatus = 200;
  final requests = <_Request>[];

  Iterable<_Request> get writes => requests.where((r) => r.method != 'GET');
  int get keyRequests =>
      requests.where((r) => r.path == '/push/gateway-key').length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final data = options.data;
    requests.add((
      method: options.method,
      path: options.path,
      data: data is Map ? Map<String, dynamic>.from(data) : null,
    ));
    if (options.path == '/push/gateway-key') {
      if (offer == null || keyStatus != 200) {
        return ResponseBody.fromString(
          jsonEncode({'error': 'gateway_not_configured'}),
          offer == null && keyStatus == 200 ? 404 : keyStatus,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      }
      return ResponseBody.fromString(
        jsonEncode(offer),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    return ResponseBody.fromString('', 204);
  }

  @override
  void close({bool force = false}) {}
}

class _MemoryKeys implements PushKeyStore {
  _MemoryKeys([this.value]);
  Uint8List? value;
  bool readable = true;

  @override
  Future<Uint8List?> read() async => readable ? value : null;

  @override
  Future<void> write(Uint8List key) async => value = key;
}

class _Provider implements PushProvider, PushKeyMirror {
  _Provider(this.platform, {this.token = 'tok-1'});

  @override
  final String platform;
  String? token;
  final mirrored = <Uint8List>[];
  final refresh = StreamController<String>.broadcast();
  final openedC = StreamController<Map<String, String>>.broadcast();
  final foregroundC = StreamController<Map<String, String>>.broadcast();
  Map<String, String>? initial;

  @override
  Future<String> obtainToken() async {
    final t = token;
    if (t == null) {
      throw const PushUnavailable(PushStatus.notConfigured, 'none');
    }
    return t;
  }

  @override
  Stream<String> get tokenRefresh => refresh.stream;
  @override
  Stream<Map<String, String>> get opened => openedC.stream;
  @override
  Future<Map<String, String>?> takeInitialOpened() async => initial;
  @override
  Stream<Map<String, String>> get foreground => foregroundC.stream;
  @override
  Future<void> release() async {}
  @override
  bool mirrorFails = false;
  @override
  Future<void> mirrorPushKey(Uint8List key) async {
    if (mirrorFails) throw StateError('IndexedDB refused the write');
    mirrored.add(key);
  }
}

class _Voip implements VoipTokenSource {
  String? current;
  final controller = StreamController<String>.broadcast();
  @override
  Future<String?> token() async => current;
  @override
  Stream<String> get changes => controller.stream;
}

class _Gateway {
  _Gateway(this.pair, this.keyId, this.publicKey);
  final SimpleKeyPair pair;
  final String keyId;
  final String publicKey;

  static Future<_Gateway> create(int seed) async {
    final pair = await X25519().newKeyPairFromSeed(List.filled(32, seed));
    final pub = (await pair.extractPublicKey()).bytes;
    return _Gateway(pair, pushGatewayKeyId(pub), base64UrlNoPad(pub));
  }

  PinnedGatewayKey get pinned =>
      parsePinnedGatewayKeys('$keyId:$publicKey').single;

  Map<String, Object?> offer([
    List<String> platforms = const ['fcm', 'apns', 'apns-voip', 'webpush'],
  ]) => {'keyId': keyId, 'publicKey': publicKey, 'platforms': platforms};

  Future<PushSealedToken> open(String sealed) =>
      openPushToken(keyPairs: [pair], sealed: sealed);
}

const _voipToken =
    'abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789';

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Server server;
  late ApiClient api;
  late _MemoryKeys keys;
  late _Gateway gw;

  setUp(() async {
    server = _Server();
    final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
      ..httpClientAdapter = server;
    api = ApiClient(baseUrl: 'https://api.test', dio: dio);
    keys = _MemoryKeys();
    gw = await _Gateway.create(9);
  });

  PushSealing sealing({List<PinnedGatewayKey>? pinned}) => PushSealing(
    keyStore: keys,
    pinnedKeys: pinned ?? [gw.pinned],
    app: 'cz.zcloud.jay',
    environment: PushSealEnvironment.sandbox,
  );

  PushService service(
    _Provider provider, {
    PushSealing? seal,
    _Voip? voip,
    bool ringCalls = false,
    void Function(Map<String, String>)? onOpened,
    void Function(Map<String, String>)? onForeground,
  }) => PushService(
    api,
    'dev-1',
    provider: provider,
    locale: () => 'cs',
    sealing: seal,
    voip: voip,
    ringCalls: ringCalls,
    onOpened: onOpened,
    onForegroundPush: onForeground,
  );

  group('registration (6.1)', () {
    test(
      'a pinned key: the token is sealed, only the gateway opens it',
      () async {
        server.offer = gw.offer();
        final provider = _Provider('fcm', token: 'fcm-token-1');
        final push = service(provider, seal: sealing(), ringCalls: true);

        expect(await push.register(), PushStatus.registered);

        final put = server.writes.single;
        expect(put.path, '/devices/dev-1/push-token');
        expect(put.data!['platform'], 'gateway');
        expect(put.data!['class'], 'fcm');
        expect(put.data!['keyId'], gw.keyId);
        expect(put.data!['locale'], 'cs');
        expect(put.data!['ringCalls'], true);
        expect(put.data!['pushKey'], base64UrlNoPad(keys.value!));
        // AC-H1 from the client side: the raw token is nowhere in the body.
        expect(jsonEncode(put.data), isNot(contains('fcm-token-1')));
        final opened = await gw.open(put.data!['token'] as String);
        expect(opened.platform, PushSealPlatform.fcm);
        expect(opened.token, 'fcm-token-1');
        expect(opened.app, 'cz.zcloud.jay');
        expect(opened.environment, PushSealEnvironment.sandbox);
        // The native handler got the key before the server could use it.
        expect(provider.mirrored.single, keys.value);
        expect(push.alertTransport, PushTransport.sealed);
      },
    );

    test(
      'a server key that is not pinned: legacy, never sealed (AC-H11)',
      () async {
        final rogue = await _Gateway.create(10);
        server.offer = rogue.offer();
        final push = service(_Provider('fcm'), seal: sealing());

        await push.register();

        final put = server.writes.single;
        expect(put.data, {'token': 'tok-1', 'platform': 'fcm', 'locale': 'cs'});
        expect(push.alertTransport, PushTransport.standard);
        expect(keys.value, isNull, reason: 'no push key for a refused key');
      },
    );

    test('a pinned key id with other key bytes is refused too', () async {
      final rogue = await _Gateway.create(11);
      server.offer = {...gw.offer(), 'publicKey': rogue.publicKey};
      await service(_Provider('apns'), seal: sealing()).register();
      expect(server.writes.single.data!['platform'], 'apns');
    });

    test('404: legacy registration as today', () async {
      server.offer = null;
      final push = service(_Provider('webpush'), seal: sealing());
      await push.register();
      expect(server.keyRequests, 1);
      expect(server.writes.single.data!['platform'], 'webpush');
    });

    test('nothing pinned: the gateway key is not even asked for', () async {
      server.offer = gw.offer();
      await service(_Provider('fcm'), seal: sealing(pinned: [])).register();
      expect(server.keyRequests, 0);
      expect(server.writes.single.data!['platform'], 'fcm');
    });

    test('key request fails: nothing is registered, no downgrade', () async {
      server
        ..offer = gw.offer()
        ..keyStatus = 503;
      final push = service(_Provider('fcm'), seal: sealing());
      await push.register();
      expect(server.writes, isEmpty);

      // The next reconnect succeeds and seals.
      server.keyStatus = 200;
      await push.register();
      expect(server.writes.single.data!['platform'], 'gateway');
    });

    test(
      'a rejected key mirror: nothing is registered, no sealed transport',
      () async {
        server.offer = gw.offer();
        final provider = _Provider('webpush')..mirrorFails = true;
        final push = service(provider, seal: sealing());
        await push.register();
        // Neither sealed (the worker could not decrypt) nor legacy (that
        // would hand the server the raw token).
        expect(server.writes, isEmpty);
        expect(push.alertTransport, isNot(PushTransport.sealed));

        // The next reconnect mirrors and seals.
        provider.mirrorFails = false;
        await push.register();
        expect(server.writes.single.data!['platform'], 'gateway');
        expect(provider.mirrored.single, keys.value);
      },
    );

    test('a token change is sealed again with the same push key', () async {
      server.offer = gw.offer();
      final provider = _Provider('fcm', token: 'old');
      final push = service(provider, seal: sealing());
      await push.register();
      final key = keys.value;

      provider.refresh.add('new');
      await _settle();

      final puts = server.writes.toList();
      expect(puts, hasLength(2));
      expect((await gw.open(puts[1].data!['token'] as String)).token, 'new');
      expect(puts[1].data!['pushKey'], base64UrlNoPad(key!));
      // Fresh ephemeral key per sealing: unrelated blobs.
      expect(puts[0].data!['token'], isNot(puts[1].data!['token']));
    });

    test('a key id change re-seals to the newly named pinned key', () async {
      final next = await _Gateway.create(12);
      final seal = sealing(pinned: [gw.pinned, next.pinned]);
      server.offer = gw.offer();
      final push = service(_Provider('fcm'), seal: seal);
      await push.register();

      server.offer = next.offer();
      await push.register();

      final puts = server.writes.toList();
      expect(puts[0].data!['keyId'], gw.keyId);
      expect(puts[1].data!['keyId'], next.keyId);
      expect(
        (await next.open(puts[1].data!['token'] as String)).token,
        'tok-1',
      );
      await expectLater(
        gw.open(puts[1].data!['token'] as String),
        throwsA(isA<PushSealException>()),
      );
    });

    test(
      'gateway switched off: the next start registers legacy (AC-H14)',
      () async {
        server.offer = gw.offer();
        final push = service(_Provider('fcm'), seal: sealing());
        await push.register();
        server.offer = null;
        await push.register();
        expect(server.writes.last.data!['platform'], 'fcm');
        expect(push.alertTransport, PushTransport.standard);
      },
    );

    test('VoIP first: sealed as apns-voip with the shared push key, also '
        'when the alert token is missing', () async {
      server.offer = gw.offer();
      final voip = _Voip()..current = _voipToken.toUpperCase();
      final provider = _Provider('apns', token: null);
      final push = service(provider, seal: sealing(), voip: voip);

      expect(await push.register(), PushStatus.notConfigured);

      final put = server.writes.single;
      expect(put.path, '/devices/dev-1/voip-token');
      expect(put.data!.keys, {'platform', 'token', 'keyId', 'pushKey'});
      expect(put.data!['platform'], 'gateway');
      final opened = await gw.open(put.data!['token'] as String);
      expect(opened.platform, PushSealPlatform.apnsVoip);
      expect(opened.token, _voipToken);
      expect(push.voipTransport, PushTransport.sealed);

      // The alert token arrives on the next start: same push key.
      provider.token = 'a' * 64;
      await push.register();
      final alert = server.writes.firstWhere(
        (r) => r.path == '/devices/dev-1/push-token',
      );
      expect(alert.data!['pushKey'], put.data!['pushKey']);
      expect(alert.data!['class'], 'apns');
    });

    test('VoIP rotation and invalidation; legacy VoIP when the server does '
        'not route apns-voip sealed', () async {
      server.offer = gw.offer(const ['fcm', 'apns']);
      final voip = _Voip();
      final push = service(
        _Provider('apns', token: 'b' * 64),
        seal: sealing(),
        voip: voip,
      );
      await push.register();
      expect(server.writes.single.data!['platform'], 'gateway');

      voip.controller.add(_voipToken);
      await _settle();
      final legacy = server.writes.last;
      expect(legacy.path, '/devices/dev-1/voip-token');
      expect(legacy.data, {'token': _voipToken});
      expect(push.voipTransport, PushTransport.standard);

      voip.controller.add('');
      await _settle();
      expect(server.requests.last.method, 'DELETE');
      expect(server.requests.last.path, '/devices/dev-1/voip-token');
    });

    test('without sealing the legacy bodies are unchanged', () async {
      server.offer = gw.offer();
      await service(_Provider('fcm'), ringCalls: true).register();
      expect(server.keyRequests, 0);
      expect(server.writes.single.data, {
        'token': 'tok-1',
        'platform': 'fcm',
        'locale': 'cs',
        'ringCalls': true,
      });
    });
  });

  group('reception (6.2)', () {
    late Uint8List pushKey;

    setUp(() {
      pushKey = newPushKey();
      keys.value = pushKey;
    });

    Future<Map<String, String>> v2(PushData data, {Uint8List? key}) async => {
      'v': '2',
      'd': await PushDataCipher(key ?? pushKey).encrypt(data),
    };

    test(
      'a tapped v2 push reaches onOpened as v1 data with its target',
      () async {
        server.offer = gw.offer();
        final provider = _Provider('fcm');
        final opened = <Map<String, String>>[];
        final push = service(provider, seal: sealing(), onOpened: opened.add);
        provider.initial = await v2(
          const PushData(type: 'group_message', conversationId: 'grp-1'),
        );
        await push.register();
        provider.openedC.add(
          await v2(
            const PushData(type: 'channel_post', conversationId: 'ch-9'),
          ),
        );
        await _settle();

        expect(opened, [
          {'type': 'group_message', 'conversationId': 'grp-1', 'v': '2'},
          {'type': 'channel_post', 'conversationId': 'ch-9', 'v': '2'},
        ]);
        expect(NotificationTarget.routeFor(opened[0]), '/chats/grp-1');
        expect(NotificationTarget.routeFor(opened[1]), '/channels/feed/ch-9');
      },
    );

    test('a v2 push that does not decrypt opens the chat list', () async {
      final decoder = PushDataDecoder(keys);
      final foreign = await v2(
        const PushData(type: 'message', conversationId: 'peer-1'),
        key: newPushKey(),
      );
      final decoded = await decoder.decode(foreign);
      expect(decoded.readable, isFalse);
      expect(decoded.toData(), {'v': '2'});
      expect(NotificationTarget.routeFor(decoded.toData()), '/chats');
      // No key at all (reinstall, keychain locked) behaves the same.
      keys.readable = false;
      final sameKey = await v2(
        const PushData(type: 'message', conversationId: 'peer-1'),
      );
      expect(await decoder.decodeData(sameKey), {'v': '2'});
      expect(await PushDataDecoder(null).decodeData(sameKey), {'v': '2'});
    });

    test('v1 data is passed through unchanged', () async {
      final decoder = PushDataDecoder(keys);
      final v1 = {
        'type': 'message',
        'conversationId': 'peer-1',
        'v': '1',
        'other': 'kept',
      };
      expect(await decoder.decodeData(v1), v1);
      final decoded = await decoder.decode(v1);
      expect(decoded.version, 1);
      expect(decoded.conversationId, 'peer-1');
    });

    test(
      'foreground v2 pushes reach the hooks decrypted (channel sync, ring)',
      () async {
        server.offer = gw.offer();
        final provider = _Provider('fcm');
        final seen = <Map<String, String>>[];
        final push = service(provider, seal: sealing(), onForeground: seen.add);
        await push.register();
        provider.foregroundC.add(
          await v2(
            const PushData(type: 'channel_post', conversationId: 'ch-1'),
          ),
        );
        provider.foregroundC.add({
          'v': '2',
          'k': 'ring',
          'callId': '6f1c2a34-0000-4000-8000-000000000001',
          'd': await PushDataCipher(pushKey).encrypt(
            const PushData(
              type: 'incoming_call',
              conversationId: 'peer-2',
              callId: '6f1c2a34-0000-4000-8000-000000000001',
            ),
          ),
        });
        await _settle();
        expect(seen[0]['type'], 'channel_post');
        expect(IncomingRing.fromPush(seen[1])!.conversationId, 'peer-2');
        expect(seen.every((d) => !d.containsKey('d')), isTrue);
      },
    );
  });

  group('Android ring and cancel from the clear callId (AC-H13)', () {
    const callId = '6f1c2a34-0000-4000-8000-0000000000aa';
    late Uint8List pushKey;

    setUp(() {
      pushKey = newPushKey();
      keys.value = pushKey;
    });

    Future<String> d(String type, {String id = callId}) => PushDataCipher(
      pushKey,
    ).encrypt(PushData(type: type, conversationId: 'peer-7', callId: id));

    test('ring with a readable key: rings with the conversation', () async {
      final action = await ringActionFor({
        'v': '2',
        'k': 'ring',
        'callId': callId,
        'd': await d('incoming_call'),
      }, PushDataDecoder(keys));
      expect(action, isA<RingPushShow>());
      expect(action!.ring.callId, callId);
      expect(action.ring.conversationId, 'peer-7');
    });

    test('ring without a readable key still rings (generic caller)', () async {
      final data = {
        'v': '2',
        'k': 'ring',
        'callId': callId,
        'd': await d('incoming_call'),
      };
      keys.readable = false;
      final action = await ringActionFor(data, PushDataDecoder(keys));
      expect(action, isA<RingPushShow>());
      expect(action!.ring.callId, callId);
      expect(action.ring.conversationId, isNull);
      final strings = lookupAppLocalizations(const Locale('en'));
      final params = ringParams(action.ring, strings);
      expect(params.nameCaller, 'Jay');
      expect(params.handle, strings.notificationIncomingCall);
      expect(params.extra, isNot(contains('conversationId')));
      expect(
        await ringActionFor(data, PushDataDecoder(null)),
        isA<RingPushShow>(),
      );
    });

    test('cancel needs no key', () async {
      final action = await ringActionFor({
        'v': '2',
        'k': 'cancel',
        'callId': callId,
        'd': 'garbage',
      }, PushDataDecoder(null));
      expect(action, isA<RingPushCancel>());
      expect(action!.ring.callId, callId);
    });

    test('an encrypted part about another call adds nothing', () async {
      final action = await ringActionFor({
        'v': '2',
        'k': 'ring',
        'callId': callId,
        'd': await d(
          'incoming_call',
          id: '6f1c2a34-0000-4000-8000-0000000000bb',
        ),
      }, PushDataDecoder(keys));
      expect(action!.ring.callId, callId);
      expect(action.ring.conversationId, isNull);
    });

    test('the iOS RunnerTests ring fixture decodes the same in Dart', () async {
      // ios/RunnerTests/RunnerTests.swift `ringD`: vector key, nonce 01..0c.
      final store = _MemoryKeys(
        decodeBase64UrlLenient('G2pczPkBKb-SBq2PtMqHhR9l1jdKM-yTyCQb-ooy1CA'),
      );
      final action = await ringActionFor({
        'v': '2',
        'k': 'ring',
        'callId': 'c0110000-0000-4000-8000-000000000003',
        'd':
            'AQIDBAUGBwgJCgsMysOqIkG6boJnOqdoVmPZUhU5AEhx6q59ZAn77Oi20disbNY4R-pl_'
            'KluYTvwupVgY8EGhJ5wuwQl_vynUdp5hfOwqlGDgVc9qaJvm9YqMtXvfr7gB5rUXXw2mF'
            'bZ9pyUGUtkeGzMax53uqFE6n3X7wJAcaRSHT_PafpBvhdYTwJz9R9TJZ0nS7LeN0ZNaD'
            'kXHaCyZrPh',
      }, PushDataDecoder(store));
      expect(
        action!.ring.conversationId,
        '8a1d0000-0000-4000-8000-000000000002',
      );
    });

    test('v1 ring and cancel still work; alerts are no ring', () async {
      final decoder = PushDataDecoder(keys);
      expect(
        await ringActionFor({
          'type': 'incoming_call',
          'callId': callId,
          'conversationId': 'peer-1',
          'v': '1',
        }, decoder),
        isA<RingPushShow>(),
      );
      expect(
        await ringActionFor({
          'type': 'call_cancelled',
          'callId': callId,
          'v': '1',
        }, decoder),
        isA<RingPushCancel>(),
      );
      expect(
        await ringActionFor({
          'v': '2',
          'd': await PushDataCipher(
            pushKey,
          ).encrypt(const PushData(type: 'message', conversationId: 'peer-1')),
        }, decoder),
        isNull,
      );
      expect(await ringActionFor({'v': '2', 'k': 'ring'}, decoder), isNull);
    });
  });

  group('key storage', () {
    test('the push key is created once and reused', () async {
      final store = _MemoryKeys();
      final a = await loadOrCreatePushKey(store);
      final b = await loadOrCreatePushKey(store);
      expect(a, hasLength(32));
      expect(b, a);
    });

    test('a store that cannot keep the key yields none (legacy)', () async {
      final store = _MemoryKeys()..readable = false;
      expect(await loadOrCreatePushKey(store), isNull);
    });

    test('SecurePushKeyStore round trip under ct_push_key', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final store = SecurePushKeyStore();
      expect(await store.read(), isNull);
      final key = newPushKey();
      await store.write(key);
      expect(await store.read(), key);
      final raw = await const FlutterSecureStorage().read(
        key: SecurePushKeyStore.key,
      );
      expect(raw, base64UrlNoPad(key));
    });

    test('APNs mirrors the key to the native keychain handler', () async {
      const channel = MethodChannel('test/apns-mirror');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
      final key = newPushKey();
      await ApnsPushProvider(channel: channel).mirrorPushKey(key);
      expect(calls.single.method, 'setPushKey');
      expect(calls.single.arguments, base64UrlNoPad(key));
    });

    test('APNs environment: sandbox only for non-release iOS builds', () {
      expect(
        pushEnvironment(ios: true, release: false, define: ''),
        PushSealEnvironment.sandbox,
      );
      expect(
        pushEnvironment(ios: true, release: true, define: ''),
        PushSealEnvironment.prod,
      );
      expect(
        pushEnvironment(ios: false, release: false, define: ''),
        PushSealEnvironment.prod,
      );
      expect(
        pushEnvironment(ios: true, release: true, define: 'sandbox'),
        PushSealEnvironment.sandbox,
      );
    });
  });
}
