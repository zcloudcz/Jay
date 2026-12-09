import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_protocol/crypto/push_seal.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

void main() {
  late SimpleKeyPair gateway;
  late List<int> gwPub;
  late SimpleKeyPair previous;

  setUpAll(() async {
    gateway = await X25519().newKeyPairFromSeed(List.filled(32, 7));
    gwPub = (await gateway.extractPublicKey()).bytes;
    previous = await X25519().newKeyPairFromSeed(List.filled(32, 8));
  });

  const fcm = PushSealedToken(
    platform: PushSealPlatform.fcm,
    token: 'fcm-token-123',
    environment: PushSealEnvironment.prod,
    app: 'cz.zcloud.jay',
  );

  group('sealed token', () {
    test('round trip for every platform, padded sizes', () async {
      for (final p in PushSealPlatform.values) {
        final t = PushSealedToken(
          platform: p,
          token: p == PushSealPlatform.webpush
              ? jsonEncode({
                  'endpoint': 'https://web.push.apple.com/${'x' * 1900}',
                  'keys': {'p256dh': 'k', 'auth': 'a'},
                })
              : 'tok-${p.wire}',
          environment: PushSealEnvironment.sandbox,
          app: 'cz.zcloud.jay',
        );
        final sealed = await sealPushToken(gatewayPublicKey: gwPub, token: t);
        expect(sealed, isNot(contains('=')));
        expect(sealed.length, lessThanOrEqualTo(maxSealedPushTokenLength));
        final bytes = decodeBase64UrlLenient(sealed);
        expect(bytes.length, 8 + 32 + 12 + p.paddedSize + 16);
        expect(
          bytes.sublist(0, 8),
          hex(pushGatewayKeyId(gwPub)),
          reason: 'key id prefix',
        );
        final opened = await openPushToken(
          keyPairs: [previous, gateway],
          sealed: sealed,
        );
        expect(opened.platform, p);
        expect(opened.token, t.token);
        expect(opened.environment, PushSealEnvironment.sandbox);
        expect(opened.app, 'cz.zcloud.jay');
      }
    });

    test('two sealings of one token look unrelated', () async {
      final a = await sealPushToken(gatewayPublicKey: gwPub, token: fcm);
      final b = await sealPushToken(gatewayPublicKey: gwPub, token: fcm);
      expect(a.substring(0, 10), b.substring(0, 10)); // key id only
      expect(a, isNot(b));
    });

    test('tamper: every byte region fails to open', () async {
      final sealed = await sealPushToken(gatewayPublicKey: gwPub, token: fcm);
      final bytes = decodeBase64UrlLenient(sealed);
      for (final (at, reason) in [
        (0, 'unknown_key'),
        (10, 'decrypt'), // ephemeral key
        (45, 'decrypt'), // nonce
        (60, 'decrypt'), // ciphertext
        (bytes.length - 1, 'decrypt'), // tag
      ]) {
        final copy = Uint8List.fromList(bytes)..[at] ^= 0x01;
        await expectLater(
          openPushToken(keyPairs: [gateway], sealed: base64UrlNoPad(copy)),
          throwsA(
            isA<PushSealException>().having((e) => e.reason, 'reason', reason),
          ),
          reason: 'byte $at',
        );
      }
    });

    test('wrong key, malformed and truncated input', () async {
      final sealed = await sealPushToken(gatewayPublicKey: gwPub, token: fcm);
      await expectLater(
        openPushToken(keyPairs: [previous], sealed: sealed),
        throwsA(isA<PushSealException>()),
      );
      for (final bad in [
        '',
        '!!!',
        sealed.substring(0, sealed.length - 4),
        'A' * (maxSealedPushTokenLength + 1),
      ]) {
        await expectLater(
          openPushToken(keyPairs: [gateway], sealed: bad),
          throwsA(isA<PushSealException>()),
          reason: bad.length.toString(),
        );
      }
      // Padded form decodes as well.
      final padded = sealed + '=' * ((4 - sealed.length % 4) % 4);
      expect(
        (await openPushToken(keyPairs: [gateway], sealed: padded)).token,
        fcm.token,
      );
    });

    test('a token too long for its padded size is refused', () async {
      expect(
        sealPushToken(
          gatewayPublicKey: gwPub,
          token: PushSealedToken(
            platform: PushSealPlatform.fcm,
            token: 'x' * 500,
            environment: PushSealEnvironment.prod,
            app: 'a',
          ),
        ),
        throwsA(isA<PushSealException>()),
      );
      expect(
        sealPushToken(gatewayPublicKey: [1, 2, 3], token: fcm),
        throwsA(isA<PushSealException>()),
      );
    });

    test('a low-order gateway key is refused', () async {
      // The all-zero point gives an all-zero shared secret.
      expect(
        sealPushToken(gatewayPublicKey: List.filled(32, 0), token: fcm),
        throwsA(
          isA<PushSealException>().having((e) => e.reason, 'r', 'bad_key'),
        ),
      );
    });

    test('key id is 16 hex characters of SHA-256', () {
      final id = pushGatewayKeyId(gwPub);
      expect(RegExp(r'^[0-9a-f]{16}$').hasMatch(id), isTrue);
      expect(() => pushGatewayKeyId([1]), throwsA(isA<PushSealException>()));
    });
  });

  group('push data', () {
    final key = List.generate(32, (i) => i);
    const data = PushData(
      type: 'group_message',
      conversationId: '91aa0000-0000-4000-8000-000000000001',
    );

    test('round trip with and without callId', () async {
      final cipher = PushDataCipher(key);
      final d = await cipher.encrypt(data);
      expect(d.length, lessThanOrEqualTo(maxPushDataLength));
      expect(await cipher.decrypt(d), data);
      const call = PushData(
        type: 'call_ring',
        conversationId: 'peer',
        callId: 'c0110000-0000-4000-8000-000000000003',
      );
      expect(await cipher.decrypt(await cipher.encrypt(call)), call);
      expect(
        jsonEncode(call.toJson()),
        '{"type":"call_ring","conversationId":"peer",'
        '"callId":"c0110000-0000-4000-8000-000000000003","v":1}',
      );
    });

    test('tamper, wrong key, garbage: null, never throws', () async {
      final cipher = PushDataCipher(key);
      final d = await cipher.encrypt(data);
      final bytes = decodeBase64UrlLenient(d);
      for (var at = 0; at < bytes.length; at += 7) {
        final copy = Uint8List.fromList(bytes)..[at] ^= 0x80;
        expect(await cipher.decrypt(base64UrlNoPad(copy)), isNull);
      }
      final other = PushDataCipher(List.filled(32, 1));
      expect(await other.decrypt(d), isNull);
      for (final bad in ['', '!!', 'AAAA', 'A' * 2000]) {
        expect(await cipher.decrypt(bad), isNull, reason: bad);
      }
    });

    test('the AAD is bound', () async {
      final nonce = List.filled(12, 3);
      final box = await AesGcm.with256bits().encrypt(
        utf8.encode(jsonEncode(data.toJson())),
        secretKey: SecretKey(key),
        nonce: nonce,
      );
      final noAad = base64UrlNoPad([
        ...nonce,
        ...box.cipherText,
        ...box.mac.bytes,
      ]);
      expect(await PushDataCipher(key).decrypt(noAad), isNull);
    });

    test('invalid input is refused at encrypt', () async {
      expect(() => PushDataCipher([1, 2]), throwsA(isA<PushSealException>()));
      final cipher = PushDataCipher(key);
      for (final bad in const [
        PushData(type: 'Message', conversationId: 'x'),
        PushData(type: 'message', conversationId: ''),
        PushData(type: 'message', conversationId: 'x', callId: ''),
      ]) {
        expect(cipher.encrypt(bad), throwsA(isA<PushSealException>()));
      }
    });
  });

  group('collapse (AC-H4)', () {
    final a = List.generate(32, (i) => i);
    final b = List.generate(32, (i) => 255 - i);
    const conv = '91aa0000-0000-4000-8000-000000000001';

    test('stable per device and conversation, different per device', () {
      expect(pushCollapse(a, conv), pushCollapse(a, conv));
      expect(pushCollapse(a, conv), isNot(pushCollapse(b, conv)));
      expect(pushCollapse(a, conv), isNot(pushCollapse(a, '${conv}x')));
      expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(pushCollapse(a, conv)), isTrue);
      expect(pushCollapse(a, conv), isNot(contains(conv.substring(0, 8))));
      expect(() => pushCollapse([1], conv), throwsA(isA<PushSealException>()));
    });
  });
}

List<int> hex(String h) => [
  for (var i = 0; i < h.length; i += 2)
    int.parse(h.substring(i, i + 2), radix: 16),
];
