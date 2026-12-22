import 'dart:convert';
import 'dart:typed_data';

/// Data images belong on the attachment channel, never in a text bubble.
/// Limits apply before base64 allocation and across the whole answer.
const maxDataImageBytes = 8 * 1024 * 1024;
const maxDataImages = 8;
const maxDataImagesTotalBytes = 16 * 1024 * 1024;

class DataImage {
  const DataImage({required this.mime, required this.bytes});
  final String mime;
  final Uint8List bytes;

  String get extension => switch (mime) {
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    'image/avif' => 'avif',
    'image/bmp' => 'bmp',
    'image/tiff' => 'tiff',
    'image/heic' => 'heic',
    'image/svg+xml' => 'svg',
    _ => 'bin',
  };
}

class DataImages {
  const DataImages(this.text, this.images, this.rejected);
  final String text;
  final List<DataImage> images;
  final int rejected;
}

// A single pass finds either a complete markdown image or a bare URL. No
// HTTP URL is matched, and a malformed image is still hidden from text.
// Markdown payloads may span lines: matching the entire wrapper first keeps a
// decodable first line from becoming a truncated image and leaking the rest.
final _images = RegExp(
  r'!\[[^\]\r\n]*\]\(\s*<?data:image/[^)>]*>?\s*\)'
  // Recognize a base64 boundary even when prose follows punctuation without
  // whitespace. The fallback still hides malformed/non-base64 image payloads.
  r'|data:image/[a-z0-9.+-]+;base64,[a-z0-9+/_=-]+'
  r'(?=$|[\s<>\)\]"\x27`.,;:!?}])'
  r'|data:image/(?:[^\s<>\)\]"\x27`]*[^\s<>\)\]"\x27`.,;:!?}])?',
  caseSensitive: false,
);
final _header = RegExp(
  r'^data:(image/[a-z0-9.+-]+);base64,',
  caseSensitive: false,
);

/// Original ranges let rich text preserve mention offsets around rejected URLs.
Iterable<RegExpMatch> dataImageRanges(String text) => _images.allMatches(text);

/// A display-only fallback for old messages, backups and bot edits. It does
/// not decode anything (including oversized or malformed base64).
String collapseDataImages(String text) => text.replaceAll(_images, '[image]');

/// Extracts base64 image URLs, preserving image order and surrounding text.
/// Unsupported encodings, empty data, too many images and oversize inputs
/// become short placeholders rather than leaking raw base64 to recipients.
DataImages extractDataImages(
  String text, {
  int maxBytes = maxDataImageBytes,
  int maxImages = maxDataImages,
  int maxTotalBytes = maxDataImagesTotalBytes,
}) {
  if (maxBytes < 0 || maxImages < 0 || maxTotalBytes < 0) {
    throw ArgumentError('Image limits must not be negative');
  }
  final images = <DataImage>[];
  var rejected = 0;
  var total = 0;
  var found = false;
  final clean = text.replaceAllMapped(_images, (match) {
    found = true;
    final token = match[0]!;
    final start = token.toLowerCase().indexOf('data:image/');
    var url = token.substring(start);
    if (token.startsWith('![')) {
      url = url.replaceFirst(RegExp(r'>?\s*\)$'), '');
    }
    final header = _header.firstMatch(url);
    if (header != null && images.length < maxImages) {
      final available = maxTotalBytes - total;
      final cap = maxBytes < available ? maxBytes : available;
      final length = url.length - header.end;
      // 4*ceil(n/3) bounds the encoded representation before decoding. Allow
      // at most that much extra ASCII wrapping whitespace, but bound the raw
      // length BEFORE normalization so whitespace cannot cause unbounded work.
      final maxEncodedLength = 4 * ((cap + 2) ~/ 3);
      if (length > 0 && length <= 2 * maxEncodedLength) {
        final encoded = url
            .substring(header.end)
            .replaceAll(RegExp(r'[ \t\r\n]'), '');
        if (encoded.isEmpty || encoded.length > maxEncodedLength) {
          rejected++;
          return '[image]';
        }
        try {
          final bytes = base64Decode(encoded);
          if (bytes.isNotEmpty && bytes.length <= cap) {
            images.add(DataImage(mime: header[1]!.toLowerCase(), bytes: bytes));
            total += bytes.length;
            return '';
          }
        } on FormatException {
          // Invalid agent output must not turn a reply into a base64 wall.
        }
      }
    }
    rejected++;
    return '[image]';
  });
  return DataImages(
    found ? clean.trim() : text,
    List.unmodifiable(images),
    rejected,
  );
}
