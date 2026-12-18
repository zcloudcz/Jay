import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/crypto/space_crypto.dart' show newSpaceKey;
import 'package:calltype_core/messaging/space_key.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Spaces in the bot runtime (arch-spaces-channels.md 5.4,
/// arch-canvas-search-ask.md 1.3): capabilities, space keys from members
/// outside the allowlist, key requests answered only for members and only
/// with a verified key, the canvas as a typed context item per version, and
/// `ask` parsing.
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice; // space owner, not an owner of the bot
  late FakeUser bob; // the bot's owner, space member
  late FakeUser carol; // allowed 1:1, not a space member
  late FakeUser dave; // stranger
  late TestSpace space;
  late CallTypeBot bot;
  late List<BotMessage> seen;
  final logs = <String>[];

  setUp(() async {
    logs.clear();
    seen = [];
    dir = await Directory.systemTemp.createTemp('calltype_bot_spaces_test');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    bob = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    carol = await FakeUser.create('00000000-0000-4000-8000-00000000000c');
    dave = await FakeUser.create('00000000-0000-4000-8000-00000000000d');
    for (final u in [alice, bob, carol, dave]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Hermes',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      canvasContextChars: 40,
    );
    space = await TestSpace.create(api, alice);
    space.addMember(bob.id);
    space.addMember(bot.deviceId, bot: true);
    await bot.onMessage(
      (m) async => seen.add(m),
      allowSender: (id) => id == bob.id || id == carol.id,
    );
    await bot.spacesIdle;
  });

  tearDown(() async {
    await bot.close();
    for (final u in [alice, bob, carol, dave]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  int acks() => hub.calls('AcknowledgeMessage').length;

  Future<void> deliver(Map<String, dynamic> message) async {
    final before = acks();
    hub.deliver(message);
    await until(() => acks() == before + 1);
    await bot.spacesIdle;
  }

  Future<Map<String, dynamic>> control(
    FakeUser from,
    String type,
    String body,
  ) => from.messageTo(
    bot.deviceId,
    api.botBundle,
    body,
    to: bot.deviceId,
    extra: {'type': type},
  );

  test(
    'publishes spaces1, threads1, canvas1, delegation1 and idmove1 at connect',
    () async {
      expect(api.capabilities[bot.deviceId], [
        'canvas1',
        'delegation1',
        'idmove1',
        'spaces1',
        'threads1',
      ]);
    },
  );

  group('space keys', () {
    Future<void> keyFromAlice() async =>
        deliver(await control(alice, spaceKeyType, space.keyBody()));

    test(
      'a space member outside the allowlist hands over a verified key; '
      'turns in the channel carry both canvases per version (AC-F5)',
      () async {
        await space.publishCanvas(space.spaceId, '# Goal\nShip 1.1');
        await space.publishCanvas(
          space.channelId,
          'Rules line one\nRules line two\nRules line three is long',
        );
        await keyFromAlice();
        expect(await bot.canvas(space.spaceId), isNotNull);

        Future<BotMessage> turn(String text) async {
          final before = seen.length;
          hub.deliver(
            await bob.messageTo(
              bot.deviceId,
              api.botBundle,
              text,
              groupId: space.channelId,
              extra: {
                'mentions': [bot.deviceId],
              },
            ),
          );
          await until(() => seen.length == before + 1);
          return seen.last;
        }

        final first = await turn('@Hermes status?');
        expect(first.spaceId, space.spaceId);
        expect(first.spaceCanvas!.text, '# Goal\nShip 1.1');
        expect(first.spaceCanvas!.version, 1);
        expect(first.channelCanvas!.truncated, isTrue);
        expect(
          first.channelCanvas!.text,
          'Rules line one\nRules line two\n$canvasTruncatedMarker',
        );
        expect(
          [for (final c in first.context) (c.kind, c.trust)],
          [
            (ContextKind.spaceCanvas, ContextTrust.members),
            (ContextKind.channelCanvas, ContextTrust.members),
          ],
        );

        // A new version reaches the next turn through SpaceChanged, without
        // a restart.
        await space.publishCanvas(space.spaceId, '# Goal\nShip 1.2');
        hub.push('SpaceChanged', {
          'spaceId': space.spaceId,
          'reason': 'canvas',
          'scopeId': space.spaceId,
        });
        await bot.spacesIdle;
        final second = await turn('@Hermes and now?');
        expect(second.spaceCanvas!.text, '# Goal\nShip 1.2');
        expect(second.spaceCanvas!.version, 2);
        expect(second.context.first.version, 2);

        // Keys and canvas text live in the encrypted store, never in the
        // plaintext SQLite next to it.
        final sqlite = await File('${dir.path}/bot.store.sqlite').readAsBytes();
        final store = await File('${dir.path}/bot.store').readAsBytes();
        for (final bytes in [sqlite, store]) {
          expect(latin1.decode(bytes).contains('Ship 1.2'), isFalse);
          expect(
            latin1.decode(bytes).contains(base64Encode(space.key)),
            isFalse,
          );
        }
      },
    );

    test('a forged key is never used', () async {
      await space.publishCanvas(space.spaceId, '# Goal');
      await deliver(
        await control(
          alice,
          spaceKeyType,
          space.keyBody(forgedKey: newSpaceKey()),
        ),
      );
      expect(await bot.canvas(space.spaceId), isNull);
    });

    test('a stranger\'s key message is dropped before decryption', () async {
      await deliver(await control(dave, spaceKeyType, space.keyBody()));
      expect(logs.where((l) => l.contains('space-key')), isEmpty);
      expect(await bot.canvas(space.spaceId), isNull);
    });

    test('key requests are answered only for members and only with a '
        'verified key', () async {
      // Keys leave only through the identity-bound relay.
      const bound = 'SendReliableIdentityDeviceMessage';
      List<List<Object>> keySends() => hub.calls(bound);

      // No verified key yet: nothing to answer with.
      await deliver(
        await control(bob, spaceKeyRequestType, space.requestBody()),
      );
      expect(keySends(), isEmpty);

      await keyFromAlice();
      // Carol may talk to the bot 1:1 but is no member of the space.
      await deliver(
        await control(carol, spaceKeyRequestType, space.requestBody()),
      );
      expect(keySends(), isEmpty);

      await deliver(
        await control(bob, spaceKeyRequestType, space.requestBody()),
      );
      final call = keySends().single;
      expect(call[0], bob.id, reason: 'the identity the device must be in');
      expect(call[1], bob.id);
      expect(hub.silentFlags(bound).single, isTrue);
      expect(hub.calls('SendReliableMessage'), isEmpty);
      final payload = await bob.readPayload(bot.deviceId, call[3] as String);
      expect(payload['type'], spaceKeyType);
      final answer = SpaceKeyPayload.decode(payload['body'])!;
      expect(answer.keys.single.key, space.key);

      // The server says the device is no longer the member's: no key, and
      // nothing through the plain relay either.
      hub.failures['${bound}Silent'] = [
        () => Exception('HubException: not_identity_device'),
      ];
      await deliver(
        await control(bob, spaceKeyRequestType, space.requestBody()),
      );
      expect(keySends(), hasLength(2));
      expect(hub.calls('SendReliableMessage'), isEmpty);

      // An old server without the method: the primary (it IS the identity)
      // still gets the key through the plain silent relay.
      hub.failures['${bound}Silent'] = [
        () => Exception(
          "Failed to invoke '${bound}Silent' due to an error on the server.",
        ),
      ];
      await deliver(
        await control(bob, spaceKeyRequestType, space.requestBody()),
      );
      expect(hub.calls('SendReliableMessage').single[0], bob.id);
      expect(hub.silentFlags('SendReliableMessage').single, isTrue);
    });
  });

  test('a space member outside the allowlist cannot start a turn', () async {
    await deliver(await alice.messageTo(bot.deviceId, api.botBundle, 'hi'));
    expect(seen, isEmpty);
  });

  test('a standalone group has no canvas', () async {
    const groupId = '00000000-0000-4000-8000-0000000000c0';
    api.groups[groupId] = [bob.id, bot.deviceId];
    hub.deliver(
      await bob.messageTo(
        bot.deviceId,
        api.botBundle,
        '@Hermes hi',
        groupId: groupId,
      ),
    );
    await until(() => seen.length == 1);
    expect(seen.single.spaceId, isNull);
    expect(seen.single.spaceCanvas, isNull);
    expect(seen.single.context, isEmpty);
  });

  test('an ask message carries BotAsk and the excerpt as a userSupplied '
      'item', () async {
    const body =
        'What about pricing?\n---\n[History excerpt: 1 message]\n'
        '[#sales 2026-11-28 14:02] Jana: 9 EUR.';
    hub.deliver(
      await bob.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        extra: {
          'ask': {
            'v': 1,
            'question': 'What about pricing?',
            'query': 'in:#sales',
            'count': 1,
            'truncated': false,
            'sources': [
              {
                'conversationId': 'b7e20000-0000-4000-8000-000000000001',
                'title': 'sales',
                'count': 1,
              },
            ],
          },
        },
      ),
    );
    await until(() => seen.length == 1);
    final m = seen.single;
    expect(m.text, body);
    expect(m.ask!.question, 'What about pricing?');
    final item = m.context.single;
    expect(item.kind, ContextKind.askExcerpt);
    expect(item.trust, ContextTrust.userSupplied);
    expect(item.text, contains('Jana: 9 EUR.'));
  });
}
