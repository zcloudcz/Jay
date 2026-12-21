import 'package:calltype/core/network/call_audio.dart';
import 'package:calltype/features/calls/audio_output_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../core/network/call_audio_test.dart' show FakeAudioPlatform;
import '../../helpers/localized_app.dart';

void main() {
  for (final supported in [false, true]) {
    testWidgets(
      'audio output follows media and headsets, supported=$supported',
      (tester) async {
        final platform = FakeAudioPlatform();
        final router = CallAudioRouter(
          platform: platform,
          supported: supported,
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: router,
            child: localizedApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) =>
                      Wrap(children: [?audioOutputButton(context)]),
                ),
              ),
            ),
          ),
        );
        expect(find.byType(IconButton), findsNothing);
        await router.begin(video: false);
        await tester.pumpAndSettle();
        if (!supported) {
          expect(find.byType(IconButton), findsNothing);
          return;
        }
        await tester.tap(find.byIcon(Icons.phone_in_talk));
        await tester.pumpAndSettle();
        expect(router.output, CallAudioOutput.speaker);
        expect(platform.calls.last, 'speaker:true');
        platform.plug(true);
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.bluetooth_audio));
        await tester.pumpAndSettle();
        expect(find.text(l10nEn.callEarpiece), findsOneWidget);
        expect(find.text(l10nEn.callBluetooth), findsNWidgets(2));
        await tester.tap(
          find.byType(CheckedPopupMenuItem<CallAudioOutput>).first,
        );
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.phone_in_talk), findsOneWidget);
        expect(platform.calls.last, 'earpiece');
        // The system can keep the headset active after a speaker request.
        platform.route = CallAudioOutput.bluetooth;
        await tester.tap(find.byIcon(Icons.phone_in_talk));
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(
            CheckedPopupMenuItem<CallAudioOutput>,
            l10nEn.callSpeaker,
          ),
        );
        await tester.pumpAndSettle();
        expect(platform.calls.last, 'speaker:true');
        expect(find.byTooltip(l10nEn.callBluetooth), findsOneWidget);
        await tester.tap(find.byIcon(Icons.bluetooth_audio));
        await tester.pumpAndSettle();
        final checked = tester
            .widgetList<CheckedPopupMenuItem<CallAudioOutput>>(
              find.byType(CheckedPopupMenuItem<CallAudioOutput>),
            )
            .singleWhere((item) => item.checked);
        expect(checked.value, CallAudioOutput.bluetooth);
        await tester.tapAt(const Offset(700, 500));
        await tester.pumpAndSettle();
        router.end();
        await tester.pumpAndSettle();
        expect(find.byType(IconButton), findsNothing);
      },
    );
  }
}
