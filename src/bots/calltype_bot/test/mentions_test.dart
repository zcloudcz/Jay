import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Mentions by name in the runtime (spec
/// 2026-12-15-mentions-and-channel-members sections 2 and 4), over the
/// real-crypto fakes: what a bot reads from a structured mention, and what
/// it sends when its agent writes `@Name`.
void main() {
  const groupId = '00000000-0000-4000-8000-0000000000c0';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice;
  late FakeUser bob;
  late FakeUser peer; // another bot
  late CallTypeBot bot;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('calltype_bot_mentions_test');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    bob = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    peer = await FakeUser.create('00000000-0000-4000-8000-0000000000d1');
    for (final u in [alice, bob, peer]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Hermes',
      transportFactory: (_, _) => hub,
      log: (_) {},
      sendRetryDelay: Duration.zero,
    );
    api.groups[groupId] = [alice.id, bob.id, peer.id, bot.deviceId];
    api.memberFields[alice.id] = {
      'role': 'admin',
      'userHandle': 'CT-AAAA-0001',
      'displayName': 'Alice Novak',
    };
    api.memberFields[bob.id] = {'userHandle': 'CT-BBBB-0001'};
    api.memberFields[peer.id] = {
      'isBot': true,
      'userHandle': 'CT-PEER-0001',
      'displayName': 'Ops',
    };
    api.memberFields[bot.deviceId] = {
      'isBot': true,
      'userHandle': bot.handle,
      'displayName': 'Hermes',
    };
  });

  tearDown(() async {
    await bot.close();
    for (final u in [alice, bob, peer]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<Map<String, dynamic>> textFrom(
    FakeUser user,
    String text, {
    Map<String, dynamic> extra = const {},
  }) => user.messageTo(
    bot.deviceId,
    api.botBundle,
    text,
    groupId: groupId,
    extra: extra,
  );

  int acks() => hub.calls('AcknowledgeMessage').length;

  /// The payload of the bot's [index]-th group send, as Alice decrypts it.
  Future<Map<String, dynamic>> sent(int index) async {
    final call = hub.calls('SendReliableGroupFanout')[index];
    return alice.readPayload(
      bot.deviceId,
      (call[3] as Map<String, String>)[alice.id]!,
    );
  }

  group('incoming', () {
    test('a nickname the bot is not known by addresses it through the id, '
        'and the agent reads public names', () async {
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      hub.deliver(
        await textFrom(
          bob,
          'hey @Robot ask @Alicka about it',
          extra: {
            'mentions': [bot.deviceId.toUpperCase(), alice.id],
            mentionTokensKey: [
              {'id': bot.deviceId, 'token': 'Robot'},
              {'id': alice.id, 'token': 'Alicka'},
            ],
          },
        ),
      );
      await until(() => seen.length == 1);
      final m = seen.single;
      expect(m.mentionsBot, isTrue);
      expect(m.text, 'hey @Robot ask @Alicka about it');
      expect(m.mentionTokens, hasLength(2));
      expect(
        m.agentText,
        'hey @"Hermes" (${bot.handle}) ask @"Alice Novak" (CT-AAAA-0001) about it',
      );
    });

    test(
      'the same text without the structured id is not for the bot',
      () async {
        final seen = <BotMessage>[];
        await bot.onMessage((m) async => seen.add(m));
        hub.deliver(await textFrom(bob, 'hey @Robot ask Alice'));
        await until(() => acks() == 1);
        expect(seen, isEmpty);
      },
    );

    test('the sender\'s private name for a person equals the bot\'s name: the '
        'id decides, the text fallback stays off for that span', () async {
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      // Bob calls Alice "Hermes" in his contacts and picked her.
      final aliceAsHermes = {
        'mentions': [alice.id],
        mentionTokensKey: [
          {'id': alice.id, 'token': 'Hermes'},
        ],
      };
      hub.deliver(
        await textFrom(bob, 'ask @Hermes about it', extra: aliceAsHermes),
      );
      await until(() => acks() == 1);
      expect(seen, isEmpty);
      // The bot's handle elsewhere in the same text is still a text mention.
      hub.deliver(
        await textFrom(
          bob,
          '@Hermes said so, ${'@'}${bot.handle} confirm',
          extra: aliceAsHermes,
        ),
      );
      await until(() => seen.length == 1);
      expect(seen.single.mentionsBot, isTrue);
      expect(
        seen.single.agentText,
        '@"Alice Novak" (CT-AAAA-0001) said so, ${'@'}${bot.handle} confirm',
      );
    });

    test('ids without tokens (an older app, a bot): found by public names, '
        'the text fallback still addresses the bot', () async {
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      hub.deliver(
        await textFrom(
          bob,
          '@Ops and @CT-BBBB-0001: status?',
          extra: {
            'mentions': [peer.id, bob.id, bot.deviceId],
          },
        ),
      );
      hub.deliver(await textFrom(alice, '@hermes plain text mention'));
      await until(() => seen.length == 2);
      // The bot is mentioned by id only (no token, its name is not in the
      // text): addressed, nothing to rewrite for it.
      expect(seen[0].mentionsBot, isTrue);
      expect(
        seen[0].agentText,
        '@"Ops" (CT-PEER-0001) and @CT-BBBB-0001: status?',
      );
      expect(seen[1].mentions, isEmpty);
      expect(seen[1].mentionsBot, isTrue);
      expect(seen[1].agentText, '@hermes plain text mention');
    });

    test(
      'a token for an identity the message does not mention is ignored',
      () async {
        final seen = <BotMessage>[];
        await bot.onMessage((m) async => seen.add(m));
        hub.deliver(
          await textFrom(
            bob,
            '@Robot hi',
            extra: {
              'mentions': [alice.id],
              mentionTokensKey: [
                {'id': bot.deviceId, 'token': 'Robot'},
              ],
            },
          ),
        );
        await until(() => acks() == 1);
        expect(seen, isEmpty);
      },
    );
  });

  // Review 2: the SENDER's rule "a shared name names nobody" must also hold
  // on the receiving bot, or its text fallback starts the turn anyway.
  group('a name the bot shares with another member', () {
    test('typed without an id it is not for the bot; the handle and the '
        'structured id still are', () async {
      api.memberFields[bob.id] = {
        'userHandle': 'CT-BBBB-0001',
        'displayName': 'hermes',
      };
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      hub.deliver(await textFrom(peer, '@Hermes deploy it'));
      hub.deliver(await textFrom(alice, '@Hermes deploy it'));
      await until(() => acks() == 2);
      expect(seen, isEmpty);

      hub.deliver(await textFrom(alice, '${'@'}${bot.handle} deploy it'));
      hub.deliver(
        await textFrom(
          alice,
          '@Hermes deploy it',
          extra: {
            'mentions': [bot.deviceId],
          },
        ),
      );
      await until(() => seen.length == 2);
      expect(seen.every((m) => m.mentionsBot), isTrue);
    });

    test('two running bots: the agent\'s ambiguous @Name starts no turn of '
        'the other bot, its handle and its unique name do', () async {
      const opsId = '00000000-0000-4000-8000-0000000000b9';
      final opsDir = await Directory.systemTemp.createTemp('calltype_bot_ops');
      final opsApi = await FakeApi.start(
        deviceId: opsId,
        handle: 'CT-OPS0-0001',
      );
      final opsHub = FakeHub();
      final ops = await CallTypeBot.start(
        apiBaseUrl: opsApi.url,
        storePath: '${opsDir.path}/bot.store',
        storeKeyBase64: testStoreKey,
        displayName: 'Ops',
        transportFactory: (_, _) => opsHub,
        log: (_) {},
        sendRetryDelay: Duration.zero,
      );
      addTearDown(() async {
        await ops.close();
        await opsApi.close();
        await opsDir.delete(recursive: true);
      });
      // One group as both servers list it: Hermes, the Ops bot and Bob, a
      // PERSON whose profile name is also "Ops".
      final members = [bob.id, bot.deviceId, ops.deviceId];
      final fields = <String, Map<String, dynamic>>{
        bob.id: {'userHandle': 'CT-BBBB-0001', 'displayName': 'ops'},
        bot.deviceId: {
          'isBot': true,
          'userHandle': bot.handle,
          'displayName': 'Hermes',
        },
        ops.deviceId: {
          'isBot': true,
          'userHandle': ops.handle,
          'displayName': 'Ops',
        },
      };
      for (final a in [api, opsApi]) {
        a.groups[groupId] = members;
        a.memberFields
          ..clear()
          ..addAll(fields);
      }
      api.keyBundles[ops.deviceId] = opsApi.botBundle;

      final seen = <BotMessage>[];
      await ops.onMessage((m) async => seen.add(m));
      await bot.onMessage((_) async {});
      var sends = 0;
      // Hermes' agent writes [text]; the Ops bot receives its own copy of
      // what Hermes handed to the hub.
      Future<void> say(String text) async {
        await bot.send(to: groupId, text: text);
        final call = hub.calls('SendReliableGroupFanout')[sends++];
        opsHub.deliver({
          'senderId': bot.deviceId,
          'messageId': call[1],
          'groupId': groupId,
          'encryptedBody': (call[3] as Map<String, String>)[ops.deviceId]!,
        });
      }

      int opsAcks() => opsHub.calls('AcknowledgeMessage').length;
      await say('@Ops please deploy');
      await until(() => opsAcks() == 1);
      expect(seen, isEmpty, reason: 'two members are called Ops');

      await say('${'@'}${ops.handle} please deploy');
      await until(() => seen.length == 1);
      expect(seen.single.mentions, [ops.deviceId]);

      // Bob renames himself: the name is unique again and resolves.
      for (final a in [api, opsApi]) {
        a.memberFields[bob.id] = {'userHandle': 'CT-BBBB-0001'};
      }
      bot.invalidateGroups(groupId);
      ops.invalidateGroups(groupId);
      await say('@Ops once more');
      await until(() => seen.length == 2);
      expect(seen.last.mentions, [ops.deviceId]);
    });
  });

  group('outgoing', () {
    // Sending needs the hub connection, which onMessage opens.
    setUp(() => bot.onMessage((_) async {}));

    test(
      '@Name and @handle of one member become structured mentions',
      () async {
        await bot.send(
          to: groupId,
          text: 'Done, @alice novak. @CT-PEER-0001 please deploy, cc @Nobody.',
        );
        final payload = await sent(0);
        expect(payload['body'], contains('@alice novak'));
        expect(payload['mentions'], [alice.id, peer.id]);
        expect(payload[mentionTokensKey], [
          {'id': alice.id, 'token': 'alice novak'},
          {'id': peer.id, 'token': 'CT-PEER-0001'},
        ]);
      },
    );

    test('a name two members share, or the bot itself, names nobody', () async {
      api.memberFields[bob.id] = {
        'userHandle': 'CT-BBBB-0001',
        'displayName': 'OPS',
      };
      await bot.send(to: groupId, text: '@Ops and @Hermes: who is it?');
      final payload = await sent(0);
      expect(payload.containsKey('mentions'), isFalse);
      expect(payload.containsKey(mentionTokensKey), isFalse);
    });

    test('a name the bot shares with another member names nobody (not the '
        'other member)', () async {
      api.memberFields[bob.id] = {
        'userHandle': 'CT-BBBB-0001',
        'displayName': 'hermes',
      };
      await bot.send(to: groupId, text: '@Hermes knows, ask @CT-BBBB-0001.');
      final payload = await sent(0);
      expect(payload['mentions'], [bob.id]);
      expect(payload[mentionTokensKey], [
        {'id': bob.id, 'token': 'CT-BBBB-0001'},
      ]);
    });

    test(
      'a reply resolves too; an edit always replaces the mentions',
      () async {
        final seen = <BotMessage>[];
        await bot.onMessage((m) async => seen.add(m));
        hub.deliver(await textFrom(alice, '@hermes ping'));
        await until(() => seen.length == 1);
        final answer = await seen.single.reply('Working on it...');
        await answer.edit('Ask @Ops, not me.');
        await answer.edit('Never mind.');
        expect((await sent(0)).containsKey('mentions'), isFalse);
        final first = await sent(1);
        expect(first['type'], 'edit');
        expect(first['mentions'], [peer.id]);
        expect(first[mentionTokensKey], [
          {'id': peer.id, 'token': 'Ops'},
        ]);
        final second = await sent(2);
        expect(second['mentions'], isEmpty);
        expect(second[mentionTokensKey], isEmpty);
      },
    );

    test('a 1:1 message carries no mention keys', () async {
      api.handles['CT-AAAA-0001'] = alice.id;
      await bot.send(to: 'CT-AAAA-0001', text: 'hi @Ops');
      final call = hub.calls('SendReliableDirectFanout').single;
      final copies = call[3] as Map<String, String>;
      final payload = await alice.readPayload(bot.deviceId, copies[alice.id]!);
      expect(payload.containsKey('mentions'), isFalse);
    });
  });
}
