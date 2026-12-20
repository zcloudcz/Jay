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
//    does not follow). Any doubt and it stays; "doubt" includes a
//    notification the service could not build (NotificationOutcome.failed)
//    and a REDELIVERED message: an earlier run committed it and died
//    before the acknowledgement, maybe before its notification too, so
//    this run cannot tell whether the user ever saw more than the generic
//    one (review 3 of 1.8.0).
//    The same rule serves the hand-over to a living app
//    ([HandoverNotifications]).
//  - Not before the end: a local notification does not cancel the generic
//    one of its chat when it is shown, only when the run is known to be
//    complete (NotificationService.replacingServerPush). A newer message
//    of the same chat that failed or did not fit the budget keeps its
//    alert that way. The same for a cancel made during the run (read or
//    deleted on another device, review 4 of 1.8.0): only this app's own
//    notification goes at once.
//  - Bounded end: the run's last step waits for notification work in
//    hand only until the run's deadline. Work that is later than that
//    (a profile lookup, a stalled platform call) goes on by itself and
//    withdraws nothing.
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_core/storage/database.dart';

import '../chat/message_inbox_service.dart'
    show PreviewDeleted, ThreadReadElsewhere;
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
  Future<void> cancelLocal(NotificationTarget target) =>
      _inner.cancelLocal(target);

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
    this.pushed = const {},
    Stream<String>? readElsewhere,
    Stream<ThreadReadElsewhere>? threadsReadElsewhere,
    Stream<PreviewDeleted>? previewsDeleted,
  }) : _service = service,
       _notifier = notifier,
       _threadDecisionOf = threadDecisionOf,
       _mark = service.outcomeMark {
    _service.replacingServerPush = true;
    // WHY here (review 2 of 1.8.0): a "read on another device" or "chat
    // deleted" control is committed and acknowledged by this run, so the
    // app never sees it again. With nobody listening, the notification
    // it was meant to remove stayed on screen with its text.
    _readSubscription = readElsewhere?.listen((conversationId) {
      // One after another and before the next message's notification: a
      // cancel that is still on its way must not remove what a later
      // message of the same chat shows.
      _reads = _reads.then((_) => _service.onConversationRead(conversationId));
    });
    // The same for a thread (review 3 of 1.8.0): its notification has
    // its own tag, which the conversation's cancel does not name.
    _threadReadSubscription = threadsReadElsewhere?.listen((thread) {
      _reads = _reads.then(
        (_) => _service.onThreadRead(thread.conversationId, thread.root),
      );
    });
    // Deleted for everyone (review 4 of 1.8.0): the text an earlier run
    // put into a notification must not outlive the message.
    _deletedSubscription = previewsDeleted?.listen((preview) {
      _reads = _reads.then(
        (_) => _service.onPreviewDeleted(
          preview.conversationId,
          threadRoot: preview.root,
        ),
      );
    });
  }

  final NotificationService _service;
  final int _mark;
  final RecordingNotifier _notifier;
  final ThreadNotificationDecision? Function(String) _threadDecisionOf;
  StreamSubscription<String>? _readSubscription;
  StreamSubscription<ThreadReadElsewhere>? _threadReadSubscription;
  StreamSubscription<PreviewDeleted>? _deletedSubscription;
  Future<void> _reads = Future.value();

  /// False: neither the server nor a snapshot told which chats are muted.
  final bool mutesKnown;

  /// The chats the push(es) named (the generic notifications' tags);
  /// empty when the push data was unreadable.
  final Set<String> pushed;

  @override
  Future<void> message(Message message) async {
    await _reads;
    if (!mutesKnown) return;
    await _service.onMessage(message, thread: _threadDecisionOf(message.id));
  }

  @override
  Future<void> reaction(AppliedReaction reaction) async {
    await _reads;
    if (!mutesKnown) return;
    await _service.onReaction(reaction);
  }

  @override
  Future<void> finish({
    required bool complete,
    bool redelivered = false,
    Duration? limit,
  }) async {
    final until = limit == null ? null : DateTime.now().add(limit);
    var inTime = false;
    try {
      // The inbox's stream delivers the last control after the event.
      await Future<void>.delayed(Duration.zero);
      await _readSubscription?.cancel();
      await _threadReadSubscription?.cancel();
      await _deletedSubscription?.cancel();
      // Awaited: the caller closes the database and ends the isolate
      // right after this. Not past the limit: a cancel the platform
      // does not answer must not hold both.
      inTime = await _within(until, _reads);
    } finally {
      await _settle(
        _service,
        _mark,
        pushed,
        until: until,
        complete:
            inTime &&
            complete &&
            !redelivered &&
            mutesKnown &&
            !_notifier.showFailed,
      );
    }
  }
}

/// The same rule for a push the Android background isolate handed to the
/// living app (UiPushSync): the app's own listeners show what there is to
/// show, this only settles the generic notification afterwards.
///
/// WHY (review 1 of 1.8.0): the hand-over dropped the pushed chat and
/// relied on those listeners alone. For an unfollowed thread reply, a
/// reaction to somebody else's message or a muted chat they show nothing
/// on purpose, and "New message" stayed in the tray for a message the user
/// was never meant to be told about.
///
/// For the length of the run the app's service is in
/// `replacingServerPush` mode (review 2 of 1.8.0): its notifications make
/// no sound (the generic one did), the generic ones go only at the end,
/// and with an unfilled mute cache nothing is shown at all.
class HandoverNotifications implements BackgroundSyncNotifications {
  HandoverNotifications({
    required NotificationService service,
    this.pushed = const {},
  }) : _service = service,
       _mark = service.outcomeMark {
    _service.replacingServerPush = true;
  }

  final NotificationService _service;
  final int _mark;
  final Set<String> pushed;

  // Shown by the listeners of the inbox's streams.
  @override
  Future<void> message(Message message) async {}

  @override
  Future<void> reaction(AppliedReaction reaction) async {}

  @override
  Future<void> finish({
    required bool complete,
    bool redelivered = false,
    Duration? limit,
  }) async {
    final until = limit == null ? null : DateTime.now().add(limit);
    // The stream listeners of the last stored message run after the
    // event; only then is its notification being worked on.
    await Future<void>.delayed(Duration.zero);
    await _settle(
      _service,
      _mark,
      pushed,
      until: until,
      complete: complete && !redelivered,
    );
  }
}

/// Ends the push sync mode of [service] and settles the generic
/// notifications: they go when the run was [complete] and every message
/// and reaction since [mark] ended with a known outcome.
///
/// Which ones: each chat a local notification was shown for (it says
/// more), and each [pushed] chat, shown or not: with nothing shown the
/// run proved there is nothing to show. The cancel comes at the END of
/// the run also because the FCM SDK posts the generic one on its own
/// thread and may be later than a cancel made per message. An outcome
/// `failed` (a lookup, the text or the platform threw: the service
/// catches that itself, so no exception tells) is not proof of either,
/// and every generic one stays.
///
/// [until] bounds the wait (review 4 of 1.8.0: it waited without end for
/// the same slow lookup the run had already given up on, with the
/// database open and the next push queued behind it). Work that is not
/// done by then is no proof either: nothing is withdrawn. It goes on by
/// itself, still without sound and still only NAMING its chat for a later
/// settle (both were decided when the message entered the service), so a
/// late one cannot withdraw anything.
Future<void> _settle(
  NotificationService service,
  int mark,
  Set<String> pushed, {
  required bool complete,
  DateTime? until,
}) async {
  var inTime = false;
  try {
    inTime = await _within(until, service.settled());
  } finally {
    service.replacingServerPush = false;
  }
  await _within(
    // The withdrawal itself gets a moment even at the deadline; a
    // platform that does not answer is left behind.
    until == null ? null : _later(until, DateTime.now().add(_settleGrace)),
    service.settleServerPushes(
      withdraw: inTime && complete && !service.failedSince(mark),
      pushed: pushed,
    ),
  );
}

const _settleGrace = Duration(milliseconds: 500);

DateTime _later(DateTime a, DateTime b) => a.isAfter(b) ? a : b;

/// True when [work] ended by [until] (null: wait to the end). Otherwise
/// it goes on by itself; its error, if any, is not waited for either.
Future<bool> _within(DateTime? until, Future<void> work) async {
  if (until == null) {
    await work;
    return true;
  }
  final left = until.difference(DateTime.now());
  try {
    await work.timeout(left.isNegative ? Duration.zero : left);
    return true;
  } on TimeoutException {
    return false;
  }
}
