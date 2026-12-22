// Threads end to end over the in-memory hub (arch-threads.md sections 2, 4
// and 6): real databases, ratchets, inboxes, chat controllers, MessageSender
// and ThreadService on every device; only the hub is the fake server.
// Alice has a phone and a linked web device; Bob, Carol and Dave are
// single-device members of one group.
import 'dart:async';

import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/chat/chat_screen.dart';
import 'package:calltype/features/chat/message_input.dart';
import 'package:calltype/features/chat_list/chat_list_controller.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/notifications/notification_content.dart';
import 'package:calltype/features/threads/thread_chat_host.dart';
import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/sharing/binary_paste.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/chat/resend_service.dart';
import 'package:calltype/features/devices/own_device_sender.dart';
import 'package:calltype/features/threads/thread_notifications.dart';
import 'package:calltype/features/threads/thread_roster.dart';
import 'package:calltype/features/threads/thread_service.dart';
import 'package:calltype/features/threads/thread_store.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';
import '../notifications/fake_notifications.dart';

const aPhoneId = 'a0000000-0000-4000-8000-000000000001';
const aWebId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const carolId = 'c0000000-0000-4000-8000-000000000001';
const daveId = 'd0000000-0000-4000-8000-000000000001';
const eveId = 'e0000000-0000-4000-8000-000000000001';
const groupId = '91aa0000-0000-4000-8000-000000000001';

class _ComposerShares implements ComposerShares {
  @override
  final gate = ShareGate()
    ..identity = daveId
    ..unlocked = true
    ..onboarded = true
    ..resumed = true;
  final staged = <String>[];

  @override
  Future<void> stage(
    List<PickedMedia> files,
    String conversation,
    ShareSession lease,
  ) async {
    lease.check();
    staged.add(conversation);
  }

  @override
  void failed() => fail('Unexpected staging failure');
}

Future<void> _checkThreadIntake(
  WidgetTester tester,
  String root,
  _ComposerShares shares,
) async {
  final thread = find.byKey(ValueKey('composer:$groupId:$root'));
  final field = find.descendant(of: thread, matching: find.byType(TextField));
  final messenger = tester.binding.defaultBinaryMessenger;
  const pasteboard = MethodChannel('pasteboard');
  var binary = true;
  messenger.setMockMethodCallHandler(
    pasteboard,
    (call) async => call.method == 'files' ? ['/tmp/report.pdf'] : null,
  );
  messenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async => call.method == 'Clipboard.getData' && !binary
        ? {'text': 'thread text'}
        : null,
  );
  Future<void> paste() async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  Future<void> drop(Finder target) async {
    final point = tester.getCenter(target);
    for (final call in [
      MethodCall('entered', [point.dx, point.dy]),
      const MethodCall('performOperation', ['/tmp/report.pdf']),
    ]) {
      await messenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(call),
        null,
      );
    }
    await tester.pump();
  }

  try {
    await tester.tap(field);
    await tester.pump();
    await paste();
    await drop(field);
    expect(shares.staged, isEmpty);
    expect(
      find.descendant(of: thread, matching: find.byType(BinaryPaste)),
      findsNothing,
    );
    binary = false;
    await paste();
    expect(find.text('thread text'), findsOneWidget);

    // Exercise the same plugin event in the adjacent channel as a control.
    await drop(find.byType(DropTarget));
    expect(shares.staged, [groupId]);
  } finally {
    messenger.setMockMethodCallHandler(pasteboard, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  }
}

class _Node {
  _Node(this.device, this.server, this.roles)
    : hub = FakeHubClient(server, device.id) {
    server.hubs[device.id] = hub;
    directory = server.directoryFor(device);
    roster = ThreadRoster(
      fetch: (_) async => [
        for (final m in server.groupMembers(groupId))
          GroupMemberInfo(deviceId: m, role: roles[m] ?? 'member'),
      ],
    );
    inbox = MessageInboxService(
      database: device.db,
      sessionManager: device.sessions,
      incomingMessages: server.inboxes[device.id]!.stream,
      directory: () => directory,
      apiClient: FakeDeviceApi(server),
      acknowledge: hub.acknowledgeMessage,
      threadRoster: roster,
    )..start();
    own = OwnDeviceSender(
      database: device.db,
      signalRClient: hub,
      sessionManager: device.sessions,
      apiClient: FakeDeviceApi(server),
      directory: () => directory,
    );
    threads = ThreadService(
      database: device.db,
      sender: () => MessageSender(
        database: device.db,
        signalRClient: hub,
        sessionManager: device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: directory,
      ),
      directory: () => directory,
      language: () => 'en',
      roster: roster,
      ownDevices: own,
    );
    notifications.focused = false;
    notifications.directory.selfIdentityId = server.primaryOf(device.id);
    inbox.persistedMessages.listen(
      (m) => notifications.service.onMessage(
        m,
        thread: inbox.threadDecisionOf(m.id),
      ),
    );
  }

  final TestDevice device;
  final FakeMultiDeviceServer server;
  final Map<String, String> roles;
  final FakeHubClient hub;
  final notifications = NotificationHarness();
  late final DeviceDirectory directory;
  late final ThreadRoster roster;
  late final MessageInboxService inbox;
  late final OwnDeviceSender own;
  late final ThreadService threads;

  AppDatabase get db => device.db;

  ChatController chat({String? thread, bool autoMarkRead = true}) =>
      ChatController(
        database: db,
        signalRClient: hub,
        sessionManager: device.sessions,
        inbox: inbox,
        apiClient: FakeDeviceApi(server),
        conversationId: groupId,
        directory: directory,
        threadRootId: thread,
        threads: threads,
        autoMarkRead: autoMarkRead,
      );

  Future<Thread?> thread(String root) => threadRow(db, groupId, root);

  Future<Conversation> conversation() => (db.select(
    db.conversations,
  )..where((c) => c.id.equals(groupId))).getSingle();

  Future<void> settle() =>
      MessageProcessingQueue.forDatabase(db).run(() async {});

  Future<void> close() async {
    await inbox.dispose();
    roster.dispose();
    notifications.service.dispose();
  }
}

void main() {
  late FakeMultiDeviceServer server;
  late Map<String, String> roles;
  late _Node aPhone, aWeb, bob, carol, dave;
  late List<_Node> nodes;

  Future<void> settle() async {
    for (var round = 0; round < 5; round++) {
      await Future<void>.delayed(Duration.zero);
      for (final node in nodes) {
        await node.settle();
      }
    }
  }

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    server = FakeMultiDeviceServer();
    roles = {carolId: 'admin'};
    final devices = [
      for (final id in [aPhoneId, aWebId, bobId, carolId, daveId])
        await TestDevice.create(id),
    ];
    devices.forEach(server.add);
    await server.link(devices[0], [devices[1]], version: 1);
    server.groups[groupId] = [aPhoneId, bobId, carolId, daveId];
    aPhone = _Node(devices[0], server, roles);
    aWeb = _Node(devices[1], server, roles);
    bob = _Node(devices[2], server, roles);
    carol = _Node(devices[3], server, roles);
    dave = _Node(devices[4], server, roles);
    nodes = [aPhone, aWeb, bob, carol, dave];
    for (final n in nodes) {
      await n.notifications.service.start();
      await n.db
          .into(n.db.conversations)
          .insert(
            ConversationsCompanion.insert(
              id: groupId,
              type: 'group',
              title: const Value('release'),
            ),
          );
    }
    await aPhone.directory.refresh(aPhoneId, ensurePinned: (_) async {});
    await aWeb.directory.refresh(
      aPhoneId,
      ensurePinned: server.pinFor(aWeb.device),
    );
  });

  tearDown(() async {
    for (final n in nodes) {
      await n.close();
    }
    await server.close();
    for (final n in nodes) {
      await n.device.close();
    }
  });

  /// Alice writes the root in the main timeline; Bob starts a thread on it.
  Future<String> rootWithThread() async {
    final chat = aPhone.chat();
    addTearDown(chat.dispose);
    await chat.sendMessage('Who does the release?');
    await settle();
    final root = (await aPhone.db.select(aPhone.db.messages).get()).single.id;
    final started = await bob.threads.start(groupId, root, 'Release 1.1');
    expect(started.ok, isTrue);
    expect(started.status, SendStatus.sent);
    await settle();
    return root;
  }

  Future<String> replyIn(_Node node, String root, String text) async {
    final chat = node.chat(thread: root);
    addTearDown(chat.dispose);
    await chat.sendMessage(text);
    await settle();
    final rows = await (node.db.select(
      node.db.messages,
    )..where((m) => m.body.equals(text))).get();
    return rows.single.id;
  }

  Set<String> devicesOf(Iterable<String> ids) => {
    for (final id in ids) ...server.devicesOf(id),
  };

  test('a thread is started, replied to and seen alike on every device, '
      'old devices aside (start, reply, companion)', () async {
    final root = await rootWithThread();
    for (final n in nodes) {
      final t = (await n.thread(root))!;
      expect(
        (t.title, t.createdBy),
        ('Release 1.1', bobId),
        reason: n.device.id,
      );
      expect(
        (await n.conversation()).unreadCount,
        n == aPhone || n == aWeb ? 0 : 1,
      );
    }
    final daveShown = dave.notifications.notifier.shown.length;
    final webShown = aWeb.notifications.notifier.shown.length;
    await aWeb.notifications.service.setPreviews(false);
    final reply = await replyIn(carol, root, 'I take Android');
    for (final n in nodes) {
      final m = await (n.db.select(
        n.db.messages,
      )..where((m) => m.id.equals(reply))).getSingle();
      expect(m.threadRootId, root);
      expect((await n.thread(root))!.replyCount, 1);
    }
    // Alice wrote the root, Bob started the thread: both participate and
    // get a local notification; Dave does not.
    expect((await aWeb.thread(root))!.participating, isTrue);
    expect((await aWeb.conversation()).threadUnreadCount, 1);
    expect(aWeb.notifications.notifier.shown.length, webShown + 1);
    final local = aWeb.notifications.notifier.shown.last;
    expect(local.body, l10nEn.threadNotificationReply);
    expect(local.target?.tag, threadNotificationTag(groupId, root));
    expect(
      local.id,
      isNot(NotificationTarget(NotificationKind.groupMessage, groupId).id),
    );
    aWeb.notifications.service.openFromData(local.data);
    expect(aWeb.notifications.routes.last, '/chats/$groupId?thread=$root');
    final beforeRetry = aWeb.notifications.notifier.shown.length;
    final received = (await aWeb.db.select(aWeb.db.messages).get()).singleWhere(
      (message) => message.id == reply,
    );
    aWeb.notifications.focused = true;
    aWeb.notifications.path = '/chats/$groupId';
    await aWeb.notifications.service.onMessage(
      received,
      thread: aWeb.inbox.threadDecisionOf(reply),
    );
    expect(aWeb.notifications.notifier.shown.length, beforeRetry + 1);
    aWeb.notifications.path = local.target!.route;
    await aWeb.notifications.service.onMessage(
      received,
      thread: aWeb.inbox.threadDecisionOf(reply),
    );
    expect(aWeb.notifications.notifier.shown.length, beforeRetry + 1);
    expect((await dave.thread(root))!.participating, isFalse);
    expect((await dave.conversation()).threadUnreadCount, 0);
    expect(
      dave.inbox.threadDecisionOf(reply)!.skip,
      ThreadNotificationSkip.notParticipating,
    );
    expect(dave.notifications.notifier.shown.length, daveShown);
    // Main chat of Carol never lists the reply; the thread scope does.
    final main = carol.chat();
    final scoped = carol.chat(thread: root);
    addTearDown(main.dispose);
    addTearDown(scoped.dispose);
    await settle();
    expect(main.messages.map((m) => m.id), isNot(contains(reply)));
    expect(scoped.messages.map((m) => m.id), contains(reply));
  });

  test(
    'AC-B6 + AC-B10: participants loud, everybody else silent, one '
    'message id, full declared set, no empty leg; events go silent',
    () async {
      final root = await rootWithThread();
      final startCalls = bob.hub.fanoutCalls.where((c) => c.part).toList();
      expect(startCalls, hasLength(1), reason: 'an event: one silent leg');
      expect(startCalls.single.silent, isTrue);

      carol.hub.fanoutCalls.clear();
      server.pushes.clear();
      final reply = await replyIn(carol, root, 'I take Android');
      final legs = carol.hub.fanoutCalls;
      // The silent leg first (arch-threads.md 4, old-server discovery).
      expect(legs.map((c) => (c.messageId, c.silent, c.part)), [
        (reply, true, true),
        (reply, false, true),
      ]);
      expect(legs[1].devices, devicesOf([aPhoneId, bobId]));
      expect(legs[0].devices, devicesOf([daveId]));
      expect(legs[0].devices.intersection(legs[1].devices), isEmpty);
      expect(
        server.pushes.map((p) => p.$1).toSet(),
        devicesOf([aPhoneId, bobId]),
      );

      // Dave answers mentioning nobody: participants are Alice, Bob and Carol
      // (who posted), so the silent leg is empty and skipped.
      dave.hub.fanoutCalls.clear();
      await replyIn(dave, root, 'Need help?');
      expect(dave.hub.fanoutCalls.map((c) => c.silent), [false]);

      // A thread nobody else takes part in: the loud leg is empty.
      final chat = dave.chat();
      addTearDown(chat.dispose);
      await chat.sendMessage('Dave alone');
      await settle();
      final lonely = (await (dave.db.select(
        dave.db.messages,
      )..where((m) => m.body.equals('Dave alone'))).getSingle()).id;
      expect((await dave.threads.start(groupId, lonely, 'Mine')).ok, isTrue);
      await settle();
      dave.hub.fanoutCalls.clear();
      await replyIn(dave, lonely, 'note to self');
      expect(dave.hub.fanoutCalls.map((c) => c.silent), [true]);
    },
  );

  test('AC-B12: a member added between the legs gets the message once and '
      'nobody is pushed twice', () async {
    final root = await rootWithThread();
    final eve = await TestDevice.create(eveId);
    addTearDown(eve.close);
    server.add(eve);
    carol.hub.beforeLeg = (sent) async {
      if (sent == 1) {
        server.groups[groupId] = [...server.groups[groupId]!, eveId];
      }
    };
    server.pushes.clear();
    final reply = await replyIn(carol, root, 'Who joined?');
    final pushed = server.pushes.where((p) => p.$2 == reply).toList();
    expect(pushed.length, pushed.toSet().length, reason: 'no double push');
    expect(pushed.map((p) => p.$1).toSet(), devicesOf([aPhoneId, bobId]));
    final stored = server.storedCopies.where((c) => c.$2 == reply);
    expect(
      stored.map((c) => c.$1).toSet(),
      devicesOf([aPhoneId, bobId, daveId, eveId]),
      reason: 'every current device has it, Eve included',
    );
    expect(
      carol.hub.fanoutCalls.where((c) => c.messageId == reply && !c.silent),
      hasLength(1),
    );
  });

  test('AC-B12: a member removed between the legs is simply no longer '
      'declared', () async {
    final root = await rootWithThread();
    carol.hub.beforeLeg = (sent) async {
      if (sent == 1) {
        server.groups[groupId] = [aPhoneId, bobId, carolId];
      }
    };
    final reply = await replyIn(carol, root, 'Dave left');
    final row = await (carol.db.select(
      carol.db.messages,
    )..where((m) => m.id.equals(reply))).getSingle();
    expect(row.status, 'sent');
    expect(
      server.pushes.where((p) => p.$2 == reply).length,
      devicesOf([aPhoneId, bobId]).length,
    );
  });

  test('a server without the silent twin gets ONE normal fan-out', () async {
    final root = await rootWithThread();
    carol.hub.noSilentTwin = true;
    carol.hub.fanoutCalls.clear();
    final reply = await replyIn(carol, root, 'old server');
    expect(carol.hub.fanoutCalls.map((c) => (c.messageId, c.silent, c.part)), [
      (reply, false, false),
    ]);
    expect(
      carol.hub.fanoutCalls.single.devices,
      devicesOf([aPhoneId, bobId, daveId]),
    );
  });

  test('the first mixed send to a server whose missing silent method is not '
      'known yet still makes ONE normal fan-out', () async {
    final root = await rootWithThread();
    carol.hub
      ..silentMissingUndiscovered = true
      ..fanoutCalls.clear();
    final reply = await replyIn(carol, root, 'first after upgrade');
    expect(carol.hub.fanoutCalls.map((c) => (c.messageId, c.silent, c.part)), [
      (reply, false, false),
    ]);
    expect(
      carol.hub.fanoutCalls.single.devices,
      devicesOf([aPhoneId, bobId, daveId]),
    );
    expect(carol.hub.silentUnsupported, isTrue);
  });

  test('AC-B5: a reply into an archived thread is preceded by unarchive and '
      'reopens it everywhere', () async {
    final root = await rootWithThread();
    final archived = await bob.threads.setArchived(groupId, root, true);
    expect(archived.ok, isTrue);
    await settle();
    for (final n in nodes) {
      expect((await n.thread(root))!.archived, isTrue, reason: n.device.id);
    }
    dave.hub.fanoutCalls.clear();
    final reply = await replyIn(dave, root, 'one more thing');
    final ids = [for (final c in dave.hub.fanoutCalls) c.messageId];
    expect(ids.last, reply);
    final unarchive = ids.first;
    expect(unarchive, isNot(reply));
    for (final n in nodes) {
      final t = (await n.thread(root))!;
      expect(t.archived, isFalse, reason: n.device.id);
      expect(t.archiveEventId, unarchive);
    }
  });

  // Review 2: an event send that fails on a connected hub must get its
  // backoff timer, like a message sent from the chat.
  test('a thread event whose send failed is reported to the automatic '
      'resend, which delivers it after the backoff', () async {
    final root = await rootWithThread();
    var now = DateTime.now();
    final resend = ResendService(
      database: bob.db,
      sender: () => MessageSender(
        database: bob.db,
        signalRClient: bob.hub,
        sessionManager: bob.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: bob.directory,
      ),
      selfIdentityId: () => bob.directory.selfIdentityId,
      clock: () => now,
      timer: (_, _) => Timer(const Duration(days: 365), () {}),
    );
    addTearDown(resend.dispose);
    final threads = ThreadService(
      database: bob.db,
      sender: () => MessageSender(
        database: bob.db,
        signalRClient: bob.hub,
        sessionManager: bob.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: bob.directory,
      ),
      directory: () => bob.directory,
      language: () => 'en',
      roster: bob.roster,
      ownDevices: bob.own,
      resend: resend,
    );
    bob.hub.failFanout = (_) => true;
    final result = await threads.setArchived(groupId, root, true);
    expect(result.status, SendStatus.transient);
    final due = resend.dueAt(result.messageId!);
    expect(due, isNotNull, reason: 'a timer, not the next reconnect');

    bob.hub.failFanout = null;
    now = due!;
    await resend.runDue();
    await settle();
    expect((await dave.thread(root))!.archived, isTrue);
  });

  test('a failed unarchive stays a dependency of the reply: the retry sends '
      'it first although the thread already looks open locally', () async {
    final root = await rootWithThread();
    expect((await bob.threads.setArchived(groupId, root, true)).ok, isTrue);
    await settle();
    // Every fan-out fails, so the unarchive event (sent first) fails and
    // the reply fails with it.
    dave.hub.failFanout = (_) => true;
    final reply = await replyIn(dave, root, 'after the outage');
    final row = await (dave.db.select(
      dave.db.messages,
    )..where((m) => m.id.equals(reply))).getSingle();
    expect(row.status, 'failed');
    expect((await dave.thread(root))!.archived, isFalse, reason: 'local');
    expect((await bob.thread(root))!.archived, isTrue);

    dave.hub
      ..failFanout = null
      ..fanoutCalls.clear();
    final chat = dave.chat(thread: root);
    addTearDown(chat.dispose);
    await chat.retryMessage(reply);
    await settle();
    final ids = [for (final c in dave.hub.fanoutCalls) c.messageId];
    expect(ids.last, reply);
    expect(ids.first, isNot(reply), reason: 'the unarchive goes first');
    for (final n in nodes) {
      expect((await n.thread(root))!.archived, isFalse, reason: n.device.id);
    }
  });

  test(
    'a second reply waits for the first reply\'s failed unarchive too',
    () async {
      final root = await rootWithThread();
      expect((await bob.threads.setArchived(groupId, root, true)).ok, isTrue);
      await settle();
      dave.hub.failFanout = (_) => true;
      final first = await replyIn(dave, root, 'first, during the outage');
      final failed = await (dave.db.select(
        dave.db.messages,
      )..where((m) => m.status.equals('failed'))).get();
      final event = failed.map((m) => m.id).singleWhere((id) => id != first);
      // Only the unarchive event still fails; the thread looks open locally.
      dave.hub
        ..failFanout = ((id) => id == event)
        ..fanoutCalls.clear();
      final second = await replyIn(dave, root, 'second');
      expect(dave.hub.fanoutCalls, isEmpty, reason: 'nothing passed the event');
      expect((await bob.thread(root))!.archived, isTrue);
      final row = await (dave.db.select(
        dave.db.messages,
      )..where((m) => m.id.equals(second))).getSingle();
      expect(row.status, 'failed');

      dave.hub.failFanout = null;
      final chat = dave.chat(thread: root);
      addTearDown(chat.dispose);
      await chat.retryMessage(second);
      await settle();
      final ids = [for (final c in dave.hub.fanoutCalls) c.messageId];
      expect(ids.first, event, reason: 'the unarchive goes first');
      expect(ids.last, second);
      for (final n in nodes) {
        expect((await n.thread(root))!.archived, isFalse, reason: n.device.id);
      }
    },
  );

  test('rename and archive by a plain member are refused at the sender; the '
      'creator and an admin may (AC-B3, permissions)', () async {
    final root = await rootWithThread();
    expect(
      (await dave.threads.rename(groupId, root, 'Mine')).error,
      ThreadError.notAllowed,
    );
    expect((await dave.threads.permissions(groupId, root)).canRename, isFalse);
    expect((await bob.threads.permissions(groupId, root)).canArchive, isTrue);
    expect((await carol.threads.permissions(groupId, root)).canRename, isTrue);
    expect((await carol.threads.rename(groupId, root, 'By admin')).ok, isTrue);
    await settle();
    for (final n in nodes) {
      expect((await n.thread(root))!.title, 'By admin');
    }
    expect(
      (await bob.threads.start(groupId, root, 'Again')).error,
      ThreadError.alreadyStarted,
    );
    expect(
      (await bob.threads.start(groupId, root, '  ')).error,
      ThreadError.invalidTitle,
    );
  });

  test('AC-B7: opening a thread on the phone clears it on the web through '
      'read-state v2; the main unread is untouched', () async {
    final root = await rootWithThread();
    await replyIn(carol, root, 'r1');
    await replyIn(dave, root, 'r2');
    final main = bob.chat();
    addTearDown(main.dispose);
    await main.sendMessage('main line');
    await settle();
    expect((await aWeb.thread(root))!.unreadCount, 2);
    expect((await aWeb.conversation()).unreadCount, 1);
    expect(await aPhone.threads.markRead(groupId, root), isTrue);
    await settle();
    expect((await aPhone.thread(root))!.unreadCount, 0);
    expect((await aWeb.thread(root))!.unreadCount, 0);
    expect((await aWeb.conversation()).threadUnreadCount, 0);
    expect((await aWeb.conversation()).unreadCount, 1);
    expect(
      (await aWeb.thread(root))!.readUpTo,
      (await aPhone.thread(root))!.readUpTo,
    );
  });

  test('notify none silences the thread locally; all makes a '
      'non-participant hear it', () async {
    final root = await rootWithThread();
    await dave.threads.setNotify(groupId, root, ThreadNotifyMode.all);
    await bob.threads.setNotify(groupId, root, ThreadNotifyMode.none);
    final daveShown = dave.notifications.notifier.shown.length;
    final bobShown = bob.notifications.notifier.shown.length;
    await replyIn(carol, root, 'ping');
    expect(dave.notifications.notifier.shown.length, daveShown + 1);
    expect(bob.notifications.notifier.shown.length, bobShown);
    expect((await bob.thread(root))!.unreadCount, 1);
    expect((await bob.conversation()).threadUnreadCount, 0);
    expect((await dave.conversation()).threadUnreadCount, 1);
    final summary = (await bob.threads.thread(groupId, root))!;
    expect(summary.offlineLimit, ThreadPushLimit.pushedDespiteNone);
  });
  test('thread drafts are scoped and removed with the thread rows', () async {
    final root = await rootWithThread();
    final channel = dave.chat();
    final scoped = dave.chat(thread: root, autoMarkRead: false);
    addTearDown(channel.dispose);
    addTearDown(scoped.dispose);
    await channel.saveDraft('Channel draft');
    await scoped.saveDraft('Thread draft');
    expect(await channel.loadDraft(), 'Channel draft');
    expect(await scoped.loadDraft(), 'Thread draft');
    await deleteThreadsOf(dave.db, groupId);
    await scoped.saveDraft('Late composer flush');
    expect(await scoped.loadDraft(), isNull);
    expect(await channel.loadDraft(), 'Channel draft');
  });

  testWidgets('thread view keeps replies scoped, hides rename for a member, '
      'and reopens when that member sends from the narrow composer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    late String root;
    late ChatController mainChat;
    late ChatController threadChat;
    final contacts = ContactsController(database: dave.db);
    final chats = ChatListController(database: dave.db);
    await tester.runAsync(() async {
      root = await rootWithThread();
      await replyIn(carol, root, 'Existing reply');
      await bob.threads.setArchived(groupId, root, true);
      await settle();
      await chats.loadConversations();
      mainChat = dave.chat();
      threadChat = dave.chat(thread: root, autoMarkRead: false);
    });
    final router = GoRouter(
      initialLocation: '/chats/$groupId',
      routes: [
        GoRoute(
          path: '/chats/:id',
          builder: (_, state) => ThreadChatHost(
            conversationId: groupId,
            uri: state.uri,
            channel: (threads) =>
                ChatScreen(contactId: groupId, threadSummaries: threads),
            threadBuilder: (thread, close, openRoot) =>
                ChangeNotifierProvider.value(
                  value: threadChat,
                  child: ChatScreen(
                    contactId: groupId,
                    thread: thread,
                    closeThread: close,
                    openThreadRoot: openRoot,
                  ),
                ),
          ),
        ),
      ],
    );
    final shares = _ComposerShares();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider.value(value: dave.db),
          Provider<ComposerShares>.value(value: shares),
          Provider<ThreadService?>.value(value: dave.threads),
          ChangeNotifierProvider<SignalRClient>.value(value: dave.hub),
          ChangeNotifierProvider.value(value: contacts),
          ChangeNotifierProvider.value(value: chats),
          ChangeNotifierProvider.value(value: mainChat),
        ],
        child: localizedApp(router: router),
      ),
    );
    Future<void> update() async {
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    try {
      await update();
      expect(find.text('Existing reply'), findsNothing);
      expect(find.text(l10nEn.threadReplyCount(1)), findsOneWidget);
      final rootSummary = find.byKey(ValueKey('thread-summary:$root'));
      await tester.tap(rootSummary);
      await update();
      expect(find.byType(MessageInput), findsOneWidget);
      expect(find.text('Existing reply'), findsOneWidget);
      expect(find.text(l10nEn.threadReplyReopens), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('thread-menu')));
      await update();
      expect(find.text(l10nEn.threadRename), findsNothing);
      expect(find.text(l10nEn.threadArchive), findsNothing);
      await tester.tap(find.text(l10nEn.threadNotifications));
      await update();
      expect(find.text(l10nEn.threadOfflineLimits), findsOneWidget);
      await tester.tap(find.text(l10nEn.threadNotifyAll));
      await update();

      final composer = find.descendant(
        of: find.byType(MessageInput),
        matching: find.byType(TextField),
      );
      const followUp = 'Follow-up from the thread';
      await tester.enterText(composer, followUp);
      await tester.pump();
      await tester.tap(find.byTooltip(l10nEn.chatInputSend));
      bool sent() => threadChat.messages.any(
        (message) => message.body == followUp && message.status == 'sent',
      );
      for (var attempt = 0; attempt < 100 && !sent(); attempt++) {
        await update();
      }
      expect(sent(), isTrue);
      final replyBubble = find.byWidgetPredicate(
        (widget) => widget is Text && widget.data == followUp,
      );
      expect(replyBubble, findsOneWidget);
      expect(find.text(l10nEn.threadReplyReopens), findsNothing);
      expect(find.text(l10nEn.threadReopenedLine), findsOneWidget);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      tester.view.physicalSize = const Size(1440, 900);
      await update();
      expect(find.byType(MessageInput), findsNWidgets(2));
      expect(replyBubble, findsOneWidget);
      expect(rootSummary, findsOneWidget);
      expect(find.text(l10nEn.threadReplyCount(2)), findsOneWidget);
      await _checkThreadIntake(tester, root, shares);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      await tester.pumpWidget(const SizedBox());
      router.dispose();
      mainChat.dispose();
      threadChat.dispose();
      chats.dispose();
      contacts.dispose();
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  });
}
