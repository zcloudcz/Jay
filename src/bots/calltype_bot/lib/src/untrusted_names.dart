/// Names other people chose (profile names of members and peers), made safe
/// to stand inside a line of text an agent reads.
///
/// WHY in the runtime and not in each bridge: a profile name is free text
/// its owner sets, and every bridge interpolates it next to the
/// instructions of an authorized sender (`@Name (CT-...)`, `[from Name]`).
/// A name with a line break could start a line of its own that reads like
/// a header or an order. The server refuses such names on write, but rows
/// stored before that rule (and any other server) are cleaned here, at the
/// one place where names enter the bot.
library;

/// Longest name kept, in runes. Equal to the longest mention token
/// (`maxMentionToken`), so a cleaned name is always a valid token.
const maxProfileNameRunes = 64;

/// A handle (`CT-XXXX-XXXX`) anywhere in a text.
final _handleShape = RegExp(
  r'CT-[A-Z0-9]{4}-[A-Z0-9]{4}',
  caseSensitive: false,
);

/// Whether [name] contains something shaped like a handle. Such a name is
/// never shown NEXT to the member's real handle (`@Name (handle)`): the
/// reader could not tell which of the two is the identity.
bool nameLooksLikeHandle(String name) => _handleShape.hasMatch(name);

/// [raw] as one short line without characters that give a text structure:
///
/// - control characters, line and paragraph separators and every kind of
///   blank become ONE space (so a name never starts a new line);
/// - invisible format characters are dropped (bidi overrides that reorder
///   what a person sees, zero-width characters, Unicode "tag" characters
///   that carry text only a model reads). The zero-width joiners stay:
///   emoji and several scripts need them and they give no structure;
/// - square and angle brackets become round ones and a backtick becomes an
///   apostrophe: the bridges mark their own lines with `[...]`, and agents
///   read `<tag>` and code spans as structure;
/// - at most [maxProfileNameRunes] runes.
///
/// Null for null and for a name with nothing left.
String? safeProfileName(String? raw) {
  if (raw == null) return null;
  final out = <int>[];
  var pendingSpace = false;
  for (final rune in raw.runes) {
    if (_isDropped(rune)) continue;
    if (_isBlank(rune)) {
      pendingSpace = out.isNotEmpty;
      continue;
    }
    if (pendingSpace) {
      if (out.length >= maxProfileNameRunes - 1) break;
      out.add(0x20);
      pendingSpace = false;
    }
    if (out.length >= maxProfileNameRunes) break;
    out.add(_plain(rune));
  }
  return out.isEmpty ? null : String.fromCharCodes(out);
}

bool _isBlank(int r) =>
    r <= 0x20 ||
    (r >= 0x7F && r <= 0xA0) ||
    r == 0x1680 ||
    (r >= 0x2000 && r <= 0x200A) ||
    r == 0x2028 ||
    r == 0x2029 ||
    r == 0x202F ||
    r == 0x205F ||
    r == 0x3000;

bool _isDropped(int r) =>
    r == 0xAD ||
    r == 0x61C ||
    r == 0x180E ||
    r == 0x200B ||
    r == 0x200E ||
    r == 0x200F ||
    (r >= 0x202A && r <= 0x202E) ||
    (r >= 0x2060 && r <= 0x206F) ||
    r == 0xFEFF ||
    // Interlinear annotation marks and the replacement/object characters.
    (r >= 0xFFF9 && r <= 0xFFFC) ||
    // An unpaired surrogate (not text at all; breaks UTF-8 encoding).
    (r >= 0xD800 && r <= 0xDFFF) ||
    // Tag characters: invisible copies of ASCII.
    (r >= 0xE0000 && r <= 0xE007F);

int _plain(int r) => switch (r) {
  0x5B || 0x3C || 0xFF3B || 0xFF1C || 0x3010 => 0x28, // [ < and wide forms
  0x5D || 0x3E || 0xFF3D || 0xFF1E || 0x3011 => 0x29, // ] >
  0x60 => 0x27, // backtick
  _ => r,
};
