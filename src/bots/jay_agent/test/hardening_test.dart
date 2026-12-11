// Authorization and transport hardening of the daemon (arch-agent-api.md
// 2.1, 2.3, 3.1, 4): ask.send audience, private channels in spaces.get and
// space events, re-check after a confirmation pause, management target
// roles, GroupChanged re-checks, the socket frame limit and envelope,
// parent-space metadata, concurrent history writes and unsupported send
// options. Direct JSON-RPC on the daemon's socket over the real runtime.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart' show EncryptedFileStore;
import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Answers [answer] after running [during] (the world changing while the
/// person decides).
class _PausingConfirmer implements Confirmer {
  _PausingConfirmer(this.answer);

  bool answer;
  FutureOr<void> Function()? during;
  final asked = <ConfirmRequest>[];

  @override
  Future<bool> confirm(ConfirmRequest request) async {
    asked.add(request);
    await during?.call();
    return answer;
  }
}

/// One raw line to [path]; returns the first answer line, decoded.
Future<Map> _raw(String path, List<int> bytes) async {
  final s = await Socket.connect(
    InternetAddress(path, type: InternetAddressType.unix),
    0,
  );
  try {
    s.add(bytes);
    final line = await s
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 20));
    return jsonDecode(line) as Map;
  } finally {
    s.destroy();
  }
}

List<int> _line(Map<String, Object?> m) => utf8.encode('${jsonEncode(m)}\n');

void main() {
  group('ask.send names its recipient', () {
    late Harness h;
    late _PausingConfirmer c;
    tearDown(() => h.close());

    test('the bot is a DM target: audience rule and confirmation', () async {
      c = _PausingConfirmer(false);
      h = await Harness.start(
        confirmer: c,
        config: AgentConfig(
          allow: AllowList(['*']),
          confirm: ConfirmMode.always,
        ),
      );
      final t = h.run(aliceId, groupG1, agent: true);
      // AGENT_DM=initiator: bob is not the initiator, refused before any
      // excerpt is built and without asking anyone.
      expect(
        await h.err('ask.send', {'bot': bobHandle, 'question': 'q'}, t),
        'out_of_scope',
      );
      expect(c.asked, isEmpty);
      // To the initiator itself it is in the audience, but it is not an
      // answer in the run's conversation: AGENT_CONFIRM=always asks.
      expect(
        await h.err('ask.send', {'bot': aliceHandle, 'question': 'q'}, t),
        'not_confirmed',
      );
      expect(c.asked.single.targets, contains(aliceId));
    });
  });

  group('private channels stay private', () {
    late Harness h;
    setUp(() async => h = await Harness.start());
    tearDown(() => h.close());

    test('spaces.get and spaces.list filter what alice cannot see', () async {
      final t = h.run(aliceId, groupG1, agent: true);
      final space = await h.ok('spaces.get', {'spaceId': spaceS1}, t) as Map;
      expect((space['channels'] as List).map((c) => c['groupId']), [groupG1]);
      final list = await h.ok('spaces.list', {}, t) as List;
      expect(list.single['channelCount'], 1);
      // bob is in G2: he sees both.
      final tb = h.run(bobId, groupG1, agent: true, runId: 'run000000002');
      final bobView = await h.ok('spaces.get', {'spaceId': spaceS1}, tb) as Map;
      expect((bobView['channels'] as List), hasLength(2));
      // The operator is not filtered.
      final op = await h.ok('spaces.get', {'spaceId': spaceS1}) as Map;
      expect((op['channels'] as List), hasLength(2));
    });

    test(
      'a space event about a private channel reaches its members only',
      () async {
        final t = h.run(aliceId, groupG1, agent: true);
        final tb = h.run(bobId, groupG1, agent: true, runId: 'run000000002');
        for (final scope in [groupG2, groupG1, spaceS1, 'unknown-scope']) {
          h.backend.recordSpaceChanged({
            'spaceId': spaceS1,
            'reason': 'canvas',
            'scopeId': scope,
          });
        }
        List<Object?> scopes(Map r) => [
          for (final e in r['events'] as List) e['scopeId'],
        ];
        expect(scopes(await h.ok('events.poll', {}, t) as Map), [
          groupG1,
          spaceS1,
        ]);
        // Unknown visibility is suppressed even for a member of everything.
        expect(scopes(await h.ok('events.poll', {}, tb) as Map), [
          groupG2,
          groupG1,
          spaceS1,
        ]);
      },
    );
  });

  group('a confirmation pause re-checks everything', () {
    late Harness h;
    late _PausingConfirmer c;
    setUp(() async {
      c = _PausingConfirmer(true);
      h = await Harness.start(confirmer: c);
    });
    tearDown(() => h.close());

    test('a role lost while waiting refuses the Allow', () async {
      final s1 = h.spaces.spaces[spaceS1]!;
      s1.roles[aliceId] = 'admin';
      s1.roles[h.bot.deviceId.toLowerCase()] = 'admin';
      final t = h.run(aliceId, groupG1, agent: true, untrusted: true);
      c.during = () => s1.roles[aliceId] = 'member';
      expect(
        await h.err('spaces.members.add', {
          'spaceId': spaceS1,
          'handle': carolHandle,
        }, t),
        'initiator_not_allowed',
      );
      expect(c.asked, hasLength(1));
      expect(h.spaces.calls.where((x) => x.startsWith('add ')), isEmpty);
    });

    test('a membership lost while waiting refuses the Allow', () async {
      final t = h.run(aliceId, groupG1, agent: true, untrusted: true);
      // Primed: G3 is cached with alice in it.
      expect(await h.err('topic.get', {'groupId': groupG3}, t), isNull);
      final before = h.hub.calls('SendReliableGroupFanout').length;
      c.during = () => h.api.groups[groupG3]!.remove(aliceId);
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
        'out_of_scope',
      );
      expect(h.hub.calls('SendReliableGroupFanout').length, before);
    });

    test('a token revoked while waiting is dead', () async {
      final t = h.run(aliceId, groupG1, agent: true, untrusted: true);
      c.during = () => h.service.tokens.revokeRun('run000000001');
      expect(
        await h.code('messages.send', {'to': groupG3, 'text': 'x'}, t),
        AgentErrorCode.unauthorized,
      );
    });
  });

  group('management rules see the member acted on', () {
    SpaceView space(Map<String, String> roles, {bool invite = false}) =>
        SpaceView(
          spaceId: spaceS1,
          roles: roles,
          rules: SpaceRules(membersCanInvite: invite),
        );

    test('removal and role change by target role', () {
      final s = space({
        aliceId: 'owner',
        bobId: 'admin',
        carolId: 'admin',
        'm': 'member',
      });
      bool may(String method, String actor, String subject) => mayManage(
        method,
        actor,
        target: ManageTarget(space: s, subjectId: subject),
      );
      expect(may('spaces.members.remove', bobId, carolId), isFalse);
      expect(may('spaces.members.remove', bobId, aliceId), isFalse);
      expect(may('spaces.members.remove', bobId, 'm'), isTrue);
      expect(may('spaces.members.remove', aliceId, carolId), isTrue);
      expect(may('spaces.members.setRole', aliceId, aliceId), isFalse);
      expect(may('spaces.members.setRole', aliceId, carolId), isTrue);
    });

    test('direct additions need an admin; member invites need an expiry', () {
      final s = space({aliceId: 'member', bobId: 'admin'}, invite: true);
      bool may(
        String method,
        String actor,
        Map<String, Object?> params, {
        bool isBot = false,
      }) => mayManage(
        method,
        actor,
        target: ManageTarget(space: s, params: params),
        isBot: isBot,
      );
      expect(may('spaces.members.add', aliceId, const {}), isFalse);
      expect(may('spaces.members.add', bobId, const {}), isTrue);
      expect(may('spaces.invites.create', aliceId, const {}), isFalse);
      expect(
        may('spaces.invites.create', aliceId, const {'expiresInHours': 24}),
        isTrue,
      );
      expect(
        may('spaces.invites.create', aliceId, const {
          'expiresInHours': 24,
        }, isBot: true),
        isFalse,
      );
      expect(may('spaces.invites.create', bobId, const {}), isTrue);
    });

    test('an admin cannot make an owner bot remove another admin', () async {
      final h = await Harness.start();
      addTearDown(h.close);
      final s1 = h.spaces.spaces[spaceS1]!;
      s1.roles[aliceId] = 'admin';
      s1.roles[carolId] = 'admin';
      s1.roles[h.bot.deviceId.toLowerCase()] = 'owner';
      final t = h.run(aliceId, groupG1, agent: true);
      expect(
        await h.err('spaces.members.remove', {
          'spaceId': spaceS1,
          'handle': carolHandle,
        }, t),
        'initiator_not_allowed',
      );
      expect(h.spaces.calls.where((x) => x.startsWith('remove ')), isEmpty);
    });
  });

  test('GroupChanged revokes a removed initiator at once', () async {
    final h = await Harness.start();
    addTearDown(h.close);
    final t = h.run(aliceId, groupG3, agent: true);
    // Cached: alice is in G3.
    expect(await h.err('topic.get', {'groupId': groupG3}, t), isNull);
    h.api.groups[groupG3]!.remove(aliceId);
    h.hub.push('GroupChanged', {'groupId': groupG3});
    await until(() => h.service.tokens.runTokens.isEmpty);
    expect(await h.code('identity.get', {}, t), AgentErrorCode.unauthorized);
  });

  group('socket', () {
    late Harness h;
    late AgentSocketServer small;
    late String path;
    setUp(() async {
      h = await Harness.start();
      path = '${h.dir.path}/small.sock';
      small = await AgentSocketServer.bind(
        path,
        h.service,
        maxLineBytes: 1024,
        runTokensOnly: true,
      );
    });
    tearDown(() async {
      await small.close();
      await h.close();
    });

    test('the frame limit holds before a newline arrives', () async {
      final s = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
      addTearDown(s.destroy);
      final lines = s
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .map((l) => jsonDecode(l) as Map);
      final it = StreamIterator(lines);
      // No newline yet: the limit answers as soon as it is crossed.
      s.add(List.filled(4096, 0x61));
      await s.flush();
      expect(await it.moveNext(), isTrue);
      expect((it.current['error'] as Map)['data'], {'error': 'too_large'});
      // The rest of that line, up to its newline, is dropped; the next
      // line works.
      s.add([...List.filled(4096, 0x61), 10]);
      s.add(
        _line({
          'jsonrpc': '2.0',
          'id': 7,
          'method': 'identity.get',
          'auth': h.run(aliceId, groupG1),
        }),
      );
      expect(await it.moveNext(), isTrue);
      expect(it.current['id'], 7);
      expect(it.current['result'], isA<Map>());
      await it.cancel();
    });

    test('a malformed envelope is a bad request, never a crash', () async {
      for (final request in [
        {'jsonrpc': '2.0', 'id': 1, 'method': 'identity.get', 'auth': 5},
        {'jsonrpc': '2.0', 'id': 2, 'method': 'events.subscribe', 'auth': []},
        {
          'jsonrpc': '2.0',
          'id': 3,
          'method': 'events.subscribe',
          'auth': h.run(aliceId, groupG1),
          'params': 5,
        },
      ]) {
        for (final socket in [path, h.socketPath]) {
          final r = await _raw(socket, _line(request));
          expect(r['id'], request['id']);
          expect(
            (r['error'] as Map)['code'],
            AgentErrorCode.invalidRequest,
            reason: '$socket $request',
          );
        }
      }
      // Invalid UTF-8 is a parse error.
      final r = await _raw(path, [0xff, 0xfe, 10]);
      expect((r['error'] as Map)['code'], AgentErrorCode.parseError);
    });
  });

  test('a run in its own channel reaches its threads', () async {
    final c = _PausingConfirmer(false);
    final h = await Harness.start(
      confirmer: c,
      config: AgentConfig(allow: AllowList(['*']), confirm: ConfirmMode.always),
    );
    addTearDown(h.close);
    // Without `agent`: the channel's parent space is not a second target.
    final t = h.run(aliceId, groupG1);
    expect(await h.err('threads.list', {'groupId': groupG1}, t), isNull);
    // With `agent`: a thread action in the run's own channel is an answer
    // there, not a cross-target call that needs confirmation.
    final ta = h.run(aliceId, groupG1, agent: true, runId: 'run000000002');
    expect(
      await h.err('threads.markRead', {'groupId': groupG1, 'rootId': 'r'}, ta),
      isNull,
    );
    expect(c.asked, isEmpty);
  });

  test('concurrent history writes of one chunk all survive', () async {
    final dir = await Directory.systemTemp.createTemp('jay_history');
    addTearDown(() => dir.delete(recursive: true));
    final key = EncryptedFileStore.parseKey(testStoreKey);
    final at = DateTime.now();
    var store = await HistoryStore.open(dir.path, key);
    await Future.wait([
      for (var i = 0; i < 20; i++)
        store.add(
          HistoryRecord(
            messageId: 'm$i',
            conversation: groupG1,
            senderId: aliceId,
            createdAt: at,
            kind: 'text',
            text: 't$i',
          ),
        ),
    ]);
    // Reopened from disk: one chunk holding every record.
    store = await HistoryStore.open(dir.path, key);
    final page = await store.list(groupG1, limit: 100);
    expect(page.messages, hasLength(20));
  });

  test('messages.send refuses options the runtime cannot honor', () async {
    final h = await Harness.start();
    addTearDown(h.close);
    final before = h.hub.calls('SendReliableGroupFanout').length;
    for (final extra in <Map<String, Object?>>[
      {'replyTo': 'm1'},
      {
        'mentions': [aliceHandle],
      },
      {'silent': true},
      {
        'run': {'bot': bobHandle},
      },
    ]) {
      expect(
        await h.err('messages.send', {'to': groupG1, 'text': 'x', ...extra}),
        'unsupported_param',
        reason: '$extra',
      );
    }
    expect(h.hub.calls('SendReliableGroupFanout').length, before);
    // Harmless defaults still send.
    expect(
      await h.err('messages.send', {
        'to': groupG1,
        'text': 'x',
        'silent': false,
        'mentions': <String>[],
      }),
      isNull,
    );
  });
}
