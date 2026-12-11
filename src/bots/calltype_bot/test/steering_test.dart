import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Steering, queue, stop and run state through the whole runtime with the
/// real crypto on both ends (arch-steering-model.md 2.3, 3, 5).
/// Polls an async [condition] (the run state arrives over HTTP lookups).
Future<void> untilAsync(Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition never held');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  const groupId = '91aa0000-0000-4000-8000-0000000000c0';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice; // owner
  late FakeUser bob; // admitted, no steer scope
  late FakeUser carol; // stranger
  late CallTypeBot bot;
  late List<String> logs;

  // The fake provider: a turn whose text starts with "long" waits for
  // [release] or a cancel; every turn answers with its (merged) text.
  late SteerSupport support;
  late List<String> handled;
  late List<String> injected;
  late Map<String, Completer<void>> gates;
  late Map<String, RunHandle> runsByText;
  late Map<String, String> progressIds;

  Future<void> handler(BotMessage m) async {
    handled.add(m.text);
    final gate = Completer<void>();
    gates[m.text] = gate;
    final run = m.beginRun(
      RunControl(
        support: support,
        inject: (s) async {
          injected.add(s.text);
          return true;
        },
        cancel: () async {
          if (!gate.isCompleted) gate.complete();
        },
      ),
    );
    runsByText[m.text] = run;
    if (m.text.contains('long')) {
      final progress = await m.reply(
        'Working on it...',
        actions: [MessageButton(id: 'run:stop:${run.id}', label: 'Stop')],
        progress: true,
      );
      progressIds[m.text] = progress.id;
      await gate.future;
    }
    if (!run.acceptsOutput) return;
    await m.reply(
      'answer: ${[...m.mergedMessages.map((x) => x.text), m.text].join('+')}',
    );
  }

  void release(String text) => gates[text]!.complete();

  Future<CallTypeBot> startBot(
    String storePath, {
    bool reactions = true,
    FakeHub? transport,
  }) async {
    final b = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: storePath,
      storeKeyBase64: testStoreKey,
      displayName: 'Builder',
      transportFactory: (_, _) => transport ?? hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      preKeyCheckInterval: Duration.zero,
    );
    b.delegation.operator = OperatorAccess(
      staticOwners: {alice.id: 'CT-ALIC-0001'},
    );
    await b.onMessage(
      handler,
      allowSender: (id) => id == alice.id || id == bob.id,
      ackReactions: reactions ? const AckReactions() : null,
      busy: const BusyPolicy(),
      runTimings: const RunTimings(
        killTimeout: Duration(milliseconds: 300),
        detachAfter: Duration(milliseconds: 300),
        coalesce: Duration.zero,
      ),
    );
    return b;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('calltype_bot_steering');
    api = await FakeApi.start();
    hub = FakeHub();
    logs = [];
    support = SteerSupport.native;
    handled = [];
    injected = [];
    gates = {};
    runsByText = {};
    progressIds = {};
    alice = await FakeUser.create('8a1d0000-0000-4000-8000-00000000000a');
    bob = await FakeUser.create('8a1d0000-0000-4000-8000-00000000000b');
    carol = await FakeUser.create('8a1d0000-0000-4000-8000-00000000000c');
    for (final u in [alice, bob, carol]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
    api.handles['CT-ALIC-0001'] = alice.id;
    // Alice's app is new (runs1); Bob's and Carol's are old.
    api.capabilities[alice.id] = ['runs1', 'spaces1'];
  });

  tearDown(() async {
    for (final g in gates.values) {
      if (!g.isCompleted) g.complete();
    }
    await bot.close();
    for (final u in [alice, bob, carol]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  /// Everything the bot sent to [user], decrypted once in send order (the
  /// ratchet needs every message): `react:<target>:<emoji>`, a text, or
  /// `state:<json>` for a run state.
  final cache = <FakeUser, List<Map<String, dynamic>>>{};
  final read = <FakeUser, int>{};
  Future<List<Map<String, dynamic>>> inbox(FakeUser user, [FakeHub? h]) async {
    final list = cache.putIfAbsent(user, () => []);
    final calls = (h ?? hub).invocations;
    for (var i = read[user] ?? 0; i < calls.length; i++) {
      final c = calls[i];
      String? body;
      if (c.method == 'SendReliableMessage' && c.args[0] == user.id) {
        body = c.args[2] as String;
      } else if (c.args.length > 3 && c.args[3] is Map) {
        body = (c.args[3] as Map)[user.id] as String?;
      }
      if (body != null) list.add(await user.readPayload(bot.deviceId, body));
      read[user] = i + 1;
    }
    return list;
  }

  Future<List<String>> transcript(FakeUser user, [FakeHub? h]) async => [
    for (final p in await inbox(user, h))
      if (p['type'] == reactionType)
        'react:${ReactionPayload.decode(p['body'])!.targetId}:'
            '${ReactionPayload.decode(p['body'])!.emoji}'
      else if (p['type'] == botRunStateType)
        'state'
      else
        p['body'] as String,
  ];

  Future<List<BotRunState>> states(FakeUser user, [FakeHub? h]) async => [
    for (final p in await inbox(user, h))
      if (p['type'] == botRunStateType) BotRunState.decode(p['body'])!,
  ];

  /// The newest state (highest seq) [user] got; sends may overtake each
  /// other, the app keeps the highest seq the same way.
  Future<BotRunState?> latest(FakeUser user, [FakeHub? h]) async {
    final s = await states(user, h);
    if (s.isEmpty) return null;
    return s.reduce((a, b) => a.seq >= b.seq ? a : b);
  }

  Future<String> send(
    FakeUser from,
    String text, {
    String? group,
    Map<String, dynamic> extra = const {},
    String? id,
  }) async {
    final m = await from.messageTo(
      bot.deviceId,
      api.botBundle,
      text,
      groupId: group,
      messageId: id,
      extra: {
        if (group != null) 'mentions': [bot.deviceId],
        ...extra,
      },
    );
    hub.deliver(m);
    return m['messageId'] as String;
  }

  test('native: a second message of the initiator is steered into the '
      'running turn, 🧭, one answer, both end ✅ (AC-E1)', () async {
    bot = await startBot('${dir.path}/bot.store');
    final m1 = await send(alice, 'long task');
    await until(() => handled.length == 1 && progressIds.isNotEmpty);
    final m2 = await send(alice, 'also the changelog');
    await until(() => injected.length == 1);
    expect(injected, ['also the changelog']);
    release('long task');
    await until(() => logs.any((l) => l.contains('ended: done')));
    await until(() => hub.calls('SendReliableDirectFanout').length >= 6);
    final t = await transcript(alice);
    expect(handled, ['long task'], reason: 'no second run');
    expect(
      t,
      containsAllInOrder([
        'react:$m1:👀',
        'react:$m2:🧭',
        'answer: long task',
        'react:$m1:✅',
        'react:$m2:✅',
      ]),
    );
    // The run state reached Alice's runs1 device, silently.
    await untilAsync(() async {
      final s = await latest(alice);
      return s != null &&
          s.results.length == 2 &&
          s.results.every((r) => r.outcome == BotMessageOutcome.done);
    });
    expect((await states(alice)).first.run!.steer, SteerSupport.native);
  });

  test('queue: Bob without steer is queued behind Alice also with mode '
      'interrupt (⏳), answered after; the run state goes only to runs1 '
      'devices (AC-E2, AC-E3, AC-E8)', () async {
    support = SteerSupport.native;
    bot = await startBot('${dir.path}/bot.store');
    api.groups[groupId] = [alice.id, bob.id, bot.deviceId];
    await send(alice, 'long task', group: groupId);
    await until(() => progressIds.isNotEmpty);
    final b1 = await send(
      bob,
      'b1',
      group: groupId,
      extra: {
        'mentions': [bot.deviceId],
        'run': {'v': 1, 'bot': bot.deviceId, 'mode': 'interrupt'},
      },
    );
    await until(() => bot.runs.queued(groupId) == 1);
    await untilAsync(
      () async => (await transcript(bob)).contains('react:$b1:⏳'),
    );
    expect(injected, isEmpty);
    expect(runsByText['long task']!.phase, BotRunPhase.running);
    release('long task');
    await until(() => handled.contains('b1'));
    await until(() => logs.where((l) => l.contains('ended: done')).length == 2);
    await until(() => hub.calls('SendReliableGroupFanout').length >= 8);
    final t = await transcript(bob);
    expect(t, containsAllInOrder(['react:$b1:⏳', 'answer: long task']));
    expect(t, containsAllInOrder(['react:$b1:👀', 'answer: b1']));
    // Bob's old app never gets a run state; Alice's new one does.
    expect(await states(bob), isEmpty);
    expect(await states(alice), isNotEmpty);
    expect(
      hub.calls('SendReliableMessage').every((c) => c[0] == alice.id),
      isTrue,
    );
  });

  test('/stop and the Stop button end the run within the kill timeout, 🛑 '
      'on the first message, the queued one starts (AC-E4)', () async {
    support = SteerSupport.queue;
    bot = await startBot('${dir.path}/bot.store');
    final m1 = await send(alice, 'long one');
    await until(() => progressIds['long one'] != null);
    final m2 = await send(alice, 'next');
    await until(() => bot.runs.queued(alice.id) == 1);
    await send(alice, '/stop');
    await until(() => handled.contains('next'));
    await until(() => logs.any((l) => l.contains('ended: stopped')));
    await until(() => hub.calls('SendReliableDirectFanout').length >= 8);
    final t = await transcript(alice);
    expect(t, containsAllInOrder(['react:$m1:👀', 'react:$m2:⏳']));
    expect(t, contains('react:$m1:🛑'));
    expect(t, contains('Stopped.'));
    expect(t, isNot(contains('answer: long one')));
    expect(handled, isNot(contains('/stop')));

    // The Stop button of the next long run.
    await send(alice, 'long two');
    await until(() => progressIds['long two'] != null);
    final run = runsByText['long two']!;
    await send(
      alice,
      'Stop',
      extra: {
        'action': {
          'messageId': progressIds['long two'],
          'id': 'run:stop:${run.id}',
        },
      },
    );
    await run.ended;
    expect(run.outcome, BotRunOutcome.stopped);
    // A second press names the ended run: nothing else is touched.
    await send(alice, 'long three');
    await until(() => runsByText['long three'] != null);
    await send(
      alice,
      'Stop',
      extra: {
        'action': {
          'messageId': progressIds['long two'],
          'id': 'run:stop:${run.id}',
        },
      },
    );
    await until(() => logs.any((l) => l.contains('Stop of no run')));
    expect(runsByText['long three']!.phase, BotRunPhase.running);
    release('long three');
  });

  test('reactions off: the run state still carries busy and the result; '
      'a query restores it; a stranger gets nothing (AC-E14)', () async {
    support = SteerSupport.queue;
    bot = await startBot('${dir.path}/bot.store', reactions: false);
    await send(alice, 'long task');
    await until(() => progressIds.isNotEmpty);
    await until(() => hub.calls('SendReliableMessage').isNotEmpty);
    await untilAsync(() async => await latest(alice) != null);
    final first = (await latest(alice))!;
    expect(first.run!.phase, BotRunPhase.running);
    expect(first.you.stop, isTrue);
    expect(
      (await transcript(alice)).where((l) => l.startsWith('react:')),
      isEmpty,
    );
    // After a reconnect the app asks once.
    final before = hub.calls('SendReliableMessage').length;
    hub.deliver(
      await alice.messageTo(
        bot.deviceId,
        api.botBundle,
        BotRunQuery(conversation: bot.deviceId).encode(),
        extra: {'type': botRunQueryType},
      ),
    );
    await until(() => hub.calls('SendReliableMessage').length == before + 1);
    expect((await latest(alice))!.run!.id, runsByText['long task']!.id);
    // A stranger's query is acknowledged and dropped without an answer.
    final acks = hub.calls('AcknowledgeMessage').length;
    hub.deliver(
      await carol.messageTo(
        bot.deviceId,
        api.botBundle,
        BotRunQuery(conversation: bot.deviceId).encode(),
        extra: {'type': botRunQueryType},
      ),
    );
    await until(() => hub.calls('AcknowledgeMessage').length == acks + 1);
    expect(hub.calls('SendReliableMessage').length, before + 1);
    release('long task');
  });

  test(
    'a model choice of a sender with scope model applies to that run '
    'only; an unknown one is ignored with the reason (AC-E5, AC-E6)',
    () async {
      support = SteerSupport.queue;
      final chosen = <String?>[];
      final ignored = <String?>[];
      bot = await CallTypeBot.start(
        apiBaseUrl: api.url,
        storePath: '${dir.path}/bot.store',
        storeKeyBase64: testStoreKey,
        transportFactory: (_, _) => hub,
        log: logs.add,
        sendRetryDelay: Duration.zero,
        preKeyCheckInterval: Duration.zero,
      );
      bot.delegation.operator = OperatorAccess(staticOwners: {alice.id: 'A'});
      await bot.setRunOptions(
        const BotRunOptions(
          models: [
            BotRunModel(id: 'sonnet', label: 'Sonnet'),
            BotRunModel(id: 'opus', label: 'Opus'),
          ],
          efforts: ['low', 'high'],
        ),
      );
      await bot.onMessage(
        (m) async {
          chosen.add(m.runModel);
          ignored.add(m.modelChoiceIgnored);
          await m.reply('ok');
        },
        allowSender: (id) => id == alice.id,
        busy: const BusyPolicy(),
      );
      Map<String, dynamic> run(String model) => {
        'run': {'v': 1, 'bot': bot.deviceId, 'model': model},
      };
      await send(alice, 'one', extra: run('opus'));
      await until(() => chosen.length == 1);
      await send(alice, 'two');
      await until(() => chosen.length == 2);
      await send(alice, 'three', extra: run('gpt-x'));
      await until(() => chosen.length == 3);
      expect(chosen, ['opus', null, null]);
      expect(ignored, [null, null, BotRunReason.unknownModel]);
      expect(logs.where((l) => l.contains('model opus')), hasLength(1));
    },
  );

  test('queued messages survive a restart and run in order under their own '
      'sender (AC-E7)', () async {
    support = SteerSupport.queue;
    api.groups[groupId] = [alice.id, bob.id, FakeApi.botId];
    bot = await startBot('${dir.path}/bot.store');
    api.groups[groupId] = [alice.id, bob.id, bot.deviceId];
    await send(alice, 'long task', group: groupId);
    await until(() => progressIds.isNotEmpty);
    await send(bob, 'from bob', group: groupId);
    await send(alice, 'from alice', group: groupId);
    await until(() => bot.runs.queued(groupId) == 2);
    await untilAsync(
      () async =>
          (await transcript(alice)).where((l) => l.endsWith(':⏳')).length == 2,
    );
    // Simulated crash: copy the bot's files while it is busy and start a
    // second process from the copy.
    final crash = await Directory('${dir.path}/crash').create();
    for (final f in ['bot.store', 'bot.store.sqlite', 'bot.store.queue']) {
      await File('${dir.path}/$f').copy('${crash.path}/$f');
    }
    final hub2 = FakeHub();
    final first = bot;
    final seen = <(String, String)>[];
    final second = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${crash.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub2,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      preKeyCheckInterval: Duration.zero,
    );
    second.delegation.operator = OperatorAccess(staticOwners: {alice.id: 'A'});
    await second.onMessage(
      (m) async => seen.add((m.text, m.senderId)),
      allowSender: (id) => id == alice.id || id == bob.id,
      busy: const BusyPolicy(),
    );
    await until(() => seen.length == 2);
    expect(seen, [('from bob', bob.id), ('from alice', alice.id)]);
    await second.close();
    bot = first;
  });

  test('startup gate: recovered turns wait for the hub connection, however '
      'long it takes, and are answered after it', () async {
    support = SteerSupport.queue;
    api.groups[groupId] = [alice.id, bob.id, FakeApi.botId];
    bot = await startBot('${dir.path}/bot.store');
    api.groups[groupId] = [alice.id, bob.id, bot.deviceId];
    await send(alice, 'long task', group: groupId);
    await until(() => progressIds.isNotEmpty);
    await send(bob, 'from bob', group: groupId);
    await until(() => bot.runs.queued(groupId) == 1);
    // The ⏳ follows the durable write of the queue.
    await untilAsync(
      () async => (await transcript(alice)).any((l) => l.endsWith(':⏳')),
    );
    final crash = await Directory('${dir.path}/crash').create();
    for (final f in ['bot.store', 'bot.store.sqlite', 'bot.store.queue']) {
      await File('${dir.path}/$f').copy('${crash.path}/$f');
    }
    final hub2 = _SlowHub();
    final first = bot;
    final seen = <String>[];
    final second = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${crash.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub2,
      log: logs.add,
      sendRetryDelay: Duration.zero,
      preKeyCheckInterval: Duration.zero,
    );
    second.delegation.operator = OperatorAccess(staticOwners: {alice.id: 'A'});
    final listening = second.onMessage(
      (m) async {
        seen.add(m.text);
        await m.reply('answer: ${m.text}');
      },
      allowSender: (id) => id == alice.id || id == bob.id,
      busy: const BusyPolicy(),
    );
    // The queue is restored (the connect comes after it) and the handshake
    // hangs: with dispatch before the connection the turn ran now and its
    // reply attempts went into a hub that is not there.
    await hub2.starting.future;
    expect(second.runs.queued(groupId), 1);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(seen, isEmpty);
    expect(hub2.invocations, isEmpty);
    expect(hub2.refused, 0);

    hub2.connected.complete();
    await listening;
    await until(() => seen.length == 1);
    expect(seen, ['from bob']);
    await until(() => hub2.calls('SendReliableGroupFanout').isNotEmpty);
    expect(hub2.refused, 0, reason: 'nothing was sent into a closed hub');
    await second.close();
    bot = first;
  });

  test('a reply keeps its message id across a failed attempt and across a '
      'second run of the same turn; the next reply gets another', () async {
    Future<void> answering(BotMessage m) async {
      final run = m.beginRun(
        RunControl(support: SteerSupport.queue, cancel: () async {}),
      );
      runsByText[m.text] = run;
      try {
        await m.reply('first');
      } on StateError {
        // The bridge tries its answer once more.
        await m.reply('first, again');
      }
      await m.reply('second');
    }

    Future<CallTypeBot> process(String store, FakeHub h) async {
      final b = await CallTypeBot.start(
        apiBaseUrl: api.url,
        storePath: store,
        storeKeyBase64: testStoreKey,
        displayName: 'Builder',
        transportFactory: (_, _) => h,
        log: logs.add,
        sendRetryDelay: Duration.zero,
        preKeyCheckInterval: Duration.zero,
      );
      await b.onMessage(
        answering,
        allowSender: (id) => id == bob.id,
        busy: const BusyPolicy(),
      );
      return b;
    }

    List<String> replyIds(FakeHub h) => [
      for (final c in h.calls('SendReliableDirectFanout'))
        if (c[0] == bob.id) c[1] as String,
    ];

    bot = await process('${dir.path}/bot.store', hub);
    // The same store before the turn: what a process restarted after a
    // crash in the middle of the turn starts from.
    final crash = await Directory('${dir.path}/crash').create();
    for (final f in ['bot.store', 'bot.store.sqlite', 'bot.store.queue']) {
      final file = File('${dir.path}/$f');
      if (await file.exists()) await file.copy('${crash.path}/$f');
    }
    final m = await bob.messageTo(bot.deviceId, api.botBundle, 'question');

    // Every attempt of the first send fails after the hub got the call:
    // stored or not, the bot cannot know.
    hub.failures['SendReliableDirectFanout'] = [
      for (var i = 0; i < 3; i++) () => StateError('connection closed'),
    ];
    hub.deliver(m);
    await until(() => replyIds(hub).length == 5);
    final ids = replyIds(hub);
    expect(ids.sublist(0, 4).toSet(), hasLength(1), reason: 'one id, retried');
    expect(ids[4], isNot(ids[0]));
    expect(
      RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(ids[0]),
      isTrue,
      reason: 'a UUID the hub accepts',
    );
    expect(ids[0], isNot(contains(m['messageId'] as String)));
    // The uncertain attempt was settled by the accepted one.
    await runsByText['question']!.ended;
    expect(runsByText['question']!.sideEffects, BotRunSideEffects.some);

    // The turn runs again in a restarted process: the same ids, so the
    // relay and the receivers drop both answers as duplicates.
    final hub2 = FakeHub();
    final second = await process('${crash.path}/bot.store', hub2);
    addTearDown(second.close);
    hub2.deliver(m);
    await until(() => replyIds(hub2).length == 2);
    expect(replyIds(hub2), [ids[0], ids[4]]);
  });

  test('groups.create whose group was created and whose topic step then '
      'failed is a committed mutation: after a crash later in the turn the '
      'request is not run again (no second group)', () async {
    const request = 'make the ops group';
    final long = Completer<void>();
    final turn = Completer<void>();
    final failed = Completer<Object>();
    final created = <CallTypeBot>[];
    late CallTypeBot current;
    Future<void> creating(BotMessage m) async {
      final run = m.beginRun(
        RunControl(
          support: SteerSupport.queue,
          cancel: () async {
            for (final c in [long, turn]) {
              if (!c.isCompleted) c.complete();
            }
          },
        ),
      );
      runsByText[m.text] = run;
      if (m.text != request) return long.future;
      created.add(current);
      try {
        // What the agent API's `groups.create` does under the run's guard:
        // one request creates the group, the next step sets its topic.
        await run.mutating('groups.create', () async {
          final id = await current.createGroup(
            name: 'ops',
            memberIds: [alice.id],
          );
          await current.setGroupTopic(id, 'weekly sync');
        });
      } on Object catch (e) {
        if (!failed.isCompleted) failed.complete(e);
      }
      // The turn goes on (the model reads the error) and never ends here.
      await turn.future;
    }

    Future<CallTypeBot> process(String store, FakeHub h) async {
      final b = await CallTypeBot.start(
        apiBaseUrl: api.url,
        storePath: store,
        storeKeyBase64: testStoreKey,
        displayName: 'Builder',
        transportFactory: (_, _) => h,
        log: logs.add,
        sendRetryDelay: Duration.zero,
        preKeyCheckInterval: Duration.zero,
      );
      current = b;
      b.delegation.operator = OperatorAccess(
        staticOwners: {alice.id: 'CT-ALIC-0001'},
      );
      await b.onMessage(
        creating,
        allowSender: (id) => id == alice.id || id == bob.id,
        busy: const BusyPolicy(),
        runTimings: const RunTimings(
          killTimeout: Duration(milliseconds: 300),
          detachAfter: Duration(milliseconds: 300),
          coalesce: Duration.zero,
        ),
      );
      return b;
    }

    // The durable queue as it is on disk right now.
    Future<String> queueOnDisk(String store) async => jsonEncode(
      await RunQueueFile(
        await EncryptedFileStore.open(
          '$store.queue',
          Uint8List.fromList(
            Hmac(
              sha256,
              EncryptedFileStore.parseKey(testStoreKey),
            ).convert(utf8.encode('jay-bot-run-queue-v1')).bytes,
          ),
        ),
      ).read(),
    );

    api.groups[groupId] = [alice.id, bob.id, FakeApi.botId];
    bot = await process('${dir.path}/bot.store', hub);
    api.groups[groupId] = [alice.id, bob.id, bot.deviceId];
    // The request waits in the durable queue behind a running turn, so it
    // is a turn recovery knows about.
    await send(alice, 'long task', group: groupId);
    await until(() => runsByText.containsKey('long task'));
    await send(bob, request, group: groupId);
    await until(() => bot.runs.queued(groupId) == 1);
    // The group is created; the topic version request is refused.
    api.topicStatus = 403;
    long.complete();
    expect(await failed.future, isA<Exception>());
    expect(api.createdGroups, hasLength(1));
    final run = runsByText[request]!;
    // Committed, not uncertain: the refused topic request had no effect.
    expect(run.sideEffects, BotRunSideEffects.some);
    expect(run.inFlight, isNull);
    await untilAsync(() async {
      final disk = await queueOnDisk('${dir.path}/bot.store');
      // The in-flight marker is gone: only the commit record stands
      // between a crash and a second run.
      return disk.contains('"sideEffects":true') && !disk.contains('inFlight');
    });

    // The process dies in the middle of the turn; a new one starts from
    // the same files.
    final crash = await Directory('${dir.path}/crash').create();
    for (final f in ['bot.store', 'bot.store.sqlite', 'bot.store.queue']) {
      await File('${dir.path}/$f').copy('${crash.path}/$f');
    }
    await inbox(bob);
    final before = cache[bob]!.length;
    read.remove(bob);
    final first = bot;
    final hub2 = FakeHub();
    final second = await process('${crash.path}/bot.store', hub2);
    await untilAsync(() async => (await inbox(bob, hub2)).length > before);
    final said = [
      for (final p in (await inbox(bob, hub2)).skip(before))
        if (p['type'] != reactionType && p['type'] != botRunStateType)
          p['body'] as String,
    ];
    expect(said, [
      '${RunTexts.restartFailed} ${RunTexts.sideEffects}',
    ], reason: 'the sender is told, the turn is not replayed');
    expect(created, [first], reason: 'recovery did not run the turn again');
    expect(api.createdGroups, hasLength(1), reason: 'no second group');
    await second.close();
    bot = first;
    current = first;
    turn.complete();
  });

  test('flow: B without steer is queued at position 1, A steers, the owner '
      'revokes B while queued (dropped, reason), A stops', () async {
    support = SteerSupport.native;
    api.capabilities[bob.id] = ['runs1'];
    bot = await startBot('${dir.path}/bot.store');
    api.groups[groupId] = [alice.id, bob.id, bot.deviceId];
    await enrollOwner(bot.delegation, alice, 'CT-ALIC-0001');
    await applySignedList(bot.delegation, alice, [
      identityGrant(bob.id, {BotScope.chat}),
    ], version: 1);
    expect(bot.delegation.signed, isTrue);

    await send(alice, 'long task', group: groupId);
    await until(() => progressIds.isNotEmpty);
    final b1 = await send(bob, 'b1 please', group: groupId);
    await until(() => bot.runs.queued(groupId) == 1);
    await until(
      () => hub.calls('SendReliableMessage').any((c) => c[0] == bob.id),
    );
    await untilAsync(() async => (await latest(bob))?.results.length == 1);
    var bs = (await latest(bob))!;
    final mine = bs.results.single;
    expect(mine.messageId, b1);
    expect(mine.outcome, BotMessageOutcome.queued);
    expect(mine.position, 1);
    expect(bs.you.steer, isFalse);
    expect(bs.you.chat, isTrue);
    expect(bs.run!.initiator, alice.id);

    await send(alice, 'steer: shorter', group: groupId);
    await until(() => injected.length == 1);

    // The owner revokes B while B waits.
    await applySignedList(bot.delegation, alice, const [], version: 2);
    release('long task');
    await until(() => bot.runs.queued(groupId) == 0);
    await until(() => logs.any((l) => l.contains('ended: done')));
    // B's message never ran and B learns why.
    await untilAsync(
      () async =>
          (await latest(bob))!.results.last.outcome ==
          BotMessageOutcome.dropped,
    );
    bs = (await latest(bob))!;
    final dropped = bs.results.firstWhere((r) => r.messageId == b1);
    expect(dropped.outcome, BotMessageOutcome.dropped);
    expect(dropped.reason, BotRunReason.notAllowed);
    expect(handled, isNot(contains('b1 please')));

    // A stops her next run.
    await send(alice, 'long again', group: groupId);
    await until(() => progressIds['long again'] != null);
    await send(alice, '/stop', group: groupId);
    await runsByText['long again']!.ended;
    expect(runsByText['long again']!.outcome, BotRunOutcome.stopped);
  });

  test('an ask: that reads "/stop all" and carries a Stop button reference '
      'is a question: it waits for its own turn', () async {
    bot = await startBot('${dir.path}/bot.store');
    await send(alice, 'long task');
    await until(() => progressIds.isNotEmpty);
    final run = runsByText['long task']!;
    await send(
      alice,
      '/stop all',
      extra: {
        'ask': {
          'v': 1,
          'question': '/stop all',
          'count': 0,
          'truncated': false,
          'sources': <Object>[],
        },
        'action': {
          'messageId': progressIds['long task'],
          'id': 'run:stop:${run.id}',
        },
      },
    );
    await until(() => bot.runs.queued(alice.id) == 1);
    expect(run.phase, BotRunPhase.running, reason: 'not stopped');
    release('long task');
    await until(() => handled.contains('/stop all'));
    expect(run.outcome, BotRunOutcome.done);
  });

  test('a re-delivery of a turn that is still running is not acked; one '
      'lost with the previous process tells its sender', () async {
    bot = await startBot('${dir.path}/bot.store');
    final m = await alice.messageTo(bot.deviceId, api.botBundle, 'long task');
    final id = m['messageId'] as String;
    bool acked(FakeHub h) =>
        h.calls('AcknowledgeMessage').any((c) => c.contains(id));
    hub.deliver(m);
    await until(() => progressIds.isNotEmpty);
    // The relay delivers it again (a reconnect) while the turn runs. The
    // inbound queue is ordered, so bob's turn proves it was looked at.
    hub.deliver(m);
    await send(bob, 'hi');
    await until(() => handled.contains('hi'));
    expect(acked(hub), isFalse, reason: 'its only copy is in memory');

    // A second process on the same store stands in for the restart after
    // a crash: the id row says "turn, never finished".
    final hub2 = FakeHub();
    final bot2 = await startBot('${dir.path}/bot.store', transport: hub2);
    addTearDown(bot2.close);
    hub2.deliver(m);
    await until(() => acked(hub2));
    await until(() => hub2.calls('SendReliableDirectFanout').isNotEmpty);
    final notice = await alice.readPayload(
      bot.deviceId,
      (hub2.calls('SendReliableDirectFanout').last[3] as Map)[alice.id]
          as String,
    );
    expect(notice['body'], RunTexts.restartFailed);
    expect(handled.where((t) => t == 'long task'), hasLength(1));
    // Told once: the row is a plain duplicate from now on.
    final sends = hub2.calls('SendReliableDirectFanout').length;
    hub2.deliver(m);
    await until(
      () =>
          hub2
              .calls('AcknowledgeMessage')
              .where((c) => c.contains(id))
              .length ==
          2,
    );
    expect(hub2.calls('SendReliableDirectFanout').length, sends);

    release('long task');
    await until(() => acked(hub));
  });
}

/// A hub whose handshake hangs until [connected] completes; a call before
/// that fails like a send on a connection that is not up.
class _SlowHub extends FakeHub {
  final starting = Completer<void>();
  final connected = Completer<void>();
  var refused = 0;

  @override
  Future<void> start() async {
    if (!starting.isCompleted) starting.complete();
    await connected.future;
    return super.start();
  }

  @override
  Future<void> invoke(String method, [List<Object> args = const []]) {
    if (!isConnected) {
      refused++;
      throw StateError('not connected');
    }
    return super.invoke(method, args);
  }
}
