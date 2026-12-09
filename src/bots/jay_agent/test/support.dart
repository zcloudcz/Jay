// Test support for jay_agent: a scripted SpaceOps and a harness that runs
// the REAL daemon (AgentService + Unix socket) over the REAL bot runtime
// (calltype_bot with the FakeHub / FakeApi of its own tests).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/spaces/space_api.dart' show SpaceApiException;
import 'package:jay_agent/jay_agent.dart';

import '../../calltype_bot/test/helpers.dart';
import 'mcp_support.dart';

export '../../calltype_bot/test/helpers.dart';
export 'mcp_support.dart';

const aliceId = '00000000-0000-4000-8000-00000000000a';
const bobId = '00000000-0000-4000-8000-00000000000b';
const carolId = '00000000-0000-4000-8000-00000000000c';
const aliceHandle = 'CT-AAAA-0001';
const bobHandle = 'CT-BBBB-0002';
const carolHandle = 'CT-CCCC-0003';

/// Space S1 with channels: open G1 (alice, bob, bot) and private G2 (bob,
/// bot); standalone group G3 (alice, bot).
const spaceS1 = '6d0c0000-0000-4000-8000-000000000001';
const spaceS2 = '6d0c0000-0000-4000-8000-000000000002';
const groupG1 = '91aa0000-0000-4000-8000-000000000001';
const groupG2 = '91aa0000-0000-4000-8000-000000000002';
const groupG3 = '91aa0000-0000-4000-8000-000000000003';

class FakeSpace {
  FakeSpace(this.spaceId, {required this.name, required this.defaultChannel});

  final String spaceId;
  String name;
  String description = '';
  String? emoji;
  String defaultChannel;
  final roles = <String, String>{};
  final bots = <String>{};
  SpaceRules rules = const SpaceRules();
  final channels =
      <String, ({String name, String visibility, bool archived})>{};
  final categories = <({String id, String name})>[];
  final invites = <Map<String, Object?>>[];
  final canvases = <String, ({String text, int version})>{};
}

/// In-memory [SpaceOps]: every call is logged in [calls].
class FakeSpaceOps implements SpaceOps {
  FakeSpaceOps(this.selfId);

  final String selfId;
  final spaces = <String, FakeSpace>{};
  final calls = <String>[];
  var _next = 100;

  String _id(String prefix) =>
      '$prefix${(_next++).toString().padLeft(12, '0')}';

  FakeSpace _space(String id) =>
      spaces[id] ?? (throw const SpaceApiException(404, 'space_not_found'));

  Map<String, Object?> _row(FakeSpace s, String g) {
    final c = s.channels[g]!;
    return {
      'groupId': g,
      'spaceId': s.spaceId,
      'name': c.name,
      'description': null,
      'visibility': c.visibility,
      'archived': c.archived,
      'isMember': true,
      'category': null,
      'memberCount': 0,
      'bots': [for (final b in s.bots) 'BOT-$b'],
      'isDefault': g == s.defaultChannel,
    };
  }

  @override
  Future<List<Map<String, Object?>>> list() async => [
    for (final s in spaces.values)
      {
        'spaceId': s.spaceId,
        'name': s.name,
        'emoji': s.emoji,
        'role': s.roles[selfId] ?? 'member',
        'channelCount': s.channels.length,
        'memberCount': s.roles.length,
        'keyState': 'ok',
      },
  ];

  @override
  Future<Map<String, Object?>> get(String spaceId) async {
    final s = _space(spaceId);
    return {
      'spaceId': spaceId,
      'name': s.name,
      'description': s.description,
      'emoji': s.emoji,
      'role': s.roles[selfId] ?? 'member',
      'settings': {'canvasEdit': s.rules.canvasEdit},
      'categories': [
        for (final c in s.categories) {'id': c.id, 'name': c.name},
      ],
      'members': [
        for (final e in s.roles.entries)
          {
            'deviceId': e.key,
            'handle': null,
            'displayName': null,
            'isBot': s.bots.contains(e.key),
            'role': e.value,
            'joinedAt': null,
          },
      ],
      'channels': [for (final g in s.channels.keys) _row(s, g)],
      'rekeyPending': false,
    };
  }

  @override
  Future<SpaceView?> view(String spaceId) async {
    final s = spaces[spaceId];
    if (s == null) return null;
    return SpaceView(
      spaceId: spaceId,
      roles: Map.of(s.roles),
      bots: Set.of(s.bots),
      rules: s.rules,
      channels: {for (final e in s.channels.entries) e.key: e.value.visibility},
    );
  }

  @override
  Future<({String spaceId, String defaultChannelId})> create({
    required String name,
    String? description,
    String? emoji,
    String? defaultChannelName,
  }) async {
    calls.add('create $name');
    final id = _id('6d0c0000-0000-4000-8000-');
    final g = _id('91aa0000-0000-4000-8000-');
    final s = FakeSpace(id, name: name, defaultChannel: g)
      ..roles[selfId] = 'owner'
      ..channels[g] = (
        name: defaultChannelName ?? 'general',
        visibility: 'open',
        archived: false,
      );
    spaces[id] = s;
    return (spaceId: id, defaultChannelId: g);
  }

  @override
  Future<void> update(
    String spaceId, {
    String? name,
    String? description,
    String? emoji,
    List<({String id, String name})>? categories,
    List<String>? order,
    Map<String, Object?>? settings,
  }) async {
    calls.add('update $spaceId');
    final s = _space(spaceId);
    if (name != null) s.name = name;
    if (description != null) s.description = description;
    if (emoji != null) s.emoji = emoji;
    if (categories != null) {
      s.categories
        ..clear()
        ..addAll(categories);
    }
    if (settings?['canvasEdit'] is String) {
      s.rules = SpaceRules(canvasEdit: settings!['canvasEdit'] as String);
    }
  }

  @override
  Future<void> delete(String spaceId) async {
    calls.add('delete $spaceId');
    spaces.remove(spaceId);
  }

  @override
  Future<void> leave(String spaceId) async {
    calls.add('leave $spaceId');
    _space(spaceId).roles.remove(selfId);
  }

  @override
  Future<void> setRole(String spaceId, String identityId, String role) async {
    calls.add('role $spaceId $identityId $role');
    _space(spaceId).roles[identityId] = role;
  }

  @override
  Future<void> setDefaultChannel(String spaceId, String groupId) async {
    calls.add('default $spaceId $groupId');
    _space(spaceId).defaultChannel = groupId;
  }

  @override
  Future<Map<String, Object?>> addMember(
    String spaceId,
    String identityId,
  ) async {
    calls.add('add $spaceId $identityId');
    _space(spaceId).roles[identityId] = 'member';
    return {
      'deviceId': identityId,
      'handle': null,
      'displayName': null,
      'isBot': false,
      'role': 'member',
      'joinedAt': null,
    };
  }

  @override
  Future<void> removeMember(String spaceId, String identityId) async {
    calls.add('remove $spaceId $identityId');
    _space(spaceId).roles.remove(identityId);
  }

  @override
  Future<({String inviteId, String link})> createInvite(
    String spaceId, {
    DateTime? expiresAt,
    int? maxUses,
    bool allowBots = false,
  }) async {
    calls.add('invite $spaceId bots=$allowBots');
    final id = _id('11110000-0000-4000-8000-');
    final link = 'https://app.jaychat.app/join/$id#secret';
    _space(spaceId).invites.add({
      'inviteId': id,
      'createdBy': selfId,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'expiresAt': expiresAt?.toIso8601String(),
      'maxUses': maxUses,
      'uses': 0,
      'revoked': false,
      'allowBots': allowBots,
      'stale': false,
      'link': link,
    });
    return (inviteId: id, link: link);
  }

  @override
  Future<List<Map<String, Object?>>> invites(String spaceId) async =>
      List.of(_space(spaceId).invites);

  @override
  Future<void> revokeInvite(String spaceId, String inviteId) async {
    calls.add('revoke $spaceId $inviteId');
    for (final i in _space(spaceId).invites) {
      if (i['inviteId'] == inviteId) i['revoked'] = true;
    }
  }

  @override
  Future<({String spaceId, List<Map<String, Object?>> channels})> join(
    String link,
  ) async {
    calls.add('join');
    for (final s in spaces.values) {
      for (final i in s.invites) {
        if (i['link'] != link) continue;
        // The server's A16 rule: a bot device needs allowBots.
        if (i['allowBots'] != true) {
          throw const SpaceApiException(403, 'bots_not_allowed');
        }
        s.roles[selfId] = 'member';
        s.bots.add(selfId);
        return (
          spaceId: s.spaceId,
          channels: [
            for (final g in s.channels.keys)
              if (s.channels[g]!.visibility == 'open') _row(s, g),
          ],
        );
      }
    }
    throw const SpaceApiException(404, 'invite_not_found');
  }

  @override
  Future<Map<String, Object?>> moveGroup(String groupId, String spaceId) async {
    calls.add('move $groupId $spaceId');
    final s = _space(spaceId);
    s.channels[groupId] = (
      name: 'moved',
      visibility: 'private',
      archived: false,
    );
    return _row(s, groupId);
  }

  @override
  Future<List<Map<String, Object?>>> channels(String spaceId) async {
    final s = _space(spaceId);
    return [for (final g in s.channels.keys) _row(s, g)];
  }

  @override
  Future<String> createChannel(
    String spaceId, {
    required String name,
    required String visibility,
    List<String> memberIds = const [],
    List<String> botIds = const [],
    String? category,
  }) async {
    calls.add('channel $spaceId $name $visibility');
    final g = _id('91aa0000-0000-4000-8000-');
    _space(spaceId).channels[g] = (
      name: name,
      visibility: visibility,
      archived: false,
    );
    return g;
  }

  FakeSpace _ofGroup(String g) => spaces.values.firstWhere(
    (s) => s.channels.containsKey(g),
    orElse: () => throw const SpaceApiException(404, 'not_a_channel'),
  );

  @override
  Future<void> updateChannel(
    String groupId, {
    String? name,
    String? description,
    bool? archived,
    String? category,
    bool clearCategory = false,
  }) async {
    calls.add('channel-update $groupId');
    final s = _ofGroup(groupId);
    final c = s.channels[groupId]!;
    s.channels[groupId] = (
      name: name ?? c.name,
      visibility: c.visibility,
      archived: archived ?? c.archived,
    );
  }

  @override
  Future<void> setVisibility(String groupId, String visibility) async {
    calls.add('visibility $groupId $visibility');
    final s = _ofGroup(groupId);
    final c = s.channels[groupId]!;
    s.channels[groupId] = (
      name: c.name,
      visibility: visibility,
      archived: c.archived,
    );
  }

  @override
  Future<void> deleteChannel(String groupId) async {
    calls.add('channel-delete $groupId');
    _ofGroup(groupId).channels.remove(groupId);
  }

  @override
  Future<String?> spaceOfGroup(String groupId) async {
    for (final s in spaces.values) {
      if (s.channels.containsKey(groupId)) return s.spaceId;
    }
    return null;
  }

  @override
  Future<Map<String, Object?>?> canvas(String scopeId) async {
    for (final s in spaces.values) {
      final c = s.canvases[scopeId];
      if (c != null) {
        return {
          'scopeId': scopeId,
          'text': c.text,
          'version': c.version,
          'editor': null,
          'editedAt': null,
          'truncated': false,
        };
      }
    }
    return null;
  }

  @override
  Future<({String result, int? version})> setCanvas(
    String scopeId,
    String text, {
    String? summary,
  }) async {
    calls.add('canvas $scopeId');
    final s = spaces[scopeId] ?? _ofGroup(scopeId);
    final v = (s.canvases[scopeId]?.version ?? 0) + 1;
    s.canvases[scopeId] = (text: text, version: v);
    return (result: 'published', version: v);
  }
}

/// The world of the scope tests, a running daemon and a socket client.
class Harness {
  /// S26: route every request of a method that is an MCP tool through an
  /// in-process `jay mcp` server (one per token) instead of a direct
  /// JSON-RPC request, so the same test body checks both transports
  /// (arch-agent-api.md 8: "EVERY scope test runs twice"). Set once per
  /// test file (each file is its own isolate).
  static bool viaMcp = false;

  final _mcp = <String, McpTestClient>{};

  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice;
  late FakeUser bob;
  late FakeUser carol;
  late CallTypeBot bot;
  late FakeSpaceOps spaces;
  late BotAgentBackend backend;
  late AgentService service;
  late AgentSocketServer server;
  late HistoryStore history;
  late MemoryAuditLog audit;
  late String operatorToken;
  final received = <BotMessage>[];
  final logs = <String>[];

  String get socketPath => '${dir.path}/state/agent.sock';

  static Future<Harness> start({
    AgentConfig? config,
    Confirmer? confirmer,
    bool historyOn = true,
    RateLimiter? rateLimiter,
  }) async {
    final h = Harness();
    h.dir = await Directory.systemTemp.createTemp('jay_agent_test');
    await Directory('${h.dir.path}/state').create();
    h.api = await FakeApi.start();
    h.hub = FakeHub();
    h.alice = await FakeUser.create(aliceId);
    h.bob = await FakeUser.create(bobId);
    h.carol = await FakeUser.create(carolId);
    for (final (u, handle) in [
      (h.alice, aliceHandle),
      (h.bob, bobHandle),
      (h.carol, carolHandle),
    ]) {
      h.api.keyBundles[u.id] = await u.keyBundle();
      h.api.handles[handle] = u.id;
      h.api.profiles[u.id] = {'userHandle': handle, 'displayName': handle};
    }
    h.bot = await CallTypeBot.start(
      apiBaseUrl: h.api.url,
      storePath: '${h.dir.path}/state/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Agent',
      transportFactory: (_, _) => h.hub,
      log: (_) {},
      sendRetryDelay: Duration.zero,
    );
    // alice and bob may chat with the bot (legacy owners: every scope), so
    // a membership event's re-check keeps their run tokens.
    h.bot.delegation.operator = const OperatorAccess(
      staticOwners: {aliceId: aliceHandle, bobId: bobHandle},
    );
    final botId = h.bot.deviceId.toLowerCase();
    h.api.groups[groupG1] = [aliceId, bobId, botId];
    h.api.groups[groupG2] = [bobId, botId];
    h.api.groups[groupG3] = [aliceId, botId];
    h.api.memberFields[bobId] = {'role': 'admin', 'userHandle': bobHandle};
    h.api.memberFields[aliceId] = {'userHandle': aliceHandle};
    h.spaces = FakeSpaceOps(botId);
    h.spaces.spaces[spaceS1] =
        FakeSpace(spaceS1, name: 'Release', defaultChannel: groupG1)
          ..roles[aliceId] = 'member'
          ..roles[bobId] = 'admin'
          ..roles[botId] = 'member'
          ..bots.add(botId)
          ..channels[groupG1] = (
            name: 'general',
            visibility: 'open',
            archived: false,
          )
          ..channels[groupG2] = (
            name: 'secret',
            visibility: 'private',
            archived: false,
          );
    // S2: bob's space, alice is not a member.
    h.spaces.spaces[spaceS2] =
        FakeSpace(spaceS2, name: 'Bob only', defaultChannel: groupG2)
          ..roles[bobId] = 'owner'
          ..roles[botId] = 'member';
    final key = EncryptedFileStore.parseKey(testStoreKey);
    h.history = await HistoryStore.open('${h.dir.path}/state/history', key);
    h.backend = BotAgentBackend(
      bot: h.bot,
      apiUrl: h.api.url,
      spaces: h.spaces,
      history: historyOn ? h.history : null,
      log: (line) => h.logs.add(line),
    );
    h.audit = MemoryAuditLog();
    h.service = AgentService(
      backend: h.backend,
      config: config ?? AgentConfig(allow: AllowList(['*'])),
      audit: h.audit,
      history: historyOn ? h.history : null,
      confirmer: confirmer,
      rateLimiter: rateLimiter,
      log: (line) => h.logs.add(line),
    );
    h.operatorToken = await h.service.tokens.loadOperatorToken(
      '${h.dir.path}/state/agent.token',
    );
    h.server = await AgentSocketServer.bind(h.socketPath, h.service);
    await h.bot.onMessage((m) async {
      await h.backend.recordMessage(m);
      h.received.add(m);
    }, receiveFiles: true);
    return h;
  }

  /// A run token for [initiator] in [conversation].
  String run(
    String initiator,
    String conversation, {
    bool agent = false,
    bool untrusted = false,
    String runId = 'run000000001',
  }) => service.mintRunToken(
    RunScope(
      runId: runId,
      initiatorId: initiator,
      conversationKey: conversation,
      agent: agent,
      untrustedContext: untrusted,
    ),
  );

  /// One JSON-RPC request over the Unix socket (or through MCP when
  /// [viaMcp]); returns the response.
  Future<Map<String, Object?>> rpc(
    String method, [
    Map<String, Object?> params = const {},
    String? token,
  ]) async {
    final m = agentMethodsByName[method];
    if (viaMcp && m != null && methodOfTool(m.toolName) != null) {
      final auth = token ?? operatorToken;
      final client = _mcp[auth] ??= await McpTestClient.start(
        AgentEndpoint(socketPath: socketPath, token: auth),
      );
      return client.callAsRpc(m.toolName, params);
    }
    final socket = await Socket.connect(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    try {
      socket.write(
        '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params, 'auth': token ?? operatorToken})}\n',
      );
      final line = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 40));
      return (jsonDecode(line) as Map).cast<String, Object?>();
    } finally {
      socket.destroy();
    }
  }

  /// The result, or a test failure with the error.
  Future<Object?> ok(
    String method, [
    Map<String, Object?> params = const {},
    String? token,
  ]) async {
    final r = await rpc(method, params, token);
    if (r.containsKey('error')) {
      throw StateError(
        '$method failed: ${jsonEncode(r['error'])}\n${logs.join('\n')}',
      );
    }
    return r['result'];
  }

  /// `data.error` of a failed call (null when it succeeded).
  Future<String?> err(
    String method, [
    Map<String, Object?> params = const {},
    String? token,
  ]) async {
    final r = await rpc(method, params, token);
    final e = r['error'] as Map?;
    return e == null ? null : (e['data'] as Map)['error'] as String;
  }

  Future<int?> code(
    String method, [
    Map<String, Object?> params = const {},
    String? token,
  ]) async =>
      ((await rpc(method, params, token))['error'] as Map?)?['code'] as int?;

  /// Stores a message in the history directly (for search and list tests).
  Future<void> store(
    String id,
    String conversation,
    String sender,
    String text, {
    DateTime? at,
    String? threadRoot,
  }) => history.add(
    HistoryRecord(
      messageId: id,
      conversation: conversation,
      senderId: sender,
      createdAt: at ?? DateTime.now(),
      kind: 'text',
      text: text,
      threadRoot: threadRoot,
    ),
  );

  /// The decrypted payload of the last hub send of [method] for [user].
  Future<Map<String, dynamic>> lastPayload(String method, FakeUser user) async {
    final sent = hub.calls(method).last;
    final copies = sent[3] as Map<String, String>;
    return user.readPayload(bot.deviceId, copies[user.id]!);
  }

  Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

  Future<void> close() async {
    for (final c in _mcp.values) {
      await c.close();
    }
    await server.close();
    await service.close();
    await backend.close();
    await bot.close();
    for (final u in [alice, bob, carol]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  }
}
