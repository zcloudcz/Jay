import 'package:calltype_core/messaging/data_images.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../media/media_image_cache.dart';

// ---------------------------------------------------------------------------
// data_images.dart - inline data: URL images in message text
// ---------------------------------------------------------------------------
// Some bots answer with markdown images that carry the picture itself as a
// data URL (`![x](data:image/png;base64,...)`). Shown as text this is a wall
// of base64. The text is split into text and image parts; the images are
// decoded once and shown inline. Nothing is fetched: a data URL is already
// inside the end-to-end encrypted message.
// ---------------------------------------------------------------------------

/// Largest base64 payload decoded (about 15 MB of image data).
const maxDataImageBase64 = 20 * 1024 * 1024;

// Extraction of NEW bot replies preserves punctuation after a valid prefix.
// Legacy display is deliberately conservative for malformed tokens: hiding
// only their valid prefix would leave a large invalid payload in the bubble.
final _legacyDataImage = RegExp(
  r'!\[[^\]\r\n]*\]\(\s*<?data:image/[^)>]*>?\s*\)'
  r'|data:image/[^\s<>\)\]"\x27`]*',
  caseSensitive: false,
);

final _dataImage = RegExp(
  r'!\[([^\]\n]*)\]\(\s*data:image/(?:png|jpe?g|gif|webp|bmp);base64,([A-Za-z0-9+/=\s]+?)\s*\)'
  r'|data:image/(?:png|jpe?g|gif|webp|bmp);base64,([A-Za-z0-9+/=]{64,})(?=$|[\s<>\)\]"\x27`])',
);

/// One piece of a message text: either text (with its offset in the whole
/// text) or a decoded image.
class DataTextPart {
  const DataTextPart.text(this.text, this.offset) : image = null, alt = '';
  const DataTextPart.image(this.image, this.alt) : text = '', offset = 0;

  final String text;
  final int offset;
  final Uint8List? image;
  final String alt;

  bool get isImage => image != null;
}

/// Splits [text] at data URL images. Null when the text has none, so the
/// caller keeps its normal path. A payload that does not decode or is too
/// large becomes the short text "[image]" instead of the raw base64.
List<DataTextPart>? splitDataImages(String text) {
  if (!text.toLowerCase().contains('data:image/')) return null;
  final matches = _dataImage.allMatches(text).toList();

  final parts = <DataTextPart>[];
  var pos = 0;
  // Hide entire malformed/unsupported legacy tokens, not only a decodable
  // prefix. Each surviving span keeps its original offset for mentions.
  void gap(int end) {
    final start = pos;
    for (final m in _legacyDataImage.allMatches(text.substring(start, end))) {
      if (pos < start + m.start) {
        parts.add(DataTextPart.text(text.substring(pos, start + m.start), pos));
      }
      parts.add(DataTextPart.text('[image]', start + m.start));
      pos = start + m.end;
    }
    if (pos < end) parts.add(DataTextPart.text(text.substring(pos, end), pos));
  }

  var remaining = maxDataImageBase64;
  var count = 0;
  for (final m in matches) {
    if (m.start > pos) gap(m.start);
    final payload = (m.group(2) ?? m.group(3) ?? '').replaceAll(
      RegExp(r'\s'),
      '',
    );
    Uint8List? bytes;
    if (payload.length <= remaining && count++ < maxDataImages) {
      remaining -= payload.length;
      try {
        bytes = base64.decode(base64.normalize(payload));
      } on FormatException {
        bytes = null;
      }
    }
    final alt = (m.group(1) ?? '').trim();
    if (bytes != null && bytes.isNotEmpty) {
      parts.add(DataTextPart.image(bytes, alt));
    } else {
      parts.add(DataTextPart.text('[image]', m.start));
    }
    pos = m.end;
  }
  if (pos < text.length) gap(text.length);
  if (parts.length == 1 && parts.single.text == text) return null;
  return parts;
}

/// Inline image of a message; a tap shows it full screen.
class DataImageView extends StatelessWidget {
  const DataImageView(this.bytes, {super.key, this.alt = ''});

  final Uint8List bytes;
  final String alt;

  @override
  Widget build(BuildContext context) {
    final image = ScopedMediaImage(
      Image.memory(
        bytes,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        semanticLabel: alt.isEmpty ? null : alt,
        errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: GestureDetector(
        onTap: () => showDialog<void>(
          context: context,
          builder: (dialog) => Dialog(
            insetPadding: const EdgeInsets.all(12),
            child: InteractiveViewer(
              child: GestureDetector(
                onTap: () => Navigator.of(dialog).pop(),
                child: ScopedMediaImage(
                  Image.memory(bytes, fit: BoxFit.contain),
                ),
              ),
            ),
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360, maxHeight: 360),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: image,
          ),
        ),
      ),
    );
  }
}
