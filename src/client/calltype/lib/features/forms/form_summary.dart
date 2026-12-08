import 'dart:convert';

import 'package:calltype_core/messaging/form.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

export 'package:calltype_core/messaging/form.dart';

/// Body of the own `form-summary` row (spec 2026-12-08-bot-forms F9): what
/// became of one form request for THIS person.
///
/// WHY [answers] is empty for a sensitive form: the row is chat history, so
/// it is backed up, transferred to a new device and shown on screen. A
/// secret must never get that far; only "sent" is recorded.
class FormSummary {
  const FormSummary({
    required this.formId,
    required this.requestId,
    required this.title,
    required this.state,
    required this.sensitive,
    required this.answeredAt,
    this.answers = const {},
  });

  final String formId;

  /// Id of the message that carried the request.
  final String requestId;
  final String title;
  final BotFormState state;
  final bool sensitive;

  /// Milliseconds since epoch, the last-writer-wins clock.
  final int answeredAt;
  final Map<String, Object?> answers;

  Map<String, Object?> toJson() => {
    'v': 1,
    'formId': formId,
    'requestId': requestId,
    'title': title,
    'state': state.name,
    'sensitive': sensitive,
    'answeredAt': answeredAt,
    if (!sensitive && state == BotFormState.submitted) 'answers': answers,
  };

  String encode() => jsonEncode(toJson());

  static FormSummary? tryParse(Object? json) {
    if (json is! Map || json['v'] != 1) return null;
    final state = BotFormState.parseWire(json['state']);
    final formId = json['formId'];
    final requestId = json['requestId'];
    final title = json['title'];
    final sensitive = json['sensitive'];
    final at = json['answeredAt'];
    final answers = json['answers'];
    if (state == null ||
        formId is! String ||
        requestId is! String ||
        title is! String ||
        sensitive is! bool ||
        at is! int) {
      return null;
    }
    if (answers != null && answers is! Map) return null;
    return FormSummary(
      formId: formId,
      requestId: requestId,
      title: title,
      state: state,
      sensitive: sensitive,
      answeredAt: at,
      // A sensitive row never holds values, whatever the body says.
      answers: sensitive || answers == null
          ? const {}
          : {
              for (final e in (answers as Map).entries)
                if (e.key is String) e.key as String: e.value,
            },
    );
  }

  static FormSummary? tryDecode(String? body) {
    if (body == null || body.length > maxFormResponseBytes) return null;
    try {
      return tryParse(jsonDecode(body));
    } on FormatException {
      return null;
    }
  }

  /// English line for the backup `body` of the row (an older app shows it
  /// as text); never contains a value.
  String get backupFallback => switch (state) {
    BotFormState.declined => 'Declined: $title',
    _ => sensitive ? '🔒 Sent: $title' : 'Sent: $title',
  };
}

/// Writes (or replaces) the own summary row of the request row [request].
/// Returns whether anything was written.
///
/// Sensitive forms are one-shot (decision F11): an existing row of one is
/// never touched. A questionnaire answer replaces an older one; a tie keeps
/// the stored one. [answers] of a sensitive form are DROPPED here, so no
/// caller can persist a value by mistake.
Future<bool> writeFormSummary(
  AppDatabase db, {
  required Message request,
  required FormRequest form,
  required String selfIdentityId,
  required BotFormState state,
  required Map<String, Object?> answers,
  required int answeredAt,
}) async {
  final id = formSummaryId(request.id);
  final existing = await (db.select(
    db.messages,
  )..where((m) => m.id.equals(id))).getSingleOrNull();
  final old = existing == null ? null : FormSummary.tryDecode(existing.body);
  if (old != null && (old.sensitive || answeredAt <= old.answeredAt)) {
    return false;
  }
  final body = FormSummary(
    formId: form.id,
    requestId: request.id,
    title: form.title,
    state: state,
    sensitive: form.sensitive,
    answeredAt: answeredAt,
    answers: form.sensitive ? const {} : answers,
  ).encode();
  if (existing == null) {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: id,
            conversationId: request.conversationId,
            senderId: selfIdentityId,
            body: Value(body),
            type: const Value(formSummaryMessageType),
            status: const Value('sent'),
            createdAt: DateTime.fromMillisecondsSinceEpoch(
              answeredAt,
              isUtc: true,
            ),
          ),
        );
  } else {
    await (db.update(db.messages)..where((m) => m.id.equals(id))).write(
      MessagesCompanion(body: Value(body)),
    );
  }
  return true;
}

/// Applies a `form_response` that came from one of OUR other devices
/// (spec F8): the summary row appears here too, so the card is settled on
/// every device. Returns whether it changed anything; a response that does
/// not fit its request is ignored (the caller still acks it).
Future<bool> applyFormResponse(
  AppDatabase db,
  FormResponse response, {
  required String selfIdentityId,
}) async {
  final request = await (db.select(
    db.messages,
  )..where((m) => m.id.equals(response.messageId))).getSingleOrNull();
  if (request == null ||
      request.type != formMessageType ||
      request.deleted ||
      request.senderId == selfIdentityId) {
    return false;
  }
  final form = FormRequest.tryDecode(request.body);
  if (form == null || form.id != response.formId) return false;
  final conversation = await (db.select(
    db.conversations,
  )..where((c) => c.id.equals(request.conversationId))).getSingleOrNull();
  if (conversation == null || conversation.organizationId != null) {
    return false;
  }
  final group = conversation.type == 'group';
  if (group != (response.groupId != null)) return false;
  if (group && response.groupId != conversation.id) return false;
  if (form.sensitive && group) return false;
  if (response.state == BotFormState.submitted) {
    if (form.sensitive) {
      // Only the value-free marker may arrive for a secret form; a copy
      // that carries values is a bug or an attack and is not stored.
      if (!response.redacted) return false;
    } else {
      if (response.redacted ||
          validateFormAnswers(form, response.answers).isNotEmpty) {
        return false;
      }
    }
  }
  return writeFormSummary(
    db,
    request: request,
    form: form,
    selfIdentityId: selfIdentityId,
    state: response.state,
    answers: response.answers,
    answeredAt: response.answeredAt,
  );
}

/// Removes the summary row of [requestId] (the request was deleted).
Future<void> deleteFormSummaryOf(AppDatabase db, String requestId) =>
    (db.delete(
      db.messages,
    )..where((m) => m.id.equals(formSummaryId(requestId)))).go();
