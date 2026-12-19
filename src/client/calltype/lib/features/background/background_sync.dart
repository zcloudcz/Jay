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
// abandoned on purpose.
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
    final deadline = _clock().add(budget - reserve);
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
          await _acknowledge(batch);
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
        page = await _fetch(cursor);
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
