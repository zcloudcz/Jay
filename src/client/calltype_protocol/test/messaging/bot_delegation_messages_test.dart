import 'dart:convert';

import 'package:calltype_protocol/crypto/bot_delegation.dart';
import 'package:calltype_protocol/messaging/bot_delegation.dart';
import 'package:test/test.dart';

const device = '77f00000-0000-4000-8000-000000000002';
const owner = '8a1d0000-0000-4000-8000-000000000003';
const request = '0e0e0000-0000-4000-8000-000000000007';
const fp = '3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18';
final hash32 = base64Encode(List.filled(32, 1));
const signed = SignedBotDelegation(payload: 'cGF5bG9hZA==', signature: 'c2ln');

const root = BotRootOwner(ownerId: owner, keyFp: fp, verified: true);

BotDelegationState legacyCurrent() => const BotDelegationState(
  deviceId: device,
  requestId: request,
  status: BotDelegationStatus.current,
  mode: BotDelegationMode.legacy,
  version: 0,
  root: root,
  legacy: BotLegacyConfig(
    staticHandles: ['CT-AB12-CD34', 'CT-EF56-GH78'],
    groupMembers: true,
    publicDm: false,
  ),
  botTime: 1765270805000,
);

BotDelegationState signedApplied() => BotDelegationState(
  deviceId: device,
  status: BotDelegationStatus.applied,
  mode: BotDelegationMode.signed,
  version: 4,
  payloadHash: hash32,
  appliedAt: 1765270805000,
  relay: BotRelayState.failed,
  relayError: 'not_a_member',
  root: root,
  list: signed,
  isolation: const BotIsolationStatus(
    mode: BotIsolationMode.notApplicable,
    backend: 'none',
    checkedAt: 1,
  ),
  botTime: 1765270805000,
);

void main() {
  group('bot-delegation', () {
    test('round trip', () {
      final body = const BotDelegationMessage(signed).encode();
      expect(
        body,
        '{"v":1,"list":{"payload":"cGF5bG9hZA==","signature":"c2ln"}}',
      );
      expect(BotDelegationMessage.decode(body)!.list, signed);
    });

    test('invalid bodies are null and never throw', () {
      for (final c in <Object?>[
        null,
        1,
        '',
        'x',
        '{}',
        jsonEncode({'v': 2, 'list': signed.toJson()}),
        jsonEncode({'v': 1, 'list': null}),
        jsonEncode({
          'v': 1,
          'list': {'payload': 1},
        }),
        jsonEncode({
          'v': 1,
          'list': {'payload': 'a' * 25000, 'signature': 'b'},
        }),
      ]) {
        expect(BotDelegationMessage.decode(c), isNull, reason: '$c');
      }
    });
  });

  group('bot-delegation-request', () {
    test('round trip and refusals', () {
      final body = const BotDelegationRequest(request).encode();
      expect(body, '{"v":1,"requestId":"$request"}');
      expect(BotDelegationRequest.decode(body)!.requestId, request);
      for (final c in <Object?>[
        null,
        '{}',
        jsonEncode({'v': 1, 'requestId': request.toUpperCase()}),
        jsonEncode({'v': 1, 'requestId': 'x'}),
        jsonEncode({'v': 2, 'requestId': request}),
      ]) {
        expect(BotDelegationRequest.decode(c), isNull, reason: '$c');
      }
      expect(
        () => const BotDelegationRequest('nope').encode(),
        throwsArgumentError,
      );
    });
  });

  group('bot-delegation-state', () {
    test('legacy current answer carries root and legacy config', () {
      final s = BotDelegationState.decode(legacyCurrent().encode())!;
      expect(s.status, BotDelegationStatus.current);
      expect(s.requestId, request);
      expect(s.mode, BotDelegationMode.legacy);
      expect(s.version, 0);
      expect(s.list, isNull);
      expect(s.root.ownerId, owner);
      expect(s.root.keyFp, fp);
      expect(s.legacy!.staticHandles, ['CT-AB12-CD34', 'CT-EF56-GH78']);
      expect(s.isolation, isNull); // absent = old runtime
    });

    test('signed applied answer with relay failure and isolation', () {
      final body = signedApplied().encode();
      expect((jsonDecode(body) as Map).keys.toList(), [
        'v',
        'deviceId',
        'requestId',
        'status',
        'reason',
        'detail',
        'mode',
        'version',
        'payloadHash',
        'appliedAt',
        'relay',
        'relayError',
        'root',
        'list',
        'isolation',
        'botTime',
      ]);
      final s = BotDelegationState.decode(body)!;
      expect(s.relay, BotRelayState.failed);
      expect(s.relayError, 'not_a_member');
      expect(s.list, signed);
      expect(s.isolation!.mode, BotIsolationMode.notApplicable);
      expect((jsonDecode(body) as Map)['isolation']['mode'], 'not_applicable');
    });

    test('rejected answer carries every reason code (AC-C4)', () {
      for (final reason in BotDelegationReason.all) {
        final state = BotDelegationState(
          deviceId: device,
          status: BotDelegationStatus.rejected,
          reason: reason,
          detail: reason == BotDelegationReason.invalidGrant
              ? BotDelegationDetail.limit
              : null,
          mode: BotDelegationMode.legacy,
          version: 0,
          root: root,
          botTime: 1765270805000,
        );
        final s = BotDelegationState.decode(state.encode())!;
        expect(s.reason, reason);
        expect(s.detail, state.detail);
        expect(s.botTime, 1765270805000);
      }
    });

    test('a newer reason code is kept; a malformed one is not', () {
      final json = jsonDecode(signedApplied().encode()) as Map;
      json['status'] = 'rejected';
      json['reason'] = 'future_reason';
      json['detail'] = 'Bad Detail';
      final s = BotDelegationState.decode(jsonEncode(json))!;
      expect(s.reason, 'future_reason');
      expect(s.detail, isNull);
      json['reason'] = 'Not A Code';
      expect(BotDelegationState.decode(jsonEncode(json)), isNull);
    });

    test('an unknown isolation mode reads as unknown (null)', () {
      final json = jsonDecode(signedApplied().encode()) as Map;
      json['isolation'] = {'mode': 'quantum', 'backend': 'x', 'checkedAt': 1};
      expect(BotDelegationState.decode(jsonEncode(json))!.isolation, isNull);
    });

    test('unknown keys ignored', () {
      final json = jsonDecode(legacyCurrent().encode()) as Map;
      json['future'] = {'x': 1};
      expect(BotDelegationState.decode(jsonEncode(json)), isNotNull);
    });

    test('invalid and inconsistent states are null and never throw', () {
      final legacy =
          jsonDecode(legacyCurrent().encode()) as Map<String, dynamic>;
      final applied =
          jsonDecode(signedApplied().encode()) as Map<String, dynamic>;
      Map<String, dynamic> l(String k, Object? v) => {...legacy, k: v};
      Map<String, dynamic> a(String k, Object? v) => {...applied, k: v};
      for (final c in <Map<String, dynamic>>[
        l('v', 2),
        l('deviceId', 'x'),
        l('status', 'done'),
        l('mode', 'other'),
        l('version', -1),
        l('botTime', null),
        l('root', null),
        l('root', {'ownerId': owner, 'keyFp': 'abc', 'verified': true}),
        l('root', {'ownerId': owner, 'keyFp': fp, 'verified': 'yes'}),
        l('requestId', null), // current needs it
        l('requestId', 'x'),
        l('legacy', {'static': 'x', 'groupMembers': true, 'publicDm': false}),
        l('legacy', {
          'static': [' CT-1'],
          'groupMembers': true,
          'publicDm': false,
        }),
        l('legacy', {
          'static': [for (var i = 0; i < 51; i++) 'CT-$i'],
          'groupMembers': true,
          'publicDm': false,
        }),
        l('mode', 'signed'), // version 0 must be legacy
        l('list', signed.toJson()), // version 0 has no list
        l('payloadHash', hash32), // version 0 has no hash
        a('mode', 'legacy'), // version > 0 must be signed
        a('list', null),
        a('payloadHash', null),
        a('payloadHash', 'short'),
        a('relay', null),
        a('relay', 'teleported'),
        a('appliedAt', -5),
        a('list', {'payload': 5}),
        {...applied, 'status': 'rejected', 'reason': null},
        a('pad', 'x' * (maxBotDelegationStateBytes)),
      ]) {
        final body = jsonEncode(c);
        expect(
          () => BotDelegationState.decode(body),
          returnsNormally,
          reason: body,
        );
        expect(BotDelegationState.decode(body), isNull, reason: body);
      }
      for (final c in <Object?>[null, 7, '', '[]', 'nope']) {
        expect(BotDelegationState.decode(c), isNull);
      }
    });

    test('applied and rejected ignore a stray requestId', () {
      final json = jsonDecode(signedApplied().encode()) as Map;
      json['requestId'] = request;
      expect(BotDelegationState.decode(jsonEncode(json))!.requestId, isNull);
    });

    test('encode refuses what a receiver would drop or change', () {
      expect(
        () => BotDelegationState(
          deviceId: device,
          status: BotDelegationStatus.rejected,
          mode: BotDelegationMode.legacy,
          version: 0,
          root: root,
          botTime: 1,
        ).encode(),
        throwsArgumentError,
      );
      expect(
        () => BotDelegationState(
          deviceId: device,
          status: BotDelegationStatus.applied,
          mode: BotDelegationMode.signed,
          version: 2,
          payloadHash: hash32,
          relay: BotRelayState.published,
          relayError: 'x_y',
          root: root,
          list: signed,
          botTime: 1,
        ).encode(),
        throwsArgumentError,
      );
    });
  });
}
