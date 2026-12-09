// ---------------------------------------------------------------------------
// thread_backup.dart - the `threads` section of the backup file and of the
// history transfer between own devices (arch-threads.md section 3)
// ---------------------------------------------------------------------------
// Rules, and why:
// - Additive only: the frozen 1.0.0 importer ignores the unknown top-level
//   key and the unknown `thread` key of a message, and a thread event is
//   exported as `type: text` with its readable body, so an old app restores
//   the file with every thread message as a plain message.
// - Lenient import: a bad thread row is skipped, never a failed restore.
// - Merge, not overwrite: a row already on this device keeps its local
//   settings (notify) and the event logs are united; the registers are then
//   recomputed from the union, so the result is the row with the greater
//   register keys whatever the order of restore and live events.
// - Unread counts are not exported (a restore starts read, like the
//   conversations' unread counts).
// ---------------------------------------------------------------------------

import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

import 'thread_log.dart';
import 'thread_notifications.dart';
import 'thread_store.dart';

/// Top-level key of the section.
const threadsBackupKey = 'threads';

/// The section, for the kept conversations (read in the caller's
/// transaction).
Future<List<Map<String, Object?>>> threadBackupSection(
  AppDatabase db,
  bool Function(String conversationId) kept,
) async {
  final rows = await db.select(db.threads).get();
  return [
    for (final t in rows)
      if (kept(t.conversationId))
        {
          'conversationId': t.conversationId,
          'rootId': t.rootId,
          'title': t.title,
          'createdBy': t.createdBy,
          'createdAt': t.createdAt.toUtc().toIso8601String(),
          'provisional': t.provisional,
          'notify': t.notify,
          'participating': t.participating,
          'lastActivityAt': t.lastActivityAt?.toUtc().toIso8601String(),
          'readUpTo': t.readUpTo,
          'log': (await loadThreadLog(
            db,
            t.conversationId,
            t.rootId,
          )).toJsonMap(),
        },
  ];
}

/// The `thread` key of one backed-up message (section 3: `{v, root,
/// event?, title?, seq?}`), null for a main-timeline message. An event row
/// whose event is no longer in its thread's log is exported as a plain
/// thread message.
Future<Map<String, Object?>?> threadKeyOfMessage(
  AppDatabase db,
  Message m,
  Map<String, ThreadLog> logs,
) async {
  final root = m.threadRootId;
  if (root == null) return null;
  if (m.type == threadEventMessageType) {
    final log = logs['${m.conversationId}:$root'] ??= await loadThreadLog(
      db,
      m.conversationId,
      root,
    );
    for (final e in log.events) {
      if (e.id == m.id) {
        return ThreadRef(
          root: root,
          event: e.event,
          title: e.title,
          seq: e.seq,
        ).toJson();
      }
    }
  }
  return ThreadRef(root: root).toJson();
}

/// Restores the section after the messages were written, in the caller's
/// transaction. Also gives every restored thread message a thread row, so
/// no restored reply is invisible (a file whose `threads` section did not
/// survive still shows its threads, as implicit ones).
Future<void> importThreadBackup(
  AppDatabase db,
  Object? section, {
  required Set<String> conversationIds,
}) async {
  final touched = <String>{};
  if (section is List) {
    for (final raw in section) {
      if (raw is! Map) continue;
      final conversationId = raw['conversationId'];
      final root = raw['rootId'];
      final createdAt = raw['createdAt'] is String
          ? DateTime.tryParse(raw['createdAt'] as String)
          : null;
      if (conversationId is! String ||
          !conversationIds.contains(conversationId) ||
          root is! String ||
          root.isEmpty ||
          root.length > maxThreadRootLength ||
          createdAt == null) {
        continue;
      }
      final title = raw['title'] is String ? raw['title'] as String : '';
      final existing = await threadRow(db, conversationId, root);
      if (existing == null) {
        final last = raw['lastActivityAt'] is String
            ? DateTime.tryParse(raw['lastActivityAt'] as String)
            : null;
        await db
            .into(db.threads)
            .insert(
              ThreadsCompanion.insert(
                conversationId: conversationId,
                rootId: root,
                title: Value(
                  title.length > maxThreadTitleLength
                      ? title.substring(0, maxThreadTitleLength)
                      : title,
                ),
                createdAt: createdAt,
                provisional: Value(raw['provisional'] == true),
                notify: Value(
                  ThreadNotifyMode.parse(raw['notify'] as String?).wire,
                ),
                participating: Value(raw['participating'] == true),
                lastActivityAt: Value(last),
                readUpTo: Value(
                  raw['readUpTo'] is int ? raw['readUpTo'] as int : 0,
                ),
              ),
            );
      } else if (raw['participating'] == true && !existing.participating) {
        // Same identity on both sides: participation only grows.
        await (db.update(db.threads)..where(
              (t) =>
                  t.conversationId.equals(conversationId) &
                  t.rootId.equals(root),
            ))
            .write(const ThreadsCompanion(participating: Value(true)));
      }
      touched.add(conversationId);
      final log = await loadThreadLog(db, conversationId, root);
      final rawLog = raw['log'];
      if (rawLog is Map) log.merge(ThreadLog.fromJson(rawLog));
      await saveThreadLog(db, conversationId, root, log);
      await materializeThread(
        db,
        conversationId,
        root,
        log: log,
        selfIdentityId: null,
      );
    }
  }
  // Every restored thread message belongs to a row.
  final roots =
      await (db.selectOnly(db.messages, distinct: true)
            ..addColumns([db.messages.conversationId, db.messages.threadRootId])
            ..where(db.messages.threadRootId.isNotNull()))
          .map(
            (r) => (
              r.read(db.messages.conversationId)!,
              r.read(db.messages.threadRootId)!,
            ),
          )
          .get();
  for (final (conversationId, root) in roots) {
    if (!conversationIds.contains(conversationId)) continue;
    touched.add(conversationId);
    await ensureThreadRow(
      db,
      conversationId,
      root,
      createdAt: DateTime.now(),
      // Restored history is not an unknown root from a stranger.
      start: true,
    );
    await recountThreadReplies(db, conversationId, root);
  }
  for (final conversationId in touched) {
    await recountThreadUnread(db, conversationId);
  }
}

/// A backed-up message's `thread` key, read leniently: the root and, for a
/// `text` row carrying an event, the event (the row becomes a
/// `thread-event` line). Null = a main-timeline message.
ThreadRef? threadOfBackupMessage(Map<String, dynamic> m) =>
    parseThreadRef(m[threadKey]);
