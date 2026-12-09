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
  final _pending = <String, ({ConfirmRequest request, Completer<bool> done})>{};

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
    final done = Completer<bool>();
    _pending[id] = (request: request, done: done);
    try {
      await post(request, textOf(request), [
        MessageButton(id: '$_prefix$id:allow', label: 'Allow'),
        MessageButton(id: '$_prefix$id:deny', label: 'Deny'),
      ]);
    } catch (_) {
      _pending.remove(id);
      return false;
    }
    try {
      return await done.future.timeout(timeout, onTimeout: () => false);
    } finally {
      _pending.remove(id);
    }
  }

  /// A button press. Returns true when it was one of ours (consumed), even
  /// when the presser may not answer (then nothing changes).
  bool handlePress({
    required String actionId,
    required String senderId,
    Set<BotScope> senderScopes = const {},
  }) {
    if (!actionId.startsWith(_prefix)) return false;
    final rest = actionId.substring(_prefix.length).split(':');
    if (rest.length != 2) return true;
    final entry = _pending[rest[0]];
    if (entry == null) return true;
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
