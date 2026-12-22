import 'dart:convert';

import 'package:calltype_core/messaging/data_images.dart';
import 'package:hermes_bridge/hermes_bridge.dart' show splitMessage;
import 'package:test/test.dart';

void main() {
  test('wrapped markdown reaches runtime whole before bridge chunking', () {
    final bytes = List.filled(6000, 7);
    final line = base64Encode(bytes.sublist(0, 60));
    final wrapped = List.filled(100, line).join('\r\n');
    final markdown = '![plot](data:image/png;base64,$wrapped)';
    final prose =
        'Before  after ![remote](https://example.test/plot.png) '
        '${'z' * 9000}';
    final chunks = splitMessage(
      prose.replaceFirst('Before ', 'Before $markdown'),
    );
    final extracted = chunks.map(extractDataImages).toList();
    expect(chunks.first.startsWith('$markdown\n'), isTrue);
    expect(extracted.first.images.single.bytes, bytes);
    expect(extracted.first.rejected, 0);
    expect(extracted.skip(1).every((part) => part.images.isEmpty), isTrue);
    expect(extracted.map((part) => part.text), splitMessage(prose));
    expect(extracted.every((part) => part.text.length <= 4000), isTrue);
  });
}
