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
  test('wrapped markdown stays whole before bridge prose chunking', () {
    final bytes = List.filled(6000, 1);
    final encoded = base64Encode(bytes);
    final wrapped = [
      for (var start = 0; start < encoded.length; start += 64)
        encoded.substring(
          start,
          start + 64 < encoded.length ? start + 64 : encoded.length,
        ),
    ].join('\r\n');
    final markdown = '![plot](<data:image/png;base64,$wrapped>)';
    final prose =
        'Before  after ![remote](https://example.test/chart.png) '
        '${'x' * 9000}';
    final chunks = splitBotReply(
      prose.replaceFirst('Before ', 'Before $markdown'),
    );
    final extracted = chunks.map(extractDataImages).toList();
    expect(chunks.first, startsWith('$markdown\n'));
    expect(extracted.first.images.single.bytes, bytes);
    expect(extracted.first.rejected, 0);
    expect(extracted.skip(1).every((part) => part.images.isEmpty), isTrue);
    expect(extracted.map((part) => part.text), splitBotReply(prose));
    expect(extracted.every((part) => part.text.length <= 4000), isTrue);
    expect(extracted.any((part) => part.text.contains('base64')), isFalse);
  });

  test('wrapped invalid markdown is hidden whole after chunking', () {
    const markdown = '![bad](data:image/png;base64,AQID\n%%%bad)';
    final chunks = splitBotReply('Before $markdown after ${'x' * 9000}');
    final extracted = chunks.map(extractDataImages).toList();
    expect(chunks.first, startsWith('$markdown\n'));
    expect(extracted.first.images, isEmpty);
    expect(extracted.first.rejected, 1);
    expect(extracted.first.text, startsWith('[image]\nBefore  after'));
    expect(extracted.any((part) => part.text.contains('%%%bad')), isFalse);
    expect(extracted.skip(1).every((part) => part.text.length <= 4000), isTrue);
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
