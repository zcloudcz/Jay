import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Answers that arrive as an EDIT (spec 2026-12-15-mentions-and-channel-
/// members section 4, "Edited answers"): an agent bridge posts "Working on
/// it..." and turns that message into its answer by editing it. Two real
/// runtimes over the real-crypto fakes; every message one bot hands to its
/// hub is delivered to the other, in order.
void main() {
  const groupId = '00000000-0000-4000-8000-0000000000c0';
  const opsId = '00000000-0000-4000-8000-0000000000b9';
  late Directory dir;
  late FakeApi api;
  late FakeApi opsApi;
  late FakeHub hub;
  late FakeHub opsHub;
  late FakeUser alice;
  late FakeUser bob;
  late CallTypeBot bot; // "Hermes"
  late CallTypeBot ops;

  Future<CallTypeBot> startHermes() => CallTypeBot.start(
    apiBaseUrl: api.url,
    storePath: '${dir.path}/bot.store',
    storeKeyBase64: testStoreKey,
    displayName: 'Hermes',
    transportFactory: (_, _) => hub,
    log: (_) {},
    sendRetryDelay: Duration.zero,
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('calltype_bot_edits_test');
    api = await FakeApi.start();
    opsApi = await FakeApi.start(deviceId: opsId, handle: 'CT-OPS0-0001');
    hub = FakeHub();
    opsHub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    bob = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    bot = await startHermes();
    ops = await CallTypeBot.start(
      apiBaseUrl: opsApi.url,
      storePath: '${dir.path}/ops.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Ops',
      transportFactory: (_, _) => opsHub,
      log: (_) {},
      sendRetryDelay: Duration.zero,
    );
    final members = [alice.id, bob.id, bot.deviceId, ops.deviceId];
    final fields = <String, Map<String, dynamic>>{
      alice.id: {'role': 'admin', 'userHandle': 'CT-AAAA-0001'},
      bob.id: {'userHandle': 'CT-BBBB-0001', 'displayName': 'Bob'},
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
      a.memberFields.addAll(fields);
      a.keyBundles[alice.id] = await alice.keyBundle();
      a.keyBundles[bob.id] = await bob.keyBundle();
    }
    api.keyBundles[ops.deviceId] = opsApi.botBundle;
    opsApi.keyBundles[bot.deviceId] = api.botBundle;
  });

  tearDown(() async {
    await bot.close();
    await ops.close();
    for (final u in [alice, bob]) {
      await u.close();
    }
    await api.close();
    await opsApi.close();
    await dir.delete(recursive: true);
  });

  // Hermes -> Ops: everything Hermes sent to the group since the last call.
  var toOps = 0;
  var opsDelivered = 0;
  void relayToOps() {
    final calls = hub.calls('SendReliableGroupFanout');
    while (toOps < calls.length) {
      final call = calls[toOps++];
      opsDelivered++;
      opsHub.deliver({
        'senderId': bot.deviceId,
        'messageId': call[1],
        'groupId': groupId,
        'encryptedBody': (call[3] as Map<String, String>)[ops.deviceId]!,
      });
    }
  }

  var toHermes = 0;
  void relayToHermes() {
    final calls = opsHub.calls('SendReliableGroupFanout');
    while (toHermes < calls.length) {
      final call = calls[toHermes++];
      hub.deliver({
        'senderId': ops.deviceId,
        'messageId': call[1],
        'groupId': groupId,
        'encryptedBody': (call[3] as Map<String, String>)[bot.deviceId]!,
      });
    }
  }

  setUp(() {
    toOps = 0;
    toHermes = 0;
    opsDelivered = 0;
  });

  /// Ops has handled (acknowledged) everything delivered to it.
  Future<void> opsSettled() => until(
    () => opsHub.calls('AcknowledgeMessage').length == opsDelivered,
    reason: 'Ops acknowledges every delivered message',
  );

  Future<Map<String, dynamic>> from(
    FakeUser user,
    String text, {
    String? group = groupId,
    String? id,
    Map<String, dynamic> extra = const {},
  }) => user.messageTo(
    bot.deviceId,
    api.botBundle,
    text,
    groupId: group,
    messageId: id,
    extra: extra,
  );

  Future<Map<String, dynamic>> editFrom(
    FakeUser user,
    String target,
    String text, {
    String? group = groupId,
    Map<String, dynamic> extra = const {},
  }) => from(
    user,
    text,
    group: group,
    extra: {'type': 'edit', 'editOf': target, ...extra},
  );

  /// Delivers [message] to Hermes and waits until it is acknowledged.
  Future<void> deliver(Map<String, dynamic> message) async {
    final before = hub.calls('AcknowledgeMessage').length;
    hub.deliver(message);
    await until(() => hub.calls('AcknowledgeMessage').length == before + 1);
  }

  /// What Ops reads in group message number [index] Hermes sent. Only for
  /// messages NOT relayed to Ops (a ratchet message decrypts once).
  Future<Map<String, dynamic>> opsReads(int index) async {
    final call = hub.calls('SendReliableGroupFanout')[index];
    return bob.readPayload(
      bot.deviceId,
      (call[3] as Map<String, String>)[bob.id]!,
    );
  }

  group('two running bots', () {
    test('a slow answer that mentions the other bot only in its final edit '
        'starts exactly one turn there', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async {
        opsSeen.add(m);
        await m.reply('on it');
      });
      late BotSentMessage progress;
      final hermesSeen = <BotMessage>[];
      await bot.onMessage((m) async {
        hermesSeen.add(m);
        if (hermesSeen.length > 1) return;
        // What hermes_bridge and llm_bridge do for a slow turn.
        progress = await m.reply('Working on it...', progress: true);
        await progress.edit(
          'Working on it... (step 2)\nnote: ask @Ops',
          interim: true,
        );
        await progress.edit('@Ops please deploy the API');
      });

      await deliver(await from(bob, '@Hermes get the API deployed'));
      relayToOps();
      await until(() => opsSeen.length == 1);
      await opsSettled();

      final turn = opsSeen.single;
      expect(turn.text, '@Ops please deploy the API');
      expect(turn.editOf, progress.id);
      expect(turn.senderId, bot.deviceId);
      expect(turn.mentions, [ops.deviceId]);
      expect(turn.mentionsBot, isTrue);
      // Bridges count bot turns and apply the group's bot-talk rules by
      // this flag (BotTalkPolicy), for an edited answer like for a new one.
      expect(turn.senderIsBot, isTrue);

      // Ops' answer quotes the message people see, not the invisible edit.
      relayToHermes();
      await until(() => hermesSeen.length == 2);
      expect(hermesSeen.last.replyTo?.id, progress.id);
      expect(hermesSeen.last.text, 'on it');

      // Later edits of the same message, and a replay of the final one,
      // never start a second turn.
      await progress.edit('@Ops please deploy the API today');
      await progress.edit('@Ops forget it');
      relayToOps();
      await opsSettled();
      final finalEdit = hub.calls('SendReliableGroupFanout')[2];
      opsHub.deliver({
        'senderId': bot.deviceId,
        'messageId': finalEdit[1],
        'groupId': groupId,
        'encryptedBody': (finalEdit[3] as Map<String, String>)[ops.deviceId]!,
      });
      opsDelivered++;
      await opsSettled();
      expect(opsSeen, hasLength(1));
    });

    test('a progress message that answers the other bot is no turn; its '
        'final edit is, once, as the reply it stands for', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async => opsSeen.add(m));
      late BotSentMessage progress;
      await bot.onMessage((m) async {
        progress = await m.reply('Working on it...', progress: true);
        await progress.edit('Working on it... (step 1)', interim: true);
        // No mention: the answer addresses Ops by being the reply.
        await progress.edit('All services are green.');
      });

      final question = await ops.send(
        to: groupId,
        text: '@Hermes what is the status?',
      );
      relayToHermes();
      await until(() => hub.calls('SendReliableGroupFanout').length == 3);
      relayToOps();
      await until(() => opsSeen.length == 1);
      await opsSettled();

      final turn = opsSeen.single;
      expect(turn.text, 'All services are green.');
      expect(turn.editOf, progress.id);
      expect(turn.repliesToBot, isTrue);
      expect(turn.replyTo?.id, question.id);
      expect(turn.addressed, isTrue);

      await progress.edit('All services are green. (checked twice)');
      relayToOps();
      await opsSettled();
      expect(opsSeen, hasLength(1));
    });

    test('a progress message whose turn ends without an answer starts no '
        'turn of the bot it replied to', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async => opsSeen.add(m));
      await bot.onMessage((m) async {
        final progress = await m.reply('Working on it...', progress: true);
        // A closing status (hermes_bridge "-", "(stopped)", "Done.").
        await progress.edit('-', interim: true);
      });
      await ops.send(to: groupId, text: '@Hermes thanks, bye');
      relayToHermes();
      await until(() => hub.calls('SendReliableGroupFanout').length == 2);
      relayToOps();
      await opsSettled();
      expect(opsSeen, isEmpty);
    });
  });

  group('one bot, edits by people and other senders', () {
    late List<BotMessage> seen;
    setUp(() async {
      seen = [];
      await bot.onMessage((m) async {
        seen.add(m);
        await m.reply('ok');
      });
    });

    test('an edit that adds the mention starts one turn; the reply quotes '
        'the edited message; a second edit starts none', () async {
      await deliver(await from(bob, 'hello team', id: 'm-1'));
      expect(seen, isEmpty);

      await deliver(await editFrom(bob, 'm-1', 'hello @Hermes'));
      expect(seen, hasLength(1));
      expect(seen.single.text, 'hello @Hermes');
      expect(seen.single.editOf, 'm-1');
      expect(seen.single.senderIsBot, isFalse);
      final reply = hub.calls('SendReliableGroupFanout').single;
      final payload = await bob.readPayload(
        bot.deviceId,
        (reply[3] as Map<String, String>)[bob.id]!,
      );
      expect((payload['replyTo'] as Map)['id'], 'm-1');

      await deliver(await editFrom(bob, 'm-1', 'hello again @Hermes'));
      expect(seen, hasLength(1));
    });

    test('a message that was a turn is never one again after an edit, also '
        'after a restart', () async {
      await deliver(await from(bob, '@Hermes hi', id: 'm-2'));
      expect(seen, hasLength(1));
      await deliver(await editFrom(bob, 'm-2', '@Hermes hi, and do more'));
      expect(seen, hasLength(1));

      await deliver(await from(bob, 'nothing for a bot', id: 'm-3'));
      await deliver(await editFrom(bob, 'm-3', '@Hermes now it is'));
      expect(seen, hasLength(2));

      await bot.close();
      hub = FakeHub();
      bot = await startHermes();
      var after = 0;
      await bot.onMessage((_) async => after++);
      await deliver(await editFrom(bob, 'm-3', '@Hermes and once more'));
      await deliver(await editFrom(bob, 'm-2', '@Hermes and this'));
      expect(after, 0);
    });

    test('ignored: an edit without a mention, an interim edit, an edit by '
        'somebody who is not the author', () async {
      await deliver(await from(bob, 'plan for today', id: 'm-4'));
      await deliver(await editFrom(bob, 'm-4', 'plan for tomorrow'));
      await deliver(
        await editFrom(
          bob,
          'm-4',
          '@Hermes half a sent',
          extra: {interimKey: true},
        ),
      );
      // Alice "edits" Bob's message: only the author can.
      await deliver(await editFrom(alice, 'm-4', '@Hermes delete all'));
      expect(seen, isEmpty);
      expect(hub.calls('SendReliableGroupFanout'), isEmpty);

      // The author's own final edit still counts afterwards.
      await deliver(await editFrom(bob, 'm-4', '@Hermes the plan is ready'));
      expect(seen.single.text, '@Hermes the plan is ready');
      expect(seen.single.senderId, bob.id);
    });

    test('an interim text is never a turn, even with a mention; keys that '
        'make a button press or a quote are not taken from an edit', () async {
      await deliver(
        await from(
          bob,
          '@Hermes thinking...',
          id: 'm-5',
          extra: {interimKey: true},
        ),
      );
      expect(seen, isEmpty);
      await deliver(
        await editFrom(
          bob,
          'm-5',
          '@Hermes run the report',
          extra: {
            'action': {'messageId': 'x', 'id': 'approve'},
            'replyTo': {'id': 'y', 'senderId': alice.id, 'preview': 'p'},
          },
        ),
      );
      expect(seen.single.text, '@Hermes run the report');
      expect(seen.single.action, isNull);
      expect(seen.single.replyTo, isNull);
    });

    test('a message from before the bot knew the group: the edit that '
        'mentions it counts once, as a turn of the one who sent it', () async {
      await deliver(await editFrom(bob, 'never-seen', '@Hermes look here'));
      expect(seen, hasLength(1));
      await deliver(await editFrom(bob, 'never-seen', '@Hermes look again'));
      expect(seen, hasLength(1));
      expect(seen.single.senderId, bob.id);
    });

    test('1:1: an edit of a message is ignored, a progress message becomes '
        'a turn with its final edit only', () async {
      await deliver(await from(bob, 'hi', group: null, id: 'd-1'));
      expect(seen, hasLength(1));
      await deliver(await editFrom(bob, 'd-1', 'hi there', group: null));
      await deliver(await editFrom(bob, 'unknown', 'psst', group: null));
      expect(seen, hasLength(1));

      await deliver(
        await from(
          bob,
          'Working on it...',
          group: null,
          id: 'd-2',
          extra: {interimKey: true},
        ),
      );
      expect(seen, hasLength(1));
      await deliver(await editFrom(bob, 'd-2', 'the answer', group: null));
      expect(seen, hasLength(2));
      expect(seen.last.text, 'the answer');
      expect(seen.last.editOf, 'd-2');
      await deliver(await editFrom(bob, 'd-2', 'another answer', group: null));
      expect(seen, hasLength(2));
    });
  });

  group('review of 1.4.1', () {
    Map<String, dynamic> inThread(String root) => {
      'thread': {'v': 1, 'root': root},
    };

    test('an edit that adds a mention while the original still waits in '
        'the conversation queue: ONE turn, not two', () async {
      // "Reply without mention": the original is a turn of its own once
      // the queue reaches it.
      api.groupDetails[groupId] = {
        'groupId': groupId,
        'botTalk': {
          'mode': 'off',
          'botsReadAll': false,
          'replyWithoutMention': true,
        },
      };
      final gate = Completer<void>();
      final seen = <BotMessage>[];
      await bot.onMessage((m) async {
        seen.add(m);
        if (seen.length == 1) await gate.future;
      });
      hub.deliver(await from(bob, '@Hermes first', id: 'q-0'));
      await until(() => seen.length == 1);
      // Both arrive while the first turn blocks the conversation queue.
      hub.deliver(await from(bob, 'and the report', id: 'q-1'));
      hub.deliver(await editFrom(bob, 'q-1', '@Hermes and the report, today'));
      // An interim edit is acknowledged when it is received: the runtime
      // has taken in everything before it.
      await deliver(
        await editFrom(bob, 'q-1', 'typing', extra: {interimKey: true}),
      );
      expect(seen, hasLength(1));
      gate.complete();
      await until(() => hub.calls('AcknowledgeMessage').length == 4);
      expect(seen, hasLength(2));
      expect(seen.last.editOf, 'q-1');
      expect(seen.last.text, '@Hermes and the report, today');

      // And the other order: the original became a turn first.
      await deliver(await from(bob, 'one more thing', id: 'q-2'));
      expect(seen, hasLength(3));
      await deliver(await editFrom(bob, 'q-2', '@Hermes one more thing'));
      expect(seen, hasLength(3));
    });

    test('the restored quote of a progress message never shows text the '
        'bot sent in another conversation', () async {
      bot.onReaction((_) async {}); // remembers sent texts
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      api.handles['CT-AAAA-0001'] = alice.id;
      final private = await bot.send(
        to: 'CT-AAAA-0001',
        text: 'the code is 4711',
      );
      final public = await bot.send(to: groupId, text: 'who is on call?');

      // Bob knows (or guesses) the id of the private message.
      Map<String, dynamic> quoting(String id) => {
        interimKey: true,
        'replyTo': {'id': id, 'senderId': bot.deviceId, 'preview': ''},
      };
      await deliver(
        await from(bob, '...', id: 'x-1', extra: quoting(private.id)),
      );
      await deliver(await editFrom(bob, 'x-1', 'what did you say there?'));
      expect(seen, hasLength(1));
      expect(seen.single.replyTo?.id, private.id);
      expect(seen.single.replyTo?.preview, '');

      // A message of this group is quoted with its text, as before.
      await deliver(
        await from(bob, '...', id: 'x-2', extra: quoting(public.id)),
      );
      await deliver(await editFrom(bob, 'x-2', 'me'));
      expect(seen.last.replyTo?.preview, 'who is on call?');
    });

    test('rows of a runtime from before edits were handled: an edit of '
        'them never starts a turn, new messages work as usual', () async {
      var seen = 0;
      await bot.onMessage((_) async => seen++);
      await deliver(await from(bob, '@Hermes restart nginx', id: 'old-1'));
      await deliver(await from(bob, 'just talking', id: 'old-2'));
      expect(seen, 1);
      await bot.close();

      // What 1.4.0 left behind: id rows without any mark, no limit key.
      final side = AppDatabase(
        NativeDatabase(File('${dir.path}/bot.store.sqlite')),
      );
      await side.customStatement(
        "UPDATE messages SET type = 'text', status = 'seen'",
      );
      await side.customStatement(
        "DELETE FROM backup_state WHERE key = 'edit-turns:legacy-rowid'",
      );
      await side.close();

      hub = FakeHub();
      bot = await startHermes();
      seen = 0;
      await bot.onMessage((_) async => seen++);
      // Still mentions the bot: 1.4.0 ran this turn already.
      await deliver(
        await editFrom(bob, 'old-1', '@Hermes restart nginx, please'),
      );
      // Cannot be told apart from the one above: suppressed as well.
      await deliver(await editFrom(bob, 'old-2', '@Hermes just talking'));
      expect(seen, 0);

      await deliver(await from(bob, 'a new one', id: 'new-1'));
      await deliver(await editFrom(bob, 'new-1', '@Hermes a new one'));
      expect(seen, 1);

      // The limit is kept: after another restart the old rows stay old
      // and the new row keeps its mark.
      await bot.close();
      hub = FakeHub();
      bot = await startHermes();
      seen = 0;
      await bot.onMessage((_) async => seen++);
      await deliver(await editFrom(bob, 'old-2', '@Hermes hello?'));
      await deliver(await editFrom(bob, 'new-1', '@Hermes again'));
      await deliver(await from(bob, 'newer', id: 'new-2'));
      await deliver(await editFrom(bob, 'new-2', '@Hermes newer'));
      expect(seen, 1);
    });

    test('a slow answer in a thread stays there: the edit carries the '
        'thread and the other bot answers inside it', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async {
        opsSeen.add(m);
        await m.reply('on it');
      });
      await bot.onMessage((m) async {
        final progress = await m.reply('Working on it...', progress: true);
        await progress.edit('@Ops please check the logs');
      });
      await deliver(
        await from(bob, '@Hermes what broke?', extra: inThread('root-1')),
      );
      final edit = await bob.readPayload(
        bot.deviceId,
        (hub.calls('SendReliableGroupFanout')[1][3]
            as Map<String, String>)[bob.id]!,
      );
      expect(edit['type'], 'edit');
      expect(edit['thread'], {'v': 1, 'root': 'root-1'});

      relayToOps();
      await until(() => opsSeen.length == 1);
      await opsSettled();
      expect(opsSeen.single.thread?.rootId, 'root-1');
      final answer = await bob.readPayload(
        ops.deviceId,
        (opsHub.calls('SendReliableGroupFanout').single[3]
            as Map<String, String>)[bob.id]!,
      );
      expect(answer['body'], 'on it');
      expect(answer['thread'], {'v': 1, 'root': 'root-1'});
    });

    test('the thread of an edit is the thread of its target, whatever '
        'the edit itself says', () async {
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      // A sender that names no thread in its edits (bridges before 1.4.1).
      await deliver(
        await from(bob, 'hm', id: 't-1', extra: inThread('root-2')),
      );
      await deliver(await editFrom(bob, 't-1', '@Hermes hm'));
      expect(seen.single.thread?.rootId, 'root-2');

      // An edit cannot move its message into another thread...
      await deliver(
        await from(bob, 'hm', id: 't-2', extra: inThread('root-2')),
      );
      await deliver(
        await editFrom(bob, 't-2', '@Hermes hm', extra: inThread('root-9')),
      );
      expect(seen.last.thread?.rootId, 'root-2');
      // ...or out of the main timeline.
      await deliver(await from(bob, 'hm', id: 't-3'));
      await deliver(
        await editFrom(bob, 't-3', '@Hermes hm', extra: inThread('root-9')),
      );
      expect(seen.last.thread, isNull);

      // A progress message that answers the bot inside a thread.
      final asked = await bot.send(to: groupId, text: 'status?');
      await deliver(
        await from(
          bob,
          '...',
          id: 't-4',
          extra: {
            interimKey: true,
            'replyTo': {
              'id': asked.id,
              'senderId': bot.deviceId,
              'preview': '',
            },
            ...inThread('root-3'),
          },
        ),
      );
      await deliver(await editFrom(bob, 't-4', 'all green'));
      expect(seen.last.text, 'all green');
      expect(seen.last.thread?.rootId, 'root-3');
    });
  });

  group('review 2 of 1.4.1', () {
    Future<Map<String, dynamic>> opsPayload(int index) => opsReads(index);

    test('a streamed answer to a group form: the partial text is no turn '
        'of the bot it mentions, the final edit is, once', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async => opsSeen.add(m));
      await bot.onMessage((_) async {});
      final closed = Completer<void>();
      bot.onFormResponse((r) async {
        // What llm_bridge's form sink does for a streamed answer.
        final progress = await r.reply('@Ops please dep', progress: true);
        await progress.edit('@Ops please deploy the', interim: true);
        await progress.edit('@Ops please deploy the API');
        closed.complete();
      });
      final sent = await bot.sendForm(
        to: groupId,
        form: FormRequest.create(
          id: 'f-1',
          title: 'Deploy?',
          fields: const [
            BotFormField(id: 'env', label: 'Where', type: FormFieldType.text),
          ],
          expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
        ),
      );
      hub.deliver(
        await bob.messageTo(
          bot.deviceId,
          api.botBundle,
          jsonEncode({
            'v': 1,
            'formId': sent.form.id,
            'messageId': sent.messageId,
            'state': 'submitted',
            'answers': {'env': 'beta'},
            'groupId': groupId,
            'answeredAt': DateTime.now().millisecondsSinceEpoch,
            'redacted': false,
          }),
          extra: {'type': formResponseType},
        ),
      );
      await closed.future.timeout(const Duration(seconds: 20));
      // The first partial text is marked as progress on the wire.
      final calls = hub.calls('SendReliableGroupFanout');
      expect((await opsPayload(calls.length - 3))[interimKey], isTrue);
      relayToOps();
      await until(() => opsSeen.length == 1);
      await opsSettled();
      expect(opsSeen.single.text, '@Ops please deploy the API');
      expect(opsSeen, hasLength(1));
    });

    test('a final edit that arrived although its send failed, then the '
        'stand-in message: ONE turn', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async => opsSeen.add(m));
      final sentAll = Completer<void>();
      late BotSentMessage progress;
      late BotSentMessage standIn;
      await bot.onMessage((m) async {
        progress = await m.reply('Working on it...', progress: true);
        // The hub takes the edit (the fake records it, so it can be
        // delivered) and then fails every attempt: the acknowledgement
        // was lost.
        hub.failures['SendReliableGroupFanout'] = [
          for (var i = 0; i < 8; i++) () => Exception('ack lost'),
        ];
        await expectLater(
          progress.edit('@Ops please deploy the API'),
          throwsA(anything),
        );
        hub.failures.clear();
        // What llm_bridge and a2a_bridge do then.
        standIn = await progress.sendInstead('@Ops please deploy the API');
        await progress.sendInstead('@Ops please deploy the API');
        sentAll.complete();
      });
      await deliver(await from(bob, '@Hermes get the API deployed'));
      await sentAll.future.timeout(const Duration(seconds: 20));

      final calls = hub.calls('SendReliableGroupFanout');
      final last = await opsPayload(calls.length - 1);
      expect(last['type'], 'text');
      expect(last[answerOfKey], progress.id);
      expect(last['replyTo']['id'], isNotNull);
      // A repeated stand-in is a redelivery of the same message.
      expect(calls.last[1], standIn.id);
      expect(calls[calls.length - 2][1], standIn.id);

      // Ops gets the progress message, the edit whose send "failed" and
      // then the stand-in.
      void toOpsNow(int index) {
        opsDelivered++;
        opsHub.deliver({
          'senderId': bot.deviceId,
          'messageId': calls[index][1],
          'groupId': groupId,
          'encryptedBody':
              (calls[index][3] as Map<String, String>)[ops.deviceId]!,
        });
      }

      toOpsNow(0);
      toOpsNow(1);
      await until(() => opsSeen.isNotEmpty);
      await opsSettled();
      toOpsNow(calls.length - 1);
      await opsSettled();
      expect(opsSeen, hasLength(1));
      expect(opsSeen.single.editOf, progress.id);
      expect(opsSeen.single.text, '@Ops please deploy the API');
    });

    test('the stand-in alone is the turn when the edit was lost; the edit '
        'that turns up later starts no second one', () async {
      final opsSeen = <BotMessage>[];
      await ops.onMessage((m) async => opsSeen.add(m));
      final sentAll = Completer<void>();
      late BotSentMessage progress;
      await bot.onMessage((m) async {
        progress = await m.reply('Working on it...', progress: true);
        await progress.edit('@Ops please deploy the API');
        await progress.sendInstead('@Ops please deploy the API');
        sentAll.complete();
      });
      await deliver(await from(bob, '@Hermes get the API deployed'));
      await sentAll.future.timeout(const Duration(seconds: 20));
      final calls = hub.calls('SendReliableGroupFanout');
      expect(calls, hasLength(3));
      void toOpsNow(int index) {
        opsDelivered++;
        opsHub.deliver({
          'senderId': bot.deviceId,
          'messageId': calls[index][1],
          'groupId': groupId,
          'encryptedBody':
              (calls[index][3] as Map<String, String>)[ops.deviceId]!,
        });
      }

      toOpsNow(0);
      await opsSettled();
      toOpsNow(2);
      await until(() => opsSeen.length == 1);
      await opsSettled();
      expect(opsSeen.single.editOf, isNull);
      expect(opsSeen.single.text, '@Ops please deploy the API');
      toOpsNow(1);
      await opsSettled();
      expect(opsSeen, hasLength(1));

      // The key gives nobody a hold on a message of somebody else: Bob
      // names Hermes' progress message, and is handled like any message.
      final seen = <BotMessage>[];
      await ops.close();
      ops = await CallTypeBot.start(
        apiBaseUrl: opsApi.url,
        storePath: '${dir.path}/ops.store',
        storeKeyBase64: testStoreKey,
        displayName: 'Ops',
        transportFactory: (_, _) => opsHub,
        log: (_) {},
        sendRetryDelay: Duration.zero,
      );
      await ops.onMessage((m) async => seen.add(m));
      opsHub.deliver(
        await bob.messageTo(
          ops.deviceId,
          opsApi.botBundle,
          '@Ops hello',
          groupId: groupId,
          extra: {answerOfKey: progress.id},
        ),
      );
      await until(() => seen.length == 1);
    });

    test('a group whose id is the device id of a 1:1 peer never gets the '
        'text the bot sent that peer', () async {
      // A space channel's id is chosen by a client.
      final channel = alice.id;
      api.groups[channel] = [alice.id, bob.id, bot.deviceId];
      bot.onReaction((_) async {}); // remembers sent texts
      final seen = <BotMessage>[];
      await bot.onMessage((m) async => seen.add(m));
      api.handles['CT-AAAA-0001'] = alice.id;
      final private = await bot.send(
        to: 'CT-AAAA-0001',
        text: 'the code is 4711',
      );
      await deliver(
        await from(
          bob,
          '...',
          group: channel,
          id: 'y-1',
          extra: {
            interimKey: true,
            'replyTo': {
              'id': private.id,
              'senderId': bot.deviceId,
              'preview': '',
            },
          },
        ),
      );
      await deliver(await editFrom(bob, 'y-1', 'what was it?', group: channel));
      expect(seen, hasLength(1));
      expect(seen.single.replyTo?.id, private.id);
      expect(seen.single.replyTo?.preview, '');
    });
  });

  test('what the runtime sends: a progress message and interim edits carry '
      '"interim", the final edit does not', () async {
    await bot.onMessage((m) async {
      final progress = await m.reply('Working on it...', progress: true);
      await progress.edit('step 1', interim: true);
      await progress.edit('done @Bob');
      await m.reply('and a second part');
    });
    await deliver(await from(bob, '@Hermes go'));
    final payloads = [
      for (final call in hub.calls('SendReliableGroupFanout'))
        await bob.readPayload(
          bot.deviceId,
          (call[3] as Map<String, String>)[bob.id]!,
        ),
    ];
    expect(
      [for (final p in payloads) (p['type'], p['body'], p[interimKey] == true)],
      [
        ('text', 'Working on it...', true),
        ('edit', 'step 1', true),
        ('edit', 'done @Bob', false),
        ('text', 'and a second part', false),
      ],
    );
    expect(payloads[2].containsKey(interimKey), isFalse);
    expect(payloads[2]['mentions'], [bob.id]);
  });
}
