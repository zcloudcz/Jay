// ---------------------------------------------------------------------------
// message_search.dart - the local search matcher (moved from the app)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md section 2.2. Decision D19: keep the
// Dart scan and add SQL pre-filters.
//
// WHY a scan in Dart instead of SQL `LIKE` or FTS5 (unchanged from the app
// version): `LIKE` folds case for ASCII only and a leading `%` cannot use an
// index anyway, and FTS5 would need a migration, triggers for edit / delete
// and a web sqlite build that has it. The filters of the grammar narrow the
// scanned rows in SQL first (conversation, sender, date range, thread,
// type), so a filtered search scans far fewer rows.
//
// WHY [MessageSource]: the app reads drift, the agent CLI an encrypted file
// store (arch-agent-api.md section 4). Both run this exact matcher, so a
// sensitive form row or a business chat can never leak through one of them
// only.
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'package:calltype_protocol/media/media_info.dart';
import 'package:calltype_protocol/messaging/form.dart';
import 'package:calltype_protocol/messaging/poll.dart';
import 'package:drift/drift.dart';

import '../messaging/mentions.dart';
import '../spaces/lost_channels.dart';
import '../storage/database.dart';
import 'search_query.dart';

/// One stored message as the matcher sees it.
class SearchRow {
  const SearchRow({
    required this.id,
    required this.conversationId,
    required this.senderId,
    required this.type,
    required this.body,
    required this.createdAt,
    this.threadRootId,
    this.deleted = false,
    this.hasActions = false,
  });

  final String id;
  final String conversationId;

  /// Sender identity id.
  final String senderId;
  final String type;
  final String? body;
  final DateTime createdAt;
  final String? threadRootId;
  final bool deleted;

  /// The message carries bot buttons (`has:button`).
  final bool hasActions;
}

/// The cheap part of a query, applied by the [MessageSource] (SQL in the
/// app). Null sets mean "no restriction".
class SearchPreFilter {
  const SearchPreFilter({
    required this.types,
    this.conversationIds,
    this.excludeConversationIds = const {},
    this.senderIds,
    this.notBefore,
    this.before,
    this.threadOnly = false,
    this.threadRootId,
  });

  /// Message types to read; never empty (an empty set is answered by the
  /// matcher without asking the source).
  final Set<String> types;
  final Set<String>? conversationIds;
  final Set<String> excludeConversationIds;
  final Set<String>? senderIds;

  /// `createdAt >= notBefore`.
  final DateTime? notBefore;

  /// `createdAt < before`.
  final DateTime? before;

  /// Only rows with a thread root.
  final bool threadOnly;

  /// Only the root [threadRootId] and its replies.
  final String? threadRootId;
}

/// Where the matcher reads messages from: newest first (`createdAt` desc,
/// then insertion order desc), never deleted rows.
abstract interface class MessageSource {
  Future<List<SearchRow>> page(
    SearchPreFilter filter, {
    required int offset,
    required int limit,
  });

  /// The rows with these ids as they are NOW (deleted ones included, with
  /// [SearchRow.deleted] set); the `ask:` send-time pass re-checks with it.
  Future<List<SearchRow>> byIds(Iterable<String> ids);
}

/// [MessageSource] over the app's drift database.
class DriftMessageSource implements MessageSource {
  DriftMessageSource(this._db);

  final AppDatabase _db;

  @override
  Future<List<SearchRow>> page(
    SearchPreFilter filter, {
    required int offset,
    required int limit,
  }) async {
    final q = _db.select(_db.messages)
      ..where((m) => m.type.isIn(filter.types))
      ..where((m) => m.deleted.equals(false))
      ..orderBy([
        (m) => OrderingTerm.desc(m.createdAt),
        (m) => OrderingTerm.desc(m.rowId),
      ])
      ..limit(limit, offset: offset);
    final convs = filter.conversationIds;
    if (convs != null) q.where((m) => m.conversationId.isIn(convs));
    if (filter.excludeConversationIds.isNotEmpty) {
      q.where((m) => m.conversationId.isNotIn(filter.excludeConversationIds));
    }
    final senders = filter.senderIds;
    if (senders != null) q.where((m) => m.senderId.isIn(senders));
    final notBefore = filter.notBefore;
    if (notBefore != null) {
      q.where((m) => m.createdAt.isBiggerOrEqualValue(notBefore));
    }
    final before = filter.before;
    if (before != null) q.where((m) => m.createdAt.isSmallerThanValue(before));
    if (filter.threadOnly) q.where((m) => m.threadRootId.isNotNull());
    final root = filter.threadRootId;
    if (root != null) {
      q.where((m) => m.threadRootId.equals(root) | m.id.equals(root));
    }
    return [for (final m in await q.get()) _row(m)];
  }

  @override
  Future<List<SearchRow>> byIds(Iterable<String> ids) async {
    final set = ids.toSet();
    if (set.isEmpty) return const [];
    final rows = await (_db.select(
      _db.messages,
    )..where((m) => m.id.isIn(set))).get();
    return [for (final m in rows) _row(m)];
  }

  static SearchRow _row(Message m) => SearchRow(
    id: m.id,
    conversationId: m.conversationId,
    senderId: m.senderId,
    type: m.type,
    body: m.body,
    createdAt: m.createdAt,
    threadRootId: m.threadRootId,
    deleted: m.deleted,
    hasActions: m.actionsJson != null,
  );
}

/// A conversation as search and ask see it.
class SearchConversation {
  const SearchConversation({
    required this.id,
    required this.isGroup,
    required this.title,
    this.spaceId,
    this.business = false,
    this.left = false,
  });

  final String id;
  final bool isGroup;

  /// Group or channel name; for a 1:1 chat the peer's name or handle.
  final String title;
  final String? spaceId;

  /// A Jay Business conversation (searched only when named, never asked).
  final bool business;

  /// This identity is no longer a member (a removed or deleted space).
  final bool left;
}

/// A person or bot known from contacts or a cached roster.
class SearchPerson {
  const SearchPerson({
    required this.id,
    this.handle,
    this.name,
    this.isBot = false,
  });

  /// Identity id.
  final String id;
  final String? handle;
  final String? name;
  final bool isBot;

  String get label => name?.trim().isNotEmpty == true
      ? name!.trim()
      : (handle ?? id.substring(0, id.length < 8 ? id.length : 8));
}

/// Names and scopes the matcher resolves filters against.
class SearchDirectory {
  SearchDirectory({
    required this.selfIdentityId,
    required List<SearchConversation> conversations,
    required List<SearchPerson> people,
    this.spaceNames = const {},
    this.threadTitles = const {},
    this.mentionTokens = const [],
    this.mentionedMessageIds = const {},
    this.othersMentionTokens = const {},
    this.selfName,
  }) : conversations = {for (final c in conversations) c.id: c},
       people = {for (final p in people) p.id: p};

  final String selfIdentityId;
  final Map<String, SearchConversation> conversations;
  final Map<String, SearchPerson> people;

  /// Space id -> name (from the verified state).
  final Map<String, String> spaceNames;

  /// `<conversationId>/<rootId>` -> thread title.
  final Map<String, String> threadTitles;

  /// `@` tokens that mean this identity (handle, own display name).
  final List<String> mentionTokens;

  /// Ids of the stored messages whose structured `mentions` name this
  /// identity (rows under [structuredMentionKeyPrefix]). WHY next to the
  /// tokens: since 1.4.0 the text says `@<the sender's own name for me>`,
  /// which no token of mine matches.
  final Set<String> mentionedMessageIds;

  /// Message id -> the `@tokens` its sender assigned to OTHER identities.
  /// WHY the text match needs them: a sender's private name for somebody
  /// else may be this identity's public name ("@Martin" meaning the
  /// sender's contact Martin), and the structured id decides who is meant.
  final Map<String, List<MentionToken>> othersMentionTokens;

  String? threadTitle(String conversationId, String rootId) =>
      threadTitles['$conversationId/$rootId'];

  bool isThreadRoot(String conversationId, String messageId) =>
      threadTitles.containsKey('$conversationId/$messageId');

  /// The name excerpt lines use for this identity.
  final String? selfName;

  String senderName(String id) => id == selfIdentityId
      ? (selfName ?? people[id]?.label ?? 'me')
      : (people[id]?.label ?? id);

  /// Reads the directory from the app database: conversations with their
  /// titles, contacts and space rosters, space names and threads.
  static Future<SearchDirectory> load(
    AppDatabase db, {
    required String selfIdentityId,
    List<String> selfNames = const [],
  }) async {
    final contacts = await db.select(db.contacts).get();
    final members = await db.select(db.spaceMembers).get();
    final people = <String, SearchPerson>{};
    for (final m in members) {
      people[m.deviceId] = SearchPerson(
        id: m.deviceId,
        handle: m.userHandle,
        name: m.displayName,
        isBot: m.isBot,
      );
    }
    // A local contact name wins over a roster profile name.
    for (final c in contacts) {
      people[c.deviceId] = SearchPerson(
        id: c.deviceId,
        handle: c.userHandle,
        name: c.displayName ?? people[c.deviceId]?.name,
        isBot: c.isBot || (people[c.deviceId]?.isBot ?? false),
      );
    }
    final spaces = await db.select(db.spaces).get();
    final spaceNames = <String, String>{};
    final goneSpaces = <String>{};
    for (final s in spaces) {
      if (s.deleted) goneSpaces.add(s.id);
      final json = s.stateJson;
      if (json == null) continue;
      try {
        final name = (jsonDecode(json) as Map)['name'];
        if (name is String) spaceNames[s.id] = name;
      } on Object {
        // A placeholder space has no name to match.
      }
    }
    final known = {for (final s in spaces) s.id};
    final lost = {
      for (final r in await (db.select(
        db.backupState,
      )..where((r) => r.key.like('$lostChannelKeyPrefix%'))).get())
        r.key.substring(lostChannelKeyPrefix.length),
    };
    final conversations = [
      for (final c in await db.select(db.conversations).get())
        SearchConversation(
          id: c.id,
          isGroup: c.type == 'group',
          title: c.type == 'group'
              ? (c.title ?? '')
              : (people[c.id]?.label ?? c.title ?? ''),
          spaceId: c.spaceId,
          business: c.organizationId != null,
          // A lost private channel counts as left even while its space is
          // active: its retained history never reaches an excerpt.
          left:
              c.spaceId != null &&
              (goneSpaces.contains(c.spaceId) ||
                  !known.contains(c.spaceId) ||
                  lost.contains(c.id)),
        ),
    ];
    final threads = await db.select(db.threads).get();
    final self = people[selfIdentityId];
    final me = selfIdentityId.toLowerCase();
    final mentioned = <String>{};
    final othersTokens = <String, List<MentionToken>>{};
    if (me.isNotEmpty) {
      for (final r
          in await (db.select(db.backupState)..where(
                (r) =>
                    r.key.isBiggerOrEqualValue(structuredMentionKeyPrefix) &
                    // `;` follows `:`: exactly the keys with the prefix.
                    r.key.isSmallerThanValue('mention;'),
              ))
              .get()) {
        try {
          final stored = jsonDecode(r.value) as Map;
          final ids = stored['m'];
          final split = r.key.indexOf(':', structuredMentionKeyPrefix.length);
          if (split < 0 || ids is! List) continue;
          final messageId = r.key.substring(split + 1);
          if (ids.any((id) => id is String && id.toLowerCase() == me)) {
            mentioned.add(messageId);
            continue;
          }
          final others = parseMentionTokens(
            stored['t'],
            mentions: [
              for (final id in ids)
                if (id is String) id.toLowerCase(),
            ],
          );
          if (others.isNotEmpty) othersTokens[messageId] = others;
        } on Object {
          // A corrupt row only misses one hit of `has:mention`.
        }
      }
    }
    return SearchDirectory(
      selfIdentityId: selfIdentityId,
      conversations: conversations,
      people: people.values.toList(),
      spaceNames: spaceNames,
      threadTitles: {
        for (final t in threads) '${t.conversationId}/${t.rootId}': t.title,
      },
      selfName: selfNames.where((n) => n.trim().isNotEmpty).firstOrNull,
      mentionedMessageIds: mentioned,
      othersMentionTokens: othersTokens,
      mentionTokens: {
        ...selfNames.where((n) => n.trim().isNotEmpty),
        if (self?.handle != null) self!.handle!,
        if (self?.name?.trim().isNotEmpty == true) self!.name!.trim(),
      }.toList(),
    );
  }
}

/// One hit. [matchRanges] are `(start, length)` pairs inside [text].
class SearchHit {
  const SearchHit({
    required this.row,
    required this.text,
    required this.matchRanges,
    this.spaceId,
  });

  final SearchRow row;

  /// The searchable text of the message ('' for e.g. an image without a
  /// caption found by `has:image`).
  final String text;
  final List<(int, int)> matchRanges;
  final String? spaceId;

  String get messageId => row.id;
  String get conversationId => row.conversationId;
  String? get threadRootId => row.threadRootId;
  String get senderId => row.senderId;
  DateTime get createdAt => row.createdAt;

  /// A short excerpt around the first match.
  ({String text, int start, int length}) get snippet => searchSnippet(
    text,
    matchRanges.isEmpty ? 0 : matchRanges.first.$1,
    matchRanges.isEmpty ? 0 : matchRanges.first.$2,
  );
}

class SearchResult {
  const SearchResult({
    this.hits = const [],
    this.truncated = false,
    this.problems = const [],
  });

  /// Newest first.
  final List<SearchHit> hits;

  /// The hit limit cut the result.
  final bool truncated;

  /// Parse problems plus resolution problems (`from:` / `in:` unknown).
  final List<SearchProblem> problems;
}

/// Message types whose text is searched (spec 2026-11-08-chat-extras).
/// Inline files are not: their body is base64 data. Forms are never
/// searched by text (decision F4 of the bot forms spec): a form row is a
/// hit only for `has:form` without words, never when sensitive.
const searchableTypes = ['text', pollMessageType, 'media'];

/// `backup_state` keys `mention:<conversationId>:<messageId>` hold the
/// structured mentions of a stored message as `{"m": [identity ids], "t":
/// [{id, token}]}` (spec 2026-12-15-mentions-and-channel-members section
/// 3). The app's `mention_store.dart` writes them; the search reads `m`.
const structuredMentionKeyPrefix = 'mention:';

/// The text of a row that search looks at; null when nothing. Never form
/// JSON, form summaries, control rows or thread events.
String? searchableText(String type, String? body, {bool deleted = false}) {
  if (body == null || deleted) return null;
  switch (type) {
    case 'text':
      return body;
    case pollMessageType:
      final poll = PollPayload.tryDecode(body);
      return poll == null
          ? null
          : ['📊 ${poll.question}', ...poll.options].join('\n');
    case 'media':
      return MediaInfo.tryDecode(body)?.caption;
  }
  return null;
}

/// Whether [text] contains a web link. The app passes its full link
/// detector (clickable-links spec); this is the fallback for bots.
bool defaultHasLink(String text) =>
    RegExp(r'https?://|www\.', caseSensitive: false).hasMatch(text);

/// Runs parsed queries over a [MessageSource].
class MessageSearch {
  MessageSearch({
    required this.source,
    required this.directory,
    this.hasLink = defaultHasLink,
  });

  final MessageSource source;
  final SearchDirectory directory;
  final bool Function(String text) hasLink;

  /// Searches newest first. [anyWord] relaxes the words to OR (the `ask:`
  /// candidates, section 3.1 step 2); phrases still all match.
  Future<SearchResult> run(
    SearchQuery query, {
    SearchScope? scope,
    int limit = 200,
    int pageSize = 500,
    bool anyWord = false,
  }) async {
    final problems = [...query.problems];
    if (query.blocked) return SearchResult(problems: problems);
    // Nothing asked yet (an empty field, or only a preset scope).
    if (!query.hasText && !query.hasFilters) {
      return SearchResult(problems: problems);
    }

    // from:
    Set<String>? senders;
    for (final ref in query.from) {
      final ids = _senders(ref);
      if (ids.isEmpty) {
        problems.add(
          SearchProblem(SearchProblemKind.unresolvedSender, _refText(ref)),
        );
      }
      (senders ??= {}).addAll(ids);
    }

    // in:
    Set<String>? convs;
    final named = <String>{};
    var threadOnly = false;
    for (final ref in query.inScopes) {
      if (ref.kind == ScopeRefKind.thread) {
        threadOnly = true;
        continue;
      }
      final ids = _scope(ref);
      if (ids.isEmpty) {
        problems.add(
          SearchProblem(SearchProblemKind.unresolvedScope, ref.value),
        );
      }
      if (ref.kind == ScopeRefKind.channel ||
          ref.kind == ScopeRefKind.person ||
          ref.kind == ScopeRefKind.title) {
        named.addAll(ids);
      }
      (convs ??= {}).addAll(ids);
    }
    if (problems.any((p) => p.blocking)) {
      return SearchResult(problems: problems);
    }
    if (scope != null) {
      named.add(scope.conversationId);
      convs = convs == null
          ? {scope.conversationId}
          : (convs..retainWhere((c) => c == scope.conversationId));
      if (convs.isEmpty) return SearchResult(problems: problems);
    }
    // Business conversations only when named (or searched from inside).
    final excluded = {
      for (final c in directory.conversations.values)
        if (c.business && !named.contains(c.id)) c.id,
    };

    final types = _types(query.has, hasText: query.hasText);
    if (types.isEmpty) return SearchResult(problems: problems);

    final filter = SearchPreFilter(
      types: types,
      conversationIds: convs,
      excludeConversationIds: excluded,
      senderIds: senders,
      notBefore: query.after,
      before: query.before,
      threadOnly: threadOnly,
      threadRootId: scope?.threadRootId,
    );
    final words = [
      for (final w in query.words)
        if (foldForSearch(w).isNotEmpty) foldForSearch(w),
    ];
    final phrases = [for (final p in query.phrases) foldForSearch(p)];

    final hits = <SearchHit>[];
    for (var offset = 0; ; offset += pageSize) {
      final rows = await source.page(filter, offset: offset, limit: pageSize);
      for (final row in rows) {
        final hit = _match(row, query.has, words, phrases, anyWord);
        if (hit == null) continue;
        hits.add(hit);
        if (hits.length >= limit) {
          return SearchResult(hits: hits, truncated: true, problems: problems);
        }
      }
      if (rows.length < pageSize) {
        return SearchResult(hits: hits, problems: problems);
      }
    }
  }

  static String _refText(SenderRef ref) =>
      ref.kind == SenderRefKind.me ? 'me' : ref.value;

  Set<String> _senders(SenderRef ref) {
    switch (ref.kind) {
      case SenderRefKind.me:
        return {directory.selfIdentityId};
      case SenderRefKind.handle:
        return {
          for (final p in directory.people.values)
            if (p.handle?.toUpperCase() == ref.value) p.id,
        };
      case SenderRefKind.name:
        final want = foldForSearch(ref.value.trim());
        return {
          for (final p in directory.people.values)
            if (_nameMatches(p.name, want)) p.id,
          // A handle typed as `@CT-...` in lower case lands here too.
          for (final p in directory.people.values)
            if (p.handle?.toUpperCase() == ref.value.toUpperCase()) p.id,
        };
    }
  }

  /// `@Jana` names "Jana Nová": the whole name, the name without spaces
  /// (the composer's mention token) or its first word, all folded. Several
  /// matching people all count (section 2.1).
  static bool _nameMatches(String? name, String want) {
    if (name == null || want.isEmpty) return false;
    final folded = foldForSearch(name.trim());
    if (folded == want) return true;
    if (folded.replaceAll(RegExp(r'\s+'), '') == want) return true;
    return folded.split(RegExp(r'\s+')).first == want;
  }

  Set<String> _scope(ScopeRef ref) {
    final want = foldForSearch(ref.value.trim());
    final all = directory.conversations.values;
    switch (ref.kind) {
      case ScopeRefKind.channel:
        return {
          for (final c in all)
            if (c.isGroup && foldForSearch(c.title.trim()) == want) c.id,
        };
      case ScopeRefKind.person:
        final people = {
          for (final p in directory.people.values)
            if (_nameMatches(p.name, want) ||
                p.handle?.toUpperCase() == ref.value.toUpperCase())
              p.id,
        };
        return {
          for (final c in all)
            if (!c.isGroup &&
                (people.contains(c.id) ||
                    foldForSearch(c.title.trim()) == want))
              c.id,
        };
      case ScopeRefKind.title:
        return {
          for (final c in all)
            if (foldForSearch(c.title.trim()) == want) c.id,
        };
      case ScopeRefKind.space:
        final spaces = {
          for (final e in directory.spaceNames.entries)
            if (foldForSearch(e.value.trim()) == want) e.key,
        };
        return {
          for (final c in all)
            if (c.spaceId != null && spaces.contains(c.spaceId)) c.id,
        };
      case ScopeRefKind.home:
        return {
          for (final c in all)
            if (c.spaceId == null) c.id,
        };
      case ScopeRefKind.thread:
        return const {};
    }
  }

  /// The types a query can match; empty = no row can match (e.g. `has:poll
  /// has:image`).
  static Set<String> _types(Set<HasFilter> has, {required bool hasText}) {
    var types = <String>{...searchableTypes};
    // Forms and inline files have no searchable text: only a pure `has:`
    // search can list them.
    if (!hasText && has.contains(HasFilter.form)) types.add(formMessageType);
    if (!hasText &&
        (has.contains(HasFilter.file) || has.contains(HasFilter.media))) {
      types.add('file');
    }
    void only(Set<String> allowed) =>
        types = types.where(allowed.contains).toSet();
    for (final h in has) {
      switch (h) {
        case HasFilter.poll:
          only({pollMessageType});
        case HasFilter.form:
          only({formMessageType});
        case HasFilter.image:
        case HasFilter.video:
        case HasFilter.audio:
          only({'media'});
        case HasFilter.file:
        case HasFilter.media:
          only({'media', 'file'});
        case HasFilter.link:
        case HasFilter.thread:
        case HasFilter.mention:
        case HasFilter.button:
          break;
      }
    }
    return types;
  }

  SearchHit? _match(
    SearchRow row,
    Set<HasFilter> has,
    List<String> words,
    List<String> phrases,
    bool anyWord,
  ) {
    if (row.deleted) return null;
    String? text;
    if (row.type == formMessageType) {
      // Never the body (values); a sensitive form never at all.
      final form = FormRequest.tryDecode(row.body);
      if (form == null || form.sensitive) return null;
      text = '';
    } else if (row.type == 'file') {
      text = '';
    } else {
      text = searchableText(row.type, row.body);
      if (text == null && words.isEmpty && phrases.isEmpty && has.isNotEmpty) {
        text = '';
      }
    }
    if (text == null) return null;

    for (final h in has) {
      if (!_hasProperty(row, h, text)) return null;
    }

    final folded = foldForSearch(text);
    final ranges = <(int, int)>[];
    for (final p in phrases) {
      final at = folded.indexOf(p);
      if (at < 0) return null;
      ranges.add((at, p.length));
    }
    if (words.isNotEmpty) {
      var found = 0;
      for (final w in words) {
        final at = folded.indexOf(w);
        if (at < 0) {
          if (!anyWord) return null;
          continue;
        }
        found++;
        ranges.add((at, w.length));
      }
      if (found == 0) return null;
    }
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    return SearchHit(
      row: row,
      text: text,
      matchRanges: ranges,
      spaceId: directory.conversations[row.conversationId]?.spaceId,
    );
  }

  bool _hasProperty(SearchRow row, HasFilter h, String text) {
    switch (h) {
      case HasFilter.link:
        return text.isNotEmpty && hasLink(text);
      case HasFilter.image:
      case HasFilter.video:
      case HasFilter.audio:
      case HasFilter.file:
      case HasFilter.media:
        if (row.type == 'file') {
          return h == HasFilter.file || h == HasFilter.media;
        }
        if (row.type != 'media') return false;
        final kind = MediaInfo.tryDecode(row.body)?.kind;
        if (kind == null) return false;
        return switch (h) {
          HasFilter.image => kind == MediaKind.image,
          HasFilter.video => kind == MediaKind.video,
          HasFilter.audio => kind == MediaKind.audio || kind == MediaKind.voice,
          HasFilter.file => kind == MediaKind.file,
          _ => true,
        };
      case HasFilter.poll:
        return row.type == pollMessageType;
      case HasFilter.form:
        return row.type == formMessageType;
      case HasFilter.thread:
        return directory.isThreadRoot(row.conversationId, row.id);
      case HasFilter.mention:
        if (directory.mentionedMessageIds.contains(row.id)) return true;
        if (text.isEmpty) return false;
        // Spans the sender gave to somebody else are no text mention of
        // this identity, whatever name stands there.
        final others = directory.othersMentionTokens[row.id];
        if (others == null) return _mentionsMe(text);
        return _mentionsMe(
          replaceMentions(
            text,
            locateMentions(
              text,
              mentions: mentionIdsOf(others),
              tokens: others,
            ),
            (_) => ' ',
          ),
        );
      case HasFilter.button:
        return row.hasActions;
    }
  }

  /// `@token` where the `@` opens the text or follows whitespace and the
  /// token is not followed by a letter or digit (the mention rule of the
  /// composer, mentions.dart).
  bool _mentionsMe(String text) {
    final folded = foldForSearch(text);
    for (final token in directory.mentionTokens) {
      final needle = '@${foldForSearch(token)}';
      var from = 0;
      while (true) {
        final at = folded.indexOf(needle, from);
        if (at < 0) break;
        final beforeOk = at == 0 || folded[at - 1].trim().isEmpty;
        final end = at + needle.length;
        final afterOk =
            end >= folded.length ||
            !RegExp(r'[\p{L}\p{N}_]', unicode: true).hasMatch(folded[end]);
        if (beforeOk && afterOk) return true;
        from = at + 1;
      }
    }
    return false;
  }
}

/// Lower case without Latin diacritics, ONE code unit per code unit so a
/// match index in the folded text is the same index in the original.
String foldForSearch(String text) {
  final out = StringBuffer();
  for (final unit in text.codeUnits) {
    final char = String.fromCharCode(unit);
    final lower = char.toLowerCase();
    final folded = _diacritics[lower] ?? lower;
    out.write(folded.length == 1 ? folded : char);
  }
  return out.toString();
}

/// A snippet of [text] around the match at [matchStart]: about [context]
/// characters before it, cut at a word start when possible. Returns the
/// snippet and the match position inside it.
({String text, int start, int length}) searchSnippet(
  String text,
  int matchStart,
  int matchLength, {
  int context = 32,
  int maxLength = 160,
}) {
  final flat = text.replaceAll('\n', ' ');
  var from = matchStart - context;
  if (from <= 0) {
    from = 0;
  } else {
    final space = flat.indexOf(' ', from);
    if (space >= 0 && space < matchStart) from = space + 1;
  }
  var to = from + maxLength;
  if (to < matchStart + matchLength) to = matchStart + matchLength;
  if (to > flat.length) to = flat.length;
  final prefix = from > 0 ? '…' : '';
  final suffix = to < flat.length ? '…' : '';
  return (
    text: '$prefix${flat.substring(from, to)}$suffix',
    start: prefix.length + matchStart - from,
    length: matchLength,
  );
}

/// Accented Latin letters (lower case) to their base letter.
const _diacritics = {
  'á': 'a', 'à': 'a', 'â': 'a', 'ä': 'a', 'ã': 'a', 'å': 'a', 'ā': 'a', //
  'ă': 'a', 'ą': 'a', 'ç': 'c', 'ć': 'c', 'č': 'c', 'ď': 'd', 'đ': 'd', //
  'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e', 'ě': 'e', 'ē': 'e', 'ę': 'e', //
  'í': 'i', 'ì': 'i', 'î': 'i', 'ï': 'i', 'ī': 'i', 'ı': 'i', 'ľ': 'l', //
  'ĺ': 'l', 'ł': 'l', 'ñ': 'n', 'ń': 'n', 'ň': 'n', 'ó': 'o', 'ò': 'o', //
  'ô': 'o', 'ö': 'o', 'õ': 'o', 'ő': 'o', 'ø': 'o', 'ō': 'o', 'ŕ': 'r', //
  'ř': 'r', 'ś': 's', 'š': 's', 'ș': 's', 'ş': 's', 'ť': 't', 'ț': 't', //
  'ţ': 't', 'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u', 'ů': 'u', 'ű': 'u', //
  'ū': 'u', 'ý': 'y', 'ÿ': 'y', 'ź': 'z', 'ż': 'z', 'ž': 'z', 'ğ': 'g', //
};

/// Filter suggestions for the search field (section 2.2, end): members for
/// `from:`, conversations for `in:`, the fixed `has:` list.
class SearchSuggestions {
  const SearchSuggestions({
    required this.people,
    required this.conversations,
    required this.has,
  });

  final List<SearchPerson> people;
  final List<SearchConversation> conversations;
  final List<HasFilter> has;

  /// Suggestions whose name or handle contains [prefix] (folded); at most
  /// [limit] of each kind, sorted by label.
  static SearchSuggestions of(
    SearchDirectory directory, {
    String prefix = '',
    int limit = 20,
  }) {
    final want = foldForSearch(prefix.trim());
    bool hit(String? s) => s != null && foldForSearch(s).contains(want);
    final people = [
      for (final p in directory.people.values)
        if (want.isEmpty || hit(p.name) || hit(p.handle)) p,
    ]..sort((a, b) => foldForSearch(a.label).compareTo(foldForSearch(b.label)));
    final convs = [
      for (final c in directory.conversations.values)
        if (c.title.isNotEmpty && (want.isEmpty || hit(c.title))) c,
    ]..sort((a, b) => foldForSearch(a.title).compareTo(foldForSearch(b.title)));
    return SearchSuggestions(
      people: people.take(limit).toList(),
      conversations: convs.take(limit).toList(),
      has: [
        for (final h in HasFilter.values)
          if (want.isEmpty || h.name.startsWith(want)) h,
      ],
    );
  }
}
