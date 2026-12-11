// The receiver rules of threads through the real inbox (arch-threads.md
// sections 2, 4 and 7): real ratchets, real databases, the roster from a
// scripted server. Senders are single devices named by their identity.
import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/threads/thread_notifications.dart';
import 'package:calltype/features/threads/thread_roster.dart';
import 'package:calltype/features/threads/thread_store.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

const g = 'g';

/// One receiving device with its inbox.
class Receiver {
  Receiver._(this.device, this.roster);
  final TestDevice device;
  final ThreadRoster roster;
  final transport = StreamController<Map<String, dynamic>>();
  late final MessageInboxService inbox;
  final acks = <String>[];
  final errors = <Object>[];

  static Future<Receiver> create(String id, ThreadRoster roster) async {
    final r = Receiver._(await TestDevice.create(id), roster);
    r.inbox = MessageInboxService(
      database: r.device.db,
      sessionManager: r.device.sessions,
      directory: () => r.device.directory,
      incomingMessages: r.transport.stream,
      threadRoster: roster,
      acknowledge: (sender, messageId) async => r.acks.add(messageId),
    );
    r.inbox.errors.listen(r.errors.add);
    r.inbox.start();
    await r.device.db
        .into(r.device.db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: g,
            type: 'group',
            title: const Value('release'),
          ),
        );
    return r;
  }

  AppDatabase get db => device.db;

  Future<Thread?> thread(String root) => threadRow(db, g, root);

  Future<Message?> message(String id) =>
      (db.select(db.messages)..where((m) => m.id.equals(id))).getSingleOrNull();

  Future<List<String>> lines(String root) async => [
    for (final m
        in await (db.select(db.messages)..where(
              (m) =>
                  m.threadRootId.equals(root) &
                  m.type.equals(threadEventMessageType),
            ))
            .get())
      m.id,
  ]..sort();

  Future<Conversation> conversation([String id = g]) =>
      (db.select(db.conversations)..where((c) => c.id.equals(id))).getSingle();

  Future<void> close() async {
    await inbox.dispose();
    await transport.close();
    await device.close();
  }
}

void main() {
  late Map<String, TestDevice> senders;
  late Map<String, String> roles;
  late List<Receiver> receivers;
  late StreamController<Map<String, dynamic>> groupChanged;
  late DateTime now;
  late ThreadRoster roster;

  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    senders = {
      for (final id in ['alice', 'bob', 'carol', 'dave'])
        id: await TestDevice.create(id),
    };
  });

  tearDownAll(() async {
    for (final s in senders.values) {
      await s.close();
    }
  });

  setUp(() {
    roles = {
      'alice': 'member',
      'bob': 'member',
      'carol': 'admin',
      'dave': 'member',
      'rx': 'member',
    };
    receivers = [];
    groupChanged = StreamController<Map<String, dynamic>>.broadcast();
    now = DateTime.utc(2026, 12, 9, 10);
    roster = ThreadRoster(
      fetch: (groupId) async => [
        for (final e in roles.entries)
          GroupMemberInfo(deviceId: e.key, role: e.value),
      ],
      groupChanged: groupChanged.stream,
      clock: () => now,
    );
  });

  tearDown(() async {
    for (final r in receivers) {
      await r.close();
    }
    roster.dispose();
    await groupChanged.close();
  });

  // Senders live for the whole file, so every receiver gets a fresh device
  // id (a reused id would meet a stale session).
  var receiverCount = 0;
  Future<Receiver> receiver([String? id]) async {
    final r = await Receiver.create(id ?? 'rx${receiverCount++}', roster);
    receivers.add(r);
    return r;
  }

  var counter = 0;
  Future<String> deliver(
    Receiver to,
    String from,
    Map<String, dynamic> fields, {
    String? id,
    String? groupId = g,
  }) async {
    final messageId = id ?? 'm${counter++}';
    final sender = senders[from]!;
    // Fresh receivers per test: a session per (sender, receiver) pair.
    if (!await sender.sessions.hasSession(to.device.id)) {
      await sender.sessions.initiateSession(
        to.device.id,
        await to.device.keyBundle(),
      );
    }
    final encrypted = await sender.sessions.encryptMessage(
      to.device.id,
      jsonEncode({
        'v': 1,
        'id': messageId,
        'groupId': groupId,
        'groupName': 'release',
        'createdAt':
            '2026-12-09T10:00:${(counter % 60).toString().padLeft(2, '0')}.000Z',
        ...fields,
      }),
    );
    to.transport.add({
      'messageId': messageId,
      'senderId': from,
      'encryptedBody': base64Encode(utf8.encode(encrypted)),
      'groupId': groupId,
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(to.db).run(() async {});
    return messageId;
  }

  Map<String, dynamic> text(String body) => {'type': 'text', 'body': body};

  Map<String, dynamic> reply(
    String root,
    String body, {
    List<String> mentions = const [],
  }) => {
    'type': 'text',
    'body': body,
    'replyTo': {'id': root, 'senderId': 'alice', 'preview': 'Who does it?'},
    'thread': {'v': 1, 'root': root},
    if (mentions.isNotEmpty) 'mentions': mentions,
  };

  Map<String, dynamic> event(
    String root,
    ThreadEvent e, {
    int seq = 1,
    String? title,
  }) => {
    'type': 'text',
    'body': threadEventFallback(e, title, language: 'en'),
    'replyTo': {'id': root, 'senderId': 'alice', 'preview': 'Who does it?'},
    'thread': ThreadRef(root: root, event: e, title: title, seq: seq).toJson(),
  };

  test('AC-B1: a thread reply is stored with its root and raises only the '
      'thread unread; a mention makes the receiver a participant', () async {
    final rx = await receiver();
    final root = await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    expect((await rx.conversation()).unreadCount, 1);
    final r1 = await deliver(rx, 'bob', reply(root, 'I can'));
    expect((await rx.message(r1))!.threadRootId, root);
    var conv = await rx.conversation();
    expect(conv.unreadCount, 1, reason: 'main unread unchanged');
    expect(conv.threadUnreadCount, 0, reason: 'not a participant, default');
    var t = (await rx.thread(root))!;
    expect((t.replyCount, t.unreadCount, t.participating), (1, 1, false));
    expect(t.title, 'Who does it?', reason: 'implicit title from the quote');
    expect(t.createdBy, isNull);
    expect(
      rx.inbox.threadDecisionOf(r1)!.skip,
      ThreadNotificationSkip.notParticipating,
    );

    final r2 = await deliver(
      rx,
      'bob',
      reply(root, '@rx?', mentions: [rx.device.id]),
    );
    conv = await rx.conversation();
    t = (await rx.thread(root))!;
    expect((t.unreadCount, t.participating), (2, true));
    expect(conv.threadUnreadCount, 2);
    expect(rx.inbox.threadDecisionOf(r2)!.show, isTrue);
    expect(rx.inbox.threadDecisionOf(r2)!.tag, 'g#root');
    expect(rx.inbox.threadDecisionOf(root), isNull);
    expect(rx.errors, isEmpty);
  });

  test('start, rename and archive: creator and admin apply, a plain member '
      'changes nothing and leaves no line (AC-B3)', () async {
    final rx = await receiver();
    final root = await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    final start = await deliver(
      rx,
      'alice',
      event(root, ThreadEvent.start, title: 'Release 1.1'),
    );
    var t = (await rx.thread(root))!;
    expect(
      (t.title, t.createdBy, t.startEventId),
      ('Release 1.1', 'alice', start),
    );
    expect(await rx.lines(root), [start]);
    expect((await rx.message(start))!.type, threadEventMessageType);
    expect(
      (await rx.conversation()).unreadCount,
      1,
      reason: 'events no unread',
    );

    final forgedRename = await deliver(
      rx,
      'dave',
      event(root, ThreadEvent.rename, seq: 9, title: 'Hijack'),
    );
    final forgedArchive = await deliver(
      rx,
      'dave',
      event(root, ThreadEvent.archive, seq: 9),
    );
    t = (await rx.thread(root))!;
    expect((t.title, t.archived), ('Release 1.1', false));
    expect(await rx.lines(root), [start]);
    expect(rx.acks, containsAll([forgedRename, forgedArchive]));

    final rename = await deliver(
      rx,
      'alice',
      event(root, ThreadEvent.rename, seq: 2, title: 'Release 1.2'),
    );
    final archive = await deliver(
      rx,
      'carol',
      event(root, ThreadEvent.archive, seq: 3),
    );
    t = (await rx.thread(root))!;
    expect(
      (t.title, t.titleSeq, t.archived, t.archiveSeq),
      ('Release 1.2', 2, true, 3),
    );
    expect(await rx.lines(root), ([start, rename, archive]..sort()));

    // A redelivered event (lost ack) is acked and changes nothing.
    final before = rx.acks.length;
    await deliver(
      rx,
      'alice',
      event(root, ThreadEvent.rename, seq: 2, title: 'Release 1.2'),
      id: rename,
    );
    expect(rx.acks.length, before + 1);
    expect(rx.errors, isEmpty);
  });

  test('AC-B4: three devices, three arrival orders, competing starts, one '
      'result (creator authority follows the start winner)', () async {
    final orders = [
      ['s-b', 's-a', 'r-alice', 'r-carol', 'arch', 'unarch'],
      ['unarch', 'r-alice', 'arch', 's-b', 'r-carol', 's-a'],
      ['r-carol', 's-a', 'unarch', 'arch', 's-b', 'r-alice'],
    ];
    final all = <String, (String, Map<String, dynamic>)>{
      // Dave's start has the smaller id and wins everywhere.
      's-b': ('alice', event('root', ThreadEvent.start, title: 'Alice')),
      's-a': ('dave', event('root', ThreadEvent.start, title: 'Dave')),
      'r-alice': (
        'alice',
        event('root', ThreadEvent.rename, seq: 2, title: 'By Alice'),
      ),
      'r-carol': (
        'carol',
        event('root', ThreadEvent.rename, seq: 2, title: 'By Carol'),
      ),
      'arch': ('dave', event('root', ThreadEvent.archive, seq: 4)),
      'unarch': ('bob', event('root', ThreadEvent.unarchive, seq: 3)),
    };
    final snapshots = <String>{};
    for (var i = 0; i < orders.length; i++) {
      final rx = await receiver('order$i');
      await deliver(rx, 'alice', text('Who does it?'), id: 'root');
      for (final id in orders[i]) {
        final (from, fields) = all[id]!;
        await deliver(rx, from, fields, id: id);
      }
      final t = (await rx.thread('root'))!;
      snapshots.add(
        '${t.title}|${t.createdBy}|${t.startEventId}|${t.titleSeq}/'
        '${t.titleEventId}|${t.archived}/${t.archiveSeq}/${t.archiveEventId}|'
        '${(await rx.lines('root')).join(',')}',
      );
      expect(rx.errors, isEmpty);
    }
    expect(snapshots, hasLength(1), reason: snapshots.join('\n'));
    expect(
      snapshots.single,
      'By Carol|dave|s-a|2/r-carol|true/4/arch|arch,r-carol,s-a,unarch',
    );
  });

  test('AC-B5 (receiver): a reply from an old client leaves an archived '
      'thread archived and unread; unarchive first reopens it', () async {
    final rx = await receiver();
    await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    await deliver(rx, 'alice', event('root', ThreadEvent.start, title: 'T'));
    await deliver(rx, 'alice', event('root', ThreadEvent.archive, seq: 2));
    await deliver(rx, 'bob', reply('root', 'old app reply'));
    var t = (await rx.thread('root'))!;
    expect((t.archived, t.unreadCount), (true, 1));
    await deliver(rx, 'bob', event('root', ThreadEvent.unarchive, seq: 3));
    await deliver(rx, 'bob', reply('root', 'new app reply'));
    t = (await rx.thread('root'))!;
    expect((t.archived, t.unreadCount, t.replyCount), (false, 2, 2));
  });

  test(
    'a 1.0.0 reply without the thread key that quotes a thread reply of '
    'the same conversation goes into that thread and leaves it archived',
    () async {
      final rx = await receiver();
      await deliver(rx, 'alice', text('Who does it?'), id: 'root');
      await deliver(rx, 'alice', event('root', ThreadEvent.start, title: 'T'));
      final inThread = await deliver(rx, 'bob', reply('root', 'I can'));
      await deliver(rx, 'alice', event('root', ThreadEvent.archive, seq: 2));
      final mainBefore = (await rx.conversation()).unreadCount;
      Map<String, dynamic> quoting(String id) => {
        'type': 'text',
        'body': 'old app quote',
        'replyTo': {'id': id, 'senderId': 'bob', 'preview': 'I can'},
      };
      final old = await deliver(rx, 'dave', quoting(inThread));
      expect((await rx.message(old))!.threadRootId, 'root');
      final t = (await rx.thread('root'))!;
      expect((t.archived, t.replyCount), (true, 2));
      expect((await rx.conversation()).unreadCount, mainBefore);

      // Quoting the root itself is an ordinary main-timeline reply.
      final toRoot = await deliver(rx, 'dave', quoting('root'));
      expect((await rx.message(toRoot))!.threadRootId, isNull);
      // A quoted id of another conversation contributes nothing.
      final foreign = await deliver(
        rx,
        'dave',
        quoting(inThread),
        groupId: 'g2',
      );
      expect((await rx.message(foreign))!.threadRootId, isNull);
      expect(rx.errors, isEmpty);
    },
  );

  test('a valid event with a malformed quote is applied, not retried '
      'forever', () async {
    final rx = await receiver();
    await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    final start = await deliver(rx, 'alice', {
      ...event('root', ThreadEvent.start, title: 'T'),
      'replyTo': {'id': 'root', 'senderId': 'alice', 'preview': 42},
    });
    final t = (await rx.thread('root'))!;
    expect((t.title, t.startEventId), ('T', start));
    expect(rx.errors, isEmpty);
  });

  test('roster freshness: cached under 60 s, refetched after GroupChanged '
      'or when older (demotion between send and receive)', () async {
    final rx = await receiver();
    await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    await deliver(rx, 'alice', event('root', ThreadEvent.start, title: 'T'));
    await deliver(
      rx,
      'carol',
      event('root', ThreadEvent.rename, seq: 2, title: 'Admin'),
    );
    expect((await rx.thread('root'))!.title, 'Admin');
    expect(roster.fetches, 1);
    // Demoted; the hub says so.
    roles['carol'] = 'member';
    groupChanged.add({'groupId': g});
    await Future<void>.delayed(Duration.zero);
    await deliver(
      rx,
      'carol',
      event('root', ThreadEvent.rename, seq: 3, title: 'Demoted'),
    );
    expect((await rx.thread('root'))!.title, 'Admin');
    expect(roster.fetches, 2);
    // Promoted again but no event: the cache is used for 60 s, then
    // refetched (for a positive answer too).
    roles['carol'] = 'admin';
    await deliver(
      rx,
      'carol',
      event('root', ThreadEvent.rename, seq: 4, title: 'Too early'),
    );
    expect((await rx.thread('root'))!.title, 'Admin');
    now = now.add(const Duration(seconds: 61));
    await deliver(
      rx,
      'carol',
      event('root', ThreadEvent.rename, seq: 5, title: 'Fresh'),
    );
    expect((await rx.thread('root'))!.title, 'Fresh');
    expect(roster.fetches, 3);
  });

  test('a roster that cannot be fetched leaves the event queued', () async {
    final failing = ThreadRoster(fetch: (_) async => throw Exception('net'));
    final rx = await Receiver.create('rx-failing', failing);
    receivers.add(rx);
    final id = await deliver(
      rx,
      'carol',
      event('root', ThreadEvent.rename, seq: 2, title: 'X'),
    );
    expect(rx.acks, isNot(contains(id)));
    expect(rx.errors, isNotEmpty);
    failing.dispose();
  });

  test('nested roots resolve to the thread root; unknown roots are '
      'provisional until the root arrives; the bound keeps the main '
      'timeline', () async {
    final rx = await receiver();
    await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    final inner = await deliver(rx, 'bob', reply('root', 'inside'));
    final nested = await deliver(rx, 'carol', reply(inner, 'to the reply'));
    expect((await rx.message(nested))!.threadRootId, 'root');
    expect(await rx.thread(inner), isNull);

    final late = await deliver(rx, 'bob', reply('unseen', 'late joiner'));
    expect((await rx.message(late))!.threadRootId, 'unseen');
    expect((await rx.thread('unseen'))!.provisional, isTrue);
    await deliver(rx, 'alice', text('the root after all'), id: 'unseen');
    expect((await rx.thread('unseen'))!.provisional, isFalse);

    // Fill the provisional bound directly.
    await rx.db.batch((b) {
      for (var i = 0; i < maxProvisionalThreads; i++) {
        b.insert(
          rx.db.threads,
          ThreadsCompanion.insert(
            conversationId: g,
            rootId: 'ghost$i',
            createdAt: DateTime.utc(2026),
            provisional: const Value(true),
          ),
        );
      }
    });
    final over = await deliver(rx, 'dave', reply('ghost-new', 'flood'));
    expect((await rx.message(over))!.threadRootId, isNull);
    expect(await rx.thread('ghost-new'), isNull);
    expect(
      (await rx.conversation()).unreadCount,
      3,
      reason: 'root, unseen root and the overflow reply count in main',
    );
    // A start is not bounded: it makes its thread a normal one.
    await deliver(
      rx,
      'dave',
      event('ghost-start', ThreadEvent.start, title: 'Real'),
    );
    expect((await rx.thread('ghost-start'))!.provisional, isFalse);
  });

  test('direct and business conversations and invalid objects ignore the '
      'key; nothing is dropped', () async {
    final rx = await receiver();
    await rx.db
        .into(rx.db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: 'biz',
            type: 'group',
            organizationId: const Value('org'),
          ),
        );
    final direct = await deliver(rx, 'bob', reply('root', 'dm'), groupId: null);
    final business = await deliver(
      rx,
      'bob',
      reply('root', 'biz'),
      groupId: 'biz',
    );
    final bad = await deliver(rx, 'bob', {
      ...reply('root', 'bad'),
      'thread': {'v': 2, 'root': 'root'},
    });
    final badEvent = await deliver(rx, 'bob', {
      ...event('root', ThreadEvent.start, title: 'x'),
      'thread': {'v': 1, 'root': 'root', 'event': 'explode', 'seq': 1},
    });
    for (final id in [direct, business, bad, badEvent]) {
      final m = (await rx.message(id))!;
      expect(m.threadRootId, isNull, reason: id);
      expect(m.type, 'text');
    }
    expect(await rx.thread('root'), isNull);
    expect(rx.errors, isEmpty);
  });

  test('deleting a thread reply for everyone lowers the reply count; '
      'deleting the root keeps the thread', () async {
    final rx = await receiver();
    await deliver(rx, 'alice', text('Who does it?'), id: 'root');
    final r = await deliver(rx, 'bob', reply('root', 'oops'));
    expect((await rx.thread('root'))!.replyCount, 1);
    await deliver(rx, 'bob', {'type': 'delete', 'body': r});
    expect((await rx.thread('root'))!.replyCount, 0);
    await deliver(rx, 'alice', {'type': 'delete', 'body': 'root'});
    expect((await rx.message('root'))!.deleted, isTrue);
    expect(await rx.thread('root'), isNotNull);
  });
}
