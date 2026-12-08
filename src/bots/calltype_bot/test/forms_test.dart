import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Forms in the bot runtime (spec 2026-12-08-bot-forms section 5): sending a
/// request, accepting answers by the authenticated sender, refusing what does
/// not fit, and never writing a value to the log.
void main() {
  const secret = 'sk-TOP-SECRET-VALUE';
  const groupId = '11111111-1111-4111-8111-111111111111';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice;
  late FakeUser bob;
  late CallTypeBot bot;
  late List<String> logs;
  late List<BotFormResponse> got;

  setUp(() async {
    logs = [];
    got = [];
    dir = await Directory.systemTemp.createTemp('calltype_bot_forms_test');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    bob = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    api.keyBundles[alice.id] = await alice.keyBundle();
    api.keyBundles[bob.id] = await bob.keyBundle();
    api.handles['CT-AAAA-0001'] = alice.id;
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Hermes',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    api.groups[groupId] = [alice.id, bob.id, bot.deviceId];
    bot.onFormResponse((r) async => got.add(r));
    // Only alice may talk to the bot 1:1; bob is a group member.
    await bot.onMessage((_) async {}, allowSender: (id) => id == alice.id);
  });

  tearDown(() async {
    await bot.close();
    await alice.close();
    await bob.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  FormRequest secretForm({int seconds = 600}) => FormRequest.create(
    id: 'key',
    title: 'OpenAI key',
    fields: const [
      BotFormField(
        id: 'key',
        label: 'Key',
        type: FormFieldType.secret,
        required: true,
      ),
    ],
    expiresAt: DateTime.now().toUtc().add(Duration(seconds: seconds)),
  );

  FormRequest survey() => FormRequest.create(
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
    ],
  );

  /// Delivers an answer from [from]; waits for its acknowledgement.
  Future<void> answer(
    FakeUser from,
    BotSentForm sent, {
    BotFormState state = BotFormState.submitted,
    Map<String, Object?> answers = const {},
    int? at,
    String? groupId,
    String? formId,
    String? messageId,
    bool redacted = false,
  }) async {
    final before = hub.calls('AcknowledgeMessage').length;
    final body = jsonEncode({
      'v': 1,
      'formId': formId ?? sent.form.id,
      'messageId': messageId ?? sent.messageId,
      'state': state.name,
      if (state == BotFormState.submitted && !redacted) 'answers': answers,
      'groupId': groupId,
      'answeredAt': at ?? DateTime.now().millisecondsSinceEpoch,
      'redacted': redacted,
    });
    hub.deliver(
      await from.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        extra: {'type': formResponseType},
      ),
    );
    await until(() => hub.calls('AcknowledgeMessage').length == before + 1);
    // The handler runs in the conversation queue, after the ack.
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  group('sendForm', () {
    test('sends text + fallback + form object to the user', () async {
      final form = secretForm();
      final sent = await bot.sendForm(
        to: 'CT-AAAA-0001',
        form: form,
        language: 'cs',
      );
      final call = hub.calls('SendReliableDirectFanout').single;
      expect(call[0], alice.id);
      final payload = await alice.readPayload(
        bot.deviceId,
        (call[3] as Map<String, String>)[alice.id]!,
      );
      expect(payload['type'], 'text');
      expect(payload['id'], sent.messageId);
      expect(
        payload['body'],
        'Bot žádá o vyplnění formuláře, aktualizujte aplikaci: OpenAI key',
      );
      expect(FormRequest.tryParse(payload[formKey])!.encode(), form.encode());
      expect(payload[formKey]['sensitive'], isTrue);
    });

    test('refuses a sensitive form in a group and invalid forms', () async {
      expect(
        () => bot.sendForm(to: groupId, form: secretForm()),
        throwsArgumentError,
      );
      expect(
        () => bot.sendForm(
          to: 'CT-AAAA-0001',
          form: FormRequest(
            id: 'bad id',
            title: 'x',
            fields: const [],
            expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => bot.sendForm(
          to: 'CT-AAAA-0001',
          form: FormRequest(
            id: 'late',
            title: 'x',
            fields: const [
              BotFormField(id: 'a', label: 'A', type: FormFieldType.text),
            ],
            expiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
          ),
        ),
        throwsArgumentError,
      );
      expect(hub.calls('SendReliableDirectFanout'), isEmpty);
      // A questionnaire may go to a group.
      await bot.sendForm(to: groupId, form: survey());
      expect(hub.calls('SendReliableGroupFanout'), hasLength(1));
    });
  });

  group('answers', () {
    test(
      'an accepted answer reaches the handler and the future, typed',
      () async {
        final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: secretForm());
        await answer(alice, sent, answers: {'key': secret});
        expect(got, hasLength(1));
        final r = got.single;
        expect(r.state, BotFormState.submitted);
        expect(r.answers, {'key': secret});
        expect(r.senderId, alice.id);
        expect(r.conversationId, alice.id);
        expect(r.sensitive, isTrue);
        expect(r.isUpdate, isFalse);
        expect((await sent.response).answers, {'key': secret});
        expect(r.toString(), isNot(contains(secret)));
      },
    );

    test('a sensitive form is one-shot', () async {
      final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: secretForm());
      await answer(alice, sent, answers: {'key': 'first'});
      await answer(alice, sent, answers: {'key': 'second'});
      await answer(alice, sent, state: BotFormState.declined);
      expect(got.map((r) => r.answers), [
        {'key': 'first'},
      ]);
    });

    test('refused: invalid values, unknown form, redacted marker, bad '
        'context', () async {
      final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: secretForm());
      await answer(alice, sent, answers: {});
      await answer(alice, sent, answers: {'key': secret, 'extra': 'x'});
      await answer(alice, sent, answers: {'key': secret}, formId: 'other');
      await answer(alice, sent, answers: {'key': secret}, messageId: 'nope');
      await answer(alice, sent, redacted: true);
      await answer(alice, sent, answers: {'key': secret}, groupId: groupId);
      expect(got, isEmpty);
      // Still open: the right answer is accepted afterwards.
      await answer(alice, sent, answers: {'key': secret});
      expect(got, hasLength(1));
    });

    test('a 1:1 form accepts only the person it was sent to', () async {
      final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: survey());
      await answer(bob, sent, answers: {'pick': 'pizza'});
      expect(got, isEmpty);
      await answer(alice, sent, answers: {'pick': 'pizza'});
      expect(got.single.senderId, alice.id);
    });

    test(
      'a questionnaire answer can be replaced by a newer one only',
      () async {
        final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: survey());
        await answer(alice, sent, answers: {'pick': 'pizza'}, at: 1000);
        await answer(alice, sent, answers: {'pick': 'sushi'}, at: 900);
        await answer(alice, sent, answers: {'pick': 'sushi'}, at: 1000);
        await answer(alice, sent, answers: {'pick': 'sushi'}, at: 2000);
        expect(got.map((r) => r.answers['pick']), ['pizza', 'sushi']);
        expect(got.map((r) => r.isUpdate), [false, true]);
        // The future settled with the first one.
        expect((await sent.response).answers['pick'], 'pizza');
      },
    );

    test('declined is delivered without values', () async {
      final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: survey());
      await answer(alice, sent, state: BotFormState.declined);
      expect(got.single.state, BotFormState.declined);
      expect(got.single.answers, isEmpty);
    });

    test('a group questionnaire is answered by every member, also one the '
        '1:1 allowlist refuses; strangers are dropped', () async {
      final sent = await bot.sendForm(to: groupId, form: survey());
      await answer(alice, sent, answers: {'pick': 'pizza'}, groupId: groupId);
      await answer(bob, sent, answers: {'pick': 'sushi'}, groupId: groupId);
      // Wrong group id in the body.
      await answer(bob, sent, answers: {'pick': 'sushi'}, groupId: 'other');
      final carol = await FakeUser.create(
        '00000000-0000-4000-8000-00000000000c',
      );
      addTearDown(carol.close);
      api.keyBundles[carol.id] = await carol.keyBundle();
      await answer(carol, sent, answers: {'pick': 'sushi'}, groupId: groupId);
      expect(
        {for (final r in got) r.senderId: r.answers['pick']},
        {alice.id: 'pizza', bob.id: 'sushi'},
      );
      expect(got.every((r) => r.groupId == groupId), isTrue);
    });

    test(
      'while no group form is open a refused sender stays refused',
      () async {
        final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: survey());
        await answer(bob, sent, answers: {'pick': 'pizza'});
        expect(got, isEmpty);
      },
    );

    test('the future completes as expired when nobody answers', () async {
      final sent = await bot.sendForm(
        to: 'CT-AAAA-0001',
        form: secretForm(seconds: 1),
      );
      final r = await sent.response.timeout(const Duration(seconds: 5));
      expect(r.state, BotFormState.expired);
      expect(r.answers, isEmpty);
      // An answer after expiry is refused.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await answer(alice, sent, answers: {'key': secret});
      expect(got, isEmpty);
    });

    test('no value is ever written to the log', () async {
      final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: secretForm());
      await answer(alice, sent, answers: {'key': '$secret-bad', 'x': 1});
      await answer(alice, sent, answers: {'key': secret});
      await answer(alice, sent, answers: {'key': secret});
      expect(got, hasLength(1));
      expect(logs.where((l) => l.contains('Ignored form answer')), isNotEmpty);
      for (final line in logs) {
        expect(line, isNot(contains(secret)));
      }
    });
  });

  test('a handler failure is logged without values and does not stop the '
      'runtime', () async {
    bot.onFormResponse((r) async => throw StateError('boom $secret'));
    final sent = await bot.sendForm(to: 'CT-AAAA-0001', form: survey());
    await answer(alice, sent, answers: {'pick': 'pizza'});
    expect(logs.any((l) => l.contains('Form answer handler failed')), isTrue);
    for (final line in logs) {
      expect(line, isNot(contains(secret)));
    }
  });
}
