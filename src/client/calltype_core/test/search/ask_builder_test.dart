// The `ask:` builder (arch-canvas-search-ask.md 3.1, 3.2): deterministic
// budget (51st message, 21st source, 16 KiB, Unicode), line format,
// boundaries and default selection, send-time drops, exclusions. AC-F8,
// AC-F10, AC-F13.

import 'dart:convert';

import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/spaces/lost_channels.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_protocol/messaging/ask.dart';
import 'package:calltype_protocol/messaging/form.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const me = '00000000-0000-4000-8000-00000000000a';
const jana = '00000000-0000-4000-8000-00000000000b';
const botId = '00000000-0000-4000-8000-00000000000d';
const withBot = '20000000-0000-4000-8000-000000000001';
const noBot = '20000000-0000-4000-8000-000000000002';
const unknownJoin = '20000000-0000-4000-8000-000000000003';
const biz = '20000000-0000-4000-8000-000000000004';

const builder = BotRef(identityId: botId, name: 'Builder');
final joined = DateTime.utc(2026, 11, 10);

class FakeRoster implements AskRoster {
  final members = <String, AskMembership>{};
  var calls = 0;

  @override
  Future<AskMembership> botMembership(String conv, String bot) async {
    calls++;
    return members[conv] ?? AskMembership.none;
  }
}

String convId(int i) =>
    '30000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';

void main() {
  late AppDatabase db;
  late FakeRoster roster;
  var order = 0;

  Future<void> conv(String id, String type, {String? title, String? org}) => db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          id: id,
          type: type,
          title: Value(title),
          organizationId: Value(org),
        ),
        mode: InsertMode.insertOrIgnore,
      );

  Future<void> add(
    String id,
    String body, {
    String c = withBot,
    String sender = jana,
    DateTime? at,
    String type = 'text',
  }) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: id,
          conversationId: c,
          senderId: sender,
          body: Value(body),
          type: Value(type),
          createdAt:
              at ?? DateTime.utc(2026, 11, 20).add(Duration(minutes: order++)),
        ),
      );

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    order = 0;
    roster = FakeRoster()
      ..members[withBot] = AskMembership(member: true, joinedAt: joined)
      ..members[unknownJoin] = const AskMembership(member: true);
    await db
        .into(db.contacts)
        .insert(
          ContactsCompanion.insert(
            deviceId: jana,
            userHandle: 'CT-JANA-0001',
            displayName: const Value('Jana'),
            identityKey: Uint8List(32),
            addedAt: DateTime.utc(2026),
          ),
        );
    await conv(withBot, 'group', title: 'sales');
    await conv(noBot, 'group', title: 'hr');
    await conv(unknownJoin, 'group', title: 'misc');
    await conv(biz, 'group', title: 'Acme', org: 'org-1');
    await conv(jana, 'direct');
    await conv(botId, 'direct');
  });
  tearDown(() => db.close());

  Future<SearchDirectory> dir() =>
      SearchDirectory.load(db, selfIdentityId: me, selfNames: const ['Martin']);

  Future<AskPreview> preview(String q, {BotRunDataNote? data}) async {
    final query = SearchQuery.parse(q, now: DateTime(2026, 12, 9, 12));
    return AskBuilder(
      search: MessageSearch(
        source: DriftMessageSource(db),
        directory: await dir(),
      ),
      roster: roster,
    ).preview(query: query, bot: builder, data: data);
  }

  Future<AskOutgoing> send(AskPreview p) async => AskBuilder.finalize(
    p,
    current: await dir(),
    source: DriftMessageSource(db),
  );

  test('line format, header, wire object, oldest first, local time', () async {
    final t = DateTime(2026, 11, 28, 14, 2);
    await add('m1', 'Standard plan\nstays at 9 EUR', at: t.toUtc());
    await add(
      'm2',
      'Agreed, pricing',
      sender: me,
      at: t.add(const Duration(minutes: 3)).toUtc(),
    );
    final p = await preview('ask: pricing plan in:#sales');
    expect(p.question, 'pricing plan');
    expect(p.query, 'in:#sales');
    expect(p.items.map((i) => i.line), [
      '[sales 2026-11-28 14:02] Jana: Standard plan stays at 9 EUR',
      '[sales 2026-11-28 14:05] Martin: Agreed, pricing',
    ]);
    expect(p.dataUnknown, isTrue);
    final out = await send(p);
    expect(
      out.body,
      'pricing plan\n---\n[History excerpt: 2 messages]\n'
      '[sales 2026-11-28 14:02] Jana: Standard plan stays at 9 EUR\n'
      '[sales 2026-11-28 14:05] Martin: Agreed, pricing',
    );
    final ask = parseAskRequest(out.ask, body: out.body)!;
    expect(ask.count, 2);
    expect(ask.sources.single.conversationId, withBot);
    expect(ask.sources.single.title, 'sales');
    expect(ask.query, 'in:#sales');
    expect(out.botId, botId);
  });

  test('a thread line names the thread', () async {
    await db
        .into(db.threads)
        .insert(
          ThreadsCompanion.insert(
            conversationId: withBot,
            rootId: 'root',
            title: const Value('Pricing'),
            createdAt: DateTime.utc(2026, 11, 20),
          ),
        );
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'r',
            conversationId: withBot,
            senderId: jana,
            body: const Value('in thread pricing'),
            threadRootId: const Value('root'),
            createdAt: DateTime.utc(2026, 11, 21),
          ),
        );
    final p = await preview('ask: pricing');
    expect(p.items.single.line, contains('[sales > Pricing '));
  });

  test('budget: the 51st message is cut and marked truncated', () async {
    for (var i = 0; i < 51; i++) {
      await add('m$i', 'budget $i');
    }
    final p = await preview('ask: budget');
    expect(p.items, hasLength(maxAskMessages));
    expect(p.truncated, isTrue);
    expect(p.items.first.messageId, 'm1', reason: 'newest 50 kept');
    final exact = await preview('ask: budget before:2026-11-20');
    expect(exact.items, isEmpty);
  });

  test('budget: exactly 50 is not truncated', () async {
    for (var i = 0; i < 50; i++) {
      await add('m$i', 'budget $i');
    }
    final p = await preview('ask: budget');
    expect(p.items, hasLength(50));
    expect(p.truncated, isFalse);
  });

  test('budget: a hit from a 21st source is skipped', () async {
    for (var i = 0; i < 21; i++) {
      await conv(convId(i), 'group', title: 'c$i');
      roster.members[convId(i)] = AskMembership(member: true, joinedAt: joined);
      await add('m$i', 'topic', c: convId(i));
    }
    // A newer hit in an already counted source is still taken.
    await add('late', 'topic', c: convId(20));
    final p = await preview('ask: topic');
    final convs = p.items.map((i) => i.conversationId).toSet();
    expect(convs, hasLength(maxAskSources));
    expect(convs, isNot(contains(convId(0))), reason: 'oldest skipped');
    expect(p.truncated, isTrue);
    expect(p.items, hasLength(21));
  });

  test('budget: 16 KiB of lines and 1000 characters per message', () async {
    for (var i = 0; i < 30; i++) {
      await add('m$i', 'x${'a' * 1200}');
    }
    final p = await preview('ask: x');
    expect(p.items.every((i) => i.text.length == maxAskLineChars), isTrue);
    expect(p.items.every((i) => i.cut), isTrue);
    final bytes = utf8.encode(p.items.map((i) => i.line).join('\n')).length;
    expect(bytes, lessThanOrEqualTo(maxAskExcerptBytes));
    expect(bytes + 1100, greaterThan(maxAskExcerptBytes));
    expect(p.truncated, isTrue);
    expect(p.bytes, bytes);
  });

  test(
    'Unicode: four-byte characters are never split and count as bytes',
    () async {
      for (var i = 0; i < 10; i++) {
        await add('m$i', 'x ${'😀' * 700}');
      }
      final p = await preview('ask: x');
      for (final i in p.items) {
        expect(i.text.length, lessThanOrEqualTo(maxAskLineChars));
        expect(() => utf8.encode(i.line), returnsNormally);
        expect(i.text.runes.last, '😀'.runes.single);
      }
      expect(
        utf8.encode(p.items.map((i) => i.line).join('\n')).length,
        lessThanOrEqualTo(maxAskExcerptBytes),
      );
      expect(p.items.length, lessThan(10));
      expect(p.truncated, isTrue);
    },
  );

  test('deterministic for the same data', () async {
    final t = DateTime.utc(2026, 11, 25);
    await add('b', 'same time', at: t);
    await add('a', 'same time', at: t);
    await add('c', 'same time', at: t);
    final one = await preview('ask: same');
    final two = await preview('ask: same');
    expect(one.items.map((i) => i.line), two.items.map((i) => i.line));
    expect(one.items.map((i) => i.messageId), ['a', 'b', 'c']);
  });

  test('AC-F8: boundaries and the default selection', () async {
    await add('before', 'deal', at: joined.subtract(const Duration(days: 1)));
    await add('after', 'deal', at: joined.add(const Duration(days: 1)));
    await add('hr', 'deal', c: noBot);
    await add('misc', 'deal', c: unknownJoin);
    await add('dm', 'deal', c: jana);
    await add('own', 'deal', c: botId, sender: me);
    final p = await preview('ask: deal');
    Map<String, AskBoundary> byId() => {
      for (final i in p.items) i.messageId: i.boundary,
    };
    expect(byId(), {
      'before': AskBoundary.beforeBotJoined,
      'after': AskBoundary.botIsMember,
      'hr': AskBoundary.botNotMember,
      'misc': AskBoundary.botNotMember,
      'dm': AskBoundary.otherPersonDirect,
      'own': AskBoundary.botIsMember,
    });
    expect(p.selectedItems.map((i) => i.messageId).toSet(), {'after', 'own'});
    expect(p.sources.where((s) => s.included).map((s) => s.boundary).toSet(), {
      AskBoundary.botIsMember,
    });
    // sales splits into two sources by boundary.
    expect(p.sources.where((s) => s.conversationId == withBot), hasLength(2));

    // A source that is off is never sent; switching it on sends it.
    final off = await send(p);
    expect(off.body, isNot(contains('hr ')));
    expect(off.sent.map((i) => i.messageId).toSet(), {'after', 'own'});
    final hrKey = p.sources.firstWhere((s) => s.conversationId == noBot).key;
    final on = await send(p.withSource(hrKey, included: true));
    expect(on.sent.map((i) => i.messageId), contains('hr'));
    // A single line can be removed.
    final less = await send(p.withoutItem('own'));
    expect(less.sent.map((i) => i.messageId), ['after']);
  });

  test('data note: declared or unknown', () async {
    await add('m', 'deal');
    final p = await preview(
      'ask: deal',
      data: const BotRunDataNote(
        processing: BotDataProcessing.remote,
        retention: BotDataRetention.session,
      ),
    );
    expect(p.dataUnknown, isFalse);
    expect(AskPreview.never, contains(AskExclusion.businessConversations));
  });

  test(
    'AC-F10: business content never, even when named or switched on',
    () async {
      await add('b', 'invoice', c: biz);
      await add('t', 'invoice');
      expect((await preview('ask: invoice in:"Acme"')).items, isEmpty);
      final p = await preview('ask: invoice');
      expect(p.items.map((i) => i.messageId), ['t']);
      var all = p;
      for (final s in p.sources) {
        all = all.withSource(s.key, included: true);
      }
      expect((await send(all)).body, isNot(contains('Acme')));
    },
  );

  test('sensitive form rows and form values never reach the excerpt', () async {
    final secret = FormRequest(
      id: 'f',
      title: 'invoice key',
      fields: const [
        BotFormField(id: 'k', label: 'Key', type: FormFieldType.secret),
      ],
      expiresAt: DateTime.utc(2030),
    );
    await add('f', secret.encode(), type: formMessageType);
    await add(
      's',
      '{"title":"invoice","values":{"k":"hunter2"}}',
      type: formSummaryMessageType,
    );
    await add('ok', 'invoice sent');
    final p = await preview('ask: invoice has:form');
    expect(p.items, isEmpty);
    final q = await preview('ask: invoice');
    expect(q.items.map((i) => i.messageId), ['ok']);
  });

  test(
    'AC-F13: the send-time pass drops a message deleted and a '
    'conversation left or turned business since the preview, never adds',
    () async {
      await add('keep', 'deal');
      await add('del', 'deal');
      await add('turns', 'deal', c: noBot);
      roster.members[noBot] = AskMembership(member: true, joinedAt: joined);
      final p = await preview('ask: deal');
      expect(p.selectedItems, hasLength(3));
      // New matching rows after the preview must not appear.
      await add('new', 'deal');
      await (db.update(db.messages)..where((m) => m.id.equals('del'))).write(
        const MessagesCompanion(deleted: Value(true)),
      );
      await (db.update(db.conversations)..where((c) => c.id.equals(noBot)))
          .write(const ConversationsCompanion(organizationId: Value('org')));
      final out = await send(p);
      expect(out.sent.map((i) => i.messageId), ['keep']);
      expect(out.dropped.map((i) => i.messageId).toSet(), {'del', 'turns'});
      expect(out.body, isNot(contains('new')));
      expect(parseAskRequest(out.ask, body: out.body)!.count, 1);
    },
  );

  test('a left space conversation is never part of the excerpt', () async {
    const space = '10000000-0000-4000-8000-000000000001';
    await db
        .into(db.spaces)
        .insert(
          SpacesCompanion.insert(
            id: space,
            role: 'member',
            deleted: const Value(true),
          ),
        );
    await (db.update(db.conversations)..where((c) => c.id.equals(withBot)))
        .write(const ConversationsCompanion(spaceId: Value(space)));
    await add('m', 'deal');
    expect((await preview('ask: deal')).items, isEmpty);
  });

  test('a lost private channel of an active space is never part of the '
      'excerpt, at preview or at send', () async {
    const space = '10000000-0000-4000-8000-000000000002';
    await db
        .into(db.spaces)
        .insert(SpacesCompanion.insert(id: space, role: 'member'));
    await (db.update(db.conversations)..where((c) => c.id.equals(withBot)))
        .write(const ConversationsCompanion(spaceId: Value(space)));
    await add('m', 'deal');
    final p = await preview('ask: deal');
    expect(p.items, isNotEmpty);
    // Removed from the private channel after the preview.
    await db
        .into(db.backupState)
        .insert(
          BackupStateCompanion.insert(
            key: '$lostChannelKeyPrefix$withBot',
            value: '1',
          ),
        );
    expect((await preview('ask: deal')).items, isEmpty);
    final out = await send(p);
    expect(out.sent, isEmpty);
    expect(out.body, 'deal', reason: 'the question alone');
  });

  test('no filter and no hit: only the question is sent', () async {
    final p = await preview('ask: anything at all?');
    expect(p.items, isEmpty);
    expect(p.excerptEmpty, isTrue);
    final out = await send(p);
    expect(out.body, 'anything at all?');
    expect(parseAskRequest(out.ask, body: out.body)!.count, 0);
  });

  test(
    'an excerpt never goes without the ask marker: a question too big for it '
    'sends the question alone',
    () async {
      await add('m', 'deal');
      final p = await preview('ask: what about the deal in:#sales');
      expect(p.selectedItems, isNotEmpty);
      // Control characters are escaped as six bytes each: no ask object
      // can carry this question, so the excerpt must be dropped.
      final big = AskPreview(
        bot: p.bot,
        data: p.data,
        question: 'a${'\u0001' * 1999}',
        query: p.query,
        sources: p.sources,
        items: p.items,
        truncated: p.truncated,
      );
      final out = await send(big);
      expect(out.ask, isNull);
      expect(out.sent, isEmpty);
      expect(out.dropped, isNotEmpty);
      expect(out.body, big.question);
    },
  );

  test('an empty or too long question is refused', () async {
    expect(() => preview('ask: in:#sales'), throwsA(isA<AskBuildException>()));
    expect(
      () => preview('ask: ${'q' * (maxAskQuestionLength + 1)}'),
      throwsA(isA<AskBuildException>()),
    );
  });
}
