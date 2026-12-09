// Read-state v2 rules on the receiving own device (arch-threads.md section
// 4): readUpTo only grows, never raises unread, an unknown thread keeps a
// bounded pending marker that applies when the thread appears.
import 'package:calltype/features/threads/thread_store.dart';
import 'package:calltype_core/messaging/read_state.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const me = 'me';
const g = 'g';

void main() {
  late AppDatabase db;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(id: g, type: 'group'));
  });

  tearDown(() => db.close());

  DateTime at(int second) => DateTime.utc(2026, 12, 9, 10, 0, second);

  Future<void> reply(String id, int second, {String sender = 'bob'}) async {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: id,
            conversationId: g,
            senderId: sender,
            body: const Value('x'),
            createdAt: at(second),
            threadRootId: const Value('root'),
          ),
        );
  }

  Future<void> thread({int unread = 0}) async {
    await ensureThreadRow(db, g, 'root', createdAt: at(0), start: true);
    await (db.update(db.threads)..where((t) => t.rootId.equals('root'))).write(
      ThreadsCompanion(
        unreadCount: Value(unread),
        participating: const Value(true),
      ),
    );
    await recountThreadUnread(db, g);
  }

  Future<Thread> row() async => (await threadRow(db, g, 'root'))!;

  ReadStatePayload v2(int second, {String root = 'root'}) => ReadStatePayload(
    conversationId: g,
    readUpTo: at(second).millisecondsSinceEpoch,
    threadRoot: root,
  );

  test('lowers the thread unread to what is newer, only ever grows, never '
      'raises', () async {
    await reply('r1', 10);
    await reply('r2', 20);
    await reply('r3', 30);
    await reply('own', 40, sender: me);
    await reply(
      'line',
      50,
      sender: 'bob',
    ); // an event line would never count; type below
    await (db.update(db.messages)..where((m) => m.id.equals('line'))).write(
      const MessagesCompanion(type: Value(threadEventMessageType)),
    );
    await thread(unread: 3);
    expect(
      (await db.select(db.conversations).getSingle()).threadUnreadCount,
      3,
    );

    expect(await applyThreadReadState(db, v2(20), selfIdentityId: me), isFalse);
    expect((await row()).unreadCount, 1);
    expect(
      (await db.select(db.conversations).getSingle()).threadUnreadCount,
      1,
    );

    // A late or replayed older state changes nothing.
    expect(await applyThreadReadState(db, v2(10), selfIdentityId: me), isFalse);
    expect(await applyThreadReadState(db, v2(20), selfIdentityId: me), isFalse);
    expect((await row()).unreadCount, 1);
    expect((await row()).readUpTo, at(20).millisecondsSinceEpoch);

    // Never raises: unread 0 here, a state "only up to 20" keeps it 0.
    await (db.update(db.threads)..where((t) => t.rootId.equals('root'))).write(
      const ThreadsCompanion(unreadCount: Value(0)),
    );
    expect(await applyThreadReadState(db, v2(25), selfIdentityId: me), isTrue);
    expect((await row()).unreadCount, 0);
    expect(await applyThreadReadState(db, v2(60), selfIdentityId: me), isTrue);
  });

  test('the main unread count is never touched by v2', () async {
    await (db.update(db.conversations)..where((c) => c.id.equals(g))).write(
      const ConversationsCompanion(unreadCount: Value(4)),
    );
    await reply('r1', 10);
    await thread(unread: 1);
    await applyThreadReadState(db, v2(59), selfIdentityId: me);
    expect((await db.select(db.conversations).getSingle()).unreadCount, 4);
  });

  test('an unknown thread keeps a pending marker (bounded, oldest out) that '
      'applies when the row appears', () async {
    expect(await applyThreadReadState(db, v2(30), selfIdentityId: me), isFalse);
    expect(
      (await pendingThreadReads(db, g))['root'],
      at(30).millisecondsSinceEpoch,
    );
    // An older replay keeps the newer marker.
    await applyThreadReadState(db, v2(10), selfIdentityId: me);
    expect(
      (await pendingThreadReads(db, g))['root'],
      at(30).millisecondsSinceEpoch,
    );
    for (var i = 0; i < maxPendingThreadReads + 5; i++) {
      await applyThreadReadState(
        db,
        v2(1, root: 'other$i'),
        selfIdentityId: me,
      );
    }
    final pending = await pendingThreadReads(db, g);
    expect(pending.length, maxPendingThreadReads);
    expect(pending.containsKey('root'), isFalse, reason: 'oldest dropped');
    expect(pending.containsKey('other0'), isFalse);
    expect(pending.containsKey('other${maxPendingThreadReads + 4}'), isTrue);

    final n = 'other${maxPendingThreadReads + 4}';
    await ensureThreadRow(db, g, n, createdAt: at(0), start: true);
    expect((await threadRow(db, g, n))!.readUpTo, at(1).millisecondsSinceEpoch);
    expect((await pendingThreadReads(db, g)).containsKey(n), isFalse);
  });

  test('a state for an unknown conversation is ignored', () async {
    final payload = ReadStatePayload(
      conversationId: 'nope',
      readUpTo: 5,
      threadRoot: 'root',
    );
    expect(
      await applyThreadReadState(db, payload, selfIdentityId: me),
      isFalse,
    );
    expect(await pendingThreadReads(db, 'nope'), isEmpty);
  });
}
