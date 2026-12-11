/// The additive `ask` key of an `ask:` message
/// (docs/superpowers/specs/2026-12-09-spaces/arch-canvas-search-ask.md
/// section 3.2).
///
/// An `ask:` message is an ordinary 1:1 `type: text` message to a bot. The
/// question AND the history excerpt are in the body, so every bot, old or
/// new, can read it; the `ask` key carries only the structure (question,
/// filter text, counts, sources).
///
/// WHY parsing never throws and an invalid object means "no ask": the body
/// still has everything, so an invalid key costs only the structure.
/// [AskRequest.toJson] DOES throw for a value a receiver would ignore.
library;

import 'dart:convert';

/// Payload key of the ask object.
const askKey = 'ask';

/// Version of the ask object. Another value: the key is ignored.
const askVersion = 1;

/// Line between the question and the excerpt in the body.
const askSeparator = '\n---\n';

/// Longest question in characters.
const maxAskQuestionLength = 2000;

/// Longest filter text (`query`) in characters.
const maxAskQueryLength = 500;

/// Most excerpt messages.
const maxAskMessages = 50;

/// Most source conversations.
const maxAskSources = 20;

/// Longest source title in characters, and in UTF-8 bytes.
const maxAskSourceTitleLength = 40;
const maxAskSourceTitleBytes = 160;

/// Largest compact JSON of the whole `ask` object, in UTF-8 bytes.
const maxAskObjectBytes = 8 * 1024;

/// Largest body (question + separator + excerpt) in UTF-8 bytes.
const maxAskBodyBytes = 24 * 1024;

final _canonicalUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _controlChars = RegExp(r'[\u0000-\u001f\u007f]');

/// One source conversation of the excerpt.
class AskSourceRef {
  const AskSourceRef({
    required this.conversationId,
    required this.title,
    required this.count,
  });

  /// Group id, or the peer identity of a 1:1 chat.
  final String conversationId;

  /// Display title, cut with [askSourceTitle] (the full title is in the
  /// body lines).
  final String title;

  /// Excerpt messages from this source.
  final int count;

  Map<String, dynamic> toJson() => {
    'conversationId': conversationId,
    'title': title,
    'count': count,
  };

  static AskSourceRef? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['conversationId'];
    final title = raw['title'];
    final count = raw['count'];
    if (id is! String || !_canonicalUuid.hasMatch(id)) return null;
    if (title is! String || !_validTitle(title)) return null;
    if (count is! int || count < 0 || count > maxAskMessages) return null;
    return AskSourceRef(conversationId: id, title: title, count: count);
  }

  @override
  bool operator ==(Object other) =>
      other is AskSourceRef &&
      other.conversationId == conversationId &&
      other.title == title &&
      other.count == count;

  @override
  int get hashCode => Object.hash(conversationId, title, count);
}

bool _validTitle(String title) =>
    title.isNotEmpty &&
    title.length <= maxAskSourceTitleLength &&
    title.trim() == title &&
    !_controlChars.hasMatch(title) &&
    utf8.encode(title).length <= maxAskSourceTitleBytes;

/// A source title as the `ask` object carries it: control characters become
/// spaces, the text is trimmed and cut to 40 characters and 160 bytes
/// without splitting a character. Returns `?` for a title that is empty
/// after that, so a source is never dropped for its name.
String askSourceTitle(String title) {
  final cleaned = title.replaceAll(_controlChars, ' ').trim();
  final out = StringBuffer();
  var chars = 0;
  var bytes = 0;
  for (final rune in cleaned.runes) {
    final s = String.fromCharCode(rune);
    final b = utf8.encode(s).length;
    if (chars + s.length > maxAskSourceTitleLength ||
        bytes + b > maxAskSourceTitleBytes) {
      break;
    }
    out.write(s);
    chars += s.length;
    bytes += b;
  }
  final result = out.toString().trim();
  return result.isEmpty ? '?' : result;
}

/// The parsed `ask` object.
class AskRequest {
  const AskRequest({
    required this.question,
    this.query = '',
    required this.count,
    required this.truncated,
    this.sources = const [],
  });

  /// 1..2000 characters; equals the body up to [askSeparator].
  final String question;

  /// The filter part as typed, 0..500 characters.
  final String query;

  /// Number of excerpt messages (0..50).
  final int count;

  /// Whether the budget cut or skipped anything.
  final bool truncated;

  /// 0..20 source conversations.
  final List<AskSourceRef> sources;

  /// The compact wire object. Throws [ArgumentError] for a value a receiver
  /// would ignore, including an object above 8 KiB. That is possible only
  /// with a long non-ASCII or heavily escaped question next to many sources;
  /// a sender then sends the body without the `ask` key ([tryToJson]).
  Map<String, dynamic> toJson() {
    final json = tryToJson();
    if (json == null) {
      throw ArgumentError.value(question.length, 'ask', 'not a valid ask');
    }
    return json;
  }

  /// [toJson], or null when a receiver would ignore the object.
  Map<String, dynamic>? tryToJson() {
    final json = <String, dynamic>{
      'v': askVersion,
      'question': question,
      'query': query,
      'count': count,
      'truncated': truncated,
      'sources': [for (final s in sources) s.toJson()],
    };
    return parseAskRequest(json) == this ? json : null;
  }

  /// The wire object, trimmed until it fits: first the filter text, then
  /// sources from the end. Null only when even the bare question does not
  /// fit 8 KiB.
  ///
  /// WHY trimming instead of omitting the key: the `ask` key is what makes a
  /// bot answer the turn read-only (no tools, no actions). A body with an
  /// excerpt but without the key would reach the bot as ordinary chat, so a
  /// sender must keep the marker and give up only optional metadata (the
  /// body still carries the full titles and lines).
  Map<String, dynamic>? fitToJson() {
    final full = tryToJson();
    if (full != null) return full;
    for (var keep = sources.length; keep >= 0; keep--) {
      final json = AskRequest(
        question: question,
        count: count,
        truncated: truncated,
        sources: sources.sublist(0, keep),
      ).tryToJson();
      if (json != null) return json;
    }
    return null;
  }

  @override
  bool operator ==(Object other) {
    if (other is! AskRequest ||
        other.question != question ||
        other.query != query ||
        other.count != count ||
        other.truncated != truncated ||
        other.sources.length != sources.length) {
      return false;
    }
    for (var i = 0; i < sources.length; i++) {
      if (other.sources[i] != sources[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(question, query, count, truncated, Object.hashAll(sources));
}

/// Parses the value of the `ask` key; null = no ask structure. Never throws.
///
/// When [body] is given, the question must equal the body up to the first
/// [askSeparator] (or the whole body when there is no excerpt), and the body
/// must fit 24 KiB; otherwise the key is ignored and the body is read as an
/// ordinary message.
AskRequest? parseAskRequest(Object? raw, {Object? body}) {
  if (raw is! Map || raw['v'] != askVersion) return null;
  try {
    if (utf8.encode(jsonEncode(raw)).length > maxAskObjectBytes) return null;
  } on JsonUnsupportedObjectError {
    return null;
  }
  final question = raw['question'];
  final query = raw['query'] ?? '';
  final count = raw['count'];
  final truncated = raw['truncated'];
  final rawSources = raw['sources'] ?? const [];
  if (question is! String ||
      question.trim().isEmpty ||
      question.length > maxAskQuestionLength ||
      // The separator ends the question in the body.
      question.contains(askSeparator)) {
    return null;
  }
  if (query is! String || query.length > maxAskQueryLength) return null;
  if (count is! int || count < 0 || count > maxAskMessages) return null;
  if (truncated is! bool) return null;
  if (rawSources is! List || rawSources.length > maxAskSources) return null;
  final sources = <AskSourceRef>[];
  final seen = <String>{};
  for (final s in rawSources) {
    final source = AskSourceRef.fromJson(s);
    if (source == null || !seen.add(source.conversationId)) return null;
    sources.add(source);
  }
  if (sources.fold<int>(0, (sum, s) => sum + s.count) > maxAskMessages) {
    return null;
  }
  if (body != null && askQuestionOfBody(body) != question) return null;
  return AskRequest(
    question: question,
    query: query,
    count: count,
    truncated: truncated,
    sources: sources,
  );
}

/// The question part of an `ask:` body (up to the first separator), or null
/// when [body] is not a string within 24 KiB.
String? askQuestionOfBody(Object? body) {
  if (body is! String || body.length > maxAskBodyBytes) return null;
  if (utf8.encode(body).length > maxAskBodyBytes) return null;
  final at = body.indexOf(askSeparator);
  return at < 0 ? body : body.substring(0, at);
}

/// The body of an `ask:` message: the question alone when [lines] is empty,
/// else question, separator, the header `[History excerpt: N messages]` and
/// one line per message (newlines already replaced by the caller's line
/// formatter). Throws [ArgumentError] above 24 KiB or for a question a
/// receiver would not accept.
String composeAskBody(String question, List<String> lines) {
  if (question.trim().isEmpty ||
      question.length > maxAskQuestionLength ||
      question.contains(askSeparator)) {
    throw ArgumentError.value(question.length, 'question', 'invalid question');
  }
  if (lines.any((l) => l.contains('\n'))) {
    throw ArgumentError.value(lines.length, 'lines', 'a line has a newline');
  }
  final body = lines.isEmpty
      ? question
      : '$question$askSeparator[History excerpt: ${lines.length} '
            '${lines.length == 1 ? 'message' : 'messages'}]\n'
            '${lines.join('\n')}';
  if (utf8.encode(body).length > maxAskBodyBytes) {
    throw ArgumentError.value(body.length, 'body', 'above 24 KiB');
  }
  return body;
}
