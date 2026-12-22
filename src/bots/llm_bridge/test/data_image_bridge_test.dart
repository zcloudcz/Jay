import 'dart:convert';
import 'package:llm_bridge/llm_bridge.dart';
import 'package:llm_bridge/src/jay_glue.dart';
import 'package:test/test.dart';
import '../../calltype_bot/test/data_image_bridge_harness.dart';
import 'support/fakes.dart';

void main() {
  for (final mode in [0, 1, 2]) {
    final progress = mode > 0;
    final fallback = mode == 2;
    test(
      'large data image through LLM bridge and E2E runtime, progress=$progress fallback=$fallback',
      () async {
        final h = DataImageBridgeHarness();
        await h.start();
        h.hub.rejectFinalEdit = fallback;
        addTearDown(h.close);
        final provider = FakeProvider();
        provider.scripts.add(() async* {
          if (progress) await h.hub.firstSend.future;
          yield h.answer;
        });
        final history = await HistoryStore.open(
          '${h.dir.path}/history',
          base64Decode(base64Encode(List.filled(32, 1))),
          cap: 20,
        );
        final bridge = LlmBridge(
          provider: provider,
          history: history,
          displayName: 'Test',
          systemPrompt: 'Test',
          progressAfter: progress
              ? const Duration(milliseconds: 500)
              : Duration.zero,
          editInterval: const Duration(milliseconds: 500),
        );
        await runJayGlue(
          h.bot,
          bridge: bridge,
          allowedIds: {h.alice.id: 'CT-AAAA-0001'},
          ackReactions: false,
          log: (_) {},
        );
        await h.deliverAndCheck(progress: progress && !fallback);
        expect(h.hub.rejected, fallback ? 4 : 0);
      },
    );
  }
}
