// ---------------------------------------------------------------------------
// thread_store.dart - Threads rows, their event logs, counters and read
// state on this device (arch-threads.md sections 2, 3, 4, 7)
// ---------------------------------------------------------------------------
// Shared by the receiver (ThreadInbox, inside the inbox's decrypt
// transaction), the sender (ThreadService, MessageSender) and backup. Every
// function here runs in the caller's transaction and never touches the
// network.
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'package:calltype_core/messaging/read_state.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

import 'thread_log.dart';
import 'thread_notifications.dart';

/// Section 7: at most this many provisional threads (root not stored, no
/// `start` seen) per conversation.
const maxProvisionalThreads = 200;

/// Section 4: at most this many pending thread read markers per
/// conversation (a `read-state` v2 for a thread this device does not know
/// yet); the oldest goes first.
const maxPendingThreadReads = 200;

/// BackupState key of the pending thread read markers of a conversation:
/// `threadread:<conversationId>` = JSON object root -> readUpTo ms, in
/// insertion order. Local only, never backed up.
const pendingThreadReadPrefix = 'threadread:';

/// Implicit title from a reply quote of the root (section 2 step 3).
const implicitTitleLength = 40;

Future<Thread?> threadRow(AppDatabase db, String conversationId, String root) =>
    (db.select(db.threads)..where(
          (t) =>
              t.conversationId.equals(conversationId) & t.rootId.equals(root),
        ))
        .getSingleOrNull();

Future<ThreadLog> loadThreadLog(
  AppDatabase db,
  String conversationId,
  String root,
) async {
  final row =
      await (db.select(db.backupState)
            ..where((s) => s.key.equals(threadStateKey(conversationId, root))))
          .getSingleOrNull();
  return ThreadLog.decode(row?.value);
}

Future<void> saveThreadLog(
  AppDatabase db,
  String conversationId,
  String root,
  ThreadLog log,
) => db
    .into(db.backupState)
    .insertOnConflictUpdate(
      BackupStateCompanion.insert(
        key: threadStateKey(conversationId, root),
        value: log.encode(),
      ),
    );

/// The root a reference resolves to: threads do not nest, so a root that
/// is itself a thread message stands for its own root (section 2 step 1).
Future<String> resolveThreadRoot(
  AppDatabase db,
  String conversationId,
  String root,
) async {
  final stored = await (db.select(
    db.messages,
  )..where((m) => m.id.equals(root))).getSingleOrNull();
  if (stored != null &&
      stored.conversationId == conversationId &&
      stored.threadRootId != null) {
    return stored.threadRootId!;
  }
  return root;
}

/// Whether [root] is an AUTHENTIC root here: a message with that id is
/// stored in this very conversation (section 7).
Future<bool> isAuthenticRoot(
  AppDatabase db,
  String conversationId,
  String root,
) async {
  final stored = await (db.select(
    db.messages,
  )..where((m) => m.id.equals(root))).getSingleOrNull();
  return stored != null && stored.conversationId == conversationId;
}

/// Ensures the Threads row of ([conversationId], [root]). Returns null when
/// none exists and creating it would exceed [maxProvisionalThreads] (the
/// caller then keeps the message in the main timeline).
Future<Thread?> ensureThreadRow(
  AppDatabase db,
  String conversationId,
  String root, {
  required DateTime createdAt,
  required bool start,
  String implicitTitle = '',
}) async {
  final existing = await threadRow(db, conversationId, root);
  if (existing != null) return existing;
  final authentic = await isAuthenticRoot(db, conversationId, root);
  final provisional = !authentic && !start;
  if (provisional) {
    final count = db.threads.rootId.count();
    final provisionalRows =
        await (db.selectOnly(db.threads)
              ..addColumns([count])
              ..where(
                db.threads.conversationId.equals(conversationId) &
                    db.threads.provisional.equals(true),
              ))
            .map((r) => r.read(count) ?? 0)
            .getSingle();
    if (provisionalRows >= maxProvisionalThreads) return null;
  }
  await db
      .into(db.threads)
      .insert(
        ThreadsCompanion.insert(
          conversationId: conversationId,
          rootId: root,
          title: Value(implicitTitle),
          createdAt: createdAt,
          provisional: Value(provisional),
        ),
      );
  await _applyPendingRead(db, conversationId, root);
  return threadRow(db, conversationId, root);
}

/// A message with id [messageId] was just stored in [conversationId]: a
/// provisional thread on it becomes a normal one (section 7).
Future<void> promoteProvisionalThread(
  AppDatabase db,
  String conversationId,
  String messageId,
) =>
    (db.update(db.threads)..where(
          (t) =>
              t.conversationId.equals(conversationId) &
              t.rootId.equals(messageId) &
              t.provisional.equals(true),
        ))
        .write(const ThreadsCompanion(provisional: Value(false)));

/// Whether [selfIdentityId] takes part in the thread (section 4): wrote the
/// root, started it, posted a non-event message in it, or was mentioned in
/// one of its messages.
Future<bool> computeParticipating(
  AppDatabase db,
  String conversationId,
  String root, {
  required String selfIdentityId,
  required ThreadLog log,
  required String? creator,
}) async {
  final self = selfIdentityId.toLowerCase();
  if (creator == self || log.mentioned.contains(self)) return true;
  final rootRow = await (db.select(
    db.messages,
  )..where((m) => m.id.equals(root))).getSingleOrNull();
  if (rootRow != null &&
      rootRow.conversationId == conversationId &&
      rootRow.senderId.toLowerCase() == self) {
    return true;
  }
  final posted =
      await (db.select(db.messages)
            ..where(
              (m) =>
                  m.conversationId.equals(conversationId) &
                  m.threadRootId.equals(root) &
                  m.senderId.equals(selfIdentityId) &
                  m.type.equals(threadEventMessageType).not(),
            )
            ..limit(1))
          .getSingleOrNull();
  return posted != null;
}

/// Recomputes the registers of the thread from its log, writes the Threads
/// row and keeps exactly the system lines of section 2 (the winning start,
/// every authorized rename / archive / unarchive). The row must exist.
///
/// [selfIdentityId] null (backup import, which does not know the identity):
/// the stored `participating` flag is kept as it is.
Future<ThreadRegisters> materializeThread(
  AppDatabase db,
  String conversationId,
  String root, {
  required ThreadLog log,
  required String? selfIdentityId,
}) async {
  final regs = computeThreadRegisters(log);
  final row = (await threadRow(db, conversationId, root))!;
  final title = regs.title ?? regs.startTitle ?? row.title;
  final authentic = await isAuthenticRoot(db, conversationId, root);
  final participating = selfIdentityId == null
      ? row.participating
      : await computeParticipating(
          db,
          conversationId,
          root,
          selfIdentityId: selfIdentityId,
          log: log,
          creator: regs.creator,
        );
  await (db.update(db.threads)..where(
        (t) => t.conversationId.equals(conversationId) & t.rootId.equals(root),
      ))
      .write(
        ThreadsCompanion(
          title: Value(title),
          createdBy: Value(regs.creator),
          startEventId: Value(regs.startEventId),
          titleSeq: Value(regs.titleSeq),
          titleEventId: Value(regs.titleEventId),
          archived: Value(regs.archived),
          archiveSeq: Value(regs.archiveSeq),
          archiveEventId: Value(regs.archiveEventId),
          provisional: Value(!authentic && regs.startEventId == null),
          participating: Value(participating),
        ),
      );
  // System lines: drop the ones that lost (a start that is no longer the
  // winner), add the ones that won (an event that became authorized when
  // the creator changed). Own unsent lines are kept as they are.
  final lines =
      await (db.select(db.messages)..where(
            (m) =>
                m.conversationId.equals(conversationId) &
                m.threadRootId.equals(root) &
                m.type.equals(threadEventMessageType),
          ))
          .get();
  final present = {for (final m in lines) m.id};
  final gone = [
    for (final m in lines)
      if (!regs.lineIds.contains(m.id)) m.id,
  ];
  if (gone.isNotEmpty) {
    await (db.delete(db.messages)..where((m) => m.id.isIn(gone))).go();
  }
  for (final e in log.events) {
    if (!regs.lineIds.contains(e.id) || present.contains(e.id)) continue;
    final own = e.senderId == selfIdentityId?.toLowerCase();
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: e.id,
            conversationId: conversationId,
            senderId: e.senderId,
            body: Value(e.body),
            type: const Value(threadEventMessageType),
            status: Value(own ? 'sent' : 'delivered'),
            createdAt: DateTime.fromMillisecondsSinceEpoch(e.createdAt),
            receivedAt: Value(own ? null : DateTime.now()),
            threadRootId: Value(root),
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }
  await recountThreadUnread(db, conversationId);
  return regs;
}

/// `threadUnreadCount` of the conversation: the unread replies of threads
/// that concern the user (section 4).
Future<void> recountThreadUnread(AppDatabase db, String conversationId) async {
  final rows = await (db.select(
    db.threads,
  )..where((t) => t.conversationId.equals(conversationId))).get();
  var total = 0;
  for (final t in rows) {
    if (countsTowardThreadBadge(
      t.participating,
      ThreadNotifyMode.parse(t.notify),
    )) {
      total += t.unreadCount;
    }
  }
  await (db.update(db.conversations)..where((c) => c.id.equals(conversationId)))
      .write(ConversationsCompanion(threadUnreadCount: Value(total)));
}

/// `replyCount` = non-event, non-deleted messages of the thread (section 3).
Future<void> recountThreadReplies(
  AppDatabase db,
  String conversationId,
  String root,
) async {
  final count = db.messages.id.count();
  final replies =
      await (db.selectOnly(db.messages)
            ..addColumns([count])
            ..where(
              db.messages.conversationId.equals(conversationId) &
                  db.messages.threadRootId.equals(root) &
                  db.messages.type.equals(threadEventMessageType).not() &
                  db.messages.deleted.equals(false),
            ))
          .map((r) => r.read(count) ?? 0)
          .getSingle();
  await (db.update(db.threads)..where(
        (t) => t.conversationId.equals(conversationId) & t.rootId.equals(root),
      ))
      .write(ThreadsCompanion(replyCount: Value(replies)));
}

/// A thread message was deleted for everyone: its thread counts it no more.
Future<void> onThreadMessageTombstoned(AppDatabase db, Message target) async {
  final root = target.threadRootId;
  if (root == null) return;
  await recountThreadReplies(db, target.conversationId, root);
}

/// Incoming non-own thread messages newer than [readUpTo] (ms).
Future<int> _unseenThreadMessages(
  AppDatabase db,
  String conversationId,
  String root,
  int readUpTo, {
  required String selfIdentityId,
}) async {
  final count = db.messages.id.count();
  return (db.selectOnly(db.messages)
        ..addColumns([count])
        ..where(
          db.messages.conversationId.equals(conversationId) &
              db.messages.threadRootId.equals(root) &
              db.messages.senderId.equals(selfIdentityId).not() &
              db.messages.type.equals(threadEventMessageType).not() &
              db.messages.deleted.equals(false) &
              db.messages.createdAt.isBiggerThanValue(
                DateTime.fromMillisecondsSinceEpoch(readUpTo),
              ),
        ))
      .map((r) => r.read(count) ?? 0)
      .getSingle();
}

/// Applies a `read-state` v2 from another own device (section 4). Runs in
/// the inbox transaction. `readUpTo` only grows; it never raises an unread
/// count; a state for a thread this device does not know yet is kept as a
/// pending marker and applied when the row appears. Returns true when the
/// thread is fully read afterwards.
Future<bool> applyThreadReadState(
  AppDatabase db,
  ReadStatePayload payload, {
  required String selfIdentityId,
}) async {
  final root = payload.threadRoot;
  if (root == null) return false;
  final conversation = await (db.select(
    db.conversations,
  )..where((c) => c.id.equals(payload.conversationId))).getSingleOrNull();
  if (conversation == null) return false;
  final row = await threadRow(db, payload.conversationId, root);
  if (row == null) {
    await _storePendingRead(db, payload.conversationId, root, payload.readUpTo);
    return false;
  }
  return _lowerThreadUnread(
    db,
    row,
    payload.readUpTo,
    selfIdentityId: selfIdentityId,
  );
}

Future<bool> _lowerThreadUnread(
  AppDatabase db,
  Thread row,
  int readUpTo, {
  required String selfIdentityId,
}) async {
  if (readUpTo <= row.readUpTo) return false;
  final unseen = await _unseenThreadMessages(
    db,
    row.conversationId,
    row.rootId,
    readUpTo,
    selfIdentityId: selfIdentityId,
  );
  final unread = unseen < row.unreadCount ? unseen : row.unreadCount;
  await (db.update(db.threads)..where(
        (t) =>
            t.conversationId.equals(row.conversationId) &
            t.rootId.equals(row.rootId),
      ))
      .write(
        ThreadsCompanion(readUpTo: Value(readUpTo), unreadCount: Value(unread)),
      );
  await recountThreadUnread(db, row.conversationId);
  return unread == 0;
}

Future<Map<String, int>> _pendingReads(
  AppDatabase db,
  String conversationId,
) async {
  final row =
      await (db.select(db.backupState)..where(
            (s) => s.key.equals('$pendingThreadReadPrefix$conversationId'),
          ))
          .getSingleOrNull();
  if (row == null) return {};
  try {
    final json = jsonDecode(row.value);
    if (json is! Map) return {};
    return {
      for (final e in json.entries)
        if (e.key is String && e.value is int) e.key as String: e.value as int,
    };
  } on FormatException {
    return {};
  }
}

Future<void> _writePendingReads(
  AppDatabase db,
  String conversationId,
  Map<String, int> reads,
) async {
  final key = '$pendingThreadReadPrefix$conversationId';
  if (reads.isEmpty) {
    await (db.delete(db.backupState)..where((s) => s.key.equals(key))).go();
    return;
  }
  await db
      .into(db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(key: key, value: jsonEncode(reads)),
      );
}

Future<void> _storePendingRead(
  AppDatabase db,
  String conversationId,
  String root,
  int readUpTo,
) async {
  final reads = await _pendingReads(db, conversationId);
  final known = reads.remove(root);
  // Re-inserted at the end: the newest marker is the last one dropped.
  reads[root] = known != null && known > readUpTo ? known : readUpTo;
  while (reads.length > maxPendingThreadReads) {
    reads.remove(reads.keys.first);
  }
  await _writePendingReads(db, conversationId, reads);
}

Future<void> _applyPendingRead(
  AppDatabase db,
  String conversationId,
  String root,
) async {
  final reads = await _pendingReads(db, conversationId);
  final readUpTo = reads.remove(root);
  if (readUpTo == null) return;
  await _writePendingReads(db, conversationId, reads);
  await (db.update(db.threads)..where(
        (t) => t.conversationId.equals(conversationId) & t.rootId.equals(root),
      ))
      .write(ThreadsCompanion(readUpTo: Value(readUpTo)));
}

/// Pending markers of [conversationId] (tests and diagnostics).
Future<Map<String, int>> pendingThreadReads(
  AppDatabase db,
  String conversationId,
) => _pendingReads(db, conversationId);

/// Thread composers share the chat's local draft namespace.
String threadDraftPrefix(String conversationId) => 'draft:$conversationId:';

/// Key prefix of the picked mentions of a stored draft
/// (`ChatController.saveDraftMentions`): `draftpicks:<conversation>` for
/// the main composer, `draftpicks:<conversation>:<root>` for a thread's.
///
/// WHY not inside `draft:<conversation>:`: what follows that prefix is a
/// thread root id, and a root is any id a sender names. A root called
/// `@mentions` would read the main composer's picks as its draft text and
/// overwrite them with its own.
const draftMentionsKeyPrefix = 'draftpicks:';

String draftMentionsKey(String conversationId, [String? threadRootId]) =>
    '$draftMentionsKeyPrefix$conversationId'
    '${threadRootId == null ? '' : ':$threadRootId'}';

/// Everything thread-related of [conversationId] goes (deleting a chat
/// locally deletes its threads, section 2). The messages are deleted by the
/// caller.
Future<void> deleteThreadsOf(AppDatabase db, String conversationId) async {
  await (db.delete(
    db.threads,
  )..where((t) => t.conversationId.equals(conversationId))).go();
  await (db.delete(db.backupState)..where(
        (s) =>
            s.key.like('$threadStatePrefix$conversationId:%') |
            s.key.like('${threadDraftPrefix(conversationId)}%') |
            s.key.like('${draftMentionsKey(conversationId)}:%') |
            s.key.equals('$pendingThreadReadPrefix$conversationId'),
      ))
      .go();
}

/// An own thread reply was written on THIS device (the sender's copy never
/// passes the inbox): the thread counts it, takes its activity time and
/// this identity now participates. Runs in the caller's transaction.
Future<void> applyOwnThreadReply(AppDatabase db, Message message) async {
  final root = message.threadRootId;
  if (root == null || message.type == threadEventMessageType) return;
  final row = await ensureThreadRow(
    db,
    message.conversationId,
    root,
    createdAt: message.createdAt,
    // Our own reply is not an unknown root from a stranger.
    start: true,
  );
  if (row == null) return;
  final last = row.lastActivityAt;
  await (db.update(db.threads)..where(
        (t) =>
            t.conversationId.equals(message.conversationId) &
            t.rootId.equals(root),
      ))
      .write(
        ThreadsCompanion(
          participating: const Value(true),
          lastActivityAt: Value(
            last == null || message.createdAt.isAfter(last)
                ? message.createdAt
                : last,
          ),
        ),
      );
  await recountThreadReplies(db, message.conversationId, root);
  await recountThreadUnread(db, message.conversationId);
}
