// MessageSearchController (package S19): parsed query, problems, result
// rows with conversation, sender and thread titles, the preset scope and
// the `ask:` switch. arch-canvas-search-ask.md section 2.

import 'package:calltype/features/search/search_controller.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const me = 'a0000000-0000-4000-8000-000000000001';
const jana = 'b0000000-0000-4000-8000-000000000001';
const dev = '20000000-0000-4000-8000-000000000001';

void main() {
  late AppDatabase db;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db
        .into(db.contacts)
        .insert(
          ContactsCompanion.insert(
            deviceId: jana,
            userHandle: 'CT-JANA-0001',
            displayName: const Value('Jana'),
            identityKey: Uint8List(0),
            addedAt: DateTime.utc(2026),
          ),
        );
    await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: dev,
            type: 'group',
            title: const Value('dev'),
          ),
        );
    await db
        .into(db.threads)
        .insert(
          ThreadsCompanion.insert(
            conversationId: dev,
            rootId: 'root',
            title: const Value('Build failure'),
            createdAt: DateTime.utc(2026, 11, 20),
          ),
        );
    for (final (id, thread, sender, at) in [
      ('root', null, jana, 1),
      ('r1', 'root', me, 2),
      ('m', null, jana, 3),
    ]) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              conversationId: dev,
              senderId: sender,
              body: Value('deploy $id https://jay.zcloud.cz'),
              threadRootId: Value(thread),
              createdAt: DateTime.utc(2026, 11, 20, at),
            ),
          );
    }
  });
  tearDown(() => db.close());

  MessageSearchController controller({SearchScope? scope}) {
    final c = MessageSearchController(
      database: db,
      selfIdentityId: me,
      selfNames: const ['Martin'],
      scope: scope,
    );
    addTearDown(c.dispose);
    return c;
  }

  test(
    'rows carry conversation, sender and thread titles, newest first',
    () async {
      final c = controller();
      await c.search('deploy has:link');
      expect(c.rows.map((r) => r.hit.messageId), ['m', 'r1', 'root']);
      final reply = c.rows[1];
      expect(reply.conversationTitle, 'dev');
      expect(reply.senderName, 'Martin');
      expect(reply.threadTitle, 'Build failure');
      expect(c.rows.first.senderName, 'Jana');
      expect(c.problems, isEmpty);
      expect(c.truncated, isFalse);
    },
  );

  test('problems are reported and give no rows', () async {
    final c = controller();
    await c.search('deploy from:@Nobody before:2026-13-01');
    expect(c.rows, isEmpty);
    expect(c.problems.map((p) => p.kind).toSet(), {SearchProblemKind.badDate});
    await c.search('deploy from:@Nobody');
    expect(c.problems.single.kind, SearchProblemKind.unresolvedSender);
  });

  test('a preset thread scope and in:thread', () async {
    final c = controller(
      scope: const SearchScope(conversationId: dev, threadRootId: 'root'),
    );
    await c.search('deploy');
    expect(c.rows.map((r) => r.hit.messageId), ['r1', 'root']);
    c.setScope(null);
    await c.search('deploy in:thread');
    expect(c.rows.map((r) => r.hit.messageId), ['r1']);
  });

  test('an ask: input searches nothing (Enter opens the review)', () async {
    final c = controller();
    await c.search('ask:@Builder deploy');
    expect(c.isAsk, isTrue);
    expect(c.rows, isEmpty);
  });

  test('the answer of a superseded query is dropped', () async {
    final c = controller();
    final first = c.search('deploy root');
    final second = c.search('deploy r1');
    await Future.wait([first, second]);
    expect(c.rows.map((r) => r.hit.messageId), ['r1']);
    final s = await c.suggestions('ja');
    expect(s.people.single.id, jana);
  });
}
