// ---------------------------------------------------------------------------
// ui_push_sync.dart - a push sync run by the app's own (UI) isolate
// ---------------------------------------------------------------------------
// Spec 2026-12-19-background-sync. The UI isolate owns the inbox whenever
// it lives, so a message push is synced HERE in two cases:
//  - Android: the push arrived in the background isolate while the app's
//    process (and this isolate) was still alive; it was handed over.
//  - iOS: a `content-available` alert woke the app for a short fetch
//    (AppDelegate `didReceiveRemoteNotification` -> channel `backgroundPush`).
// Both use the app's ordinary inbox instance and its processing queue. The
// notifications come from the inbox's streams as for any other message.
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_core/network/api_client.dart';

import '../chat/message_inbox_service.dart';
import 'background_sync.dart';

/// iOS gives a woken app about 30 s; the native side completes at 25 s.
/// Counted from the moment the callback enters Dart: parking the hub and
/// the sync share it.
const iosPushWakeBudget = Duration(seconds: 22);

/// How long a push wake waits for the hub to stop. A transport that does
/// not answer its close took the whole native window before the first
/// fetch (review 2 of 1.8.0); after this the sync goes on without it.
const iosHubParkLimit = Duration(seconds: 3);

/// The Android hand-over shares the background handler's budget.
const uiPushSyncBudget = Duration(seconds: 10);

class UiPushSync {
  UiPushSync({
    required Future<PendingMessagesPage> Function(String? after) fetch,
    required Future<void> Function(List<MessageAck> items) acknowledge,
    required MessageInboxService inbox,
    required bool Function() ready,
    required bool Function() resumed,
    required Future<void> Function() parkHub,
    required void Function(bool suppressed) suppressNotifications,
    required void Function() reconnect,
    BackgroundSyncNotifications? Function(Map<String, String> push)?
    notificationsFor,
    Future<void> Function()? prepare,
    Duration hubParkLimit = iosHubParkLimit,
    DateTime Function()? clock,
  }) : _notificationsFor = notificationsFor,
       _prepare = prepare,
       _hubParkLimit = hubParkLimit,
       _clock = clock ?? DateTime.now,
       _fetch = fetch,
       _acknowledge = acknowledge,
       _inbox = inbox,
       _ready = ready,
       _resumed = resumed,
       _parkHub = parkHub,
       _suppress = suppressNotifications,
       _reconnect = reconnect;

  final Future<PendingMessagesPage> Function(String? after) _fetch;
  final Future<void> Function(List<MessageAck>) _acknowledge;
  final MessageInboxService _inbox;

  /// The device is open (onboarding done): there is an inbox to fill.
  final bool Function() _ready;

  /// The app is in the foreground (lifecycle `resumed`).
  final bool Function() _resumed;

  /// Stops the hub and its reconnect loop until the app is resumed.
  final Future<void> Function() _parkHub;
  final void Function(bool) _suppress;
  final void Function() _reconnect;

  /// Settles the generic notification of a handed-over push (Android);
  /// null where the platform cannot remove it (iOS).
  final BackgroundSyncNotifications? Function(Map<String, String> push)?
  _notificationsFor;

  /// Runs before each sync and draws on its deadline (Android: makes the
  /// mute cache known, see MuteController.ensureKnown). Never fatal.
  final Future<void> Function()? _prepare;
  final Duration _hubParkLimit;
  final DateTime Function() _clock;

  // A wake carries a DEADLINE, not a budget: what runs before the sync
  // (parking the hub, [_prepare], a run that is still busy) uses up the
  // same window the platform gave for this push.
  late final _wakes =
      CoalescedWakes<
        ({DateTime deadline, Map<String, String> push}),
        BackgroundSyncResult
      >(
        _runOnce,
        // Every chat named while a run was busy is settled by the
        // follow-up run; the later push has the later deadline.
        merge: (pending, next) => (
          deadline: next.deadline,
          push: mergePushes(pending.push, next.push),
        ),
      );

  Future<BackgroundSyncResult> _runOnce(
    ({DateTime deadline, Map<String, String> push}) wake,
  ) async {
    try {
      await _prepare?.call();
    } on Object {
      // The notification rules fail closed on what is still unknown.
    }
    final left = wake.deadline.difference(_clock());
    return BackgroundSync(
      fetch: _fetch,
      process: (delivery, ack) => _inbox.process(delivery, acknowledge: ack),
      acknowledge: _acknowledge,
      notifications: _notificationsFor?.call(wake.push),
      clock: _clock,
      // Nothing left: the run ends `incomplete` before its first fetch.
    ).run(budget: left.isNegative ? Duration.zero : left);
  }

  /// One run at a time; a push during a run gets one more run after it
  /// (its message may have been queued after the last page was fetched).
  /// [push] is the push's data (`conversationId`). Null when there is no
  /// device.
  Future<BackgroundSyncResult?> run(
    Duration budget, {
    Map<String, String> push = const {},
  }) async {
    if (!_ready()) return null;
    return _wakes.wake((deadline: _clock().add(budget), push: push));
  }

  /// The iOS wake: answers what the native completion handler reports
  /// (`newData`, `noData`, `failed`). Never throws.
  Future<String> onIosBackgroundPush() async {
    try {
      if (_resumed()) {
        // In the foreground the hub delivers; a push only means it was
        // down a moment ago. Look at the connection now.
        _reconnect();
        return 'noData';
      }
      // WHY the hub is parked: a woken app reconnects by its retry timer,
      // iOS suspends it seconds later, and the server keeps the dead
      // socket "online" until its timeout. Every message in that window
      // would be sent into the socket and get NO push. Resume reconnects.
      final entered = _clock();
      try {
        await _parkHub().timeout(_hubParkLimit);
      } on TimeoutException {
        // The stop goes on by itself. The fetch does not need it: a
        // message that also comes over the half-closed hub is a duplicate
        // the inbox knows.
      }
      // The APNs alert for these messages is on screen and made the
      // sound; iOS cannot remove it, so a local one would be a duplicate.
      _suppress(true);
      try {
        final result = await run(
          iosPushWakeBudget - _clock().difference(entered),
        );
        if (result == null) return 'noData';
        if (result.stored > 0) return 'newData';
        return result.complete ? 'noData' : 'failed';
      } finally {
        // After the stream listeners of the last stored message ran.
        await Future<void>.delayed(Duration.zero);
        _suppress(false);
      }
    } on Object {
      return 'failed';
    }
  }
}
