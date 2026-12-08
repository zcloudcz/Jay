import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

import 'support/fakes.dart';

/// Forms in the LLM bridge (spec 2026-12-08-bot-forms section 5): the model
/// directive, who may ask what, and above all that a secret typed into a form
/// never reaches the model, the history, the logs or an action's output.
void main() {
  const secret = 'sk-TOP-SECRET-VALUE';
  late Directory dir;
  late FakeProvider provider;
  late HistoryStore store;
  late BotSecrets secrets;
  late List<String> logs;
  final key = base64Decode(base64Encode(List.filled(32, 1)));

  LlmBridge bridge({BotSecrets? withSecrets, ActionRunner? actions}) =>
      LlmBridge(
        provider: provider,
        history: store,
        displayName: 'Pepa',
        systemPrompt: 'You are Pepa.',
        progressAfter: Duration.zero,
        secrets: withSecrets ?? secrets,
        actions: actions,
        log: logs.add,
      );

  setUp(() async {
    logs = [];
    dir = await Directory.systemTemp.createTemp('llm_forms_test');
    provider = FakeProvider();
    store = await HistoryStore.open('${dir.path}/bot.store.llm', key, cap: 20);
    secrets = await BotSecrets.open('${dir.path}/bot.secrets', key);
  });
  tearDown(() => dir.delete(recursive: true));

  const keyForm =
      '[form: {"id":"openai","title":"OpenAI key","fields":'
      '[{"id":"key","label":"API key","type":"secret","required":true}]}]';
  const survey =
      '[form: {"id":"lunch","title":"Lunch","fields":'
      '[{"id":"pick","label":"Pick","type":"choice","options":["a","b"]}]}]';

  group('the model asks', () {
    test('a form directive is sent after the answer and not shown; the '
        'history remembers the id only', () async {
      provider.scripts.add(() => answer(['Please vote.\n$survey\nThanks']));
      final sink = FakeSink();
      await bridge().handle(
        conversationId: 'c1',
        text: 'lunch?',
        sink: sink,
        formsAllowed: true,
      );
      expect(sink.texts, ['Please vote.\nThanks']);
      expect(sink.forms.single.id, 'lunch');
      final turns = await store.history('c1');
      expect(turns.last.text, contains('[form asked: lunch "Lunch"]'));
      expect(turns.last.text, isNot(contains('[form:')));
    });

    test('the prompt teaches the directive only where forms are allowed, and '
        'secrets only where sensitive forms are', () async {
      for (final (forms, sensitive) in [
        (false, false),
        (true, false),
        (true, true),
      ]) {
        provider.scripts.add(() => answer(['ok']));
        await bridge().handle(
          conversationId: 'c$forms$sensitive',
          text: 'hi',
          sink: FakeSink(),
          formsAllowed: forms,
          sensitiveFormsAllowed: sensitive,
        );
      }
      final systems = provider.calls.map((c) => c.system).toList();
      expect(systems[0], isNot(contains('[form:')));
      expect(systems[1], contains('[form: {JSON}]'));
      expect(systems[1], isNot(contains('secret, otp')));
      expect(systems[2], contains('secret, otp'));
      expect(systems[2], contains('saved as secret:'));
    });

    test('a sensitive form is refused in groups and without a secrets '
        'file; a questionnaire still goes', () async {
      provider.scripts.add(() => answer(['Here:\n$keyForm\n$survey']));
      final sink = FakeSink();
      await bridge().handle(
        conversationId: 'g1',
        text: 'setup',
        sink: sink,
        formsAllowed: true,
        sensitiveFormsAllowed: false,
      );
      expect(sink.forms.map((f) => f.id), ['lunch']);
      expect(sink.texts.single, contains(FormTexts.sensitiveNotAllowed));
    });

    test(
      'a directive without permission stays out: not sent, not shown',
      () async {
        provider.scripts.add(() => answer(['Hello\n$survey']));
        final sink = FakeSink();
        await bridge().handle(conversationId: 'c1', text: 'x', sink: sink);
        expect(sink.forms, isEmpty);
        // Without permission the text is untouched (the directive is just text).
        expect(sink.texts.single, contains('[form:'));
      },
    );

    test(
      'an invalid directive is reported to the user, nothing is sent',
      () async {
        provider.scripts.add(
          () => answer(['Hm\n[form: {"id":"x","title":"T","fields":[]}]']),
        );
        final sink = FakeSink();
        await bridge().handle(
          conversationId: 'c1',
          text: 'x',
          sink: sink,
          formsAllowed: true,
        );
        expect(sink.forms, isEmpty);
        expect(sink.texts.single, contains('Form not sent'));
      },
    );

    test(
      'a form that cannot be delivered is reported and not remembered',
      () async {
        provider.scripts.add(() => answer(['Vote:\n$survey']));
        final sink = FakeSink()..formFailure = StateError('offline');
        await bridge().handle(
          conversationId: 'c1',
          text: 'x',
          sink: sink,
          formsAllowed: true,
        );
        expect(sink.texts, contains(FormTexts.refused(FormTexts.sendFailed)));
        expect(
          (await store.history('c1')).last.text,
          isNot(contains('form asked')),
        );
      },
    );
  });

  group('the answer arrives', () {
    FormRequest form(String directive) =>
        extractFormDirectives(directive).forms.single.form;

    BotFormResponse response(
      FormRequest f,
      Map<String, Object?> answers, {
      BotFormState state = BotFormState.submitted,
    }) => BotFormResponse.internal(
      formId: f.id,
      messageId: 'm1',
      state: state,
      answers: answers,
      senderId: 'alice',
      conversationId: 'alice',
      groupId: null,
      sensitive: f.sensitive,
      form: f,
      answeredAt: 1,
    );

    test('a secret is saved, the model learns only its name', () async {
      final f = form(keyForm);
      provider.scripts.add(() => answer(['Thanks, saved.']));
      final sink = FakeSink();
      await bridge().handleFormResponse(
        conversationId: 'alice',
        response: response(f, {'key': secret}),
        sink: sink,
      );
      expect(secrets.get('openai_key'), secret);
      final prompt = provider.calls.single.conversation.single.text;
      expect(prompt, contains('API key: saved as secret:openai_key'));
      expect(prompt, isNot(contains(secret)));
      // Nowhere else either.
      expect(provider.calls.single.system, isNot(contains(secret)));
      for (final t in await store.history('alice')) {
        expect(t.text, isNot(contains(secret)));
      }
      for (final line in logs) {
        expect(line, isNot(contains(secret)));
      }
      expect(sink.texts.join(), isNot(contains(secret)));
      expect(
        utf8.decode(
          File('${dir.path}/bot.store.llm').readAsBytesSync(),
          allowMalformed: true,
        ),
        isNot(contains(secret)),
      );
    });

    test('questionnaire answers go to the model as text', () async {
      final f = form(
        '[form: {"id":"lunch","title":"Lunch","fields":['
        '{"id":"pick","label":"Pick","type":"choice","options":["a","b"]},'
        '{"id":"n","label":"People","type":"number"},'
        '{"id":"ok","label":"Fine?","type":"yesno"},'
        '{"id":"d","label":"Days","type":"multichoice","options":["x","y"]}]}]',
      );
      provider.scripts.add(() => answer(['Noted.']));
      await bridge().handleFormResponse(
        conversationId: 'alice',
        response: response(f, {
          'pick': 'b',
          'n': 3,
          'ok': true,
          'd': ['x', 'y'],
        }),
        sink: FakeSink(),
      );
      expect(
        provider.calls.single.conversation.single.text,
        'Form "Lunch" (lunch) answered:\n'
        'Pick: b\nPeople: 3\nFine?: yes\nDays: x, y',
      );
      expect(secrets.names, isEmpty);
    });

    test('declined and expired are short notes', () async {
      final f = form(survey);
      provider.scripts
        ..add(() => answer(['ok']))
        ..add(() => answer(['ok']));
      await bridge().handleFormResponse(
        conversationId: 'a',
        response: response(f, {}, state: BotFormState.declined),
        sink: FakeSink(),
      );
      await bridge().handleFormResponse(
        conversationId: 'b',
        response: response(f, {}, state: BotFormState.expired),
        sink: FakeSink(),
      );
      expect(provider.calls[0].conversation.single.text, contains('declined'));
      expect(provider.calls[1].conversation.single.text, contains('expired'));
    });

    test('a failing save tells the model so, without the value', () async {
      final f = form(keyForm);
      // A secrets file in a folder that cannot be written.
      final broken = await BotSecrets.open('${dir.path}/ro/x.secrets', key);
      // The parent "directory" is a file: the first write cannot succeed.
      File('${dir.path}/ro').writeAsStringSync('not a directory');
      provider.scripts.add(() => answer(['Hm.']));
      await bridge(withSecrets: broken).handleFormResponse(
        conversationId: 'alice',
        response: response(f, {'key': secret}),
        sink: FakeSink(),
      );
      final prompt = provider.calls.single.conversation.single.text;
      expect(prompt, contains('could not be saved'));
      expect(prompt, isNot(contains(secret)));
      for (final line in logs) {
        expect(line, isNot(contains(secret)));
      }
    });
  });

  group('actions use secrets', () {
    late File script;
    late List<BridgeAction> actions;

    setUp(() async {
      script = File('${dir.path}/show.dart')
        ..writeAsStringSync('''
import 'dart:io';
void main(List<String> args) {
  print('args=\${args.join('|')}');
  print('env=\${Platform.environment['JAY_SECRET_OPENAI_KEY']}');
}
''');
      await secrets.put('openai_key', secret);
    });

    ActionRunner runner(String command) => ActionRunner(
      parseActions('show=$command'),
      secrets: secrets,
      timeout: const Duration(seconds: 60),
    );

    test('${'\$'}{secret:name} is replaced in the argument and also set as an '
        'environment variable; the output is scrubbed', () async {
      final r = await runner(
        '"${Platform.resolvedExecutable}" "${script.path}" '
        '--key=\${secret:openai_key} plain',
      ).run('show');
      expect(r.exitCode, 0, reason: r.output);
      // The child really received the value ...
      expect(r.output, contains('--key=[secret:openai_key]'));
      expect(r.output, contains('env=[secret:openai_key]'));
      // ... and the model-facing text never shows it.
      expect(r.toPromptText(), isNot(contains(secret)));
      expect(r.output, contains('plain'));
    });

    test(
      '${'\$'}{secret-env:name} as its own argument only sets the variable',
      () async {
        final plan =
            runner(
              '"${Platform.resolvedExecutable}" "${script.path}" '
              '\${secret-env:openai_key} x',
            ).launchPlan(
              parseActions('a=b').isEmpty
                  ? throw StateError('unreachable')
                  : BridgeAction(
                      'show',
                      'c',
                      splitCommandLine(
                        '"${Platform.resolvedExecutable}" "${script.path}" '
                        '\${secret-env:openai_key} x',
                      ),
                    ),
            );
        expect(plan.arguments.last, 'x');
        expect(plan.arguments.join(' '), isNot(contains(secret)));
        expect(plan.environment['JAY_SECRET_OPENAI_KEY'], secret);
      },
    );

    test(
      'an unknown secret fails the action and names only the secret',
      () async {
        final r = await runner(
          '"${Platform.resolvedExecutable}" "${script.path}" \${secret:nope}',
        ).run('show');
        expect(r.exitCode, isNull);
        expect(r.error, contains('secret:nope is not saved'));
        expect(r.toPromptText(), isNot(contains(secret)));
      },
    );

    test('references are listed for the owner and never expanded in logs', () {
      actions = parseActions(
        'x=tool --token=\${secret:openai_key} \${secret-env:other}',
      );
      expect(actions.single.secretRefs, {'openai_key', 'other'});
      expect(actions.single.toString(), contains('\${secret:openai_key}'));
    });
  });
}
