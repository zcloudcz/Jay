import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype_core/storage/database.dart' show Message;
import 'dart:convert';

import 'package:calltype/features/chat/data_images.dart';
import 'package:calltype/features/chat/link_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// 1x1 transparent PNG.
const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

void main() {
  test(
    'restored reply previews collapse before truncation and preserve adjacent links',
    () {
      final message = Message(
        id: 'saved',
        conversationId: 'chat',
        senderId: 'peer',
        type: 'text',
        body:
            'look ![old](data:image/unknown;base64,${'A' * 1000000}) https://example.org',
        status: 'sent',
        createdAt: DateTime.utc(2026),
        forwarded: false,
        deleted: false,
      );
      expect(
        ChatController.replyPreviewOf(message),
        'look [image] https://example.org',
      );
    },
  );

  test('legacy malformed URLs preserve offsets and links beyond the image', () {
    final body =
        'a DATA:image/unknown;base64,${'!' * 1000000} @Buddy https://example.org';
    final parts = splitDataImages(body)!;
    expect(
      parts.map((p) => p.text).join(),
      'a [image] @Buddy https://example.org',
    );
    expect(parts.last.offset, body.indexOf(' @Buddy'));
    expect(
      splitDataImages(
        'data:image/png;base64,${'A' * 1000}!${'B' * 1000}',
      )!.single.text,
      '[image]',
    );
  });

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
    expect(parts!.single.text, '[image]');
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
