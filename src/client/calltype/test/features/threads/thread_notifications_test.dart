// Unread and notification decision tables of arch-threads.md section 4, and
// the documented offline push limits the UI states (AC-B11).
import 'package:calltype/features/threads/thread_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const all = ThreadNotifyMode.all;
  const none = ThreadNotifyMode.none;
  const def = ThreadNotifyMode.defaultMode;

  test('unread table of section 4', () {
    // (own, event, participating, notify) -> (conv, thread, threadUnreadCount)
    final rows = <(bool, bool, bool, ThreadNotifyMode, (int, int, int))>[
      (false, false, true, def, (0, 1, 1)),
      (false, false, false, all, (0, 1, 1)),
      (false, false, true, all, (0, 1, 1)),
      (false, false, false, def, (0, 1, 0)),
      (false, false, true, none, (0, 1, 0)),
      (false, false, false, none, (0, 1, 0)),
      (true, false, true, all, (0, 0, 0)),
      (false, true, true, all, (0, 0, 0)),
    ];
    for (final (own, event, participating, notify, expected) in rows) {
      final e = threadUnreadEffect(
        own: own,
        event: event,
        participating: participating,
        notify: notify,
      );
      expect(
        (e.conversationUnread, e.threadUnread, e.threadUnreadCount),
        expected,
        reason: 'own=$own event=$event part=$participating ${notify.wire}',
      );
    }
    // Read-state v2 never raises unread: a message an own device already
    // read past counts nowhere.
    final read = threadUnreadEffect(
      own: false,
      event: false,
      participating: true,
      notify: all,
      alreadyRead: true,
    );
    expect(read.threadUnread, 0);
  });

  test('a local notification shows exactly when threadUnreadCount rises, '
      'never for none; the tag is per thread', () {
    ThreadNotificationDecision d({
      bool own = false,
      bool event = false,
      bool participating = false,
      ThreadNotifyMode notify = def,
      bool alreadyRead = false,
    }) => decideThreadNotification(
      messageId: 'm',
      conversationId: 'G-1',
      rootId: 'root',
      own: own,
      event: event,
      participating: participating,
      notify: notify,
      alreadyRead: alreadyRead,
    );
    expect(d(participating: true).show, isTrue);
    expect(d(notify: all).show, isTrue);
    expect(d().skip, ThreadNotificationSkip.notParticipating);
    expect(
      d(participating: true, notify: none).skip,
      ThreadNotificationSkip.notifyNone,
    );
    expect(d(own: true, participating: true).skip, ThreadNotificationSkip.own);
    expect(d(event: true, notify: all).skip, ThreadNotificationSkip.event);
    expect(
      d(notify: all, alreadyRead: true).skip,
      ThreadNotificationSkip.alreadyRead,
    );
    expect(d().tag, 'g-1#root');
    expect(threadNotificationTag('G-1', 'other'), isNot(d().tag));
    for (final p in [true, false]) {
      for (final n in ThreadNotifyMode.values) {
        final e = threadUnreadEffect(
          own: false,
          event: false,
          participating: p,
          notify: n,
        );
        expect(d(participating: p, notify: n).show, e.threadUnreadCount == 1);
      }
    }
  });

  test('AC-B11: the offline limits are data the UI can state', () {
    expect(
      threadOfflinePushLimit(participating: true, notify: none),
      ThreadPushLimit.pushedDespiteNone,
    );
    expect(
      threadOfflinePushLimit(participating: false, notify: all),
      ThreadPushLimit.noPushDespiteAll,
    );
    expect(
      threadOfflinePushLimit(participating: true, notify: def),
      ThreadPushLimit.sharedCollapseKey,
    );
    expect(ThreadNotifyMode.parse('weird'), def);
    expect(ThreadNotifyMode.parse('none').wire, 'none');
  });
}
