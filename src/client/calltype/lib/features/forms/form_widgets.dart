import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../../l10n/l10n.dart';
import 'form_response_service.dart';
import 'form_summary.dart';
import 'secure_screen.dart';

/// What the card of one form request shows.
enum FormCardState {
  open,
  answered,
  declined,
  expired,

  /// A newer request of the same form id exists.
  superseded,
}

/// The card of a bot's form request inside a chat bubble (spec
/// 2026-12-08-bot-forms section 4). The CALLER decides that the sender is a
/// bot; a form from a person never gets here (see [FormFallbackLine]).
class FormCard extends StatelessWidget {
  const FormCard({
    super.key,
    required this.form,
    required this.state,
    required this.textColor,
    this.onFill,
    this.onDecline,
  });

  final FormRequest form;
  final FormCardState state;
  final Color textColor;

  /// Opens the form screen; null hides the button.
  final VoidCallback? onFill;
  final VoidCallback? onDecline;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final status = switch (state) {
      FormCardState.open => l10n.formCardOpenUntil(
        DateFormat.yMd(
          l10n.localeName,
        ).add_Hm().format(form.expiresAt.toLocal()),
      ),
      FormCardState.answered =>
        form.sensitive ? l10n.formCardSent : l10n.formCardAnswered,
      FormCardState.declined => l10n.formCardDeclined,
      FormCardState.expired => l10n.formCardExpired,
      FormCardState.superseded => l10n.formCardSuperseded,
    };
    final canFill = onFill != null && state != FormCardState.superseded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              form.sensitive ? Icons.lock_outline : Icons.assignment_outlined,
              size: 20,
              color: textColor,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                form.title,
                style: theme.textTheme.titleSmall?.copyWith(color: textColor),
              ),
            ),
          ],
        ),
        if (form.sensitive)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              l10n.formCardSensitive,
              style: theme.textTheme.labelSmall?.copyWith(color: textColor),
            ),
          ),
        if (form.description != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              form.description!,
              style: theme.textTheme.bodyMedium?.copyWith(color: textColor),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            status,
            key: const ValueKey('form-card-status'),
            style: theme.textTheme.bodySmall?.copyWith(color: textColor),
          ),
        ),
        if (canFill)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  key: const ValueKey('form-card-fill'),
                  onPressed: onFill,
                  child: Text(
                    state == FormCardState.answered ||
                            state == FormCardState.declined
                        ? l10n.formCardChange
                        : l10n.formCardFill,
                  ),
                ),
                if (state == FormCardState.open && onDecline != null)
                  OutlinedButton(
                    key: const ValueKey('form-card-decline'),
                    onPressed: onDecline,
                    child: Text(l10n.formCardDecline),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Plain line for a form request that is not shown as a card: sent by a
/// person (never a bot), or a bot form in a place it is not allowed.
class FormFallbackLine extends StatelessWidget {
  const FormFallbackLine({super.key, required this.body, this.color});

  /// The stored row body (a form JSON); only its title is shown.
  final String? body;
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    context.l10n.formNotFromBot(FormRequest.tryDecode(body)?.title ?? ''),
    style: TextStyle(color: color),
  );
}

/// The own answer row in the chat: one line, plus the answers of a
/// questionnaire (never of a sensitive form, which holds none).
class FormSummaryContent extends StatelessWidget {
  const FormSummaryContent({
    super.key,
    required this.summary,
    this.form,
    required this.textColor,
  });

  final FormSummary summary;

  /// The request, to name the fields; null when it is gone.
  final FormRequest? form;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final headline = switch (summary.state) {
      BotFormState.declined => l10n.formSummaryDeclined(summary.title),
      _ =>
        summary.sensitive
            ? l10n.formSummarySentPrivate(summary.title)
            : l10n.formSummarySent(summary.title),
    };
    final lines = <String>[
      if (!summary.sensitive && summary.state == BotFormState.submitted)
        for (final e in summary.answers.entries)
          '${form?.field(e.key)?.label ?? e.key}: '
              '${formatFormAnswer(l10n, form?.field(e.key), e.value)}',
    ];
    final style = Theme.of(
      context,
    ).textTheme.bodyMedium?.copyWith(color: textColor);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(headline, style: style?.copyWith(fontWeight: FontWeight.w600)),
        for (final line in lines) Text(line, style: style),
      ],
    );
  }
}

/// A value of an answer as a person reads it.
String formatFormAnswer(
  AppLocalizations l10n,
  BotFormField? field,
  Object? value,
) {
  if (value is bool) return value ? l10n.formYes : l10n.formNo;
  if (value is List) return value.join(', ');
  if (value is num) {
    return value == value.truncate() ? '${value.truncate()}' : '$value';
  }
  if (field?.type == FormFieldType.date && value is String) {
    final date = DateTime.tryParse(value);
    if (date != null) return DateFormat.yMMMd(l10n.localeName).format(date);
  }
  return '$value';
}

/// Opens the form screen for [form]. [onSubmit] sends the answers; the
/// screen closes with true after a successful send.
Future<bool?> showFormScreen(
  BuildContext context, {
  required FormRequest form,
  required Future<FormSendResult> Function(Map<String, Object?> answers)
  onSubmit,
  Map<String, Object?> initial = const {},
  SecureScreen secureScreen = const SecureScreen(),
}) => Navigator.of(context).push<bool>(
  MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => FormScreen(
      form: form,
      onSubmit: onSubmit,
      initial: initial,
      secureScreen: secureScreen,
    ),
  ),
);

/// The form itself: one widget per field type, validation before sending.
///
/// Secret and one-time-code fields are obscured, switch off suggestions,
/// autocorrect, autofill and the keyboard's personalised learning, and a
/// sensitive form turns the secure window on while it is open. The values
/// exist only in the controllers below and are cleared when the screen
/// closes (decision F12).
class FormScreen extends StatefulWidget {
  const FormScreen({
    super.key,
    required this.form,
    required this.onSubmit,
    this.initial = const {},
    this.secureScreen = const SecureScreen(),
  });

  final FormRequest form;
  final Future<FormSendResult> Function(Map<String, Object?> answers) onSubmit;

  /// Previous answers of a questionnaire the user changes.
  final Map<String, Object?> initial;
  final SecureScreen secureScreen;

  @override
  State<FormScreen> createState() => _FormScreenState();
}

class _FormScreenState extends State<FormScreen> {
  final _texts = <String, TextEditingController>{};
  final _single = <String, String?>{};
  final _multi = <String, Set<String>>{};
  final _bools = <String, bool?>{};
  final _dates = <String, DateTime?>{};
  final _revealed = <String>{};
  var _errors = <String, String>{};
  var _sending = false;
  String? _banner;

  @override
  void initState() {
    super.initState();
    for (final f in widget.form.fields) {
      final initial = widget.initial[f.id];
      if (f.type.isTextLike || f.type == FormFieldType.number) {
        _texts[f.id] = TextEditingController(
          text: initial == null ? '' : '$initial',
        );
      } else if (f.type == FormFieldType.choice) {
        _single[f.id] = initial is String ? initial : null;
      } else if (f.type == FormFieldType.multichoice) {
        _multi[f.id] = {if (initial is List) ...initial.whereType<String>()};
      } else if (f.type == FormFieldType.yesno) {
        _bools[f.id] = initial is bool ? initial : null;
      } else if (f.type == FormFieldType.date && initial is String) {
        _dates[f.id] = DateTime.tryParse(initial);
      }
    }
    if (widget.form.sensitive) widget.secureScreen.set(true);
  }

  @override
  void dispose() {
    for (final c in _texts.values) {
      c.clear();
      c.dispose();
    }
    if (widget.form.sensitive) widget.secureScreen.set(false);
    super.dispose();
  }

  Map<String, Object?> _collect({Map<String, String>? errors}) {
    final answers = <String, Object?>{};
    for (final f in widget.form.fields) {
      switch (f.type) {
        case FormFieldType.text:
        case FormFieldType.multiline:
          final t = _texts[f.id]!.text.trim();
          if (t.isNotEmpty) answers[f.id] = t;
        case FormFieldType.secret:
        case FormFieldType.otp:
          // Verbatim: a secret may legitimately start or end with a blank.
          final t = _texts[f.id]!.text;
          if (t.isNotEmpty) answers[f.id] = t;
        case FormFieldType.number:
          final t = _texts[f.id]!.text.trim().replaceAll(',', '.');
          if (t.isEmpty) break;
          final n = num.tryParse(t);
          if (n == null || !n.isFinite) {
            errors?[f.id] = 'type';
          } else {
            answers[f.id] = n;
          }
        case FormFieldType.choice:
          final v = _single[f.id];
          if (v != null) answers[f.id] = v;
        case FormFieldType.multichoice:
          final picked = _multi[f.id]!;
          if (picked.isNotEmpty) {
            answers[f.id] = [
              for (final o in f.options)
                if (picked.contains(o)) o,
            ];
          }
        case FormFieldType.yesno:
          final v = _bools[f.id];
          if (v != null) answers[f.id] = v;
        case FormFieldType.date:
          final d = _dates[f.id];
          if (d != null) {
            answers[f.id] = DateFormat('yyyy-MM-dd').format(d);
          }
      }
    }
    return answers;
  }

  Future<void> _submit() async {
    final parseErrors = <String, String>{};
    final answers = _collect(errors: parseErrors);
    final errors = {
      ...validateFormAnswers(widget.form, answers),
      ...parseErrors,
    };
    if (errors.isNotEmpty) {
      setState(() {
        _errors = errors;
        _banner = null;
      });
      return;
    }
    setState(() {
      _sending = true;
      _errors = const {};
      _banner = null;
    });
    final result = await widget.onSubmit(answers);
    if (!mounted) return;
    if (result.ok) {
      // The values leave memory now, before the screen animates away.
      for (final c in _texts.values) {
        c.clear();
      }
      Navigator.of(context).pop(true);
      return;
    }
    final l10n = context.l10n;
    switch (result.problem) {
      case FormSendProblem.invalidAnswers:
        setState(() {
          _sending = false;
          _errors = result.errors;
        });
      case FormSendProblem.network:
        setState(() {
          _sending = false;
          _banner = l10n.formSendFailed;
        });
      case FormSendProblem.expired:
        setState(() {
          _sending = false;
          _banner = l10n.formExpiredNow;
        });
      default:
        setState(() {
          _sending = false;
          _banner = l10n.formNotAvailable;
        });
    }
  }

  String? _errorText(BotFormField f) {
    final code = _errors[f.id];
    if (code == null) return null;
    final l10n = context.l10n;
    return switch (code) {
      'required' => l10n.formErrorRequired,
      'length' =>
        f.min != null && (_texts[f.id]?.text.length ?? 0) < f.min!
            ? l10n.formErrorTooShort(f.min!.toInt())
            : l10n.formErrorTooLong(f.maxLength),
      'type' =>
        f.type == FormFieldType.number
            ? l10n.formErrorNumber
            : l10n.formErrorRequired,
      'range' =>
        f.min != null && (num.tryParse(_texts[f.id]?.text ?? '') ?? 0) < f.min!
            ? l10n.formErrorNumberMin('${f.min}')
            : l10n.formErrorNumberMax('${f.max}'),
      'option' => l10n.formErrorPickOne,
      'count' =>
        (_multi[f.id]?.length ?? 0) < (f.min ?? 1)
            ? l10n.formErrorTooFewOptions((f.min ?? 1).toInt())
            : l10n.formErrorTooManyOptions((f.max ?? f.options.length).toInt()),
      'date' => l10n.formErrorDate,
      _ => l10n.formErrorRequired,
    };
  }

  Widget _field(BotFormField f) {
    final l10n = context.l10n;
    final label = f.required ? '${f.label} *' : f.label;
    final error = _errorText(f);
    switch (f.type) {
      case FormFieldType.text:
      case FormFieldType.multiline:
      case FormFieldType.secret:
      case FormFieldType.otp:
      case FormFieldType.number:
        final secret = f.type.isSecret;
        final hidden = secret && !_revealed.contains(f.id);
        return TextField(
          key: ValueKey('form-field-${f.id}'),
          controller: _texts[f.id],
          enabled: !_sending,
          obscureText: hidden,
          // Secure input (spec section 4): nothing the user types in a
          // secret field is suggested, corrected, learnt or offered to an
          // autofill service.
          enableSuggestions: !secret,
          autocorrect: !secret,
          enableIMEPersonalizedLearning: !secret,
          autofillHints: secret ? null : const <String>[],
          smartDashesType: secret ? SmartDashesType.disabled : null,
          smartQuotesType: secret ? SmartQuotesType.disabled : null,
          keyboardType: switch (f.type) {
            FormFieldType.secret ||
            FormFieldType.otp => TextInputType.visiblePassword,
            FormFieldType.number => TextInputType.numberWithOptions(
              decimal: true,
              signed: (f.min ?? 0) < 0,
            ),
            FormFieldType.multiline => TextInputType.multiline,
            _ => TextInputType.text,
          },
          inputFormatters: f.type == FormFieldType.number
              ? [FilteringTextInputFormatter.allow(RegExp(r'[0-9eE.,+\-]'))]
              : null,
          minLines: f.type == FormFieldType.multiline ? 3 : 1,
          maxLines: f.type == FormFieldType.multiline ? 8 : 1,
          decoration: InputDecoration(
            labelText: label,
            hintText: f.hint,
            errorText: error,
            border: const OutlineInputBorder(),
            suffixIcon: secret
                ? IconButton(
                    key: ValueKey('form-reveal-${f.id}'),
                    tooltip: hidden ? l10n.formShowSecret : l10n.formHideSecret,
                    icon: Icon(
                      hidden
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    onPressed: () => setState(() {
                      if (!_revealed.remove(f.id)) _revealed.add(f.id);
                    }),
                  )
                : null,
          ),
        );
      case FormFieldType.choice:
        return _group(label, error, [
          for (final (i, o) in f.options.indexed)
            ListTile(
              key: ValueKey('form-field-${f.id}-option-$i'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              enabled: !_sending,
              leading: Icon(
                _single[f.id] == o
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
              ),
              title: Text(o),
              selected: _single[f.id] == o,
              onTap: () => setState(() {
                // A second tap on an optional choice withdraws it.
                _single[f.id] = _single[f.id] == o && !f.required ? null : o;
              }),
            ),
        ]);
      case FormFieldType.multichoice:
        return _group(label, error, [
          for (final (i, o) in f.options.indexed)
            CheckboxListTile(
              key: ValueKey('form-field-${f.id}-option-$i'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: Text(o),
              value: _multi[f.id]!.contains(o),
              onChanged: _sending
                  ? null
                  : (on) => setState(() {
                      on == true
                          ? _multi[f.id]!.add(o)
                          : _multi[f.id]!.remove(o);
                    }),
            ),
        ]);
      case FormFieldType.yesno:
        return _group(label, error, [
          SegmentedButton<bool>(
            key: ValueKey('form-field-${f.id}'),
            emptySelectionAllowed: true,
            showSelectedIcon: false,
            segments: [
              ButtonSegment(value: true, label: Text(l10n.formYes)),
              ButtonSegment(value: false, label: Text(l10n.formNo)),
            ],
            selected: {if (_bools[f.id] != null) _bools[f.id]!},
            onSelectionChanged: _sending
                ? null
                : (s) => setState(
                    () => _bools[f.id] = s.isEmpty ? null : s.single,
                  ),
          ),
        ]);
      case FormFieldType.date:
        final date = _dates[f.id];
        return _group(label, error, [
          ListTile(
            key: ValueKey('form-field-${f.id}'),
            contentPadding: EdgeInsets.zero,
            enabled: !_sending,
            leading: const Icon(Icons.event_outlined),
            title: Text(
              date == null
                  ? l10n.formPickDate
                  : DateFormat.yMMMd(l10n.localeName).format(date),
            ),
            trailing: date == null || f.required
                ? null
                : IconButton(
                    tooltip: l10n.formClear,
                    icon: const Icon(Icons.clear),
                    onPressed: () => setState(() => _dates[f.id] = null),
                  ),
            onTap: () async {
              final now = DateTime.now();
              final picked = await showDatePicker(
                context: context,
                initialDate: date ?? now,
                firstDate: DateTime(1900),
                lastDate: DateTime(2100),
              );
              if (picked != null && mounted) {
                setState(() => _dates[f.id] = picked);
              }
            },
          ),
        ]);
    }
  }

  Widget _group(String label, String? error, List<Widget> children) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: theme.textTheme.titleSmall),
        ...children,
        if (error != null)
          Text(
            error,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final form = widget.form;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(form.title)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (form.sensitive)
              Card(
                color: theme.colorScheme.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      const Icon(Icons.lock_outline),
                      const SizedBox(width: 12),
                      Expanded(child: Text(l10n.formSensitiveNotice)),
                    ],
                  ),
                ),
              ),
            if (form.description != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(form.description!),
              ),
            for (final f in form.fields)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: _field(f),
              ),
            if (_banner != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(
                  _banner!,
                  key: const ValueKey('form-banner'),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            const SizedBox(height: 24),
            FilledButton(
              key: const ValueKey('form-submit'),
              onPressed: _sending ? null : _submit,
              child: _sending
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(form.submit ?? l10n.formSubmitDefault),
            ),
          ],
        ),
      ),
    );
  }
}
