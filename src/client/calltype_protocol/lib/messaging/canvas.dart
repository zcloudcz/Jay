/// Content of a `canvas` blob: one Markdown document per space and per
/// channel (docs/superpowers/specs/2026-12-09-spaces/arch-canvas-search-ask.md
/// section 1.1).
///
/// WHY every limit is in bytes of the serialized form: the canonical JSON of
/// the content is what gets sealed, and escaping (quotes, backslashes,
/// control characters) can make it several times larger than the text. A
/// character counter would let a text through that the server then refuses
/// with 413; checking [CanvasContent.encodedBytes] against
/// [maxCanvasContentBytes] on the device makes that impossible (the editor
/// reports `tooLong` instead).
library;

import 'dart:convert';

import 'space_state.dart' show canonicalJsonBytes, isCanonicalSpaceId;

/// Content version. Another value is refused.
const canvasContentVersion = 1;

/// The only format of v1. Another value is kept and shown as plain text.
const canvasFormatMarkdown = 'markdown';

/// UTF-8 bytes of `text` (192 KiB).
const maxCanvasTextBytes = 196608;

/// Serialized `content` JSON (240 KiB). With the blob envelope (author,
/// signature: under 1 KiB), padding to 1 KiB and 28 bytes of AEAD overhead
/// the ciphertext stays below the 256 KiB slot.
const maxCanvasContentBytes = 245760;

/// Longest change summary in characters ...
const maxCanvasSummaryLength = 120;

/// ... and in UTF-8 bytes.
const maxCanvasSummaryBytes = 480;

/// Longest `format` token; anything longer is not a format.
const _maxFormatLength = 32;

/// Why a canvas cannot be published as it is.
enum CanvasLimitError { textTooLong, summaryTooLong, contentTooLong, invalid }

class CanvasContent {
  const CanvasContent({
    required this.text,
    required this.editedAt,
    required this.editor,
    this.summary,
    this.format = canvasFormatMarkdown,
  });

  /// `markdown` in v1. Readers show any other value as plain text.
  final String format;

  /// Markdown text; empty = cleared.
  final String text;

  /// Milliseconds since epoch on the editor's clock. Display only: the blob
  /// `version` orders edits.
  final int editedAt;

  /// Identity id of the editor (display; the authenticated author is the
  /// blob's `author` device).
  final String editor;

  /// Optional note about the change.
  final String? summary;

  /// True when readers should render Markdown.
  bool get isMarkdown => format == canvasFormatMarkdown;

  /// Canonical content map. Key order is part of the signed bytes.
  Map<String, dynamic> toJson() => {
    'v': canvasContentVersion,
    'format': format,
    'text': text,
    'editedAt': editedAt,
    'editor': editor,
    if (summary != null && summary!.isNotEmpty) 'summary': summary,
  };

  /// Size of the canonical JSON in UTF-8 bytes; must not exceed
  /// [maxCanvasContentBytes]. The editor checks it before sealing.
  int get encodedBytes => canonicalJsonBytes(toJson());

  /// Null when the canvas fits every limit, else the first failing one.
  CanvasLimitError? validate() {
    if (utf8.encode(text).length > maxCanvasTextBytes) {
      return CanvasLimitError.textTooLong;
    }
    final s = summary;
    if (s != null &&
        (s.length > maxCanvasSummaryLength ||
            utf8.encode(s).length > maxCanvasSummaryBytes)) {
      return CanvasLimitError.summaryTooLong;
    }
    if (encodedBytes > maxCanvasContentBytes) {
      return CanvasLimitError.contentTooLong;
    }
    if (fromJson(toJson()) == null) return CanvasLimitError.invalid;
    return null;
  }

  /// Parses received content; null when it is not a valid canvas.
  static CanvasContent? fromJson(Object? json) {
    if (json is! Map) return null;
    if (json['v'] != canvasContentVersion) return null;
    // Cheap bound first: a forged huge map must not be walked further.
    if (canonicalJsonBytes(json) > maxCanvasContentBytes) return null;
    final format = json['format'] ?? canvasFormatMarkdown;
    final text = json['text'];
    final editedAt = json['editedAt'];
    final editor = json['editor'];
    final summary = json['summary'];
    if (format is! String ||
        format.isEmpty ||
        format.length > _maxFormatLength) {
      return null;
    }
    if (text is! String || utf8.encode(text).length > maxCanvasTextBytes) {
      return null;
    }
    if (editedAt is! int || editedAt < 0) return null;
    if (!isCanonicalSpaceId(editor)) return null;
    if (summary != null &&
        (summary is! String ||
            summary.length > maxCanvasSummaryLength ||
            utf8.encode(summary).length > maxCanvasSummaryBytes)) {
      return null;
    }
    return CanvasContent(
      format: format,
      text: text,
      editedAt: editedAt,
      editor: editor as String,
      summary: summary as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CanvasContent &&
      other.format == format &&
      other.text == text &&
      other.editedAt == editedAt &&
      other.editor == editor &&
      other.summary == summary;

  @override
  int get hashCode => Object.hash(format, text, editedAt, editor, summary);
}
