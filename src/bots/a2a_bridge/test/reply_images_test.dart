import 'dart:convert';
import 'package:a2a_bridge/src/bridge.dart';
import 'package:test/test.dart';

void main() {
  test(
    'A2A splitting also retains the complete image for the common runtime',
    () {
      final image =
          '![plot](data:image/png;base64,${base64Encode(List.filled(6000, 42))})';
      final chunks = splitMessage('$image ${'caption ' * 1200}');
      expect(chunks.first, startsWith(image));
      expect(chunks.skip(1).every((s) => s.length <= maxReplyChars), isTrue);
      expect(splitMessage('aaa bbb ccc ddd', limit: 8), ['aaa bbb', 'ccc ddd']);
    },
  );
}
