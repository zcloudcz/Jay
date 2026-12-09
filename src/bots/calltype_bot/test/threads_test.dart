import 'dart:async';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Threads in the bot runtime (arch-threads.md sections 5 and 7): the
/// conversation key, per-key queues within the run budgets, the bot thread
/// rule, no state for unknown roots, the least recently used key bound and
/// replies that stay in their thread.
void main() {
  const groupId = '00000000-0000-4000-8000-0000000000c0';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice; // human member
  late FakeUser bob; // human member
  late FakeUser peer; // another bot
  late CallTypeBot bot;
  final logs = <String>[];

  Future<CallTypeBot> startBot({int? perGroup, int? keys}) => CallTypeBot.start(
    apiBaseUrl: api.url,
    storePath: '${dir.path}/bot.store',
    storeKeyBase64: testStoreKey,
    displayName: 'Hermes',
    transportFactory: (_, _) => hub,
    log: logs.add,
    sendRetryDelay: Duration.zero,
    maxParallelRunsPerGroup: perGroup,
    maxThreadKeysPerGroup: keys,
  );

  Future<void> setUpWorld({int? perGroup, int? keys}) async {
    bot = await startBot(perGroup: perGroup, keys: keys);
    api.groups[groupId] = [alice.id, bob.id, peer.id, bot.deviceId];
    api.memberFields[peer.id] = {'isBot': true, 'userHandle': 'CT-PEER-0001'};
  }

  setUp(() async {
    logs.clear();
    dir = await Directory.systemTemp.createTemp('calltype_bot_thread_test');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    bob = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    peer = await FakeUser.create('00000000-0000-4000-8000-0000000000d1');
    for (final u in [alice, bob, peer]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
  });

  tearDown(() async {
    await bot.close();
    for (final u in [alice, bob, peer]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  void readAll() => api.groupDetails[groupId] = {
    'groupId': groupId,
    'botTalk': {
      'mode': 'off',
      'botsReadAll': true,
      'replyWithoutMention': false,
    },
  };

  /// A group message from [user]; [root] puts it into that thread (with the
  /// root quoted, as senders do), [mention] addresses the bot.
  Future<Map<String, dynamic>> msg(
    FakeUser user,
    String text, {
    String? root,
    bool mention = false,
    String? id,
    Map<String, dynamic> thread = const {},
    Map<String, dynamic>? bundle,
  }) => user.messageTo(
    bot.deviceId,
    // A session exists after the first message; the bundle is only read for
    // the first one (each read consumes a one-time pre-key).
    bundle ?? api.botBundle,
    text,
    groupId: groupId,
    messageId: id,
    extra: {
      if (mention) 'mentions': [bot.deviceId],
      if (root != null)
        'replyTo': {'id': root, 'senderId': alice.id, 'preview': 'Root text'},
      if (root != null) 'thread': {'v': 1, 'root': root, ...thread},
    },
  );

  int acks() => hub.calls('AcknowledgeMessage').length;

  Future<Map<String, dynamic>> lastGroupPayload(FakeUser reader) async {
    final call = hub.calls('SendReliableGroupFanout').last;
    return reader.readPayload(
      bot.deviceId,
      (call[3] as Map<String, String>)[reader.id]!,
    );
  }

  test('a thread message has its conversation key and the reply stays in '
      'the thread', () async {
    await setUpWorld();
    final seen = <BotMessage>[];
    await bot.onMessage((m) async {
      seen.add(m);
      await m.reply('answer');
    });
    hub.deliver(await msg(alice, 'main', mention: true));
    hub.deliver(await msg(alice, 'in thread', root: 'r-1', mention: true));
    await until(() => seen.length == 2 && acks() == 2);
    expect(seen[0].thread, isNull);
    expect(seen[0].conversationKey, groupId);
    expect(seen[1].thread!.rootId, 'r-1');
    expect(seen[1].thread!.title, 'Root text');
    expect(seen[1].thread!.startedByBot, isFalse);
    expect(seen[1].conversationKey, '$groupId#r-1');
    expect(seen[1].freshConversationKey, isTrue);
    final reply = await lastGroupPayload(alice);
    expect(reply['thread'], {'v': 1, 'root': 'r-1'});
    expect(reply['replyTo']['id'], seen[1].id);
    expect(await bot.threadKeys(groupId), ['r-1']);
  });

  test('thread events are never handed over or kept as context', () async {
    await setUpWorld();
    readAll();
    final seen = <BotMessage>[];
    final context = <BotMessage>[];
    bot.onContext((m) async => context.add(m));
    await bot.onMessage(
      (m) async => seen.add(m),
      servesGroup: (_) async => true,
    );
    hub.deliver(
      await msg(
        alice,
        'Thread: Release',
        root: 'r-1',
        mention: true,
        thread: {'event': 'start', 'title': 'Release', 'seq': 1},
      ),
    );
    await until(() => acks() == 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(seen, isEmpty);
    expect(context, isEmpty);
    expect(await bot.threadKeys(groupId), isEmpty);
  });

  group('bot thread rule (AC-B9)', () {
    test('in a thread on the bot\'s own message a human needs no mention, '
        'another bot does', () async {
      await setUpWorld();
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      final root = await bot.send(to: groupId, text: 'Deploy done.');
      hub.deliver(await msg(bob, 'thanks, and Android?', root: root.id));
      await until(() => seen.length == 1);
      expect(seen.single.addressedByThread, isTrue);
      expect(seen.single.addressed, isTrue);
      hub.deliver(await msg(peer, 'I can do Android', root: root.id));
      await until(() => acks() == 2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(seen, hasLength(1));
    });

    test('a thread on a message that addressed the bot is a bot thread, '
        'also after a restart', () async {
      await setUpWorld();
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      hub.deliver(await msg(alice, '@Hermes plan the release', mention: true));
      await until(() => seen.length == 1 && acks() == 1);
      final rootId = seen.single.id;
      // Another, unaddressed main-timeline message is no bot thread root.
      hub.deliver(await msg(alice, 'lunch?', id: 'not-for-bot'));
      hub.deliver(await msg(bob, 'follow-up', root: rootId));
      hub.deliver(await msg(bob, 'lunch reply', root: 'not-for-bot'));
      await until(() => seen.length == 2 && acks() == 4);
      expect(seen.last.text, 'follow-up');

      await bot.close();
      hub = FakeHub();
      bot = await startBot();
      await bot.onMessage((m) async => seen.add(m));
      hub.deliver(await msg(bob, 'after restart', root: rootId));
      await until(() => seen.length == 3);
      expect(seen.last.addressedByThread, isTrue);
    });
  });

  test('unknown roots that do not address the bot create no queue, key or '
      'context (AC-B13)', () async {
    await setUpWorld();
    readAll();
    final seen = <BotMessage>[];
    final context = <BotMessage>[];
    bot.onContext((m) async => context.add(m));
    await bot.onMessage(
      (m) async => seen.add(m),
      servesGroup: (_) async => true,
    );
    final queueKeys = <String>{};
    final bundle = api.botBundle;
    for (var i = 0; i < 1000; i++) {
      hub.deliver(
        await msg(alice, 'chatter $i', root: 'unknown-$i', bundle: bundle),
      );
      queueKeys.addAll(bot.activeConversationKeys);
    }
    await until(() => acks() == 1000, reason: 'every message acknowledged');
    queueKeys.addAll(bot.activeConversationKeys);
    expect(seen, isEmpty);
    expect(context, isEmpty);
    expect(queueKeys.where((k) => k.contains('#')), isEmpty);
    expect(await bot.threadKeys(groupId), isEmpty);
    // Main-timeline chatter is still context, as before.
    hub.deliver(await msg(alice, 'main chatter', bundle: bundle));
    await until(() => context.length == 1);
  });

  test('threads run in parallel up to the group budget; a third waits '
      '(AC-B13), one thread stays serial', () async {
    await setUpWorld(perGroup: 2);
    final gates = <String, Completer<void>>{};
    final running = <String>[];
    var maxRunning = 0;
    await bot.onMessage((m) async {
      running.add(m.text);
      if (running.length > maxRunning) maxRunning = running.length;
      await (gates[m.text] = Completer<void>()).future;
      running.remove(m.text);
    });
    hub.deliver(await msg(alice, 'a1', root: 'A', mention: true));
    hub.deliver(await msg(alice, 'a2', root: 'A', mention: true));
    hub.deliver(await msg(alice, 'b1', root: 'B', mention: true));
    hub.deliver(await msg(alice, 'c1', root: 'C', mention: true));
    await until(() => running.length == 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(running.toSet(), {'a1', 'b1'});
    expect(bot.runLoad.waiting, 1); // c1 waits for a slot; a2 for a1
    gates['b1']!.complete();
    await until(() => running.contains('c1'));
    expect(running.toSet(), {'a1', 'c1'});
    gates['a1']!.complete();
    await until(() => running.contains('a2'));
    gates['a2']!.complete();
    gates['c1']!.complete();
    await until(() => running.isEmpty && acks() == 4);
    expect(maxRunning, 2);
  });

  test(
    'the least recently used thread key is dropped and starts fresh',
    () async {
      await setUpWorld(keys: 2);
      final seen = <BotMessage>[];
      final dropped = <String>[];
      bot.onConversationKeyDropped(dropped.add);
      await bot.onMessage((m) async => seen.add(m));
      for (final root in ['A', 'B', 'C']) {
        hub.deliver(await msg(alice, 'q $root', root: root, mention: true));
        await until(() => seen.length == ['A', 'B', 'C'].indexOf(root) + 1);
      }
      expect(dropped, ['$groupId#a']);
      expect(await bot.threadKeys(groupId), ['b', 'c']);
      hub.deliver(await msg(alice, 'again A', root: 'A', mention: true));
      await until(() => seen.length == 4);
      expect(seen.last.freshConversationKey, isTrue);
      expect(dropped.last, '$groupId#b');
      // The bound survives a restart.
      await until(() => acks() == 4);
      await bot.close();
      hub = FakeHub();
      bot = await startBot(keys: 2);
      expect(await bot.threadKeys(groupId), ['c', 'a']);
    },
  );

  test('startThread sends a silent start event; replies via send(threadRoot) '
      'and the thread is a bot thread', () async {
    await setUpWorld();
    final seen = <BotMessage>[];
    await bot.onMessage((m) async => seen.add(m));
    final root = await bot.send(to: groupId, text: 'Release 1.1 notes');
    final start = await bot.startThread(
      groupId: groupId,
      rootMessageId: root.id,
      title: '  Release 1.1  ',
      language: 'cs',
    );
    final event = await lastGroupPayload(alice);
    expect(event['id'], start.id);
    expect(event['body'], 'Vlákno: Release 1.1');
    expect(event['thread'], {
      'v': 1,
      'root': root.id,
      'event': 'start',
      'title': 'Release 1.1',
      'seq': 1,
    });
    expect(hub.silentFlags('SendReliableGroupFanout').last, isTrue);
    await bot.send(to: groupId, text: 'first item', threadRoot: root.id);
    final reply = await lastGroupPayload(alice);
    expect(reply['thread'], {'v': 1, 'root': root.id});
    expect(hub.silentFlags('SendReliableGroupFanout').last, isFalse);
    expect(
      () =>
          bot.startThread(groupId: groupId, rootMessageId: root.id, title: ''),
      throwsArgumentError,
    );

    hub.deliver(await msg(bob, 'no mention needed', root: root.id));
    await until(() => seen.length == 1);
    expect(seen.single.thread!.title, 'Release 1.1');
    expect(seen.single.thread!.startedByBot, isTrue);
    expect(seen.single.addressedByThread, isTrue);
  });
}
