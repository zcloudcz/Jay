import 'package:flutter/material.dart';

import '../../core/network/group_call_manager.dart';
import '../../l10n/l10n.dart';

/// Whether a chat offers group calls at all (spec 2026-11-08): regular
/// groups only (business groups keep their per-member calls, G5), and only
/// on the primary (multi-device v1, G7). The chat also requires at least one
/// other member who is a person (bots never take part, G6).
bool groupCallsAllowed({
  required bool group,
  required bool business,
  required bool companion,
}) => group && !business && !companion;

/// "Group call in progress" with Join (or Back to call when this device is
/// in it). Group calls spec G11: missing the ring must not mean missing the
/// call.
class GroupCallBanner extends StatelessWidget {
  const GroupCallBanner({
    super.key,
    required this.info,
    required this.joined,
    required this.onJoin,
  });

  final GroupCallInfo info;
  final bool joined;
  final VoidCallback onJoin;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Row(
          children: [
            Icon(
              info.video ? Icons.videocam_rounded : Icons.call_rounded,
              color: scheme.onPrimaryContainer,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.groupCallInProgress,
                    style: TextStyle(color: scheme.onPrimaryContainer),
                  ),
                  Text(
                    l10n.groupCallParticipants(info.participants.length),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                ],
              ),
            ),
            FilledButton(
              onPressed: onJoin,
              child: Text(joined ? l10n.groupCallReturn : l10n.groupCallJoin),
            ),
          ],
        ),
      ),
    );
  }
}
