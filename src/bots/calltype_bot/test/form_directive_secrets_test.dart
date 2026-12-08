import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// `[form: {...}]` parsing (models and Hermes write it) and the encrypted
/// secrets file (spec 2026-12-08-bot-forms section 5).
void main() {
  final now = DateTime.utc(2026, 12, 8, 12);

  group('extractFormDirectives', () {
    const survey =
        '{"id":"lunch","title":"Lunch","description":"Pick one",'
        '"fields":[{"id":"pick","label":"Pick","type":"choice",'
        '"options":["pizza","sushi"],"required":true},'
        '{"id":"rate","label":"Rate","type":"number","min":1,"max":5}],'
        '"submit":"Vote","ttlMinutes":30}';

    test('builds the form and removes the directive from the text', () {
      final r = extractFormDirectives(
        'Sure, fill this in:\n[form: $survey]\nThanks!',
        now: now,
      );
      expect(r.errors, isEmpty);
      expect(r.text, 'Sure, fill this in:\nThanks!');
      final form = r.forms.single.form;
      expect(form.id, 'lunch');
      expect(form.submit, 'Vote');
      expect(form.expiresAt, now.add(const Duration(minutes: 30)));
      expect(form.fields.map((f) => f.type), [
        FormFieldType.choice,
        FormFieldType.number,
      ]);
      expect(form.fields.first.options, ['pizza', 'sushi']);
    });

    test('brackets and braces inside strings do not end the directive', () {
      final r = extractFormDirectives(
        '[form: {"id":"f","title":"A ] tricky } title","fields":'
        '[{"id":"a","label":"x [y]","type":"text"}]}]',
        now: now,
      );
      expect(r.errors, isEmpty);
      expect(r.forms.single.form.title, 'A ] tricky } title');
      expect(r.text, '');
    });

    test('a secret field makes the form sensitive; default ttl is 10 min', () {
      final r = extractFormDirectives(
        '[form: {"id":"k","title":"Key","fields":'
        '[{"id":"key","label":"API key","type":"secret","required":true}]}]',
        now: now,
      );
      final form = r.forms.single.form;
      expect(form.sensitive, isTrue);
      expect(form.expiresAt, now.add(defaultFormLifetime));
    });

    test('only a directive that starts a line counts; prose is untouched', () {
      const prose = 'Write [form: {"id":"x"}] on a line of its own.';
      final r = extractFormDirectives(prose, now: now);
      expect(r.forms, isEmpty);
      expect(r.errors, isEmpty);
      expect(r.text, prose);
    });

    test('invalid directives are removed and reported without echoing '
        'values', () {
      for (final bad in [
        '[form: {not json}]',
        '[form: {"id":"a","title":"T","fields":[]}]',
        '[form: {"id":"a bad","title":"T","fields":[{"id":"a","label":"A","type":"text"}]}]',
        '[form: {"id":"a","title":"T","fields":[{"id":"a","label":"A","type":"file"}]}]',
        '[form: {"id":"a","title":"T","ttlMinutes":99999,"fields":[{"id":"a","label":"A","type":"text"}]}]',
        '[form: {"id":"a","title":"T","fields":"x"}]',
        '[form: {"id":"a","title":"T","fields":[{"id":"a","label":"A","type":"text"}]',
      ]) {
        final r = extractFormDirectives('Hello\n$bad\nBye', now: now);
        expect(r.forms, isEmpty, reason: bad);
        expect(r.errors, hasLength(1), reason: bad);
        expect(r.errors.single, startsWith('form directive ignored'));
      }
    });

    test('at most three forms per answer', () {
      const one =
          '[form: {"id":"IDX","title":"T","fields":[{"id":"a","label":"A","type":"text"}]}]';
      final text = [
        for (var i = 0; i < 5; i++) one.replaceAll('IDX', 'f$i'),
      ].join('\n');
      final r = extractFormDirectives(text, now: now);
      expect(r.forms, hasLength(maxFormsPerAnswer));
      expect(r.errors, hasLength(2));
    });

    test('text without a directive comes back unchanged', () {
      const text = 'Plain\n\n\n\nanswer  ';
      expect(extractFormDirectives(text, now: now).text, text);
    });
  });

  group('BotSecrets', () {
    late Directory dir;
    late Uint8List key;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('bot_secrets_test');
      key = base64Decode(testStoreKey);
    });
    tearDown(() => dir.delete(recursive: true));

    test(
      'stores values encrypted, survives a reopen, lists names only',
      () async {
        final path = '${dir.path}/bot.secrets';
        final s = await BotSecrets.open(path, key);
        await s.put('openai_key', 'sk-TOP-SECRET-VALUE');
        await s.put('db_password', 'hunter2-hunter2');
        expect(s.names, ['db_password', 'openai_key']);
        final raw = File(path).readAsBytesSync();
        expect(
          utf8.decode(raw, allowMalformed: true),
          isNot(contains('sk-TOP')),
        );
        expect(
          utf8.decode(raw, allowMalformed: true),
          isNot(contains('openai_key')),
        );
        final again = await BotSecrets.open(path, key);
        expect(again.get('openai_key'), 'sk-TOP-SECRET-VALUE');
        if (!Platform.isWindows) {
          expect(File(path).statSync().mode & 0x1ff, 0x180); // 0600
        }
        await again.remove('openai_key');
        expect((await BotSecrets.open(path, key)).names, ['db_password']);
      },
    );

    test('a wrong key refuses to open instead of starting empty', () async {
      final path = '${dir.path}/bot.secrets';
      await (await BotSecrets.open(path, key)).put('a', 'value-value');
      expect(
        () => BotSecrets.open(path, Uint8List.fromList(List.filled(32, 7))),
        throwsA(isA<StateError>()),
      );
    });

    test('names from a form and the name alphabet', () async {
      expect(BotSecrets.nameFor('Key-Form', 'API.key'), 'key-form_api_key');
      expect(BotSecrets.nameFor('f' * 80, 'x').length, 64);
      final s = await BotSecrets.open('${dir.path}/s', key);
      expect(() => s.put('Bad Name', 'x'), throwsArgumentError);
    });

    test('scrub hides every saved value, longest first', () async {
      final s = await BotSecrets.open('${dir.path}/s', key);
      await s.put('a', 'abcd-1234');
      await s.put('b', 'abcd-1234-longer');
      await s.put('tiny', 'xy');
      expect(
        s.scrub('token abcd-1234-longer and abcd-1234, xy stays'),
        'token [secret:b] and [secret:a], xy stays',
      );
    });
  });
}
