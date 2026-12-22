import 'dart:convert';
import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/messaging/data_images.dart';
import 'package:test/test.dart';

void main() {
  test('complete images stay together before bounded prose chunks', () {
    final data = 'data:image/png;base64,${base64Encode(List.filled(6000, 1))}';
    final chunks = splitBotReply('Before ![plot]($data) after ${'x' * 9000}');
    expect(chunks, hasLength(3));
    final extracted = extractDataImages(chunks.first);
    expect(extracted.images.single.bytes, List.filled(6000, 1));
    expect(extracted.text, startsWith('Before  after'));
    expect(chunks.skip(1).every((s) => s.length <= 4000), isTrue);
    expect(chunks.skip(1).any((s) => s.contains('base64')), isFalse);
  });
  test(
    'per-answer image count cap survives chunking and remote links survive',
    () {
      final data = 'data:image/png;base64,AQID';
      final chunks = splitBotReply(
        '${List.filled(10, data).join(' ')} remote https://example.test/x.png',
      );
      final extracted = extractDataImages(chunks.first);
      expect(extracted.images, hasLength(maxDataImages));
      expect(extracted.rejected, 2);
      expect(extracted.text, contains('https://example.test/x.png'));
      expect(splitBotReply('aaa bbb ccc ddd', limit: 8), [
        'aaa bbb',
        'ccc ddd',
      ]);
      expect(() => splitBotReply('x', limit: 0), throwsArgumentError);
    },
  );
}
