import 'dart:convert';

import 'package:calltype_protocol/messaging/form.dart';
import 'package:test/test.dart';

final _now = DateTime.utc(2026, 12, 8, 12);

FormRequest _form({
  List<BotFormField>? fields,
  DateTime? expiresAt,
  String title = 'OpenAI key',
}) => FormRequest.create(
  id: 'f1',
  title: title,
  fields:
      fields ??
      const [BotFormField(id: 'key', label: 'Key', type: FormFieldType.secret)],
  expiresAt: expiresAt,
  now: _now,
);

Map<String, Object?> _json(FormRequest f) =>
    jsonDecode(f.encode()) as Map<String, Object?>;

void main() {
  group('FormRequest', () {
    test('round-trips through the wire object and derives sensitive', () {
      final form = FormRequest.create(
        id: 'f1',
        title: '  Setup ',
        description: 'Why',
        submit: 'Go',
        now: _now,
        fields: const [
          BotFormField(id: 'a', label: 'Name', type: FormFieldType.text),
          BotFormField(
            id: 'b',
            label: 'Pick',
            type: FormFieldType.choice,
            options: ['x', 'y'],
            required: true,
          ),
          BotFormField(
            id: 'c',
            label: 'Many',
            type: FormFieldType.multichoice,
            options: ['x', 'y', 'z'],
            min: 1,
            max: 2,
          ),
          BotFormField(
            id: 'd',
            label: 'N',
            type: FormFieldType.number,
            max: 10,
          ),
          BotFormField(id: 'e', label: 'Ok?', type: FormFieldType.yesno),
          BotFormField(id: 'f', label: 'When', type: FormFieldType.date),
          BotFormField(id: 'g', label: 'Notes', type: FormFieldType.multiline),
        ],
      );
      expect(form.title, 'Setup');
      expect(form.sensitive, isFalse);
      final back = FormRequest.tryDecode(form.encode())!;
      expect(back.encode(), form.encode());
      expect(back.expiresAt, _now.add(defaultFormLifetime));
    });

    test('secret and otp fields make the form sensitive', () {
      expect(_form().sensitive, isTrue);
      expect(
        _form(
          fields: const [
            BotFormField(id: 'o', label: 'Code', type: FormFieldType.otp),
          ],
        ).sensitive,
        isTrue,
      );
    });

    test('a wire flag that contradicts the fields invalidates the form', () {
      final json = _json(_form());
      expect(FormRequest.tryParse(json), isNotNull);
      json['sensitive'] = false;
      expect(FormRequest.tryParse(json), isNull);
      final plain = _json(
        _form(
          fields: const [
            BotFormField(id: 'a', label: 'A', type: FormFieldType.text),
          ],
        ),
      )..['sensitive'] = true;
      expect(FormRequest.tryParse(plain), isNull);
    });

    test('sender refuses expired, too long and broken forms', () {
      expect(
        () => _form(expiresAt: _now.subtract(const Duration(seconds: 1))),
        throwsArgumentError,
      );
      expect(
        () => _form(expiresAt: _now.add(const Duration(days: 8))),
        throwsArgumentError,
      );
      expect(() => _form(title: ''), throwsArgumentError);
      expect(() => _form(fields: const []), throwsArgumentError);
      expect(
        () => _form(
          fields: [
            for (var i = 0; i < 21; i++)
              BotFormField(id: 'f$i', label: 'L', type: FormFieldType.text),
          ],
        ),
        throwsArgumentError,
      );
    });

    test('receiver accepts an old form (it is just expired)', () {
      final form = _form();
      final old = FormRequest.tryParse(
        _json(form)..['expiresAt'] = '2001-01-01T00:00:00Z',
      )!;
      expect(old.isExpired(_now), isTrue);
      expect(form.isExpired(_now), isFalse);
      expect(form.isExpired(_now.add(defaultFormLifetime)), isTrue);
    });

    test('field limits', () {
      BotFormField f(
        FormFieldType t, {
        String id = 'a',
        String label = 'L',
        List<String> options = const [],
        num? min,
        num? max,
        String? hint,
      }) => BotFormField(
        id: id,
        label: label,
        type: t,
        options: options,
        min: min,
        max: max,
        hint: hint,
      );
      expect(f(FormFieldType.text).problem, isNull);
      expect(f(FormFieldType.text, id: 'bad id').problem, 'id');
      expect(f(FormFieldType.text, id: 'x' * 41).problem, 'id');
      expect(f(FormFieldType.text, label: ' pad').problem, 'label');
      expect(f(FormFieldType.text, label: 'x' * 81).problem, 'label');
      expect(f(FormFieldType.text, hint: 'x' * 121).problem, 'hint');
      expect(f(FormFieldType.choice).problem, 'options');
      expect(f(FormFieldType.choice, options: ['a']).problem, 'options');
      expect(f(FormFieldType.choice, options: ['a', 'a']).problem, 'duplicate');
      expect(
        f(
          FormFieldType.choice,
          options: [for (var i = 0; i < 21; i++) '$i'],
        ).problem,
        'options',
      );
      expect(f(FormFieldType.text, options: ['a', 'b']).problem, 'options');
      expect(f(FormFieldType.text, min: 5, max: 2).problem, 'range');
      expect(f(FormFieldType.text, max: 4001).problem, 'range');
      expect(f(FormFieldType.text, max: 1.5).problem, 'range');
      expect(f(FormFieldType.yesno, min: 1).problem, 'range');
      expect(f(FormFieldType.date, max: 1).problem, 'range');
      expect(f(FormFieldType.number, min: -5, max: 5).problem, isNull);
      expect(f(FormFieldType.number, min: double.nan).problem, 'range');
      expect(
        f(FormFieldType.multichoice, options: ['a', 'b'], max: 3).problem,
        'range',
      );
    });

    test('drops structurally invalid objects', () {
      final good = _json(_form());
      expect(FormRequest.tryParse(good), isNotNull);
      for (final mutate in <void Function(Map<String, Object?>)>[
        (j) => j['v'] = 2,
        (j) => j['id'] = 'bad id',
        (j) => j['title'] = 7,
        (j) => j['fields'] = 'x',
        (j) => j['fields'] = <Object>[],
        (j) => j['expiresAt'] = 'tomorrow',
        (j) => j.remove('expiresAt'),
        (j) => j['submit'] = 5,
        (j) => j['description'] = '',
        (j) => (j['fields']! as List)[0] = {
          'id': 'k',
          'label': 'x',
          'type': 'file',
        },
        (j) => (j['fields']! as List).add((j['fields']! as List)[0]),
      ]) {
        final j = jsonDecode(jsonEncode(good)) as Map<String, Object?>;
        mutate(j);
        expect(FormRequest.tryParse(j), isNull, reason: '$j');
      }
      expect(FormRequest.tryParse('x'), isNull);
      expect(FormRequest.tryDecode('not json'), isNull);
      expect(FormRequest.tryDecode(null), isNull);
      expect(FormRequest.tryDecode('x' * (maxFormJsonBytes + 1)), isNull);
    });

    test('fallback text names the form in the sender language', () {
      final f = _form();
      expect(
        f.fallbackText(language: 'cs'),
        'Bot žádá o vyplnění formuláře, aktualizujte aplikaci: OpenAI key',
      );
      expect(f.fallbackText(), contains('please update the app'));
    });
  });

  group('validateFormAnswers', () {
    final form = FormRequest.create(
      id: 'f',
      title: 'T',
      now: _now,
      fields: const [
        BotFormField(
          id: 'name',
          label: 'Name',
          type: FormFieldType.text,
          required: true,
          max: 5,
        ),
        BotFormField(
          id: 'pick',
          label: 'Pick',
          type: FormFieldType.choice,
          options: ['a', 'b'],
        ),
        BotFormField(
          id: 'many',
          label: 'Many',
          type: FormFieldType.multichoice,
          options: ['a', 'b', 'c'],
          max: 2,
        ),
        BotFormField(
          id: 'n',
          label: 'N',
          type: FormFieldType.number,
          min: 1,
          max: 5,
        ),
        BotFormField(
          id: 'yn',
          label: 'YN',
          type: FormFieldType.yesno,
          required: true,
        ),
        BotFormField(id: 'd', label: 'D', type: FormFieldType.date),
        BotFormField(id: 'pw', label: 'PW', type: FormFieldType.secret),
      ],
    );

    test('accepts a complete valid answer', () {
      expect(
        validateFormAnswers(form, {
          'name': 'Ann',
          'pick': 'a',
          'many': ['a', 'c'],
          'n': 2.5,
          'yn': false,
          'd': '2026-02-28',
          'pw': 'secret value',
        }),
        isEmpty,
      );
      expect(validateFormAnswers(form, {'name': 'x', 'yn': true}), isEmpty);
    });

    test('reports each problem by field', () {
      final errors = validateFormAnswers(form, {
        'name': 'toolong',
        'pick': 'zzz',
        'many': ['a', 'b', 'c'],
        'n': 9,
        'd': '2026-02-31',
        'extra': 1,
      });
      expect(errors, {
        'name': 'length',
        'pick': 'option',
        'many': 'count',
        'n': 'range',
        'yn': 'required',
        'd': 'date',
        'extra': 'unknown',
      });
      expect(validateFormAnswers(form, {'yn': true})['name'], 'required');
      expect(
        validateFormAnswers(form, {'name': '   ', 'yn': true})['name'],
        'required',
      );
      expect(
        validateFormAnswers(form, {'name': 'a', 'yn': 'yes'})['yn'],
        'type',
      );
      expect(
        validateFormAnswers(form, {
          'name': 'a',
          'yn': true,
          'many': ['a', 'a'],
        })['many'],
        'option',
      );
      expect(
        validateFormAnswers(form, {
          'name': 'a',
          'yn': true,
          'd': '28.2.2026',
        })['d'],
        'date',
      );
      expect(
        validateFormAnswers(form, {
          'name': 'a',
          'yn': true,
          'n': double.nan,
        })['n'],
        'type',
      );
    });
  });

  group('FormResponse', () {
    FormResponse submitted([Map<String, Object?>? answers]) => FormResponse(
      formId: 'f1',
      messageId: 'm1',
      state: BotFormState.submitted,
      answers:
          answers ??
          {
            'key': 'sk-1',
            'c': ['a'],
            'n': 3,
            'b': true,
          },
      answeredAt: 1765200000000,
    );

    test('round-trips', () {
      final r = submitted();
      final back = FormResponse.tryDecode(r.encode())!;
      expect(back.formId, 'f1');
      expect(back.answers, r.answers);
      expect(back.answeredAt, r.answeredAt);
      expect(back.redacted, isFalse);
    });

    test('declined and redacted carry no values', () {
      const declined = FormResponse(
        formId: 'f1',
        messageId: 'm1',
        state: BotFormState.declined,
        answeredAt: 1,
      );
      expect(
        FormResponse.tryDecode(declined.encode())!.state,
        BotFormState.declined,
      );
      const marker = FormResponse(
        formId: 'f1',
        messageId: 'm1',
        state: BotFormState.submitted,
        answeredAt: 1,
        redacted: true,
      );
      final decoded = FormResponse.tryDecode(marker.encode())!;
      expect(decoded.redacted, isTrue);
      expect(decoded.answers, isEmpty);
      expect(marker.encode(), isNot(contains('answers')));
      expect(
        () => FormResponse(
          formId: 'f1',
          messageId: 'm1',
          state: BotFormState.declined,
          answers: const {'a': 'x'},
          answeredAt: 1,
        ).encode(),
        throwsArgumentError,
      );
      // A received redacted marker with values is dropped, never trusted.
      final sneaky = jsonEncode({
        'v': 1,
        'formId': 'f1',
        'messageId': 'm1',
        'state': 'submitted',
        'redacted': true,
        'answers': {'a': 'secret'},
        'answeredAt': 1,
      });
      expect(FormResponse.tryDecode(sneaky), isNull);
    });

    test('expired never travels', () {
      expect(
        () => const FormResponse(
          formId: 'f1',
          messageId: 'm1',
          state: BotFormState.expired,
          answeredAt: 1,
        ).encode(),
        throwsArgumentError,
      );
      expect(
        FormResponse.tryDecode(
          jsonEncode({
            'v': 1,
            'formId': 'f1',
            'messageId': 'm1',
            'state': 'expired',
            'answeredAt': 1,
          }),
        ),
        isNull,
      );
    });

    test('drops invalid bodies', () {
      Map<String, Object?> base() =>
          jsonDecode(submitted().encode()) as Map<String, Object?>;
      for (final mutate in <void Function(Map<String, Object?>)>[
        (j) => j['v'] = 2,
        (j) => j['formId'] = 'bad id',
        (j) => j['messageId'] = '',
        (j) => j['state'] = 'maybe',
        (j) => j['answers'] = 'x',
        (j) => j['answers'] = {'bad id': 'x'},
        (j) => j['answers'] = {'a': <String, Object?>{}},
        (j) => j['answers'] = {
          'a': [1],
        },
        (j) => j['answeredAt'] = '1',
        (j) => j['answeredAt'] = 1.5,
        (j) => j['redacted'] = 'no',
        (j) => j['groupId'] = 7,
      ]) {
        final j = base();
        mutate(j);
        expect(FormResponse.tryDecode(jsonEncode(j)), isNull, reason: '$j');
      }
      expect(FormResponse.tryDecode(null), isNull);
      expect(FormResponse.tryDecode('[]'), isNull);
      expect(FormResponse.tryDecode('x' * (maxFormResponseBytes + 1)), isNull);
    });

    test('toString never prints values', () {
      final s = submitted({'key': 'sk-TOP-SECRET'}).toString();
      expect(s, isNot(contains('TOP-SECRET')));
      expect(s, contains('key'));
    });

    test('summary id is deterministic', () {
      expect(formSummaryId('m1'), 'form-summary:m1');
    });
  });
}
