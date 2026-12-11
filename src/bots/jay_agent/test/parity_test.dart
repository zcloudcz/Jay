// AC-G8 (daemon level): every row of the parity floor (arch-agent-api.md
// 3.1) by a direct JSON-RPC request on the daemon's Unix socket, against
// the real bot runtime over the FakeHub / FakeApi, with the explicit
// profile AGENT_ALLOW=* and an operator token. Each test checks the effect
// (decrypted wire payload, server call, space operation), not only "ok".

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Harness h;

  setUp(() async => h = await Harness.start());
  tearDown(() => h.close());

  test('identity.get and identity.setName', () async {
    final id = await h.ok('identity.get') as Map;
    expect(id['deviceId'], h.bot.deviceId.toLowerCase());
    expect(id['isBot'], isTrue);
    expect(id['apiUrl'], h.api.url);
    await h.ok('identity.setName', {'displayName': 'Builder'});
    expect(h.api.profileUpdates[h.bot.deviceId]?['displayName'], 'Builder');
  });

  test('contacts.add, contacts.list, contacts.remove', () async {
    final c = await h.ok('contacts.add', {'handle': aliceHandle}) as Map;
    expect(c['deviceId'], aliceId);
    expect((await h.ok('contacts.list') as List).single['handle'], aliceHandle);
    await h.ok('contacts.remove', {'handle': aliceHandle});
    expect(await h.ok('contacts.list'), isEmpty);
  });

  test('spaces.list, spaces.get, spaces.create, spaces.update', () async {
    final rows = await h.ok('spaces.list') as List;
    expect(rows.map((r) => r['spaceId']), containsAll([spaceS1, spaceS2]));
    final created =
        await h.ok('spaces.create', {
              'name': 'Ops',
              'defaultChannelName': 'notes',
            })
            as Map;
    final id = created['spaceId'] as String;
    expect(created['defaultChannelId'], isNotEmpty);
    await h.ok('spaces.update', {
      'spaceId': id,
      'name': 'Ops 2',
      'categories': [
        {'id': 'c1', 'name': 'Work'},
      ],
    });
    final space = await h.ok('spaces.get', {'spaceId': id}) as Map;
    expect(space['name'], 'Ops 2');
    expect(space['role'], 'owner');
    expect((space['categories'] as List).single['name'], 'Work');
  });

  test('spaces.delete, spaces.leave, spaces.transferOwnership', () async {
    final id = (await h.ok('spaces.create', {'name': 'Tmp'}) as Map)['spaceId'];
    await h.ok('spaces.transferOwnership', {
      'spaceId': id,
      'handle': aliceHandle,
    });
    expect(h.spaces.calls, contains('role $id $aliceId owner'));
    await h.ok('spaces.leave', {'spaceId': spaceS2});
    expect(
      h.spaces.spaces[spaceS2]!.roles.containsKey(h.bot.deviceId),
      isFalse,
    );
    await h.ok('spaces.delete', {'spaceId': id});
    expect(h.spaces.spaces.containsKey(id), isFalse);
  });

  test('spaces.setDefaultChannel; spaces.moveGroup is not offered', () async {
    await h.ok('spaces.setDefaultChannel', {
      'spaceId': spaceS1,
      'groupId': groupG2,
    });
    expect(h.spaces.calls, contains('default $spaceS1 $groupG2'));
    expect(h.spaces.spaces[spaceS1]!.defaultChannel, groupG2);
    // Not advertised until calltype_core has the A13 flow (6.1).
    expect(
      await h.code('spaces.moveGroup', {
        'groupId': groupG3,
        'spaceId': spaceS1,
      }),
      AgentErrorCode.methodNotFound,
    );
  });

  test('spaces.members.add, .remove, .setRole', () async {
    final m =
        await h.ok('spaces.members.add', {
              'spaceId': spaceS1,
              'handle': carolHandle,
            })
            as Map;
    expect(m['deviceId'], carolId);
    await h.ok('spaces.members.setRole', {
      'spaceId': spaceS1,
      'handle': carolHandle,
      'role': 'admin',
    });
    expect(h.spaces.spaces[spaceS1]!.roles[carolId], 'admin');
    await h.ok('spaces.members.remove', {
      'spaceId': spaceS1,
      'handle': carolHandle,
    });
    expect(h.spaces.spaces[spaceS1]!.roles.containsKey(carolId), isFalse);
  });

  test('spaces.invites.create, .list, .revoke and spaces.join', () async {
    final inv =
        await h.ok('spaces.invites.create', {
              'spaceId': spaceS1,
              'expiresInHours': 168,
              'maxUses': 25,
              'allowBots': true,
            })
            as Map;
    expect(inv['link'], startsWith('https://'));
    final list =
        await h.ok('spaces.invites.list', {'spaceId': spaceS1}) as List;
    expect(list.single['allowBots'], isTrue);
    // Buzz regression: a member who joins by a link gets the channels.
    final joined = await h.ok('spaces.join', {'link': inv['link']}) as Map;
    expect(joined['spaceId'], spaceS1);
    expect(
      (joined['channels'] as List).map((c) => c['groupId']),
      contains(groupG1),
    );
    await h.ok('spaces.invites.revoke', {
      'spaceId': spaceS1,
      'inviteId': inv['inviteId'],
    });
    expect(
      (await h.ok('spaces.invites.list', {'spaceId': spaceS1}) as List)
          .single['revoked'],
      isTrue,
    );
  });

  test(
    'AC-G9: a bot cannot join by a link created without allowBots',
    () async {
      final inv =
          await h.ok('spaces.invites.create', {'spaceId': spaceS1}) as Map;
      final r = await h.rpc('spaces.join', {'link': inv['link']});
      final e = r['error'] as Map;
      expect(e['code'], AgentErrorCode.forbidden);
      expect((e['data'] as Map)['error'], 'bots_not_allowed');
    },
  );

  test('channels.list, .create, .update, .setVisibility, .delete', () async {
    final listed = await h.ok('channels.list', {'spaceId': spaceS1}) as List;
    expect(listed.map((c) => c['groupId']), containsAll([groupG1, groupG2]));
    // Buzz regression: bots of a channel are listed for every member.
    expect(listed.first['bots'], isNotEmpty);
    final g =
        (await h.ok('channels.create', {
                  'spaceId': spaceS1,
                  'name': 'notes',
                  'visibility': 'open',
                  'members': [aliceHandle],
                })
                as Map)['groupId']
            as String;
    await h.ok('channels.update', {
      'groupId': g,
      'name': 'notes-2',
      'archived': true,
    });
    expect(h.spaces.spaces[spaceS1]!.channels[g]!.archived, isTrue);
    await h.ok('channels.setVisibility', {
      'groupId': g,
      'visibility': 'private',
    });
    expect(h.spaces.spaces[spaceS1]!.channels[g]!.visibility, 'private');
    await h.ok('channels.delete', {'groupId': g});
    expect(h.spaces.spaces[spaceS1]!.channels.containsKey(g), isFalse);
  });

  test('channels.members.add and .remove', () async {
    await h.ok('channels.members.add', {
      'groupId': groupG2,
      'handle': carolHandle,
    });
    expect(h.api.groups[groupG2], contains(carolId));
    await h.ok('channels.members.remove', {
      'groupId': groupG2,
      'handle': carolHandle,
    });
    expect(h.api.groups[groupG2], isNot(contains(carolId)));
  });

  test(
    'groups.create with a topic, groups.members.list, groups.leave',
    () async {
      final g =
          (await h.ok('groups.create', {
                    'name': 'Builders',
                    'members': [aliceHandle, bobHandle],
                    'topic': 'Ship it',
                  })
                  as Map)['groupId']
              as String;
      expect(h.api.createdGroups[g], 'Builders');
      final topic = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect(topic['type'], groupTopicType);
      final members = await h.ok('groups.members.list', {'groupId': g}) as List;
      expect(members.map((m) => m['deviceId']), containsAll([aliceId, bobId]));
      await h.ok('groups.leave', {'groupId': g});
      expect(h.api.groups[g], isNot(contains(FakeApi.botId)));
    },
  );

  test('topic.set and topic.get', () async {
    final set =
        await h.ok('topic.set', {'groupId': groupG3, 'topic': 'Release notes'})
            as Map;
    expect(set['version'], 1);
    final got = await h.ok('topic.get', {'groupId': groupG3}) as Map;
    expect(got['topic'], 'Release notes');
    final wire = await h.lastPayload('SendReliableGroupFanout', h.alice);
    expect(GroupTopicPayload.decode(wire['body'])?.topic, 'Release notes');
  });

  test('canvas.set and canvas.get', () async {
    final r =
        await h.ok('canvas.set', {'scopeId': groupG1, 'text': '# Goal'}) as Map;
    expect(r, {'result': 'published', 'version': 1});
    final c = await h.ok('canvas.get', {'scopeId': groupG1}) as Map;
    expect(c['text'], '# Goal');
  });

  test(
    'threads.start, .rename, .archive, .reopen, .markRead, .setNotify, .list',
    () async {
      final r =
          await h.ok('threads.start', {
                'groupId': groupG3,
                'rootMessageId': 'root-1',
                'title': 'Deploy',
              })
              as Map;
      expect(r['rootId'], 'root-1');
      var p = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect((p['thread'] as Map)['event'], 'start');
      await h.ok('threads.rename', {
        'groupId': groupG3,
        'rootId': 'root-1',
        'title': 'Deploy 2',
      });
      p = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect(p['thread'], containsPair('event', 'rename'));
      expect(p['thread'], containsPair('seq', 2));
      await h.ok('threads.archive', {'groupId': groupG3, 'rootId': 'root-1'});
      p = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect(p['thread'], containsPair('event', 'archive'));
      await h.ok('threads.reopen', {'groupId': groupG3, 'rootId': 'root-1'});
      p = await h.lastPayload('SendReliableGroupFanout', h.alice);
      expect(p['thread'], containsPair('event', 'unarchive'));
      await h.ok('threads.markRead', {'groupId': groupG3, 'rootId': 'root-1'});
      await h.ok('threads.setNotify', {
        'groupId': groupG3,
        'rootId': 'root-1',
        'notify': 'mentions',
      });
      await h.store(
        'm-t1',
        groupG3,
        aliceId,
        'in thread',
        threadRoot: 'root-1',
      );
      final threads = await h.ok('threads.list', {'groupId': groupG3}) as List;
      var t = threads.firstWhere((t) => t['rootId'] == 'root-1') as Map;
      expect(t['replyCount'], 1);
      // Canonical thread state (title after the rename, reopened) and the
      // agent's own notify choice, not placeholders.
      expect(t['title'], 'Deploy 2');
      expect(t['archived'], isFalse);
      expect(t['createdBy'], h.bot.deviceId.toLowerCase());
      expect(t['notify'], 'mentions');
      // markRead after the reply clears the unread count and keeps notify.
      await h.ok('threads.markRead', {'groupId': groupG3, 'rootId': 'root-1'});
      final again = await h.ok('threads.list', {'groupId': groupG3}) as List;
      t = again.firstWhere((t) => t['rootId'] == 'root-1') as Map;
      expect([t['unreadCount'], t['notify']], [0, 'mentions']);
    },
  );

  test('messages.send, .edit, .delete, .react, .pin, .list', () async {
    final sent =
        await h.ok('messages.send', {'to': aliceHandle, 'text': 'build green'})
            as Map;
    final id = sent['messageId'] as String;
    var p = await h.lastPayload('SendReliableDirectFanout', h.alice);
    expect(p['body'], 'build green');
    await h.ok('messages.edit', {'messageId': id, 'text': 'build red'});
    p = await h.lastPayload('SendReliableDirectFanout', h.alice);
    expect([p['type'], p['editOf'], p['body']], ['edit', id, 'build red']);
    await h.ok('messages.react', {
      'messageId': id,
      'conversation': aliceId,
      'emoji': '👍',
    });
    p = await h.lastPayload('SendReliableDirectFanout', h.alice);
    expect(p['type'], reactionType);
    await h.ok('messages.pin', {
      'messageId': id,
      'conversation': aliceHandle,
      'pinned': true,
    });
    p = await h.lastPayload('SendReliableDirectFanout', h.alice);
    expect(p['type'], pinType);
    final list = await h.ok('messages.list', {'conversation': aliceId}) as Map;
    expect((list['messages'] as List).single['text'], 'build red');
    await h.ok('messages.delete', {'messageId': id});
    p = await h.lastPayload('SendReliableDirectFanout', h.alice);
    expect([p['type'], p['body']], ['delete', id]);
  });

  test('messages.sendFile with bytes', () async {
    final r =
        await h.ok('messages.sendFile', {
              'to': groupG3,
              'contentBase64': base64Encode(utf8.encode('hello file')),
              'filename': 'notes.txt',
            })
            as Map;
    expect(r['messageId'], isNotEmpty);
    final p = await h.lastPayload('SendReliableGroupFanout', h.alice);
    // Encrypted media: the key travels E2E in the payload, the relay holds
    // only ciphertext.
    expect((p['media'] as Map)['name'], 'notes.txt');
  });

  test('messages.fetchFile of a received attachment', () async {
    final media = await uploadMedia(
      h.api,
      Uint8List.fromList(utf8.encode('voice bytes')),
    );
    h.hub.deliver(
      await h.alice.messageTo(
        h.bot.deviceId,
        h.api.botBundle,
        'voice',
        messageId: 'in-media-1',
        extra: {'media': media},
      ),
    );
    await until(() => h.received.isNotEmpty);
    final fetched =
        await h.ok('messages.fetchFile', {'messageId': 'in-media-1'}) as Map;
    expect(fetched['filename'], 'voice.m4a');
    expect(
      utf8.decode(base64Decode(fetched['contentBase64'] as String)),
      'voice bytes',
    );
  });

  test('messages.sendFile with an operator path', () async {
    final f = File('${h.dir.path}/report.txt')..writeAsStringSync('report');
    final service = AgentService(
      backend: h.backend,
      config: AgentConfig(allow: AllowList(['*']), fileRoot: h.dir.path),
    );
    service.tokens.setOperatorToken('op-token-0123456789-0123456789-01');
    final r = await service.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'messages.sendFile',
      'params': {'to': groupG3, 'path': f.path},
      'auth': 'op-token-0123456789-0123456789-01',
    });
    expect(r!['result'], isA<Map>());
    await service.close();
  });

  test('polls.create and polls.vote', () async {
    final r =
        await h.ok('polls.create', {
              'to': groupG3,
              'question': 'Ship?',
              'options': ['yes', 'no'],
            })
            as Map;
    var p = await h.lastPayload('SendReliableGroupFanout', h.alice);
    expect((p['poll'] as Map)['question'], 'Ship?');
    await h.ok('polls.vote', {
      'messageId': r['messageId'],
      'options': [0],
    });
    p = await h.lastPayload('SendReliableGroupFanout', h.alice);
    expect(p['type'], pollVoteType);
  });

  test('forms.send', () async {
    final r =
        await h.ok('forms.send', {
              'to': aliceHandle,
              'form': {
                'v': 1,
                'id': 'f1',
                'title': 'Deploy?',
                'fields': [
                  {'id': 'ok', 'type': 'yesno', 'label': 'Go'},
                ],
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
              },
            })
            as Map;
    expect(r['messageId'], isNotEmpty);
    final p = await h.lastPayload('SendReliableDirectFanout', h.alice);
    expect(p['form'], isNotNull);
  });

  test('search.query over the history', () async {
    await h.store('m-1', groupG1, aliceId, 'release notes are ready');
    await h.store('m-2', groupG1, bobId, 'lunch?');
    final r = await h.ok('search.query', {'query': 'release'}) as Map;
    expect((r['hits'] as List).single['messageId'], 'm-1');
  });

  test('ask.send to another bot', () async {
    h.api.handles['CT-BOT2-0002'] = carolId;
    final r =
        await h.ok('ask.send', {
              'bot': 'CT-BOT2-0002',
              'question': 'what changed?',
            })
            as Map;
    expect(r['messageId'], isNotEmpty);
    final p = await h.lastPayload('SendReliableDirectFanout', h.carol);
    expect(p['body'], contains('what changed?'));
  });

  test('mute.set for a group and a 1:1', () async {
    await h.ok('mute.set', {'conversation': groupG3, 'mode': 'all'});
    expect(h.api.mutes[groupG3]?['mode'], 'all');
    await h.ok('mute.set', {'conversation': aliceHandle, 'mode': 'bots'});
    expect(h.api.mutes[aliceId]?['mode'], 'bots');
  });

  test('bot.setCommands and bot.setRunOptions (operator only)', () async {
    await h.ok('bot.setCommands', {
      'commands': [
        {'command': 'status', 'description': 'Show status'},
      ],
    });
    expect(jsonEncode(h.api.botCommands[h.bot.deviceId]), contains('status'));
    await h.ok('bot.setRunOptions', {'options': null});
  });

  test('events.poll, events.ack and events.subscribe', () async {
    final first = await h.ok('events.poll', {}) as Map;
    expect(first['events'], isEmpty);
    h.backend.recordAction(
      conversation: groupG1,
      messageId: 'm-1',
      actionId: 'go',
      senderId: aliceId,
    );
    final polled =
        await h.ok('events.poll', {'cursor': first['cursor'], 'waitMs': 1000})
            as Map;
    expect((polled['events'] as List).single['type'], 'action');
    await h.ok('events.ack', {'cursor': polled['cursor']});

    // subscribe: a stream of notifications on one socket connection.
    final socket = await Socket.connect(
      InternetAddress(h.socketPath, type: InternetAddressType.unix),
      0,
    );
    final lines = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .map((l) => jsonDecode(l) as Map)
        .asBroadcastStream();
    socket.write(
      '${jsonEncode({
        'jsonrpc': '2.0',
        'id': 7,
        'method': 'events.subscribe',
        'params': {'cursor': polled['cursor']},
        'auth': h.operatorToken,
      })}\n',
    );
    expect((await lines.first)['result'], isA<Map>());
    h.backend.recordAction(
      conversation: groupG1,
      messageId: 'm-2',
      actionId: 'stop',
      senderId: aliceId,
    );
    final note = await lines.first.timeout(const Duration(seconds: 10));
    expect(note['method'], 'event');
    expect((note['params'] as Map)['actionId'], 'stop');
    socket.destroy();
  });

  test('every method of the table is exercised by this file', () {
    final source = File('test/parity_test.dart').readAsStringSync();
    final missing = [
      for (final m in agentMethods)
        if (!source.contains("'${m.name}'")) m.name,
    ];
    expect(missing, isEmpty);
  });
}
