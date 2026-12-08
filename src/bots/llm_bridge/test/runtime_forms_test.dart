import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:llm_bridge/src/jay_glue.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';
import 'support/fakes.dart';

/// Forms through the REAL bot runtime (spec 2026-12-08-bot-forms): the model
/// asks, the owner answers, the secret lands in the secrets file and nowhere
/// else.
void main() {
  const secret = 'sk-TOP-SECRET-VALUE';
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner;
  late FakeUser stranger;
  late CallTypeBot bot;
  late FakeProvider provider;
  late HistoryStore store;
  late BotSecrets secrets;
  final logs = <String>[];
  final read = <String, List<Map<String, dynamic>>>{};
  final consumed = <String, int>{};

  setUp(() async {
    logs.clear();
    read.clear();
    consumed.clear();
    dir = await Directory.systemTemp.createTemp('llm_runtime_forms_test');
    api = await FakeApi.start();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    stranger = await FakeUser.create('00000000-0000-4000-8000-00000000000e');
    api.keyBundles[owner.id] = await owner.keyBundle();
    api.keyBundles[stranger.id] = await stranger.keyBundle();
    api.handles['CT-AAAA-0001'] = owner.id;
    hub = FakeHub();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Pepa',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    provider = FakeProvider();
    final key = base64Decode(testStoreKey);
    store = await HistoryStore.open('${dir.path}/bot.store.llm', key, cap: 20);
    secrets = await BotSecrets.open('${dir.path}/bot.store.secrets', key);
    final allowed = await resolveAllowedHandles({
      'CT-AAAA-0001',
    }, bot.deviceIdForHandle);
    await runJayGlue(
      bot,
      bridge: LlmBridge(
        provider: provider,
        history: store,
        displayName: 'Pepa',
        systemPrompt: 's',
        progressAfter: Duration.zero,
        secrets: secrets,
        log: logs.add,
      ),
      allowedIds: allowed,
      ackReactions: false,
      formLanguage: 'cs',
      log: logs.add,
    );
  });

  tearDown(() async {
    await bot.close();
    await owner.close();
    await stranger.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  // A ratchet decrypts each message once, in order: remember what was read.

  Future<List<Map<String, dynamic>>> sentTo(FakeUser user) async {
    final list = read.putIfAbsent(user.id, () => []);
    final calls = hub.calls('SendReliableDirectFanout');
    for (var i = consumed[user.id] ?? 0; i < calls.length; i++) {
      final copies = calls[i][3] as Map<String, String>;
      if (copies.containsKey(user.id)) {
        list.add(await user.readPayload(bot.deviceId, copies[user.id]!));
      }
    }
    consumed[user.id] = calls.length;
    return list;
  }

  const ask =
      'Send me your key.\n[form: {"id":"openai","title":"OpenAI key","fields":'
      '[{"id":"key","label":"API key","type":"secret","required":true}]}]';

  test(
    'the owner is asked, answers, and the model never sees the key',
    () async {
      provider.scripts
        ..add(() => answer([ask]))
        ..add(() => answer(['Saved, thanks.']));
      hub.deliver(await owner.messageTo(bot.deviceId, api.botBundle, 'setup'));
      await until(() => hub.calls('SendReliableDirectFanout').length == 2);
      final out = await sentTo(owner);
      expect(out.first['body'], 'Send me your key.');
      final request = out.last;
      expect(request['type'], 'text');
      expect(request['body'], startsWith('Bot žádá o vyplnění formuláře'));
      final form = FormRequest.tryParse(request[formKey])!;
      expect(form.sensitive, isTrue);

      final answered = FormResponse(
        formId: 'openai',
        messageId: request['id'] as String,
        state: BotFormState.submitted,
        answers: const {'key': secret},
        answeredAt: DateTime.now().millisecondsSinceEpoch,
      );
      hub.deliver(
        await owner.messageTo(
          bot.deviceId,
          api.botBundle,
          answered.encode(),
          extra: {'type': formResponseType},
        ),
      );
      await until(() => hub.calls('SendReliableDirectFanout').length == 3);
      expect(secrets.get('openai_key'), secret);
      final prompt = provider.calls.last.conversation.last.text;
      expect(prompt, contains('API key: saved as secret:openai_key'));
      expect(prompt, isNot(contains(secret)));
      expect((await sentTo(owner)).last['body'], 'Saved, thanks.');
      // Not in the history, the logs, or any file next to the bot.
      for (final t in await store.history(owner.id)) {
        expect(t.text, isNot(contains(secret)));
      }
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
    },
  );

  test('somebody else cannot answer the owner\'s form', () async {
    provider.scripts.add(() => answer([ask]));
    hub.deliver(await owner.messageTo(bot.deviceId, api.botBundle, 'setup'));
    await until(() => hub.calls('SendReliableDirectFanout').length == 2);
    final request = (await sentTo(owner)).last;
    final answered = FormResponse(
      formId: 'openai',
      messageId: request['id'] as String,
      state: BotFormState.submitted,
      answers: const {'key': secret},
      answeredAt: DateTime.now().millisecondsSinceEpoch,
    );
    final before = hub.calls('AcknowledgeMessage').length;
    hub.deliver(
      await stranger.messageTo(
        bot.deviceId,
        api.botBundle,
        answered.encode(),
        extra: {'type': formResponseType},
      ),
    );
    await until(() => hub.calls('AcknowledgeMessage').length > before);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(secrets.names, isEmpty);
    expect(provider.calls, hasLength(1));
  });
}
