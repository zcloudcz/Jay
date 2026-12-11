// The method table (arch-agent-api.md 3.1, 3.2) and AGENT_ALLOW (2.2).

import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

/// The parity floor of section 3.1, row by row (classes from the spec).
const _spec = {
  'identity.get': 'r',
  'identity.setName': 'm',
  'contacts.list': 'r',
  'contacts.add': 'm',
  'contacts.remove': 'm',
  'spaces.list': 'r',
  'spaces.get': 'r',
  'spaces.create': 'm',
  'spaces.update': 'm',
  'spaces.delete': 'm',
  'spaces.leave': 'm',
  'spaces.transferOwnership': 'm',
  'spaces.setDefaultChannel': 'm',
  'spaces.members.add': 'm',
  'spaces.members.remove': 'm',
  'spaces.members.setRole': 'm',
  'spaces.invites.create': 'm',
  'spaces.invites.list': 'm',
  'spaces.invites.revoke': 'm',
  'spaces.join': 'm',
  'channels.list': 'r',
  'channels.create': 'm',
  'channels.update': 'm',
  'channels.setVisibility': 'm',
  'channels.delete': 'm',
  'channels.members.add': 'm',
  'channels.members.remove': 'm',
  'groups.create': 'm',
  'groups.members.list': 'r',
  'groups.leave': 'm',
  'topic.get': 'r',
  'topic.set': 'm',
  'canvas.get': 'r',
  'canvas.set': 'm',
  'threads.list': 'r',
  'threads.start': 'w',
  'threads.rename': 'w',
  'threads.archive': 'w',
  'threads.reopen': 'w',
  'threads.markRead': 'w',
  'threads.setNotify': 'w',
  'messages.send': 'w',
  'messages.sendFile': 'w',
  'messages.fetchFile': 'r',
  'messages.edit': 'w',
  'messages.delete': 'w',
  'messages.react': 'w',
  'messages.pin': 'w',
  'messages.list': 'r',
  'polls.create': 'w',
  'polls.vote': 'w',
  'forms.send': 'w',
  'ask.send': 'w',
  'search.query': 'r',
  'mute.set': 'w',
  'bot.setCommands': 'm',
  'bot.setRunOptions': 'm',
  'events.poll': 'r',
  'events.subscribe': 'r',
  'events.ack': 'r',
};

/// Fields of the shapes of section 3.2.
const _shapes = {
  'Identity': ['deviceId', 'handle', 'displayName', 'isBot', 'apiUrl'],
  'Contact': ['deviceId', 'handle', 'displayName', 'isBot'],
  'Member': ['deviceId', 'handle', 'displayName', 'isBot', 'role', 'joinedAt'],
  'SpaceRow': [
    'spaceId', 'name', 'emoji', 'role', 'channelCount', 'memberCount', //
    'keyState',
  ],
  'Space': [
    'spaceId', 'name', 'description', 'emoji', 'role', 'settings', //
    'categories', 'members', 'channels', 'rekeyPending',
  ],
  'ChannelRow': [
    'groupId', 'spaceId', 'name', 'description', 'visibility', 'archived', //
    'isMember', 'category', 'memberCount', 'bots', 'isDefault',
  ],
  'Invite': [
    'inviteId', 'createdBy', 'createdAt', 'expiresAt', 'maxUses', 'uses', //
    'revoked', 'allowBots', 'stale', 'link',
  ],
  'Canvas': ['scopeId', 'text', 'version', 'editor', 'editedAt', 'truncated'],
  'Thread': [
    'groupId', 'rootId', 'title', 'createdBy', 'archived', 'replyCount', //
    'lastActivityAt', 'unreadCount', 'notify',
  ],
  'Message': [
    'messageId', 'conversation', 'threadRoot', 'sender', 'createdAt', //
    'kind', 'text', 'replyTo', 'mentions', 'file', 'edited', 'deleted',
  ],
  'Hit': [
    'messageId', 'conversation', 'spaceId', 'threadRoot', 'sender', //
    'createdAt', 'snippet',
  ],
  'Event': ['cursor', 'type', 'at', 'conversation', 'threadRoot'],
};

void main() {
  group('method table', () {
    test('holds exactly the parity floor, with the spec classes', () {
      expect(agentMethods.map((m) => m.name).toList(), _spec.keys.toList());
      for (final m in agentMethods) {
        final cls = switch (m.cls) {
          MethodClass.read => 'r',
          MethodClass.write => 'w',
          MethodClass.manage => 'm',
        };
        expect(cls, _spec[m.name], reason: m.name);
      }
    });

    test('names, tool names and CLI words are unique', () {
      final names = agentMethods.map((m) => m.name).toSet();
      expect(names, hasLength(agentMethods.length));
      final tools = agentMethods.map((m) => m.toolName).toSet();
      expect(tools, hasLength(agentMethods.length));
      expect(tools, everyElement(matches(RegExp(r'^jay_[a-z][A-Za-z_]*$'))));
      final cli = agentMethods.map((m) => m.cli.words.join(' ')).toSet();
      expect(cli, hasLength(agentMethods.length));
      for (final m in agentMethods) {
        expect(m.cli.words, isNotEmpty, reason: m.name);
        for (final p in [...m.cli.flags.values, ?m.cli.positional]) {
          expect(m.params.properties.keys, contains(p), reason: m.name);
        }
      }
    });

    test('MCP flags: everything but the stream and the bot menus', () {
      expect(
        [
          for (final m in agentMethods)
            if (!m.mcp) m.name,
        ],
        ['bot.setCommands', 'bot.setRunOptions', 'events.subscribe'],
      );
    });

    test('generated schemas: closed params, \$defs for every shape', () {
      for (final m in agentMethods) {
        final s = m.inputSchema();
        expect(s['type'], 'object', reason: m.name);
        expect(s['additionalProperties'], isFalse, reason: m.name);
        for (final r in (s['required'] as List?) ?? const []) {
          expect((s['properties'] as Map).keys, contains(r), reason: m.name);
        }
        final out = m.outputSchema();
        expect((out[r'$defs'] as Map).keys, containsAll(_shapes.keys));
      }
    });

    test('generated shapes match section 3.2', () {
      for (final e in _shapes.entries) {
        final props = (schemaDefs()[e.key] as Map)['properties'] as Map;
        expect(props.keys.toList(), e.value, reason: e.key);
      }
    });

    test('params validation rejects unknown keys and bad values', () {
      final send = agentMethodsByName['messages.send']!;
      expect(send.params.check({'to': 'CT-AAAA-0001', 'text': 'hi'}), isNull);
      expect(send.params.check({'to': 'CT-AAAA-0001'}), contains('text'));
      expect(
        send.params.check({'to': 'CT-AAAA-0001', 'text': 'x', 'x': 1}),
        contains('not a known parameter'),
      );
      expect(send.params.check({'to': 'not an id', 'text': 'x'}), isNotNull);
      final poll = agentMethodsByName['events.poll']!;
      expect(poll.params.check({'waitMs': 30001}), contains('above'));
      // A problem never echoes the value (it may be message text).
      expect(
        send.params.check({'to': 'CT-AAAA-0001', 'text': 7}),
        isNot(contains('7')),
      );
    });

    test('every management method has a min(bot, initiator) rule', () {
      final m = {
        for (final x in agentMethods)
          if (x.cls == MethodClass.manage) x.name,
      };
      expect(managedMethods, containsAll(m));
      expect(m, containsAll(managedMethods));
    });

    test('the left column of the run scope (section 2.3)', () {
      expect(
        [
          for (final m in agentMethods)
            if (m.baseRun && m.cls == MethodClass.write) m.name,
        ],
        [
          'threads.start',
          'messages.send',
          'messages.sendFile',
          'messages.edit',
          'messages.delete',
          'messages.react',
        ],
      );
      expect(
        agentMethods.where((m) => m.baseRun && m.cls == MethodClass.manage),
        isEmpty,
      );
    });
  });

  group('AGENT_ALLOW', () {
    test('the default allows no management method (AC-G5)', () {
      final allow = AllowList.parse(null);
      for (final m in agentMethods) {
        if (m.cls == MethodClass.manage) {
          expect(allow.allows(m.name), isFalse, reason: m.name);
        }
      }
      expect(allow.allows('messages.send'), isTrue);
      expect(allow.allows('events.subscribe'), isTrue);
      expect(allow.allows('messages.pin'), isFalse);
    });

    test('patterns: *, noun.*, exact names', () {
      final allow = AllowList.parse('spaces.*, messages.send');
      expect(allow.allows('spaces.members.add'), isTrue);
      expect(allow.allows('spaces.create'), isTrue);
      expect(allow.allows('messages.send'), isTrue);
      expect(allow.allows('messages.react'), isFalse);
      expect(AllowList.parse('*').allows('canvas.set'), isTrue);
      expect(() => AllowList.parse('spaces.crate'), throwsFormatException);
      expect(() => AllowList.parse('nope.*'), throwsFormatException);
    });

    test('environment parsing', () {
      final c = AgentConfig.fromEnvironment({
        'AGENT_ALLOW': '*',
        'AGENT_CONFIRM': 'always',
        'AGENT_DM': 'contacts',
        'AGENT_FILE_MAX_BYTES': '1024',
        'AGENT_FILE_ROOT': '/tmp',
      });
      expect(c.confirm, ConfirmMode.always);
      expect(c.dm, DmMode.contacts);
      expect(c.maxFileBytes, 1024);
      expect(c.fileRoot, '/tmp');
      expect(
        () => AgentConfig.fromEnvironment({'AGENT_CONFIRM': 'sometimes'}),
        throwsFormatException,
      );
    });
  });

  group('management rules', () {
    const space = SpaceView(
      spaceId: 's',
      roles: {
        'owner1': 'owner',
        'admin1': 'admin',
        'm1': 'member',
        'bot': 'member',
      },
      bots: {'bot'},
    );
    test('roles and settings', () {
      bool may(
        String method,
        String who, {
        SpaceView s = space,
        bool bot = false,
      }) => mayManage(
        method,
        who,
        target: ManageTarget(space: s),
        isBot: bot,
      );
      expect(may('spaces.delete', 'owner1'), isTrue);
      expect(may('spaces.delete', 'admin1'), isFalse);
      expect(may('spaces.update', 'admin1'), isTrue);
      expect(may('spaces.update', 'm1'), isFalse);
      expect(may('spaces.invites.create', 'm1'), isFalse);
      expect(may('channels.create', 'm1'), isFalse);
      expect(may('spaces.leave', 'm1'), isTrue);
      expect(may('spaces.leave', 'stranger'), isFalse);
      const open = SpaceView(
        spaceId: 's',
        roles: {'m1': 'member', 'bot': 'member'},
        rules: SpaceRules(
          membersCanCreateChannels: true,
          membersCanInvite: true,
          canvasEdit: 'members',
        ),
      );
      expect(may('channels.create', 'm1', s: open), isTrue);
      // membersCanInvite allows an invite link, never a direct addition
      // (server A6 requires owner or admin).
      expect(may('spaces.members.add', 'm1', s: open), isFalse);
      expect(
        mayManage(
          'canvas.set',
          'm1',
          target: const ManageTarget(space: open, scopeIsSpace: true),
        ),
        isTrue,
      );
      // Bots edit a canvas only with botsEditCanvas.
      expect(
        mayManage(
          'canvas.set',
          'bot',
          target: const ManageTarget(space: open, scopeIsSpace: true),
          isBot: true,
        ),
        isFalse,
      );
      expect(
        mayManage(
          'nope.method',
          'owner1',
          target: const ManageTarget(space: space),
        ),
        isFalse,
      );
      // AC-F4: canvasEdit = admins (the default of `space`) includes the
      // manager of a channel for that channel's canvas only.
      const board = GroupView(
        groupId: 'g',
        spaceId: 's',
        visibility: 'open',
        members: {'m1': 'admin', 'm2': 'member', 'bot': 'admin'},
      );
      bool canvas(String who, {bool bot = false, bool spaceScope = false}) =>
          mayManage(
            'canvas.set',
            who,
            target: ManageTarget(
              space: space,
              group: spaceScope ? null : board,
              scopeIsSpace: spaceScope,
            ),
            isBot: bot,
          );
      expect(canvas('m1'), isTrue, reason: 'the channel manager');
      expect(canvas('m1', spaceScope: true), isFalse);
      expect(canvas('admin1', spaceScope: true), isTrue);
      expect(canvas('bot', bot: true), isFalse, reason: 'botsEditCanvas');
    });

    test('groups: admin for topic and members, member for leave', () {
      const g = GroupView(groupId: 'g', members: {'a': 'admin', 'm': 'member'});
      expect(
        mayManage('topic.set', 'a', target: const ManageTarget(group: g)),
        isTrue,
      );
      expect(
        mayManage('topic.set', 'm', target: const ManageTarget(group: g)),
        isFalse,
      );
      expect(
        mayManage(
          'channels.members.add',
          'm',
          target: const ManageTarget(group: g),
        ),
        isFalse,
      );
      expect(
        mayManage('groups.leave', 'm', target: const ManageTarget(group: g)),
        isTrue,
      );
      expect(
        mayManage('groups.leave', 'x', target: const ManageTarget(group: g)),
        isFalse,
      );
    });
  });

  group('errors', () {
    test('server statuses map to agent codes with the server code', () {
      final e = AgentException.fromStatus(409, 'space_full');
      expect(e.code, AgentErrorCode.conflict);
      expect(e.toJson()['data'], {'error': 'space_full'});
      expect(
        AgentException.fromStatus(403, null).code,
        AgentErrorCode.forbidden,
      );
      expect(AgentException.fromStatus(404, 'x').code, AgentErrorCode.notFound);
      expect(
        AgentException.fromStatus(500, 'x').code,
        AgentErrorCode.serverError,
      );
      // A server text that is not a code never reaches the caller.
      expect(
        AgentException.fromStatus(403, 'Bad <thing> said').error,
        'forbidden',
      );
    });
  });
}
