import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/forms/form_response_service.dart';
import 'package:calltype/features/forms/form_summary.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

/// Answering a bot form end to end (spec 2026-12-08-bot-forms): real
/// databases, ratchets, inboxes and chat controllers; only the hub is the
/// in-memory fake. The user has a phone (primary) and a web device; the bot
/// is a third device whose inbox the test reads directly.
const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const botId = 'b0000000-0000-4000-8000-000000000001';
const secretValue = 'sk-TOP-SECRET-VALUE';

class _Node {
  _Node(this.device, this.server) : hub = FakeHubClient(server, device.id) {
    directory = server.directoryFor(device);
    inbox = MessageInboxService(
      database: device.db,
      sessionManager: device.sessions,
      incomingMessages: server.inboxes[device.id]!.stream,
      directory: () => directory,
      apiClient: FakeDeviceApi(server),
      acknowledge: hub.acknowledgeMessage,
    )..start();
  }

  final TestDevice device;
  final FakeMultiDeviceServer server;
  final FakeHubClient hub;
  late final DeviceDirectory directory;
  late final MessageInboxService inbox;

  ChatController chat(String conversationId) => ChatController(
    database: device.db,
    signalRClient: hub,
    sessionManager: device.sessions,
    inbox: inbox,
    apiClient: FakeDeviceApi(server),
    conversationId: conversationId,
    directory: directory,
  );

  Future<void> settle() =>
      MessageProcessingQueue.forDatabase(device.db).run(() async {});

  /// Everything this device stored, as one string (rows of the tables a
  /// secret could leak into).
  Future<String> dump() async {
    final db = device.db;
    final parts = <Object>[
      for (final m in await db.select(db.messages).get()) m.toJson(),
      for (final s in await db.select(db.backupState).get()) s.toJson(),
      for (final c in await db.select(db.conversations).get()) c.toJson(),
    ];
    return jsonEncode(parts);
  }

  Future<FormSummary?> summary(String requestId) async {
    final row = await (device.db.select(
      device.db.messages,
    )..where((m) => m.id.equals(formSummaryId(requestId)))).getSingleOrNull();
    return row == null ? null : FormSummary.tryDecode(row.body);
  }

  Future<void> close() async {
    await inbox.dispose();
    hub.dispose();
  }
}

void main() {
  late FakeMultiDeviceServer server;
  late _Node phone;
  late _Node web;
  late TestDevice bot;
  late List<Map<String, dynamic>> botInbox;
  late StreamSubscription<Map<String, dynamic>> botSub;

  Future<void> settle() async {
    for (var round = 0; round < 3; round++) {
      await Future<void>.delayed(Duration.zero);
      await phone.settle();
      await web.settle();
    }
  }

  /// The decoded `form_response` bodies the bot received.
  Future<List<FormResponse>> botResponses() async {
    final result = <FormResponse>[];
    for (final event in botInbox) {
      final plain = await bot.sessions.decryptMessage(
        event['senderId'] as String,
        utf8.decode(base64Decode(event['encryptedBody'] as String)),
      );
      final payload = jsonDecode(plain) as Map<String, dynamic>;
      expect(payload['type'], formResponseType);
      expect(payload['groupId'], isNull);
      result.add(FormResponse.tryDecode(payload['body'] as String)!);
    }
    botInbox.clear();
    return result;
  }

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    server = FakeMultiDeviceServer();
    final devices = [
      for (final id in [phoneId, webId, botId]) await TestDevice.create(id),
    ];
    devices.forEach(server.add);
    phone = _Node(devices[0], server);
    web = _Node(devices[1], server);
    bot = devices[2];
    botInbox = [];
    botSub = server.inboxes[botId]!.stream.listen(botInbox.add);
    await server.link(phone.device, [web.device], version: 1);
    await phone.directory.refresh(phoneId, ensurePinned: (_) async {});
    await web.directory.refresh(
      phoneId,
      ensurePinned: server.pinFor(web.device),
    );
  });

  tearDown(() async {
    await botSub.cancel();
    await phone.close();
    await web.close();
    await server.close();
    await phone.device.close();
    await web.device.close();
    await bot.close();
  });

  /// The request row on both of the user's devices.
  Future<Message> request(
    FormRequest form, {
    String id = 'req',
    String conversationId = botId,
    String type = 'direct',
  }) async {
    for (final node in [phone, web]) {
      await node.device.db
          .into(node.device.db.conversations)
          .insertOnConflictUpdate(
            ConversationsCompanion.insert(id: conversationId, type: type),
          );
      await node.device.db
          .into(node.device.db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              conversationId: conversationId,
              senderId: botId,
              body: Value(form.encode()),
              type: const Value(formMessageType),
              createdAt: DateTime.utc(2026),
            ),
          );
    }
    return (phone.device.db.select(
      phone.device.db.messages,
    )..where((m) => m.id.equals(id))).getSingle();
  }

  final soon = DateTime.now().toUtc().add(const Duration(hours: 1));

  FormRequest secretForm() => FormRequest(
    id: 'key-form',
    title: 'OpenAI key',
    fields: const [
      BotFormField(
        id: 'key',
        label: 'Key',
        type: FormFieldType.secret,
        required: true,
      ),
      BotFormField(id: 'org', label: 'Org', type: FormFieldType.text),
    ],
    expiresAt: soon,
  );

  FormRequest survey({DateTime? expires}) => FormRequest(
    id: 'survey',
    title: 'Lunch',
    fields: const [
      BotFormField(
        id: 'pick',
        label: 'Pick',
        type: FormFieldType.choice,
        options: ['pizza', 'sushi'],
        required: true,
      ),
      BotFormField(id: 'rate', label: 'Rate', type: FormFieldType.number),
    ],
    expiresAt: expires ?? soon,
  );

  test('a sensitive answer reaches only the bot; the other device gets a '
      'value-free marker and no value is stored anywhere', () async {
    final msg = await request(secretForm());
    final chat = phone.chat(botId);
    addTearDown(chat.dispose);
    final result = await chat.submitForm(msg, {
      'key': secretValue,
      'org': 'acme',
    }, botIsSender: true);
    expect(result.ok, isTrue);
    await settle();

    // Bot: exactly one message, through the single-device send.
    final answers = await botResponses();
    expect(answers, hasLength(1));
    expect(answers.single.state, BotFormState.submitted);
    expect(answers.single.answers, {'key': secretValue, 'org': 'acme'});
    expect(answers.single.messageId, 'req');
    expect(phone.hub.directSends.map((s) => s.$1), [botId]);

    // Phone: a redacted summary row, status sent.
    final mine = (await phone.summary('req'))!;
    expect(mine.sensitive, isTrue);
    expect(mine.answers, isEmpty);
    expect(mine.state, BotFormState.submitted);

    // Web: the marker settles the card, without any value.
    final theirs = (await web.summary('req'))!;
    expect(theirs.sensitive, isTrue);
    expect(theirs.answers, isEmpty);

    for (final node in [phone, web]) {
      final dump = await node.dump();
      expect(dump, isNot(contains(secretValue)), reason: node.device.id);
      expect(dump, isNot(contains('acme')), reason: node.device.id);
    }
    // The summary id is the one the card looks up.
    expect(chat.formSummaryOf(msg), isNotNull);
  });

  test('a sensitive form is one-shot', () async {
    final msg = await request(secretForm());
    final chat = phone.chat(botId);
    addTearDown(chat.dispose);
    await chat.submitForm(msg, {'key': 'one'}, botIsSender: true);
    await settle();
    await botResponses();
    final again = await chat.submitForm(msg, {'key': 'two'}, botIsSender: true);
    expect(again.problem, FormSendProblem.notAvailable);
    final declined = await chat.declineForm(msg, botIsSender: true);
    expect(declined.problem, FormSendProblem.notAvailable);
    await settle();
    expect(botInbox, isEmpty);
  });

  test('a failed send keeps the form open and persists nothing', () async {
    final msg = await request(secretForm());
    final chat = phone.chat(botId);
    addTearDown(chat.dispose);
    phone.hub.failDirectSends = true;
    final failed = await chat.submitForm(msg, {
      'key': secretValue,
    }, botIsSender: true);
    expect(failed.problem, FormSendProblem.network);
    expect(await phone.summary('req'), isNull);
    expect(await phone.dump(), isNot(contains(secretValue)));
    expect(botInbox, isEmpty);
    // The user presses send again.
    phone.hub.failDirectSends = false;
    expect(
      (await chat.submitForm(msg, {'key': secretValue}, botIsSender: true)).ok,
      isTrue,
    );
    await settle();
    expect(await botResponses(), hasLength(1));
  });

  test('a questionnaire answer reaches the bot and shows as a summary on '
      'the other device; a later answer replaces it', () async {
    final msg = await request(survey());
    final chat = phone.chat(botId);
    addTearDown(chat.dispose);
    expect(
      (await chat.submitForm(msg, {
        'pick': 'pizza',
        'rate': 4,
      }, botIsSender: true)).ok,
      isTrue,
    );
    await settle();
    final first = await botResponses();
    expect(first.single.answers, {'pick': 'pizza', 'rate': 4});
    expect((await web.summary('req'))!.answers, {'pick': 'pizza', 'rate': 4});

    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(
      (await chat.submitForm(msg, {'pick': 'sushi'}, botIsSender: true)).ok,
      isTrue,
    );
    await settle();
    expect((await botResponses()).single.answers, {'pick': 'sushi'});
    expect((await web.summary('req'))!.answers, {'pick': 'sushi'});
    expect((await phone.summary('req'))!.answers, {'pick': 'sushi'});
    final rows = await phone.device.db.select(phone.device.db.messages).get();
    expect(rows.where((m) => m.type == formSummaryMessageType), hasLength(1));
  });

  test('declining reaches the bot and settles both devices', () async {
    final msg = await request(survey());
    final chat = phone.chat(botId);
    addTearDown(chat.dispose);
    expect((await chat.declineForm(msg, botIsSender: true)).ok, isTrue);
    await settle();
    final got = (await botResponses()).single;
    expect(got.state, BotFormState.declined);
    expect(got.answers, isEmpty);
    expect((await web.summary('req'))!.state, BotFormState.declined);
  });

  test(
    'refusals: invalid answers, expired, not a bot, group secrets',
    () async {
      final msg = await request(survey());
      final chat = phone.chat(botId);
      addTearDown(chat.dispose);
      final invalid = await chat.submitForm(msg, {
        'pick': 'tacos',
      }, botIsSender: true);
      expect(invalid.problem, FormSendProblem.invalidAnswers);
      expect(invalid.errors, {'pick': 'option'});
      expect(
        (await chat.submitForm(msg, {
          'pick': 'pizza',
        }, botIsSender: false)).problem,
        FormSendProblem.notAvailable,
      );

      final old = await request(survey(expires: DateTime.utc(2020)), id: 'old');
      expect(
        (await chat.submitForm(old, {
          'pick': 'pizza',
        }, botIsSender: true)).problem,
        FormSendProblem.expired,
      );

      final groupSecret = await request(
        secretForm(),
        id: 'gsecret',
        conversationId: 'g',
        type: 'group',
      );
      final groupChat = phone.chat('g');
      addTearDown(groupChat.dispose);
      expect(
        (await groupChat.submitForm(groupSecret, {
          'key': 'x',
        }, botIsSender: true)).problem,
        FormSendProblem.notAllowed,
      );
      await settle();
      expect(botInbox, isEmpty);
      expect(phone.hub.directSends, isEmpty);
    },
  );

  test('a questionnaire answer in a group goes to the bot only, with the '
      'group id inside the body', () async {
    final msg = await request(
      survey(),
      id: 'greq',
      conversationId: 'g',
      type: 'group',
    );
    final chat = phone.chat('g');
    addTearDown(chat.dispose);
    expect(
      (await chat.submitForm(msg, {'pick': 'sushi'}, botIsSender: true)).ok,
      isTrue,
    );
    await settle();
    final got = (await botResponses()).single;
    expect(got.groupId, 'g');
    expect(got.answers, {'pick': 'sushi'});
    expect((await web.summary('greq'))!.answers, {'pick': 'sushi'});
  });

  test(
    'a newer request of the same form id supersedes the older card',
    () async {
      final older = await request(survey(), id: 'one');
      final chat = phone.chat(botId);
      addTearDown(chat.dispose);
      await Future<void>.delayed(Duration.zero);
      expect(chat.isCurrentForm(older), isTrue);
      await phone.device.db
          .into(phone.device.db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'two',
              conversationId: botId,
              senderId: botId,
              body: Value(survey().encode()),
              type: const Value(formMessageType),
              createdAt: DateTime.utc(2026, 1, 2),
            ),
          );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(chat.isCurrentForm(older), isFalse);
    },
  );
}
