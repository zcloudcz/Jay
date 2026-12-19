import 'package:flutter/material.dart';

import '../../core/network/group_call_manager.dart';
import '../../l10n/l10n.dart';

/// Groups and space channels share calls across all linked devices.
/// Business groups keep their per-member calls.
bool groupCallsAllowed({
  required bool group,
  required bool business,
  required bool readOnly,
  required bool otherHuman,
}) => group && !business && !readOnly && otherHuman;

class GroupCallBanner extends StatelessWidget {
  const GroupCallBanner({
    super.key,
    required this.info,
    required this.joined,
    required this.joinedElsewhere,
    required this.onJoin,
  });

  final GroupCallInfo info;
  final bool joined;
  final bool joinedElsewhere;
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
                    joinedElsewhere
                        ? l10n.groupCallElsewhere
                        : l10n.groupCallInProgress,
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
            if (!joinedElsewhere)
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
