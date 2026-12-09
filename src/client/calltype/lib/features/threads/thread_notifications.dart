// ---------------------------------------------------------------------------
// thread_notifications.dart - the notification DECISION for a thread
// message, as data (arch-threads.md section 4)
// ---------------------------------------------------------------------------
// The texts and tap targets are rendered by the UI package (S12); this file
// only says whether a message raises a local notification, which tag it
// collapses under, and which documented limit of the v1 contract applies.
// Kept pure so every row of the tables is unit tested.
// ---------------------------------------------------------------------------

/// Local per-thread notification mode (Threads.notify).
enum ThreadNotifyMode {
  /// Notify when this identity participates (posted, started, was
  /// mentioned, wrote the root).
  defaultMode('default'),

  /// Notify for every reply.
  all('all'),

  /// Never notify; the thread still counts its own unread.
  none('none');

  const ThreadNotifyMode(this.wire);

  /// Value of the `notify` column.
  final String wire;

  static ThreadNotifyMode parse(String? value) => switch (value) {
    'all' => all,
    'none' => none,
    _ => defaultMode,
  };
}

/// What a thread message does to the counters (section 4 unread table).
class ThreadUnreadEffect {
  const ThreadUnreadEffect({
    required this.conversationUnread,
    required this.threadUnread,
    required this.threadUnreadCount,
  });

  /// Main unread count of the conversation (always 0 for thread messages).
  final int conversationUnread;

  /// The thread's own unread count.
  final int threadUnread;

  /// The conversation's `threadUnreadCount` (the badge of threads that
  /// concern the user).
  final int threadUnreadCount;
}

/// The unread table of section 4. [own] = a copy of our own message,
/// [event] = a `thread-event` line; [alreadyRead] = an own device already
/// read the thread past this message (read-state v2 never raises unread).
ThreadUnreadEffect threadUnreadEffect({
  required bool own,
  required bool event,
  required bool participating,
  required ThreadNotifyMode notify,
  bool alreadyRead = false,
}) {
  if (own || event || alreadyRead) {
    return const ThreadUnreadEffect(
      conversationUnread: 0,
      threadUnread: 0,
      threadUnreadCount: 0,
    );
  }
  return ThreadUnreadEffect(
    conversationUnread: 0,
    threadUnread: 1,
    threadUnreadCount: countsTowardThreadBadge(participating, notify) ? 1 : 0,
  );
}

/// Whether a thread's unread replies count in the conversation's
/// `threadUnreadCount`: the receiver participates or chose `all`, and did
/// not choose `none`.
bool countsTowardThreadBadge(bool participating, ThreadNotifyMode notify) =>
    notify != ThreadNotifyMode.none &&
    (participating || notify == ThreadNotifyMode.all);

/// Why a thread message shows no local notification. Null in a decision =
/// show it (subject to the app-wide rules of NotificationService: enabled,
/// permission, open conversation, mutes).
enum ThreadNotificationSkip {
  /// Our own message (another device of this identity wrote it).
  own,

  /// A `thread-event` system line.
  event,

  /// The user chose `none` for this thread.
  notifyNone,

  /// `default` mode and the user does not take part in this thread.
  notParticipating,

  /// An own device already read the thread past this message.
  alreadyRead,
}

/// The documented offline push limits of v1 (section 4, "Notification
/// contract"): what the server push does, which the local rules cannot
/// change because only the SENDER decides loud or silent.
enum ThreadPushLimit {
  /// Device online: the local rules decide exactly.
  none,

  /// An offline participant with `notify = none` still gets the generic
  /// "New message in a group" push.
  pushedDespiteNone,

  /// An offline non-participant with `notify = all` gets no push; the
  /// unread shows at the next connect.
  noPushDespiteAll,

  /// Two threads of one channel share the provider collapse key of the
  /// conversation offline; the second push replaces the first.
  sharedCollapseKey,
}

/// The limit that applies to a thread with these settings while the device
/// is offline (what the notify mode screen states, AC-B11). Every thread
/// is also subject to [ThreadPushLimit.sharedCollapseKey].
ThreadPushLimit threadOfflinePushLimit({
  required bool participating,
  required ThreadNotifyMode notify,
}) {
  if (participating && notify == ThreadNotifyMode.none) {
    return ThreadPushLimit.pushedDespiteNone;
  }
  if (!participating && notify == ThreadNotifyMode.all) {
    return ThreadPushLimit.noPushDespiteAll;
  }
  return ThreadPushLimit.sharedCollapseKey;
}

/// Tag a local thread notification collapses under: conversation id + root
/// id, so each thread collapses separately (the server push cannot, it has
/// only the conversation).
String threadNotificationTag(String conversationId, String rootId) =>
    '${conversationId.toLowerCase()}#$rootId';

/// The decision for one stored thread message.
class ThreadNotificationDecision {
  const ThreadNotificationDecision({
    required this.messageId,
    required this.conversationId,
    required this.rootId,
    required this.skip,
    required this.participating,
    required this.notify,
  });

  final String messageId;
  final String conversationId;
  final String rootId;

  /// Null = show (after the conversation-level rules).
  final ThreadNotificationSkip? skip;
  final bool participating;
  final ThreadNotifyMode notify;

  bool get show => skip == null;

  /// [threadNotificationTag] of this thread.
  String get tag => threadNotificationTag(conversationId, rootId);

  /// The offline limit for this thread's settings (AC-B11).
  ThreadPushLimit get offlineLimit =>
      threadOfflinePushLimit(participating: participating, notify: notify);

  @override
  String toString() =>
      'ThreadNotificationDecision($messageId in $tag, '
      '${skip == null ? 'show' : skip!.name})';
}

/// Section 4: a local notification is shown for exactly the cases that
/// raise `threadUnreadCount`, never for `notify = none`. Conversation mute
/// rules apply first (NotificationService does that).
ThreadNotificationDecision decideThreadNotification({
  required String messageId,
  required String conversationId,
  required String rootId,
  required bool own,
  required bool event,
  required bool participating,
  required ThreadNotifyMode notify,
  bool alreadyRead = false,
}) {
  final ThreadNotificationSkip? skip;
  if (own) {
    skip = ThreadNotificationSkip.own;
  } else if (event) {
    skip = ThreadNotificationSkip.event;
  } else if (notify == ThreadNotifyMode.none) {
    skip = ThreadNotificationSkip.notifyNone;
  } else if (alreadyRead) {
    skip = ThreadNotificationSkip.alreadyRead;
  } else if (!countsTowardThreadBadge(participating, notify)) {
    skip = ThreadNotificationSkip.notParticipating;
  } else {
    skip = null;
  }
  return ThreadNotificationDecision(
    messageId: messageId,
    conversationId: conversationId,
    rootId: rootId,
    skip: skip,
    participating: participating,
    notify: notify,
  );
}
