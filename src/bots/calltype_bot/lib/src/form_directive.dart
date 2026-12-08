import 'dart:convert';

import 'package:calltype_core/messaging/form.dart';

/// One `[form: {...}]` the model (or Hermes) wrote, already validated.
class FormDirective {
  const FormDirective(this.form);
  final FormRequest form;
}

/// What [extractFormDirectives] found.
class FormDirectives {
  const FormDirectives({
    required this.text,
    required this.forms,
    required this.errors,
  });

  /// The answer without the directives (what the user is shown).
  final String text;
  final List<FormDirective> forms;

  /// One line per directive that could not be used, safe to show the model
  /// or the user (never echoes field values).
  final List<String> errors;
}

/// At most this many forms from one answer.
const maxFormsPerAnswer = 3;

/// The longest lifetime a model may ask for (`ttlMinutes`), minutes.
const maxFormTtlMinutes = 7 * 24 * 60;

/// Finds `[form: {json}]` in [text], builds the forms and removes the
/// directives from the text (spec 2026-12-08-bot-forms section 5).
///
/// WHY a scanner and not a regex: the JSON holds `]` and `}` inside strings
/// and arrays (`"options": ["a", "b"]`), so the end of the directive is the
/// `]` after the BALANCED object. The directive must start a line (or the
/// text), like `[action: NAME]`, so prose that merely mentions `[form:` is
/// left alone.
///
/// The JSON is the form object without `v`, `sensitive` and `expiresAt`, plus
/// an optional `ttlMinutes` (1..[maxFormTtlMinutes], default 10).
FormDirectives extractFormDirectives(String text, {DateTime? now}) {
  final at = (now ?? DateTime.now()).toUtc();
  final forms = <FormDirective>[];
  final errors = <String>[];
  final kept = StringBuffer();
  var i = 0;
  var lineStart = true;
  while (i < text.length) {
    if (lineStart && _startsDirective(text, i)) {
      final open = text.indexOf('{', i);
      final end = open < 0 ? null : _balancedEnd(text, open);
      final close = end == null ? null : _closingBracket(text, end);
      if (open >= 0 && end != null && close != null) {
        final raw = text.substring(open, end);
        if (forms.length >= maxFormsPerAnswer) {
          errors.add('form directive ignored: at most $maxFormsPerAnswer');
        } else {
          final parsed = _build(raw, at);
          if (parsed.form != null) {
            forms.add(FormDirective(parsed.form!));
          } else {
            errors.add('form directive ignored: ${parsed.error}');
          }
        }
        i = close + 1;
        // Eat the rest of the directive's line break.
        if (i < text.length && text[i] == '\n') i++;
        lineStart = true;
        continue;
      }
      errors.add('form directive ignored: not valid JSON in brackets');
    }
    final c = text[i];
    kept.write(c);
    lineStart = c == '\n';
    i++;
  }
  final cleaned = forms.isEmpty && errors.isEmpty
      ? text
      : kept
            .toString()
            .split('\n')
            .map((l) => l.trimRight())
            .join('\n')
            .replaceAll(RegExp(r'\n{3,}'), '\n\n')
            .trim();
  return FormDirectives(text: cleaned, forms: forms, errors: errors);
}

final _head = RegExp(r'\[form:\s*', caseSensitive: false);

bool _startsDirective(String text, int i) =>
    _head.matchAsPrefix(text, i) != null;

/// Index after the object that opens at [open], or null when unbalanced.
int? _balancedEnd(String text, int open) {
  var depth = 0;
  var inString = false;
  for (var i = open; i < text.length; i++) {
    final c = text[i];
    if (inString) {
      if (c == r'\') {
        i++;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth == 0) return i + 1;
    }
  }
  return null;
}

/// Index of the `]` that closes the directive after [from] (blanks only).
int? _closingBracket(String text, int from) {
  for (var i = from; i < text.length; i++) {
    final c = text[i];
    if (c == ']') return i;
    if (c != ' ' && c != '\t') return null;
  }
  return null;
}

({FormRequest? form, String? error}) _build(String raw, DateTime now) {
  final Object? json;
  try {
    json = jsonDecode(raw);
  } on FormatException {
    return (form: null, error: 'not valid JSON');
  }
  if (json is! Map) return (form: null, error: 'not a JSON object');
  final ttl = json['ttlMinutes'];
  if (ttl != null && (ttl is! int || ttl < 1 || ttl > maxFormTtlMinutes)) {
    return (form: null, error: 'ttlMinutes must be 1..$maxFormTtlMinutes');
  }
  final fieldsRaw = json['fields'];
  if (fieldsRaw is! List) return (form: null, error: 'fields must be a list');
  final fields = <BotFormField>[];
  for (final (i, f) in fieldsRaw.indexed) {
    final field = BotFormField.tryParse(f);
    if (field == null) {
      return (form: null, error: 'field ${i + 1} is invalid');
    }
    fields.add(field);
  }
  final id = json['id'];
  final title = json['title'];
  final description = json['description'];
  final submit = json['submit'];
  if (id is! String || title is! String) {
    return (form: null, error: 'id and title are required');
  }
  if (description != null && description is! String ||
      submit != null && submit is! String) {
    return (form: null, error: 'description and submit must be text');
  }
  final form = FormRequest(
    id: id,
    title: title.trim(),
    description: (description as String?)?.trim().isEmpty ?? true
        ? null
        : description!.trim(),
    fields: List.unmodifiable(fields),
    submit: (submit as String?)?.trim().isEmpty ?? true ? null : submit!.trim(),
    expiresAt: now.add(
      ttl == null ? defaultFormLifetime : Duration(minutes: ttl as int),
    ),
  );
  final problem = form.senderProblem(now);
  if (problem != null) return (form: null, error: 'invalid form ($problem)');
  return (form: form, error: null);
}
