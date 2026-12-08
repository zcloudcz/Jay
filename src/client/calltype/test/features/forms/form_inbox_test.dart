import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/forms/form_summary.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

/// The receiving side of bot form requests (spec 2026-12-08-bot-forms):
/// when a request becomes a `form` row, when it stays plain text, what a
/// `form_response` from somebody who is not our own device does.
void main() {
  late TestDevice bot; // sends
  late TestDevice bob; // the receiver under test
  late StreamController<Map<String, dynamic>> transport;
  late MessageInboxService inbox;
  late List<String> acks;
  late List<Object> errors;
  var nextId = 0;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    bot = await TestDevice.create('bot');
    bob = await TestDevice.create('bob');
    transport = StreamController<Map<String, dynamic>>();
    acks = [];
    errors = [];
    inbox = MessageInboxService(
      database: bob.db,
      sessionManager: bob.sessions,
      directory: () => bob.directory,
      incomingMessages: transport.stream,
      acknowledge: (sender, id) async => acks.add(id),
    );
    inbox.errors.listen(errors.add);
    inbox.start();
    await bot.sessions.initiateSession(bob.id, await bob.keyBundle());
  });

  tearDown(() async {
    await inbox.dispose();
    await transport.close();
    await bot.close();
    await bob.close();
  });

  Future<String> deliver(
    Map<String, dynamic> fields, {
    String? groupId,
    String? id,
  }) async {
    final messageId = id ?? 'm-${nextId++}';
    final envelope = await bot.sessions.encryptMessage(
      bob.id,
      jsonEncode({'v': 1, 'id': messageId, 'groupId': groupId, ...fields}),
    );
    transport.add({
      'messageId': messageId,
      'senderId': bot.id,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
      'groupId': groupId,
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(bob.db).run(() async {});
    return messageId;
  }

  Future<void> conversation(
    String id, {
    String type = 'direct',
    String? organizationId,
  }) => bob.db
      .into(bob.db.conversations)
      .insertOnConflictUpdate(
        ConversationsCompanion.insert(
          id: id,
          type: type,
          organizationId: Value(organizationId),
        ),
      );

  final open = DateTime.now().toUtc().add(const Duration(hours: 1));

  BotFormField secret() =>
      const BotFormField(id: 'key', label: 'Key', type: FormFieldType.secret);
  BotFormField plain() => const BotFormField(
    id: 'name',
    label: 'Name',
    type: FormFieldType.text,
    required: true,
  );

  FormRequest form(List<BotFormField> fields, {DateTime? expires}) =>
      FormRequest(
        id: 'f1',
        title: 'Setup',
        fields: fields,
        expiresAt: expires ?? open,
      );

  Map<String, dynamic> request(Object? formJson) => {
    'type': 'text',
    'body': 'Bot asks you to fill in a form, update the app',
    'form': formJson,
    'createdAt': '2026-12-08T10:00:00.000Z',
  };

  Future<List<Message>> rows() => bob.db.select(bob.db.messages).get();

  test('a valid request becomes a form row with the canonical body and '
      'counts as unread', () async {
    final f = form([plain()]);
    final id = await deliver(request(f.toJson()));
    final row = (await rows()).single;
    expect(row.id, id);
    expect(row.type, formMessageType);
    expect(row.senderId, bot.id);
    expect(row.body, f.encode());
    expect(FormRequest.tryDecode(row.body)!.id, 'f1');
    final conv = await (bob.db.select(
      bob.db.conversations,
    )..where((c) => c.id.equals(bot.id))).getSingle();
    expect(conv.unreadCount, 1);
    expect(acks, [id]);
    expect(errors, isEmpty);
  });

  test('an invalid form object keeps the fallback text', () async {
    final json = form([plain()]).toJson()..['expiresAt'] = 'soon';
    await deliver(request(json));
    final row = (await rows()).single;
    expect(row.type, 'text');
    expect(row.body, contains('fill in a form'));
  });

  test(
    'a sensitive form in a group stays text, a plain one is a form',
    () async {
      await conversation('g', type: 'group');
      final a = await deliver(request(form([secret()]).toJson()), groupId: 'g');
      final b = await deliver(request(form([plain()]).toJson()), groupId: 'g');
      final byId = {for (final m in await rows()) m.id: m};
      expect(byId[a]!.type, 'text');
      expect(byId[b]!.type, formMessageType);
    },
  );

  test('a sensitive form in a 1:1 chat is a form', () async {
    await deliver(request(form([secret()]).toJson()));
    expect((await rows()).single.type, formMessageType);
  });

  test('business conversations never get form rows', () async {
    await conversation(bot.id, organizationId: 'org');
    await deliver(request(form([plain()]).toJson()));
    expect((await rows()).single.type, 'text');
  });

  test(
    'a flipped sensitive flag makes the form invalid (fail closed)',
    () async {
      final json = form([secret()]).toJson()..['sensitive'] = false;
      await deliver(request(json));
      expect((await rows()).single.type, 'text');
    },
  );

  test('an expired request is stored (it is just expired)', () async {
    final f = form([plain()], expires: DateTime.utc(2020));
    await deliver(request(f.toJson()));
    final row = (await rows()).single;
    expect(row.type, formMessageType);
    expect(FormRequest.tryDecode(row.body)!.isExpired(DateTime.now()), isTrue);
  });

  test('a redelivered request is acknowledged and stored once', () async {
    final f = form([plain()]);
    final id = await deliver(request(f.toJson()));
    // Same ciphertext again: the ratchet would refuse it, so the inbox must
    // answer from the stored row without decrypting.
    transport.add({
      'messageId': id,
      'senderId': bot.id,
      'encryptedBody': 'AAAA',
      'groupId': null,
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(bob.db).run(() async {});
    expect(await rows(), hasLength(1));
    expect(acks, [id, id]);
    expect(errors, isEmpty);
  });

  test('a form_response from a device that is not ours is dropped and '
      'acked, no summary row', () async {
    final f = form([plain()]);
    final requestId = await deliver(request(f.toJson()));
    final answer = FormResponse(
      formId: 'f1',
      messageId: requestId,
      state: BotFormState.submitted,
      answers: const {'name': 'Ann'},
      answeredAt: 1,
    );
    final id = await deliver({
      'type': formResponseType,
      'body': answer.encode(),
      'createdAt': '2026-12-08T10:01:00.000Z',
    });
    expect(acks, contains(id));
    final all = await rows();
    expect(all.where((m) => m.type == formSummaryMessageType), isEmpty);
    expect(all, hasLength(1));
  });

  group('applyFormResponse', () {
    Future<String> seedRequest(
      FormRequest f, {
      String conversationId = 'peer',
      String type = 'direct',
      String senderId = 'peer',
    }) async {
      await conversation(conversationId, type: type);
      await bob.db
          .into(bob.db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'req',
              conversationId: conversationId,
              senderId: senderId,
              body: Value(f.encode()),
              type: const Value(formMessageType),
              createdAt: DateTime.utc(2026),
            ),
          );
      return 'req';
    }

    FormResponse resp(
      String msg, {
      BotFormState state = BotFormState.submitted,
      Map<String, Object?> answers = const {},
      String? groupId,
      int at = 100,
      bool redacted = false,
    }) => FormResponse(
      formId: 'f1',
      messageId: msg,
      state: state,
      answers: answers,
      groupId: groupId,
      answeredAt: at,
      redacted: redacted,
    );

    Future<bool> apply(FormResponse r) =>
        applyFormResponse(bob.db, r, selfIdentityId: 'bob');

    Future<FormSummary?> summary() async {
      final row = await (bob.db.select(
        bob.db.messages,
      )..where((m) => m.id.equals(formSummaryId('req')))).getSingleOrNull();
      return row == null ? null : FormSummary.tryDecode(row.body);
    }

    test('a questionnaire answer creates the row, a newer one replaces it, '
        'an older one does not', () async {
      await seedRequest(form([plain()]));
      expect(await apply(resp('req', answers: {'name': 'Ann'})), isTrue);
      expect((await summary())!.answers, {'name': 'Ann'});
      expect(
        await apply(resp('req', answers: {'name': 'Bea'}, at: 200)),
        isTrue,
      );
      expect((await summary())!.answers, {'name': 'Bea'});
      expect(
        await apply(resp('req', answers: {'name': 'Old'}, at: 50)),
        isFalse,
      );
      expect(
        await apply(resp('req', answers: {'name': 'Tie'}, at: 200)),
        isFalse,
      );
      expect((await summary())!.answers, {'name': 'Bea'});
      final all = await rows();
      expect(all.where((m) => m.type == formSummaryMessageType), hasLength(1));
    });

    test('invalid answers or a wrong form id change nothing', () async {
      await seedRequest(form([plain()]));
      expect(await apply(resp('req', answers: {'name': ''})), isFalse);
      expect(await apply(resp('req', answers: {'other': 'x'})), isFalse);
      expect(await apply(resp('missing', answers: {'name': 'A'})), isFalse);
      expect(
        await applyFormResponse(
          bob.db,
          FormResponse(
            formId: 'other',
            messageId: 'req',
            state: BotFormState.declined,
            answeredAt: 1,
          ),
          selfIdentityId: 'bob',
        ),
        isFalse,
      );
      expect(await summary(), isNull);
    });

    test('a sensitive form accepts only the value-free marker, never '
        'stores a value, and is one-shot', () async {
      await seedRequest(form([secret()]));
      expect(await apply(resp('req', answers: {'key': 'sk-TOP'})), isFalse);
      expect(await summary(), isNull);
      expect(await apply(resp('req', redacted: true)), isTrue);
      final s = (await summary())!;
      expect(s.sensitive, isTrue);
      expect(s.answers, isEmpty);
      expect(
        await apply(resp('req', state: BotFormState.declined, at: 999)),
        isFalse,
      );
      expect(s.encode(), isNot(contains('sk-TOP')));
      for (final m in await rows()) {
        expect(m.body ?? '', isNot(contains('sk-TOP')));
      }
    });

    test('group requests need the group id; sensitive ones never apply in a '
        'group', () async {
      await seedRequest(form([plain()]), conversationId: 'g', type: 'group');
      expect(await apply(resp('req', answers: {'name': 'A'})), isFalse);
      expect(
        await apply(resp('req', answers: {'name': 'A'}, groupId: 'other')),
        isFalse,
      );
      expect(
        await apply(resp('req', answers: {'name': 'A'}, groupId: 'g')),
        isTrue,
      );
    });

    test('a request of our own is never answered', () async {
      await seedRequest(form([plain()]), senderId: 'bob');
      expect(await apply(resp('req', answers: {'name': 'A'})), isFalse);
    });

    test('tombstoning the request removes its summary row', () async {
      await seedRequest(form([plain()]));
      await apply(resp('req', answers: {'name': 'A'}));
      await tombstoneMessage(bob.db, 'req');
      expect(await summary(), isNull);
    });
  });
}
