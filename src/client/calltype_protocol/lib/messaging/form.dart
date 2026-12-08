/// Wire format of bot forms (docs/superpowers/specs/2026-12-08-bot-forms.md),
/// shared by the app and the bot runtime.
///
/// A form request travels as `type: text` with a fallback body plus a `form`
/// object (old clients show the text); the answer is the control message
/// `type: form_response`. WHY nothing here throws on input from the wire:
/// both are written by ANOTHER client, so an invalid one is ignored (the
/// fallback text stays), never retried. Senders use [FormRequest.create] and
/// [FormResponse.encode], which DO throw [ArgumentError] on what a receiver
/// would drop.
library;

import 'dart:convert';

/// Payload key of the form object next to the fallback `body`.
const formKey = 'form';

/// Local `messages.type` of a received form request.
const formMessageType = 'form';

/// Local `messages.type` of the own answer summary row.
const formSummaryMessageType = 'form-summary';

/// Prefix of the deterministic id of a summary row (one per request).
const formSummaryIdPrefix = 'form-summary:';

/// Message payload `type` of an answer.
const formResponseType = 'form_response';

/// Id of the summary row of the request message [requestMessageId].
String formSummaryId(String requestMessageId) =>
    '$formSummaryIdPrefix$requestMessageId';

const maxFormIdLength = 64;
const maxFormTitle = 80;
const maxFormDescription = 500;
const minFormFields = 1;
const maxFormFields = 20;
const maxFormSubmitLabel = 30;
const maxFormFieldIdLength = 40;
const maxFormFieldLabel = 80;
const maxFormHint = 120;
const minFormOptions = 2;
const maxFormOptions = 20;
const maxFormOption = 80;

/// Default and hard limits of a text answer (characters).
const defaultTextMax = 1000;
const defaultMultilineMax = 4000;
const defaultOtpMax = 32;
const hardTextMax = 4000;

/// Longest lifetime a sender may give a form, and the default.
const maxFormLifetime = Duration(days: 7);
const defaultFormLifetime = Duration(minutes: 10);

/// Largest encoded form object / response body a receiver reads.
const maxFormJsonBytes = 16 * 1024;
const maxFormResponseBytes = 64 * 1024;

final RegExp formIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
final RegExp formFieldIdPattern = RegExp(r'^[A-Za-z0-9_]{1,40}$');
final RegExp _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// Field types of v1 (no file, no time).
enum FormFieldType {
  text,
  multiline,
  secret,
  otp,
  number,
  choice,
  multichoice,
  yesno,
  date;

  /// `secret` and `otp` make the whole form sensitive.
  bool get isSecret => this == secret || this == otp;

  bool get isTextLike =>
      this == text || this == multiline || this == secret || this == otp;

  bool get hasOptions => this == choice || this == multichoice;

  static FormFieldType? parse(Object? raw) {
    for (final t in values) {
      if (t.name == raw) return t;
    }
    return null;
  }
}

/// Number of user-visible characters (runes), so an emoji counts once.
int _len(String s) => s.runes.length;

/// One input of a form.
class BotFormField {
  const BotFormField({
    required this.id,
    required this.label,
    required this.type,
    this.required = false,
    this.hint,
    this.options = const [],
    this.min,
    this.max,
  });

  final String id;
  final String label;
  final FormFieldType type;
  final bool required;
  final String? hint;
  final List<String> options;
  final num? min;
  final num? max;

  /// Effective upper length of a text-like field.
  int get maxLength =>
      (max ??
              switch (type) {
                FormFieldType.multiline => defaultMultilineMax,
                FormFieldType.otp => defaultOtpMax,
                _ => defaultTextMax,
              })
          .toInt();

  /// Null when the field is within the wire limits, else the failing key.
  String? get problem {
    if (!formFieldIdPattern.hasMatch(id)) return 'id';
    if (!_okLabel(label, maxFormFieldLabel)) return 'label';
    if (hint != null && !_okLabel(hint!, maxFormHint)) return 'hint';
    if (type.hasOptions) {
      if (options.length < minFormOptions || options.length > maxFormOptions) {
        return 'options';
      }
      for (final o in options) {
        if (!_okLabel(o, maxFormOption)) return 'option';
      }
      if (options.toSet().length != options.length) return 'duplicate';
    } else if (options.isNotEmpty) {
      return 'options';
    }
    final lo = min;
    final hi = max;
    if (lo != null && !lo.isFinite || hi != null && !hi.isFinite) {
      return 'range';
    }
    if (type == FormFieldType.choice ||
        type == FormFieldType.yesno ||
        type == FormFieldType.date) {
      if (lo != null || hi != null) return 'range';
    } else if (type.isTextLike) {
      if (lo != null && (lo < 0 || lo != lo.truncate())) return 'range';
      if (hi != null && (hi < 1 || hi != hi.truncate() || hi > hardTextMax)) {
        return 'range';
      }
      if (lo != null && lo > maxLength) return 'range';
    } else if (type == FormFieldType.multichoice) {
      if (lo != null && (lo < 0 || lo != lo.truncate())) return 'range';
      if (hi != null && (hi < 1 || hi != hi.truncate())) return 'range';
      if (hi != null && hi > options.length) return 'range';
      if (lo != null && lo > (hi ?? options.length)) return 'range';
    }
    if (lo != null && hi != null && lo > hi) return 'range';
    return null;
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'type': type.name,
    'required': required,
    'hint': ?hint,
    if (type.hasOptions) 'options': options,
    'min': ?min,
    'max': ?max,
  };

  static BotFormField? tryParse(Object? json) {
    if (json is! Map) return null;
    final type = FormFieldType.parse(json['type']);
    final id = json['id'];
    final label = json['label'];
    final required = json['required'] ?? false;
    final hint = json['hint'];
    final options = json['options'];
    final min = json['min'];
    final max = json['max'];
    if (type == null || id is! String || label is! String) return null;
    if (required is! bool) return null;
    if (hint != null && hint is! String) return null;
    if (options != null &&
        (options is! List || options.any((o) => o is! String))) {
      return null;
    }
    if (min != null && min is! num || max != null && max is! num) return null;
    final field = BotFormField(
      id: id,
      label: label,
      type: type,
      required: required,
      hint: hint as String?,
      options: options == null ? const [] : List.unmodifiable(options as List),
      min: min as num?,
      max: max as num?,
    );
    return field.problem == null ? field : null;
  }

  @override
  String toString() => 'BotFormField($id, ${type.name})';
}

/// Untrimmed text is rejected so every client shows exactly what was sent.
bool _okLabel(String s, int max) =>
    s.isNotEmpty && s.trim() == s && _len(s) <= max;

/// A form request: what a bot asks and until when.
class FormRequest {
  const FormRequest({
    required this.id,
    required this.title,
    required this.fields,
    required this.expiresAt,
    this.description,
    this.submit,
  });

  final String id;
  final String title;
  final String? description;
  final List<BotFormField> fields;
  final String? submit;

  /// UTC instant after which nobody may answer.
  final DateTime expiresAt;

  /// Any `secret` or `otp` field makes the form sensitive (decision F4).
  bool get sensitive => fields.any((f) => f.type.isSecret);

  bool isExpired(DateTime now) => !now.toUtc().isBefore(expiresAt.toUtc());

  BotFormField? field(String fieldId) {
    for (final f in fields) {
      if (f.id == fieldId) return f;
    }
    return null;
  }

  /// Null when the form is within the wire limits, else the failing key.
  String? get problem {
    if (!formIdPattern.hasMatch(id)) return 'id';
    if (!_okLabel(title, maxFormTitle)) return 'title';
    if (description != null && !_okLabel(description!, maxFormDescription)) {
      return 'description';
    }
    if (submit != null && !_okLabel(submit!, maxFormSubmitLabel)) {
      return 'submit';
    }
    if (fields.length < minFormFields || fields.length > maxFormFields) {
      return 'fields';
    }
    final ids = <String>{};
    for (final f in fields) {
      final p = f.problem;
      if (p != null) return 'field.$p';
      if (!ids.add(f.id)) return 'duplicate';
    }
    return null;
  }

  /// Problem a SENDER must refuse on top of [problem]: the form has to be
  /// open now and not for longer than [maxFormLifetime].
  String? senderProblem(DateTime now) {
    final p = problem;
    if (p != null) return p;
    final until = expiresAt.toUtc().difference(now.toUtc());
    if (until <= Duration.zero) return 'expired';
    if (until > maxFormLifetime) return 'lifetime';
    return null;
  }

  /// A trimmed form for a sender; throws [ArgumentError] on a broken one.
  factory FormRequest.create({
    required String id,
    required String title,
    required List<BotFormField> fields,
    String? description,
    String? submit,
    DateTime? expiresAt,
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    final form = FormRequest(
      id: id,
      title: title.trim(),
      description: description?.trim().isEmpty ?? true
          ? null
          : description!.trim(),
      fields: List.unmodifiable(fields),
      submit: submit?.trim().isEmpty ?? true ? null : submit!.trim(),
      expiresAt: (expiresAt ?? at.add(defaultFormLifetime)).toUtc(),
    );
    final p = form.senderProblem(at);
    if (p != null) throw ArgumentError('Invalid form: $p');
    return form;
  }

  /// The `form` object of the wire payload.
  Map<String, Object?> toJson() => {
    'v': 1,
    'id': id,
    'title': title,
    'description': ?description,
    'fields': [for (final f in fields) f.toJson()],
    'submit': ?submit,
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    'sensitive': sensitive,
  };

  /// Canonical local `messages.body` of a form row.
  String encode() => jsonEncode(toJson());

  /// Parses the `form` object of a received payload; null when invalid.
  static FormRequest? tryParse(Object? json) {
    if (json is! Map || json['v'] != 1) return null;
    final id = json['id'];
    final title = json['title'];
    final description = json['description'];
    final fields = json['fields'];
    final submit = json['submit'];
    final expires = json['expiresAt'];
    final sensitive = json['sensitive'];
    if (id is! String || title is! String || fields is! List) return null;
    if (description != null && description is! String) return null;
    if (submit != null && submit is! String) return null;
    if (expires is! String) return null;
    final expiresAt = DateTime.tryParse(expires);
    if (expiresAt == null) return null;
    if (fields.length > maxFormFields) return null;
    final parsed = <BotFormField>[];
    for (final f in fields) {
      final field = BotFormField.tryParse(f);
      if (field == null) return null;
      parsed.add(field);
    }
    final form = FormRequest(
      id: id,
      title: title,
      description: description as String?,
      fields: List.unmodifiable(parsed),
      submit: submit as String?,
      expiresAt: expiresAt.toUtc(),
    );
    if (form.problem != null) return null;
    // A flag that contradicts the field types is a lie: fail closed.
    if (sensitive != null && sensitive != form.sensitive) return null;
    return form;
  }

  /// Parses a stored `messages.body`; null when it is not a form.
  static FormRequest? tryDecode(String? body) {
    if (body == null || body.length > maxFormJsonBytes) return null;
    try {
      return tryParse(jsonDecode(body));
    } on FormatException {
      return null;
    }
  }

  /// Readable body for clients without form support, in the sender's
  /// language (`cs` or anything else = English).
  String fallbackText({String language = 'en'}) => language == 'cs'
      ? 'Bot žádá o vyplnění formuláře, aktualizujte aplikaci: $title'
      : 'The bot asks you to fill in a form, please update the app: $title';

  @override
  String toString() => 'FormRequest($id, ${fields.length} fields)';
}

/// What became of a request for one responder.
enum BotFormState {
  submitted,
  declined,

  /// Never on the wire (decision F10): derived by the card and by the bot.
  expired;

  static BotFormState? parseWire(Object? raw) => switch (raw) {
    'submitted' => submitted,
    'declined' => declined,
    _ => null,
  };
}

/// Checks [answers] against [form]. Returns field id (or the unknown key)
/// to an error code (`required`, `type`, `length`, `range`, `option`,
/// `count`, `date`, `unknown`); empty = valid. Shared by the app (before
/// sending) and the bot (on receipt), so both judge the same way.
Map<String, String> validateFormAnswers(
  FormRequest form,
  Map<String, Object?> answers,
) {
  final errors = <String, String>{};
  for (final key in answers.keys) {
    if (form.field(key) == null) errors[key] = 'unknown';
  }
  for (final f in form.fields) {
    final present = answers.containsKey(f.id) && answers[f.id] != null;
    if (!present) {
      if (f.required) errors[f.id] = 'required';
      continue;
    }
    final error = _checkValue(f, answers[f.id]);
    if (error != null) errors[f.id] = error;
  }
  return errors;
}

String? _checkValue(BotFormField f, Object? value) {
  switch (f.type) {
    case FormFieldType.text:
    case FormFieldType.multiline:
    case FormFieldType.secret:
    case FormFieldType.otp:
      if (value is! String) return 'type';
      final n = _len(value);
      // A blank-only answer is no answer for a plain text field.
      if (n == 0 || (!f.type.isSecret && value.trim().isEmpty)) {
        return f.required ? 'required' : 'length';
      }
      if (n > f.maxLength || n < (f.min?.toInt() ?? 0)) return 'length';
      return null;
    case FormFieldType.number:
      if (value is! num || !value.isFinite) return 'type';
      if (f.min != null && value < f.min!) return 'range';
      if (f.max != null && value > f.max!) return 'range';
      return null;
    case FormFieldType.choice:
      if (value is! String) return 'type';
      return f.options.contains(value) ? null : 'option';
    case FormFieldType.multichoice:
      if (value is! List || value.any((o) => o is! String)) return 'type';
      final picked = value.cast<String>();
      if (picked.toSet().length != picked.length) return 'option';
      if (picked.any((o) => !f.options.contains(o))) return 'option';
      final lo = f.min?.toInt() ?? (f.required ? 1 : 0);
      final hi = f.max?.toInt() ?? f.options.length;
      if (picked.length < lo || picked.length > hi) return 'count';
      return null;
    case FormFieldType.yesno:
      return value is bool ? null : 'type';
    case FormFieldType.date:
      if (value is! String || !_datePattern.hasMatch(value)) return 'date';
      final parsed = DateTime.tryParse('${value}T00:00:00Z');
      // DateTime rolls 2026-02-31 over to March: compare back.
      return parsed != null && parsed.toIso8601String().startsWith(value)
          ? null
          : 'date';
  }
}

/// The answer to a form: the body of a `form_response` message.
class FormResponse {
  const FormResponse({
    required this.formId,
    required this.messageId,
    required this.state,
    this.answers = const {},
    this.groupId,
    required this.answeredAt,
    this.redacted = false,
  });

  final String formId;

  /// Id of the message that carried the request.
  final String messageId;
  final BotFormState state;
  final Map<String, Object?> answers;
  final String? groupId;

  /// Milliseconds since epoch (last writer wins).
  final int answeredAt;

  /// Value-free marker for the responder's own other devices (sensitive
  /// forms, decision F8).
  final bool redacted;

  /// Null when this is a legal wire message, else the failing key.
  String? get problem {
    if (!formIdPattern.hasMatch(formId)) return 'formId';
    if (messageId.isEmpty || messageId.length > 64) return 'messageId';
    if (state == BotFormState.expired) return 'state';
    if (state == BotFormState.declined || redacted) {
      if (answers.isNotEmpty) return 'answers';
    }
    if (redacted && state != BotFormState.submitted) return 'redacted';
    if (groupId != null && (groupId!.isEmpty || groupId!.length > 64)) {
      return 'groupId';
    }
    for (final entry in answers.entries) {
      if (!formFieldIdPattern.hasMatch(entry.key)) return 'answers';
      final v = entry.value;
      final ok =
          v is String ||
          v is bool ||
          (v is num && v.isFinite) ||
          (v is List && v.every((o) => o is String));
      if (!ok) return 'answers';
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'v': 1,
    'formId': formId,
    'messageId': messageId,
    'state': state.name,
    if (state == BotFormState.submitted && !redacted) 'answers': answers,
    'groupId': groupId,
    'answeredAt': answeredAt,
    'redacted': redacted,
  };

  /// The `body` of the wire message; throws [ArgumentError] when a receiver
  /// would drop it.
  String encode() {
    final p = problem;
    if (p != null) throw ArgumentError('Invalid form response: $p');
    final body = jsonEncode(toJson());
    if (body.length > maxFormResponseBytes) {
      throw ArgumentError('Invalid form response: size');
    }
    return body;
  }

  /// Parses a received `body`; null when invalid. Never throws.
  static FormResponse? tryDecode(String? body) {
    if (body == null || body.length > maxFormResponseBytes) return null;
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (json is! Map || json['v'] != 1) return null;
    final state = BotFormState.parseWire(json['state']);
    final formId = json['formId'];
    final messageId = json['messageId'];
    final answers = json['answers'];
    final groupId = json['groupId'];
    final at = json['answeredAt'];
    final redacted = json['redacted'] ?? false;
    if (state == null || formId is! String || messageId is! String) return null;
    if (at is! int || redacted is! bool) return null;
    if (groupId != null && groupId is! String) return null;
    if (answers != null && answers is! Map) return null;
    final response = FormResponse(
      formId: formId,
      messageId: messageId,
      state: state,
      answers: answers == null
          ? const {}
          : Map.unmodifiable({
              for (final e in (answers as Map).entries)
                if (e.key is String) e.key as String: e.value,
            }),
      groupId: groupId as String?,
      answeredAt: at,
      redacted: redacted,
    );
    if (answers is Map && answers.length != response.answers.length) {
      return null;
    }
    return response.problem == null ? response : null;
  }

  /// Never prints values: a response ends up in logs by accident.
  @override
  String toString() =>
      'FormResponse($formId, ${state.name}, fields: ${answers.keys.toList()})';
}
