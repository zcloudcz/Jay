// The thread keys of an outgoing reply (arch-threads.md section 1): the
// automatic `replyTo` quote of the root must come from THIS conversation.
import 'package:calltype/features/threads/thread_outbox.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const g = 'g';
const other = 'other';

void main() {
  late AppDatabase db;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    for (final id in [g, other]) {
      await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(id: id, type: 'group'));
    }
  });

  tearDown(() => db.close());

  Future<Message> reply(String root) async {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'reply',
            conversationId: g,
            senderId: 'me',
            body: const Value('my answer'),
            createdAt: DateTime.utc(2026, 12, 11),
            threadRootId: Value(root),
          ),
        );
    return (db.select(
      db.messages,
    )..where((m) => m.id.equals('reply'))).getSingle();
  }

  test('a root from another conversation contributes neither text nor '
      'sender to the quote', () async {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'foreign',
            conversationId: other,
            senderId: 'carol',
            body: const Value('private plans'),
            createdAt: DateTime.utc(2026, 12, 10),
          ),
        );
    final keys = await threadPayloadKeys(db, await reply('foreign'), extra: {});
    final quote = keys['replyTo'] as Map;
    expect(quote['id'], 'foreign');
    expect(quote['preview'], isNot(contains('private')));
    expect(quote['senderId'], isNot('carol'));
  });

  test('a root of this conversation is quoted', () async {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'root',
            conversationId: g,
            senderId: 'bob',
            body: const Value('the question'),
            createdAt: DateTime.utc(2026, 12, 10),
          ),
        );
    final keys = await threadPayloadKeys(db, await reply('root'), extra: {});
    final quote = keys['replyTo'] as Map;
    expect(quote['preview'], 'the question');
    expect(quote['senderId'], 'bob');
  });
}
