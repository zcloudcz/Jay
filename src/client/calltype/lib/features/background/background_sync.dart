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
// acknowledgement) are cut at what is left of the budget: a slow connection
// must not carry the run past its deadline.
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

  /// Stopped early (budget, yield, a fetch error) or a message failed:
  /// something may still be queued. The generic notification stays.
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

  /// The run is over. [complete] = nothing can still be queued.
  Future<void> finish({required bool complete});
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
  CoalescedWakes(this._run);

  final Future<R> Function(T wake) _run;
  Future<R>? _running;
  T? _pending;
  bool _hasPending = false;

  bool get running => _running != null;

  /// Starts a run for [data], or marks the running one for a follow-up
  /// with [data] (the latest wake wins). Completes with the LAST run.
  Future<R> wake(T data) {
    final running = _running;
    if (running != null) {
      _pending = data;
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
            if (message != null) await _notify((n) => n.message(message));
          case InboxResult.handled:
            final reaction = outcome.reaction;
            if (reaction != null) await _notify((n) => n.reaction(reaction));
          case InboxResult.duplicate:
            break;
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
    if (end != BackgroundSyncEnd.unsupported) {
      await _notify(
        (n) => n.finish(complete: end == BackgroundSyncEnd.complete),
      );
    }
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

  Future<void> _notify(
    Future<void> Function(BackgroundSyncNotifications n) action,
  ) async {
    final notifications = _notifications;
    if (notifications == null) return;
    try {
      await action(notifications);
    } on Object {
      // A notification must never break message processing.
    }
  }
}
