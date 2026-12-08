import 'package:calltype/features/forms/form_response_service.dart';
import 'package:calltype/features/forms/form_summary.dart';
import 'package:calltype/features/forms/form_widgets.dart';
import 'package:calltype/features/forms/secure_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

class _FakeSecure extends SecureScreen {
  _FakeSecure(this.log);
  final List<bool> log;
  @override
  Future<void> set(bool on) async => log.add(on);
}

final _expires = DateTime.utc(2026, 12, 8, 12, 30);

FormRequest _form(List<BotFormField> fields, {String? description}) =>
    FormRequest(
      id: 'f',
      title: 'Setup',
      description: description,
      fields: fields,
      expiresAt: _expires,
    );

void main() {
  group('FormCard', () {
    Widget card(
      FormRequest form,
      FormCardState state, {
      VoidCallback? onFill,
      VoidCallback? onDecline,
    }) => localizedApp(
      home: Scaffold(
        body: FormCard(
          form: form,
          state: state,
          textColor: Colors.black,
          onFill: onFill,
          onDecline: onDecline,
        ),
      ),
    );

    final plain = _form(const [
      BotFormField(id: 'a', label: 'A', type: FormFieldType.text),
    ], description: 'Why we ask');
    final secret = _form(const [
      BotFormField(id: 'k', label: 'K', type: FormFieldType.secret),
    ]);

    testWidgets('open: title, description, both buttons that call back', (
      tester,
    ) async {
      var fill = 0, decline = 0;
      await tester.pumpWidget(
        card(
          plain,
          FormCardState.open,
          onFill: () => fill++,
          onDecline: () => decline++,
        ),
      );
      expect(find.text('Setup'), findsOneWidget);
      expect(find.text('Why we ask'), findsOneWidget);
      expect(find.textContaining('Open until'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('form-card-fill')));
      await tester.tap(find.byKey(const ValueKey('form-card-decline')));
      expect((fill, decline), (1, 1));
      expect(find.text(l10nEn.formCardFill), findsOneWidget);
    });

    testWidgets('a sensitive form says so and shows a lock', (tester) async {
      await tester.pumpWidget(card(secret, FormCardState.open, onFill: () {}));
      expect(find.text(l10nEn.formCardSensitive), findsOneWidget);
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);
    });

    testWidgets('expired and superseded cards have no buttons', (tester) async {
      for (final (state, text) in [
        (FormCardState.expired, l10nEn.formCardExpired),
        (FormCardState.superseded, l10nEn.formCardSuperseded),
      ]) {
        await tester.pumpWidget(card(plain, state));
        expect(find.text(text), findsOneWidget);
        expect(find.byKey(const ValueKey('form-card-fill')), findsNothing);
        expect(find.byKey(const ValueKey('form-card-decline')), findsNothing);
      }
    });

    testWidgets('answered questionnaire offers a change, a sent secret '
        'form offers nothing', (tester) async {
      await tester.pumpWidget(
        card(plain, FormCardState.answered, onFill: () {}),
      );
      expect(find.text(l10nEn.formCardAnswered), findsOneWidget);
      expect(find.text(l10nEn.formCardChange), findsOneWidget);
      expect(find.byKey(const ValueKey('form-card-decline')), findsNothing);
      await tester.pumpWidget(card(secret, FormCardState.answered));
      expect(find.text(l10nEn.formCardSent), findsOneWidget);
      expect(find.byKey(const ValueKey('form-card-fill')), findsNothing);
    });

    testWidgets('a form from a person is only a plain line', (tester) async {
      await tester.pumpWidget(
        localizedApp(
          home: Scaffold(body: FormFallbackLine(body: plain.encode())),
        ),
      );
      expect(find.text(l10nEn.formNotFromBot('Setup')), findsOneWidget);
      expect(find.byKey(const ValueKey('form-card-fill')), findsNothing);
    });
  });

  group('FormSummaryContent', () {
    testWidgets('shows a questionnaire answer with the field labels', (
      tester,
    ) async {
      final form = _form(const [
        BotFormField(
          id: 'pick',
          label: 'Pick',
          type: FormFieldType.choice,
          options: ['a', 'b'],
        ),
        BotFormField(id: 'ok', label: 'Fine?', type: FormFieldType.yesno),
      ]);
      final summary = FormSummary(
        formId: 'f',
        requestId: 'r',
        title: 'Setup',
        state: BotFormState.submitted,
        sensitive: false,
        answeredAt: 1,
        answers: const {'pick': 'a', 'ok': true},
      );
      await tester.pumpWidget(
        localizedApp(
          home: Scaffold(
            body: FormSummaryContent(
              summary: summary,
              form: form,
              textColor: Colors.black,
            ),
          ),
        ),
      );
      expect(find.text(l10nEn.formSummarySent('Setup')), findsOneWidget);
      expect(find.text('Pick: a'), findsOneWidget);
      expect(find.text('Fine?: Yes'), findsOneWidget);
    });

    testWidgets('a sensitive summary shows only "sent" even if a body '
        'carried values', (tester) async {
      final parsed = FormSummary.tryParse({
        'v': 1,
        'formId': 'f',
        'requestId': 'r',
        'title': 'OpenAI key',
        'state': 'submitted',
        'sensitive': true,
        'answeredAt': 1,
        'answers': {'k': 'sk-LEAK'},
      })!;
      await tester.pumpWidget(
        localizedApp(
          home: Scaffold(
            body: FormSummaryContent(summary: parsed, textColor: Colors.black),
          ),
        ),
      );
      expect(
        find.text(l10nEn.formSummarySentPrivate('OpenAI key')),
        findsOneWidget,
      );
      expect(find.textContaining('sk-LEAK'), findsNothing);
      expect(parsed.encode(), isNot(contains('sk-LEAK')));
    });
  });

  group('FormScreen', () {
    Future<void> open(
      WidgetTester tester,
      FormRequest form,
      Future<FormSendResult> Function(Map<String, Object?>) onSubmit, {
      SecureScreen secure = const SecureScreen(),
      Map<String, Object?> initial = const {},
    }) async {
      await tester.pumpWidget(
        localizedApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showFormScreen(
                    context,
                    form: form,
                    onSubmit: onSubmit,
                    secureScreen: secure,
                    initial: initial,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    final all = _form(const [
      BotFormField(
        id: 'name',
        label: 'Name',
        type: FormFieldType.text,
        required: true,
        max: 10,
      ),
      BotFormField(
        id: 'n',
        label: 'Age',
        type: FormFieldType.number,
        min: 1,
        max: 120,
      ),
      BotFormField(
        id: 'pick',
        label: 'Pick',
        type: FormFieldType.choice,
        options: ['a', 'b'],
        required: true,
      ),
      BotFormField(
        id: 'many',
        label: 'Many',
        type: FormFieldType.multichoice,
        options: ['x', 'y', 'z'],
      ),
      BotFormField(id: 'yn', label: 'Fine', type: FormFieldType.yesno),
      BotFormField(id: 'note', label: 'Note', type: FormFieldType.multiline),
    ]);

    testWidgets('validates required fields and ranges, then sends typed '
        'answers and closes', (tester) async {
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Map<String, Object?>? sent;
      await open(tester, all, (answers) async {
        sent = answers;
        return const FormSendResult.ok();
      });
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pump();
      expect(sent, isNull);
      expect(find.text(l10nEn.formErrorRequired), findsWidgets);

      await tester.enterText(
        find.byKey(const ValueKey('form-field-name')),
        'Ann',
      );
      await tester.enterText(find.byKey(const ValueKey('form-field-n')), '500');
      await tester.tap(find.byKey(const ValueKey('form-field-pick-option-1')));
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pump();
      expect(sent, isNull);
      expect(find.text(l10nEn.formErrorNumberMax('120')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('form-field-n')),
        '42,5',
      );
      await tester.tap(find.byKey(const ValueKey('form-field-many-option-0')));
      await tester.tap(find.byKey(const ValueKey('form-field-many-option-2')));
      await tester.tap(find.text(l10nEn.formYes));
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pumpAndSettle();
      expect(sent, {
        'name': 'Ann',
        'n': 42.5,
        'pick': 'b',
        'many': ['x', 'z'],
        'yn': true,
      });
      expect(find.byKey(const ValueKey('form-submit')), findsNothing);
    });

    testWidgets('a failed send keeps the form and shows the error', (
      tester,
    ) async {
      var calls = 0;
      final form = _form(const [
        BotFormField(id: 'a', label: 'A', type: FormFieldType.text),
      ]);
      await open(tester, form, (answers) async {
        calls++;
        return calls == 1
            ? const FormSendResult.failed(FormSendProblem.network)
            : const FormSendResult.ok();
      });
      await tester.enterText(find.byKey(const ValueKey('form-field-a')), 'x');
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pumpAndSettle();
      expect(find.text(l10nEn.formSendFailed), findsOneWidget);
      // The typed value is still there for the retry.
      expect(find.text('x'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.byKey(const ValueKey('form-submit')), findsNothing);
    });

    testWidgets('secret input is obscured, private, revealable and the '
        'secure window follows the screen', (tester) async {
      final log = <bool>[];
      final form = _form(const [
        BotFormField(
          id: 'key',
          label: 'API key',
          type: FormFieldType.secret,
          required: true,
        ),
        BotFormField(id: 'code', label: 'Code', type: FormFieldType.otp),
      ]);
      Map<String, Object?>? sent;
      await open(tester, form, (answers) async {
        sent = answers;
        return const FormSendResult.ok();
      }, secure: _FakeSecure(log));
      expect(log, [true]);
      expect(find.text(l10nEn.formSensitiveNotice), findsOneWidget);
      for (final id in ['key', 'code']) {
        final field = tester.widget<TextField>(
          find.byKey(ValueKey('form-field-$id')),
        );
        expect(field.obscureText, isTrue, reason: id);
        expect(field.enableSuggestions, isFalse, reason: id);
        expect(field.autocorrect, isFalse, reason: id);
        expect(field.enableIMEPersonalizedLearning, isFalse, reason: id);
        expect(field.autofillHints, isNull, reason: id);
      }
      await tester.tap(find.byKey(const ValueKey('form-reveal-key')));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('form-field-key')))
            .obscureText,
        isFalse,
      );
      // A secret is sent verbatim, blanks included.
      await tester.enterText(
        find.byKey(const ValueKey('form-field-key')),
        ' sk-1 ',
      );
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pumpAndSettle();
      expect(sent, {'key': ' sk-1 '});
      expect(log, [true, false]);
    });

    testWidgets('a plain form does not touch the secure window', (
      tester,
    ) async {
      final log = <bool>[];
      await open(
        tester,
        _form(const [
          BotFormField(id: 'a', label: 'A', type: FormFieldType.text),
        ]),
        (_) async => const FormSendResult.ok(),
        secure: _FakeSecure(log),
      );
      expect(log, isEmpty);
    });

    testWidgets('date field uses the picker and an earlier answer is '
        'prefilled', (tester) async {
      final form = _form(const [
        BotFormField(
          id: 'd',
          label: 'When',
          type: FormFieldType.date,
          required: true,
        ),
      ]);
      Map<String, Object?>? sent;
      await open(tester, form, (answers) async {
        sent = answers;
        return const FormSendResult.ok();
      }, initial: {'d': '2026-03-04'});
      expect(find.text('Mar 4, 2026'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('form-field-d')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('form-submit')));
      await tester.pumpAndSettle();
      expect(sent, {'d': '2026-03-04'});
    });
  });
}
