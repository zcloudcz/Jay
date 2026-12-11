// ---------------------------------------------------------------------------
// thread_outbox.dart - the sender side of threads (arch-threads.md sections
// 1, 2 and 4): own event rows, the `thread` key of an outgoing payload and
// the loud set of a split fan-out
// ---------------------------------------------------------------------------

import 'package:calltype_core/messaging/agent_payload.dart' show parseMentions;
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';
import 'dart:convert';

import 'thread_log.dart';
import 'thread_store.dart';

const _uuid = Uuid();

/// Longest root quote an own thread message carries in `replyTo.preview`
/// (the inbox keeps 140 characters of it).
const _maxRootPreview = 140;

/// Writes an own thread event: the `thread-event` row (status `sending`,
/// sent by MessageSender like any message), its `thread` object in
/// `extra:<id>` for the payload, and the event in the thread's log, applied
/// at once like a receiver would (section 2: own copies follow the same
/// rules). Returns the message id. Runs in the caller's transaction.
///
/// [admin]: this identity is a group admin (decides rename / archive
/// authority exactly like the receivers record it).
Future<String> insertOwnThreadEvent(
  AppDatabase db, {
  required String conversationId,
  required String root,
  required ThreadEvent event,
  required String selfIdentityId,
  required String language,
  String? title,
  bool admin = false,
  DateTime? createdAt,
  String? id,
}) async {
  final messageId = id ?? _uuid.v4();
  final now = createdAt ?? DateTime.now();
  final log = await loadThreadLog(db, conversationId, root);
  final seq = event == ThreadEvent.start
      ? threadStartSeq
      : computeThreadRegisters(log).nextSeq;
  final ref = ThreadRef(
    root: root,
    event: event,
    title: event.hasTitle ? title!.trim() : null,
    seq: seq,
  );
  // Throws ArgumentError for a value receivers would ignore.
  final json = ref.toJson();
  final body = threadEventFallback(event, ref.title, language: language);
  final row = await ensureThreadRow(
    db,
    conversationId,
    root,
    createdAt: now,
    start: true,
  );
  if (row == null) throw StateError('thread row missing');
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: messageId,
          conversationId: conversationId,
          senderId: selfIdentityId,
          body: Value(body),
          type: const Value(threadEventMessageType),
          status: const Value('sending'),
          createdAt: now,
          threadRootId: Value(root),
        ),
      );
  await db
      .into(db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: 'extra:$messageId',
          value: jsonEncode({threadKey: json}),
        ),
      );
  log.add(
    ThreadEventRecord(
      id: messageId,
      senderId: selfIdentityId.toLowerCase(),
      event: event,
      title: ref.title,
      seq: seq,
      admin: admin,
      createdAt: now.millisecondsSinceEpoch,
      body: body,
    ),
  );
  await saveThreadLog(db, conversationId, root, log);
  await materializeThread(
    db,
    conversationId,
    root,
    log: log,
    selfIdentityId: selfIdentityId,
  );
  return messageId;
}

/// The thread keys an outgoing message adds to its payload (section 1):
/// `thread` and, when the row quotes nothing, `replyTo` = the root, so an
/// old app shows the reply with a quote of the root. Empty for a
/// main-timeline message. An event row's `thread` object is already in its
/// `extra:` keys (written by [insertOwnThreadEvent]).
Future<Map<String, Object?>> threadPayloadKeys(
  AppDatabase db,
  Message message, {
  required Map<String, dynamic> extra,
}) async {
  final root = message.threadRootId;
  if (root == null) return const {};
  final keys = <String, Object?>{};
  if (!extra.containsKey(threadKey) && message.type != threadEventMessageType) {
    keys[threadKey] = ThreadRef(root: root).toJson();
  }
  if (message.replyToId == null) {
    // Scoped to this conversation: a root id is advertised by any group
    // member, and a lookup by id alone would copy a FOREIGN message's text
    // and sender into this group's payload.
    final rootRow =
        await (db.select(db.messages)..where(
              (m) =>
                  m.id.equals(root) &
                  m.conversationId.equals(message.conversationId),
            ))
            .getSingleOrNull();
    final thread = await threadRow(db, message.conversationId, root);
    final text = rootRow != null && rootRow.type == 'text' && !rootRow.deleted
        ? (rootRow.body ?? '')
        : (thread?.title ?? '');
    keys['replyTo'] = {
      'id': root,
      'senderId': rootRow?.senderId ?? thread?.createdBy ?? '',
      'preview': text.length > _maxRootPreview
          ? text.substring(0, _maxRootPreview)
          : text,
    };
  }
  return keys;
}

/// Identities whose devices get the LOUD leg of a thread message (section
/// 4): the participants this device knows (root author, creator, everybody
/// who posted a non-event message, everybody mentioned in a thread
/// message) plus the mentions of this message. Never our own identity.
/// Empty for a thread event (sent silent to everybody).
Future<List<String>> threadLoudIdentities(
  AppDatabase db,
  Message message, {
  required String selfIdentityId,
  Object? mentions,
}) async {
  final root = message.threadRootId;
  if (root == null || message.type == threadEventMessageType) return const [];
  final conversationId = message.conversationId;
  final log = await loadThreadLog(db, conversationId, root);
  final thread = await threadRow(db, conversationId, root);
  final rootRow =
      await (db.select(db.messages)..where(
            (m) => m.id.equals(root) & m.conversationId.equals(conversationId),
          ))
          .getSingleOrNull();
  final posters =
      await (db.selectOnly(db.messages, distinct: true)
            ..addColumns([db.messages.senderId])
            ..where(
              db.messages.conversationId.equals(conversationId) &
                  db.messages.threadRootId.equals(root) &
                  db.messages.type.equals(threadEventMessageType).not(),
            ))
          .map((r) => r.read(db.messages.senderId)!)
          .get();
  final self = selfIdentityId.toLowerCase();
  return {
    if (rootRow != null && rootRow.conversationId == conversationId)
      rootRow.senderId.toLowerCase(),
    ?thread?.createdBy?.toLowerCase(),
    for (final p in posters) p.toLowerCase(),
    ...log.mentioned,
    for (final m in parseMentions(mentions)) m.toLowerCase(),
  }.where((id) => id.isNotEmpty && id != self).toList()..sort();
}
