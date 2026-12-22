import 'dart:convert';

import 'package:calltype/features/chat/data_images.dart';
import 'package:calltype/features/chat/link_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// 1x1 transparent PNG.
const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

void main() {
  test('plain text has no image parts', () {
    expect(splitDataImages('hello https://x.cz'), isNull);
  });

  test('markdown data image splits into text, image, text', () {
    final parts = splitDataImages(
      'Here:\n![chart](data:image/png;base64,$_png)\nDone',
    )!;
    expect(parts, hasLength(3));
    expect(parts[0].text, 'Here:\n');
    expect(parts[1].isImage, isTrue);
    expect(parts[1].alt, 'chart');
    expect(parts[1].image, base64.decode(_png));
    expect(parts[2].text, '\nDone');
    expect(
      parts[2].offset,
      'Here:\n![chart](data:image/png;base64,$_png)'.length,
    );
  });

  test('several images and a bare data URL', () {
    final bare = 'data:image/png;base64,$_png';
    final parts = splitDataImages(
      '![a](data:image/png;base64,$_png) and ![b](data:image/jpeg;base64,$_png) $bare',
    )!;
    expect(parts.where((p) => p.isImage), hasLength(3));
  });

  test('broken base64 becomes [image], never the raw payload', () {
    final parts = splitDataImages('![x](data:image/png;base64,@@@@)');
    // Not matched by the base64 alphabet: stays text without a decode.
    expect(parts, isNull);
    final bad = splitDataImages('![x](data:image/png;base64,AAAA=AAA)')!;
    expect(bad.single.text, '[image]');
  });

  testWidgets('a bot answer with a data image shows an image, not base64', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LinkifiedText(
            'Obrazek: ![img](data:image/png;base64,$_png) hotovo',
            linkColor: Colors.blue,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(DataImageView), findsOneWidget);
    expect(find.textContaining('base64'), findsNothing);
    expect(find.textContaining('Obrazek:'), findsOneWidget);
    expect(find.textContaining('hotovo'), findsOneWidget);
  });
}
