import 'dart:convert';

import 'package:calltype_protocol/crypto/bot_delegation.dart';
import 'package:calltype_protocol/messaging/bot_delegation.dart';
import 'package:calltype_protocol/testing/bot_delegation_vector_scenario.dart';
import 'package:calltype_protocol/testing/session_vector_scenario.dart'
    show encodeVectors;
import 'package:crypto/crypto.dart' as hash;
import 'package:test/test.dart';

void main() {
  final v = loadBotDelegationVectors();
  final ids = v['ids'] as Map<String, dynamic>;
  final ownerKey = base64Decode(v['owner']['signingKey'] as String);
  final nowMs = v['nowMs'] as int;

  test('regenerating from the code gives the committed file exactly', () async {
    expect(encodeVectors(await buildBotDelegationVectors()), encodeVectors(v));
  });

  test('payload, hash and fingerprint match independent SHA-256', () {
    final list = v['list'] as Map<String, dynamic>;
    final payload = base64Decode(list['payload'] as String);
    expect(utf8.decode(payload), list['payloadText']);
    expect(
      list['payloadHash'],
      base64Encode(hash.sha256.convert(payload).bytes),
    );
    final digest = hash.sha256.convert(ownerKey).toString().substring(0, 32);
    expect(
      v['owner']['keyFp'],
      [for (var i = 0; i < 32; i += 4) digest.substring(i, i + 4)].join(' '),
    );
  });

  test('the committed list verifies and its signature is reproduced', () async {
    final list = v['list'] as Map<String, dynamic>;
    final signed = SignedBotDelegation(
      payload: list['payload'] as String,
      signature: list['signature'] as String,
    );
    final verified = await verifyBotDelegation(
      signed,
      ownerSigningKey: ownerKey,
      expectedBotId: ids['bot'] as String,
      expectedOwnerId: ids['owner'] as String,
      minVersion: 1,
      nowMs: nowMs,
    );
    expect(verified.version, 4);
    expect(base64Encode(verified.canonicalBytes()), list['payload']);
  });

  test('every rejection case fails with its reason', () async {
    for (final r in (v['rejections'] as List).cast<Map<String, dynamic>>()) {
      final list = r['list'] as Map<String, dynamic>;
      await expectLater(
        verifyBotDelegation(
          SignedBotDelegation(
            payload: list['payload'] as String,
            signature: list['signature'] as String,
          ),
          ownerSigningKey: ownerKey,
          expectedBotId: ids['bot'] as String,
          expectedOwnerId: ids['owner'] as String,
          minVersion: 1,
          nowMs: nowMs,
          rootVerified: r['rootVerified'] as bool,
        ),
        throwsA(
          isA<BotDelegationException>()
              .having((e) => e.reason, 'reason', r['reason'])
              .having((e) => e.detail, 'detail', r['detail']),
        ),
        reason: r['name'] as String,
      );
    }
  });

  test('the committed messages decode', () {
    final m = v['messages'] as Map<String, dynamic>;
    expect(BotDelegationMessage.decode(m[botDelegationType]), isNotNull);
    expect(
      BotDelegationRequest.decode(m[botDelegationRequestType])!.requestId,
      ids['request'],
    );
    final state = BotDelegationState.decode(m[botDelegationStateType])!;
    expect(state.root.keyFp, v['owner']['keyFp']);
    expect(state.payloadHash, v['list']['payloadHash']);
  });
}
