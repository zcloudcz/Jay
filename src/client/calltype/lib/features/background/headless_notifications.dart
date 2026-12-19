// ---------------------------------------------------------------------------
// headless_notifications.dart - notifications of a sync without the app
// ---------------------------------------------------------------------------
// Spec 2026-12-19-background-sync, notification rules. In the Android
// background isolate nobody listens to the inbox's streams, so the run
// feeds the SAME NotificationService (mute, own device, bot rules,
// previews, app lock, thread decision) directly, one message at a time.
//
// Two rules live here and nowhere else:
//  - Mutes unknown (no fresh GET /mutes, no snapshot): no notification with
//    sender and text at all. "Unknown" must never read as "not muted". The
//    generic notification the OS showed stays.
//  - Withdraw only on proof: the generic notification of the pushed chat is
//    removed when the run ended complete and showed nothing for that chat
//    (a reaction to somebody else's message, an edit, a thread the user
//    does not follow). Any doubt and it stays.
// ---------------------------------------------------------------------------

import 'package:calltype_core/storage/database.dart';

import '../chat/reactions.dart';
import '../notifications/local_notifier.dart';
import '../notifications/notification_content.dart';
import '../notifications/notification_service.dart';
import '../threads/thread_notifications.dart';
import 'background_sync.dart';

/// Remembers what happened to the notifications of one run, and shows them
/// without sound: the generic notification of the push already alerted.
class RecordingNotifier implements LocalNotifier {
  RecordingNotifier(this._inner);

  final LocalNotifier _inner;

  /// Lower-cased conversation ids with a notification shown in this run.
  final shownFor = <String>{};

  /// The platform refused to show one: then nothing may be withdrawn, or
  /// the user would be left with no notification at all.
  bool showFailed = false;

  @override
  Future<void> initialize(NotificationChannelNames names) =>
      _inner.initialize(names);

  @override
  Future<NotifierPermission> permission() => _inner.permission();

  @override
  Future<NotifierPermission> requestPermission() => _inner.requestPermission();

  @override
  bool get permissionNeedsUserGesture => _inner.permissionNeedsUserGesture;

  @override
  Future<void> show(LocalNotification notification) async {
    try {
      await _inner.show(notification.quiet());
    } on Object {
      showFailed = true;
      rethrow;
    }
    final id = notification.target?.conversationId;
    if (id != null) shownFor.add(id.toLowerCase());
  }

  @override
  Future<void> cancel(NotificationTarget target) => _inner.cancel(target);

  @override
  Future<void> cancelServerPush(String conversationId) =>
      _inner.cancelServerPush(conversationId);

  @override
  Stream<Map<String, String>> get taps => _inner.taps;

  @override
  Future<Map<String, String>?> takeLaunchTap() => _inner.takeLaunchTap();
}

class HeadlessNotifications implements BackgroundSyncNotifications {
  HeadlessNotifications({
    required NotificationService service,
    required RecordingNotifier notifier,
    required ThreadNotificationDecision? Function(String messageId)
    threadDecisionOf,
    required this.mutesKnown,
    this.pushedConversationId,
  }) : _service = service,
       _notifier = notifier,
       _threadDecisionOf = threadDecisionOf;

  final NotificationService _service;
  final RecordingNotifier _notifier;
  final ThreadNotificationDecision? Function(String) _threadDecisionOf;

  /// False: neither the server nor a snapshot told which chats are muted.
  final bool mutesKnown;

  /// The chat the push named (the generic notification's tag); null when
  /// the push data was unreadable.
  final String? pushedConversationId;

  @override
  Future<void> message(Message message) async {
    if (!mutesKnown) return;
    await _service.onMessage(message, thread: _threadDecisionOf(message.id));
  }

  @override
  Future<void> reaction(AppliedReaction reaction) async {
    if (!mutesKnown) return;
    await _service.onReaction(reaction);
  }

  @override
  Future<void> finish({required bool complete}) async {
    final pushed = pushedConversationId;
    if (!complete || !mutesKnown || pushed == null) return;
    if (_notifier.showFailed) return;
    // Two cases, one action. Nothing was shown for the pushed chat: the
    // run proved there is nothing to show, the generic one goes. Something
    // was shown: remove the generic one once more, because the FCM SDK
    // posts it on its own thread and may have come after the first cancel
    // (then both would stay).
    await _service.withdrawServerPush(pushed);
  }
}
