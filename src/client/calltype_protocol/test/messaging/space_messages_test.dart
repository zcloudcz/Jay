import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/space_invite.dart';
import 'package:calltype_protocol/messaging/space_key.dart';
import 'package:calltype_protocol/messaging/space_state.dart';
import 'package:test/test.dart';

const spaceId = '6d0c0000-0000-4000-8000-000000000001';
const a = '91aa0000-0000-4000-8000-000000000002';
const b = 'b7e20000-0000-4000-8000-000000000003';
const c = 'c0de0000-0000-4000-8000-000000000004';

String scope(int i) =>
    '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';

SpaceKeyEntry entry(String scopeId, int epoch, int fill) {
  final key = List<int>.filled(32, fill);
  return SpaceKeyEntry(
    scopeId: scopeId,
    epoch: epoch,
    key: Uint8List.fromList(key),
    commitment: computeSpaceKeyCommitment(
      scopeKey: key,
      spaceId: spaceId,
      scopeId: scopeId,
      epoch: epoch,
    ),
  );
}

void main() {
  group('SpaceState', () {
    final valid = {
      'v': 1,
      'name': '  Jay vývoj  ',
      'description': 'Release work',
      'emoji': '\u{1F680}',
      'categories': [
        {'id': 'c1', 'name': 'Engineering'},
      ],
      'order': [
        {'id': a, 'category': null},
        {'id': b, 'category': 'c1'},
      ],
      'future': 'ignored',
    };

    test('parses, trims, ignores unknown keys, round trips', () {
      final s = SpaceState.fromJson(valid)!;
      expect(s.name, 'Jay vývoj');
      expect(s.order, [
        const SpaceOrderEntry(id: a),
        const SpaceOrderEntry(id: b, category: 'c1'),
      ]);
      expect(s.validate(), isNull);
      expect(SpaceState.fromJson(s.toJson()), s);
      expect(s.toJson().keys, [
        'v',
        'name',
        'description',
        'emoji',
        'categories',
        'order',
      ]);
      expect(SpaceState.fromJson({'v': 1, 'name': 'x'})!.order, isEmpty);
    });

    test('refuses invalid content', () {
      Map<String, dynamic> w(String k, Object? v) => {...valid, k: v};
      for (final bad in [
        w('v', 2),
        w('name', ''),
        w('name', '   '),
        w('name', 'x' * 81),
        w('name', 5),
        w('description', 'x' * 501),
        w('emoji', 'ab'),
        w('emoji', '\u{1F680}\u{1F680}'),
        w('categories', [
          for (var i = 0; i < 21; i++) {'id': 'c$i', 'name': 'n'},
        ]),
        w('categories', [
          {'id': 'C1', 'name': 'n'},
        ]),
        w('categories', [
          {'id': 'c123456789', 'name': 'n'},
        ]),
        w('categories', [
          {'id': 'c1', 'name': 'x' * 41},
        ]),
        w('categories', [
          {'id': 'c1', 'name': 'a'},
          {'id': 'c1', 'name': 'b'},
        ]),
        w('order', [
          {'id': a.toUpperCase()},
        ]),
        w('order', [
          {'id': a, 'category': 3},
        ]),
        w('order', 'x'),
      ]) {
        expect(SpaceState.fromJson(bad), isNull, reason: '$bad');
      }
      expect(SpaceState.fromJson('x'), isNull);
      expect(SpaceState.fromJson(null), isNull);
    });

    test('lenient where a stale writer is harmless', () {
      final s = SpaceState.fromJson({
        ...valid,
        'order': [
          {'id': a, 'category': 'gone'},
          {'id': b},
          {'id': a, 'category': 'c1'},
        ],
      })!;
      expect(s.order, [
        const SpaceOrderEntry(id: a),
        const SpaceOrderEntry(id: b),
      ]);
      // The writer itself must not produce such entries.
      expect(
        const SpaceState(
          name: 'x',
          order: [
            SpaceOrderEntry(id: a),
            SpaceOrderEntry(id: a),
          ],
        ).validate(),
        'invalid',
      );
    });

    test('arrange: ordered first, unlisted dropped, new ones appended', () {
      final s = SpaceState(
        name: 'x',
        categories: const [SpaceCategory(id: 'c1', name: 'E')],
        order: const [
          SpaceOrderEntry(id: b, category: 'c1'),
          SpaceOrderEntry(id: c),
        ],
      );
      // Server lists a and b (creation order), not c.
      expect(s.arrange([a, b]), [
        const SpaceOrderEntry(id: b, category: 'c1'),
        const SpaceOrderEntry(id: a),
      ]);
    });
  });

  group('ChannelState', () {
    test('parse rules', () {
      expect(
        ChannelState.fromJson({'v': 1, 'name': ' board ', 'x': 1}),
        const ChannelState(name: 'board'),
      );
      expect(ChannelState.fromJson({'v': 1, 'name': ''}), isNull);
      expect(ChannelState.fromJson({'v': 1, 'name': 'x' * 81}), isNull);
      expect(
        ChannelState.fromJson({'v': 1, 'name': 'x', 'description': 'd' * 501}),
        isNull,
      );
      expect(ChannelState.fromJson({'v': 2, 'name': 'x'}), isNull);
      expect(
        const ChannelState(name: 'ok', description: 'd').validate(),
        isNull,
      );
      expect(const ChannelState(name: '').validate(), 'invalid');
    });
  });

  group('space-key', () {
    test('round trip', () {
      final p = SpaceKeyPayload(
        spaceId: spaceId,
        keys: [entry(spaceId, 2, 1), entry(b, 1, 2)],
      );
      final d = SpaceKeyPayload.decode(p.encode())!;
      expect(d.spaceId, spaceId);
      expect(d.keys.map((k) => k.toJson()), p.keys.map((k) => k.toJson()));
    });

    test('0 and 65 keys refused, 64 accepted within 16 KiB', () {
      String body(int n) => jsonEncode({
        'v': 1,
        'spaceId': spaceId,
        'keys': [for (var i = 0; i < n; i++) entry(scope(i), 1, i).toJson()],
      });
      expect(SpaceKeyPayload.decode(body(0)), isNull);
      expect(SpaceKeyPayload.decode(body(65)), isNull);
      expect(utf8.encode(body(64)).length, lessThan(maxSpaceKeyBodyBytes));
      expect(SpaceKeyPayload.decode(body(64))!.keys, hasLength(64));
      expect(
        () => SpaceKeyPayload(spaceId: spaceId, keys: const []).encode(),
        throwsArgumentError,
      );
    });

    test('malformed entries and commitment mismatch refused', () {
      final good = entry(b, 1, 9).toJson();
      String body(Map<String, dynamic> e, {String space = spaceId}) =>
          jsonEncode({
            'v': 1,
            'spaceId': space,
            'keys': [e],
          });
      expect(SpaceKeyPayload.decode(body(good)), isNotNull);
      final short = base64Encode(List.filled(31, 1));
      for (final bad in [
        {...good, 'key': '***'},
        {...good, 'key': short},
        {...good, 'commitment': short},
        {...good, 'commitment': base64Encode(List.filled(32, 0))},
        {...good, 'epoch': 0},
        {...good, 'epoch': 1.0},
        {...good, 'epoch': 2}, // commitment binds the epoch
        {...good, 'scopeId': c}, // and the scope
        {...good, 'scopeId': b.toUpperCase()},
      ]) {
        expect(SpaceKeyPayload.decode(body(bad)), isNull, reason: '$bad');
      }
      // ... and the space.
      expect(SpaceKeyPayload.decode(body(good, space: c)), isNull);
      // Duplicate scope + epoch.
      expect(
        SpaceKeyPayload.decode(
          jsonEncode({
            'v': 1,
            'spaceId': spaceId,
            'keys': [good, good],
          }),
        ),
        isNull,
      );
      expect(
        SpaceKeyPayload.decode(body(good).replaceFirst('"v":1', '"v":2')),
        isNull,
      );
      expect(SpaceKeyPayload.decode('x' * (maxSpaceKeyBodyBytes + 1)), isNull);
      expect(SpaceKeyPayload.decode(42), isNull);
      expect(SpaceKeyPayload.decode('[1]'), isNull);
    });
  });

  group('space-key-request', () {
    test('round trip, duplicates collapse, limits', () {
      final p = SpaceKeyRequestPayload(
        spaceId: spaceId,
        want: const [
          SpaceKeyWant(scopeId: spaceId, epoch: 2),
          SpaceKeyWant(scopeId: spaceId, epoch: 2),
          SpaceKeyWant(scopeId: b, epoch: 1),
        ],
      );
      final d = SpaceKeyRequestPayload.decode(p.encode())!;
      expect(d.want, const [
        SpaceKeyWant(scopeId: spaceId, epoch: 2),
        SpaceKeyWant(scopeId: b, epoch: 1),
      ]);
      String body(List<Object?> want) =>
          jsonEncode({'v': 1, 'spaceId': spaceId, 'want': want});
      expect(SpaceKeyRequestPayload.decode(body([])), isNull);
      expect(
        SpaceKeyRequestPayload.decode(
          body([
            for (var i = 0; i < 65; i++) {'scopeId': scope(i), 'epoch': 1},
          ]),
        ),
        isNull,
      );
      expect(
        SpaceKeyRequestPayload.decode(
          body([
            {'scopeId': b, 'epoch': -1},
          ]),
        ),
        isNull,
      );
      expect(
        SpaceKeyRequestPayload.decode(
          body([
            {'scopeId': 'x', 'epoch': 1},
          ]),
        ),
        isNull,
      );
    });
  });

  group('invite link', () {
    test('round trip of both forms; secret only in the fragment', () {
      final link = SpaceInviteLink.generate();
      final web = link.toUri();
      expect(web, startsWith('https://app.jaychat.app/join/${link.inviteId}#'));
      expect(Uri.parse(web).path, isNot(contains(link.encodedSecret)));
      expect(link.encodedSecret, hasLength(43));
      expect(link.inviteId[14], '4'); // random v4
      for (final text in [web, link.toAppUri(), '  $web\n']) {
        final parsed = SpaceInviteLink.parse(text)!;
        expect(parsed.inviteId, link.inviteId);
        expect(parsed.secret, link.secret);
      }
      expect(link.toString(), isNot(contains(link.encodedSecret)));
    });

    test('a derived invite: version 8 id, the secret follows from the '
        'identity seed and the id alone', () async {
      final seed = List<int>.generate(32, (i) => i);
      final link = await SpaceInviteLink.derived(seed, Random(7));
      expect(link.inviteId[14], '8');
      expect(isDerivedInviteId(link.inviteId), isTrue);
      expect(isDerivedInviteId(SpaceInviteLink.generate().inviteId), isFalse);
      expect(isDerivedInviteId('not-an-id'), isFalse);
      // Any holder of the seed rebuilds the same link from the id.
      final again = await SpaceInviteLink.ofIdentity(seed, link.inviteId);
      expect(again.toUri(), link.toUri());
      expect(SpaceInviteLink.parse(link.toUri())!.secret, link.secret);
      // Another invite or another identity gives an unrelated secret.
      final other = await SpaceInviteLink.derived(seed, Random(8));
      expect(other.secret, isNot(link.secret));
      final stranger = await SpaceInviteLink.ofIdentity(
        List<int>.filled(32, 9),
        link.inviteId,
      );
      expect(stranger.secret, isNot(link.secret));
      // Pinned: every app version must derive the same link.
      expect(
        base64Encode(
          await deriveInviteSecret(
            identitySeed: seed,
            inviteId: '00000000-0000-8000-8000-000000000001',
          ),
        ),
        '4+NT8b+F+juHyR3GgbUMSld2ilSj18+p/+b3ZntcTHY=',
      );
      await expectLater(
        SpaceInviteLink.ofIdentity(seed, SpaceInviteLink.generate().inviteId),
        throwsArgumentError,
      );
      await expectLater(
        deriveInviteSecret(identitySeed: [1, 2, 3], inviteId: link.inviteId),
        throwsA(isA<SpaceCryptoException>()),
      );
    });

    test('normalizes the id, accepts the legacy host, refuses the rest', () {
      final link = SpaceInviteLink.generate(Random(1));
      final s = link.encodedSecret;
      final id = link.inviteId;
      expect(
        SpaceInviteLink.parse(
          'https://app.jaychat.app/join/${id.toUpperCase()}#$s',
        )!.inviteId,
        id,
      );
      expect(
        SpaceInviteLink.parse('https://jay.zcloud.cz/join/$id#$s'),
        isNotNull,
      );
      for (final bad in [
        'http://app.jaychat.app/join/$id#$s',
        'https://evil.example/join/$id#$s',
        'https://app.jaychat.app:8443/join/$id#$s',
        'https://app.jaychat.app/join/$id',
        'https://app.jaychat.app/join/$id#',
        'https://app.jaychat.app/join/$id#$s=',
        'https://app.jaychat.app/join/$id#${s.substring(1)}',
        'https://app.jaychat.app/join/$id?x=1#$s',
        'https://app.jaychat.app/join/$id/extra#$s',
        'https://app.jaychat.app/invite/$id#$s',
        'https://app.jaychat.app/join/not-a-uuid#$s',
        'calltype://group/$id#$s',
        'calltype://space/$id#${s.replaceRange(10, 11, '+')}',
        'not a link',
        '',
      ]) {
        expect(SpaceInviteLink.parse(bad), isNull, reason: bad);
      }
      // The last character carries 2 unused bits: a non-zero value names
      // the same bytes and is refused, so a link has one spelling.
      final last = s[42];
      const alphabet =
          'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
      final idx = alphabet.indexOf(last);
      final alias = alphabet[idx ^ 1];
      expect(
        SpaceInviteLink.parse(
          'https://app.jaychat.app/join/$id#${s.substring(0, 42)}$alias',
        ),
        isNull,
      );
    });

    test('constructor refuses a bad id or secret length', () {
      expect(
        () => SpaceInviteLink(inviteId: 'x', secret: List.filled(32, 0)),
        throwsArgumentError,
      );
      expect(
        () => SpaceInviteLink(inviteId: spaceId, secret: List.filled(16, 0)),
        throwsArgumentError,
      );
    });
  });
}
