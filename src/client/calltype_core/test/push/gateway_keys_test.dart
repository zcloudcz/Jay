// Pinned gateway key selection and sealing (arch-private-push.md 3.1,
// AC-H11) plus the sealed registration bodies of ApiClient (4.1).

import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/push/gateway_keys.dart';
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter({this.status = 200, this.body});
  final int status;
  final Object? body;
  final requests = <({String method, String path, Object? data})>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add((
      method: options.method,
      path: options.path,
      data: options.data,
    ));
    return ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

(ApiClient, _Adapter) _client({int status = 200, Object? body}) {
  final adapter = _Adapter(status: status, body: body);
  final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
    ..httpClientAdapter = adapter;
  return (ApiClient(baseUrl: 'https://api.test', dio: dio), adapter);
}

Future<SimpleKeyPair> _gateway(int seed) =>
    X25519().newKeyPairFromSeed(List.filled(32, seed));

Future<(String id, String key)> _wire(SimpleKeyPair pair) async {
  final pub = (await pair.extractPublicKey()).bytes;
  return (pushGatewayKeyId(pub), base64UrlNoPad(pub));
}

void main() {
  group('pinned keys', () {
    test('parses keyId:key entries and drops mismatches', () async {
      final (id, key) = await _wire(await _gateway(1));
      final (id2, key2) = await _wire(await _gateway(2));
      final pinned = parsePinnedGatewayKeys(
        '$id:$key, $id2:$key2,0000000000000000:$key,broken,$id:AAAA',
      );
      expect(pinned.map((k) => k.keyId), [id, id2]);
      expect(base64UrlNoPad(pinned.first.publicKey), key);
    });

    test('a build define replaces the built-in list', () async {
      final (id, key) = await _wire(await _gateway(3));
      expect(
        pinnedGatewayKeysFor(
          'https://api.test/',
          define: '$id:$key',
        ).single.keyId,
        id,
      );
      // No define and no built-in entry for this URL: nothing pinned, so
      // the client never even asks for the gateway key.
      expect(pinnedGatewayKeysFor('https://api.test/', define: ''), isEmpty);
    });
  });

  group('selectPinnedGatewayKey', () {
    late List<PinnedGatewayKey> pinned;
    late String id;
    late String key;

    setUp(() async {
      (id, key) = await _wire(await _gateway(4));
      pinned = parsePinnedGatewayKeys('$id:$key');
    });

    PushGatewayOffer offer({
      String? keyId,
      String? publicKey,
      List<String>? p,
    }) => PushGatewayOffer(
      keyId: keyId ?? id,
      publicKey: publicKey ?? key,
      platforms: p ?? const ['fcm', 'apns', 'apns-voip', 'webpush'],
    );

    test('a pinned key is selected, as the pinned copy', () {
      final r = selectPinnedGatewayKey(
        offer(keyId: id.toUpperCase()),
        pinned,
        platform: PushSealPlatform.fcm,
      );
      expect(r.refusal, isNull);
      expect(identical(r.key, pinned.single), isTrue);
    });

    test('404 or nothing pinned = no gateway', () {
      expect(
        selectPinnedGatewayKey(
          null,
          pinned,
          platform: PushSealPlatform.fcm,
        ).refusal,
        GatewayKeyRefusal.noGateway,
      );
      expect(
        selectPinnedGatewayKey(
          offer(),
          [],
          platform: PushSealPlatform.fcm,
        ).refusal,
        GatewayKeyRefusal.noGateway,
      );
    });

    test('a server-offered key that is not pinned is refused', () async {
      final (otherId, otherKey) = await _wire(await _gateway(5));
      final r = selectPinnedGatewayKey(
        offer(keyId: otherId, publicKey: otherKey),
        pinned,
        platform: PushSealPlatform.fcm,
      );
      expect(r.key, isNull);
      expect(r.refusal, GatewayKeyRefusal.notPinned);
    });

    test('a pinned key id with other key bytes is refused', () async {
      final (_, otherKey) = await _wire(await _gateway(6));
      expect(
        selectPinnedGatewayKey(
          offer(publicKey: otherKey),
          pinned,
          platform: PushSealPlatform.apns,
        ).refusal,
        GatewayKeyRefusal.keyMismatch,
      );
      expect(
        selectPinnedGatewayKey(
          offer(publicKey: '***'),
          pinned,
          platform: PushSealPlatform.apns,
        ).refusal,
        GatewayKeyRefusal.keyMismatch,
      );
    });

    test('a platform the server does not route sealed is refused', () {
      expect(
        selectPinnedGatewayKey(
          offer(p: const ['fcm']),
          pinned,
          platform: PushSealPlatform.apnsVoip,
        ).refusal,
        GatewayKeyRefusal.platformNotOffered,
      );
    });
  });

  test('sealToPinnedGateway produces a blob only the gateway opens', () async {
    final pair = await _gateway(7);
    final (id, key) = await _wire(pair);
    final pinned = parsePinnedGatewayKeys('$id:$key').single;
    final a = await sealToPinnedGateway(
      key: pinned,
      platform: PushSealPlatform.apnsVoip,
      token: 'ab' * 32,
      environment: PushSealEnvironment.sandbox,
      app: 'cz.zcloud.jay',
    );
    final b = await sealToPinnedGateway(
      key: pinned,
      platform: PushSealPlatform.apnsVoip,
      token: 'ab' * 32,
      environment: PushSealEnvironment.sandbox,
      app: 'cz.zcloud.jay',
    );
    // A fresh ephemeral key per sealing: two registrations look unrelated.
    expect(a, isNot(b));
    expect(a.length, lessThanOrEqualTo(1024));
    final opened = await openPushToken(keyPairs: [pair], sealed: a);
    expect(opened.platform, PushSealPlatform.apnsVoip);
    expect(opened.token, 'ab' * 32);
    expect(opened.environment, PushSealEnvironment.sandbox);
    final other = await _gateway(8);
    expect(
      () => openPushToken(keyPairs: [other], sealed: a),
      throwsA(isA<PushSealException>()),
    );
  });

  test('newPushKey is 32 random bytes', () {
    final a = newPushKey();
    expect(a, hasLength(32));
    expect(a, isNot(newPushKey()));
  });

  group('ApiClient', () {
    test('getPushGatewayKey parses the offer', () async {
      final (api, adapter) = _client(
        body: {
          'keyId': 'b4c5f7d4caff6d0e',
          'publicKey': 'RQACm-1oOG23Bdrs4j8aeVcTBPd7mD9pRDf582lujkU',
          'platforms': ['fcm', 'apns'],
        },
      );
      final offer = await api.getPushGatewayKey();
      expect(adapter.requests.single.path, '/push/gateway-key');
      expect(offer!.keyId, 'b4c5f7d4caff6d0e');
      expect(offer.platforms, ['fcm', 'apns']);
    });

    test('getPushGatewayKey: 404 is null, other errors throw', () async {
      final (api404, _) = _client(
        status: 404,
        body: {'error': 'gateway_not_configured'},
      );
      expect(await api404.getPushGatewayKey(), isNull);
      final (api500, _) = _client(status: 500);
      expect(api500.getPushGatewayKey(), throwsA(isA<DioException>()));
    });

    test('registerSealedPush sends the gateway body', () async {
      final (api, adapter) = _client(status: 204);
      await api.registerSealedPush(
        deviceId: 'dev-1',
        providerClass: 'fcm',
        sealedToken: 'SEALED',
        keyId: 'b4c5f7d4caff6d0e',
        pushKey: List.filled(32, 1),
        locale: 'cs',
        ringCalls: true,
      );
      final r = adapter.requests.single;
      expect(r.method, 'PUT');
      expect(r.path, '/devices/dev-1/push-token');
      expect(r.data, {
        'platform': 'gateway',
        'class': 'fcm',
        'token': 'SEALED',
        'keyId': 'b4c5f7d4caff6d0e',
        'pushKey': base64UrlNoPad(List.filled(32, 1)),
        'locale': 'cs',
        'ringCalls': true,
      });
    });

    test('registerSealedVoip sends the gateway body', () async {
      final (api, adapter) = _client(status: 204);
      await api.registerSealedVoip(
        deviceId: 'dev-1',
        sealedToken: 'SEALED',
        keyId: 'b4c5f7d4caff6d0e',
        pushKey: List.filled(32, 2),
      );
      final r = adapter.requests.single;
      expect(r.path, '/devices/dev-1/voip-token');
      expect(r.data, {
        'platform': 'gateway',
        'token': 'SEALED',
        'keyId': 'b4c5f7d4caff6d0e',
        'pushKey': base64UrlNoPad(List.filled(32, 2)),
      });
    });
  });
}
