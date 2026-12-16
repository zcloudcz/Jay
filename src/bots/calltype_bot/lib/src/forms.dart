import 'dart:async';

import 'package:calltype_core/messaging/form.dart';

// A cycle with the runtime library is fine in Dart; BotSentMessage lives there.
import '../calltype_bot.dart' show BotSentMessage;

/// A form this bot sent (spec 2026-12-08-bot-forms section 5).
class BotSentForm {
  BotSentForm.internal({
    required this.messageId,
    required this.form,
    required this.conversationId,
    required this.groupId,
    required this.response,
  });

  /// Id of the message that carries the request.
  final String messageId;
  final FormRequest form;

  /// Peer identity id (1:1) or group id, like `BotMessage.conversationId`.
  final String conversationId;
  final String? groupId;

  /// Completes with the FIRST accepted answer, or with state `expired` at
  /// `expiresAt`. Later answers of a questionnaire (a change of mind) and
  /// answers after a restart only reach `CallTypeBot.onFormResponse`.
  final Future<BotFormResponse> response;
}

/// An accepted answer to a form this bot sent. The answers are typed and
/// validated against the request ([validateFormAnswers]); [senderId] is the
/// authenticated identity of the responder, never a field of the body.
class BotFormResponse {
  BotFormResponse.internal({
    required this.formId,
    required this.messageId,
    required this.state,
    required this.answers,
    required this.senderId,
    required this.conversationId,
    required this.groupId,
    required this.sensitive,
    required this.form,
    this.answeredAt,
    this.isUpdate = false,
    Future<BotSentMessage> Function(String text, {bool progress})? reply,
    Future<BotSentForm> Function(FormRequest form, String language)? sendForm,
  }) : _reply = reply,
       _sendForm = sendForm;

  final String formId;
  final String messageId;
  final BotFormState state;

  /// Field id -> typed value (String, num, bool, List of String). Empty for
  /// `declined` and `expired`. Secret and one-time-code values are in here
  /// too: handing them to a model is the caller's decision (it must not).
  final Map<String, Object?> answers;
  final String senderId;
  final String conversationId;
  final String? groupId;

  /// The request had a `secret` or `otp` field.
  final bool sensitive;
  final FormRequest form;

  /// Milliseconds since epoch the responder gave; null for `expired`.
  final int? answeredAt;

  /// A questionnaire answer that replaces an earlier one of this responder.
  final bool isUpdate;
  final Future<BotSentMessage> Function(String text, {bool progress})? _reply;
  final Future<BotSentForm> Function(FormRequest form, String language)?
  _sendForm;

  /// Asks the same conversation for another form (see
  /// `CallTypeBot.sendForm`). Throws [StateError] on a local `expired`
  /// object.
  Future<BotSentForm> sendForm(FormRequest form, {String language = 'en'}) {
    final send = _sendForm;
    if (send == null) throw StateError('No conversation to send a form to.');
    return send(form, language);
  }

  /// The label of field [id] as the person saw it.
  String labelOf(String id) => form.field(id)?.label ?? id;

  /// Replies in the conversation the form was posted in (1:1 with the
  /// responder, or the group); the sent message can be edited like any
  /// other. Throws [StateError] on a local `expired` object.
  ///
  /// [progress]: the text is a status or a partly streamed answer that
  /// later edits replace, like `BotMessage.reply(progress: true)`. WHY the
  /// flag exists here too: without it the first partial text is a final
  /// message, and another bot it mentions starts its turn on half an
  /// answer and then ignores the edit that completes it.
  Future<BotSentMessage> reply(String text, {bool progress = false}) {
    final send = _reply;
    if (send == null) throw StateError('No conversation to reply in.');
    return send(text, progress: progress);
  }

  /// Never prints values: a response ends up in logs by accident.
  @override
  String toString() =>
      'BotFormResponse($formId, ${state.name}, from $senderId, '
      'fields: ${answers.keys.toList()})';
}

/// Handler of accepted form answers, see `CallTypeBot.onFormResponse`.
typedef BotFormResponseHandler =
    Future<void> Function(BotFormResponse response);
