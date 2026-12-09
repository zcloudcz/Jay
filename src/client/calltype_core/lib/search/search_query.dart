// ---------------------------------------------------------------------------
// search_query.dart - the local search grammar (pure Dart)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md section 2.1 (grammar) and 3.1 step 1
// (`ask:` prefix).
//
// WHY the parser never throws and never resolves names: the same parser
// runs in the app, the bots and the agent CLI, each with its own directory
// of people and conversations. Parsing turns text into typed filters and a
// list of problems (for a hint under the field); resolving `@name` or
// `#channel` against a directory is the matcher's job (message_search.dart),
// which reports unresolved values the same way.
// ---------------------------------------------------------------------------

/// The filters of the grammar.
enum SearchFilterName { from, inScope, before, after, has }

/// Values of `has:`. Repeated `has:` filters combine with AND.
enum HasFilter {
  link,
  image,
  video,
  audio,
  file,
  media,
  poll,
  form,
  thread,
  mention,
  button,
}

/// Why a part of the query was not understood. Every problem except
/// [emptyValue] makes the result empty (a filter that cannot be honoured
/// must never widen the search).
enum SearchProblemKind {
  /// `from:` / `in:` / ... with nothing after the colon (still typing).
  emptyValue,

  /// `before:` / `after:` with a value that is not a date of the grammar.
  badDate,

  /// `has:` with a value outside [HasFilter].
  unknownHas,

  /// `in:` with a value outside the grammar (e.g. `space:` without a name).
  badScope,

  /// `from:` that matches no known person (matcher).
  unresolvedSender,

  /// `in:` that matches no conversation or space (matcher).
  unresolvedScope,

  /// `ask:@bot` that matches no bot contact (ask builder).
  unresolvedBot,

  /// The `ask:` question is empty or longer than the wire allows.
  badQuestion,
}

class SearchProblem {
  const SearchProblem(this.kind, this.token);

  final SearchProblemKind kind;

  /// The token as typed (for the hint), e.g. `before:2026-13-01`.
  final String token;

  /// Whether the result must be empty because of this problem.
  bool get blocking => kind != SearchProblemKind.emptyValue;

  @override
  bool operator ==(Object other) =>
      other is SearchProblem && other.kind == kind && other.token == token;

  @override
  int get hashCode => Object.hash(kind, token);

  @override
  String toString() => 'SearchProblem(${kind.name}, $token)';
}

/// How a `from:` value names a sender.
enum SenderRefKind {
  /// `from:me`.
  me,

  /// `from:CT-XXXX-XXXX`.
  handle,

  /// `from:@name` or `from:"Display Name"` (all matches count).
  name,
}

class SenderRef {
  const SenderRef(this.kind, [this.value = '']);
  final SenderRefKind kind;
  final String value;

  @override
  bool operator ==(Object other) =>
      other is SenderRef && other.kind == kind && other.value == value;

  @override
  int get hashCode => Object.hash(kind, value);

  @override
  String toString() => 'SenderRef(${kind.name}, $value)';
}

/// How an `in:` value names a scope.
enum ScopeRefKind {
  /// `in:#name`: a channel or group by its name.
  channel,

  /// `in:@person`: the 1:1 chat with a person (name or handle).
  person,

  /// `in:"Title"` or `in:title`: any conversation by title.
  title,

  /// `in:space:"Name"`: every channel of a space.
  space,

  /// `in:thread`: only messages inside a thread (any thread).
  thread,

  /// `in:home`: conversations outside any space.
  home,
}

class ScopeRef {
  const ScopeRef(this.kind, [this.value = '']);
  final ScopeRefKind kind;
  final String value;

  @override
  bool operator ==(Object other) =>
      other is ScopeRef && other.kind == kind && other.value == value;

  @override
  int get hashCode => Object.hash(kind, value);

  @override
  String toString() => 'ScopeRef(${kind.name}, $value)';
}

/// A search opened from inside a chat or inside ONE thread (section 2.1).
/// It travels next to the query, not as a token, so thread titles need no
/// quoting rules; `in:thread` in the text stays "any thread".
class SearchScope {
  const SearchScope({required this.conversationId, this.threadRootId});

  final String conversationId;
  final String? threadRootId;

  @override
  bool operator ==(Object other) =>
      other is SearchScope &&
      other.conversationId == conversationId &&
      other.threadRootId == threadRootId;

  @override
  int get hashCode => Object.hash(conversationId, threadRootId);
}

/// A parsed query.
class SearchQuery {
  const SearchQuery({
    this.words = const [],
    this.phrases = const [],
    this.from = const [],
    this.inScopes = const [],
    this.before,
    this.after,
    this.has = const {},
    this.askBot,
    this.isAsk = false,
    this.problems = const [],
    this.question = '',
    this.filterText = '',
  });

  /// Free words; all must match (or any, for `ask:` candidates).
  final List<String> words;

  /// Quoted phrases; each matches as a whole.
  final List<String> phrases;

  /// `from:` values (OR).
  final List<SenderRef> from;

  /// `in:` values (OR).
  final List<ScopeRef> inScopes;

  /// `createdAt` < [before] (start of a local day).
  final DateTime? before;

  /// `createdAt` >= [after].
  final DateTime? after;

  /// `has:` values (AND).
  final Set<HasFilter> has;

  /// `ask:@<ref>` as typed (without the `@`); null = the default ask bot.
  final String? askBot;

  /// The query started with `ask:`.
  final bool isAsk;

  /// Parse problems (the matcher adds resolution problems to its result).
  final List<SearchProblem> problems;

  /// Words and phrases as typed (the `ask:` question).
  final String question;

  /// The filter tokens as typed (`AskRequest.query`).
  final String filterText;

  bool get hasFilters =>
      from.isNotEmpty ||
      inScopes.isNotEmpty ||
      before != null ||
      after != null ||
      has.isNotEmpty;

  bool get hasText => words.isNotEmpty || phrases.isNotEmpty;

  /// Nothing to search for (an empty field or only incomplete filters).
  bool get isEmpty => !hasText && !hasFilters && !blocked;

  /// A problem makes the result empty.
  bool get blocked => problems.any((p) => p.blocking);

  /// Parses [input]. [now] is the local time that `today`, `yesterday` and
  /// `7d` count from; date filters use LOCAL day boundaries.
  static SearchQuery parse(String input, {required DateTime now}) =>
      _Parser(input, now.toLocal()).run();
}

/// A raw token: [text] as typed, [quoted] when it was one `"..."` phrase.
class _Token {
  _Token(this.text, this.raw, {this.quoted = false});
  final String text;
  final String raw;
  final bool quoted;
}

class _Parser {
  _Parser(this.input, this.now);

  final String input;
  final DateTime now;

  final words = <String>[];
  final phrases = <String>[];
  final from = <SenderRef>[];
  final inScopes = <ScopeRef>[];
  final has = <HasFilter>{};
  final problems = <SearchProblem>[];
  final questionParts = <String>[];
  final filterParts = <String>[];
  DateTime? before;
  DateTime? after;

  static final _askPrefix = RegExp(r'^\s*ask:', caseSensitive: false);
  static final _filter = RegExp(
    r'^(from|in|before|after|has):',
    caseSensitive: false,
  );
  static final _handle = RegExp(r'^CT-[A-Z0-9]{4}-[A-Z0-9]{4}$');
  static final _date = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
  static final _days = RegExp(r'^(\d{1,4})d$');

  SearchQuery run() {
    var rest = input;
    var isAsk = false;
    String? askBot;
    final ask = _askPrefix.firstMatch(rest);
    if (ask != null) {
      isAsk = true;
      rest = rest.substring(ask.end);
      if (rest.length > 1 &&
          rest.startsWith('@') &&
          !_isSpace(rest.codeUnitAt(1))) {
        final tokens = _tokens(rest.substring(1));
        if (tokens.isNotEmpty) {
          final first = tokens.first;
          askBot = first.text;
          rest = rest.substring(1 + first.raw.length);
        }
      }
    }
    for (final token in _tokens(rest)) {
      _take(token);
    }
    return SearchQuery(
      words: words,
      phrases: phrases,
      from: from,
      inScopes: inScopes,
      before: before,
      after: after,
      has: has,
      askBot: askBot,
      isAsk: isAsk,
      problems: problems,
      question: questionParts.join(' '),
      filterText: filterParts.join(' '),
    );
  }

  /// Splits on whitespace; `"..."` is one token (also right after a filter
  /// name: `from:"Jana Nová"`, `in:space:"Studio"`). An unclosed quote runs
  /// to the end of the input.
  static List<_Token> _tokens(String text) {
    final out = <_Token>[];
    var i = 0;
    while (i < text.length) {
      while (i < text.length && _isSpace(text.codeUnitAt(i))) {
        i++;
      }
      if (i >= text.length) break;
      final start = i;
      if (text.codeUnitAt(i) == 0x22) {
        final end = text.indexOf('"', i + 1);
        final close = end < 0 ? text.length : end;
        final raw = text.substring(start, end < 0 ? text.length : end + 1);
        out.add(_Token(text.substring(i + 1, close), raw, quoted: true));
        i = end < 0 ? text.length : end + 1;
        continue;
      }
      while (i < text.length && !_isSpace(text.codeUnitAt(i))) {
        if (text.codeUnitAt(i) == 0x22) {
          // A quote inside a token (`from:"Jana Nová"`) runs to its close.
          final end = text.indexOf('"', i + 1);
          i = end < 0 ? text.length : end + 1;
          continue;
        }
        i++;
      }
      final raw = text.substring(start, i);
      out.add(_Token(raw, raw));
    }
    return out;
  }

  static bool _isSpace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d || c == 0xa0;

  void _take(_Token token) {
    if (token.quoted) {
      if (token.text.trim().isNotEmpty) phrases.add(token.text.trim());
      questionParts.add(token.raw);
      return;
    }
    final match = _filter.firstMatch(token.text);
    if (match == null) {
      words.add(token.text);
      questionParts.add(token.raw);
      return;
    }
    filterParts.add(token.raw);
    final name = match.group(1)!.toLowerCase();
    final rawValue = token.text.substring(match.end);
    final value = _unquote(rawValue);
    if (value.isEmpty) {
      problems.add(SearchProblem(SearchProblemKind.emptyValue, token.raw));
      return;
    }
    switch (name) {
      case 'from':
        from.add(_sender(value, quoted: rawValue.startsWith('"')));
      case 'in':
        final scope = _scope(value, rawValue);
        if (scope == null) {
          problems.add(SearchProblem(SearchProblemKind.badScope, token.raw));
        } else {
          inScopes.add(scope);
        }
      case 'before':
        final at = _day(value, allowRelative: false);
        if (at == null) {
          problems.add(SearchProblem(SearchProblemKind.badDate, token.raw));
        } else if (before == null || at.isBefore(before!)) {
          // Repeated `before:` = the tightest bound.
          before = at;
        }
      case 'after':
        final at = _day(value, allowRelative: true);
        if (at == null) {
          problems.add(SearchProblem(SearchProblemKind.badDate, token.raw));
        } else if (after == null || at.isAfter(after!)) {
          after = at;
        }
      case 'has':
        final kind = HasFilter.values
            .where((h) => h.name == value.toLowerCase())
            .firstOrNull;
        if (kind == null) {
          problems.add(SearchProblem(SearchProblemKind.unknownHas, token.raw));
        } else {
          has.add(kind);
        }
    }
  }

  static String _unquote(String value) {
    if (value.startsWith('"')) {
      final end = value.indexOf('"', 1);
      return (end < 0 ? value.substring(1) : value.substring(1, end)).trim();
    }
    return value.trim();
  }

  SenderRef _sender(String value, {required bool quoted}) {
    if (!quoted && value.toLowerCase() == 'me') {
      return const SenderRef(SenderRefKind.me);
    }
    final bare = !quoted && value.startsWith('@') ? value.substring(1) : value;
    if (_handle.hasMatch(bare.toUpperCase())) {
      return SenderRef(SenderRefKind.handle, bare.toUpperCase());
    }
    return SenderRef(SenderRefKind.name, bare);
  }

  ScopeRef? _scope(String value, String rawValue) {
    if (rawValue.startsWith('"')) return ScopeRef(ScopeRefKind.title, value);
    final lower = value.toLowerCase();
    if (lower == 'thread') return const ScopeRef(ScopeRefKind.thread);
    if (lower == 'home') return const ScopeRef(ScopeRefKind.home);
    if (lower.startsWith('space:')) {
      final name = _unquote(rawValue.substring('space:'.length));
      return name.isEmpty ? null : ScopeRef(ScopeRefKind.space, name);
    }
    if (value.startsWith('#')) {
      final name = value.substring(1);
      return name.isEmpty ? null : ScopeRef(ScopeRefKind.channel, name);
    }
    if (value.startsWith('@')) {
      final name = value.substring(1);
      return name.isEmpty ? null : ScopeRef(ScopeRefKind.person, name);
    }
    return ScopeRef(ScopeRefKind.title, value);
  }

  /// Start of a local day, or for `after:` also `Nd` = now minus N days.
  DateTime? _day(String value, {required bool allowRelative}) {
    final lower = value.toLowerCase();
    final today = DateTime(now.year, now.month, now.day);
    if (lower == 'today') return today;
    if (lower == 'yesterday') {
      return DateTime(today.year, today.month, today.day - 1);
    }
    if (allowRelative) {
      final rel = _days.firstMatch(lower);
      if (rel != null) {
        final n = int.parse(rel.group(1)!);
        return n > 3650 ? null : now.subtract(Duration(days: n));
      }
    }
    final m = _date.firstMatch(value);
    if (m == null) return null;
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    final at = DateTime(y, mo, d);
    // DateTime normalises 2026-02-30 to March 2: refuse it instead.
    if (at.year != y || at.month != mo || at.day != d) return null;
    return at;
  }
}
