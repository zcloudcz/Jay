// `ask:` app state (package S19): AskController review and selection, the
// default ask bot, exclusion of business and sensitive rows, the send-time
// pass, and ChatController.sendAsk end to end over FakeMultiDeviceServer.
// arch-canvas-search-ask.md 3.1-3.4; AC-F8, AC-F10, AC-F13.

import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart'
    show buildBackupData;
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/chat/resend_service.dart';
import 'package:calltype/features/search/ask_controller.dart';
import 'package:calltype_core/messaging/ask.dart';
import 'package:calltype_core/messaging/form.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype/l10n/app_localizations.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../spaces/space_node.dart';

const me = 'a0000000-0000-4000-8000-000000000001';
const jana = 'b0000000-0000-4000-8000-000000000001';
const botId = 'd0000000-0000-4000-8000-000000000001';
const otherBot = 'd0000000-0000-4000-8000-000000000002';
const sales = '20000000-0000-4000-8000-000000000001';
const hr = '20000000-0000-4000-8000-000000000002';
const biz = '20000000-0000-4000-8000-000000000003';
final joined = DateTime.utc(2026, 11, 10);

class _Roster implements AskRoster {
  @override
  Future<AskMembership> botMembership(String conv, String bot) async =>
      conv == sales && bot == botId
      ? AskMembership(member: true, joinedAt: joined)
      : AskMembership.none;
}

class _MembersApi extends ApiClient {
  _MembersApi() : super(baseUrl: 'http://unused');
  var calls = 0;

  @override
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async {
    calls++;
    return [
      GroupMemberInfo(deviceId: me, joinedAt: DateTime.utc(2026)),
      GroupMemberInfo(deviceId: botId, isBot: true, joinedAt: joined),
    ];
  }
}

/// A sender whose attempt on [holdId] waits for the test: the expiry sweep
/// of ResendService is then parked between its snapshot and a later row.
class _HoldingSender extends MessageSender {
  _HoldingSender({
    required super.database,
    required super.signalRClient,
    required super.sessionManager,
    required super.apiClient,
    required super.directory,
    required this.holdId,
  });
  final String holdId;
  final reached = Completer<void>();
  final release = Completer<void>();

  @override
  Future<SendOutcome> send(
    String messageId, {
    AppLocalizations? localizations,
  }) async {
    if (messageId != holdId) {
      return super.send(messageId, localizations: localizations);
    }
    reached.complete();
    await release.future;
    return SendOutcome.skipped;
  }
}

Future<void> seed(AppDatabase db) async {
  Future<void> contact(String id, String handle, String name, bool bot) => db
      .into(db.contacts)
      .insert(
        ContactsCompanion.insert(
          deviceId: id,
          userHandle: handle,
          displayName: Value(name),
          identityKey: Uint8List(32),
          addedAt: DateTime.utc(2026),
          isBot: Value(bot),
        ),
        mode: InsertMode.insertOrIgnore,
      );
  await contact(jana, 'CT-JANA-0001', 'Jana', false);
  await contact(botId, 'CT-B0T0-0001', 'Builder', true);
  await contact(otherBot, 'CT-B0T0-0002', 'Helper', true);
  for (final (id, title, org) in [
    (sales, 'sales', null),
    (hr, 'hr', null),
    (biz, 'Acme', 'org-1'),
  ]) {
    await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: id,
            type: 'group',
            title: Value(title),
            organizationId: Value(org),
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }
}

var _order = 0;
Future<void> add(
  AppDatabase db,
  String id,
  String body, {
  String conv = sales,
  String type = 'text',
  DateTime? at,
}) => db
    .into(db.messages)
    .insert(
      MessagesCompanion.insert(
        id: id,
        conversationId: conv,
        senderId: jana,
        body: Value(body),
        type: Value(type),
        createdAt:
            at ?? DateTime.utc(2026, 11, 20).add(Duration(minutes: _order++)),
      ),
    );

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('AskController', () {
    late AppDatabase db;
    late List<AskOutgoing> sent;

    setUp(() async {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      sent = [];
      await seed(db);
    });
    tearDown(() => db.close());

    AskController controller({Future<BotRunDataNote?> Function(String)? note}) {
      final c = AskController(
        database: db,
        selfIdentityId: me,
        selfNames: const ['Martin'],
        roster: _Roster(),
        send: (out) async => sent.add(out),
        dataNoteOf: note,
      );
      addTearDown(c.dispose);
      return c;
    }

    test('AC-F8: the review shows the lines, boundaries and default '
        'selection; sources and lines can be toggled; nothing is sent before '
        'confirm', () async {
      await add(db, 'old', 'pricing old', at: DateTime.utc(2026, 11, 1));
      await add(db, 'new', 'pricing new');
      await add(db, 'hr1', 'pricing hr', conv: hr);
      final c = controller();
      await c.prepare('ask:@Builder pricing');
      expect(c.status, AskStatus.review);
      final p = c.preview!;
      expect(p.bot.identityId, botId);
      expect(p.dataUnknown, isTrue);
      expect(
        {for (final i in p.items) i.messageId: i.boundary},
        {
          'old': AskBoundary.beforeBotJoined,
          'new': AskBoundary.botIsMember,
          'hr1': AskBoundary.botNotMember,
        },
      );
      expect(p.selectedItems.map((i) => i.messageId), ['new']);
      expect(c.needsDisclosure, isTrue);
      expect(sent, isEmpty);

      final hrKey = p.sources.firstWhere((s) => s.conversationId == hr).key;
      c.setSourceIncluded(hrKey, true);
      c.setItemIncluded('new', false);
      expect(c.preview!.selectedItems.map((i) => i.messageId), ['hr1']);
      c.setItemIncluded('new', true);

      final out = await c.confirm();
      expect(c.status, AskStatus.sent);
      expect(sent.single, same(out));
      expect(out!.sent.map((i) => i.messageId), ['new', 'hr1']);
      expect(out.body, isNot(contains('pricing old')));
      expect(parseAskRequest(out.ask, body: out.body)!.count, 2);
      expect(await c.confirm(), isNull, reason: 'no duplicate send');
    });

    test(
      'refresh keeps disabled sources off and rechecks confirmation before sending',
      () async {
        await add(db, 'ok', 'pricing current');
        await add(db, 'elsewhere', 'pricing elsewhere', conv: hr);
        final c = controller();
        await c.prepare('ask:@Builder pricing');
        final member = c.preview!.sources.singleWhere(
          (s) => s.conversationId == sales,
        );
        final outside = c.preview!.sources.singleWhere(
          (s) => s.conversationId == hr,
        );
        c.setSourceIncluded(member.key, false);
        c.setSourceIncluded(outside.key, true);
        await c.prepare('ask:@Builder pricing', botId: botId);
        expect(c.preview!.selectedItems, isEmpty);
        c.setSourceIncluded(outside.key, true);
        expect(await c.confirm(stillConfirmed: () => false), isNull);
        expect(sent, isEmpty);
        expect(c.status, AskStatus.review);
        expect((await c.confirm())!.sent.map((i) => i.messageId), [
          'elsewhere',
        ]);
      },
    );

    test('the default ask bot, needsBot, pickBot and an unknown bot', () async {
      await add(db, 'm', 'pricing');
      final c = controller();
      await c.prepare('ask: pricing');
      expect(c.status, AskStatus.needsBot);
      expect((await c.bots()).map((b) => b.label), ['Builder', 'Helper']);
      await c.pickBot(otherBot, makeDefault: true);
      expect(await c.defaultBot(), otherBot);
      expect(c.preview!.bot.identityId, otherBot);
      expect(
        c.preview!.items.single.boundary,
        AskBoundary.botNotMember,
        reason: 'Helper is not in #sales',
      );
      await c.prepare('pricing');
      expect(c.preview!.bot.identityId, otherBot, reason: 'default used');
      await c.prepare('ask:@CT-B0T0-0001 pricing');
      expect(c.preview!.bot.identityId, botId);
      await c.prepare('ask:@Nobody pricing');
      expect(c.status, AskStatus.invalid);
      expect(c.problem, SearchProblemKind.unresolvedBot);
      await c.setDefaultBot(null);
      expect(await c.defaultBot(), isNull);
    });

    test('the data note: declared, or unknown when the lookup fails', () async {
      final c = controller(
        note: (_) async => const BotRunDataNote(
          processing: BotDataProcessing.local,
          retention: BotDataRetention.none,
        ),
      );
      await c.prepare('ask:@Builder anything');
      expect(c.preview!.dataUnknown, isFalse);
      final d = controller(note: (_) async => throw StateError('old server'));
      await d.prepare('ask:@Builder anything');
      expect(d.preview!.dataUnknown, isTrue);
      expect(d.needsDisclosure, isFalse, reason: 'empty excerpt');
    });

    test('AC-F10, AC-F13: business and sensitive rows never go out, also when '
        'the user switches every source on; rows deleted after the review are '
        'dropped at send', () async {
      final secret = FormRequest(
        id: 'f',
        title: 'pricing key',
        fields: const [
          BotFormField(id: 'k', label: 'Key', type: FormFieldType.secret),
        ],
        expiresAt: DateTime.utc(2030),
      );
      await add(db, 'biz', 'pricing secret deal', conv: biz);
      await add(db, 'form', secret.encode(), type: formMessageType);
      await add(
        db,
        'sum',
        jsonEncode({
          'title': 'pricing',
          'values': {'k': 'hunter2'},
        }),
        type: formSummaryMessageType,
      );
      await add(db, 'ok', 'pricing fine');
      await add(db, 'del', 'pricing to delete');
      final c = controller();
      await c.prepare('ask:@Builder pricing in:"Acme" in:#sales');
      for (final s in c.preview!.sources) {
        c.setSourceIncluded(s.key, true);
      }
      expect(c.preview!.items.map((i) => i.messageId).toSet(), {'ok', 'del'});
      await (db.update(db.messages)..where((m) => m.id.equals('del'))).write(
        const MessagesCompanion(deleted: Value(true)),
      );
      final out = (await c.confirm())!;
      expect(out.sent.map((i) => i.messageId), ['ok']);
      expect(out.dropped.map((i) => i.messageId), ['del']);
      for (final bad in ['secret deal', 'hunter2', 'to delete']) {
        expect(out.body, isNot(contains(bad)));
        expect(jsonEncode(out.ask), isNot(contains(bad)));
      }
      // The business chat is no source; only the typed filter names it.
      expect(out.body, isNot(contains('[Acme')));
      expect(parseAskRequest(out.ask)!.sources.map((s) => s.conversationId), [
        sales,
      ]);
    });

    test('ApiAskRoster reads the bot member row and its joinedAt once per '
        'conversation', () async {
      final api = _MembersApi();
      final roster = ApiAskRoster(api);
      final m = await roster.botMembership(sales, botId);
      expect(m.member, isTrue);
      expect(m.joinedAt, joined);
      expect((await roster.botMembership(sales, otherBot)).member, isFalse);
      expect(api.calls, 1);
    });
  });

  group('ChatController.sendAsk end to end', () {
    late FakeMultiDeviceServer server;
    final nodes = <SpaceNode>[];

    setUp(() => server = FakeMultiDeviceServer());
    tearDown(() async {
      for (final n in nodes) {
        await n.close();
      }
      await server.close();
      for (final n in nodes) {
        await n.device.close();
      }
      nodes.clear();
    });

    test('the ask goes to the bot 1:1 chat as text with the excerpt in the '
        'body and the ask key on the wire; another chat refuses it', () async {
      final mine = await SpaceNode.create(server, me);
      final bot = await SpaceNode.create(server, botId);
      nodes.addAll([mine, bot]);
      await mine.start();
      // The bot's inbox stays off: the test reads the envelope itself.
      final envelopes = <Map<String, dynamic>>[];
      server.inboxes[botId]!.stream.listen(envelopes.add);
      // The bot contact with its REAL identity key (seed() would insert a
      // placeholder key, which the send refuses as a key change).
      await mine.db
          .into(mine.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: botId,
              userHandle: 'CT-B0T0-0001',
              displayName: const Value('Builder'),
              identityKey: base64Decode(
                await bot.device.keys.getPublicIdentityKey(),
              ),
              addedAt: DateTime.utc(2026),
              isBot: const Value(true),
            ),
          );
      await seed(mine.db);
      await add(mine.db, 'm1', 'pricing stays at 9 EUR');
      // The send rechecks that the source group still lets us read it.
      server.groups[sales] = [me, jana];

      final chat = mine.chat(botId);
      addTearDown(chat.dispose);
      final c = AskController(
        database: mine.db,
        selfIdentityId: me,
        roster: _Roster(),
        send: chat.sendAsk,
      );
      addTearDown(c.dispose);
      await c.prepare('ask:@Builder pricing in:#sales');
      final out = (await c.confirm())!;
      await Future<void>.delayed(Duration.zero);

      final own = await (mine.db.select(
        mine.db.messages,
      )..where((m) => m.conversationId.equals(botId))).getSingle();
      expect(own.body, out.body);
      expect(own.type, 'text');
      expect(own.status, 'sent');
      final envelope = envelopes.single;
      expect(envelope['groupId'], isNull);
      final payload =
          jsonDecode(
                await bot.device.sessions.decryptMessage(
                  me,
                  utf8.decode(
                    base64Decode(envelope['encryptedBody'] as String),
                  ),
                ),
              )
              as Map<String, dynamic>;
      expect(payload['type'], 'text');
      expect(payload['body'], startsWith('pricing\n---\n[History excerpt: 1'));
      final ask = parseAskRequest(payload[askKey], body: payload['body']);
      expect(ask!.question, 'pricing');
      expect(ask.query, 'in:#sales');
      expect(ask.sources.single.conversationId, sales);

      expect(() => mine.chat(jana).sendAsk(out), throwsArgumentError);
    });

    test('a retry rechecks the sources: a deleted source message or a lost '
        'group stops the queued excerpt', () async {
      final mine = await SpaceNode.create(server, me);
      final bot = await SpaceNode.create(server, botId);
      nodes.addAll([mine, bot]);
      await mine.start();
      final envelopes = <Map<String, dynamic>>[];
      server.inboxes[botId]!.stream.listen(envelopes.add);
      await mine.db
          .into(mine.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: botId,
              userHandle: 'CT-B0T0-0001',
              displayName: const Value('Builder'),
              identityKey: base64Decode(
                await bot.device.keys.getPublicIdentityKey(),
              ),
              addedAt: DateTime.utc(2026),
              isBot: const Value(true),
            ),
          );
      await seed(mine.db);
      await add(mine.db, 'm1', 'pricing stays at 9 EUR');
      server.groups[sales] = [me, jana];

      final chat = mine.chat(botId);
      addTearDown(chat.dispose);
      Future<Message> askOnce() async {
        Future<List<Message>> rows() => (mine.db.select(
          mine.db.messages,
        )..where((m) => m.conversationId.equals(botId))).get();
        final before = {for (final r in await rows()) r.id};
        mine.hub.failDirectSends = true;
        final c = AskController(
          database: mine.db,
          selfIdentityId: me,
          roster: _Roster(),
          send: chat.sendAsk,
        );
        addTearDown(c.dispose);
        await c.prepare('ask:@Builder pricing in:#sales');
        await c.confirm();
        await Future<void>.delayed(Duration.zero);
        mine.hub.failDirectSends = false;
        final row = (await rows()).singleWhere((r) => !before.contains(r.id));
        expect(row.status, 'failed');
        return row;
      }

      Future<String?> statusOf(String id) async => (await (mine.db.select(
        mine.db.messages,
      )..where((m) => m.id.equals(id))).getSingle()).status;

      // Still eligible: the retry delivers it.
      final ok = await askOnce();
      await chat.retryMessage(ok.id);
      expect(await statusOf(ok.id), 'sent');
      expect(envelopes, hasLength(1));

      // The selected message is deleted before the retry.
      final gone = await askOnce();
      await (mine.db.update(mine.db.messages)..where((m) => m.id.equals('m1')))
          .write(const MessagesCompanion(deleted: Value(true)));
      await chat.retryMessage(gone.id);
      expect(await statusOf(gone.id), 'failed');
      expect(envelopes, hasLength(1), reason: 'the excerpt never left');
      final outbox = await (mine.db.select(
        mine.db.backupState,
      )..where((s) => s.key.equals('outbox:${gone.id}'))).getSingleOrNull();
      expect(outbox, isNull, reason: 'the sealed excerpt is dropped');

      // Removed from the source group before the retry.
      await (mine.db.update(mine.db.messages)..where((m) => m.id.equals('m1')))
          .write(const MessagesCompanion(deleted: Value(false)));
      final lost = await askOnce();
      server.groups.remove(sales);
      await chat.retryMessage(lost.id);
      expect(await statusOf(lost.id), 'failed');
      expect(envelopes, hasLength(1));
    });

    test('a denied ask stays failed for good: after the source channel is '
        'lost and regained, neither Retry nor an automatic resend sends '
        'the excerpt (it would go out as ordinary bot input)', () async {
      final mine = await SpaceNode.create(server, me);
      final bot = await SpaceNode.create(server, botId);
      nodes.addAll([mine, bot]);
      await mine.start();
      final envelopes = <Map<String, dynamic>>[];
      server.inboxes[botId]!.stream.listen(envelopes.add);
      await mine.db
          .into(mine.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: botId,
              userHandle: 'CT-B0T0-0001',
              displayName: const Value('Builder'),
              identityKey: base64Decode(
                await bot.device.keys.getPublicIdentityKey(),
              ),
              addedAt: DateTime.utc(2026),
              isBot: const Value(true),
            ),
          );
      await seed(mine.db);
      await add(mine.db, 'm1', 'pricing stays at 9 EUR');
      server.groups[sales] = [me, jana];

      final chat = mine.chat(botId);
      addTearDown(chat.dispose);
      // The first send seals the excerpt (the `ask` key now lives only in
      // the sealed outbox) and fails at the hub.
      mine.hub.failDirectSends = true;
      final c = AskController(
        database: mine.db,
        selfIdentityId: me,
        roster: _Roster(),
        send: chat.sendAsk,
      );
      addTearDown(c.dispose);
      await c.prepare('ask:@Builder pricing in:#sales');
      await c.confirm();
      await Future<void>.delayed(Duration.zero);
      mine.hub.failDirectSends = false;
      Future<Message> row() async => (await (mine.db.select(
        mine.db.messages,
      )..where((m) => m.conversationId.equals(botId))).get()).single;
      Future<String?> state(String key) async => (await (mine.db.select(
        mine.db.backupState,
      )..where((s) => s.key.equals(key))).getSingleOrNull())?.value;
      final id = (await row()).id;
      expect((await row()).status, 'failed');
      expect(await state('outbox:$id'), isNotNull);
      expect(await state('extra:$id'), isNull);
      expect(await state('$sendFailPrefix$id'), isNull);

      // Access to the source channel is lost: the retry is denied.
      server.groups.remove(sales);
      await chat.retryMessage(id);
      expect((await row()).status, 'failed');
      expect(await state('outbox:$id'), isNull);
      expect(await state('$sendFailPrefix$id'), 'ask_source_gone');
      expect(envelopes, isEmpty);

      // Access is back. The Retry button of the bubble:
      server.groups[sales] = [me, jana];
      await chat.retryMessage(id);
      expect((await row()).status, 'failed');
      expect(envelopes, isEmpty, reason: 'a manual retry sends nothing');

      // The shared sender itself, as the automatic resend calls it.
      final sender = MessageSender(
        database: mine.db,
        signalRClient: mine.hub,
        sessionManager: mine.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: mine.directory,
      );
      final outcome = await sender.send(id);
      expect(outcome.status, SendStatus.permanent);
      expect(outcome.reason, 'ask_source_gone');
      await Future<void>.delayed(Duration.zero);
      expect(envelopes, isEmpty, reason: 'an automatic retry sends nothing');
      expect((await row()).status, 'failed');
      expect(await state('outbox:$id'), isNull, reason: 'nothing was sealed');
      expect(await state('$sendFailPrefix$id'), 'ask_source_gone');
      expect(askDisclosureFailures, contains('ask_source_gone'));
    });

    test('the expiry sweep never overwrites a denial: a sweep parked on an '
        'earlier send while Retry is denied leaves the row denied, and '
        'Retry sends nothing once the source is back', () async {
      final mine = await SpaceNode.create(server, me);
      final bot = await SpaceNode.create(server, botId);
      nodes.addAll([mine, bot]);
      await mine.start();
      final envelopes = <Map<String, dynamic>>[];
      server.inboxes[botId]!.stream.listen(envelopes.add);
      await mine.db
          .into(mine.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: botId,
              userHandle: 'CT-B0T0-0001',
              displayName: const Value('Builder'),
              identityKey: base64Decode(
                await bot.device.keys.getPublicIdentityKey(),
              ),
              addedAt: DateTime.utc(2026),
              isBot: const Value(true),
            ),
          );
      await seed(mine.db);
      await add(mine.db, 'm1', 'pricing stays at 9 EUR');
      server.groups[sales] = [me, jana];

      // An own failed message the sweep reaches BEFORE the ask row and
      // still resends (inside the 24 h window when the ask row is not).
      const earlier = 'earlier-failed';
      await mine.db
          .into(mine.db.messages)
          .insert(
            MessagesCompanion.insert(
              id: earlier,
              conversationId: sales,
              senderId: me,
              body: const Value('hello'),
              status: const Value('failed'),
              createdAt: DateTime.now().add(const Duration(hours: 23)),
            ),
          );

      final chat = mine.chat(botId);
      addTearDown(chat.dispose);
      mine.hub.failDirectSends = true;
      final c = AskController(
        database: mine.db,
        selfIdentityId: me,
        roster: _Roster(),
        send: chat.sendAsk,
      );
      addTearDown(c.dispose);
      await c.prepare('ask:@Builder pricing in:#sales');
      await c.confirm();
      await Future<void>.delayed(Duration.zero);
      mine.hub.failDirectSends = false;
      Future<Message> row() async => (await (mine.db.select(
        mine.db.messages,
      )..where((m) => m.conversationId.equals(botId))).get()).single;
      Future<String?> state(String key) async => (await (mine.db.select(
        mine.db.backupState,
      )..where((s) => s.key.equals(key))).getSingleOrNull())?.value;
      final ask = await row();
      final id = ask.id;
      expect(ask.status, 'failed');
      expect(await state('outbox:$id'), isNotNull);

      final holding = _HoldingSender(
        database: mine.db,
        signalRClient: mine.hub,
        sessionManager: mine.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: mine.directory,
        holdId: earlier,
      );
      final resend = ResendService(
        database: mine.db,
        sender: () => holding,
        selfIdentityId: () => me,
        // The ask row's window is over, the earlier row's is not.
        clock: () => ask.createdAt
            .add(ResendService.giveUpAfter)
            .add(const Duration(minutes: 1)),
        timer: (_, _) => Timer(Duration.zero, () {}),
      );
      addTearDown(resend.dispose);

      // The sweep took its snapshot (no reason stored for the ask row) and
      // is parked on the earlier send.
      final sweep = resend.runDue(all: true);
      await holding.reached.future;
      expect(await state('$sendFailPrefix$id'), isNull);

      // Meanwhile the source is lost and a manual retry is denied.
      server.groups.remove(sales);
      await chat.retryMessage(id);
      expect(await state('$sendFailPrefix$id'), 'ask_source_gone');
      expect(await state('outbox:$id'), isNull);

      // The sweep goes on to the ask row with its stale snapshot.
      holding.release.complete();
      await sweep;
      expect(await state('$sendFailPrefix$id'), 'ask_source_gone');
      expect((await row()).status, 'failed');

      // Access is back: Retry and the shared sender both send nothing.
      server.groups[sales] = [me, jana];
      await chat.retryMessage(id);
      final outcome = await holding.send(id);
      expect(outcome.status, SendStatus.permanent);
      expect(outcome.reason, 'ask_source_gone');
      await Future<void>.delayed(Duration.zero);
      expect(envelopes, isEmpty, reason: 'the excerpt never left');
      expect((await row()).status, 'failed');
      expect(await state('outbox:$id'), isNull, reason: 'nothing was sealed');
      expect(await state('$sendFailPrefix$id'), 'ask_source_gone');
    });

    test('a source deleted while the membership check is open stops the '
        'retry, and a pending disclosure is not part of a backup', () async {
      final mine = await SpaceNode.create(server, me);
      final bot = await SpaceNode.create(server, botId);
      nodes.addAll([mine, bot]);
      await mine.start();
      final envelopes = <Map<String, dynamic>>[];
      server.inboxes[botId]!.stream.listen(envelopes.add);
      await mine.db
          .into(mine.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: botId,
              userHandle: 'CT-B0T0-0001',
              displayName: const Value('Builder'),
              identityKey: base64Decode(
                await bot.device.keys.getPublicIdentityKey(),
              ),
              addedAt: DateTime.utc(2026),
              isBot: const Value(true),
            ),
          );
      await seed(mine.db);
      await add(mine.db, 'm1', 'pricing stays at 9 EUR');
      server.groups[sales] = [me, jana];

      final chat = mine.chat(botId);
      addTearDown(chat.dispose);
      mine.hub.failDirectSends = true;
      final c = AskController(
        database: mine.db,
        selfIdentityId: me,
        roster: _Roster(),
        send: chat.sendAsk,
      );
      addTearDown(c.dispose);
      await c.prepare('ask:@Builder pricing in:#sales');
      await c.confirm();
      await Future<void>.delayed(Duration.zero);
      mine.hub.failDirectSends = false;
      final row = (await (mine.db.select(
        mine.db.messages,
      )..where((m) => m.conversationId.equals(botId))).get()).single;
      expect(row.status, 'failed');

      // The excerpt is retryable only with local send state a backup does
      // not carry: the row stays out of it.
      List<Object?> backedUp(Map<String, Object?> data) => [
        for (final m in data['messages'] as List) (m as Map)['id'],
      ];
      expect(backedUp(await buildBackupData(mine.db)), isNot(contains(row.id)));
      expect(backedUp(await buildBackupData(mine.db)), contains('m1'));

      // The user deletes the selected message while the server is asked
      // whether the source group is still readable.
      FakeDeviceApi.duringGroupMemberInfos = () =>
          (mine.db.update(mine.db.messages)..where((m) => m.id.equals('m1')))
              .write(const MessagesCompanion(deleted: Value(true)));
      addTearDown(() => FakeDeviceApi.duringGroupMemberInfos = null);
      await chat.retryMessage(row.id);
      final after = await (mine.db.select(
        mine.db.messages,
      )..where((m) => m.id.equals(row.id))).getSingle();
      expect(after.status, 'failed');
      expect(envelopes, isEmpty, reason: 'the excerpt never left');
    });

    test('a source deleted while a device-list repair is paused stops the '
        'resubmission: nothing is sent', () async {
      const botWebId = 'd0000000-0000-4000-8000-0000000000aa';
      final mine = await SpaceNode.create(server, me);
      final bot = await SpaceNode.create(server, botId);
      final botWeb = await SpaceNode.create(server, botWebId, primary: botId);
      nodes.addAll([mine, bot, botWeb]);
      await mine.start();
      final envelopes = <Map<String, dynamic>>[];
      server.inboxes[botId]!.stream.listen(envelopes.add);
      server.inboxes[botWebId]!.stream.listen(envelopes.add);
      await mine.db
          .into(mine.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: botId,
              userHandle: 'CT-B0T0-0001',
              displayName: const Value('Builder'),
              identityKey: base64Decode(
                await bot.device.keys.getPublicIdentityKey(),
              ),
              addedAt: DateTime.utc(2026),
              isBot: const Value(true),
            ),
          );
      await seed(mine.db);
      await add(mine.db, 'm1', 'pricing stays at 9 EUR');
      server.groups[sales] = [me, jana];
      // The bot links a second device this client has not heard of: the
      // first submission answers device_list_stale and the repair fetches
      // the bot's list.
      await server.link(bot.device, [botWeb.device], version: 1);

      Future<Message> ask() async {
        Future<List<Message>> rows() => (mine.db.select(
          mine.db.messages,
        )..where((m) => m.conversationId.equals(botId))).get();
        final before = {for (final r in await rows()) r.id};
        final chat = mine.chat(botId);
        addTearDown(chat.dispose);
        final c = AskController(
          database: mine.db,
          selfIdentityId: me,
          roster: _Roster(),
          send: chat.sendAsk,
        );
        addTearDown(c.dispose);
        await c.prepare('ask:@Builder pricing in:#sales');
        await c.confirm();
        await until(
          () async => (await rows()).any(
            (r) => !before.contains(r.id) && r.status != 'sending',
          ),
        );
        return (await rows()).singleWhere((r) => !before.contains(r.id));
      }

      // The repair is paused on the device-list request, and the user
      // deletes the selected message before it resumes.
      var paused = 0;
      FakeDeviceApi.duringDeviceList = () async {
        paused++;
        await (mine.db.update(mine.db.messages)
              ..where((m) => m.id.equals('m1')))
            .write(const MessagesCompanion(deleted: Value(true)));
      };
      addTearDown(() => FakeDeviceApi.duringDeviceList = null);
      final gone = await ask();
      expect(paused, greaterThan(0), reason: 'the repair really ran');
      expect(gone.status, 'failed');
      expect(envelopes, isEmpty, reason: 'the excerpt never left');
      final outbox = await (mine.db.select(
        mine.db.backupState,
      )..where((s) => s.key.equals('outbox:${gone.id}'))).getSingleOrNull();
      expect(outbox, isNull, reason: 'the sealed excerpt is dropped');

      // Access lost during the repair: the resubmission asks the server
      // about the source channel again. (A third device makes the next
      // first submission stale too.)
      const botPadId = 'd0000000-0000-4000-8000-0000000000ab';
      final botPad = await SpaceNode.create(server, botPadId, primary: botId);
      nodes.add(botPad);
      server.inboxes[botPadId]!.stream.listen(envelopes.add);
      await server.link(bot.device, [botWeb.device, botPad.device], version: 2);
      await (mine.db.update(mine.db.messages)..where((m) => m.id.equals('m1')))
          .write(const MessagesCompanion(deleted: Value(false)));
      paused = 0;
      FakeDeviceApi.duringDeviceList = () async {
        paused++;
        server.groups.remove(sales);
      };
      final lost = await ask();
      expect(paused, greaterThan(0));
      expect(lost.status, 'failed');
      expect(envelopes, isEmpty);

      // Control: with the sources intact the same repair delivers.
      const botTvId = 'd0000000-0000-4000-8000-0000000000ac';
      final botTv = await SpaceNode.create(server, botTvId, primary: botId);
      nodes.add(botTv);
      server.inboxes[botTvId]!.stream.listen(envelopes.add);
      await server.link(bot.device, [
        botWeb.device,
        botPad.device,
        botTv.device,
      ], version: 3);
      server.groups[sales] = [me, jana];
      paused = 0;
      FakeDeviceApi.duringDeviceList = () async => paused++;
      final ok = await ask();
      expect(paused, greaterThan(0));
      expect(ok.status, 'sent');
      expect(envelopes, hasLength(4));
    });
  });
}
