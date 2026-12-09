// ---------------------------------------------------------------------------
// search_controller.dart - app state of local search with filters (S19)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md section 2 (grammar, execution, data
// for the UI). The parser and the matcher live in calltype_core; this class
// only keeps the state a search screen needs (parsed query, problems,
// hits with titles, suggestions) and drops answers of superseded queries.
// No widget and no text lives here (the screens are S20).
// ---------------------------------------------------------------------------

import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/foundation.dart';

import 'message_search.dart' show appHasLink;

/// A hit with the names a result row shows.
class SearchResultRow {
  const SearchResultRow({
    required this.hit,
    required this.conversationTitle,
    required this.senderName,
    this.threadTitle,
    this.spaceName,
  });

  final SearchHit hit;
  final String conversationTitle;
  final String senderName;
  final String? threadTitle;
  final String? spaceName;
}

class MessageSearchController extends ChangeNotifier {
  MessageSearchController({
    required AppDatabase database,
    required this.selfIdentityId,
    this.selfNames = const [],
    this.scope,
    DateTime Function()? now,
  }) : _db = database,
       _now = now ?? DateTime.now;

  final AppDatabase _db;
  final String selfIdentityId;
  final List<String> selfNames;
  final DateTime Function() _now;

  /// The preset scope (opened inside a chat or a thread); the UI shows it
  /// as an editable chip and may clear it with [setScope].
  SearchScope? scope;

  SearchQuery? _query;
  List<SearchResultRow> _rows = const [];
  List<SearchProblem> _problems = const [];
  bool _truncated = false;
  bool _searching = false;
  int _generation = 0;
  SearchDirectory? _directory;
  bool _disposed = false;

  SearchQuery? get query => _query;
  List<SearchResultRow> get rows => _rows;
  List<SearchProblem> get problems => _problems;
  bool get truncated => _truncated;
  bool get searching => _searching;

  /// The input starts with `ask:`: Enter opens the ask review, never a
  /// send (ui.md section 6).
  bool get isAsk => _query?.isAsk ?? false;

  void setScope(SearchScope? value) {
    scope = value;
    _notify();
  }

  /// Parses and runs [input]. An answer that arrives after a newer input
  /// is dropped.
  Future<void> search(String input) async {
    final generation = ++_generation;
    final query = SearchQuery.parse(input, now: _now());
    _query = query;
    if (query.isAsk) {
      // `ask:` builds a preview in AskController; search shows nothing.
      _rows = const [];
      _problems = query.problems;
      _truncated = false;
      _searching = false;
      _notify();
      return;
    }
    _rows = const [];
    _problems = query.problems;
    _truncated = false;
    _searching = true;
    _notify();
    try {
      final dir = await _loadDirectory();
      final result = await MessageSearch(
        source: DriftMessageSource(_db),
        directory: dir,
        hasLink: appHasLink,
      ).run(query, scope: scope);
      if (_disposed || generation != _generation) return;
      _rows = [
        for (final hit in result.hits)
          SearchResultRow(
            hit: hit,
            conversationTitle:
                dir.conversations[hit.conversationId]?.title ?? '',
            senderName: dir.senderName(hit.senderId),
            threadTitle: hit.threadRootId == null
                ? null
                : dir.threadTitle(hit.conversationId, hit.threadRootId!),
            spaceName: hit.spaceId == null ? null : dir.spaceNames[hit.spaceId],
          ),
      ];
      _problems = result.problems;
      _truncated = result.truncated;
    } finally {
      if (!_disposed && generation == _generation) {
        _searching = false;
        _notify();
      }
    }
  }

  /// Suggestions for the filter being typed ([prefix] = text after `from:`,
  /// `in:` or `has:`).
  Future<SearchSuggestions> suggestions(String prefix) async =>
      SearchSuggestions.of(await _loadDirectory(), prefix: prefix);

  Future<SearchDirectory> _loadDirectory() async =>
      _directory = await SearchDirectory.load(
        _db,
        selfIdentityId: selfIdentityId,
        selfNames: selfNames,
      );

  /// The last loaded directory (titles for result rows), if any.
  SearchDirectory? get directory => _directory;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
