import 'dart:async';

import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'bot_commands.dart';
import 'bot_runs.dart';
import 'chat_controller.dart';
import 'reactions.dart';

String botRunName(CommandBot bot) => bot.name ?? bot.handle ?? bot.deviceId;

Map<String, String> runModels(BotRunOptions? options, BotBusyState state) => {
  if (state.you?.model != false)
    for (final model in options?.models ?? const <BotRunModel>[])
      if (state.you?.models?.contains(model.id) ?? true) model.id: model.label,
};

List<String> runEfforts(BotRunOptions? options, BotBusyState state) =>
    state.you?.model == false ? const [] : options?.efforts ?? const [];

String runModeLabel(AppLocalizations l, RunMode mode) => switch (mode) {
  RunMode.steer => l.botRunUpdate,
  RunMode.queue => l.botRunQueue,
  RunMode.interrupt => l.botRunInterrupt,
};

String? runModeHint(
  AppLocalizations l,
  BotBusyState state,
  BotRunOptions? options,
) {
  if (state.you != null && !state.initiatorIsMe && !state.you!.steer) {
    return l.botRunQueue;
  }
  return switch (state.steer ?? options?.steer) {
    SteerSupport.native => l.botRunLive,
    SteerSupport.restart => l.botRunMayRestart,
    SteerSupport.queue => l.botRunQueue,
    null => null,
  };
}

/// Each option is scoped to the current draft. An empty value selects the
/// bot's defaults; null from the sheet means it was dismissed.
Future<String?> pickRunOption(
  BuildContext context, {
  required String title,
  required Map<String, String> choices,
  required String? selected,
  String? defaultLabel,
  String? subtitle,
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => FractionallySizedBox(
    heightFactor: 0.65,
    child: SafeArea(
      child: ListView(
        children: [
          ListTile(
            title: Text(title),
            subtitle: subtitle == null ? null : Text(subtitle),
          ),
          for (final entry in {'': ?defaultLabel, ...choices}.entries)
            ListTile(
              title: Text(entry.value),
              selected: (selected ?? '') == entry.key,
              trailing: (selected ?? '') == entry.key
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.pop(context, entry.key),
            ),
        ],
      ),
    ),
  ),
);

String _reason(AppLocalizations l, String reason) => switch (reason) {
  BotRunReason.queueFull => l.botRunQueueFull,
  BotRunReason.notAllowed => l.botRunNotAllowed,
  BotRunReason.leftConversation => l.botRunLeft,
  BotRunReason.staleRun => l.botRunStale,
  BotRunReason.alreadyEnded => l.botRunAlreadyEnded,
  BotRunReason.modelNotAllowed => l.botRunModelDenied,
  BotRunReason.unknownModel => l.botRunModelUnknown,
  BotRunReason.stopAll => l.botRunQueueCleared,
  _ => reason,
};

String runResultLabel(AppLocalizations l, BotRunResult result) {
  final label = switch (result.outcome) {
    BotMessageOutcome.started => l.botRunStarted,
    BotMessageOutcome.steered => l.botRunSteered,
    BotMessageOutcome.restarted => l.botRunRestarted,
    BotMessageOutcome.queued =>
      result.position == null
          ? l.botRunQueued
          : l.botRunPosition(result.position!),
    BotMessageOutcome.interrupted => l.botRunInterrupted,
    BotMessageOutcome.done => l.botRunDone,
    BotMessageOutcome.refused => l.botRunRefused,
    BotMessageOutcome.dropped => l.botRunDropped,
  };
  final reason = result.reason;
  if (reason == null) return label;
  final detail = _reason(l, reason);
  if (reason == BotRunReason.modelNotAllowed ||
      reason == BotRunReason.unknownModel) {
    return l.botRunWithDetail(label, l.botRunModelIgnored(detail));
  }
  return l.botRunWithDetail(label, detail);
}

String? reactionRunLabel(AppLocalizations l, Set<String> emojis) {
  for (final (emoji, label) in [
    ('🛑', l.botRunStopped),
    ('❌', l.botRunFailed),
    ('✅', l.botRunDone),
    ('👍', l.botRunDone),
    ('⏳', l.botRunQueued),
    ('🧭', l.botRunSteered),
    ('👀', l.botRunWorking),
  ]) {
    if (emojis.contains(emoji)) return l.botRunApproximate(label);
  }
  return null;
}

class BotMessageRunStatus extends StatelessWidget {
  const BotMessageRunStatus({
    super.key,
    required this.messageId,
    required this.bots,
    required this.busyOf,
    required this.reactions,
    required this.group,
  });

  final String messageId;
  final List<CommandBot> bots;
  final BotBusyState Function(String) busyOf;
  final List<ReactionSummary> reactions;
  final bool group;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final labels = <String>[];
    for (final bot in bots) {
      final state = busyOf(bot.deviceId);
      String? label;
      if (state.source == BotBusySource.state) {
        for (final result in state.myResults) {
          if (result.messageId == messageId) {
            label = runResultLabel(l, result);
            break;
          }
        }
      } else {
        label = reactionRunLabel(l, {
          for (final reaction in reactions)
            if (reaction.reactorIds.any(
              (id) => id.toLowerCase() == bot.deviceId.toLowerCase(),
            ))
              reaction.emoji,
        });
      }
      if (label != null) {
        labels.add(group ? l.botRunNamed(botRunName(bot), label) : label);
      }
    }
    if (labels.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: BotRunLiveLabel(labels.join('\n')),
    );
  }
}

class BotRunLiveLabel extends StatelessWidget {
  const BotRunLiveLabel(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Text(label, style: Theme.of(context).textTheme.bodySmall),
  );
}

String? botActivityLabel(
  AppLocalizations l,
  BotBusyState state,
  bool supported,
) {
  if (state.stale || (supported && state.source == BotBusySource.reactions)) {
    return l.botRunUnavailable;
  }
  if (state.busy) {
    final label = state.phase == BotRunPhase.stopping
        ? l.botRunStopping
        : l.botRunWorking;
    if (state.source == BotBusySource.reactions) {
      return l.botRunApproximate(label);
    }
    final queued = state.queuedCount;
    return queued == null
        ? label
        : l.botRunWithDetail(label, l.botRunCount(queued));
  }
  final label = switch (state.outcome) {
    BotRunOutcome.done => l.botRunDone,
    BotRunOutcome.failed => l.botRunFailed,
    BotRunOutcome.stopped => l.botRunStopped,
    BotRunOutcome.stopFailed => l.botRunStopFailed,
    BotRunOutcome.detached => l.botRunDetached,
    null => null,
  };
  if (label == null) return null;
  final effects = switch (state.sideEffects) {
    BotRunSideEffects.some => l.botRunEffects,
    BotRunSideEffects.unknown => l.botRunEffectsUnknown,
    _ => null,
  };
  return effects == null ? label : l.botRunWithDetail(label, effects);
}

/// Keep queries active for every bot in this chat/thread, including runs
/// started by other people.
class BotChatActivity extends StatefulWidget {
  const BotChatActivity({
    super.key,
    required this.controller,
    required this.bots,
  });

  final ChatController controller;
  final List<CommandBot> bots;

  @override
  State<BotChatActivity> createState() => _BotChatActivityState();
}

class _BotChatActivityState extends State<BotChatActivity> {
  Set<String> _supported = const {};
  int _load = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(BotChatActivity oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller) ||
        !setEquals(
          widget.bots.map((bot) => bot.deviceId).toSet(),
          oldWidget.bots.map((bot) => bot.deviceId).toSet(),
        )) {
      _supported = const {};
      _refresh();
    }
  }

  void _refresh() {
    final token = ++_load;
    final controller = widget.controller;
    final ids = widget.bots.map((bot) => bot.deviceId).toList();
    unawaited(controller.refreshBotRuns(ids));
    if (ids.isEmpty) return;
    Future.wait(
      ids.map((id) async {
        try {
          return await controller.supportsBotRuns(id) ? id : null;
        } catch (_) {
          return null;
        }
      }),
    ).then((supported) {
      if (mounted && token == _load) {
        setState(() => _supported = supported.whereType<String>().toSet());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final rows = <Widget>[];
    for (final bot in widget.bots) {
      final state = widget.controller.botBusyState(bot.deviceId);
      final label = botActivityLabel(
        l,
        state,
        _supported.contains(bot.deviceId),
      );
      if (label == null) continue;
      rows.add(
        Padding(
          key: ValueKey(bot.deviceId),
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: BotRunLiveLabel(l.botRunNamed(botRunName(bot), label)),
        ),
      );
    }
    if (rows.isEmpty) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.18,
      ),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        children: rows,
      ),
    );
  }
}
