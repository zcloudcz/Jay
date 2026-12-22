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
