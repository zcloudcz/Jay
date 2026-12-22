import 'package:hermes_bridge/hermes_bridge.dart';
import 'package:test/test.dart';
import '../../calltype_bot/test/data_image_bridge_harness.dart';

void main() {
  for (final mode in [0, 1, 2]) {
    final progress = mode > 0;
    final fallback = mode == 2;
    test(
      'large data image through Hermes bridge and E2E runtime, progress=$progress fallback=$fallback',
      () async {
        final h = DataImageBridgeHarness();
        await h.start();
        h.hub.rejectFinalEdit = fallback;
        addTearDown(h.close);
        await runBridge(
          h.bot,
          allowedHandles: {'CT-AAAA-0001'},
          ackReactions: false,
          progress: progress
              ? const ProgressSettings(
                  after: Duration(milliseconds: 500),
                  editInterval: Duration(milliseconds: 500),
                )
              : ProgressSettings.never,
          backend: (text, {required conversationId}) async {
            if (progress) await h.hub.firstSend.future;
            return h.answer;
          },
          log: (_) {},
        );
        await h.deliverAndCheck(progress: progress && !fallback);
        expect(h.hub.rejected, fallback ? 4 : 0);
      },
    );
  }
}
