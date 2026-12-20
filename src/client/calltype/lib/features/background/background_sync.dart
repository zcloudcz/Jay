// ---------------------------------------------------------------------------
// background_sync.dart - fetch, store and acknowledge queued messages
// ---------------------------------------------------------------------------
// Spec 2026-12-19-background-sync. One bounded run after a push woke the
// app: pages of `GET /messages/pending` go through THE inbox entry
// (`MessageInboxService.process`), stored messages are acknowledged with
// `POST /messages/ack`. Pure Dart, every collaborator injected, so the
// same class runs in the UI isolate (Android with a living app, iOS) and in
// the Android background isolate, and under test.
//
// Crash-safe ordering is the inbox's and stays the only one: decrypt, rows
// and ratchet step commit in one transaction, the acknowledgement follows.
// A kill between commit and acknowledgement means a redelivery, recognised
// by the row or the `control:` marker and acknowledged without decrypting.
// The budget is checked only BETWEEN messages; a transaction is never
// abandoned on purpose. The run's own network calls (page fetch,
// acknowledgement) and the notification of each message are cut at what is
// left of the budget: a slow connection or profile lookup must not carry
// the run past its deadline, and a run that did overrun never ends
// `complete` (nothing is withdrawn after the budget).
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';

import '../chat/message_inbox_service.dart';
import '../chat/reactions.dart';

typedef MessageAck = ({String senderId, String messageId});

enum BackgroundSyncEnd {
  /// Every pending message was fetched and none failed.
  complete,

  /// Stopped early (budget, yield, a fetch error), a message failed or
  /// the last message's notification ran past the budget: something may
  /// still be queued or unshown. The generic notification stays.
  incomplete,

  /// The server has no pull endpoint (404): leave everything as it is.
  unsupported,
}

class BackgroundSyncResult {
  const BackgroundSyncResult(this.end, {this.stored = 0, this.failed = 0});

  final BackgroundSyncEnd end;
  final int stored;
  final int failed;

  bool get complete => end == BackgroundSyncEnd.complete;
}

/// What the run tells the notification step. Null in the UI isolate, where
/// the inbox's streams already feed the app's NotificationService.
abstract class BackgroundSyncNotifications {
  Future<void> message(Message message);
  Future<void> reaction(AppliedReaction reaction);

  /// The run is over, however it ended (also on a server without the
  /// endpoints). [complete] = nothing can still be queued and the run
  /// kept its deadline. [redelivered] = the queue held a message an
  /// earlier run had already committed (its acknowledgement was lost):
  /// that run may have died before it notified, so "this run showed
  /// nothing for the chat" proves nothing about it. [limit] = how long
  /// this may wait for notification work still in hand; what is not done
  /// by then goes on by itself and nothing is withdrawn.
  Future<void> finish({
    required bool complete,
    bool redelivered = false,
    Duration? limit,
  });
}

/// The chats a wake names. One push names one (`conversationId`); wakes
/// that were merged while a run was busy name several, comma separated
/// (ids are GUIDs or hex collapse values, never with a comma). Empty when
/// the push data was unreadable.
Set<String> pushedConversations(Map<String, String> push) => {
  for (final id in (push['conversationId'] ?? '').split(','))
    if (id.trim().isNotEmpty) id.trim(),
};

/// [later] on top of [earlier], naming the chats of BOTH.
///
/// WHY (review 2 of 1.8.0): the follow-up run kept only the latest wake.
/// With pushes for chats A and B during one run, A's generic notification
/// was never settled when its message was one nobody is told about (a
/// reaction to somebody else's message, an unfollowed thread).
Map<String, String> mergePushes(
  Map<String, String> earlier,
  Map<String, String> later,
) {
  final ids = {...pushedConversations(earlier), ...pushedConversations(later)};
  return {
    ...earlier,
    ...later,
    if (ids.isNotEmpty) 'conversationId': ids.join(','),
  };
}

/// One run at a time, and no wake is lost: a wake that arrives DURING a run
/// is remembered and one more run follows it before the returned future
/// completes.
///
/// WHY (review 1 of 1.8.0): joining the running sync looked safe ("it
/// fetches everything anyway"), but a push whose message was queued after
/// the run's last page query found nothing to join: its message stayed on
/// the server until another push or the next app start.
class CoalescedWakes<T, R> {
  CoalescedWakes(this._run, {T Function(T pending, T next)? merge})
    : _merge = merge;

  final Future<R> Function(T wake) _run;

  /// Combines the wakes that arrive during ONE run into the data of the
  /// follow-up run; without it the latest wake wins.
  final T Function(T pending, T next)? _merge;
  Future<R>? _running;
  T? _pending;
  bool _hasPending = false;

  bool get running => _running != null;

  /// Starts a run for [data], or marks the running one for a follow-up
  /// with [data] (merged with what already waits). Completes with the
  /// LAST run.
  Future<R> wake(T data) {
    final running = _running;
    if (running != null) {
      final merge = _merge;
      _pending = _hasPending && merge != null
          ? merge(_pending as T, data)
          : data;
      _hasPending = true;
      return running;
    }
    late final Future<R> all;
    all = _drain(data).whenComplete(() {
      if (identical(_running, all)) _running = null;
    });
    return _running = all;
  }

  Future<R> _drain(T first) async {
    var next = first;
    while (true) {
      _hasPending = false;
      final result = await _run(next);
      if (!_hasPending) return result;
      next = _pending as T;
    }
  }
}

class BackgroundSync {
  BackgroundSync({
    required Future<PendingMessagesPage> Function(String? after) fetch,
    required Future<InboxOutcome> Function(
      Map<String, dynamic> delivery,
      Future<void> Function(String senderId, String messageId) acknowledge,
    )
    process,
    required Future<void> Function(List<MessageAck> items) acknowledge,
    BackgroundSyncNotifications? notifications,
    bool Function()? yieldRequested,
    DateTime Function()? clock,
  }) : _fetch = fetch,
       _process = process,
       _acknowledge = acknowledge,
       _notifications = notifications,
       _yieldRequested = yieldRequested ?? (() => false),
       _clock = clock ?? DateTime.now;

  final Future<PendingMessagesPage> Function(String? after) _fetch;
  final Future<InboxOutcome> Function(
    Map<String, dynamic>,
    Future<void> Function(String, String),
  )
  _process;
  final Future<void> Function(List<MessageAck>) _acknowledge;
  final BackgroundSyncNotifications? _notifications;
  final bool Function() _yieldRequested;
  final DateTime Function() _clock;

  /// The server's limit of one `POST /messages/ack`.
  static const maxAckItems = 100;

  /// Fetches and stores until the queue is empty or [budget] minus
  /// [reserve] (kept for the notification step) is used up. Never throws.
  Future<BackgroundSyncResult> run({
    required Duration budget,
    Duration reserve = Duration.zero,
  }) async {
    final started = _clock();
    final deadline = started.add(budget - reserve);
    // The acknowledgement may use the reserve too, never more.
    final hardDeadline = started.add(budget);
    final acks = <MessageAck>[];
    var stored = 0;
    var failed = 0;
    var redelivered = false;
    // A notification that did not finish within the budget.
    var overran = false;
    var end = BackgroundSyncEnd.complete;
    String? cursor;

    Future<void> flush() async {
      while (acks.isNotEmpty) {
        final batch = acks.take(maxAckItems).toList();
        acks.removeRange(0, batch.length);
        try {
          await _acknowledge(batch).timeout(_left(hardDeadline));
        } on Object {
          // A lost acknowledgement is only a redelivery; the inbox knows
          // the message and acknowledges it again next time.
          acks.clear();
        }
      }
    }

    pages:
    while (true) {
      if (_stop(deadline)) {
        end = BackgroundSyncEnd.incomplete;
        break;
      }
      final PendingMessagesPage page;
      try {
        // Cut at the deadline: the request's own timeout knows nothing of
        // the time already spent.
        page = await _fetch(cursor).timeout(_left(deadline));
      } on DioException catch (e) {
        end = e.response?.statusCode == 404
            ? BackgroundSyncEnd.unsupported
            : BackgroundSyncEnd.incomplete;
        break;
      } on Object {
        end = BackgroundSyncEnd.incomplete;
        break;
      }
      for (final delivery in page.messages) {
        if (_stop(deadline)) {
          end = BackgroundSyncEnd.incomplete;
          await flush();
          break pages;
        }
        // Past this message whatever happens to it: one that keeps
        // failing must not make the next page return itself for ever.
        final next = delivery['cursor'];
        if (next is String) cursor = next;
        final outcome = await _process(
          delivery,
          // Collected, sent per page: called by the inbox only AFTER its
          // transaction committed.
          (senderId, messageId) async =>
              acks.add((senderId: senderId, messageId: messageId)),
        );
        switch (outcome.result) {
          case InboxResult.stored:
            stored++;
            final message = outcome.message;
            if (message != null &&
                !await _notify((n) => n.message(message), hardDeadline)) {
              overran = true;
            }
          case InboxResult.handled:
            final reaction = outcome.reaction;
            if (reaction != null &&
                !await _notify((n) => n.reaction(reaction), hardDeadline)) {
              overran = true;
            }
          case InboxResult.duplicate:
            redelivered = true;
          case InboxResult.failed:
            failed++;
        }
      }
      await flush();
      // A page without a cursor cannot be continued (and must not loop).
      if (!page.more || page.messages.isEmpty || cursor == null) break;
    }
    if (failed > 0 && end == BackgroundSyncEnd.complete) {
      end = BackgroundSyncEnd.incomplete;
    }
    // WHY (review 3 of 1.8.0): the budget was checked only BEFORE each
    // message, so the last one's notification and acknowledgement could
    // use it up and the run still ended `complete`, withdrawing the
    // generic notification after its time.
    if (end == BackgroundSyncEnd.complete &&
        (overran || !_clock().isBefore(hardDeadline))) {
      end = BackgroundSyncEnd.incomplete;
    }
    // Always: the notification step may hold state of this run (a mode
    // of the app's service, a listener) that must end with it. On an old
    // server `complete` is false, so nothing is withdrawn.
    // WHY a limit (review 4 of 1.8.0): `finish` waits for the service's
    // work in hand, which is the very lookup or platform call the
    // per-message wait above gave up on. Unbounded, a stalled one kept
    // the database open and the next push (a call) waiting.
    await _notify(
      (n) => n.finish(
        complete: end == BackgroundSyncEnd.complete,
        redelivered: redelivered,
        limit: _left(hardDeadline),
      ),
    );
    return BackgroundSyncResult(end, stored: stored, failed: failed);
  }

  /// Time until [deadline], at least a moment so `timeout` stays valid.
  Duration _left(DateTime deadline) {
    final left = deadline.difference(_clock());
    return left > _minimumWait ? left : _minimumWait;
  }

  static const _minimumWait = Duration(milliseconds: 500);

  bool _stop(DateTime deadline) =>
      _yieldRequested() || !_clock().isBefore(deadline);

  /// False when [action] did not finish by [until] (it goes on by itself;
  /// its outcome is no longer waited for). Without [until] it is awaited
  /// to the end: `finish` holds state that must end with the run, and
  /// bounds its own waits by the limit it is given.
  Future<bool> _notify(
    Future<void> Function(BackgroundSyncNotifications n) action, [
    DateTime? until,
  ]) async {
    final notifications = _notifications;
    if (notifications == null) return true;
    try {
      final running = action(notifications);
      await (until == null ? running : running.timeout(_left(until)));
    } on TimeoutException {
      return false;
    } on Object {
      // A notification must never break message processing.
    }
    return true;
  }
}
