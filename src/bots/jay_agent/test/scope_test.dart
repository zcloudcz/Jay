// RunScope, AGENT_ALLOW, confirmation, token lifetime, files, rate limit
// and audit (arch-agent-api.md 2.2-2.4; AC-G4, AC-G5, AC-G6, AC-G10 direct
// RPC, AC-G11, AC-G12, AC-G13). Every request is a direct JSON-RPC request
// on the daemon's Unix socket against the real bot runtime.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

import 'support.dart';

/// A confirmer that answers as scripted and records what it was asked.
class ScriptedConfirmer implements Confirmer {
  ScriptedConfirmer(this.answer);

  bool answer;
  final asked = <ConfirmRequest>[];

  @override
  Future<bool> confirm(ConfirmRequest request) async {
    asked.add(request);
    return answer;
  }
}

Map<String, Object?> _paramsFor(AgentMethod m) => {};

void main() {
  group('AC-G5 default AGENT_ALLOW', () {
    late Harness h;
    setUp(() async => h = await Harness.start(config: AgentConfig()));
    tearDown(() => h.close());

    test('every management method is refused, even for the operator', () async {
      for (final m in agentMethods.where((m) => m.cls == MethodClass.manage)) {
        final r = await h.rpc(m.name, _paramsFor(m));
        final e = r['error'] as Map?;
        expect(e?['code'], AgentErrorCode.forbidden, reason: m.name);
        expect((e!['data'] as Map)['error'], 'method_not_allowed');
      }
      // The defaults still allow reading and answering.
      expect(await h.err('identity.get'), isNull);
      expect(await h.err('spaces.list'), isNull);
    });

    test('a refusal leaves an audit line', () async {
      await h.rpc('spaces.create', {'name': 'x'});
      final line = h.audit.entries.last;
      expect(
        [line.method, line.result],
        ['spaces.create', 'method_not_allowed'],
      );
    });
  });

  group('AC-G4 run token without scope agent', () {
    late Harness h;
    late String t;
    setUp(() async {
      h = await Harness.start();
      t = h.run(aliceId, groupG1);
    });
    tearDown(() => h.close());

    test('writes only in the run conversation', () async {
      expect(
        await h.err('messages.send', {'to': groupG1, 'text': 'hi'}, t),
        isNull,
      );
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
        'out_of_scope',
      );
      expect(
        await h.err('messages.send', {'to': aliceHandle, 'text': 'x'}, t),
        'out_of_scope',
      );
      expect(
        await h.err('messages.react', {
          'messageId': 'm1',
          'conversation': groupG1,
          'emoji': '👍',
        }, t),
        isNull,
      );
      // Not in the left column at all.
      expect(
        await h.err('messages.pin', {
          'messageId': 'm1',
          'conversation': groupG1,
          'pinned': true,
        }, t),
        'out_of_scope',
      );
    });

    test('reads only the run conversation', () async {
      await h.store('a1', groupG1, bobId, 'deploy plan in G1');
      await h.store('a3', groupG3, aliceId, 'deploy plan in G3');
      expect(
        await h.err('messages.list', {'conversation': groupG3}, t),
        'out_of_scope',
      );
      final list =
          await h.ok('messages.list', {'conversation': groupG1}, t) as Map;
      expect((list['messages'] as List).single['messageId'], 'a1');
      // search is forced to the run's conversation.
      final hits = await h.ok('search.query', {'query': 'deploy'}, t) as Map;
      expect((hits['hits'] as List).map((x) => x['messageId']), ['a1']);
      // The canvas of the run channel's own space is context; others not.
      h.spaces.spaces[spaceS1]!.canvases[spaceS1] = (text: 'goal', version: 1);
      expect(await h.err('canvas.get', {'scopeId': spaceS1}, t), isNull);
      expect(
        await h.err('canvas.get', {'scopeId': groupG2}, t),
        'out_of_scope',
      );
      expect(
        await h.err('spaces.get', {'spaceId': spaceS1}, t),
        'out_of_scope',
      );
      expect(await h.err('topic.get', {'groupId': groupG3}, t), 'out_of_scope');
    });

    test('cannot manage, ask or use operator-only methods', () async {
      for (final (method, params) in [
        (
          'channels.create',
          {'spaceId': spaceS1, 'name': 'x', 'visibility': 'open'},
        ),
        ('spaces.create', {'name': 'x'}),
        ('canvas.set', {'scopeId': groupG1, 'text': 'x'}),
        ('ask.send', {'bot': bobHandle, 'question': 'q'}),
        ('bot.setCommands', {'commands': []}),
      ]) {
        expect(await h.err(method, params, t), 'out_of_scope', reason: method);
      }
    });

    test('events: only the run conversation', () async {
      h.backend.recordAction(
        conversation: groupG3,
        messageId: 'x',
        actionId: 'a',
        senderId: aliceId,
      );
      h.backend.recordAction(
        conversation: groupG1,
        messageId: 'y',
        actionId: 'b',
        senderId: aliceId,
      );
      final r = await h.ok('events.poll', {}, t) as Map;
      expect((r['events'] as List).map((e) => e['messageId']), ['y']);
    });

    test('AC-G12: a path is refused, bytes are accepted', () async {
      final f = File('${h.dir.path}/x.txt')..writeAsStringSync('x');
      expect(
        await h.err('messages.sendFile', {'to': groupG1, 'path': f.path}, t),
        // Through MCP the path is read by `jay mcp` in the model's own view
        // and only the bytes reach the daemon (2.4); a direct request with
        // a path is refused.
        Harness.viaMcp ? isNull : 'path_not_allowed',
      );
      expect(
        await h.err('messages.sendFile', {
          'to': groupG1,
          'contentBase64': base64Encode(utf8.encode('x')),
          'filename': 'x.txt',
        }, t),
        isNull,
      );
    });
  });

  group('AC-G10 run token with scope agent (direct RPC)', () {
    late Harness h;
    late String t;
    setUp(() async {
      h = await Harness.start();
      t = h.run(aliceId, groupG1, agent: true);
    });
    tearDown(() => h.close());

    test('audience: conversations the initiator is in', () async {
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
        isNull,
      );
      expect(
        await h.err('messages.send', {'to': aliceHandle, 'text': 'x'}, t),
        isNull,
      );
      expect(
        await h.err('messages.send', {'to': groupG2, 'text': 'x'}, t),
        'out_of_scope',
      );
      expect(
        await h.err('messages.send', {'to': bobHandle, 'text': 'x'}, t),
        'out_of_scope',
      );
    });

    test('data: per hit, per list, per event', () async {
      await h.store('h1', groupG1, bobId, 'secret plan');
      await h.store('h2', groupG2, bobId, 'secret plan');
      await h.store('h3', groupG3, aliceId, 'secret plan');
      await h.store('h4', bobId, bobId, 'secret plan');
      final hits = await h.ok('search.query', {'query': 'secret'}, t) as Map;
      expect((hits['hits'] as List).map((x) => x['messageId']).toSet(), {
        'h1',
        'h3',
      });
      // Same hits for the operator: everything.
      final all = await h.ok('search.query', {'query': 'secret'}) as Map;
      expect((all['hits'] as List), hasLength(4));
      expect(
        await h.err('messages.list', {'conversation': groupG2}, t),
        'out_of_scope',
      );
      expect(
        await h.err('spaces.get', {'spaceId': spaceS2}, t),
        'out_of_scope',
      );
      final spaces = await h.ok('spaces.list', {}, t) as List;
      expect(spaces.map((s) => s['spaceId']), [spaceS1]);
      final channels =
          await h.ok('channels.list', {'spaceId': spaceS1}, t) as List;
      expect(channels.map((c) => c['groupId']), [groupG1]);

      h.backend.recordAction(
        conversation: groupG2,
        messageId: 'e2',
        actionId: 'a',
        senderId: bobId,
      );
      h.backend.recordSpaceChanged({'spaceId': spaceS2, 'reason': 'members'});
      h.backend.recordSpaceChanged({'spaceId': spaceS1, 'reason': 'members'});
      h.backend.recordAction(
        conversation: groupG3,
        messageId: 'e3',
        actionId: 'a',
        senderId: aliceId,
      );
      final ev = await h.ok('events.poll', {}, t) as Map;
      final got = [
        for (final e in ev['events'] as List) e['messageId'] ?? e['spaceId'],
      ];
      expect(got, [spaceS1, 'e3']);
    });

    test('management: min(bot, initiator)', () async {
      // alice is a plain member; members may not create channels.
      expect(
        await h.err('channels.create', {
          'spaceId': spaceS1,
          'name': 'x',
          'visibility': 'open',
        }, t),
        'initiator_not_allowed',
      );
      expect(
        await h.err('spaces.members.add', {
          'spaceId': spaceS1,
          'handle': carolHandle,
        }, t),
        'initiator_not_allowed',
      );
      // bob is admin, but the bot itself is only a member.
      final tb = h.run(bobId, groupG1, agent: true, runId: 'run000000002');
      expect(
        await h.err('spaces.members.add', {
          'spaceId': spaceS1,
          'handle': carolHandle,
        }, tb),
        'bot_not_allowed',
      );
      // When the space lets members create channels, both may.
      h.spaces.spaces[spaceS1]!.rules = const SpaceRules(
        membersCanCreateChannels: true,
      );
      h.service.invalidate();
      expect(
        await h.err('channels.create', {
          'spaceId': spaceS1,
          'name': 'x',
          'visibility': 'open',
        }, t),
        isNull,
      );
      // Canvas: members may edit, but bots only with botsEditCanvas.
      h.spaces.spaces[spaceS1]!.rules = const SpaceRules(canvasEdit: 'members');
      h.service.invalidate();
      expect(
        await h.err('canvas.set', {'scopeId': groupG1, 'text': 'x'}, t),
        'bot_not_allowed',
      );
      h.spaces.spaces[spaceS1]!.rules = const SpaceRules(
        canvasEdit: 'members',
        botsEditCanvas: true,
      );
      h.service.invalidate();
      expect(
        await h.err('canvas.set', {'scopeId': groupG1, 'text': 'x'}, t),
        isNull,
      );
      // The operator is not limited by an initiator.
      h.spaces.spaces[spaceS1]!.rules = const SpaceRules();
      h.service.invalidate();
      expect(
        await h.err('spaces.members.add', {
          'spaceId': spaceS1,
          'handle': carolHandle,
        }),
        isNull,
      );
    });

    test('AGENT_DM=contacts lets a run write a contact 1:1', () async {
      await h.close();
      h = await Harness.start(
        config: AgentConfig(allow: AllowList(['*']), dm: DmMode.contacts),
      );
      t = h.run(aliceId, groupG1, agent: true);
      expect(
        await h.err('messages.send', {'to': bobHandle, 'text': 'x'}, t),
        'out_of_scope',
      );
      await h.ok('contacts.add', {'handle': bobHandle});
      expect(
        await h.err('messages.send', {'to': bobHandle, 'text': 'x'}, t),
        isNull,
      );
    });

    test(
      'sensitive forms: never to a group, to a person only with secrets',
      () async {
        final form = {
          'v': 1,
          'id': 'f1',
          'title': 'Key',
          'fields': [
            {'id': 'k', 'type': 'secret', 'label': 'API key'},
          ],
          'expiresAt': DateTime.now()
              .toUtc()
              .add(const Duration(hours: 1))
              .toIso8601String(),
        };
        expect(
          await h.err('forms.send', {'to': groupG3, 'form': form}),
          'sensitive_form_in_group',
        );
        // alice without scope `secrets`: refused for a run token.
        h.bot.delegation.operator = const OperatorAccess(
          staticOwners: {bobId: bobHandle},
        );
        expect(
          await h.err('forms.send', {'to': aliceHandle, 'form': form}, t),
          'out_of_scope',
        );
        // As an owner alice holds every scope, `secrets` included.
        h.bot.delegation.operator = const OperatorAccess(
          staticOwners: {aliceId: aliceHandle},
        );
        expect(
          await h.err('forms.send', {'to': aliceHandle, 'form': form}, t),
          isNull,
        );
      },
    );
  });

  group('AC-G13 confirmation', () {
    late Harness h;
    late ScriptedConfirmer c;
    setUp(() async {
      c = ScriptedConfirmer(true);
      h = await Harness.start(confirmer: c);
    });
    tearDown(() => h.close());

    test(
      'untrusted context: a call outside the run conversation waits',
      () async {
        final t = h.run(aliceId, groupG1, agent: true, untrusted: true);
        final before = h.hub.calls('SendReliableGroupFanout').length;
        expect(
          await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
          isNull,
        );
        expect(c.asked.single.method, 'messages.send');
        expect(c.asked.single.initiatorId, aliceId);
        c.answer = false;
        expect(
          await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
          'not_confirmed',
        );
        // Denied = nothing sent.
        expect(h.hub.calls('SendReliableGroupFanout').length, before + 1);
        // Answering in the run conversation is never paused.
        expect(
          await h.err('messages.send', {'to': groupG1, 'text': 'x'}, t),
          isNull,
        );
        expect(c.asked, hasLength(2));
      },
    );

    test('a canvas injection cannot invite a stranger without Allow', () async {
      c.answer = false;
      h.spaces.spaces[spaceS1]!.roles[aliceId] = 'admin';
      h.spaces.spaces[spaceS1]!.roles[h.bot.deviceId.toLowerCase()] = 'admin';
      final t = h.run(aliceId, groupG1, agent: true, untrusted: true);
      expect(
        await h.err('spaces.members.add', {
          'spaceId': spaceS1,
          'handle': carolHandle,
        }, t),
        'not_confirmed',
      );
      expect(h.spaces.calls.where((x) => x.startsWith('add ')), isEmpty);
    });

    test(
      'trusted runs are not asked; AGENT_CONFIRM=always asks them too',
      () async {
        final t = h.run(aliceId, groupG1, agent: true);
        expect(
          await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
          isNull,
        );
        expect(c.asked, isEmpty);
        await h.close();
        c = ScriptedConfirmer(false);
        h = await Harness.start(
          confirmer: c,
          config: AgentConfig(
            allow: AllowList(['*']),
            confirm: ConfirmMode.always,
          ),
        );
        final t2 = h.run(aliceId, groupG1, agent: true);
        expect(
          await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t2),
          'not_confirmed',
        );
      },
    );

    test('AGENT_CONFIRM=never and no confirmer', () async {
      await h.close();
      h = await Harness.start(
        config: AgentConfig(
          allow: AllowList(['*']),
          confirm: ConfirmMode.never,
        ),
      );
      final t = h.run(aliceId, groupG1, agent: true, untrusted: true);
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
        isNull,
      );
      await h.close();
      // A daemon without a way to ask fails closed.
      h = await Harness.start();
      final t2 = h.run(aliceId, groupG1, agent: true, untrusted: true);
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t2),
        'not_confirmed',
      );
    });

    test(
      'ButtonConfirmer: allow, deny, a stranger, approve scope, timeout',
      () async {
        final posted = <({String text, List<MessageButton> buttons})>[];
        final bc = ButtonConfirmer(
          post: (r, text, buttons) async {
            posted.add((text: text, buttons: buttons));
            return 'msg';
          },
          timeout: const Duration(milliseconds: 300),
        );
        const req = ConfirmRequest(
          runId: 'r',
          initiatorId: aliceId,
          conversationKey: groupG1,
          method: 'spaces.members.add',
          targets: [spaceS1, carolHandle],
        );
        var f = bc.confirm(req);
        await until(() => posted.length == 1);
        final allow = posted.last.buttons.first.id;
        expect(posted.last.buttons.every((b) => b.isValid), isTrue);
        bool press(
          String action,
          String sender, {
          String message = 'msg',
          String conversation = groupG1,
          Set<BotScope> scopes = const {},
        }) => bc.handlePress(
          actionId: action,
          senderId: sender,
          messageId: message,
          conversationId: conversation,
          senderScopes: scopes,
        );
        expect(press(allow, bobId), isTrue);
        expect(bc.pending, 1); // a stranger's press changes nothing
        // The press must name the posted message and come from the
        // request's conversation: an `approve` grant held elsewhere, or a
        // replayed action id on another message, answers nothing.
        expect(bc.requestOf(allow)?.conversationKey, groupG1);
        press(allow, bobId, conversation: groupG2, scopes: {BotScope.approve});
        press(allow, aliceId, conversation: groupG3);
        press(allow, aliceId, message: 'other-msg');
        expect(bc.pending, 1);
        press(allow, aliceId);
        expect(await f, isTrue);

        f = bc.confirm(req);
        await until(() => posted.length == 2);
        press(posted.last.buttons.last.id, bobId, scopes: {BotScope.approve});
        expect(await f, isFalse);

        f = bc.confirm(req);
        expect(await f, isFalse); // expiry = Deny
        expect(bc.pending, 0);
        expect(press('other', aliceId), isFalse);
      },
    );
  });

  group('AC-G11 token lifetime', () {
    late Harness h;
    setUp(() async => h = await Harness.start());
    tearDown(() => h.close());

    test('run end revokes the token and ends an open poll', () async {
      final t = h.run(aliceId, groupG1, runId: 'runlifetime1');
      final poll = h.rpc('events.poll', {'waitMs': 20000}, t);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final started = DateTime.now();
      h.service.tokens.revokeRun('runlifetime1');
      final r = await poll;
      expect((r['error'] as Map)['code'], AgentErrorCode.unauthorized);
      expect(DateTime.now().difference(started).inSeconds, lessThan(5));
      expect(await h.code('identity.get', {}, t), AgentErrorCode.unauthorized);
    });

    test('a RunHandle that ends takes its token with it', () async {
      final subject = RunSubject(
        id: 'msg-1',
        senderId: aliceId,
        conversationKey: groupG1,
        conversationId: groupG1,
        groupId: groupG1,
      );
      final run = h.bot.runs.begin(
        subject,
        RunControl(support: SteerSupport.queue, cancel: () async {}),
        RunAuthority(
          initiatorId: aliceId,
          scopes: const {BotScope.chat},
          conversationKey: groupG1,
        ),
      );
      final t = h.service.mintRunToken(
        RunScope(
          runId: run.id,
          initiatorId: aliceId,
          conversationKey: groupG1,
          agent: false,
        ),
        handle: run,
      );
      expect(await h.err('identity.get', {}, t), isNull);
      h.bot.runs.finish(subject, run, failed: false);
      await run.ended;
      expect(await h.code('identity.get', {}, t), AgentErrorCode.unauthorized);
    });

    test('restart: every run token dies, the operator token stays', () async {
      final t = h.run(aliceId, groupG1);
      h.service.tokens.revokeAllRuns();
      expect(await h.code('identity.get', {}, t), AgentErrorCode.unauthorized);
      expect(await h.code('identity.get'), isNull);
      expect(
        await h.code('identity.get', {}, 'nonsense'),
        AgentErrorCode.unauthorized,
      );
    });

    test('delegation change: lost agent drops the scope, lost chat or '
        'membership revokes', () async {
      await enrollOwner(h.bot.delegation, h.carol, carolHandle);
      await applySignedList(h.bot.delegation, h.carol, [
        identityGrant(aliceId, {BotScope.chat, BotScope.agent}),
      ], version: 1);
      final t = h.run(aliceId, groupG1, agent: true);
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
        isNull,
      );

      await applySignedList(h.bot.delegation, h.carol, [
        identityGrant(aliceId, {BotScope.chat}),
      ], version: 2);
      await h.service.authorizationChanged();
      expect(
        await h.err('messages.send', {'to': groupG3, 'text': 'x'}, t),
        'out_of_scope',
      );
      expect(
        await h.err('messages.send', {'to': groupG1, 'text': 'x'}, t),
        isNull,
      );

      // alice leaves G1: the token dies at once.
      h.api.groups[groupG1]!.remove(aliceId);
      await h.service.authorizationChanged();
      expect(await h.code('identity.get', {}, t), AgentErrorCode.unauthorized);

      // A member event triggers the same re-check by itself.
      h.api.groups[groupG1]!.add(aliceId);
      final t2 = h.run(aliceId, groupG1, runId: 'run000000009');
      await applySignedList(h.bot.delegation, h.carol, const [], version: 3);
      h.backend.recordMemberChanged(
        groupId: groupG1,
        deviceId: aliceId,
        change: 'role',
      );
      await until(
        () => !h.service.tokens.runTokens.any((x) => x.runId == 'run000000009'),
      );
      expect(await h.code('identity.get', {}, t2), AgentErrorCode.unauthorized);
    });
  });

  group('guards', () {
    test('AC-G6: one audit line per mutating call, never the text', () async {
      final h = await Harness.start();
      addTearDown(h.close);
      final t = h.run(aliceId, groupG1);
      await h.ok('messages.send', {
        'to': groupG1,
        'text': 'TOP-SECRET-TEXT',
      }, t);
      await h.ok('canvas.set', {'scopeId': groupG1, 'text': 'CANVAS-SECRET'});
      await h.err('messages.send', {'to': groupG3, 'text': 'TOP-SECRET-2'}, t);
      await h.ok('identity.get');
      final lines = [for (final e in h.audit.entries) e.toLine()];
      expect(lines, hasLength(3));
      expect(lines.join(), isNot(contains('SECRET')));
      final first = jsonDecode(lines.first) as Map;
      expect(first['token'], 'run');
      expect(first['run'], 'run000000001');
      expect(first['targets'], [groupG1]);
      expect(first['result'], 'ok');
      expect(jsonDecode(lines.last)['result'], 'out_of_scope');
    });

    test('FileAuditLog is mode 600 and append only', () async {
      final dir = await Directory.systemTemp.createTemp('jay_audit');
      addTearDown(() => dir.delete(recursive: true));
      final log = FileAuditLog('${dir.path}/agent-audit.log');
      for (var i = 0; i < 2; i++) {
        await log.write(
          AuditEntry(
            at: DateTime.utc(2026),
            tokenKind: 'operator',
            method: 'messages.send',
            targets: const ['g'],
            result: 'ok',
          ),
        );
      }
      final f = File('${dir.path}/agent-audit.log');
      expect(f.readAsLinesSync(), hasLength(2));
      expect((f.statSync().mode & 0x1ff).toRadixString(8), '600');
    });

    test(
      'rate limit: 60 mutating, 10 management per minute per token',
      () async {
        var now = DateTime.utc(2026, 12, 9, 12);
        final limiter = RateLimiter(now: () => now);
        for (var i = 0; i < 10; i++) {
          expect(limiter.take('a', MethodClass.manage), isTrue);
        }
        expect(limiter.take('a', MethodClass.manage), isFalse);
        expect(limiter.take('b', MethodClass.manage), isTrue);
        for (var i = 0; i < 50; i++) {
          expect(limiter.take('a', MethodClass.write), isTrue);
        }
        expect(limiter.take('a', MethodClass.write), isFalse);
        expect(limiter.take('a', MethodClass.read), isTrue);
        now = now.add(const Duration(seconds: 61));
        expect(limiter.take('a', MethodClass.manage), isTrue);

        final h = await Harness.start(
          rateLimiter: RateLimiter(mutatingPerMinute: 2),
        );
        addTearDown(h.close);
        final t = h.run(aliceId, groupG1);
        await h.ok('messages.send', {'to': groupG1, 'text': '1'}, t);
        await h.ok('messages.send', {'to': groupG1, 'text': '2'}, t);
        expect(
          await h.code('messages.send', {'to': groupG1, 'text': '3'}, t),
          AgentErrorCode.rateLimited,
        );
      },
    );

    test('protocol errors: unknown method, bad params, parse error', () async {
      final h = await Harness.start();
      addTearDown(h.close);
      expect(await h.code('nope.nope'), AgentErrorCode.methodNotFound);
      expect(
        await h.err('messages.send', {'to': groupG1, 'text': 'x', 'evil': 1}),
        'invalid_params',
      );
      final socket = await Socket.connect(
        InternetAddress(h.socketPath, type: InternetAddressType.unix),
        0,
      );
      socket.write('{not json\n');
      final line = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      socket.destroy();
      expect(
        (jsonDecode(line)['error'] as Map)['code'],
        AgentErrorCode.parseError,
      );
      expect(
        (File(h.socketPath).statSync().mode & 0x1ff).toRadixString(8),
        '600',
      );
    });

    test('a run-tokens-only socket refuses the operator token', () async {
      final h = await Harness.start();
      addTearDown(h.close);
      final path = '${h.dir.path}/work.sock';
      final work = await AgentSocketServer.bind(
        path,
        h.service,
        runTokensOnly: true,
      );
      addTearDown(work.close);
      Future<Map> call(String token) async {
        final s = await Socket.connect(
          InternetAddress(path, type: InternetAddressType.unix),
          0,
        );
        s.write(
          '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'identity.get', 'auth': token})}\n',
        );
        final l = await s
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        s.destroy();
        return jsonDecode(l) as Map;
      }

      expect(
        (await call(h.operatorToken))['error']['code'],
        AgentErrorCode.unauthorized,
      );
      expect((await call(h.run(aliceId, groupG1)))['result'], isA<Map>());
    });

    test('history off: list and search answer history_off', () async {
      final h = await Harness.start(historyOn: false);
      addTearDown(h.close);
      expect(
        await h.err('messages.list', {'conversation': groupG1}),
        'history_off',
      );
      expect(
        await h.code('search.query', {'query': 'x'}),
        AgentErrorCode.notFound,
      );
    });
  });
}
