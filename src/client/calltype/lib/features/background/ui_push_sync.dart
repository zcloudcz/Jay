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
const iosPushWakeBudget = Duration(seconds: 22);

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
  }) : _notificationsFor = notificationsFor,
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

  late final _wakes =
      CoalescedWakes<
        ({Duration budget, Map<String, String> push}),
        BackgroundSyncResult
      >(
        (wake) => BackgroundSync(
          fetch: _fetch,
          process: (delivery, ack) =>
              _inbox.process(delivery, acknowledge: ack),
          acknowledge: _acknowledge,
          notifications: _notificationsFor?.call(wake.push),
        ).run(budget: wake.budget),
      );

  /// One run at a time; a push during a run gets one more run after it
  /// (its message may have been queued after the last page was fetched).
  /// [push] is the push's data (`conversationId`). Null when there is no
  /// device.
  Future<BackgroundSyncResult?> run(
    Duration budget, {
    Map<String, String> push = const {},
  }) async {
    if (!_ready()) return null;
    return _wakes.wake((budget: budget, push: push));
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
      await _parkHub();
      // The APNs alert for these messages is on screen and made the
      // sound; iOS cannot remove it, so a local one would be a duplicate.
      _suppress(true);
      try {
        final result = await run(iosPushWakeBudget);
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
