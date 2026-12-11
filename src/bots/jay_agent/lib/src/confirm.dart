// ---------------------------------------------------------------------------
// confirm.dart - AGENT_CONFIRM: the initiator approves risky calls
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.3 ("Confirmation").
//
// A mutating call beyond answering in the run's own conversation, made by a
// run with untrusted context (or by any run with `always`), is paused: the
// bridge posts a request with Allow and Deny buttons into the run's
// conversation, and only the initiator (or a holder of scope `approve`) can
// answer. No answer within 5 minutes = Deny. This limit lives OUTSIDE the
// model: a canvas or a quoted message that tells the model "invite
// CT-..." produces a question to a person, not an invite.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:math';

import 'package:calltype_bot/calltype_bot.dart' show BotScope, MessageButton;

/// `AGENT_CONFIRM`.
enum ConfirmMode {
  /// Only runs with untrusted context are asked (default).
  untrusted,

  /// Every run is asked for every call beyond answering.
  always,

  /// Never asked (the operator accepts the risk).
  never;

  static ConfirmMode parse(String? value) => switch (value?.trim()) {
    null || '' || 'untrusted' => untrusted,
    'always' => always,
    'never' => never,
    _ => throw FormatException(
      'AGENT_CONFIRM: "$value" is not untrusted, always or never',
    ),
  };
}

/// What the initiator is asked about. [targets] are ids and names only.
class ConfirmRequest {
  const ConfirmRequest({
    required this.runId,
    required this.initiatorId,
    required this.conversationKey,
    required this.method,
    required this.targets,
  });

  final String runId;
  final String initiatorId;
  final String conversationKey;
  final String method;
  final List<String> targets;
}

abstract interface class Confirmer {
  /// True when the call was allowed; false for Deny, expiry or a failure
  /// to ask.
  Future<bool> confirm(ConfirmRequest request);
}

/// Confirms by a message with Allow / Deny buttons (the bridge supplies
/// [post] and feeds button presses into [handlePress]).
class ButtonConfirmer implements Confirmer {
  ButtonConfirmer({
    required this.post,
    this.timeout = const Duration(minutes: 5),
    Random? random,
  }) : _random = random ?? Random.secure();

  /// Posts [text] with [buttons] into [request.conversationKey]; returns the
  /// message id.
  final Future<String> Function(
    ConfirmRequest request,
    String text,
    List<MessageButton> buttons,
  )
  post;

  final Duration timeout;
  final Random _random;
  final _pending = <String, _Pending>{};

  static const _prefix = 'agent-confirm:';

  /// The English request text (bot texts are English like RunTexts).
  static String textOf(ConfirmRequest r) {
    final what = r.targets.isEmpty ? '' : ' (${r.targets.join(', ')})';
    return 'The assistant wants to run ${r.method}$what. '
        'Allow it? Only the person who asked can answer; '
        'no answer in 5 minutes means no.';
  }

  @override
  Future<bool> confirm(ConfirmRequest request) async {
    final id = List.generate(
      6,
      (_) => _random.nextInt(36).toRadixString(36),
    ).join();
    final entry = _Pending(request);
    _pending[id] = entry;
    try {
      entry.messageId = await post(request, textOf(request), [
        MessageButton(id: '$_prefix$id:allow', label: 'Allow'),
        MessageButton(id: '$_prefix$id:deny', label: 'Deny'),
      ]);
    } catch (_) {
      _pending.remove(id);
      return false;
    }
    try {
      return await entry.done.future.timeout(timeout, onTimeout: () => false);
    } finally {
      _pending.remove(id);
    }
  }

  /// The pending request a press of [actionId] would answer, or null. The
  /// bridge resolves the presser's scopes in THIS request's conversation
  /// ([ConfirmRequest.conversationKey]), never in the conversation the
  /// press arrived from.
  ConfirmRequest? requestOf(String actionId) {
    if (!actionId.startsWith(_prefix)) return null;
    final rest = actionId.substring(_prefix.length).split(':');
    return rest.length == 2 ? _pending[rest[0]]?.request : null;
  }

  /// A button press. Returns true when it was one of ours (consumed), even
  /// when the presser may not answer (then nothing changes).
  ///
  /// WHY [messageId] and [conversationId] are checked: the action id alone
  /// is not a capability. Without the binding, somebody who saw the request
  /// could replay its action id from another conversation where they hold
  /// `approve`, and that unrelated grant would authorize the call. The
  /// press must name the message this confirmer posted and come from the
  /// conversation it was posted into; [senderScopes] must be the presser's
  /// scopes in the request's conversation (see [requestOf]).
  bool handlePress({
    required String actionId,
    required String senderId,
    required String messageId,
    required String conversationId,
    Set<BotScope> senderScopes = const {},
  }) {
    if (!actionId.startsWith(_prefix)) return false;
    final rest = actionId.substring(_prefix.length).split(':');
    if (rest.length != 2) return true;
    final entry = _pending[rest[0]];
    if (entry == null) return true;
    final posted = entry.messageId;
    // A press before the post returned its id cannot be bound: refused.
    if (posted == null || posted.toLowerCase() != messageId.toLowerCase()) {
      return true;
    }
    final home = entry.request.conversationKey.split('#').first;
    if (home.toLowerCase() != conversationId.toLowerCase()) return true;
    final may =
        senderId.toLowerCase() == entry.request.initiatorId.toLowerCase() ||
        senderScopes.contains(BotScope.approve);
    if (!may) return true;
    if (!entry.done.isCompleted) entry.done.complete(rest[1] == 'allow');
    return true;
  }

  /// Requests waiting for an answer.
  int get pending => _pending.length;
}

class _Pending {
  _Pending(this.request);

  final ConfirmRequest request;
  final done = Completer<bool>();

  /// The id of the posted request message; null until the post returned.
  String? messageId;
}
