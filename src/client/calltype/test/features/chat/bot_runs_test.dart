import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/bot_commands.dart';
import 'package:calltype/features/chat/bot_runs.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype_core/messaging/agent_payload.dart';
import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/spaces/capabilities.dart' show capabilityRuns;
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

class _RetryHub extends FakeHubClient {
  _RetryHub(super.server, super.deviceId);

  bool offline = true;

  @override
  Future<void> sendDirectFanout(
    String recipientIdentityId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) async {
    if (offline) throw StateError('offline');
    await super.sendDirectFanout(
      recipientIdentityId,
      encryptedPayloads,
      messageId: messageId,
      silent: silent,
    );
  }
}

/// App state of bot runs (arch-steering-model.md 2.1, 2.3, 4): the run key
/// on outgoing messages, the busy state from the run state and from
/// reactions, queries on open and reconnect, and the inbox path.
void main() {
  const bot = '77f00000-0000-4000-8000-0000000000b0';
  const otherBot = '77f00000-0000-4000-8000-0000000000b1';
  const me = '8a1d0000-0000-4000-8000-00000000000a';
  const bob = '8a1d0000-0000-4000-8000-00000000000b';
  const groupId = '91aa0000-0000-4000-8000-0000000000c0';

  var clock = DateTime.utc(2026, 12, 9, 12);
  setUp(() => clock = DateTime.utc(2026, 12, 9, 12));

  BotRunState state({
    int seq = 1,
    String conversation = groupId,
    BotRunInfo? run,
    int queued = 0,
    List<BotRunResult> results = const [],
    BotRunRights you = const BotRunRights(
      chat: true,
      steer: false,
      stop: false,
      model: false,
    ),
    String from = bot,
  }) => BotRunState(
    bot: from,
    conversation: conversation,
    seq: seq,
    at: clock.millisecondsSinceEpoch,
    run: run,
    queued: queued,
    results: results,
    you: you,
  );

  BotRunInfo running({String initiator = bob, String id = 'r8fk2m1q'}) =>
      BotRunInfo(
        id: id,
        phase: BotRunPhase.running,
        initiator: initiator,
        startedAt: clock.millisecondsSinceEpoch,
        steer: SteerSupport.native,
      );

  group('BotRunStore', () {
    test('a run started by ANOTHER member: busy, my queued result, no stop '
        'without the right', () {
      final store = BotRunStore(now: () => clock);
      expect(
        store.apply(
          state(
            run: running(),
            queued: 1,
            results: const [
              BotRunResult(
                messageId: 'm1',
                outcome: BotMessageOutcome.queued,
                position: 1,
              ),
            ],
          ),
          senderIdentityId: bot,
        ),
        isTrue,
      );
      final busy = store.busyState(
        botId: bot,
        conversation: groupId,
        myIdentityId: me,
      );
      expect(busy.busy, isTrue);
      expect(busy.source, BotBusySource.state);
      expect(busy.initiatorIsMe, isFalse);
      expect(busy.canStop, isFalse);
      expect(busy.queuedCount, 1);
      expect(busy.runId, 'r8fk2m1q');
      expect(busy.myResults.single.position, 1);
      expect(busy.you!.steer, isFalse);
    });

    test('my own run can be stopped; the state works with reactions off '
        '(no reaction needed at all)', () {
      final store = BotRunStore(now: () => clock);
      store.apply(
        state(run: running(initiator: me)),
        senderIdentityId: bot,
      );
      final busy = store.busyState(
        botId: bot,
        conversation: groupId,
        myIdentityId: me,
        // A reaction-derived fallback saying idle is ignored: the state wins.
        fallback: busyFromReactions(botReactionsOnNewest: const {}),
      );
      expect(busy.busy, isTrue);
      expect(busy.canStop, isTrue);
      expect(busy.initiatorIsMe, isTrue);
    });

    test('only the highest seq counts; a state naming another bot is '
        'dropped (the sender is authoritative)', () {
      final store = BotRunStore(now: () => clock);
      store.apply(state(seq: 5, run: running()), senderIdentityId: bot);
      expect(store.apply(state(seq: 4), senderIdentityId: bot), isFalse);
      expect(
        store
            .busyState(botId: bot, conversation: groupId, myIdentityId: me)
            .busy,
        isTrue,
      );
      expect(
        store.apply(state(seq: 9, from: otherBot), senderIdentityId: bot),
        isFalse,
      );
      expect(store.knows(otherBot, groupId, null), isFalse);
      expect(store.apply(state(seq: 6), senderIdentityId: bot), isTrue);
      expect(
        store
            .busyState(botId: bot, conversation: groupId, myIdentityId: me)
            .busy,
        isFalse,
      );
    });

    test('a missed final state turns stale after 15 minutes: unknown, not '
        'busy, and a query is due', () {
      final store = BotRunStore(now: () => clock);
      store.apply(
        state(run: running(initiator: me)),
        senderIdentityId: bot,
      );
      store.noteQueried(bot, groupId, null);
      expect(store.queryDue(botId: bot, conversation: groupId), isFalse);
      clock = clock.add(const Duration(minutes: 16));
      final busy = store.busyState(
        botId: bot,
        conversation: groupId,
        myIdentityId: me,
      );
      expect(busy.stale, isTrue);
      expect(busy.busy, isFalse);
      expect(busy.canStop, isFalse);
      expect(store.queryDue(botId: bot, conversation: groupId), isTrue);
    });

    test('an ended run reports its outcome and is not busy', () {
      final store = BotRunStore(now: () => clock);
      store.apply(
        state(
          run: BotRunInfo(
            id: 'r8fk2m1q',
            phase: BotRunPhase.ended,
            initiator: me,
            startedAt: clock.millisecondsSinceEpoch,
            steer: SteerSupport.queue,
            outcome: BotRunOutcome.stopFailed,
            sideEffects: BotRunSideEffects.unknown,
          ),
        ),
        senderIdentityId: bot,
      );
      final busy = store.busyState(
        botId: bot,
        conversation: groupId,
        myIdentityId: me,
      );
      expect(busy.busy, isFalse);
      expect(busy.outcome, BotRunOutcome.stopFailed);
    });

    test('threads are separate keys', () {
      final store = BotRunStore(now: () => clock);
      store.apply(
        BotRunState(
          bot: bot,
          conversation: groupId,
          threadRoot: 'root-1',
          seq: 1,
          at: 1,
          run: running(),
          queued: 0,
          results: const [],
          you: const BotRunRights(
            chat: true,
            steer: true,
            stop: true,
            model: true,
          ),
        ),
        senderIdentityId: bot,
      );
      expect(
        store
            .busyState(
              botId: bot,
              conversation: groupId,
              threadRoot: 'root-1',
              myIdentityId: me,
            )
            .canStop,
        isTrue,
      );
      expect(
        store
            .busyState(botId: bot, conversation: groupId, myIdentityId: me)
            .busy,
        isFalse,
      );
    });
  });

  group('reaction fallback (older bot)', () {
    test('👀 or ⏳ without a final reaction is busy; a final one is not', () {
      expect(busyFromReactions(botReactionsOnNewest: {'👀'}).busy, isTrue);
      expect(busyFromReactions(botReactionsOnNewest: {'⏳'}).busy, isTrue);
      expect(
        busyFromReactions(botReactionsOnNewest: {'👀', '✅'}).busy,
        isFalse,
      );
      expect(busyFromReactions(botReactionsOnNewest: {'🛑'}).busy, isFalse);
      final approx = busyFromReactions(botReactionsOnNewest: {'🧭'});
      expect(approx.source, BotBusySource.reactions);
      expect(approx.queuedCount, isNull);
      expect(approx.you, isNull);
    });

    test('a visible Stop button is busy and names the run', () {
      final b = busyFromReactions(
        botReactionsOnNewest: const {},
        stopButtonRunId: runIdOfStopButton('run:stop:r8fk2m1q'),
      );
      expect(b.busy, isTrue);
      expect(b.runId, 'r8fk2m1q');
      expect(runIdOfStopButton('approve:x:y'), isNull);
      expect(runIdOfStopButton('run:stop:BAD!'), isNull);
    });
  });

  group('runKeyFor', () {
    const choice = RunRequest(bot: bot, model: 'opus');

    test('1:1 with the bot: attached; nothing chosen: not attached', () {
      expect(runKeyFor(run: choice, conversationId: bot, isGroup: false), {
        'v': 1,
        'bot': bot,
        'model': 'opus',
      });
      expect(
        runKeyFor(
          run: const RunRequest(bot: bot),
          conversationId: bot,
          isGroup: false,
        ),
        isNull,
      );
    });

    test('group: only when the bot is mentioned or replied to', () {
      expect(
        runKeyFor(run: choice, conversationId: groupId, isGroup: true),
        isNull,
      );
      expect(
        runKeyFor(
          run: choice,
          conversationId: groupId,
          isGroup: true,
          mentions: [bot.toUpperCase()],
        ),
        isNotNull,
      );
      expect(
        runKeyFor(
          run: choice,
          conversationId: groupId,
          isGroup: true,
          replyToSenderId: bot,
        ),
        isNotNull,
      );
      // Another bot of the groupId is mentioned: not this request's bot.
      expect(
        runKeyFor(
          run: choice,
          conversationId: groupId,
          isGroup: true,
          mentions: [otherBot],
        ),
        isNull,
      );
    });

    test('while busy a steer, an interrupt and /stop carry the known run id; '
        'a queue does not', () {
      const busy = BotBusyState(
        busy: true,
        source: BotBusySource.state,
        runId: 'r8fk2m1q',
      );
      expect(
        runKeyFor(
          run: const RunRequest(bot: bot, mode: RunMode.interrupt),
          conversationId: bot,
          isGroup: false,
          busy: busy,
        )!['runId'],
        'r8fk2m1q',
      );
      expect(
        runKeyFor(
          run: const RunRequest(bot: bot, model: 'opus'),
          conversationId: bot,
          isGroup: false,
          busy: busy,
        )!['runId'],
        'r8fk2m1q',
        reason: 'mode defaults to steer',
      );
      expect(
        runKeyFor(
          run: const RunRequest(bot: bot, mode: RunMode.queue),
          conversationId: bot,
          isGroup: false,
          busy: busy,
        )!.containsKey('runId'),
        isFalse,
      );
      expect(
        runKeyFor(
          run: const RunRequest(bot: bot),
          conversationId: bot,
          isGroup: false,
          busy: busy,
          isStopCommand: true,
        ),
        {'v': 1, 'bot': bot, 'runId': 'r8fk2m1q'},
      );
    });
  });

  group('BotRunQueries', () {
    test('open: queries only bots with runs1, the 1:1 maps to my identity; '
        'a reconnect asks again after the minimum interval', () async {
      final store = BotRunStore(now: () => clock);
      final sent = <(String, String, String)>[];
      final queries = BotRunQueries(
        store: store,
        capabilitiesOf: (id) async => id == bot ? {capabilityRuns} : {},
        send:
            ({
              required String deviceId,
              required String toIdentity,
              required String type,
              required String body,
            }) async => sent.add((deviceId, type, body)),
      );
      final stateConversation = runStateConversation(
        conversationId: bot,
        botId: bot,
        myIdentityId: me,
      );
      expect(stateConversation, me);
      final asked = await queries.query(
        [bot, otherBot],
        conversation: bot,
        stateConversation: stateConversation,
        force: true,
      );
      expect(asked, [bot]);
      expect(sent.single.$2, botRunQueryType);
      expect(BotRunQuery.decode(sent.single.$3)!.conversation, bot);
      // A second open right away does not hammer the bot.
      await queries.query(
        [bot],
        conversation: bot,
        stateConversation: me,
        force: true,
      );
      expect(sent, hasLength(1));
      clock = clock.add(const Duration(seconds: 20));
      await queries.query(
        [bot],
        conversation: bot,
        stateConversation: me,
        force: true,
      );
      expect(sent, hasLength(2));
    });
  });

  test('BotCommandsCache.menu: one request serves the run options and the '
      'commands', () async {
    final cache = BotCommandsCache(now: () => clock);
    var fetches = 0;
    final menu = await cache.menu(bot, (_) async {
      fetches++;
      return const BotMenu(
        commands: [BotCommand(command: 'stop', description: 'Stop')],
        run: BotRunOptions(
          models: [BotRunModel(id: 'opus', label: 'Opus')],
          steer: SteerSupport.native,
          stop: true,
        ),
      );
    });
    expect(menu.run!.models.single.id, 'opus');
    final commands = await cache.get(bot, (_) async {
      fetches++;
      return const [];
    });
    expect(commands.single.command, 'stop');
    expect(fetches, 1);
    expect((await cache.menu(otherBot, (_) => throw Exception())).run, isNull);
  });

  test('encrypted outbox keeps the original control across a retry', () async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final user = await TestDevice.create(me);
    final recipient = await TestDevice.create(bot);
    final server = FakeMultiDeviceServer()
      ..add(user)
      ..add(recipient);
    final api = FakeDeviceApi(server);
    final hub = _RetryHub(server, me);
    final directory = server.directoryFor(user);
    final inbox = MessageInboxService(
      database: user.db,
      sessionManager: user.sessions,
      incomingMessages: server.inboxes[me]!.stream,
      directory: () => directory,
      acknowledge: hub.acknowledgeMessage,
    )..start();
    final store = BotRunStore(now: () => clock);
    final chat = ChatController(
      database: user.db,
      signalRClient: hub,
      sessionManager: user.sessions,
      inbox: inbox,
      apiClient: api,
      conversationId: bot,
      directory: directory,
      botRuns: store,
    );
    final deliveries = StreamIterator(server.inboxes[bot]!.stream);
    addTearDown(() async {
      chat.dispose();
      await deliveries.cancel();
      await inbox.dispose();
      hub.dispose();
      await server.close();
      await user.close();
      await recipient.close();
    });
    await user.db
        .into(user.db.conversations)
        .insert(ConversationsCompanion.insert(id: bot, type: 'direct'));
    store.apply(
      state(
        conversation: me,
        run: running(initiator: me),
      ),
      senderIdentityId: bot,
    );
    Future<Map<String, dynamic>> received() async {
      expect(await deliveries.moveNext(), isTrue);
      final encrypted = deliveries.current['encryptedBody'] as String;
      return jsonDecode(
            await recipient.sessions.decryptMessage(
              me,
              utf8.decode(base64Decode(encrypted)),
            ),
          )
          as Map<String, dynamic>;
    }

    await chat.sendMessage(
      'Review this',
      run: const RunRequest(bot: bot, model: 'deep', effort: 'high'),
    );
    final pending = await user.db.select(user.db.messages).getSingle();
    store.apply(
      state(
        seq: 2,
        conversation: me,
        run: running(initiator: me, id: 'successor'),
      ),
      senderIdentityId: bot,
    );
    hub.offline = false;
    await chat.retryMessage(pending.id);
    final request = parseRunRequest((await received())[runKey])!;
    expect(request.model, 'deep');
    expect(request.effort, 'high');
    expect(request.runId, 'r8fk2m1q');

    await chat.sendMessage(
      '/stop',
      run: const RunRequest(bot: bot, runId: 'r8fk2m1q'),
    );
    final stop = await received();
    expect(stop['body'], '/stop');
    expect(parseRunRequest(stop[runKey])!.runId, 'r8fk2m1q');

    await chat.sendAction(
      Message(
        id: 'progress',
        conversationId: bot,
        senderId: bot,
        type: 'text',
        status: 'delivered',
        createdAt: clock,
        deleted: false,
        forwarded: false,
      ),
      const MessageButton(id: 'run:stop:r8fk2m1q', label: 'Stop'),
    );
    final action = (await received())['action'];
    expect(action, {'messageId': 'progress', 'id': 'run:stop:r8fk2m1q'});

    await chat.sendMessage('Use defaults');
    expect((await received()).containsKey(runKey), isFalse);
  });

  group('inbox', () {
    late TestDevice botDevice;
    late TestDevice receiver;
    late StreamController<Map<String, dynamic>> transport;
    late MessageInboxService inbox;
    late BotRunStore store;
    late List<String> acks;
    late List<Object> errors;

    setUp(() async {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      botDevice = await TestDevice.create(bot);
      receiver = await TestDevice.create(me);
      transport = StreamController<Map<String, dynamic>>();
      store = BotRunStore(now: () => clock);
      acks = [];
      errors = [];
      inbox = MessageInboxService(
        database: receiver.db,
        sessionManager: receiver.sessions,
        directory: () => receiver.directory,
        incomingMessages: transport.stream,
        acknowledge: (sender, id) async => acks.add(id),
        botRuns: store,
      );
      inbox.errors.listen(errors.add);
      inbox.start();
      await botDevice.sessions.initiateSession(
        receiver.id,
        await receiver.keyBundle(),
      );
    });

    tearDown(() async {
      await inbox.dispose();
      await transport.close();
      await botDevice.close();
      await receiver.close();
    });

    Future<void> deliver(String id, String type, String body) async {
      final envelope = await botDevice.sessions.encryptMessage(
        receiver.id,
        jsonEncode({
          'v': 1,
          'id': id,
          'groupId': null,
          'type': type,
          'body': body,
          'to': me,
        }),
      );
      transport.add({
        'messageId': id,
        'senderId': botDevice.id,
        'encryptedBody': base64Encode(utf8.encode(envelope)),
        'groupId': null,
      });
      await Future<void>.delayed(Duration.zero);
      await MessageProcessingQueue.forDatabase(receiver.db).run(() async {});
    }

    test('a run state is a control message: no row, no unread, applied, '
        'acked; a redelivery is acked again', () async {
      await deliver(
        'rs-1',
        botRunStateType,
        state(
          conversation: me,
          run: running(initiator: me),
        ).encode(),
      );
      expect(await receiver.db.select(receiver.db.messages).get(), isEmpty);
      expect(
        await receiver.db.select(receiver.db.conversations).get(),
        isEmpty,
      );
      expect(acks, ['rs-1']);
      expect(errors, isEmpty);
      expect(
        store.busyState(botId: bot, conversation: me, myIdentityId: me).canStop,
        isTrue,
      );
      // A query reaching the app is acked and ignored; a broken state too.
      await deliver('rq-1', botRunQueryType, '{"v":1}');
      await deliver('rs-2', botRunStateType, 'not json');
      expect(acks, ['rs-1', 'rq-1', 'rs-2']);
      expect(errors, isEmpty);
      expect(await receiver.db.select(receiver.db.messages).get(), isEmpty);
    });
  });
}
