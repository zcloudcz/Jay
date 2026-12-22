import 'dart:convert';

import 'package:calltype/features/chat/attachment.dart';
import 'package:calltype/features/media/media_gallery.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'media_auto_policy_test.dart' show policyInfo;

void main() {
  late AppDatabase db;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(id: 'chat', type: 'group'));
  });
  tearDown(() => db.close());

  Future<Message> row(
    String id, {
    String type = 'media',
    String? body,
    int second = 0,
    bool deleted = false,
    String? thread,
  }) async {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: id,
            conversationId: 'chat',
            senderId: 'peer',
            createdAt: DateTime.utc(2026, 12, 22, 12, 0, second),
            type: Value(type),
            body: Value(body ?? policyInfo().encode()),
            deleted: Value(deleted),
            threadRootId: Value(thread),
          ),
        );
    return (db.select(db.messages)..where((m) => m.id.equals(id))).getSingle();
  }

  test(
    'long history reuses encoded descriptors and invalidates edits and deletions',
    () async {
      final original = await row(
        'seed',
        type: 'file',
        body: Attachment(name: 'original.png', bytes: Uint8List(4096)).encode(),
      );
      final rows = List.generate(
        500,
        (i) => original.copyWith(
          id: '$i',
          createdAt: original.createdAt.add(Duration(seconds: i)),
        ),
      );
      final source = MediaGallerySource(rows);
      addTearDown(source.dispose);
      final before = source.items;
      final added = original.copyWith(
        id: 'extra',
        createdAt: original.createdAt.add(const Duration(days: 1)),
      );
      source.updateMessages([
        added,
        ...rows.map((r) => r.copyWith(status: 'read')),
      ]);
      expect(source.items, [...before, isA<InlineImageItem>()]);
      final edited = original.copyWith(
        id: '0',
        body: Value(
          Attachment(name: 'edited.png', bytes: Uint8List(1)).encode(),
        ),
      );
      source.updateMessages([
        edited,
        rows[1].copyWith(deleted: true),
        ...rows.skip(2),
      ]);
      expect(source.items.first.name, 'edited.png');
      expect(source.items[1], same(before[2]));
      expect(source.items.length, 499);
      source.updateMessages(rows);
      expect(source.items[1], isNot(same(before[1])));
      expect(source.items[2], same(before[2]));
    },
  );

  test(
    'builder chronological mixed items, no deleted/voice/audio/file/corrupt items',
    () async {
      final inline = Attachment(
        name: 'photo.PNG',
        bytes: Uint8List.fromList([1, 2, 3]),
      );
      final rows = [
        await row(
          'video',
          second: 2,
          body: policyInfo(kind: MediaKind.video).encode(),
        ),
        await row('inline', type: 'file', second: 0, body: inline.encode()),
        await row('image', second: 1),
        await row('deleted', deleted: true),
        await row('voice', body: policyInfo(kind: MediaKind.voice).encode()),
        await row('audio', body: policyInfo(kind: MediaKind.audio).encode()),
        await row('file', body: policyInfo(kind: MediaKind.file).encode()),
        await row(
          'pdf',
          type: 'file',
          body: Attachment(name: 'doc.pdf', bytes: Uint8List(0)).encode(),
        ),
        await row('broken', type: 'file', body: 'invalid JSON'),
        await row(
          'expired',
          second: 3,
          body: policyInfo(expiresAt: DateTime.utc(2020)).encode(),
        ),
      ];
      final items = buildGalleryItems(rows);
      expect(items.map((i) => i.messageId), [
        'inline',
        'image',
        'video',
        'expired',
      ]);
      expect(items.first, isA<InlineImageItem>());
      expect((items.first as InlineImageItem).attachment.bytes, inline.bytes);
      expect(items[2].name, 'picture.jpg');
      expect(items[2].senderId, 'peer');
      expect(
        buildGalleryItems([...rows, rows.first]).length,
        4,
        reason: 'ids deduplicated',
      );
    },
  );

  test(
    'equal-second burst preserves reverse ChatController input order',
    () async {
      final first = await row('z-first');
      final second = await row('a-second');
      expect(buildGalleryItems([second, first]).map((i) => i.messageId), [
        'z-first',
        'a-second',
      ]);
      final single = MediaGallerySource.fromItems(buildGalleryItems([first]));
      final session = MediaGallerySession(
        source: single,
        initialMessageId: first.id,
      );
      expect(session.current!.messageId, first.id);
      session.dispose();
      single.dispose();
    },
  );

  test(
    'inline descriptors decode only on access and do not retain bytes',
    () async {
      final inline = Attachment(
        name: 'photo.png',
        bytes: Uint8List(Attachment.maxBytes),
        caption: 'A caption',
      );
      final rows = [
        for (var i = 0; i < 24; i++)
          await row('inline-$i', type: 'file', body: inline.encode()),
      ];
      final source = MediaGallerySource(rows);
      addTearDown(source.dispose);
      final item = source.items.first as InlineImageItem;
      expect(item.name, inline.name);
      final loaded = item.attachment;
      expect(loaded.bytes, inline.bytes);
      expect(loaded.caption, inline.caption);
      loaded.bytes[0] = 7;
      expect(
        item.attachment.bytes[0],
        0,
        reason: 'source does not own or cache the page byte buffer',
      );
      source.updateMessages(rows);
      expect((source.items.first as InlineImageItem).attachment.bytes[0], 0);
    },
  );

  test(
    'lazy inline validation still excludes malformed and oversized data',
    () async {
      final rows = [
        for (final (id, body) in [
          ('bad-base64', '{"name":"photo.png","data":"!invalid!"}'),
          ('bad-name', '{"name":"../photo.png","data":"AA=="}'),
          ('bad-type', '{"name":"photo.png","data":123}'),
          (
            'too-big',
            jsonEncode({
              'name': 'photo.png',
              'data': base64Encode(Uint8List(Attachment.maxBytes + 1)),
            }),
          ),
        ])
          await row(id, type: 'file', body: body),
      ];
      expect(buildGalleryItems(rows), isEmpty);
    },
  );

  test('caller scope stays separate for timeline and thread', () async {
    final main = await row('main');
    final reply = await row('reply', thread: 'thread-root');
    expect(buildGalleryItems([main]).single.messageId, 'main');
    expect(buildGalleryItems([reply]).single.messageId, 'reply');
  });

  test(
    'session navigation bounds, live append preserves id, deletion moves safely',
    () async {
      final a = await row('a', second: 1);
      final b = await row('b', second: 2);
      final source = MediaGallerySource([b, a]);
      final session = MediaGallerySession(
        source: source,
        initialMessageId: 'b',
      );
      addTearDown(source.dispose);
      addTearDown(session.dispose);
      expect(session.index, 1);
      session.next();
      expect(session.index, 1);
      final backdated = await row('new', second: 0);
      source.updateMessages([backdated, a, b]);
      expect(session.current!.messageId, 'b');
      expect(session.items.map((i) => i.messageId), ['a', 'b', 'new']);
      session.first();
      session.previous();
      expect(session.index, 0);
      session.last();
      expect(session.current!.messageId, 'new');
      session.previous();
      expect(session.current!.messageId, 'b');
      source.updateMessages([a, backdated]);
      expect(session.current!.messageId, 'new');
      source.updateMessages([]);
      expect(session.current, isNull);
      session.last();
      expect(session.index, 0);
    },
  );
}
