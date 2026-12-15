// Live proof of the owner report of 2026-12-15 (spec
// 2026-12-15-mentions-and-channel-members, R1 to R3) through the real
// pipeline: the app's calltype_core composition (SpaceService, pairwise
// sessions, the hub's group fan-out: human_client.dart), the real server
// and hub, and the real calltype_bot runtime.
//
//  - a bot added to a SPACE is in no channel and cannot read the channel;
//    after `SpaceService.addChannelMember` it is a member (R2);
//  - with the channel's "reply without mention" on, the bot answers a
//    human's message that names nobody (R1);
//  - a mention by the sender's private name reaches the bot through the
//    structured id, the agent reads public names, and the `@handle` the bot
//    writes back arrives as a structured mention (R3);
//  - a manager adds a person and the bot to a private channel, and the
//    person reads the channel name with the key sent at the add (R2).
//
// Skipped without JAY_E2E_API. LOCAL API only (docker compose or a local
// `dotnet run`), never beta or production. Three registrations and three
// hub tokens: under the production auth limit of 10 per minute.
@Timeout(Duration(minutes: 4))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:test/test.dart';

import 'human_client.dart';

void main() {
  // Fail before registering any identity when the target is not local.
  final baseUrl = checkedLocalApi(Platform.environment['JAY_E2E_API']);
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'live: a bot answers in a space channel without a mention once it is a '
    'member of the channel; mentions by name; private channel members',
    skip: baseUrl == null ? 'set JAY_E2E_API to a LOCAL API' : null,
    () async {
      final temp = await Directory.systemTemp.createTemp('jay_channel_bot');
      final random = Random.secure();
      final owner = await HumanClient.register(baseUrl!);
      final bob = await HumanClient.register(baseUrl);
      final bot = await CallTypeBot.start(
        apiBaseUrl: baseUrl,
        storePath: '${temp.path}/bot',
        displayName: 'Echo',
        storeKeyBase64: base64Encode([
          for (var i = 0; i < 32; i++) random.nextInt(256),
        ]),
        log: (_) {},
      );
      addTearDown(() async {
        await bot.close();
        await owner.close();
        await bob.close();
        await temp.delete(recursive: true);
      });
      final botId = bot.deviceId.toLowerCase();
      // The profile name other members see (a bridge publishes it the same
      // way at start).
      await bot.setDisplayName('Echo');
      await owner.connect();
      await bob.connect();
      // The app publishes its capabilities at every start; key messages go
      // only to devices that did (arch-spaces-channels.md A20).
      for (final h in [owner, bob]) {
        await h.spaceApi.putCapabilities(h.id, const ['spaces1']);
      }
      // What the bot's agent would read, and an answer that names the
      // sender by handle (an agent writes names, never ids).
      final turns = <BotMessage>[];
      await bot.onMessage((m) async {
        turns.add(m);
        await m.reply('@${m.senderHandle} echo: ${m.agentText}');
      });

      Future<Map<String, dynamic>> answerTo(HumanClient who, String text) =>
          eventually(
            () async => who.payloads
                .where(
                  (p) =>
                      p['type'] == 'text' &&
                      (p['body'] as String? ?? '').endsWith('echo: $text'),
                )
                .firstOrNull,
            what: 'the bot answer to "$text"',
          );

      // 1. Space, a second person by link, the bot added to the SPACE.
      final spaceId = await owner.spaces.create(
        name: 'Team',
        defaultChannelName: 'general',
      );
      final general = (await owner.spaces.channels(spaceId)).single.groupId;
      final link = await owner.spaces.createInvite(spaceId);
      await bob.spaces.joinByLink(link.toUri());
      await owner.spaces.addMember(spaceId, botId);
      expect(
        await owner.api.getGroupMembers(general),
        isNot(contains(botId)),
        reason: 'D11: the space row puts a bot into no channel',
      );
      expect(await bot.groupOrNull(general), isNull);

      // 2. R2: the owner adds the bot to the channel he chats in.
      await owner.spaces.addChannelMember(spaceId, general, botId);
      final members = await owner.api.getGroupMembers(general);
      expect(members.map((m) => m.toLowerCase()), contains(botId));

      // 3. R1: "reply without mention" on the CHANNEL, saved the way the
      // app's Bot conversation screen saves it (BotTalkController calls
      // this same ApiClient method; its own tests cover the screen state).
      //
      // WHY the cache is primed with the OLD setting and never invalidated
      // by hand: the running bot must pick the switch up from the server's
      // GroupChanged hint alone. Its cache lives 5 minutes, so a missing
      // hint or a dead invalidation fails here instead of passing.
      expect(
        (await bot.group(general)).botTalk.replyWithoutMention,
        isFalse,
        reason: 'off by default',
      );
      await owner.api.setGroupBotTalk(
        general,
        const BotTalkSettings(replyWithoutMention: true),
      );
      await eventually(() async {
        final g = await bot.groupOrNull(general);
        return g != null && g.botTalk.replyWithoutMention ? true : null;
      }, what: 'the bot hearing the channel setting');
      await owner.sendToChannel(general, members, 'what time is it');
      final first = await answerTo(owner, 'what time is it');
      expect(first['groupId'], general);
      expect(turns.last.addressedByGroupSetting, isTrue);
      expect(turns.last.mentionsBot, isFalse);
      // R3 outgoing: the bot wrote `@<owner handle>`; the runtime resolved
      // it against the channel's members.
      expect(first['mentions'], [owner.id.toLowerCase()]);
      expect(first[mentionTokensKey], [
        {'id': owner.id.toLowerCase(), 'token': owner.handle},
      ]);
      // Bob got the same answer (a channel fan-out).
      await answerTo(bob, 'what time is it');

      // 4. R3 incoming: the setting off again; a private name with the
      // structured id addresses the bot, the same text without it does not.
      await owner.api.setGroupBotTalk(general, const BotTalkSettings());
      // Again without invalidating: the cache now holds the setting ON.
      await eventually(() async {
        final g = await bot.groupOrNull(general);
        return g != null && !g.botTalk.replyWithoutMention ? true : null;
      }, what: 'the bot hearing the setting switched off');
      final before = turns.length;
      await owner.sendToChannel(general, members, 'hey @Robot ignored');
      await owner.sendToChannel(
        general,
        members,
        'hey @Robot ping',
        extra: {
          'mentions': [botId],
          mentionTokensKey: [
            {'id': botId, 'token': 'Robot'},
          ],
        },
      );
      await answerTo(owner, 'hey @Echo (${bot.handle}) ping');
      expect(
        turns.length,
        before + 1,
        reason: 'the unaddressed one was no turn',
      );
      expect(turns.last.text, 'hey @Robot ping');
      expect(turns.last.mentionsBot, isTrue);

      // 5. R2: a private channel; its manager adds a person and the bot.
      final board = await owner.spaces.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
      );
      await owner.spaces.addChannelMember(spaceId, board, bob.id);
      await owner.spaces.addChannelMember(spaceId, board, botId);
      expect(
        (await owner.api.getGroupMembers(board)).map((m) => m.toLowerCase()),
        containsAll([bob.id.toLowerCase(), botId]),
      );
      final name = await eventually(() async {
        await bob.spaces.refresh(spaceId);
        return (await bob.spaces.channels(
          spaceId,
        )).where((c) => c.groupId == board).firstOrNull?.name;
      }, what: 'Bob reading the private channel name');
      expect(name, 'board');
      // The bot answers in the private channel when addressed.
      await owner.sendToChannel(
        board,
        await owner.api.getGroupMembers(board),
        '@Echo private ping',
      );
      await answerTo(bob, '@Echo private ping');
    },
  );
}
