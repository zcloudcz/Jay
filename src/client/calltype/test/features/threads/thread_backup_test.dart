// The `threads` backup section and the `thread` key of backed-up messages
// (arch-threads.md section 3): round trip, merge with a device that already
// has the thread, and a file whose section did not survive.
import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/threads/thread_log.dart';
import 'package:calltype/features/threads/thread_outbox.dart';
import 'package:calltype/features/threads/thread_store.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const me = 'me';
const g = 'g';

Future<AppDatabase> source() async {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          id: g,
          type: 'group',
          title: const Value('release'),
        ),
      );
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: 'root',
          conversationId: g,
          senderId: 'bob',
          body: const Value('Who does it?'),
          createdAt: DateTime.utc(2026, 12, 9, 10),
        ),
      );
  await db.transaction(() async {
    await insertOwnThreadEvent(
      db,
      conversationId: g,
      root: 'root',
      event: ThreadEvent.start,
      title: 'Release',
      selfIdentityId: me,
      language: 'en',
      id: 'ev-start',
      createdAt: DateTime.utc(2026, 12, 9, 10, 1),
    );
    await insertOwnThreadEvent(
      db,
      conversationId: g,
      root: 'root',
      event: ThreadEvent.rename,
      title: 'Release 1.1',
      selfIdentityId: me,
      language: 'en',
      id: 'ev-rename',
      createdAt: DateTime.utc(2026, 12, 9, 10, 2),
    );
  });
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: 'reply',
          conversationId: g,
          senderId: 'carol',
          body: const Value('I can'),
          status: const Value('delivered'),
          createdAt: DateTime.utc(2026, 12, 9, 10, 3),
          threadRootId: const Value('root'),
        ),
      );
  await recountThreadReplies(db, g, 'root');
  await (db.update(db.messages)..where((m) => m.status.equals('sending')))
      .write(const MessagesCompanion(status: Value('sent')));
  await (db.update(
    db.threads,
  )).write(const ThreadsCompanion(notify: Value('all'), unreadCount: Value(1)));
  return db;
}

Future<AppDatabase> empty() async =>
    AppDatabase.forTesting(NativeDatabase.memory());

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  test('round trip: rows, lines, registers, log and the thread key', () async {
    final src = await source();
    final data =
        jsonDecode(jsonEncode(await buildBackupData(src)))
            as Map<String, dynamic>;
    final messages = <String, Map<String, dynamic>>{
      for (final m in data['messages'] as List)
        (m as Map)['id'] as String: m as Map<String, dynamic>,
    };
    expect(messages['reply']!['thread'], {'v': 1, 'root': 'root'});
    expect(
      messages['ev-rename']!['type'],
      'text',
      reason: 'an old app restores the readable line',
    );
    expect(messages['ev-rename']!['thread'], {
      'v': 1,
      'root': 'root',
      'event': 'rename',
      'title': 'Release 1.1',
      'seq': 2,
    });
    expect(messages['root']!.containsKey('thread'), isFalse);
    expect(data['threads'], hasLength(1));

    final dst = await empty();
    await importBackup(dst, data);
    final t = (await threadRow(dst, g, 'root'))!;
    expect(
      (t.title, t.createdBy, t.startEventId, t.titleSeq, t.titleEventId),
      ('Release 1.1', me, 'ev-start', 2, 'ev-rename'),
    );
    expect((t.replyCount, t.notify, t.unreadCount), (1, 'all', 0));
    final rows = {
      for (final m in await dst.select(dst.messages).get()) m.id: m,
    };
    expect(rows['ev-start']!.type, threadEventMessageType);
    expect(rows['ev-rename']!.threadRootId, 'root');
    expect(rows['reply']!.threadRootId, 'root');
    expect(rows['root']!.threadRootId, isNull);
    expect(
      (await loadThreadLog(dst, g, 'root')).events.map((e) => e.id),
      unorderedEquals(['ev-start', 'ev-rename']),
    );
    await src.close();
    await dst.close();
  });

  test('merge: logs are united, the greater register wins, local notify '
      'stays', () async {
    final src = await source();
    final data = jsonDecode(jsonEncode(await buildBackupData(src)));
    final dst = await source();
    // The device already saw a newer archive and chose `none`.
    await dst.transaction(
      () => insertOwnThreadEvent(
        dst,
        conversationId: g,
        root: 'root',
        event: ThreadEvent.archive,
        selfIdentityId: me,
        language: 'en',
        id: 'ev-archive',
      ),
    );
    await (dst.update(
      dst.threads,
    )).write(const ThreadsCompanion(notify: Value('none')));
    await importBackup(dst, data);
    final t = (await threadRow(dst, g, 'root'))!;
    expect((t.title, t.archived, t.notify), ('Release 1.1', true, 'none'));
    expect((await loadThreadLog(dst, g, 'root')).events, hasLength(3));
    await src.close();
    await dst.close();
  });

  test('a file without the threads section still gives every thread '
      'message a row; corrupt rows are skipped', () async {
    final src = await source();
    final data =
        jsonDecode(jsonEncode(await buildBackupData(src)))
            as Map<String, dynamic>;
    data['threads'] = [
      {'conversationId': g},
      'nonsense',
      {'conversationId': 'unknown', 'rootId': 'x', 'createdAt': '2026-01-01'},
    ];
    final dst = await empty();
    await importBackup(dst, data);
    final t = (await threadRow(dst, g, 'root'))!;
    expect(t.replyCount, 1);
    expect(await threadRow(dst, 'unknown', 'x'), isNull);
    expect(ThreadLog.decode(null).events, isEmpty);
    await src.close();
    await dst.close();
  });
}
