/// Mentions by name (spec 2026-12-15-mentions-and-channel-members.md,
/// section 2), shared by the app and the bot runtime.
///
/// A text message names the mentioned identities in `mentions` (ids, see
/// `agent_payload.dart`). The text itself says `@<whatever the SENDER calls
/// that identity>`, which no other device can map back to an id. The
/// additive `mentionTokens` list carries that mapping, so every viewer can
/// find the mention in the text and draw it with its OWN name for the
/// identity.
///
/// WHY tokens and not character offsets: the body is trimmed, edited and
/// re-sent by code that knows nothing about mentions, and every such step
/// would have to shift offsets. A token is found again in whatever the text
/// is now, and a token that is no longer there simply marks nothing.
///
/// Nothing here throws on wire input: a malformed entry is dropped and the
/// message still shows its text.
library;

import 'agent_payload.dart' show maxMentions;

/// Payload key of the token list.
const mentionTokensKey = 'mentionTokens';

/// Longest token (in runes). A display name is at most 64 characters.
const maxMentionToken = 64;

/// The text written after `@` in the body for one mentioned identity.
class MentionToken {
  const MentionToken({required this.id, required this.token});

  /// Identity id, lower-case.
  final String id;

  /// The text after the `@`, exactly as written (may contain spaces).
  final String token;

  Map<String, dynamic> toJson() => {'id': id, 'token': token};

  @override
  bool operator ==(Object other) =>
      other is MentionToken && other.id == id && other.token == token;

  @override
  int get hashCode => Object.hash(id, token);

  @override
  String toString() => 'MentionToken($id, $token)';
}

/// True when [token] may travel: not blank, one line, no leading or trailing
/// blank, at most [maxMentionToken] runes.
bool isValidMentionToken(String token) =>
    token.isNotEmpty &&
    token.trim() == token &&
    !token.contains('\n') &&
    !token.contains('\r') &&
    token.runes.length <= maxMentionToken;

/// `mentionTokens`: valid entries whose id is one of [mentions] (the parsed
/// `mentions` list), deduplicated, at most [maxMentions].
///
/// WHY the id must be in [mentions]: that list is what old clients and
/// bots act on, so a token can never mark somebody the message does not
/// mention for them.
List<MentionToken> parseMentionTokens(
  Object? raw, {
  required List<String> mentions,
}) {
  if (raw is! List) return const [];
  final result = <MentionToken>[];
  final seen = <String>{};
  for (final entry in raw) {
    if (result.length >= maxMentions) break;
    if (entry is! Map) continue;
    final rawId = entry['id'];
    final token = entry['token'];
    if (rawId is! String || token is! String) continue;
    final id = rawId.trim().toLowerCase();
    if (!mentions.contains(id) || !isValidMentionToken(token)) continue;
    if (!seen.add('$id\n${token.toLowerCase()}')) continue;
    result.add(MentionToken(id: id, token: token));
  }
  return result;
}

/// The wire form of [tokens]; invalid ones are left out.
List<Map<String, dynamic>> encodeMentionTokens(Iterable<MentionToken> tokens) =>
    [
      for (final t in tokens)
        if (isValidMentionToken(t.token)) t.toJson(),
    ];

/// One mention found in a text: `text.substring(start, end)` is `@token`.
class MentionSpan {
  const MentionSpan({required this.start, required this.end, required this.id});

  /// Index of the `@` (UTF-16 code units, like every Dart string index).
  final int start;

  /// Exclusive end of the token.
  final int end;

  /// The mentioned identity, lower-case.
  final String id;

  @override
  bool operator ==(Object other) =>
      other is MentionSpan &&
      other.start == start &&
      other.end == end &&
      other.id == id;

  @override
  int get hashCode => Object.hash(start, end, id);

  @override
  String toString() => 'MentionSpan($start..$end, $id)';
}

/// An identity an agent's `@Name` may resolve to, with the names it is
/// known by to everybody (profile name, handle).
class MentionTarget {
  const MentionTarget({required this.id, required this.names});

  final String id;
  final List<String> names;
}

final _wordChar = RegExp(r'[\p{L}\p{N}_]', unicode: true);
final _tailChar = RegExp(r'[\p{L}\p{N}_-]', unicode: true);

/// One code point of [text] at [index] (a surrogate pair stays whole).
String _charAt(String text, int index) {
  final unit = text.codeUnitAt(index);
  if (unit >= 0xD800 && unit <= 0xDBFF && index + 1 < text.length) {
    return text.substring(index, index + 2);
  }
  return text[index];
}

/// The code point ending right before [index].
String _charBefore(String text, int index) {
  final unit = text.codeUnitAt(index - 1);
  if (unit >= 0xDC00 && unit <= 0xDFFF && index >= 2) {
    return text.substring(index - 2, index);
  }
  return text[index - 1];
}

/// WHY not after a letter, a digit or another `@`: `a@b.cz` is an e-mail
/// address and `@@x` is not a mention. Punctuation may precede it
/// (`(@Ops)`, `ok,@Ops`): agents write that.
bool _opensMention(String text, int at) {
  if (at == 0) return true;
  final before = _charBefore(text, at);
  return before != '@' && !_wordChar.hasMatch(before);
}

/// WHY not before a letter, a digit, `_` or `-`: `@Hermes` must not fire
/// inside `@HermesBackup` or `@Hermes-2`, which may be another member.
bool _closesMention(String text, int end) =>
    end >= text.length || !_tailChar.hasMatch(_charAt(text, end));

typedef _Name = ({String folded, int length, String id});

/// Scans [text] for `@name` of [names]. At every `@` the LONGEST matching
/// name wins (`@Hermes Ops` before `@Hermes`); when that name belongs to
/// more than one identity nothing is marked there (ambiguous).
List<MentionSpan> _scan(String text, List<_Name> names) {
  if (names.isEmpty || !text.contains('@')) return const [];
  final ordered = [...names]..sort((a, b) => b.length.compareTo(a.length));
  final spans = <MentionSpan>[];
  var i = 0;
  while (i < text.length) {
    if (text.codeUnitAt(i) != 0x40 || !_opensMention(text, i)) {
      i++;
      continue;
    }
    String? id;
    var length = 0;
    var ambiguous = false;
    for (final name in ordered) {
      if (name.length < length) break;
      final end = i + 1 + name.length;
      if (end > text.length) continue;
      // WHY folded per candidate and not once for the whole text: lower-
      // casing can change a string's length, which would shift the offsets.
      if (text.substring(i + 1, end).toLowerCase() != name.folded) continue;
      if (!_closesMention(text, end)) continue;
      if (id == null) {
        id = name.id;
        length = name.length;
      } else if (id != name.id) {
        ambiguous = true;
      }
    }
    if (id == null) {
      i++;
      continue;
    }
    if (!ambiguous) {
      spans.add(MentionSpan(start: i, end: i + 1 + length, id: id));
    }
    i += 1 + length;
  }
  return spans;
}

List<_Name> _names(Iterable<({String id, String name})> entries) {
  final result = <_Name>[];
  final seen = <String>{};
  for (final e in entries) {
    final name = e.name.trim();
    if (name.isEmpty) continue;
    final id = e.id.toLowerCase();
    final folded = name.toLowerCase();
    if (!seen.add('$id\n$folded')) continue;
    result.add((folded: folded, length: name.length, id: id));
  }
  return result;
}

/// Where the mentions of a message are in its [text], in text order.
///
/// An identity of [mentions] with an entry in [tokens] is looked for by its
/// tokens only. One without (a sender that does not send tokens: an app
/// before 1.4.0, a bot) is looked for by [namesOf] (the names everybody
/// knows it by: profile name, handle), which is what those senders insert.
List<MentionSpan> locateMentions(
  String text, {
  required List<String> mentions,
  List<MentionToken> tokens = const [],
  Iterable<String> Function(String id)? namesOf,
}) {
  if (mentions.isEmpty) return const [];
  final withToken = {for (final t in tokens) t.id};
  return _scan(
    text,
    _names([
      for (final t in tokens)
        if (mentions.contains(t.id)) (id: t.id, name: t.token),
      if (namesOf != null)
        for (final id in mentions)
          if (!withToken.contains(id))
            for (final name in namesOf(id)) (id: id, name: name),
    ]),
  );
}

/// Resolves the `@Name` an agent wrote in [text] against [targets]: exact
/// name, case-insensitive, the longest name first, an ambiguous name (two
/// identities with it) resolves to nobody. The token of each result is the
/// text as written.
List<MentionToken> resolveTextMentions(
  String text,
  Iterable<MentionTarget> targets,
) {
  final spans = _scan(
    text,
    _names([
      for (final t in targets)
        for (final name in t.names) (id: t.id, name: name),
    ]),
  );
  final result = <MentionToken>[];
  final seen = <String>{};
  final ids = <String>{};
  for (final s in spans) {
    final token = text.substring(s.start + 1, s.end);
    if (!isValidMentionToken(token)) continue;
    if (!seen.add('${s.id}\n${token.toLowerCase()}')) continue;
    // The ids travel in `mentions`, which holds at most [maxMentions].
    if (!ids.contains(s.id) && ids.length >= maxMentions) continue;
    ids.add(s.id);
    result.add(MentionToken(id: s.id, token: token));
  }
  return result;
}

/// The distinct ids of [tokens], in order (the `mentions` list for them).
List<String> mentionIdsOf(Iterable<MentionToken> tokens) {
  final ids = <String>[];
  for (final t in tokens) {
    if (!ids.contains(t.id)) ids.add(t.id);
  }
  return ids;
}

/// [text] with every span replaced by `labelOf(id)`; a null label keeps the
/// text as written. [spans] must come from [locateMentions] for this text.
String replaceMentions(
  String text,
  List<MentionSpan> spans,
  String? Function(String id) labelOf,
) {
  if (spans.isEmpty) return text;
  final out = StringBuffer();
  var from = 0;
  for (final s in spans) {
    if (s.start < from || s.end > text.length) continue;
    out.write(text.substring(from, s.start));
    out.write(labelOf(s.id) ?? text.substring(s.start, s.end));
    from = s.end;
  }
  out.write(text.substring(from));
  return out.toString();
}
