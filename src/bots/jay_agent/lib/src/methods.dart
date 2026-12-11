// ---------------------------------------------------------------------------
// methods.dart - THE method table of the agent API
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 3.1 (parity floor) and 3.2 (schemas).
//
// One row per method holds everything every layer needs: class (read,
// write in a conversation, management), params and result schema, which
// params name a target (conversation, message, space, group, canvas scope)
// for the run-scope check, the CLI words (S26 parses them) and whether the
// method is an MCP tool. The daemon, the CLI and the MCP server all read
// this table, so a method cannot exist in one and be missing in another;
// `test/methods_test.dart` pins it against the spec.
// ---------------------------------------------------------------------------

import 'schema.dart';

/// r / w / m of section 3.1.
enum MethodClass {
  /// Reads data.
  read,

  /// Writes in a conversation.
  write,

  /// Management (spaces, channels, members, invites, canvas, topic).
  manage;

  bool get mutating => this != read;
}

/// What a param names, for the run-scope check (section 2.3).
enum TargetKind {
  /// A group id, a peer identity id or a handle (`to`, `conversation`).
  conversation,

  /// A message id; its conversation is looked up.
  message,

  /// A space id.
  space,

  /// A group (channel) id.
  group,

  /// A space id or a channel id (canvas).
  scope,
}

class MethodTarget {
  const MethodTarget(this.kind, this.param);

  final TargetKind kind;
  final String param;
}

/// The CLI form of a method (section 5): `jay <words> [positional] --flag`.
/// [flags] maps a CLI flag to a param where the names differ
/// (`--space` -> `spaceId`); other params use their kebab-case name.
class CliSpec {
  const CliSpec(this.words, {this.positional, this.flags = const {}});

  final List<String> words;
  final String? positional;
  final Map<String, String> flags;
}

class AgentMethod {
  const AgentMethod(
    this.name,
    this.cls, {
    required this.params,
    required this.result,
    required this.cli,
    this.mcp = true,
    this.targets = const [],
    this.baseRun = false,
    this.operatorOnly = false,
    this.needsAgent = false,
    this.stream = false,
  });

  final String name;
  final MethodClass cls;
  final ObjectSchema params;
  final Schema result;
  final CliSpec cli;

  /// Exposed as an MCP tool (S26).
  final bool mcp;

  /// Params naming what the call touches.
  final List<MethodTarget> targets;

  /// Allowed to a run token WITHOUT scope `agent`, in the run's own
  /// conversation only (left column of section 2.3).
  final bool baseRun;

  /// Only an operator token may call it (bot menus: operator and bridge).
  final bool operatorOnly;

  /// A run token needs scope `agent` even though the class is `write`
  /// (`ask.send`: it reads the history for excerpts).
  final bool needsAgent;

  /// Streams notifications on the socket instead of one result.
  final bool stream;

  /// `jay_<noun>_<verb>` (section 6).
  String get toolName => 'jay_${name.replaceAll('.', '_')}';

  /// The JSON Schema of the params, with the shared `$defs`.
  Map<String, Object?> inputSchema() => params.toJson();

  /// The JSON Schema of the result (shapes of section 3.2 as `$defs`).
  Map<String, Object?> outputSchema() => {
    ...result.toJson(),
    r'$defs': schemaDefs(),
  };
}

const _empty = ObjectSchema({});
const _ok = ObjectSchema({});
const _visibility = StringSchema(values: ['open', 'private']);
const _limitedText = StringSchema(minLength: 1, maxLength: 4096);

AgentMethod _m(
  String name,
  MethodClass cls, {
  ObjectSchema params = _empty,
  Schema result = _ok,
  CliSpec? cli,
  bool mcp = true,
  List<MethodTarget> targets = const [],
  bool baseRun = false,
  bool operatorOnly = false,
  bool needsAgent = false,
  bool stream = false,
}) => AgentMethod(
  name,
  cls,
  params: params,
  result: result,
  cli: cli ?? CliSpec(name.split('.')),
  mcp: mcp,
  targets: targets,
  baseRun: baseRun,
  operatorOnly: operatorOnly,
  needsAgent: needsAgent,
  stream: stream,
);

const _space = MethodTarget(TargetKind.space, 'spaceId');
const _group = MethodTarget(TargetKind.group, 'groupId');
const _to = MethodTarget(TargetKind.conversation, 'to');
const _conversation = MethodTarget(TargetKind.conversation, 'conversation');
const _message = MethodTarget(TargetKind.message, 'messageId');

const _r = MethodClass.read;
const _w = MethodClass.write;
const _mg = MethodClass.manage;

const _spaceFlags = {'space': 'spaceId'};
const _groupFlags = {'channel': 'groupId', 'group': 'groupId'};

/// The parity floor of section 3.1, in spec order.
final List<AgentMethod> agentMethods = [
  _m(
    'identity.get',
    _r,
    result: ref('Identity'),
    baseRun: true,
    cli: const CliSpec(['identity']),
  ),
  _m(
    'identity.setName',
    _mg,
    params: obj(
      {'displayName': const StringSchema(minLength: 1, maxLength: 64)},
      req: {'displayName'},
    ),
    cli: const CliSpec(['identity', 'set-name'], positional: 'displayName'),
  ),
  _m('contacts.list', _r, result: arr(ref('Contact'))),
  _m(
    'contacts.add',
    _mg,
    params: obj({'handle': handle}, req: {'handle'}),
    result: ref('Contact'),
    cli: const CliSpec(['contacts', 'add'], positional: 'handle'),
  ),
  _m(
    'contacts.remove',
    _mg,
    params: obj({'handle': handle}, req: {'handle'}),
    cli: const CliSpec(['contacts', 'remove'], positional: 'handle'),
  ),
  _m('spaces.list', _r, result: arr(ref('SpaceRow'))),
  _m(
    'spaces.get',
    _r,
    params: obj({'spaceId': uuid}, req: {'spaceId'}),
    result: ref('Space'),
    targets: const [_space],
    cli: const CliSpec(['spaces', 'get'], positional: 'spaceId'),
  ),
  _m(
    'spaces.create',
    _mg,
    params: obj(
      {
        'name': const StringSchema(minLength: 1, maxLength: 100),
        'description': const StringSchema(maxLength: 1000),
        'emoji': const StringSchema(maxLength: 16),
        'defaultChannelName': const StringSchema(minLength: 1, maxLength: 100),
      },
      req: {'name'},
    ),
    result: obj(
      {'spaceId': uuid, 'defaultChannelId': uuid},
      req: {'spaceId', 'defaultChannelId'},
    ),
  ),
  _m(
    'spaces.update',
    _mg,
    params: obj(
      {
        'spaceId': uuid,
        'name': const StringSchema(minLength: 1, maxLength: 100),
        'description': const StringSchema(maxLength: 1000),
        'emoji': const StringSchema(maxLength: 16),
        'categories': arr(
          obj({'id': nonEmpty, 'name': nonEmpty}, req: {'id', 'name'}),
          max: 50,
        ),
        'order': arr(uuid, max: 500),
        'settings': obj({}, open: true),
      },
      req: {'spaceId'},
    ),
    targets: const [_space],
    cli: const CliSpec(['spaces', 'update'], flags: _spaceFlags),
  ),
  _m(
    'spaces.delete',
    _mg,
    params: obj({'spaceId': uuid}, req: {'spaceId'}),
    targets: const [_space],
    cli: const CliSpec(['spaces', 'delete'], positional: 'spaceId'),
  ),
  _m(
    'spaces.leave',
    _mg,
    params: obj({'spaceId': uuid}, req: {'spaceId'}),
    targets: const [_space],
    cli: const CliSpec(['spaces', 'leave'], positional: 'spaceId'),
  ),
  _m(
    'spaces.transferOwnership',
    _mg,
    params: obj(
      {'spaceId': uuid, 'handle': handle},
      req: {'spaceId', 'handle'},
    ),
    targets: const [_space],
    cli: const CliSpec(['spaces', 'transfer'], flags: _spaceFlags),
  ),
  _m(
    'spaces.setDefaultChannel',
    _mg,
    params: obj(
      {'spaceId': uuid, 'groupId': uuid},
      req: {'spaceId', 'groupId'},
    ),
    targets: const [_space, _group],
    cli: const CliSpec(
      ['spaces', 'default-channel'],
      flags: {..._spaceFlags, ..._groupFlags},
    ),
  ),
  _m(
    'spaces.members.add',
    _mg,
    params: obj(
      {'spaceId': uuid, 'handle': handle},
      req: {'spaceId', 'handle'},
    ),
    result: ref('Member'),
    targets: const [_space],
    cli: const CliSpec(['members', 'add'], flags: _spaceFlags),
  ),
  _m(
    'spaces.members.remove',
    _mg,
    params: obj(
      {'spaceId': uuid, 'handle': handle},
      req: {'spaceId', 'handle'},
    ),
    targets: const [_space],
    cli: const CliSpec(['members', 'remove'], flags: _spaceFlags),
  ),
  _m(
    'spaces.members.setRole',
    _mg,
    params: obj(
      {
        'spaceId': uuid,
        'handle': handle,
        'role': const StringSchema(values: ['admin', 'member']),
      },
      req: {'spaceId', 'handle', 'role'},
    ),
    targets: const [_space],
    cli: const CliSpec(['members', 'role'], flags: _spaceFlags),
  ),
  _m(
    'spaces.invites.create',
    _mg,
    params: obj(
      {
        'spaceId': uuid,
        'expiresInHours': const IntSchema(min: 1, max: 8760),
        'maxUses': const IntSchema(min: 1, max: 10000),
        'allowBots': boolean,
      },
      req: {'spaceId'},
    ),
    result: obj({'inviteId': str, 'link': str}, req: {'inviteId', 'link'}),
    targets: const [_space],
    cli: const CliSpec(
      ['invite', 'create'],
      flags: {..._spaceFlags, 'expires': 'expiresInHours'},
    ),
  ),
  _m(
    'spaces.invites.list',
    _mg,
    params: obj({'spaceId': uuid}, req: {'spaceId'}),
    result: arr(ref('Invite')),
    targets: const [_space],
    cli: const CliSpec(['invite', 'list'], flags: _spaceFlags),
  ),
  _m(
    'spaces.invites.revoke',
    _mg,
    params: obj(
      {'spaceId': uuid, 'inviteId': nonEmpty},
      req: {'spaceId', 'inviteId'},
    ),
    targets: const [_space],
    cli: const CliSpec(['invite', 'revoke'], flags: _spaceFlags),
  ),
  _m(
    'spaces.join',
    _mg,
    params: obj(
      {'link': const StringSchema(minLength: 1, maxLength: 2048)},
      req: {'link'},
    ),
    result: obj(
      {'spaceId': uuid, 'channels': arr(ref('ChannelRow'))},
      req: {'spaceId', 'channels'},
    ),
    cli: const CliSpec(['spaces', 'join'], positional: 'link'),
  ),
  // `spaces.moveGroup` (A13) is NOT in the table: calltype_core has no
  // client flow for it yet (a new channel key and a sealed state for the
  // moved group), so advertising it over RPC, CLI and MCP would offer a
  // tool that always fails. It returns with that flow (arch-agent-api.md 6.1).
  _m(
    'channels.list',
    _r,
    params: obj({'spaceId': uuid}, req: {'spaceId'}),
    result: arr(ref('ChannelRow')),
    targets: const [_space],
    cli: const CliSpec(['channels', 'list'], flags: _spaceFlags),
  ),
  _m(
    'channels.create',
    _mg,
    params: obj(
      {
        'spaceId': uuid,
        'name': const StringSchema(minLength: 1, maxLength: 100),
        'visibility': _visibility,
        'members': arr(handle, max: 500),
        'bots': arr(handle, max: 50),
        'category': const StringSchema(maxLength: 64),
      },
      req: {'spaceId', 'name', 'visibility'},
    ),
    result: obj({'groupId': uuid}, req: {'groupId'}),
    targets: const [_space],
    cli: const CliSpec(['channels', 'create'], flags: _spaceFlags),
  ),
  _m(
    'channels.update',
    _mg,
    params: obj(
      {
        'groupId': uuid,
        'name': const StringSchema(minLength: 1, maxLength: 100),
        'description': const StringSchema(maxLength: 1000),
        'archived': boolean,
        'category': opt(const StringSchema(maxLength: 64)),
      },
      req: {'groupId'},
    ),
    targets: const [_group],
    cli: const CliSpec(['channels', 'update'], flags: _groupFlags),
  ),
  _m(
    'channels.setVisibility',
    _mg,
    params: obj(
      {'groupId': uuid, 'visibility': _visibility},
      req: {'groupId', 'visibility'},
    ),
    targets: const [_group],
    cli: const CliSpec(['channels', 'visibility'], flags: _groupFlags),
  ),
  _m(
    'channels.delete',
    _mg,
    params: obj({'groupId': uuid}, req: {'groupId'}),
    targets: const [_group],
    cli: const CliSpec(['channels', 'delete'], positional: 'groupId'),
  ),
  _m(
    'channels.members.add',
    _mg,
    params: obj(
      {'groupId': uuid, 'handle': handle},
      req: {'groupId', 'handle'},
    ),
    targets: const [_group],
    cli: const CliSpec(['channels', 'add'], flags: _groupFlags),
  ),
  _m(
    'channels.members.remove',
    _mg,
    params: obj(
      {'groupId': uuid, 'handle': handle},
      req: {'groupId', 'handle'},
    ),
    targets: const [_group],
    cli: const CliSpec(['channels', 'remove'], flags: _groupFlags),
  ),
  _m(
    'groups.create',
    _mg,
    params: obj(
      {
        'name': const StringSchema(minLength: 1, maxLength: 100),
        'members': arr(handle, max: 256),
        'topic': const StringSchema(maxLength: 2000),
      },
      req: {'name', 'members'},
    ),
    result: obj({'groupId': uuid}, req: {'groupId'}),
  ),
  _m(
    'groups.members.list',
    _r,
    params: obj({'groupId': uuid}, req: {'groupId'}),
    result: arr(ref('Member')),
    targets: const [_group],
    baseRun: true,
    cli: const CliSpec(['groups', 'members'], positional: 'groupId'),
  ),
  _m(
    'groups.leave',
    _mg,
    params: obj({'groupId': uuid}, req: {'groupId'}),
    targets: const [_group],
    cli: const CliSpec(['groups', 'leave'], positional: 'groupId'),
  ),
  _m(
    'topic.get',
    _r,
    params: obj({'groupId': uuid}, req: {'groupId'}),
    result: obj({'topic': opt(str), 'version': opt(integer)}),
    targets: const [_group],
    baseRun: true,
    cli: const CliSpec(['topic', 'get'], positional: 'groupId'),
  ),
  _m(
    'topic.set',
    _mg,
    params: obj(
      {'groupId': uuid, 'topic': const StringSchema(maxLength: 2000)},
      req: {'groupId', 'topic'},
    ),
    result: obj({'topic': opt(str), 'version': opt(integer)}),
    targets: const [_group],
    cli: const CliSpec(['topic', 'set'], positional: 'groupId'),
  ),
  _m(
    'canvas.get',
    _r,
    params: obj({'scopeId': uuid}, req: {'scopeId'}),
    result: ref('Canvas'),
    targets: const [MethodTarget(TargetKind.scope, 'scopeId')],
    baseRun: true,
    cli: const CliSpec(['canvas', 'get'], positional: 'scopeId'),
  ),
  _m(
    'canvas.set',
    _mg,
    params: obj(
      {
        'scopeId': uuid,
        'text': const StringSchema(maxLength: 65536),
        'summary': const StringSchema(maxLength: 200),
      },
      req: {'scopeId', 'text'},
    ),
    result: obj({'result': str, 'version': opt(integer)}, req: {'result'}),
    targets: const [MethodTarget(TargetKind.scope, 'scopeId')],
    cli: const CliSpec(['canvas', 'set'], positional: 'scopeId'),
  ),
  _m(
    'threads.list',
    _r,
    params: obj({'groupId': uuid}, req: {'groupId'}),
    result: arr(ref('Thread')),
    targets: const [_group],
    baseRun: true,
    cli: const CliSpec(['threads', 'list'], positional: 'groupId'),
  ),
  _m(
    'threads.start',
    _w,
    params: obj(
      {
        'groupId': uuid,
        'rootMessageId': nonEmpty,
        'title': const StringSchema(minLength: 1, maxLength: 100),
      },
      req: {'groupId', 'rootMessageId', 'title'},
    ),
    result: obj({'rootId': str}, req: {'rootId'}),
    targets: const [_group],
    baseRun: true,
    cli: const CliSpec(['threads', 'start'], flags: _groupFlags),
  ),
  _m(
    'threads.rename',
    _w,
    params: obj(
      {
        'groupId': uuid,
        'rootId': nonEmpty,
        'title': const StringSchema(minLength: 1, maxLength: 100),
      },
      req: {'groupId', 'rootId', 'title'},
    ),
    targets: const [_group],
    cli: const CliSpec(['threads', 'rename'], flags: _groupFlags),
  ),
  _m(
    'threads.archive',
    _w,
    params: obj(
      {'groupId': uuid, 'rootId': nonEmpty},
      req: {'groupId', 'rootId'},
    ),
    targets: const [_group],
    cli: const CliSpec(['threads', 'archive'], flags: _groupFlags),
  ),
  _m(
    'threads.reopen',
    _w,
    params: obj(
      {'groupId': uuid, 'rootId': nonEmpty},
      req: {'groupId', 'rootId'},
    ),
    targets: const [_group],
    cli: const CliSpec(['threads', 'reopen'], flags: _groupFlags),
  ),
  _m(
    'threads.markRead',
    _w,
    params: obj(
      {'groupId': uuid, 'rootId': nonEmpty},
      req: {'groupId', 'rootId'},
    ),
    targets: const [_group],
    cli: const CliSpec(['threads', 'read'], flags: _groupFlags),
  ),
  _m(
    'threads.setNotify',
    _w,
    params: obj(
      {
        'groupId': uuid,
        'rootId': nonEmpty,
        'notify': const StringSchema(values: ['all', 'mentions', 'off']),
      },
      req: {'groupId', 'rootId', 'notify'},
    ),
    targets: const [_group],
    cli: const CliSpec(['threads', 'notify'], flags: _groupFlags),
  ),
  _m(
    'messages.send',
    _w,
    params: obj(
      {
        'to': conversationRef,
        'text': _limitedText,
        'threadRoot': nonEmpty,
        'replyTo': nonEmpty,
        'mentions': arr(handle, max: 50),
        'actions': arr(
          obj({'id': nonEmpty, 'label': nonEmpty}, req: {'id', 'label'}),
          max: 10,
        ),
        'silent': boolean,
        'run': obj(
          {
            'bot': handle,
            'model': str,
            'effort': str,
            'mode': const StringSchema(values: ['steer', 'queue', 'restart']),
          },
          req: {'bot'},
        ),
      },
      req: {'to', 'text'},
    ),
    result: obj(
      {'messageId': str, 'queued': boolean},
      req: {'messageId', 'queued'},
    ),
    targets: const [_to],
    baseRun: true,
    cli: const CliSpec(
      ['send'],
      positional: 'text',
      flags: {'thread': 'threadRoot'},
    ),
  ),
  _m(
    'messages.sendFile',
    _w,
    params: obj(
      {
        'to': conversationRef,
        'contentBase64': nonEmpty,
        'filename': const StringSchema(minLength: 1, maxLength: 255),
        'path': const StringSchema(
          minLength: 1,
          maxLength: 4096,
          description: 'Operator tokens only; a run token sends the bytes.',
        ),
        'caption': const StringSchema(maxLength: 4096),
        'threadRoot': nonEmpty,
      },
      req: {'to'},
    ),
    result: obj(
      {'messageId': str, 'queued': boolean},
      req: {'messageId', 'queued'},
    ),
    targets: const [_to],
    baseRun: true,
    cli: const CliSpec(['send-file'], flags: {'file': 'path'}),
  ),
  _m(
    'messages.fetchFile',
    _r,
    params: obj({'messageId': nonEmpty}, req: {'messageId'}),
    result: obj(
      {'filename': str, 'contentBase64': str},
      req: {'filename', 'contentBase64'},
    ),
    targets: const [_message],
    baseRun: true,
    cli: const CliSpec(['fetch-file'], flags: {'message': 'messageId'}),
  ),
  _m(
    'messages.edit',
    _w,
    params: obj(
      {'messageId': nonEmpty, 'text': _limitedText},
      req: {'messageId', 'text'},
    ),
    targets: const [_message],
    baseRun: true,
    cli: const CliSpec(
      ['edit'],
      positional: 'text',
      flags: {'message': 'messageId'},
    ),
  ),
  _m(
    'messages.delete',
    _w,
    params: obj({'messageId': nonEmpty}, req: {'messageId'}),
    targets: const [_message],
    baseRun: true,
    cli: const CliSpec(['delete'], flags: {'message': 'messageId'}),
  ),
  _m(
    'messages.react',
    _w,
    params: obj(
      {
        'messageId': nonEmpty,
        'conversation': conversationRef,
        'emoji': const StringSchema(maxLength: 32),
      },
      req: {'messageId', 'conversation', 'emoji'},
    ),
    targets: const [_conversation],
    baseRun: true,
    cli: const CliSpec(
      ['react'],
      positional: 'emoji',
      flags: {'message': 'messageId'},
    ),
  ),
  _m(
    'messages.pin',
    _w,
    params: obj(
      {
        'messageId': nonEmpty,
        'conversation': conversationRef,
        'pinned': boolean,
      },
      req: {'messageId', 'conversation', 'pinned'},
    ),
    targets: const [_conversation],
    cli: const CliSpec(['pin'], flags: {'message': 'messageId'}),
  ),
  _m(
    'messages.list',
    _r,
    params: obj(
      {
        'conversation': conversationRef,
        'threadRoot': nonEmpty,
        'before': nonEmpty,
        'limit': const IntSchema(min: 1, max: 100),
      },
      req: {'conversation'},
    ),
    result: obj(
      {'messages': arr(ref('Message')), 'next': opt(str)},
      req: {'messages'},
    ),
    targets: const [_conversation],
    baseRun: true,
    cli: const CliSpec(['messages'], flags: {'thread': 'threadRoot'}),
  ),
  _m(
    'polls.create',
    _w,
    params: obj(
      {
        'to': conversationRef,
        'question': const StringSchema(minLength: 1, maxLength: 300),
        'options': arr(
          const StringSchema(minLength: 1, maxLength: 100),
          max: 10,
        ),
        'multiple': boolean,
      },
      req: {'to', 'question', 'options'},
    ),
    result: obj({'messageId': str}, req: {'messageId'}),
    targets: const [_to],
    cli: const CliSpec(['poll', 'create']),
  ),
  _m(
    'polls.vote',
    _w,
    params: obj(
      {
        'messageId': nonEmpty,
        'options': arr(const IntSchema(min: 0, max: 9), max: 10),
      },
      req: {'messageId', 'options'},
    ),
    targets: const [_message],
    cli: const CliSpec(['poll', 'vote'], flags: {'message': 'messageId'}),
  ),
  _m(
    'forms.send',
    _w,
    params: obj(
      {'to': conversationRef, 'form': obj({}, open: true)},
      req: {'to', 'form'},
    ),
    result: obj({'messageId': str, 'expiresAt': time}, req: {'messageId'}),
    targets: const [_to],
    cli: const CliSpec(['form', 'send']),
  ),
  _m(
    'ask.send',
    _w,
    params: obj(
      {
        'bot': handle,
        'question': const StringSchema(minLength: 1, maxLength: 1000),
        'query': const StringSchema(maxLength: 1000),
      },
      req: {'bot', 'question'},
    ),
    // The question (with history excerpts) goes to `bot` as a 1:1: the
    // audience rule and the confirmation must see it as the recipient,
    // exactly like the `to` of messages.send.
    targets: const [MethodTarget(TargetKind.conversation, 'bot')],
    result: obj(
      {
        'messageId': str,
        'count': integer,
        'truncated': boolean,
        'sources': arr(str),
      },
      req: {'messageId', 'count', 'truncated', 'sources'},
    ),
    needsAgent: true,
    cli: const CliSpec(['ask'], positional: 'question'),
  ),
  _m(
    'search.query',
    _r,
    params: obj(
      {
        'query': const StringSchema(minLength: 1, maxLength: 1000),
        'limit': const IntSchema(min: 1, max: 200),
      },
      req: {'query'},
    ),
    result: obj(
      {'hits': arr(ref('Hit')), 'truncated': boolean, 'problems': arr(str)},
      req: {'hits', 'truncated', 'problems'},
    ),
    baseRun: true,
    cli: const CliSpec(['search'], positional: 'query'),
  ),
  _m(
    'mute.set',
    _w,
    params: obj(
      {
        'conversation': conversationRef,
        'mode': const StringSchema(values: ['off', 'bots', 'all']),
        'until': time,
      },
      req: {'conversation', 'mode'},
    ),
    targets: const [_conversation],
    cli: const CliSpec(['mute']),
  ),
  _m(
    'bot.setCommands',
    _mg,
    params: obj(
      {
        'commands': arr(
          obj({'command': nonEmpty, 'description': str}, req: {'command'}),
          max: 100,
        ),
      },
      req: {'commands'},
    ),
    mcp: false,
    operatorOnly: true,
    cli: const CliSpec(['bot', 'commands']),
  ),
  _m(
    'bot.setRunOptions',
    _mg,
    params: obj({'options': opt(obj({}, open: true))}, req: {}),
    mcp: false,
    operatorOnly: true,
    cli: const CliSpec(['bot', 'run-options']),
  ),
  _m(
    'events.poll',
    _r,
    params: obj({
      'cursor': nonEmpty,
      'types': arr(str, max: 16),
      'conversation': conversationRef,
      'waitMs': const IntSchema(min: 0, max: 30000),
      'limit': const IntSchema(min: 1, max: 50),
    }),
    result: obj(
      {'events': arr(ref('Event')), 'cursor': str},
      req: {'events', 'cursor'},
    ),
    baseRun: true,
    cli: const CliSpec(['events']),
  ),
  _m(
    'events.subscribe',
    _r,
    params: obj({
      'cursor': nonEmpty,
      'types': arr(str, max: 16),
      'conversation': conversationRef,
    }),
    result: obj({'cursor': str}, req: {'cursor'}),
    mcp: false,
    baseRun: true,
    stream: true,
    cli: const CliSpec(['events', '--follow']),
  ),
  _m(
    'events.ack',
    _r,
    params: obj({'cursor': nonEmpty}, req: {'cursor'}),
    baseRun: true,
    cli: const CliSpec(['events', 'ack'], positional: 'cursor'),
  ),
];

final Map<String, AgentMethod> agentMethodsByName = {
  for (final m in agentMethods) m.name: m,
};

/// Default `AGENT_ALLOW` (section 2.2). Management is never in it.
///
/// DEVIATION from the spec text `identity.*`: that pattern would also allow
/// `identity.setName` (class m), which contradicts "management is DENIED by
/// default" (AC-G5); the default lists `identity.get` instead.
const defaultAgentAllow = [
  'identity.get',
  'contacts.list',
  'spaces.list',
  'spaces.get',
  'channels.list',
  'threads.list',
  'messages.send',
  'messages.react',
  'messages.list',
  'search.query',
  'canvas.get',
  'topic.get',
  'events.*',
];
