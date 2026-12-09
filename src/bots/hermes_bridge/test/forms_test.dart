import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:hermes_bridge/hermes_bridge.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';

/// Forms through the real runtime (spec 2026-12-08-bot-forms, "hermes_bridge"):
/// Hermes asks with `[form: ...]`, the owner answers, non-secret answers
/// reach Hermes as text, a secret lands in the secrets file only.
void main() {
  const secret = 'sk-TOP...ALUE';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice;
  late CallTypeBot bot;
  late BotSecrets secrets;
  final prompts = <String>[];
  final replies = <String>[];
  final logs = <String>[];
  var readSoFar = 0;

  Stream<HermesEvent> stream(
    String text, {
    required String conversationId,
  }) async* {
    prompts.add(text);
    yield HermesCompleted(replies.isEmpty ? 'ok' : replies.removeAt(0));
  }

  setUp(() async {
    prompts.clear();
    replies.clear();
    logs.clear();
    readSoFar = 0;
    dir = await Directory.systemTemp.createTemp('hermes_bridge_forms');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.handles['CT-AAAA-0001'] = alice.id;
    api.keyBundles[alice.id] = await alice.keyBundle();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    secrets = await BotSecrets.open(
      '${dir.path}/bot.store.secrets',
      base64Decode(testStoreKey),
    );
  });

  /// [secretsOn] false = the bridge runs `unisolated` (spec 2026-12-09-spaces
  /// arch-key-isolation 2.0): no secrets file, no secret fields.
  Future<void> startBridge({bool secretsOn = true}) => runBridge(
    bot,
    ackReactions: false,
    allowedHandles: {'CT-AAAA-0001'},
    stream: stream,
    progress: ProgressSettings.never,
    forms: HermesForms(secrets: secretsOn ? secrets : null, language: 'cs'),
    log: logs.add,
  );

  tearDown(() async {
    await bot.close();
    await alice.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<List<Map<String, dynamic>>> sentToAlice() async {
    final calls = hub.calls('SendReliableDirectFanout');
    final out = <Map<String, dynamic>>[];
    for (var i = readSoFar; i < calls.length; i++) {
      final copies = calls[i][3] as Map<String, String>;
      if (copies.containsKey(alice.id)) {
        out.add(await alice.readPayload(bot.deviceId, copies[alice.id]!));
      }
    }
    readSoFar = calls.length;
    return out;
  }

  Future<void> answer(
    Map<String, dynamic> request,
    Map<String, Object?> a,
  ) async {
    final response = FormResponse(
      formId: FormRequest.tryParse(request[formKey])!.id,
      messageId: request['id'] as String,
      state: BotFormState.submitted,
      answers: a,
      answeredAt: DateTime.now().millisecondsSinceEpoch,
    );
    hub.deliver(
      await alice.messageTo(
        bot.deviceId,
        api.botBundle,
        response.encode(),
        extra: {'type': formResponseType},
      ),
    );
  }

  const secretAsk =
      'Send me your key.\n[form: {"id":"openai","title":"OpenAI key","fields":'
      '[{"id":"key","label":"API key","type":"secret","required":true},'
      '{"id":"model","label":"Model","type":"choice","options":["a","b"]}]}]';

  test('Hermes asks, the secret never reaches Hermes', () async {
    await startBridge();
    replies
      ..add(secretAsk)
      ..add('Thanks, stored.');
    hub.deliver(await alice.messageTo(bot.deviceId, api.botBundle, 'setup'));
    await until(() => hub.calls('SendReliableDirectFanout').length == 2);
    final out = await sentToAlice();
    expect(out.first['body'], 'Send me your key.');
    expect(out.last['body'], startsWith('Bot žádá o vyplnění formuláře'));
    expect(prompts.first, contains('[form: {JSON}]'));

    await answer(out.last, {'key': secret, 'model': 'b'});
    await until(() => hub.calls('SendReliableDirectFanout').length == 3);
    expect(secrets.get('openai_key'), secret);
    final prompt = prompts.last;
    expect(prompt, contains('API key: saved as secret:openai_key'));
    expect(prompt, contains('Model: b'));
    expect(prompt, isNot(contains(secret)));
    expect((await sentToAlice()).single['body'], 'Thanks, stored.');
    for (final line in logs) {
      expect(line, isNot(contains(secret)));
    }
    for (final f in dir.listSync().whereType<File>()) {
      expect(
        utf8.decode(f.readAsBytesSync(), allowMalformed: true),
        isNot(contains(secret)),
        reason: f.path,
      );
    }
  });

  test(
    'an invalid directive is dropped with a note, nothing is sent',
    () async {
      await startBridge();
      replies.add('Here.\n[form: {"id":"x","title":"T","fields":[]}]');
      hub.deliver(await alice.messageTo(bot.deviceId, api.botBundle, 'go'));
      await until(() => hub.calls('SendReliableDirectFanout').length == 2);
      final out = await sentToAlice();
      expect(out.first['body'], 'Here.');
      expect(out.last['body'], startsWith('(Form not sent'));
      expect(out.every((m) => m[formKey] == null), isTrue);
    },
  );

  test('unisolated: a form asking for a secret is not sent, the hint '
      'never offers secret fields', () async {
    await startBridge(secretsOn: false);
    replies.add(secretAsk);
    hub.deliver(await alice.messageTo(bot.deviceId, api.botBundle, 'setup'));
    await until(() => hub.calls('SendReliableDirectFanout').length == 2);
    final out = await sentToAlice();
    expect(out.first['body'], 'Send me your key.');
    expect(out.last['body'], startsWith('(Form not sent'));
    expect(out.every((m) => m[formKey] == null), isTrue);
    expect(prompts.first, contains('Never ask for passwords or keys'));
    expect(logs.join('\n'), contains('refused: the bridge runs unisolated'));
  });
}
