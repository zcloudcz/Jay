import 'dart:convert';

import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:uuid/uuid.dart';

import '../../core/network/signalr_client.dart';
import '../chat/message_inbox_service.dart' show MessageProcessingQueue;
import '../devices/own_device_sender.dart';
import 'form_summary.dart';

/// Why an answer was not sent.
enum FormSendProblem {
  /// Not a form row of a bot, or already settled.
  notAvailable,
  expired,

  /// A sensitive form outside a 1:1 chat, or a business conversation.
  notAllowed,
  invalidAnswers,

  /// The bot could not be reached (offline, no key bundle). The form stays
  /// open and the user may press send again.
  network,
}

class FormSendResult {
  const FormSendResult.ok() : problem = null, errors = const <String, String>{};
  const FormSendResult.failed(this.problem, [this.errors = const <String, String>{}]);

  final FormSendProblem? problem;

  /// Field id -> error code for [FormSendProblem.invalidAnswers].
  final Map<String, String> errors;

  bool get ok => problem == null;
}

/// Sends the answer to a bot form (spec 2026-12-08-bot-forms section 4).
///
/// WHY not [MessageSender]: its outbox keeps the exact plaintext payload in
/// `backup_state` for byte-for-byte resend, and a secret must never be
/// stored. Here nothing is persisted before the send; a failed send leaves
/// the values in the form screen's memory only (decision F12), and the
/// retry encrypts again (the first envelope never reached the server).
///
/// The envelope goes to the devices of the BOT identity with the
/// single-device hub call, never to a fan-out: the fan-out would add the
/// user's own other devices (decision F7).
class FormResponseService {
  FormResponseService({
    required AppDatabase database,
    required SignalRClient signalRClient,
    required SessionManager sessionManager,
    required ApiClient apiClient,
    required DeviceDirectory directory,
    DateTime Function()? now,
  }) : _db = database,
       _signalR = signalRClient,
       _directory = directory,
       _now = now ?? DateTime.now,
       _fanout = FanoutSender(
         directory: directory,
         sessions: sessionManager,
         apiClient: apiClient,
       ),
       _own = OwnDeviceSender(
         database: database,
         signalRClient: signalRClient,
         sessionManager: sessionManager,
         apiClient: apiClient,
         directory: () => directory,
       );

  final AppDatabase _db;
  final SignalRClient _signalR;
  final DeviceDirectory _directory;
  final DateTime Function() _now;
  final FanoutSender _fanout;
  final OwnDeviceSender _own;
  static const _uuid = Uuid();

  /// Answers [requestMessageId] with [state] and [answers]. [botIsSender]
  /// is the caller's verdict that the request's sender is a bot (profile),
  /// because this layer has no profile lookup. Never throws.
  Future<FormSendResult> send({
    required String requestMessageId,
    required BotFormState state,
    Map<String, Object?> answers = const {},
    required bool botIsSender,
  }) async {
    final request = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(requestMessageId))).getSingleOrNull();
    if (request == null ||
        request.type != formMessageType ||
        request.deleted ||
        !botIsSender ||
        request.senderId == _directory.selfIdentityId) {
      return const FormSendResult.failed(FormSendProblem.notAvailable);
    }
    final form = FormRequest.tryDecode(request.body);
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(request.conversationId))).getSingleOrNull();
    if (form == null || conversation == null) {
      return const FormSendResult.failed(FormSendProblem.notAvailable);
    }
    final summary = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(formSummaryId(request.id)))).getSingleOrNull();
    final settled = summary == null
        ? null
        : FormSummary.tryDecode(summary.body);
    if (settled != null && settled.sensitive) {
      return const FormSendResult.failed(FormSendProblem.notAvailable);
    }
    final group = conversation.type == 'group';
    if (conversation.organizationId != null || (form.sensitive && group)) {
      return const FormSendResult.failed(FormSendProblem.notAllowed);
    }
    if (state == BotFormState.expired) {
      return const FormSendResult.failed(FormSendProblem.notAvailable);
    }
    if (form.isExpired(_now())) {
      return const FormSendResult.failed(FormSendProblem.expired);
    }
    final given = state == BotFormState.submitted ? answers : const <String, Object?>{};
    if (state == BotFormState.submitted) {
      final errors = validateFormAnswers(form, given);
      if (errors.isNotEmpty) {
        return FormSendResult.failed(FormSendProblem.invalidAnswers, errors);
      }
    }
    final answeredAt = _now().toUtc().millisecondsSinceEpoch;
    final wire = FormResponse(
      formId: form.id,
      messageId: request.id,
      state: state,
      answers: given,
      groupId: group ? conversation.id : null,
      answeredAt: answeredAt,
    );
    final bot = request.senderId;
    try {
      await _sendToBot(bot, wire);
    } catch (_) {
      return const FormSendResult.failed(FormSendProblem.network);
    }
    // After the bot has it. A failure below must not turn into "not sent":
    // the answer is out, and the local row only settles the card.
    try {
      await writeFormSummary(
        _db,
        request: request,
        form: form,
        selfIdentityId: _directory.selfIdentityId,
        state: state,
        answers: given,
        answeredAt: answeredAt,
      );
      // Own devices: the answers of a questionnaire, only a marker for a
      // secret form (decision F8). Best effort, queued by OwnDeviceSender.
      final copy = FormResponse(
        formId: wire.formId,
        messageId: wire.messageId,
        state: state,
        answers: form.sensitive ? const <String, Object?>{} : given,
        groupId: wire.groupId,
        answeredAt: answeredAt,
        redacted: form.sensitive && state == BotFormState.submitted,
      );
      await _own.send(formResponseType, copy.encode());
    } catch (_) {}
    return const FormSendResult.ok();
  }

  Future<void> _sendToBot(String botIdentity, FormResponse wire) =>
      MessageProcessingQueue.forDatabase(_db).run(() async {
        final messageId = _uuid.v4();
        final payload = jsonEncode({
          'v': 1,
          'id': messageId,
          'type': formResponseType,
          'body': wire.encode(),
          // The group (if any) is INSIDE the body: a direct delivery must
          // carry groupId null, and no other member receives this.
          'groupId': null,
          'to': botIdentity,
          'createdAt': _now().toUtc().toIso8601String(),
        });
        final devices = await _directory.devicesOf(botIdentity);
        final envelopes = await _fanout.encryptTo(devices, payload);
        // The primary must be reachable: a send that skipped it would
        // report success to nobody.
        if (!envelopes.containsKey(botIdentity.toLowerCase())) {
          throw StateError('bot_unreachable');
        }
        for (final entry in envelopes.entries) {
          await _signalR.sendMessage(
            entry.key,
            entry.value,
            messageId: messageId,
          );
        }
      });
}
