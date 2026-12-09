import 'dart:convert';

import 'package:calltype_protocol/messaging/read_state.dart';
import 'package:test/test.dart';

void main() {
  const id = 'b0000000-0000-4000-8000-000000000001';

  test('round trip', () {
    const payload = ReadStatePayload(
      conversationId: id,
      readUpTo: 1762682400123,
    );
    final body = payload.encode();
    expect(jsonDecode(body), {
      'v': 1,
      'conversationId': id,
      'readUpTo': 1762682400123,
    });
    expect(ReadStatePayload.decode(body), payload);
  });

  test('encode refuses what a receiver would drop', () {
    for (final bad in [
      const ReadStatePayload(conversationId: '', readUpTo: 1),
      const ReadStatePayload(conversationId: ' x', readUpTo: 1),
      ReadStatePayload(conversationId: 'x' * 65, readUpTo: 1),
      const ReadStatePayload(conversationId: id, readUpTo: 0),
      const ReadStatePayload(conversationId: id, readUpTo: -5),
      const ReadStatePayload(conversationId: id, readUpTo: maxReadUpTo + 1),
    ]) {
      expect(bad.encode, throwsArgumentError, reason: '$bad');
    }
  });

  test('decode returns null for invalid input and never throws', () {
    for (final body in <Object?>[
      null,
      42,
      '',
      'not json',
      '[]',
      '{}',
      jsonEncode({'v': 2, 'conversationId': id, 'readUpTo': 5}),
      jsonEncode({'conversationId': id, 'readUpTo': 5}),
      jsonEncode({'v': 1, 'conversationId': 7, 'readUpTo': 5}),
      jsonEncode({'v': 1, 'conversationId': '', 'readUpTo': 5}),
      jsonEncode({'v': 1, 'conversationId': id, 'readUpTo': '5'}),
      jsonEncode({'v': 1, 'conversationId': id, 'readUpTo': 5.5}),
      jsonEncode({'v': 1, 'conversationId': id, 'readUpTo': 0}),
      jsonEncode({'v': 1, 'conversationId': id}),
      jsonEncode({'v': 1, 'conversationId': 'x' * 65, 'readUpTo': 5}),
      '{"v":1,"conversationId":"$id","readUpTo":5,"pad":"${'x' * 1100}"}',
    ]) {
      expect(ReadStatePayload.decode(body), isNull, reason: '$body');
    }
  });

  test('unknown extra keys are ignored', () {
    expect(
      ReadStatePayload.decode(
        jsonEncode({'v': 1, 'conversationId': id, 'readUpTo': 5, 'x': true}),
      ),
      const ReadStatePayload(conversationId: id, readUpTo: 5),
    );
  });

  group('v2 (thread read state)', () {
    const root = '3f0c0000-0000-4000-8000-0000000000aa';

    test('v1 stays byte for byte and ignores a threadRoot key', () {
      expect(
        const ReadStatePayload(conversationId: id, readUpTo: 5).encode(),
        '{"v":1,"conversationId":"$id","readUpTo":5}',
      );
      final decoded = ReadStatePayload.decode(
        jsonEncode({
          'v': 1,
          'conversationId': id,
          'threadRoot': root,
          'readUpTo': 5,
        }),
      );
      expect(decoded, const ReadStatePayload(conversationId: id, readUpTo: 5));
      expect(decoded!.threadRoot, isNull);
      expect(decoded.version, 1);
    });

    test('round trip with threadRoot', () {
      const payload = ReadStatePayload(
        conversationId: id,
        readUpTo: 1765270805000,
        threadRoot: root,
      );
      final body = payload.encode();
      expect(
        body,
        '{"v":2,"conversationId":"$id","threadRoot":"$root",'
        '"readUpTo":1765270805000}',
      );
      expect(ReadStatePayload.decode(body), payload);
      expect(payload.version, 2);
      expect(
        payload ==
            const ReadStatePayload(conversationId: id, readUpTo: 1765270805000),
        isFalse,
      );
    });

    test('an old decoder (v == 1 only) drops every v2 body', () {
      // Release 1.0.0 build 10 accepts exactly v == 1.
      final body = const ReadStatePayload(
        conversationId: id,
        readUpTo: 5,
        threadRoot: root,
      ).encode();
      expect((jsonDecode(body) as Map)['v'], isNot(1));
    });

    test('v2 without a valid threadRoot is null and never throws', () {
      for (final body in [
        jsonEncode({'v': 2, 'conversationId': id, 'readUpTo': 5}),
        jsonEncode({
          'v': 2,
          'conversationId': id,
          'threadRoot': '',
          'readUpTo': 5,
        }),
        jsonEncode({
          'v': 2,
          'conversationId': id,
          'threadRoot': 'x' * 65,
          'readUpTo': 5,
        }),
        jsonEncode({
          'v': 2,
          'conversationId': id,
          'threadRoot': 7,
          'readUpTo': 5,
        }),
        jsonEncode({
          'v': 2,
          'conversationId': id,
          'threadRoot': root,
          'readUpTo': 0,
        }),
        jsonEncode({
          'v': 3,
          'conversationId': id,
          'threadRoot': root,
          'readUpTo': 5,
        }),
      ]) {
        expect(ReadStatePayload.decode(body), isNull, reason: body);
      }
    });

    test('encode refuses an invalid thread root', () {
      for (final bad in [
        const ReadStatePayload(conversationId: id, readUpTo: 1, threadRoot: ''),
        const ReadStatePayload(
          conversationId: id,
          readUpTo: 1,
          threadRoot: ' x',
        ),
        ReadStatePayload(conversationId: id, readUpTo: 1, threadRoot: 'x' * 65),
      ]) {
        expect(bad.encode, throwsArgumentError, reason: '$bad');
      }
    });
  });
}
