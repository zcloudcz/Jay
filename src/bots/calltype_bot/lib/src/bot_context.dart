// ---------------------------------------------------------------------------
// bot_context.dart - typed context, threads and `ask` for bot handlers
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md 1.3 (BotCanvas, BotContextItem) and
// 3.3 (BotAsk); arch-threads.md section 5 (BotThread).
//
// WHY typed items instead of text: a canvas, a group topic and an `ask`
// excerpt are written by members or supplied by the user, never by the bot's
// operator. Handing them to a bridge as separate items lets the bridge frame
// them as background material outside the operator's prompt (S18); mixing
// them into one string would make them look like instructions.
// ---------------------------------------------------------------------------

import 'package:calltype_core/messaging/ask.dart';

/// What a context item is.
enum ContextKind { spaceCanvas, channelCanvas, groupTopic, askExcerpt }

/// Who wrote a context item. There is deliberately no `owner` value: nothing
/// that arrives through a conversation carries the operator's authority.
enum ContextTrust {
  /// Written by members of the space, channel or group.
  members,

  /// Supplied by the person who sent the message (an `ask` excerpt).
  userSupplied,
}

/// One piece of untrusted background material for a turn.
class BotContextItem {
  const BotContextItem({
    required this.kind,
    required this.trust,
    required this.text,
    this.authorId,
    this.version,
    this.truncated = false,
  });

  final ContextKind kind;
  final ContextTrust trust;
  final String text;

  /// Identity (or device) id of the author when known.
  final String? authorId;

  /// Canvas or topic version; null for an `ask` excerpt.
  final int? version;

  /// The text was cut to the runtime's limit.
  final bool truncated;

  @override
  String toString() =>
      'BotContextItem(${kind.name}, ${trust.name}, v$version, '
      '${text.length} chars${truncated ? ', truncated' : ''})';
}

/// A verified canvas of a space or channel, cut to the context limit.
class BotCanvas {
  const BotCanvas({
    required this.scopeId,
    required this.text,
    required this.version,
    this.spaceId,
    this.editor,
    this.truncated = false,
  });

  /// Space id (space canvas) or channel group id (channel canvas).
  final String scopeId;
  final String text;

  /// Blob version; grows with every published edit.
  final int version;
  final String? spaceId;

  /// Identity id of the editor (display only, from the canvas content).
  final String? editor;
  final bool truncated;
}

/// The thread a message belongs to (arch-threads.md section 5).
class BotThread {
  const BotThread({
    required this.rootId,
    required this.title,
    required this.startedByBot,
    this.rootPreview,
  });

  /// Id of the root message; also the thread id.
  final String rootId;

  /// May be empty (implicit thread: the bot missed or never saw the start).
  final String title;

  /// This bot started the thread itself ([CallTypeBot.startThread]).
  final bool startedByBot;

  /// The sender's quote of the root, when the message carried one.
  final String? rootPreview;
}

/// A valid `ask` request (arch-canvas-search-ask.md 3.2/3.3): the question
/// and structure; the excerpt itself is a [BotContextItem] of kind
/// [ContextKind.askExcerpt].
class BotAsk {
  const BotAsk({
    required this.question,
    required this.query,
    required this.count,
    required this.truncated,
    required this.sources,
    required this.excerpt,
  });

  final String question;

  /// The filter part as the user typed it (may be empty).
  final String query;

  /// Number of excerpt messages.
  final int count;
  final bool truncated;
  final List<AskSourceRef> sources;

  /// The body after the separator line (empty when nothing was attached).
  final String excerpt;

  /// Parses the `ask` key of a 1:1 payload against its [body]; null when the
  /// key is missing or invalid (the body still carries everything, which is
  /// what an old bot reads).
  static BotAsk? parse(Object? raw, String body) {
    final request = parseAskRequest(raw, body: body);
    if (request == null) return null;
    final at = body.indexOf(askSeparator);
    return BotAsk(
      question: request.question,
      query: request.query,
      count: request.count,
      truncated: request.truncated,
      sources: List.unmodifiable(request.sources),
      excerpt: at < 0 ? '' : body.substring(at + askSeparator.length),
    );
  }
}

/// Default of `CANVAS_CONTEXT_CHARS`: characters of one canvas a turn gets.
const defaultCanvasContextChars = 8000;

/// Marker appended to a canvas that was cut.
const canvasTruncatedMarker = '[canvas truncated]';

/// Cuts [text] to at most [maxChars] characters, at the last line end inside
/// the limit when there is one, and appends [canvasTruncatedMarker] on its
/// own line. Returns the text unchanged when it fits.
({String text, bool truncated}) truncateCanvasText(String text, int maxChars) {
  if (maxChars <= 0 || text.length <= maxChars) {
    return (text: text, truncated: false);
  }
  var cut = text.lastIndexOf('\n', maxChars);
  if (cut <= 0) cut = maxChars;
  // Never split a surrogate pair (an emoji at the boundary).
  final unit = text.codeUnitAt(cut - 1);
  if (unit >= 0xD800 && unit <= 0xDBFF) cut--;
  final head = text.substring(0, cut).trimRight();
  return (text: '$head\n$canvasTruncatedMarker', truncated: true);
}
