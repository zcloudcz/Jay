import 'package:calltype_core/messaging/data_images.dart';

bool hasBotDataImages(String text) => dataImageRanges(text).isNotEmpty;

/// Separate complete data images BEFORE splitting the remaining prose. The
/// first chunk carries them together into CallTypeBot's single bounded sendFile
/// extractor, retaining its per-answer count/byte caps and edit retry receipts.
/// The encoded prefix is never sent as text; only the prose obeys [limit].
List<String> splitBotReply(String text, {int limit = 4000}) {
  if (limit < 1) throw ArgumentError.value(limit, 'limit');
  final images = <String>[];
  final prose = StringBuffer();
  var start = 0;
  for (final image in dataImageRanges(text)) {
    prose.write(text.substring(start, image.start));
    images.add(image[0]!);
    start = image.end;
  }
  prose.write(text.substring(start));
  final chunks = <String>[];
  var rest = prose.toString().trim();
  while (rest.length > limit) {
    var cut = rest.lastIndexOf('\n', limit);
    if (cut < limit ~/ 2) cut = rest.lastIndexOf(' ', limit);
    if (cut < limit ~/ 2) cut = limit;
    chunks.add(rest.substring(0, cut).trimRight());
    rest = rest.substring(cut).trimLeft();
  }
  if (rest.isNotEmpty) chunks.add(rest);
  if (images.isNotEmpty) {
    final prefix = images.join('\n');
    if (chunks.isEmpty) return [prefix];
    chunks[0] = '$prefix\n${chunks[0]}';
  }
  return chunks;
}
