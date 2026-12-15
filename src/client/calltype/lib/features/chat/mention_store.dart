import 'dart:convert';

import 'package:calltype_core/messaging/agent_payload.dart' show parseMentions;
import 'package:calltype_core/messaging/mentions.dart';
import 'package:calltype_core/search/message_search.dart'
    show structuredMentionKeyPrefix;
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

/// The structured mentions of stored messages (spec
/// 2026-12-15-mentions-and-channel-members section 3): whom a message
/// mentions and what its sender wrote after `@` for each of them. The chat
/// draws the chips from it with the viewer's own names.
///
/// WHY `backup_state` rows and not a `messages` column: no `schemaVersion`
/// bump, so the database stays readable by the previous app version (a
/// rollback) and cannot collide with unmerged schema changes. One row per
/// message that mentions somebody, keyed
/// `mention:<conversationId>:<messageId>`, so a chat loads all of its rows
/// with one primary-key range read.
const mentionKeyPrefix = structuredMentionKeyPrefix;

/// Top-level key of the backup / history-transfer JSON: a list of
/// `{conversationId, messageId, m: [ids], t?: [{id, token}]}`.
const mentionsBackupKey = 'messageMentions';

String mentionKey(String conversationId, String messageId) =>
    '$mentionKeyPrefix${conversationId.toLowerCase()}:$messageId';

/// The mentions of one message.
class MessageMentions {
  const MessageMentions({required this.ids, this.tokens = const []});

  /// Reads the `mentions` and `mentionTokens` keys of a message payload;
  /// null when it mentions nobody. Never throws (wire input).
  static MessageMentions? fromPayload(Map<String, dynamic> payload) {
    final ids = parseMentions(payload['mentions']);
    if (ids.isEmpty) return null;
    return MessageMentions(
      ids: ids,
      tokens: parseMentionTokens(payload[mentionTokensKey], mentions: ids),
    );
  }

  /// A stored row, or a `mentions` entry of a backup; null for anything
  /// malformed (a bad row costs the chips of one message, never more).
  static MessageMentions? tryDecode(Object? json) {
    try {
      final map = json is String ? jsonDecode(json) : json;
      if (map is! Map) return null;
      return fromPayload({'mentions': map['m'], mentionTokensKey: map['t']});
    } on FormatException {
      return null;
    }
  }

  /// Identity ids, lower-case.
  final List<String> ids;
  final List<MentionToken> tokens;

  Map<String, dynamic> toJson() => {
    'm': ids,
    if (tokens.isNotEmpty) 't': encodeMentionTokens(tokens),
  };

  /// The payload keys of a message that carries these mentions.
  Map<String, Object?> toPayload() => {
    'mentions': ids,
    if (tokens.isNotEmpty) mentionTokensKey: encodeMentionTokens(tokens),
  };

  @override
  bool operator ==(Object other) =>
      other is MessageMentions &&
      jsonEncode(other.toJson()) == jsonEncode(toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// Stores (or, for null, removes) the mentions of [messageId].
Future<void> writeMentions(
  AppDatabase db,
  String conversationId,
  String messageId,
  MessageMentions? mentions,
) async {
  final key = mentionKey(conversationId, messageId);
  if (mentions == null || mentions.ids.isEmpty) {
    await (db.delete(db.backupState)..where((s) => s.key.equals(key))).go();
    return;
  }
  await db
      .into(db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: key,
          value: jsonEncode(mentions.toJson()),
        ),
      );
}

Future<MessageMentions?> readMentions(
  AppDatabase db,
  String conversationId,
  String messageId,
) async {
  final row =
      await (db.select(db.backupState)
            ..where((s) => s.key.equals(mentionKey(conversationId, messageId))))
          .getSingleOrNull();
  return row == null ? null : MessageMentions.tryDecode(row.value);
}

SimpleSelectStatement<$BackupStateTable, BackupStateData> _range(
  AppDatabase db,
  String? conversationId,
) {
  final from = conversationId == null
      ? mentionKeyPrefix
      : '$mentionKeyPrefix${conversationId.toLowerCase()}:';
  // `;` is the character after `:`, so the range is exactly the prefix.
  final to = '${from.substring(0, from.length - 1)};';
  return db.select(db.backupState)..where(
    (s) => s.key.isBiggerOrEqualValue(from) & s.key.isSmallerThanValue(to),
  );
}

Map<String, MessageMentions> _byMessage(List<BackupStateData> rows) {
  final result = <String, MessageMentions>{};
  for (final row in rows) {
    final mentions = MessageMentions.tryDecode(row.value);
    if (mentions == null) continue;
    // The conversation id (a GUID) holds no colon; a message id might.
    final split = row.key.indexOf(':', mentionKeyPrefix.length);
    if (split < 0) continue;
    result[row.key.substring(split + 1)] = mentions;
  }
  return result;
}

/// Message id -> mentions for every message of [conversationId] that has
/// some, kept current.
Stream<Map<String, MessageMentions>> watchMentions(
  AppDatabase db,
  String conversationId,
) => _range(db, conversationId).watch().map(_byMessage);

/// Every stored row as `(conversationId, messageId, mentions)`, for the
/// backup and for the `has:mention` search filter.
Future<
  List<({String conversationId, String messageId, MessageMentions mentions})>
>
allMentions(AppDatabase db) async {
  final result =
      <({String conversationId, String messageId, MessageMentions mentions})>[];
  for (final row in await _range(db, null).get()) {
    final mentions = MessageMentions.tryDecode(row.value);
    final split = row.key.indexOf(':', mentionKeyPrefix.length);
    if (mentions == null || split < 0) continue;
    result.add((
      conversationId: row.key.substring(mentionKeyPrefix.length, split),
      messageId: row.key.substring(split + 1),
      mentions: mentions,
    ));
  }
  return result;
}

/// Restores the [mentionsBackupKey] section [raw] of a backup: only for
/// conversations of that archive, a malformed entry is skipped (never a
/// failed restore), a row this device already has stays.
Future<void> importMentionsBackup(
  AppDatabase db,
  Object? raw, {
  required Set<String> conversationIds,
}) async {
  if (raw is! List) return;
  final known = {for (final id in conversationIds) id.toLowerCase()};
  final rows = <BackupStateCompanion>[];
  for (final entry in raw) {
    if (entry is! Map) continue;
    final conversationId = entry['conversationId'];
    final messageId = entry['messageId'];
    if (conversationId is! String ||
        messageId is! String ||
        messageId.isEmpty ||
        !known.contains(conversationId.toLowerCase())) {
      continue;
    }
    final mentions = MessageMentions.tryDecode(entry);
    if (mentions == null) continue;
    rows.add(
      BackupStateCompanion.insert(
        key: mentionKey(conversationId, messageId),
        value: jsonEncode(mentions.toJson()),
      ),
    );
  }
  await db.batch(
    (batch) =>
        batch.insertAll(db.backupState, rows, mode: InsertMode.insertOrIgnore),
  );
}

/// Removes the rows of [messageIds] of [conversationId].
Future<void> deleteMentions(
  AppDatabase db,
  String conversationId,
  Iterable<String> messageIds,
) =>
    (db.delete(db.backupState)..where(
          (s) => s.key.isIn([
            for (final id in messageIds) mentionKey(conversationId, id),
          ]),
        ))
        .go();
