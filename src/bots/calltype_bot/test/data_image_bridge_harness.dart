import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';
import 'package:drift/drift.dart';
import 'helpers.dart';

/// Real runtime and recipient decryption, shared by the two bridge regressions.
class DataImageBridgeHarness {
  late Directory dir;
  late FakeApi api;
  final hub = ImageTestHub();
  late FakeUser alice;
  late CallTypeBot bot;
  final bytes = List.generate(6000, (i) => i % 256);
  String get answer =>
      '![plot](data:image/png;base64,${base64Encode(bytes)})\n${'caption ' * 1200}';

  Future<void> start() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    dir = await Directory.systemTemp.createTemp('jay-image-bridge-');
    api = await FakeApi.start();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    api.handles['CT-AAAA-0001'] = alice.id;
    api.keyBundles[alice.id] = await alice.keyBundle();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: (_) {},
      sendRetryDelay: Duration.zero,
    );
    bot.mediaTools = BotMediaTools.disabled();
  }

  Future<void> deliverAndCheck({required bool progress}) async {
    hub.deliver(
      await alice.messageTo(bot.deviceId, api.botBundle, 'Draw a plot'),
    );
    await hub.done.future.timeout(const Duration(seconds: 20));
    final payloads = [
      for (final call in hub.calls('SendReliableDirectFanout'))
        await alice.readPayload(
          bot.deviceId,
          (call[3] as Map<String, String>)[alice.id]!,
        ),
    ];
    final files = payloads.where((p) => p['type'] == 'file').toList();
    expect(files, hasLength(1));
    final image = BotAttachment.fromInlineBody(files.single['body'])!;
    expect(await image.readBytes(maxBytes: 12000), bytes);
    final text = payloads
        .where((p) => p['type'] != 'file')
        .map((p) => p['body'] as String);
    expect(text.any((s) => s.contains('caption')), isTrue);
    expect(text.every((s) => s.length <= 4000), isTrue);
    expect(
      text.any(
        (s) =>
            s.contains('base64') ||
            s.contains(base64Encode(bytes).substring(4000, 4100)),
      ),
      isFalse,
    );
    expect(payloads.any((p) => p['type'] == 'edit'), progress);
  }

  Future<void> close() async {
    await bot.close();
    await alice.close();
    await api.close();
    await dir.delete(recursive: true);
  }
}

class ImageTestHub extends FakeHub {
  final firstSend = Completer<void>();
  final done = Completer<void>();
  bool rejectFinalEdit = false;
  int rejected = 0;
  @override
  Future<void> invoke(String method, [List<Object> args = const []]) async {
    if (rejectFinalEdit &&
        method.startsWith('SendReliableDirectFanout') &&
        calls('SendReliableDirectFanout').length == 2 &&
        rejected < 4) {
      rejected++;
      throw StateError('final edit unavailable');
    }
    await super.invoke(method, args);
    if (method.startsWith('SendReliableDirectFanout') &&
        !firstSend.isCompleted) {
      firstSend.complete();
    }
    if (method == 'AcknowledgeMessage' && !done.isCompleted) done.complete();
  }
}
