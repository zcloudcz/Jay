import 'dart:convert';

import 'package:calltype_protocol/messaging/data_images.dart';
import 'package:test/test.dart';

void main() {
  String url(List<int> bytes, [String mime = 'image/png']) =>
      'data:$mime;base64,${base64Encode(bytes)}';

  test(
    'extracts markdown and bare images in order, preserves remote links',
    () {
      final result = extractDataImages(
        'First ![plot](${url([1, 2, 3])}) then ${url([4, 5], 'image/jpeg')}\n'
        '![remote](https://example.test/chart.png)',
      );
      expect(result.images.map((i) => i.bytes), [
        [1, 2, 3],
        [4, 5],
      ]);
      expect(result.images.map((i) => i.extension), ['png', 'jpg']);
      expect(
        result.text,
        'First  then \n![remote](https://example.test/chart.png)',
      );
      expect(result.rejected, 0);
    },
  );

  test('wrapped markdown is extracted whole, including display ranges', () {
    for (final separator in ['\n', '\r\n', ' \t\r\n']) {
      for (final angle in [false, true]) {
        final data = 'data:image/png;base64,AQID${separator}BAUG';
        final markdown = '![plot](${angle ? '<$data>' : data})';
        final text =
            'Before $markdown after\n'
            '![remote](https://example.test/chart.png)';
        final result = extractDataImages(text, maxBytes: 6);
        expect(result.images.single.bytes, [1, 2, 3, 4, 5, 6]);
        expect(result.rejected, 0);
        expect(
          result.text,
          'Before  after\n![remote](https://example.test/chart.png)',
        );
        expect(
          collapseDataImages(text),
          'Before [image] after\n![remote](https://example.test/chart.png)',
        );
        expect(dataImageRanges(text).single[0], markdown);
      }
    }
  });

  test('wrapped malformed and oversized payloads never decode a prefix', () {
    for (final payload in [
      'AQID\n%%%bad',
      'AQID\nBAUGBwgJ',
      'AQID${' ' * 100}BAUG',
      'AQID\u00a0BAUG',
    ]) {
      final result = extractDataImages(
        'Before ![plot](data:image/png;base64,$payload) after',
        maxBytes: 6,
      );
      expect(result.images, isEmpty);
      expect(result.rejected, 1);
      expect(result.text, 'Before [image] after');
    }
  });

  test('wrapped images retain order, count and aggregate byte limits', () {
    const text =
        '![a](data:image/png;base64,AQID\nBAUG) '
        '![b](data:image/jpeg;base64,BwgJ\nCgsM)';
    final all = extractDataImages(text);
    expect(all.images.map((image) => image.bytes), [
      [1, 2, 3, 4, 5, 6],
      [7, 8, 9, 10, 11, 12],
    ]);
    expect(all.images.map((image) => image.extension), ['png', 'jpg']);
    expect(all.text, '');
    for (final limited in [
      extractDataImages(text, maxImages: 1),
      extractDataImages(text, maxTotalBytes: 11),
    ]) {
      expect(limited.images.single.bytes, [1, 2, 3, 4, 5, 6]);
      expect(limited.rejected, 1);
      expect(limited.text, '[image]');
    }
  });

  test('bare images preserve punctuation and sentence boundaries', () {
    for (final suffix in ['.', ',', ';', ':', '!', '?', '...', '?!', '}']) {
      final text = 'See ${url([1, 2, 3])}$suffix Next sentence.';
      final result = extractDataImages(text);
      expect(result.images.single.bytes, [1, 2, 3]);
      expect(result.text, 'See $suffix Next sentence.');
      expect(collapseDataImages(text), 'See [image]$suffix Next sentence.');
      final range = dataImageRanges(text).single;
      expect(text.substring(range.start, range.end), url([1, 2, 3]));
    }
    final result = extractDataImages(
      '(${url([1])}), "${url([2, 3])}" and ${url([4, 5, 6])}.',
    );
    expect(result.images.map((image) => image.bytes), [
      [1],
      [2, 3],
      [4, 5, 6],
    ]);
    expect(result.text, '(), "" and .');
    for (final prose in ['.Next sentence.', ',then more', ';next', '!Next']) {
      final result = extractDataImages('See ${url([1, 2, 3])}$prose');
      expect(result.images.single.bytes, [1, 2, 3]);
      expect(result.text, 'See $prose');
      expect(
        collapseDataImages('See ${url([1, 2, 3])}$prose'),
        'See [image]$prose',
      );
    }
    final invalid = extractDataImages(
      'Bad data:image/png;base64,%%%bad. Next.',
    );
    expect(invalid.images, isEmpty);
    expect(invalid.text, 'Bad [image]. Next.');
  });

  test('invalid, empty and unsupported image encodings collapse', () {
    for (final data in [
      'data:image/png;base64,%%%bad',
      'data:image/png;base64,',
      'data:image/svg+xml,%3Csvg%3E',
    ]) {
      final result = extractDataImages('hello ![x]($data)');
      expect(result.images, isEmpty);
      expect(result.text, 'hello [image]');
      expect(result.rejected, 1);
    }
  });

  test('caps exact bytes before decode, including base64 padding', () {
    expect(extractDataImages(url([1, 2, 3]), maxBytes: 3).images, hasLength(1));
    final result = extractDataImages(url([1, 2, 3, 4]), maxBytes: 3);
    expect(result.images, isEmpty);
    expect(result.text, '[image]');
    expect(result.rejected, 1);
  });

  test('caps image count and total decoded bytes across one answer', () {
    final text = '${url([1, 2])} ${url([3, 4])} ${url([5, 6])}';
    final count = extractDataImages(text, maxImages: 1);
    expect(count.images, hasLength(1));
    expect(count.rejected, 2);
    final total = extractDataImages(text, maxTotalBytes: 3);
    expect(total.images.single.bytes, [1, 2]);
    expect(total.rejected, 2);
  });

  test('display fallback never decodes even huge old-bot messages', () {
    final huge = 'A' * (maxDataImageBytes * 2);
    final text = 'before ![x](data:image/png;base64,$huge) after';
    expect(collapseDataImages(text), 'before [image] after');
    expect(
      collapseDataImages('data:text/plain;base64,QQ=='),
      'data:text/plain;base64,QQ==',
    );
  });

  test('case, angle markdown, ordinary whitespace and text are preserved', () {
    final result = extractDataImages('![x](<DATA:IMAGE/PNG;base64,AQID>)');
    expect(result.images.single.bytes, [1, 2, 3]);
    expect(result.text, '');
    const plain = '  hi https://example.test/data:image.png\n';
    expect(extractDataImages(plain).text, plain);
    expect(extractDataImages(plain).images, isEmpty);
  });
}
