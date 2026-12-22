import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice;
  late CallTypeBot bot;
  const group = '00000000-0000-4000-8000-0000000000c0';
  String image(List<int> bytes) =>
      'data:image/png;base64,${base64Encode(bytes)}';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jay_data_images_');
    api = await FakeApi.start();
    hub = FakeHub();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.keyBundles[alice.id] = await alice.keyBundle();
    api.handles['CT-AAAA-0001'] = alice.id;
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: (_) {},
      sendRetryDelay: Duration.zero,
    );
    bot.mediaTools = BotMediaTools.disabled();
    await bot.onMessage((_) async {});
  });
  tearDown(() async {
    await bot.close();
    await alice.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<List<Map<String, dynamic>>> read({bool inGroup = false}) async => [
    for (final call in hub.calls(
      inGroup ? 'SendReliableGroupFanout' : 'SendReliableDirectFanout',
    ))
      await alice.readPayload(
        bot.deviceId,
        (call[3] as Map<String, String>)[alice.id]!,
      ),
  ];

  test(
    'send extracts multiple images as real E2E files, text stays readable',
    () async {
      await bot.send(
        to: 'CT-AAAA-0001',
        text:
            'A plot ![one](${image([1, 2, 3])}) and ${image([4, 5])}\n'
            '![remote](https://example.test/plot.png)',
      );
      final payloads = await read();
      expect(payloads.map((p) => p['type']), ['file', 'file', 'text']);
      final first = BotAttachment.fromInlineBody(payloads[0]['body'])!;
      final second = BotAttachment.fromInlineBody(payloads[1]['body'])!;
      expect(await first.readBytes(maxBytes: 1024), [1, 2, 3]);
      expect(await second.readBytes(maxBytes: 1024), [4, 5]);
      expect(payloads.last['body'], contains('https://example.test/plot.png'));
      expect(payloads.last['body'], isNot(contains('base64')));
      expect(
        dir.listSync().where((f) => f.path.contains('.data-image-')),
        isEmpty,
      );
      expect(
        api.uploads,
        isEmpty,
        reason: 'Small images follow the existing inline path',
      );
    },
  );

  test('image-only reply returns the id of its actual attachment', () async {
    final sent = await bot.send(
      to: 'CT-AAAA-0001',
      text: '![one](${image([9, 8])})',
    );
    final payload = (await read()).single;
    expect(payload['id'], sent.id);
    expect(payload['type'], 'file');
  });

  test(
    'final edits extract once, interim previews never send an attachment',
    () async {
      final sent = await bot.send(to: 'CT-AAAA-0001', text: 'Working');
      final text = 'Done ![x](${image([7, 6, 5])})';
      await sent.edit(text, interim: true);
      await sent.edit(text);
      await sent.edit(text);
      final payloads = await read();
      expect(payloads.where((p) => p['type'] == 'file'), hasLength(1));
      expect(payloads.where((p) => p['type'] == 'edit').map((p) => p['body']), [
        'Done [image]',
        'Done',
        'Done',
      ]);
    },
  );

  test(
    'invalid base64 is a placeholder, never a text wall or attachment',
    () async {
      await bot.send(
        to: 'CT-AAAA-0001',
        text: 'oops ![x](data:image/png;base64,%%%)',
      );
      final payload = (await read()).single;
      expect(payload['type'], 'text');
      expect(payload['body'], 'oops [image]');
    },
  );

  test(
    'group images retain their thread instead of leaking to main chat',
    () async {
      api.groups[group] = [alice.id, bot.deviceId];
      await bot.send(to: group, threadRoot: 'root', text: image([1, 2, 3]));
      final payload = (await read(inGroup: true)).single;
      expect(payload['type'], 'file');
      expect(payload['groupId'], group);
      expect(payload['thread'], {'v': 1, 'root': 'root'});
    },
  );
}
