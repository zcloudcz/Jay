import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/network/call_audio.dart';
import '../../l10n/l10n.dart';

/// Absent until media starts, so Wrap reserves no space for an idle route.
Widget? audioOutputButton(BuildContext context) {
  final router = context.watch<CallAudioRouter?>();
  final current = router?.output;
  if (router == null || !router.supported || current == null) return null;
  final l = context.l10n;
  final outputs = router.outputs;
  IconData icon(CallAudioOutput route) => switch (route) {
    CallAudioOutput.earpiece => Icons.phone_in_talk,
    CallAudioOutput.speaker => Icons.volume_up,
    CallAudioOutput.bluetooth => Icons.bluetooth_audio,
  };
  String label(CallAudioOutput route) => switch (route) {
    CallAudioOutput.earpiece => l.callEarpiece,
    CallAudioOutput.speaker => l.callSpeaker,
    CallAudioOutput.bluetooth => l.callBluetooth,
  };

  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (outputs.length > 2)
        PopupMenuButton<CallAudioOutput>(
          tooltip: label(current),
          icon: Icon(icon(current)),
          iconSize: 28,
          padding: const EdgeInsets.all(14),
          onSelected: (route) {
            if (router.outputs.contains(route)) router.select(route);
          },
          itemBuilder: (_) => [
            for (final route in outputs)
              CheckedPopupMenuItem(
                value: route,
                checked: route == current,
                child: Text(label(route)),
              ),
          ],
        )
      else
        IconButton.filledTonal(
          tooltip: label(current),
          iconSize: 28,
          style: IconButton.styleFrom(minimumSize: const Size(56, 56)),
          icon: Icon(icon(current)),
          onPressed: outputs.length < 2
              ? null
              : () => router.select(
                  outputs.firstWhere((route) => route != current),
                ),
        ),
      const SizedBox(height: 4),
      Text(label(current), style: Theme.of(context).textTheme.labelSmall),
    ],
  );
}
