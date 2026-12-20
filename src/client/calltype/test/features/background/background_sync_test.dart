// Background message sync (spec 2026-12-19-background-sync) with fakes: a
// fake server queue, the REAL inbox and sessions of two test devices, the
// real NotificationService on a fake notifier.
import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/background/background_sync.dart';
import 'package:calltype/features/background/headless_notifications.dart';
import 'package:calltype/features/background/ui_push_sync.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat/reactions.dart';
import 'package:calltype/features/contacts/contact_sync.dart';
import 'package:calltype/features/mute/mute_controller.dart';
import 'package:calltype/features/threads/thread_store.dart';
import 'package:calltype_core/messaging/chat_deleted.dart';
import 'package:calltype/features/notifications/notification_content.dart';
import 'package:calltype/features/notifications/notification_directory.dart';
import 'package:calltype/features/notifications/notification_service.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/messaging/read_state.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:dio/dio.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';
import '../notifications/fake_notifications.dart';

/// The server's queue for one device: pages by cursor, drops what was
/// acknowledged, never returns anything twice within one cursor walk.
class FakeQueue {
  final rows = <Map<String, dynamic>>[];
  final acked = <String>[];
  var pageSize = 50;
  var fetches = 0;
  var _next = 1;

  /// Acknowledgements get lost (the process died after the commit).
  var loseAcks = false;

  void add(Map<String, dynamic> delivery) =>
      rows.add({...delivery, 'cursor': '${_next++}'});

  Future<PendingMessagesPage> fetch(String? after) async {
    fetches++;
    final from = int.parse(after ?? '0');
    final pending = [
      for (final r in rows)
        if (int.parse(r['cursor'] as String) > from) r,
    ];
    return PendingMessagesPage(
      messages: pending.take(pageSize).toList(),
      more: pending.length > pageSize,
    );
  }

  Future<void> ack(List<MessageAck> items) async {
    if (loseAcks) throw StateError('connection lost');
    for (final item in items) {
      acked.add(item.messageId);
      rows.removeWhere((r) => r['messageId'] == item.messageId);
    }
  }

  List<String> get pendingIds => [
    for (final r in rows) r['messageId'] as String,
  ];
}

/// Treats every sender as another device of OUR identity (own-device
/// control messages), without building signed device lists.
class OwnDeviceDirectory extends DeviceDirectory {
  OwnDeviceDirectory(TestDevice device)
    : super(
        database: device.db,
        apiClient: NoDeviceListsApi(),
        selfDeviceId: device.id,
        selfSigningKey: () async =>
            (await device.keys.getSignedIdentityBundle())['signingKey']!,
        selfIdentityKey: device.keys.getPublicIdentityKey,
      );

  @override
  Future<InboundRoute> routeInbound({
    required String senderDeviceId,
    String? groupId,
    String? to,
  }) async => InboundRoute(
    conversationId: to ?? senderDeviceId,
    senderIdentityId: selfIdentityId,
    own: true,
  );
}

void main() {
  late TestDevice alice;
  late TestDevice bob;
  late MessageInboxService inbox;
  late FakeQueue queue;
  late FakeNotifier notifier;
  late MemoryPrefs prefs;
  late Map<String, MuteSetting> mutes;
  var pinSet = false;
  var nextId = 0;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    alice = await TestDevice.create('alice');
    bob = await TestDevice.create('bob');
    queue = FakeQueue();
    notifier = FakeNotifier();
    prefs = MemoryPrefs();
    mutes = {};
    pinSet = false;
    inbox = MessageInboxService(
      database: bob.db,
      sessionManager: bob.sessions,
      directory: () => bob.directory,
      incomingMessages: const Stream.empty(),
      apiClient: NoDeviceListsApi(),
    );
    await alice.sessions.initiateSession(bob.id, await bob.keyBundle());
  });
  tearDown(() async {
    await inbox.dispose();
    await alice.close();
    await bob.close();
  });

  Future<Map<String, dynamic>> delivery(
    String body, {
    String type = 'text',
    String? id,
  }) async {
    id ??= 'message-${nextId++}';
    final envelope = await alice.sessions.encryptMessage(
      bob.id,
      jsonEncode({
        'v': 1,
        'id': id,
        'body': body,
        'groupId': null,
        'type': type,
      }),
    );
    return {
      'messageId': id,
      'senderId': alice.id,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
      'groupId': null,
    };
  }

  /// One run the way the Android background isolate composes it.
  Future<BackgroundSyncResult> run({
    String? pushed,
    bool mutesKnown = true,
    DateTime Function()? clock,
    bool Function()? yieldRequested,
    MessageInboxService? through,
    Future<PendingMessagesPage> Function(String?)? fetch,
    NotificationPrefsStore? settings,
    NotificationDirectory? names,
    Duration budget = const Duration(seconds: 10),
    Duration reserve = const Duration(seconds: 2),
  }) async {
    final recording = RecordingNotifier(notifier);
    final service = NotificationService(
      notifier: recording,
      prefs: settings ?? prefs,
      strings: () => l10nEn,
      directory:
          names ??
          AppNotificationDirectory.headless(
            database: bob.db,
            directory: bob.directory,
          ),
      currentPath: () => null,
      appFocused: () => false,
      openRoute: (_) {},
      muteOf: (id) => (mutes[id.toLowerCase()] ?? MuteSetting.off)
          .effectiveMode(DateTime.now()),
      contentLocked: () async => pinSet,
    );
    await service.prepareForBackground();
    final target = through ?? inbox;
    return BackgroundSync(
      fetch: fetch ?? queue.fetch,
      process: (d, ack) => target.process(d, acknowledge: ack),
      acknowledge: queue.ack,
      notifications: HeadlessNotifications(
        service: service,
        notifier: recording,
        threadDecisionOf: target.threadDecisionOf,
        mutesKnown: mutesKnown,
        pushed: {?pushed},
        readElsewhere: target.readElsewhere,
        threadsReadElsewhere: target.threadsReadElsewhere,
        previewsDeleted: target.previewsDeleted,
      ),
      clock: clock,
      yieldRequested: yieldRequested,
    ).run(budget: budget, reserve: reserve);
  }

  Future<List<String?>> bodies() async => [
    for (final m in await bob.db.select(bob.db.messages).get()) m.body,
  ];

  const threadRoot = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';

  /// Bob's own reply in a thread of the chat with alice, the thread set to
  /// [notify], and alice's reaction to it waiting in the queue.
  Future<void> reactionToMyThreadReply(String notify) async {
    final sent = DateTime.now().subtract(const Duration(minutes: 5));
    await bob.db
        .into(bob.db.conversations)
        .insert(ConversationsCompanion.insert(id: alice.id, type: 'direct'));
    await bob.db
        .into(bob.db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'my-reply',
            conversationId: alice.id,
            senderId: bob.directory.selfIdentityId,
            body: const Value('my secret reply'),
            createdAt: sent,
            threadRootId: const Value(threadRoot),
          ),
        );
    await ensureThreadRow(
      bob.db,
      alice.id,
      threadRoot,
      createdAt: sent,
      start: true,
    );
    await bob.db
        .update(bob.db.threads)
        .write(
          ThreadsCompanion(
            notify: Value(notify),
            participating: const Value(true),
          ),
        );
    queue.add(
      await delivery(
        ReactionPayload(targetId: 'my-reply', emoji: '👍').encode(),
        type: 'reaction',
      ),
    );
  }

  test('fetches, stores, acknowledges after the commit and replaces the '
      'generic notification with sender text', () async {
    final first = await delivery('hello');
    queue.add(first);

    final result = await run(pushed: alice.id);

    expect(result.end, BackgroundSyncEnd.complete);
    expect(result.stored, 1);
    expect(await bodies(), ['hello']);
    expect(queue.acked, [first['messageId']]);
    expect(queue.pendingIds, isEmpty);
    expect(notifier.shown.single.body, 'hello');
    expect(
      notifier.shown.single.silent,
      isTrue,
      reason: 'the generic notification already made the sound',
    );
    expect(notifier.shown.single.target!.conversationId, alice.id);
    expect(notifier.serverPushCancelled, contains(alice.id));
  });

  test('crash mid-batch: lost acknowledgements mean a redelivery that '
      'stores nothing twice and leaves the session usable', () async {
    for (final body in ['one', 'two', 'three']) {
      queue.add(await delivery(body));
    }
    queue.loseAcks = true;
    final died = await run(pushed: alice.id);
    expect(died.stored, 3);
    expect(queue.pendingIds, hasLength(3), reason: 'nothing was acknowledged');

    // The next wake: a fresh inbox object on the same database, like a
    // new process.
    queue.loseAcks = false;
    final fresh = MessageInboxService(
      database: bob.db,
      sessionManager: bob.sessions,
      directory: () => bob.directory,
      incomingMessages: const Stream.empty(),
      apiClient: NoDeviceListsApi(),
    );
    addTearDown(fresh.dispose);
    notifier.serverPushCancelled.clear();
    final again = await run(pushed: alice.id, through: fresh);

    expect(again.end, BackgroundSyncEnd.complete);
    // Review 3 of 1.8.0: the run that committed these may have died
    // before it notified. A redelivery is no proof that the user saw
    // more than the generic notification, so that one stays.
    expect(notifier.serverPushCancelled, isEmpty);
    expect(again.stored, 0, reason: 'known rows are only acknowledged');
    expect(await bodies(), ['one', 'two', 'three']);
    expect(
      (await bob.db.select(bob.db.conversations).get()).single.unreadCount,
      3,
    );
    expect(queue.pendingIds, isEmpty);
    expect(notifier.shown, hasLength(3), reason: 'no second notification');
    // The ratchet did not step twice: the next message still decrypts.
    queue.add(await delivery('four'));
    expect((await run(through: fresh)).stored, 1);
    expect(await bodies(), contains('four'));
  });

  test('a message that keeps failing does not loop, later ones are stored '
      'and the generic notification stays', () async {
    queue.pageSize = 1;
    queue.add({
      'messageId': 'broken',
      'senderId': alice.id,
      'encryptedBody': base64Encode(utf8.encode('{"not":"an envelope"}')),
      'groupId': null,
    });
    final second = await delivery('second');
    final third = await delivery('third');
    queue
      ..add(second)
      ..add(third);

    final result = await run(pushed: 'another-chat');

    expect(result.end, BackgroundSyncEnd.incomplete);
    expect(result.failed, 1);
    expect(await bodies(), ['second', 'third']);
    expect(queue.acked, [second['messageId'], third['messageId']]);
    expect(queue.pendingIds, ['broken'], reason: 'stays queued, never acked');
    expect(queue.fetches, 3, reason: 'one walk over the queue, no loop');
    expect(notifier.serverPushCancelled, isNot(contains('another-chat')));
  });

  test('budget expiry stops between messages; the rest stays queued and '
      'the generic notification stays', () async {
    for (var i = 0; i < 5; i++) {
      queue.add(await delivery('m$i'));
    }
    // Every look at the clock costs two seconds: the deadline (10 s
    // minus the 2 s reserve) passes while the second message waits.
    var now = DateTime.utc(2026, 12, 19, 12);
    var looks = 0;
    DateTime clock() =>
        looks++ == 0 ? now : now = now.add(const Duration(seconds: 2));
    // First look sets the deadline; one before the fetch and one for its
    // time limit; one per message.
    final result = await run(pushed: 'another-chat', clock: clock);

    expect(result.end, BackgroundSyncEnd.incomplete);
    expect(await bodies(), ['m0']);
    expect(queue.acked, hasLength(1), reason: 'what was stored is acked');
    expect(queue.pendingIds, hasLength(4));
    expect(notifier.serverPushCancelled, isNot(contains('another-chat')));
  });

  // Review 3 of 1.8.0: the budget was only looked at BEFORE a message.
  test('the last message uses up the budget (its acknowledgement): the '
      'run is not complete and the generic notification stays', () async {
    queue.add(await delivery('late'));
    final start = DateTime.utc(2026, 12, 19, 12);
    // Eleven seconds pass while the acknowledgement is on its way.
    DateTime clock() =>
        queue.acked.isEmpty ? start : start.add(const Duration(seconds: 11));

    final result = await run(pushed: alice.id, clock: clock);

    expect(result.end, BackgroundSyncEnd.incomplete);
    expect(result.stored, 1);
    expect(queue.pendingIds, isEmpty);
    expect(notifier.shown.single.body, 'late');
    expect(notifier.serverPushCancelled, isEmpty);
  });

  test('a notification that does not finish within the budget (a slow '
      'lookup) is not waited for past it, and nothing is withdrawn', () async {
    queue.add(await delivery('slow'));
    final start = DateTime.utc(2026, 12, 19, 12);
    final names = _SlowDirectory();
    // The budget is over as soon as the lookup has begun.
    DateTime clock() =>
        names.asked ? start.add(const Duration(seconds: 11)) : start;

    final result = await run(pushed: alice.id, clock: clock, names: names);

    expect(result.end, BackgroundSyncEnd.incomplete);
    expect(await bodies(), ['slow']);
    expect(queue.pendingIds, isEmpty, reason: 'stored, so acknowledged');
    expect(notifier.serverPushCancelled, isEmpty);
  });

  // Review 4 of 1.8.0: the per-message wait gave up at the deadline, and
  // the end of the run then waited for the same lookup without limit.
  test('a lookup that never answers cannot hold the end of the run: it '
      'returns at the deadline and withdraws nothing', () async {
    queue.add(await delivery('stuck'));
    final watch = Stopwatch()..start();

    // Real time: the limits under test are real time too.
    final result = await run(
      pushed: alice.id,
      names: _SlowDirectory(never: true),
      budget: const Duration(seconds: 3),
      reserve: const Duration(seconds: 1),
    );

    // The budget, then the minimum wait and the settle grace (500 ms
    // each); without the limit this never returned.
    expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
    expect(result.end, BackgroundSyncEnd.incomplete);
    expect(await bodies(), ['stuck']);
    expect(notifier.serverPushCancelled, isEmpty);
    expect(notifier.shown, isEmpty);
  });

  test(
    'a starting app (yield) stops the run after the message in hand',
    () async {
      queue
        ..add(await delivery('a'))
        ..add(await delivery('b'));
      var asked = 0;
      // Asked before the fetch, before message a, before message b.
      final result = await run(yieldRequested: () => ++asked > 2);

      expect(result.end, BackgroundSyncEnd.incomplete);
      expect(await bodies(), ['a']);
      expect(queue.pendingIds, hasLength(1));
    },
  );

  test('an old server (404) switches the sync off: nothing written, '
      'nothing withdrawn', () async {
    final result = await run(
      pushed: alice.id,
      fetch: (_) async => throw DioException(
        requestOptions: RequestOptions(path: '/messages/pending'),
        response: Response(
          requestOptions: RequestOptions(path: '/messages/pending'),
          statusCode: 404,
        ),
      ),
    );

    expect(result.end, BackgroundSyncEnd.unsupported);
    expect(await bodies(), isEmpty);
    expect(notifier.shown, isEmpty);
    expect(notifier.serverPushCancelled, isEmpty);
  });

  test('a page fetch that does not answer is cut at the deadline', () async {
    // Real time: the request's own timeout knows nothing of the budget.
    final watch = Stopwatch()..start();
    final result = await BackgroundSync(
      fetch: (_) => Completer<PendingMessagesPage>().future,
      process: (d, ack) => inbox.process(d, acknowledge: ack),
      acknowledge: queue.ack,
    ).run(budget: const Duration(milliseconds: 600));

    expect(result.end, BackgroundSyncEnd.incomplete);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('an acknowledgement that does not answer cannot hold the run past '
      'its budget; the message is redelivered and recognised', () async {
    queue.add(await delivery('slow ack'));
    final result = await BackgroundSync(
      fetch: queue.fetch,
      process: (d, ack) => inbox.process(d, acknowledge: ack),
      acknowledge: (_) => Completer<void>().future,
    ).run(budget: const Duration(milliseconds: 600));

    expect(result.stored, 1);
    expect(queue.pendingIds, hasLength(1));
    expect((await run()).stored, 0);
    expect(await bodies(), ['slow ack']);
    expect(queue.pendingIds, isEmpty);
  });

  group('a wake during a run (CoalescedWakes)', () {
    test('gets one more run after the running one, with its own data; '
        'every caller completes with the last run', () async {
      final runs = <String>[];
      final gates = <Completer<void>>[];
      final wakes = CoalescedWakes<String, int>((data) async {
        runs.add(data);
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
        return runs.length;
      });

      final first = wakes.wake('a');
      final second = wakes.wake('b');
      final third = wakes.wake('c');
      await pumpEventQueue();
      expect(runs, ['a'], reason: 'one run at a time');
      gates[0].complete();
      await pumpEventQueue();
      expect(runs, ['a', 'c'], reason: 'ONE follow-up, the latest wake');
      expect(wakes.running, isTrue);
      gates[1].complete();
      expect(await Future.wait([first, second, third]), [2, 2, 2]);
      expect(wakes.running, isFalse);

      // Nothing pending is carried into a later, unrelated wake.
      final later = wakes.wake('d');
      await pumpEventQueue();
      gates[2].complete();
      expect(await later, 3);
      expect(runs, ['a', 'c', 'd']);
    });
  });

  test('wakes for several chats during one run: the follow-up run names '
      'them all, not only the last', () async {
    final runs = <Map<String, String>>[];
    final gate = Completer<void>();
    final wakes = CoalescedWakes<Map<String, String>, void>((push) async {
      runs.add(push);
      if (runs.length == 1) await gate.future;
    }, merge: mergePushes);

    final all = [
      wakes.wake({'type': 'message', 'conversationId': 'a'}),
      wakes.wake({'type': 'message', 'conversationId': 'b'}),
      wakes.wake({'type': 'group_message', 'conversationId': 'c'}),
      // A push whose data named no chat adds none and loses none.
      wakes.wake({'type': 'message'}),
    ];
    gate.complete();
    await Future.wait(all);

    expect(runs, hasLength(2));
    expect(pushedConversations(runs[0]), {'a'});
    expect(pushedConversations(runs[1]), {'b', 'c'});
    expect(pushedConversations(const {}), isEmpty);
  });

  group('notification rules', () {
    test('an older message shown and a newer one of the same chat that '
        'failed: the generic notification of that chat stays', () async {
      queue.add(await delivery('older'));
      queue.add({
        'messageId': 'broken',
        'senderId': alice.id,
        'encryptedBody': base64Encode(utf8.encode('{"not":"an envelope"}')),
        'groupId': null,
      });

      final result = await run(pushed: alice.id);

      expect(result.end, BackgroundSyncEnd.incomplete);
      expect(notifier.shown.single.body, 'older');
      expect(
        notifier.serverPushCancelled,
        isEmpty,
        reason: 'it is the only alert for the message that failed',
      );
    });

    test('out of budget after the first message: shown, and the generic '
        'notification stays for the rest', () async {
      queue
        ..add(await delivery('first'))
        ..add(await delivery('second'));
      var now = DateTime.utc(2026, 12, 19, 12);
      var looks = 0;
      DateTime clock() =>
          looks++ == 0 ? now : now = now.add(const Duration(seconds: 2));

      final result = await run(pushed: alice.id, clock: clock);

      expect(result.end, BackgroundSyncEnd.incomplete);
      expect(notifier.shown.single.body, 'first');
      expect(notifier.serverPushCancelled, isEmpty);
    });

    // Acceptance scenario 15 (docs/acceptance/background-sync.md).
    test('read on another device: the run that takes the control removes '
        'the notification before it ends', () async {
      queue.add(await delivery('hello'));
      await run(pushed: alice.id);
      expect(notifier.shown.single.body, 'hello');
      expect(notifier.cancelled, isEmpty);
      notifier.serverPushCancelled.clear();

      // The next push wake brings only the own device's read state.
      final own = MessageInboxService(
        database: bob.db,
        sessionManager: bob.sessions,
        directory: () => OwnDeviceDirectory(bob),
        incomingMessages: const Stream.empty(),
        apiClient: NoDeviceListsApi(),
      );
      addTearDown(own.dispose);
      final read = await delivery(
        ReadStatePayload(
          conversationId: alice.id,
          readUpTo: DateTime.now()
              .add(const Duration(minutes: 1))
              .millisecondsSinceEpoch,
        ).encode(),
        type: readStateType,
      );
      queue.add(read);

      final result = await run(through: own);

      expect(result.end, BackgroundSyncEnd.complete);
      expect(queue.acked, contains(read['messageId']));
      // Already done when the run returns: the isolate ends right after.
      expect(notifier.cancelledLocal.map((t) => t.conversationId).toSet(), {
        alice.id,
      });
      // The generic one only at the end of the complete run.
      expect(notifier.cancelled, isEmpty);
      expect(notifier.serverPushCancelled, [alice.id]);
      expect(notifier.shown, hasLength(1), reason: 'nothing new shown');
    });

    // Review 5 of 1.8.0: a reaction follows the thread of its target.
    test('a reaction to my reply in a muted thread: nothing with a name '
        'or the quoted text', () async {
      await reactionToMyThreadReply('none');

      final result = await run(pushed: alice.id);

      expect(result.end, BackgroundSyncEnd.complete);
      expect(await bob.db.select(bob.db.messageReactions).get(), hasLength(1));
      expect(notifier.shown, isEmpty);
    });

    test('a reaction to my reply in a followed thread: shown under the '
        'thread, which a tap opens', () async {
      await reactionToMyThreadReply('default');

      final result = await run(pushed: alice.id);

      expect(result.end, BackgroundSyncEnd.complete);
      final n = notifier.shown.single;
      expect(n.body, contains('my secret reply'));
      expect(
        n.target,
        NotificationTarget(
          NotificationKind.groupMessage,
          alice.id,
          threadRoot: threadRoot,
        ),
      );
    });

    // Review 3 of 1.8.0: a thread notification has its own tag.
    test('a thread read, or the chat deleted, on another device: the '
        'thread notification goes too', () async {
      const group = '11111111-2222-4333-8444-555555555555';
      const root = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
      final sent = DateTime.now().subtract(const Duration(minutes: 5));
      await bob.db
          .into(bob.db.conversations)
          .insert(ConversationsCompanion.insert(id: group, type: 'group'));
      for (final id in ['reply-1', 'reply-2']) {
        await bob.db
            .into(bob.db.messages)
            .insert(
              MessagesCompanion.insert(
                id: id,
                conversationId: group,
                senderId: alice.id,
                body: const Value('in the thread'),
                createdAt: sent,
                threadRootId: const Value(root),
              ),
            );
      }
      await ensureThreadRow(bob.db, group, root, createdAt: sent, start: true);
      await (bob.db.update(bob.db.threads)).write(
        const ThreadsCompanion(
          unreadCount: Value(2),
          participating: Value(true),
        ),
      );
      final own = MessageInboxService(
        database: bob.db,
        sessionManager: bob.sessions,
        directory: () => OwnDeviceDirectory(bob),
        incomingMessages: const Stream.empty(),
        apiClient: NoDeviceListsApi(),
      );
      addTearDown(own.dispose);
      const thread = NotificationTarget(
        NotificationKind.groupMessage,
        group,
        threadRoot: root,
      );

      queue.add(
        await delivery(
          ReadStatePayload(
            conversationId: group,
            readUpTo: DateTime.now().millisecondsSinceEpoch,
            threadRoot: root,
          ).encode(),
          type: readStateType,
        ),
      );
      expect((await run(through: own)).end, BackgroundSyncEnd.complete);
      expect(notifier.cancelled.map((t) => t.tag), [thread.tag]);

      notifier.cancelled.clear();
      queue.add(
        await delivery(
          ChatDeletedPayload(
            conversationId: group,
            deletedAt: DateTime.now().millisecondsSinceEpoch,
          ).encode(),
          type: chatDeletedType,
        ),
      );
      expect((await run(through: own)).end, BackgroundSyncEnd.complete);
      expect(await bob.db.select(bob.db.messages).get(), isEmpty);
      expect(
        {
          ...notifier.cancelled.map((t) => t.tag),
          ...notifier.cancelledLocal.map((t) => t.tag),
        },
        {group, thread.tag},
      );
    });

    // Review 4 of 1.8.0: the read state of an OLDER message cancelled the
    // generic notification at once; the newer message behind it failed.
    test('a read control followed by a message that fails: only the '
        'local notification goes, the generic one stays', () async {
      final own = MessageInboxService(
        database: bob.db,
        sessionManager: bob.sessions,
        directory: () => OwnDeviceDirectory(bob),
        incomingMessages: const Stream.empty(),
        apiClient: NoDeviceListsApi(),
      );
      addTearDown(own.dispose);
      await bob.db
          .into(bob.db.conversations)
          .insert(
            ConversationsCompanion.insert(
              id: alice.id,
              type: 'direct',
              unreadCount: const Value(1),
            ),
            mode: InsertMode.insertOrIgnore,
          );
      queue.add(
        await delivery(
          ReadStatePayload(
            conversationId: alice.id,
            readUpTo: DateTime.now().millisecondsSinceEpoch,
          ).encode(),
          type: readStateType,
        ),
      );
      queue.add({
        'messageId': 'broken',
        'senderId': alice.id,
        'encryptedBody': base64Encode(utf8.encode('{"not":"an envelope"}')),
        'groupId': null,
      });

      final result = await run(through: own, pushed: alice.id);

      expect(result.end, BackgroundSyncEnd.incomplete);
      expect(notifier.cancelledLocal.map((t) => t.conversationId).toSet(), {
        alice.id,
      });
      expect(notifier.cancelled, isEmpty);
      expect(
        notifier.serverPushCancelled,
        isEmpty,
        reason: 'the only alert for the message that failed',
      );
    });

    // Review 4 of 1.8.0: the tombstone was stored, the text stayed in the
    // notification an earlier run had shown.
    test('deleted for everyone: the notification that shows the message '
        'goes; one that shows a newer message stays', () async {
      queue
        ..add(await delivery('first', id: 'first'))
        ..add(await delivery('secret', id: 'secret'));
      await run(pushed: alice.id);
      expect(notifier.shown.last.body, 'secret');

      // A later wake: the older one is deleted. The notification shows
      // the newer message, so it stays.
      queue.add(await delivery('first', type: 'delete'));
      expect((await run(pushed: alice.id)).end, BackgroundSyncEnd.complete);
      expect(notifier.cancelledLocal, isEmpty);

      // Now the one on screen.
      queue.add(await delivery('secret', type: 'delete'));
      expect((await run(pushed: alice.id)).end, BackgroundSyncEnd.complete);
      expect(notifier.cancelledLocal.map((t) => t.conversationId).toSet(), {
        alice.id,
      });
      expect(await bodies(), everyElement(isNot('secret')));
      expect(notifier.shown, hasLength(2), reason: 'nothing new shown');
    });

    // Review 4 of 1.8.0, acceptance scenario 2: somebody met in a group
    // who is no contact.
    test(
      'a sender who is no contact is named from the server profile',
      () async {
        queue.add(await delivery('hi there'));
        final asked = <String>[];

        await run(
          pushed: alice.id,
          names: AppNotificationDirectory.headless(
            database: bob.db,
            directory: bob.directory,
            remoteProfile: (id) async {
              asked.add(id);
              return remoteProfileOf({
                'isBot': false,
                'displayName': 'Alice A.',
                'userHandle': 'CT-ALIC-0001',
              });
            },
          ),
        );

        expect(asked, isNotEmpty);
        final shown = notifier.shown.single;
        expect('${shown.title} ${shown.body}', contains('Alice A.'));
        expect(shown.body, contains('hi there'));
      },
    );

    test('a notification the service could not build (a failed lookup) '
        'keeps the generic one', () async {
      queue.add(await delivery('unnamed'));

      final result = await run(pushed: alice.id, names: _BrokenDirectory());

      expect(result.end, BackgroundSyncEnd.complete);
      expect(await bodies(), ['unnamed']);
      expect(notifier.shown, isEmpty);
      expect(notifier.serverPushCancelled, isEmpty);
    });

    test('unreadable settings (secret store throws): no text, no name, '
        'and the generic notification stays, also with a PIN check that '
        'works', () async {
      prefs.values['ct_notifications_previews'] = 'false';
      queue.add(await delivery('private text'));

      final result = await run(pushed: alice.id, settings: _BrokenPrefs());

      expect(result.end, BackgroundSyncEnd.complete);
      expect(await bodies(), ['private text']);
      expect(notifier.shown, isEmpty);
      expect(notifier.serverPushCancelled, isEmpty);
    });

    test('the running app with unreadable settings shows no preview', () async {
      final service = NotificationService(
        notifier: notifier,
        prefs: _BrokenPrefs(),
        strings: () => l10nEn,
        directory: FakeDirectory(),
        currentPath: () => null,
        appFocused: () => false,
        openRoute: (_) {},
        muteOf: (_) => MuteMode.off,
      );
      addTearDown(service.dispose);
      await service.start();
      expect(service.previews, isFalse);
    });

    test('a muted chat is stored silently; the pushed chat with nothing '
        'to show loses its generic notification', () async {
      mutes[alice.id] = const MuteSetting(mode: MuteMode.all);
      queue.add(await delivery('quiet'));

      final result = await run(pushed: 'pushed-chat');

      expect(result.end, BackgroundSyncEnd.complete);
      expect(await bodies(), ['quiet']);
      expect(notifier.shown, isEmpty);
      expect(notifier.serverPushCancelled, ['pushed-chat']);
    });

    test('an expired mute notifies again', () async {
      mutes[alice.id] = MuteSetting(
        mode: MuteMode.all,
        until: DateTime.now().subtract(const Duration(minutes: 1)),
      );
      queue.add(await delivery('back'));
      await run(pushed: alice.id);
      expect(notifier.shown.single.body, 'back');
    });

    test('mutes unknown: no notification with content and the generic one '
        'stays, although everything was stored', () async {
      queue.add(await delivery('maybe muted'));

      final result = await run(pushed: alice.id, mutesKnown: false);

      expect(result.end, BackgroundSyncEnd.complete);
      expect(await bodies(), ['maybe muted']);
      expect(notifier.shown, isEmpty);
      expect(notifier.serverPushCancelled, isEmpty);
    });

    test('previews off: the generic text, never the message', () async {
      prefs.values['ct_notifications_previews'] = 'false';
      queue.add(await delivery('secret'));
      await run(pushed: alice.id);
      expect(notifier.shown.single.body, 'New message');
    });

    test(
      'app lock (PIN) set: no chat name and no text, previews or not',
      () async {
        await bob.db
            .into(bob.db.contacts)
            .insert(
              ContactsCompanion.insert(
                deviceId: alice.id,
                userHandle: 'CT-ALIC-E000',
                identityKey: Uint8List.fromList(
                  base64Decode(await alice.keys.getPublicIdentityKey()),
                ),
                addedAt: DateTime.utc(2026),
                displayName: const Value('Alice'),
              ),
            );
        queue.add(await delivery('first'));
        await run(pushed: alice.id);
        expect(notifier.shown.single.title, 'Alice');
        expect(notifier.shown.single.body, 'first');

        pinSet = true;
        queue.add(await delivery('secret'));
        await run(pushed: alice.id);
        expect(notifier.shown.last.title, 'Jay');
        expect(notifier.shown.last.body, 'New message');
      },
    );

    test('notifications off in the app: nothing shown', () async {
      prefs.values['ct_notifications_enabled'] = 'false';
      queue.add(await delivery('off'));
      await run(pushed: alice.id);
      expect(await bodies(), ['off']);
      expect(notifier.shown, isEmpty);
    });

    test('a control message only: stored state, no notification, the '
        'generic one is withdrawn on a complete run', () async {
      queue.add(await delivery('no-such-message', type: 'delete'));

      final result = await run(pushed: alice.id);

      expect(result.end, BackgroundSyncEnd.complete);
      expect(result.stored, 0);
      expect(await bodies(), isEmpty);
      expect(queue.pendingIds, isEmpty, reason: 'acknowledged');
      expect(notifier.shown, isEmpty);
      expect(notifier.serverPushCancelled, [alice.id]);
    });

    test('a notification the platform refused keeps the generic one', () async {
      queue.add(await delivery('boom'));
      final failing = _FailingNotifier();
      final recording = RecordingNotifier(failing);
      final service = NotificationService(
        notifier: recording,
        prefs: prefs,
        strings: () => l10nEn,
        directory: AppNotificationDirectory.headless(
          database: bob.db,
          directory: bob.directory,
        ),
        currentPath: () => null,
        appFocused: () => false,
        openRoute: (_) {},
        muteOf: (_) => MuteMode.off,
      );
      await service.prepareForBackground();
      await BackgroundSync(
        fetch: queue.fetch,
        process: (d, ack) => inbox.process(d, acknowledge: ack),
        acknowledge: queue.ack,
        notifications: HeadlessNotifications(
          service: service,
          notifier: recording,
          threadDecisionOf: inbox.threadDecisionOf,
          mutesKnown: true,
          pushed: {alice.id},
        ),
      ).run(budget: const Duration(seconds: 10));
      expect(failing.serverPushCancelled, isEmpty);
    });
  });

  group('own-control journal', () {
    late MessageInboxService own;
    setUp(() {
      own = MessageInboxService(
        database: bob.db,
        sessionManager: bob.sessions,
        directory: () => OwnDeviceDirectory(bob),
        incomingMessages: const Stream.empty(),
        apiClient: NoDeviceListsApi(),
      );
    });
    tearDown(() => own.dispose());

    Future<List<String>> journal() async => [
      for (final row in await (bob.db.select(
        bob.db.backupState,
      )..where((s) => s.key.like('$ownControlJournalPrefix%'))).get())
        row.key,
    ];

    test('a request handled with no listener waits in the journal and is '
        'replayed once to the app', () async {
      final request = await delivery('{}', type: 'contact-sync-request');
      queue.add({...request, 'to': null});

      final result = await run(through: own);

      expect(result.end, BackgroundSyncEnd.complete);
      expect(queue.pendingIds, isEmpty, reason: 'handled and acknowledged');
      expect(await journal(), [
        '$ownControlJournalPrefix${request['messageId']}',
      ]);

      // The app starts: its consumers listen, then the replay.
      final seen = <OwnControlMessage>[];
      final sub = own.ownControls.listen(seen.add);
      addTearDown(sub.cancel);
      await own.replayOwnControls();
      await Future<void>.delayed(Duration.zero);

      expect(seen.single.type, 'contact-sync-request');
      expect(seen.single.senderDeviceId, alice.id);
      expect(await journal(), isEmpty);
      await own.replayOwnControls();
      await Future<void>.delayed(Duration.zero);
      expect(seen, hasLength(1), reason: 'never twice');
    });

    test('with a listener the request is delivered at once and leaves no '
        'journal row', () async {
      final seen = <OwnControlMessage>[];
      final sub = own.ownControls.listen(seen.add);
      addTearDown(sub.cancel);
      queue.add(await delivery('{}', type: 'contact-sync-request'));

      await run(through: own);
      await Future<void>.delayed(Duration.zero);

      expect(seen, hasLength(1));
      expect(await journal(), isEmpty);
    });
  });

  group('mute snapshot', () {
    test(
      'round trip; none stored means unknown, not "nothing muted"',
      () async {
        final snapshot = MuteSnapshot(bob.db);
        expect(await snapshot.load(), isNull);

        final until = DateTime.utc(2030, 1, 2, 3, 4, 5);
        await snapshot.save({
          'g-1': const MuteSetting(mode: MuteMode.all),
          'peer': MuteSetting(mode: MuteMode.bots, until: until),
        });
        final loaded = (await snapshot.load())!;
        expect(loaded['g-1']!.mode, MuteMode.all);
        expect(loaded['peer']!.mode, MuteMode.bots);
        expect(loaded['peer']!.until, until);

        await snapshot.save({});
        expect(await snapshot.load(), isEmpty, reason: 'known: nothing muted');
      },
    );

    test('the controller mirrors every change into the snapshot', () async {
      final api = _MuteApi()
        ..mutes = [
          const MuteEntry(
            groupId: 'G-1',
            setting: MuteSetting(mode: MuteMode.all),
          ),
        ];
      final snapshot = MuteSnapshot(bob.db);
      final controller = MuteController(apiClient: api, snapshot: snapshot);
      addTearDown(controller.dispose);

      await controller.load();
      await MessageProcessingQueue.forDatabase(bob.db).run(() async {});
      await bob.db.customSelect('SELECT 1').get();
      expect((await snapshot.load())!.keys, ['g-1']);

      await controller.setMute(
        conversationId: 'Peer',
        group: false,
        setting: const MuteSetting(mode: MuteMode.bots),
      );
      await bob.db.customSelect('SELECT 1').get();
      expect((await snapshot.load())!.keys, unorderedEquals(['g-1', 'peer']));
    });
  });

  group('mutes of the running app (MuteController.known)', () {
    test('never loaded is unknown; an offline start falls back to the '
        'snapshot, and one change alone is never stored as the whole '
        'list', () async {
      final snapshot = MuteSnapshot(bob.db);
      final api = _MuteApi()..offline = true;
      final controller = MuteController(apiClient: api, snapshot: snapshot);
      addTearDown(controller.dispose);

      expect(controller.known, isFalse);
      expect(await controller.ensureKnown(), isFalse, reason: 'no snapshot');
      controller.applyGroupMute('g-2', const MuteSetting(mode: MuteMode.all));
      await bob.db.customSelect('SELECT 1').get();
      expect(await snapshot.load(), isNull, reason: 'a partial list');

      await snapshot.save({'g-1': const MuteSetting(mode: MuteMode.all)});
      expect(await controller.ensureKnown(), isTrue);
      expect(controller.modeOf('G-1'), MuteMode.all);

      // Back online: the server's list replaces the snapshot's.
      api
        ..offline = false
        ..mutes = [];
      await controller.load();
      expect(controller.known, isTrue);
      expect(controller.modeOf('g-1'), MuteMode.off);
    });

    test('a server that does not answer is cut at the limit', () async {
      final api = _MuteApi()..hang = true;
      final controller = MuteController(apiClient: api);
      addTearDown(controller.dispose);
      expect(
        await controller.ensureKnown(
          timeout: const Duration(milliseconds: 500),
        ),
        isFalse,
      );
    });
  });

  group('sync run by the UI isolate (iOS push wake, Android hand-over)', () {
    late List<String> events;
    late bool resumed;
    UiPushSync ui({bool ready = true}) => UiPushSync(
      fetch: queue.fetch,
      acknowledge: queue.ack,
      inbox: inbox,
      ready: () => ready,
      resumed: () => resumed,
      parkHub: () async => events.add('park'),
      suppressNotifications: (v) => events.add('suppress=$v'),
      reconnect: () => events.add('reconnect'),
    );
    setUp(() {
      events = [];
      resumed = false;
    });

    test('a wake in the background parks the hub, stores silently and '
        'reports new data', () async {
      queue.add(await delivery('woken'));
      final stored = <String?>[];
      final sub = inbox.persistedMessages.listen(
        (m) => stored.add('${m.body} while ${events.last}'),
      );
      addTearDown(sub.cancel);

      expect(await ui().onIosBackgroundPush(), 'newData');

      expect(events, ['park', 'suppress=true', 'suppress=false']);
      expect(stored, ['woken while suppress=true']);
      expect(queue.pendingIds, isEmpty, reason: 'acknowledged over HTTP');
    });

    test('nothing pending: noData; fetch error: failed', () async {
      expect(await ui().onIosBackgroundPush(), 'noData');
      final broken = UiPushSync(
        fetch: (_) async => throw StateError('offline'),
        acknowledge: queue.ack,
        inbox: inbox,
        ready: () => true,
        resumed: () => false,
        parkHub: () async {},
        suppressNotifications: (_) {},
        reconnect: () {},
      );
      expect(await broken.onIosBackgroundPush(), 'failed');
    });

    test('a hub that does not stop cannot use up the wake: the sync runs '
        'after the limit, on what is left of ONE deadline', () async {
      queue.add(await delivery('still fetched'));
      final never = Completer<void>();
      var now = DateTime.utc(2026, 12, 19, 12);
      final sync = UiPushSync(
        fetch: queue.fetch,
        acknowledge: queue.ack,
        inbox: inbox,
        ready: () => true,
        resumed: () => false,
        parkHub: () {
          // The stalled close cost five seconds of the window.
          now = now.add(const Duration(seconds: 5));
          return never.future;
        },
        suppressNotifications: (_) {},
        reconnect: () {},
        hubParkLimit: const Duration(milliseconds: 500),
        clock: () => now,
      );

      expect(await sync.onIosBackgroundPush(), 'newData');
      expect(await bodies(), ['still fetched']);

      // Nothing left of the window: no fetch at all, reported as failed.
      queue.add(await delivery('too late'));
      final spent = UiPushSync(
        fetch: queue.fetch,
        acknowledge: queue.ack,
        inbox: inbox,
        ready: () => true,
        resumed: () => false,
        parkHub: () async => now = now.add(iosPushWakeBudget),
        suppressNotifications: (_) {},
        reconnect: () {},
        clock: () => now,
      );
      final fetches = queue.fetches;
      expect(await spent.onIosBackgroundPush(), 'failed');
      expect(queue.fetches, fetches);
    });

    test('in the foreground the hub delivers: only a reconnect look', () async {
      resumed = true;
      queue.add(await delivery('later'));
      expect(await ui().onIosBackgroundPush(), 'noData');
      expect(events, ['reconnect']);
      expect(await bodies(), isEmpty);
    });

    test('a push during a run gets one more fetch: a message queued after '
        'the last page is not left on the server', () async {
      final firstFetch = Completer<void>();
      final release = Completer<void>();
      final sync = UiPushSync(
        fetch: (after) async {
          final page = await queue.fetch(after);
          if (!firstFetch.isCompleted) {
            firstFetch.complete();
            await release.future;
          }
          return page;
        },
        acknowledge: queue.ack,
        inbox: inbox,
        ready: () => true,
        resumed: () => false,
        parkHub: () async {},
        suppressNotifications: (_) {},
        reconnect: () {},
      );
      final first = sync.run(uiPushSyncBudget);
      await firstFetch.future;
      // The (empty) page is already read when the next message is queued
      // and its push arrives.
      queue.add(await delivery('late'));
      final second = sync.run(uiPushSyncBudget);
      release.complete();

      expect((await second)!.stored, 1);
      expect((await first)!.stored, 1);
      expect(await bodies(), ['late']);
      expect(queue.fetches, 2);
      expect(queue.pendingIds, isEmpty);
    });

    group('Android hand-over to the living app', () {
      late NotificationService service;
      var mutesKnown = true;
      setUp(() => mutesKnown = true);
      Future<UiPushSync> app({
        NotificationDirectory? names,
        Future<PendingMessagesPage> Function(String?)? fetch,
        Future<void> Function()? prepare,
      }) async {
        service = NotificationService(
          notifier: notifier,
          prefs: prefs,
          strings: () => l10nEn,
          directory:
              names ??
              AppNotificationDirectory.headless(
                database: bob.db,
                directory: bob.directory,
              ),
          currentPath: () => null,
          appFocused: () => false,
          openRoute: (_) {},
          muteOf: (id) => (mutes[id.toLowerCase()] ?? MuteSetting.off)
              .effectiveMode(DateTime.now()),
          mutesKnown: () => mutesKnown,
        );
        addTearDown(service.dispose);
        await service.start();
        // The app's wiring (main.dart): nobody waits for the listener.
        final sub = inbox.persistedMessages.listen(
          (m) => unawaited(
            service.onMessage(m, thread: inbox.threadDecisionOf(m.id)),
          ),
        );
        addTearDown(sub.cancel);
        final reactions = inbox.appliedReactions.listen(
          (r) => unawaited(service.onReaction(r)),
        );
        addTearDown(reactions.cancel);
        return UiPushSync(
          fetch: fetch ?? queue.fetch,
          acknowledge: queue.ack,
          inbox: inbox,
          ready: () => true,
          resumed: () => false,
          parkHub: () async {},
          suppressNotifications: (_) {},
          reconnect: () {},
          notificationsFor: (push) => HandoverNotifications(
            service: service,
            pushed: pushedConversations(push),
          ),
          prepare: prepare,
        );
      }

      Map<String, String> push() => {
        'type': 'message',
        'conversationId': alice.id,
      };

      test('a message the listeners deliberately do not show (muted chat) '
          'takes the generic notification away', () async {
        mutes[alice.id] = const MuteSetting(mode: MuteMode.all);
        queue.add(await delivery('quiet'));

        await (await app()).run(uiPushSyncBudget, push: push());

        expect(await bodies(), ['quiet']);
        expect(notifier.shown, isEmpty);
        expect(notifier.serverPushCancelled, [alice.id]);
      });

      // Review 5 of 1.8.0: a reaction follows the thread of its target.
      test('a reaction to my reply in a muted thread shows nothing; the '
          'generic notification goes', () async {
        await reactionToMyThreadReply('none');

        await (await app()).run(uiPushSyncBudget, push: push());

        expect(notifier.shown, isEmpty);
        expect(notifier.serverPushCancelled, [alice.id]);
      });

      test('a reaction to my reply in a followed thread is shown under '
          'the thread', () async {
        await reactionToMyThreadReply('all');

        await (await app()).run(uiPushSyncBudget, push: push());

        expect(notifier.shown.single.body, contains('my secret reply'));
        expect(
          notifier.shown.single.target,
          NotificationTarget(
            NotificationKind.groupMessage,
            alice.id,
            threadRoot: threadRoot,
          ),
        );
        expect(notifier.serverPushCancelled, [alice.id]);
      });

      test('a control message only (nothing reaches the listeners) takes '
          'it away too', () async {
        queue.add(await delivery('no-such-message', type: 'delete'));

        await (await app()).run(uiPushSyncBudget, push: push());

        expect(notifier.shown, isEmpty);
        expect(notifier.serverPushCancelled, [alice.id]);
      });

      test('a shown message replaces the generic notification, without '
          'a second sound', () async {
        queue.add(await delivery('hello'));

        await (await app()).run(uiPushSyncBudget, push: push());

        expect(notifier.shown.single.body, contains('hello'));
        expect(
          notifier.shown.single.silent,
          isTrue,
          reason: 'the generic notification of the push already alerted',
        );
        expect(notifier.serverPushCancelled, [alice.id]);
        expect(service.replacingServerPush, isFalse);

        // Afterwards the app notifies as usual (a message over the hub).
        await service.onMessage(
          (await bob.db.select(bob.db.messages).get()).single,
        );
        expect(notifier.shown.last.silent, isFalse);
      });

      test('mutes never loaded (offline start): nothing is shown and the '
          'generic notification stays; the snapshot makes them known '
          'before the run', () async {
        mutesKnown = false;
        queue.add(await delivery('maybe muted'));

        await (await app()).run(uiPushSyncBudget, push: push());

        expect(await bodies(), ['maybe muted']);
        expect(notifier.shown, isEmpty);
        expect(notifier.serverPushCancelled, isEmpty);

        // With a snapshot: `prepare` fills the cache first, and the chat
        // it names as muted stays quiet.
        queue.add(await delivery('muted for sure'));
        final sync = await app(
          prepare: () async {
            mutes[alice.id] = const MuteSetting(mode: MuteMode.all);
            mutesKnown = true;
          },
        );
        await sync.run(uiPushSyncBudget, push: push());

        expect(await bodies(), ['maybe muted', 'muted for sure']);
        expect(notifier.shown, isEmpty);
        expect(notifier.serverPushCancelled, [alice.id]);
      });

      test('an old server (404) leaves the app notifying as before', () async {
        final sync = await app(
          fetch: (_) async => throw DioException(
            requestOptions: RequestOptions(path: '/messages/pending'),
            response: Response(
              requestOptions: RequestOptions(path: '/messages/pending'),
              statusCode: 404,
            ),
          ),
        );
        await sync.run(uiPushSyncBudget, push: push());

        expect(service.replacingServerPush, isFalse);
        expect(notifier.serverPushCancelled, isEmpty);
      });

      test('pushes for two chats during one run: the follow-up run settles '
          'both generic notifications', () async {
        mutes[alice.id] = const MuteSetting(mode: MuteMode.all);
        final firstFetch = Completer<void>();
        final release = Completer<void>();
        final sync = await app(
          fetch: (after) async {
            final page = await queue.fetch(after);
            if (!firstFetch.isCompleted) {
              firstFetch.complete();
              await release.future;
            }
            return page;
          },
        );
        final first = sync.run(uiPushSyncBudget, push: push());
        await firstFetch.future;
        queue.add(await delivery('quiet'));
        final second = sync.run(
          uiPushSyncBudget,
          push: {'type': 'group_message', 'conversationId': 'group-a'},
        );
        final third = sync.run(
          uiPushSyncBudget,
          push: {'type': 'group_message', 'conversationId': 'group-b'},
        );
        release.complete();
        await Future.wait([first, second, third]);

        expect(
          notifier.serverPushCancelled,
          unorderedEquals([alice.id, 'group-a', 'group-b']),
        );
      });

      test('a listener that could not build its notification keeps the '
          'generic one', () async {
        queue.add(await delivery('unnamed'));

        await (await app(
          names: _BrokenDirectory(),
        )).run(uiPushSyncBudget, push: push());

        expect(await bodies(), ['unnamed']);
        expect(notifier.shown, isEmpty);
        expect(notifier.serverPushCancelled, isEmpty);
      });

      test('an incomplete run or a push without a readable chat keeps '
          'it', () async {
        final broken = await app(fetch: (_) async => throw StateError('off'));
        await broken.run(uiPushSyncBudget, push: push());
        expect(notifier.serverPushCancelled, isEmpty);

        mutes[alice.id] = const MuteSetting(mode: MuteMode.all);
        queue.add(await delivery('quiet'));
        await (await app()).run(uiPushSyncBudget, push: {'type': 'message'});
        expect(notifier.serverPushCancelled, isEmpty);
      });
    });

    test('no device yet (onboarding): nothing runs', () async {
      queue.add(await delivery('x'));
      expect(await ui(ready: false).run(uiPushSyncBudget), isNull);
      expect(queue.fetches, 0);
    });

    test('the same message through the hub stream and the sync is stored '
        'once', () async {
      final data = await delivery('both ways');
      queue.add(data);
      final hubAcks = <String>[];
      final viaHub = inbox.process(
        data,
        acknowledge: (_, id) async => hubAcks.add(id),
      );
      final result = await ui().run(uiPushSyncBudget);
      await viaHub;

      expect(await bodies(), ['both ways']);
      expect(result!.stored, 0, reason: 'the sync saw a duplicate');
      expect(hubAcks, [data['messageId']]);
      expect(queue.acked, [data['messageId']]);
    });
  });
}

class _MuteApi extends ApiClient {
  _MuteApi() : super(baseUrl: 'http://unused');
  List<MuteEntry> mutes = [];
  bool offline = false;
  bool hang = false;

  @override
  Future<List<MuteEntry>> getMutes() async {
    if (hang) await Completer<void>().future;
    if (offline) throw StateError('offline');
    return mutes;
  }

  @override
  Future<void> setDirectMute(String peerDeviceId, MuteSetting mute) async {}
}

class _FailingNotifier extends FakeNotifier {
  @override
  Future<void> show(notification) async => throw StateError('no channel');
}

class _BrokenPrefs implements NotificationPrefsStore {
  @override
  Future<String?> read(String key) async => throw StateError('keystore');

  @override
  Future<void> write(String key, String value) async {}
}

/// A lookup that takes longer than the run has (a profile request on a
/// bad connection). The delay is real time: the run's own limit is too.
class _SlowDirectory implements NotificationDirectory {
  _SlowDirectory({this.never = false});

  /// The lookup never answers at all (a stalled request).
  final bool never;
  bool asked = false;

  @override
  String? get selfIdentityId => 'me';

  @override
  Future<({bool group, String? title})> conversation(String id) async {
    asked = true;
    if (never) await Completer<void>().future;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    return (group: false, title: 'Alice');
  }

  @override
  Future<({String? name, bool? isBot})> contact(String id) async =>
      (name: 'Alice', isBot: false);

  @override
  Future<String> identityOfDevice(String deviceId) async => deviceId;

  @override
  String? channelName(String channelId) => null;
}

/// A local database that cannot answer right now.
class _BrokenDirectory implements NotificationDirectory {
  @override
  String? get selfIdentityId => 'me';

  @override
  Future<({bool group, String? title})> conversation(String id) async =>
      throw StateError('database locked');

  @override
  Future<({String? name, bool isBot})> contact(String id) async =>
      throw StateError('database locked');

  @override
  Future<String> identityOfDevice(String deviceId) async => deviceId;

  @override
  String? channelName(String channelId) => null;
}
