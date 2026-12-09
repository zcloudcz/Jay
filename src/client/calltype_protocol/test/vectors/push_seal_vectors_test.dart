import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_protocol/crypto/push_seal.dart';
import 'package:calltype_protocol/testing/push_seal_vector_scenario.dart';
import 'package:calltype_protocol/testing/session_vector_scenario.dart'
    show encodeVectors;
import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

/// RFC 5869 HKDF-SHA256 with a salt and one output block, written from the
/// RFC on top of package:crypto, so the seal key is checked against a second
/// implementation.
List<int> hkdf(List<int> ikm, List<int> salt, List<int> info) {
  final prk = hash.Hmac(hash.sha256, salt).convert(ikm).bytes;
  return hash.Hmac(hash.sha256, prk).convert([...info, 1]).bytes;
}

void main() {
  final v = loadPushSealVectors();
  Uint8List b(Object? s) => decodeBase64UrlLenient(s as String);

  test('regenerating from the code gives the committed file exactly', () async {
    expect(encodeVectors(await buildPushSealVectors()), encodeVectors(v));
  });

  test('every sealed token opens with the gateway seed', () async {
    final gateway = await X25519().newKeyPairFromSeed(
      b(v['gateway']['privateSeed']),
    );
    final gwPub = b(v['gateway']['publicKey']);
    expect(
      v['gateway']['keyId'],
      hash.sha256.convert(gwPub).toString().substring(0, 16),
    );
    for (final MapEntry(:key, value: s)
        in (v['sealed'] as Map<String, dynamic>).entries) {
      final opened = await openPushToken(
        keyPairs: [gateway],
        sealed: s['sealed'] as String,
      );
      expect(opened.platform.wire, s['platform'], reason: key);
      expect(opened.token, s['token'], reason: key);
      expect(opened.environment.name, s['env'], reason: key);
      expect(opened.app, s['app'], reason: key);
    }
  });

  test('layout and seal key match an independent HKDF', () async {
    final gwPub = b(v['gateway']['publicKey']);
    for (final s in (v['sealed'] as Map<String, dynamic>).values) {
      final sealed = b(s['sealed']);
      final ephPub = b(s['ephemeralPublic']);
      expect(
        sealed.sublist(0, 8),
        hash.sha256.convert(gwPub).bytes.sublist(0, 8),
      );
      expect(sealed.sublist(8, 40), ephPub);
      expect(sealed.sublist(40, 52), b(s['nonce']));
      final key = hkdf(b(s['sharedSecret']), [
        ...ephPub,
        ...gwPub,
      ], utf8.encode('CallType-PushSeal-v1'));
      final plaintext = await AesGcm.with256bits().decrypt(
        SecretBox(
          sealed.sublist(52, sealed.length - 16),
          nonce: sealed.sublist(40, 52),
          mac: Mac(sealed.sublist(sealed.length - 16)),
        ),
        secretKey: SecretKey(key),
      );
      final expected = s['platform'] == 'webpush' ? 2560 : 512;
      expect(plaintext.length, expected);
      final json = jsonDecode(utf8.decode(plaintext)) as Map;
      expect(json.keys.toList(), ['v', 'p', 't', 'env', 'app', 'pad']);
      expect(json['t'], s['token']);
    }
  });

  test('push data decrypts and is reproduced with the fixed nonce', () async {
    final pd = v['pushData'] as Map<String, dynamic>;
    final cipher = PushDataCipher(b(pd['pushKey']));
    for (final name in ['message', 'call']) {
      final entry = pd[name] as Map<String, dynamic>;
      final data = await cipher.decrypt(entry['d'] as String);
      expect(jsonEncode(data!.toJson()), entry['plaintext'], reason: name);
      expect(
        await cipher.encrypt(data, nonceForVectors: b(entry['nonce'])),
        entry['d'],
      );
    }
  });

  test('collapse values (AC-H4) match an independent HMAC', () {
    final c = v['collapse'] as Map<String, dynamic>;
    final convs = (c['conversations'] as List).cast<String>();
    for (final (keyName, listName) in [('pushKeyA', 'a'), ('pushKeyB', 'b')]) {
      final key = b(c[keyName]);
      final values = (c[listName] as List).cast<String>();
      for (var i = 0; i < convs.length; i++) {
        expect(
          values[i],
          hash.Hmac(hash.sha256, key)
              .convert(utf8.encode('collapse|${convs[i]}'))
              .toString()
              .substring(0, 32),
        );
      }
    }
    // Two devices, one conversation: different; one device: stable.
    expect((c['a'] as List)[0], isNot((c['b'] as List)[0]));
    expect((c['a'] as List)[0], isNot((c['a'] as List)[1]));
  });
}
