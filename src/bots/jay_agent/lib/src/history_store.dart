// ---------------------------------------------------------------------------
// history_store.dart - the agent's opt-in encrypted message history
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md section 4.
//
// `messages.list` and `search.query` need stored messages; the bot runtime
// keeps none. With `AGENT_HISTORY=on` decrypted messages are kept HERE, in a
// separate encrypted store, never in the plaintext SQLite next to the bot
// store:
// - `state/history/<chunk>.store`: one EncryptedFileStore per conversation
//   and month; the chunk name is an HMAC of both, so the file names do not
//   show which conversations exist;
// - `state/history/index.store`: chunk -> (conversation, month), encrypted;
// - key = HMAC-SHA256(storeKey, "jay-agent-history-v1"): a copy of the
//   history alone is unreadable without the bot store key (AC-G7).
// Never stored: sensitive form answers (no form answer at all), control
// messages, `ask` excerpts and business conversations ([add] refuses them).
// Search runs the calltype_core matcher over this store through the
// [MessageSource] interface, exactly like the app over drift.
// ---------------------------------------------------------------------------

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart' show EncryptedFileStore;
import 'package:calltype_core/search/message_search.dart';
import 'package:crypto/crypto.dart' show Hmac, sha256;

/// One stored message.
class HistoryRecord {
  HistoryRecord({
    required this.messageId,
    required String conversation,
    required this.senderId,
    required this.createdAt,
    required this.kind,
    this.type = 'text',
    this.text,
    this.body,
    this.threadRoot,
    this.senderHandle,
    this.senderName,
    this.senderIsBot = false,
    this.replyTo,
    this.mentions = const [],
    this.file,
    this.edited = false,
    this.deleted = false,
    this.hasActions = false,
  }) : conversation = conversation.toLowerCase();

  final String messageId;
  final String conversation;
  final String senderId;
  final DateTime createdAt;

  /// `text`, `file`, `poll`, `form`, `system` (the Message `kind`).
  final String kind;

  /// The search type (`text`, `poll`, `media`) the matcher filters on.
  final String type;
  String? text;

  /// The raw body the matcher reads for [type] (poll JSON, media JSON
  /// including the media key for `messages.fetchFile`).
  final String? body;
  final String? threadRoot;
  final String? senderHandle;
  final String? senderName;
  final bool senderIsBot;
  final String? replyTo;
  final List<String> mentions;

  /// `{name, size, mime}` of an attachment.
  final Map<String, Object?>? file;
  bool edited;
  bool deleted;
  final bool hasActions;

  Map<String, Object?> toJson() => {
    'id': messageId,
    'c': conversation,
    's': senderId,
    'at': createdAt.toUtc().millisecondsSinceEpoch,
    'k': kind,
    't': type,
    'text': ?text,
    'body': ?body,
    'root': ?threadRoot,
    'sh': ?senderHandle,
    'sn': ?senderName,
    if (senderIsBot) 'sb': true,
    'reply': ?replyTo,
    if (mentions.isNotEmpty) 'm': mentions,
    'file': ?file,
    if (edited) 'e': true,
    if (deleted) 'd': true,
    if (hasActions) 'a': true,
  };

  static HistoryRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      return HistoryRecord(
        messageId: raw['id'] as String,
        conversation: raw['c'] as String,
        senderId: raw['s'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          raw['at'] as int,
          isUtc: true,
        ),
        kind: raw['k'] as String,
        type: raw['t'] as String? ?? 'text',
        text: raw['text'] as String?,
        body: raw['body'] as String?,
        threadRoot: raw['root'] as String?,
        senderHandle: raw['sh'] as String?,
        senderName: raw['sn'] as String?,
        senderIsBot: raw['sb'] == true,
        replyTo: raw['reply'] as String?,
        mentions: [for (final m in raw['m'] as List? ?? const []) m as String],
        file: (raw['file'] as Map?)?.cast<String, Object?>(),
        edited: raw['e'] == true,
        deleted: raw['d'] == true,
        hasActions: raw['a'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  SearchRow toRow() => SearchRow(
    id: messageId,
    conversationId: conversation,
    senderId: senderId,
    type: type,
    body: type == 'text' ? text : body,
    createdAt: createdAt,
    threadRootId: threadRoot,
    deleted: deleted,
    hasActions: hasActions,
  );
}

/// Why [HistoryStore.add] keeps nothing.
enum HistoryExclusion { control, formAnswer, ask, business, sensitiveForm }

class HistoryStore implements MessageSource {
  HistoryStore._(this._dir, this._key, this._index, this.retentionDays);

  final Directory _dir;
  final Uint8List _key;
  final EncryptedFileStore _index;
  final int retentionDays;

  /// Open chunks, by name. The FUTURE is kept, not the store: two
  /// concurrent first uses of a chunk share one open instead of each
  /// opening its own EncryptedFileStore on the same file (the later write
  /// would silently replace the earlier one's records).
  final _chunks = <String, Future<EncryptedFileStore>>{};

  /// Tail of the index lock: the chunk index is a read-modify-write of one
  /// value, so registration and pruning run one at a time.
  Future<void> _indexTail = Future.value();

  Future<T> _indexLocked<T>(Future<T> Function() f) {
    final result = _indexTail.then((_) => f());
    _indexTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Opens (or creates) the history under [dir] with the key derived from
  /// [storeKey] (the 32-byte BOT_STORE_KEY).
  static Future<HistoryStore> open(
    String dir,
    Uint8List storeKey, {
    int retentionDays = 30,
    DateTime? now,
  }) async {
    final key = deriveHistoryKey(storeKey);
    final d = Directory(dir);
    await d.create(recursive: true);
    final index = await EncryptedFileStore.open('$dir/index.store', key);
    final store = HistoryStore._(d, key, index, retentionDays);
    await store.prune(now: now);
    return store;
  }

  /// HMAC-SHA256(storeKey, "jay-agent-history-v1").
  static Uint8List deriveHistoryKey(Uint8List storeKey) => Uint8List.fromList(
    Hmac(sha256, storeKey).convert(utf8.encode('jay-agent-history-v1')).bytes,
  );

  static String _month(DateTime t) {
    final u = t.toUtc();
    return '${u.year}-${u.month.toString().padLeft(2, '0')}';
  }

  String _chunkName(String conversation, String month) => Hmac(sha256, _key)
      .convert(utf8.encode('chunk|$conversation|$month'))
      .toString()
      .substring(0, 32);

  Future<EncryptedFileStore> _chunk(String name) {
    final opening = _chunks[name];
    if (opening != null) return opening;
    final f = EncryptedFileStore.open('${_dir.path}/$name.store', _key);
    _chunks[name] = f;
    // A failed open is not cached; the next use tries again.
    f.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_chunks[name], f)) _chunks.remove(name);
      },
    );
    return f;
  }

  /// Chunks with their conversation and month, from the index.
  Future<List<({String name, String conversation, String month})>>
  _allChunks() async {
    final raw = await _index.read('chunks');
    if (raw == null) return [];
    return [
      for (final e in (jsonDecode(raw) as Map).entries)
        (
          name: e.key as String,
          conversation: (e.value as Map)['c'] as String,
          month: (e.value as Map)['m'] as String,
        ),
    ];
  }

  Future<void> _writeIndex(
    List<({String name, String conversation, String month})> chunks,
  ) => _index.write(
    'chunks',
    jsonEncode({
      for (final c in chunks) c.name: {'c': c.conversation, 'm': c.month},
    }),
  );

  /// Why [type] / the flags exclude a message, or null when it is kept.
  static HistoryExclusion? exclusionOf({
    required String messageType,
    bool ask = false,
    bool business = false,
    bool sensitiveForm = false,
  }) {
    if (business) return HistoryExclusion.business;
    if (ask) return HistoryExclusion.ask;
    if (sensitiveForm) return HistoryExclusion.sensitiveForm;
    if (messageType == 'form-response') return HistoryExclusion.formAnswer;
    const kept = {'text', 'poll', 'media', 'file', 'form'};
    if (!kept.contains(messageType)) return HistoryExclusion.control;
    return null;
  }

  /// Stores [record] unless [exclusionOf] refuses it. Returns whether it was
  /// stored.
  Future<bool> add(
    HistoryRecord record, {
    String messageType = 'text',
    bool ask = false,
    bool business = false,
    bool sensitiveForm = false,
  }) async {
    if (exclusionOf(
          messageType: messageType,
          ask: ask,
          business: business,
          sensitiveForm: sensitiveForm,
        ) !=
        null) {
      return false;
    }
    final month = _month(record.createdAt);
    final name = _chunkName(record.conversation, month);
    await _indexLocked(() async {
      final chunks = await _allChunks();
      if (!chunks.any((c) => c.name == name)) {
        chunks.add((
          name: name,
          conversation: record.conversation,
          month: month,
        ));
        await _writeIndex(chunks);
      }
    });
    final chunk = await _chunk(name);
    await chunk.write(record.messageId, jsonEncode(record.toJson()));
    return true;
  }

  /// Applies an edit or delete to a stored message (no-op when unknown).
  Future<void> update(String messageId, {String? text, bool? deleted}) async {
    for (final c in await _allChunks()) {
      final chunk = await _chunk(c.name);
      final raw = await chunk.read(messageId);
      if (raw == null) continue;
      final r = HistoryRecord.fromJson(jsonDecode(raw));
      if (r == null) return;
      if (text != null) {
        r.text = text;
        r.edited = true;
      }
      if (deleted == true) {
        r.deleted = true;
        r.text = null;
      }
      await chunk.write(messageId, jsonEncode(r.toJson()));
      return;
    }
  }

  /// Every record of [conversations] (null = all), any order.
  Future<List<HistoryRecord>> _records(Set<String>? conversations) async {
    final out = <HistoryRecord>[];
    for (final c in await _allChunks()) {
      if (conversations != null && !conversations.contains(c.conversation)) {
        continue;
      }
      final chunk = await _chunk(c.name);
      for (final key in await _keys(chunk)) {
        final raw = await chunk.read(key);
        final r = raw == null ? null : HistoryRecord.fromJson(jsonDecode(raw));
        if (r != null) out.add(r);
      }
    }
    return out;
  }

  // EncryptedFileStore has no key listing; every chunk keeps its own list.
  Future<List<String>> _keys(EncryptedFileStore chunk) async =>
      chunk.keys.where((k) => !k.startsWith('_')).toList();

  static int _newestFirst(HistoryRecord a, HistoryRecord b) {
    final c = b.createdAt.compareTo(a.createdAt);
    return c != 0 ? c : b.messageId.compareTo(a.messageId);
  }

  /// `messages.list`: newest first, [before] = a message id to page from.
  Future<({List<HistoryRecord> messages, String? next})> list(
    String conversation, {
    String? threadRoot,
    String? before,
    int limit = 50,
  }) async {
    final all = (await _records({conversation.toLowerCase()}))
      ..retainWhere(
        (r) =>
            threadRoot == null ||
            r.threadRoot == threadRoot ||
            r.messageId == threadRoot,
      )
      ..sort(_newestFirst);
    var start = 0;
    if (before != null) {
      final i = all.indexWhere((r) => r.messageId == before);
      start = i < 0 ? all.length : i + 1;
    }
    final page = all.skip(start).take(limit).toList();
    final more = start + page.length < all.length;
    return (messages: page, next: more ? page.last.messageId : null);
  }

  /// Conversations with stored messages.
  Future<Set<String>> conversations() async => {
    for (final c in await _allChunks()) c.conversation,
  };

  /// Senders of stored messages (search `from:`).
  Future<List<SearchPerson>> people() async {
    final out = <String, SearchPerson>{};
    for (final r in await _records(null)) {
      out[r.senderId] = SearchPerson(
        id: r.senderId,
        handle: r.senderHandle,
        name: r.senderName,
        isBot: r.senderIsBot,
      );
    }
    return out.values.toList();
  }

  /// The record [messageId], or null.
  Future<HistoryRecord?> get(String messageId) async {
    for (final c in await _allChunks()) {
      final raw = await (await _chunk(c.name)).read(messageId);
      if (raw != null) return HistoryRecord.fromJson(jsonDecode(raw));
    }
    return null;
  }

  @override
  Future<List<SearchRow>> page(
    SearchPreFilter filter, {
    required int offset,
    required int limit,
  }) async {
    final rows = (await _records(filter.conversationIds))
      ..retainWhere((r) {
        if (r.deleted) return false;
        if (!filter.types.contains(r.type)) return false;
        if (filter.excludeConversationIds.contains(r.conversation)) {
          return false;
        }
        final senders = filter.senderIds;
        if (senders != null && !senders.contains(r.senderId)) return false;
        final notBefore = filter.notBefore;
        if (notBefore != null && r.createdAt.isBefore(notBefore)) return false;
        final before = filter.before;
        if (before != null && !r.createdAt.isBefore(before)) return false;
        if (filter.threadOnly && r.threadRoot == null) return false;
        final root = filter.threadRootId;
        if (root != null && r.threadRoot != root && r.messageId != root) {
          return false;
        }
        return true;
      })
      ..sort(_newestFirst);
    return [for (final r in rows.skip(offset).take(limit)) r.toRow()];
  }

  @override
  Future<List<SearchRow>> byIds(Iterable<String> ids) async {
    final want = ids.toSet();
    return [
      for (final r in await _records(null))
        if (want.contains(r.messageId)) r.toRow(),
    ];
  }

  /// Drops months and messages older than [retentionDays] (at start and
  /// daily, section 4).
  Future<void> prune({DateTime? now}) => _indexLocked(() => _prune(now: now));

  Future<void> _prune({DateTime? now}) async {
    final cutoff = (now ?? DateTime.now()).toUtc().subtract(
      Duration(days: retentionDays),
    );
    final chunks = await _allChunks();
    final keep = <({String name, String conversation, String month})>[];
    for (final c in chunks) {
      final parts = c.month.split('-');
      final monthEnd = DateTime.utc(
        int.parse(parts[0]),
        int.parse(parts[1]) + 1,
      );
      if (monthEnd.isBefore(cutoff)) {
        _chunks.remove(c.name);
        final f = File('${_dir.path}/${c.name}.store');
        if (await f.exists()) await f.delete();
        continue;
      }
      final chunk = await _chunk(c.name);
      for (final key in await _keys(chunk)) {
        final raw = await chunk.read(key);
        final r = raw == null ? null : HistoryRecord.fromJson(jsonDecode(raw));
        if (r == null || r.createdAt.isBefore(cutoff)) await chunk.delete(key);
      }
      keep.add(c);
    }
    if (keep.length != chunks.length) await _writeIndex(keep);
  }
}
