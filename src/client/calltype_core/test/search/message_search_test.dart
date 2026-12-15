// The matcher over an in-memory drift database (arch-canvas-search-ask.md
// 2.2): each filter alone and combined, scopes including space and thread,
// local date edges, every `has:`, diacritics, excluded rows. AC-F6, AC-F7.

import 'dart:convert';

import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_protocol/media/media_info.dart';
import 'package:calltype_protocol/messaging/form.dart';
import 'package:calltype_protocol/messaging/poll.dart';
import 'package:calltype_protocol/messaging/thread.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const me = '00000000-0000-4000-8000-00000000000a';
const jana = '00000000-0000-4000-8000-00000000000b';
const petr = '00000000-0000-4000-8000-00000000000c';
const bot = '00000000-0000-4000-8000-00000000000d';
const space = '10000000-0000-4000-8000-000000000001';
const sales = '20000000-0000-4000-8000-000000000001';
const dev = '20000000-0000-4000-8000-000000000002';
const team = '20000000-0000-4000-8000-000000000003';
const biz = '20000000-0000-4000-8000-000000000004';

MediaInfo media(MediaKind kind, {String? caption}) => MediaInfo(
  id: '0b0b0b0b-0000-4000-8000-000000000001',
  kind: kind,
  name: 'x.bin',
  mime: 'application/octet-stream',
  size: 10,
  sha256: Uint8List(32),
  key: Uint8List(32),
  nonce: Uint8List(7),
  expiresAt: DateTime.utc(2027),
  caption: caption,
);

Future<void> seed(AppDatabase db) async {
  Future<void> conv(
    String id,
    String type, {
    String? title,
    String? spaceId,
    String? org,
  }) => db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          id: id,
          type: type,
          title: Value(title),
          spaceId: Value(spaceId),
          organizationId: Value(org),
        ),
      );
  Future<void> contact(
    String id,
    String handle,
    String name, {
    bool b = false,
  }) => db
      .into(db.contacts)
      .insert(
        ContactsCompanion.insert(
          deviceId: id,
          userHandle: handle,
          displayName: Value(name),
          identityKey: Uint8List(32),
          addedAt: DateTime.utc(2026),
          isBot: Value(b),
        ),
      );
  await contact(jana, 'CT-JANA-0001', 'Jana Nová');
  await contact(petr, 'CT-PETR-0001', 'Petr');
  await contact(bot, 'CT-B0T0-0001', 'Builder', b: true);
  await db
      .into(db.spaceMembers)
      .insert(
        SpaceMembersCompanion.insert(
          spaceId: space,
          deviceId: me,
          role: 'owner',
          userHandle: 'CT-ME00-0001',
          displayName: const Value('Martin'),
        ),
      );
  await db
      .into(db.spaces)
      .insert(
        SpacesCompanion.insert(
          id: space,
          role: 'owner',
          stateJson: const Value('{"v":1,"name":"Studio"}'),
        ),
      );
  await conv(sales, 'group', title: 'sales', spaceId: space);
  await conv(dev, 'group', title: 'dev', spaceId: space);
  await conv(team, 'group', title: 'Team chat');
  await conv(biz, 'group', title: 'Acme support', org: 'org-1');
  await conv(jana, 'direct');
  await conv(bot, 'direct');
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
}

void main() {
  late AppDatabase db;
  var order = 0;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    order = 0;
    await seed(db);
  });
  tearDown(() => db.close());

  Future<void> add(
    String id,
    String? body, {
    String conv = team,
    String sender = jana,
    String type = 'text',
    bool deleted = false,
    DateTime? at,
    String? thread,
    String? actions,
  }) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: id,
          conversationId: conv,
          senderId: sender,
          body: Value(body),
          type: Value(type),
          deleted: Value(deleted),
          threadRootId: Value(thread),
          actionsJson: Value(actions),
          createdAt:
              at ?? DateTime.utc(2026, 11, 1).add(Duration(hours: order++)),
        ),
      );

  Future<SearchResult> run(
    String q, {
    SearchScope? scope,
    bool anyWord = false,
  }) async {
    final dir = await SearchDirectory.load(
      db,
      selfIdentityId: me,
      selfNames: const ['Martin'],
    );
    return MessageSearch(source: DriftMessageSource(db), directory: dir).run(
      SearchQuery.parse(q, now: DateTime(2026, 12, 9, 12)),
      scope: scope,
      anyWord: anyWord,
    );
  }

  Future<List<String>> ids(String q, {SearchScope? scope}) async =>
      (await run(q, scope: scope)).hits.map((h) => h.messageId).toList();

  test(
    'words AND, phrases whole, case and diacritics folded, newest first',
    () async {
      await add('a', 'Příliš žluťoučký kůň');
      await add('b', 'PRILIS pozde kun');
      await add('c', 'kůň příliš');
      expect(await ids('prilis kun'), ['c', 'b', 'a']);
      expect(await ids('"prilis zlutoucky"'), ['a']);
      expect(await ids('"kun prilis"'), ['c']);
      final hit = (await run('ŽLUŤOUČKÝ')).hits.single;
      expect(
        hit.text.substring(hit.matchRanges.single.$1).startsWith('žluť'),
        isTrue,
      );
      expect((await run('prilis kun', anyWord: true)).hits, hasLength(3));
      expect(await ids('prilis nothing'), isEmpty);
      expect((await run('prilis nothing', anyWord: true)).hits, hasLength(3));
    },
  );

  test('from: me, @name, handle, quoted name; unresolved is empty with a '
      'problem', () async {
    await add('m', 'plan', sender: me);
    await add('j', 'plan', sender: jana);
    await add('p', 'plan', sender: petr);
    expect(await ids('plan from:me'), ['m']);
    expect(await ids('plan from:@Petr'), ['p']);
    expect(await ids('plan from:CT-JANA-0001'), ['j']);
    expect(await ids('plan from:"jana nova"'), ['j']);
    expect(await ids('plan from:me from:@Petr'), ['p', 'm']);
    final none = await run('plan from:@Nobody');
    expect(none.hits, isEmpty);
    expect(none.problems.single.kind, SearchProblemKind.unresolvedSender);
    expect(await ids('from:me'), ['m'], reason: 'a filter alone lists');
  });

  test('in: channel, person, title, space, home, thread, and the preset '
      'scope', () async {
    await add('s', 'x', conv: sales);
    await add('d', 'x', conv: dev);
    await add('t', 'x', conv: team);
    await add('j', 'x', conv: jana, sender: me);
    await add('root', 'x root', conv: dev);
    await add('r1', 'x reply', conv: dev, thread: 'root');
    expect(await ids('x in:#sales'), ['s']);
    expect(await ids('x in:@Jana'), ['j']);
    expect(await ids('x in:@CT-JANA-0001'), ['j']);
    expect(await ids('x in:"team chat"'), ['t']);
    expect(await ids('x in:space:"studio"'), ['r1', 'root', 'd', 's']);
    expect(await ids('x in:home'), ['j', 't']);
    expect(await ids('x in:thread'), ['r1']);
    expect(await ids('x in:#sales in:#dev'), ['r1', 'root', 'd', 's']);
    expect(await ids('x', scope: const SearchScope(conversationId: dev)), [
      'r1',
      'root',
      'd',
    ]);
    expect(
      await ids(
        'x',
        scope: const SearchScope(conversationId: dev, threadRootId: 'root'),
      ),
      ['r1', 'root'],
    );
    final bad = await run('x in:#nowhere');
    expect(bad.hits, isEmpty);
    expect(bad.problems.single.kind, SearchProblemKind.unresolvedScope);
  });

  test('before:/after: use local day boundaries', () async {
    await add('d27', 'x', at: DateTime(2026, 11, 27, 23, 59));
    await add('d28a', 'x', at: DateTime(2026, 11, 28, 0, 0));
    await add('d28b', 'x', at: DateTime(2026, 11, 28, 23, 59));
    await add('d29', 'x', at: DateTime(2026, 11, 29, 0, 0));
    expect(await ids('x before:2026-11-28'), ['d27']);
    expect(await ids('x after:2026-11-28'), ['d29', 'd28b', 'd28a']);
    expect(await ids('x after:2026-11-28 before:2026-11-29'), ['d28b', 'd28a']);
    expect(await ids('x before:2026-13-01'), isEmpty);
  });

  test('every has: alone and combined', () async {
    await add('link', 'see https://jay.zcloud.cz now');
    await add('www', 'www.example.com');
    await add(
      'img',
      media(MediaKind.image, caption: 'beach').encode(),
      type: 'media',
    );
    await add('vid', media(MediaKind.video).encode(), type: 'media');
    await add('aud', media(MediaKind.audio).encode(), type: 'media');
    await add('voice', media(MediaKind.voice).encode(), type: 'media');
    await add('file', media(MediaKind.file).encode(), type: 'media');
    await add('inline', '{"name":"a.pdf","data":"AA=="}', type: 'file');
    await add(
      'poll',
      PollPayload.create(question: 'Lunch?', options: ['a', 'b']).encode(),
      type: pollMessageType,
    );
    final form = FormRequest(
      id: 'f1',
      title: 'Survey',
      fields: const [
        BotFormField(id: 'q', label: 'Q', type: FormFieldType.text),
      ],
      expiresAt: DateTime.utc(2030),
    );
    final secret = FormRequest(
      id: 'f2',
      title: 'API key',
      fields: const [
        BotFormField(id: 'k', label: 'Key', type: FormFieldType.secret),
      ],
      expiresAt: DateTime.utc(2030),
    );
    await add('form', form.encode(), type: formMessageType);
    await add('secret', secret.encode(), type: formMessageType);
    await add('root', 'thread start', conv: dev);
    await add('mention', 'hey @Martin look');
    await add('mention2', 'mail martin@x.cz @Martina');
    await add('button', 'pick one', actions: '[{"id":"a","label":"A"}]');
    // Review 2: the sender calls ANOTHER person "Martin" and picked that
    // person; the id decides, the text is no mention of this identity.
    // The own handle or name elsewhere in such a text still is one.
    await add('other', 'ask @Martin about it');
    await add('otherAndMe', '@Kolega said so, @Martin confirm');
    for (final (id, token) in [('other', 'Martin'), ('otherAndMe', 'Kolega')]) {
      await db
          .into(db.backupState)
          .insert(
            BackupStateCompanion.insert(
              key: '$structuredMentionKeyPrefix$team:$id',
              value: jsonEncode({
                'm': [petr],
                't': [
                  {'id': petr, 'token': token},
                ],
              }),
            ),
          );
    }

    expect(await ids('has:link'), ['www', 'link']);
    expect(await ids('has:image'), ['img']);
    expect(await ids('has:image beach'), ['img']);
    expect(await ids('has:video'), ['vid']);
    expect(await ids('has:audio'), ['voice', 'aud']);
    expect(await ids('has:file'), ['inline', 'file']);
    expect(await ids('has:media'), [
      'inline',
      'file',
      'voice',
      'aud',
      'vid',
      'img',
    ]);
    expect(await ids('has:poll'), ['poll']);
    expect(await ids('has:form'), ['form'], reason: 'sensitive never');
    expect(await ids('has:form survey'), isEmpty, reason: 'no form text');
    expect(await ids('has:thread'), ['root']);
    expect(await ids('has:mention'), ['otherAndMe', 'mention']);
    expect(await ids('has:button'), ['button']);
    expect(await ids('has:poll has:image'), isEmpty);
    expect(await ids('has:link see'), ['link']);
    expect(await ids('has:link in:#dev'), isEmpty);
  });

  test('AC-F7: never sensitive form values, form summaries, control rows, '
      'thread events or deleted rows', () async {
    final secret = FormRequest(
      id: 'f2',
      title: 'API key budget',
      fields: const [
        BotFormField(id: 'k', label: 'Key', type: FormFieldType.secret),
      ],
      expiresAt: DateTime.utc(2030),
    );
    await add('ok', 'budget plan');
    await add('gone', 'budget plan', deleted: true);
    await add('form', secret.encode(), type: formMessageType);
    await add(
      'sum',
      '{"title":"budget","values":{"k":"budget"}}',
      type: formSummaryMessageType,
    );
    await add('edit', 'budget', type: 'edit');
    await add('pin', '{"targetId":"budget"}', type: 'pin');
    await add('evt', '{"title":"budget"}', type: threadEventMessageType);
    await add('call', '{"outcome":"budget"}', type: 'call-event');
    expect(await ids('budget'), ['ok']);
    for (final h in HasFilter.values) {
      final found = await ids('has:${h.name}');
      for (final bad in ['gone', 'form', 'sum', 'edit', 'pin', 'evt', 'call']) {
        expect(found, isNot(contains(bad)), reason: 'has:${h.name}');
      }
    }
  });

  test('business conversations only when named or searched inside', () async {
    await add('t', 'invoice', conv: team);
    await add('b', 'invoice', conv: biz);
    expect(await ids('invoice'), ['t']);
    expect(await ids('invoice in:"Acme support"'), ['b']);
    expect(await ids('invoice in:#Acme support'), isEmpty);
    expect(await ids('invoice in:#"Acme support"'), isEmpty);
    expect(
      await ids('invoice', scope: const SearchScope(conversationId: biz)),
      ['b'],
    );
    expect(await ids('invoice in:home'), ['t']);
  });

  test('pages and the hit limit', () async {
    for (var i = 0; i < 30; i++) {
      await add('m$i', i.isEven ? 'match $i' : 'other $i');
    }
    final dir = await SearchDirectory.load(db, selfIdentityId: me);
    final search = MessageSearch(
      source: DriftMessageSource(db),
      directory: dir,
    );
    final q = SearchQuery.parse('match', now: DateTime(2026, 12, 9));
    final all = await search.run(q, pageSize: 4);
    expect(all.hits, hasLength(15));
    expect(all.truncated, isFalse);
    expect(all.hits.first.messageId, 'm28');
    final cut = await search.run(q, limit: 5, pageSize: 4);
    expect(cut.hits, hasLength(5));
    expect(cut.truncated, isTrue);
  });

  test('suggestions', () async {
    final dir = await SearchDirectory.load(db, selfIdentityId: me);
    final s = SearchSuggestions.of(dir, prefix: 'ja');
    expect(s.people.map((p) => p.id), [jana]);
    expect(
      SearchSuggestions.of(dir, prefix: 'sa').conversations.single.id,
      sales,
    );
    expect(SearchSuggestions.of(dir, prefix: 'm').has, [
      HasFilter.media,
      HasFilter.mention,
    ]);
  });

  test('snippet keeps the match position and marks cut ends', () {
    final text = '${'word ' * 30}Needle in the haystack ${'tail ' * 60}';
    final s = searchSnippet(text, text.indexOf('Needle'), 6);
    expect(s.text, startsWith('…'));
    expect(s.text, endsWith('…'));
    expect(s.text.substring(s.start, s.start + s.length), 'Needle');
    expect(foldForSearch('ŽLUŤOUČKÝ'), 'zlutoucky');
  });
}
