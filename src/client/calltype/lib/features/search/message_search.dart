// The local search moved to calltype_core (arch-canvas-search-ask.md 2.2,
// package S19) so the bots and the agent CLI run the same matcher. This
// file keeps the app's original plain-text API for the current search
// screen (its rework with filters is package S20) on top of the core.

import 'package:calltype_core/search/message_search.dart' as core;
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';

import '../chat/links.dart';

export 'package:calltype_core/search/message_search.dart'
    show foldForSearch, searchableTypes;

/// One search hit: the [message], the searchable [text] it was found in,
/// and where the match is in [text].
class SearchHit {
  const SearchHit({
    required this.message,
    required this.text,
    required this.matchStart,
    required this.matchLength,
  });

  final Message message;
  final String text;
  final int matchStart;
  final int matchLength;
}

/// The result of [searchMessages]; [limited] = cut at the limit.
class SearchResults {
  const SearchResults(this.hits, {required this.limited});
  final List<SearchHit> hits;
  final bool limited;
}

/// The app's link detector (clickable-links spec) for `has:link`.
bool appHasLink(String text) => detectLinks(text).isNotEmpty;

/// Searches the local history for [query] as ONE phrase (the screen of
/// today), newest first, through the core matcher: same exclusions
/// (deleted, control, form and thread-event rows; business conversations
/// only inside that chat).
Future<SearchResults> searchMessages(
  AppDatabase db,
  String query, {
  String? conversationId,
  int limit = 200,
  int pageSize = 500,
}) async {
  final needle = query.trim();
  if (needle.isEmpty) return const SearchResults([], limited: false);
  final search = core.MessageSearch(
    source: core.DriftMessageSource(db),
    directory: await core.SearchDirectory.load(db, selfIdentityId: ''),
    hasLink: appHasLink,
  );
  final result = await search.run(
    SearchQuery(phrases: [needle]),
    scope: conversationId == null
        ? null
        : SearchScope(conversationId: conversationId),
    limit: limit,
    pageSize: pageSize,
  );
  final ids = [for (final h in result.hits) h.messageId];
  final rows = {
    for (final m in await (db.select(
      db.messages,
    )..where((m) => m.id.isIn(ids))).get())
      m.id: m,
  };
  return SearchResults([
    for (final h in result.hits)
      if (rows[h.messageId] case final message?)
        SearchHit(
          message: message,
          text: h.text,
          matchStart: h.matchRanges.isEmpty ? 0 : h.matchRanges.first.$1,
          matchLength: h.matchRanges.isEmpty ? 0 : h.matchRanges.first.$2,
        ),
  ], limited: result.truncated);
}

/// The text of [message] that search looks at; null when nothing.
String? searchableText(Message message) =>
    core.searchableText(message.type, message.body, deleted: message.deleted);

/// A snippet of [hit] around the match (see the core's searchSnippet).
({String text, int start, int length}) searchSnippet(
  SearchHit hit, {
  int context = 32,
  int maxLength = 160,
}) => core.searchSnippet(
  hit.text,
  hit.matchStart,
  hit.matchLength,
  context: context,
  maxLength: maxLength,
);
