// ---------------------------------------------------------------------------
// thread_inbox.dart - receiver rules of threads (arch-threads.md section 2)
// ---------------------------------------------------------------------------
// Runs inside MessageInboxService's decrypt transaction. The inbox calls
// [ThreadInbox.place] before it stores a message and [ThreadInbox.afterReply]
// after it stored a thread reply; everything thread-specific lives here so
// the hot inbox file only gains a few hook lines.
//
// Placement rules:
// - The key counts only in group conversations that are not business ones
//   (direct and business: ignored, the message is a main-timeline message).
// - An invalid `thread` object never drops the message (parseThreadRef
//   returns null and the message stays in the main timeline).
// - An event is only an event on a plain text message; any other message
//   with an event is a main-timeline message (an event never carries media).
// - Beyond the provisional bound (section 7) a reply for a new unknown root
//   is stored in the main timeline with NO threadRootId. Deviation from the
//   spec text ("stored with its threadRootId"), recorded in the spec: one
//   rule for every query, `threadRootId != null` <=> the message is in a
//   thread row, so it can never be counted in neither or both timelines.
// ---------------------------------------------------------------------------

import 'package:calltype_core/messaging/agent_payload.dart' show parseMentions;
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

import 'thread_log.dart';
import 'thread_notifications.dart';
import 'thread_roster.dart';
import 'thread_store.dart';

/// Where an incoming message goes.
sealed class ThreadPlacement {
  const ThreadPlacement();
}

/// Main timeline (no thread, or the key does not apply).
class MainTimeline extends ThreadPlacement {
  const MainTimeline();
}

/// A reply in the thread [rootId]: stored with `threadRootId`, counted by
/// [ThreadInbox.afterReply], never in the main unread count.
class ThreadReply extends ThreadPlacement {
  const ThreadReply(this.rootId);
  final String rootId;
}

/// A thread event, completely handled (logged, registers applied, its
/// system line written or refused). [line] is the stored line, null when
/// the event left none (refused, a losing start, a duplicate).
class ThreadEventHandled extends ThreadPlacement {
  const ThreadEventHandled(this.line);
  final Message? line;
}

class ThreadInbox {
  ThreadInbox({required AppDatabase database, ThreadRoster? roster})
    : _db = database,
      _roster = roster;

  final AppDatabase _db;

  /// Null = no roster available (tests, no API): nobody counts as admin,
  /// creators still may rename and archive.
  final ThreadRoster? _roster;

  /// The decisions of the latest thread messages, for the notification
  /// service (bounded, oldest first out).
  final _decisions = <String, ThreadNotificationDecision>{};
  static const _maxDecisions = 500;

  /// The notification decision of a stored thread message, null for a
  /// main-timeline message (or one whose decision was evicted).
  ThreadNotificationDecision? decisionOf(String messageId) =>
      _decisions[messageId];

  void _remember(ThreadNotificationDecision decision) {
    _decisions.remove(decision.messageId);
    _decisions[decision.messageId] = decision;
    while (_decisions.length > _maxDecisions) {
      _decisions.remove(_decisions.keys.first);
    }
  }

  /// Decides where the incoming message goes and, for an event, applies it.
  /// [wireType] is the payload `type`, [localType] the type the inbox would
  /// store (media, poll, form ...).
  Future<ThreadPlacement> place({
    required Conversation conversation,
    required Map<String, dynamic> payload,
    required String messageId,
    required String senderIdentityId,
    required String selfIdentityId,
    required bool own,
    required String wireType,
    required String localType,
    required DateTime createdAt,
    required String? replyToId,
    required String? replyPreview,
  }) async {
    // A message stored here may be the root of a provisional thread.
    await promoteProvisionalThread(_db, conversation.id, messageId);
    final ref = parseThreadRef(payload[threadKey]);
    if (ref == null) {
      return _inferFromQuote(
        conversation: conversation,
        messageId: messageId,
        wireType: wireType,
        localType: localType,
        replyToId: replyToId,
      );
    }
    if (conversation.type != 'group' ||
        conversation.organizationId != null ||
        (wireType != 'text' && wireType != 'file') ||
        localType == 'call-event') {
      return const MainTimeline();
    }
    if (ref.isEvent && (wireType != 'text' || localType != 'text')) {
      return const MainTimeline();
    }
    final root = await resolveThreadRoot(_db, conversation.id, ref.root);
    // A message cannot be its own root.
    if (root == messageId) return const MainTimeline();
    if (ref.isEvent) {
      return ThreadEventHandled(
        await _applyEvent(
          conversation: conversation,
          ref: ref,
          root: root,
          payload: payload,
          messageId: messageId,
          senderIdentityId: senderIdentityId,
          selfIdentityId: selfIdentityId,
          createdAt: createdAt,
          replyToId: replyToId,
          replyPreview: replyPreview,
        ),
      );
    }
    final row = await ensureThreadRow(
      _db,
      conversation.id,
      root,
      createdAt: createdAt,
      start: false,
      implicitTitle: replyToId == root ? _implicit(replyPreview) : '',
    );
    if (row == null) return const MainTimeline();
    return ThreadReply(root);
  }

  /// A reply without a `thread` key that quotes a stored thread reply of
  /// the SAME conversation goes into that thread (arch-threads.md section
  /// 2: a reply from an old app is shown in the thread and leaves an
  /// archived thread archived). WHY: an installed 1.0.0 client replying to
  /// a thread message it shows as a quote knows nothing of threads, and
  /// putting its reply in the main timeline would count it there. Quoting
  /// the root itself stays in the main timeline: that is an ordinary reply
  /// to a main-timeline message.
  Future<ThreadPlacement> _inferFromQuote({
    required Conversation conversation,
    required String messageId,
    required String wireType,
    required String localType,
    required String? replyToId,
  }) async {
    if (replyToId == null ||
        replyToId == messageId ||
        conversation.type != 'group' ||
        conversation.organizationId != null ||
        (wireType != 'text' && wireType != 'file') ||
        localType == 'call-event' ||
        localType == threadEventMessageType) {
      return const MainTimeline();
    }
    final quoted =
        await (_db.select(_db.messages)..where(
              (m) =>
                  m.id.equals(replyToId) &
                  m.conversationId.equals(conversation.id),
            ))
            .getSingleOrNull();
    final root = quoted?.threadRootId;
    if (quoted == null || root == null || root == messageId) {
      return const MainTimeline();
    }
    if (quoted.type == threadEventMessageType) return const MainTimeline();
    // Only an existing thread row: an inferred reply never creates one.
    if (await threadRow(_db, conversation.id, root) == null) {
      return const MainTimeline();
    }
    return ThreadReply(root);
  }

  static String _implicit(String? preview) {
    final p = (preview ?? '').trim();
    return p.length > implicitTitleLength
        ? p.substring(0, implicitTitleLength)
        : p;
  }

  Future<Message?> _applyEvent({
    required Conversation conversation,
    required ThreadRef ref,
    required String root,
    required Map<String, dynamic> payload,
    required String messageId,
    required String senderIdentityId,
    required String selfIdentityId,
    required DateTime createdAt,
    required String? replyToId,
    required String? replyPreview,
  }) async {
    final event = ref.event!;
    final sender = senderIdentityId.toLowerCase();
    // Admin authority is recorded per event (section 2, roster freshness):
    // the roster is asked for every rename and archive, whatever the cache
    // says about a positive or negative answer once it is older than 60 s.
    // A fetch failure throws: the message stays queued and is decided later.
    var admin = false;
    if (event == ThreadEvent.rename || event == ThreadEvent.archive) {
      admin = await _roster?.isAdmin(conversation.id, sender) ?? false;
    }
    final log = await loadThreadLog(_db, conversation.id, root);
    final record = ThreadEventRecord(
      id: messageId,
      senderId: sender,
      event: event,
      title: ref.title,
      seq: ref.seq!,
      admin: admin,
      createdAt: createdAt.millisecondsSinceEpoch,
      body: payload['body'] as String,
    );
    // The quote fields the main inbox already validated: a raw cast of
    // `replyTo.preview` would throw on a malformed quote, roll back the
    // inbox transaction and leave the event unacknowledged forever.
    final row = await ensureThreadRow(
      _db,
      conversation.id,
      root,
      createdAt: createdAt,
      start: event == ThreadEvent.start,
      implicitTitle: replyToId == root ? _implicit(replyPreview) : '',
    );
    if (row == null) return null;
    if (!log.add(record)) return null;
    await saveThreadLog(_db, conversation.id, root, log);
    await materializeThread(
      _db,
      conversation.id,
      root,
      log: log,
      selfIdentityId: selfIdentityId,
    );
    return (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
  }

  /// Counters and participation after the reply [message] was stored
  /// (section 2 step 5, section 4). Returns the notification decision.
  Future<ThreadNotificationDecision> afterReply({
    required Message message,
    required Map<String, dynamic> payload,
    required bool own,
    required String selfIdentityId,
  }) async {
    final conversationId = message.conversationId;
    final root = message.threadRootId!;
    final log = await loadThreadLog(_db, conversationId, root);
    final mentions = parseMentions(payload['mentions']);
    if (mentions.isNotEmpty) {
      log.addMentioned(mentions);
      await saveThreadLog(_db, conversationId, root, log);
    }
    final row = (await threadRow(_db, conversationId, root))!;
    final participating = await computeParticipating(
      _db,
      conversationId,
      root,
      selfIdentityId: selfIdentityId,
      log: log,
      creator: row.createdBy,
    );
    final notify = ThreadNotifyMode.parse(row.notify);
    final alreadyRead =
        message.createdAt.millisecondsSinceEpoch <= row.readUpTo;
    final effect = threadUnreadEffect(
      own: own,
      event: false,
      participating: participating,
      notify: notify,
      alreadyRead: alreadyRead,
    );
    final last = row.lastActivityAt;
    await (_db.update(_db.threads)..where(
          (t) =>
              t.conversationId.equals(conversationId) & t.rootId.equals(root),
        ))
        .write(
          ThreadsCompanion(
            unreadCount: Value(row.unreadCount + effect.threadUnread),
            participating: Value(participating),
            lastActivityAt: Value(
              last == null || message.createdAt.isAfter(last)
                  ? message.createdAt
                  : last,
            ),
          ),
        );
    await recountThreadReplies(_db, conversationId, root);
    await recountThreadUnread(_db, conversationId);
    final decision = decideThreadNotification(
      messageId: message.id,
      conversationId: conversationId,
      rootId: root,
      own: own,
      event: false,
      participating: participating,
      notify: notify,
      alreadyRead: alreadyRead,
    );
    _remember(decision);
    return decision;
  }

  /// Remembers the decision for an event line (never shown).
  void rememberEvent(Message line) {
    final root = line.threadRootId;
    if (root == null) return;
    _remember(
      decideThreadNotification(
        messageId: line.id,
        conversationId: line.conversationId,
        rootId: root,
        own: false,
        event: true,
        participating: false,
        notify: ThreadNotifyMode.defaultMode,
      ),
    );
  }
}
