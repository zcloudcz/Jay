import 'package:calltype/features/chat/bot_commands.dart';
import 'package:calltype/features/chat/bot_run_widgets.dart';
import 'package:calltype/features/chat/bot_runs.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_input.dart';
import 'package:calltype/features/chat/reactions.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

const _bot = CommandBot(
  deviceId: '77f00000-0000-4000-8000-0000000000b0',
  handle: 'CT-BOT1-0000',
  name: 'Builder',
);
const _other = CommandBot(
  deviceId: '77f00000-0000-4000-8000-0000000000b1',
  handle: 'CT-BOT2-0000',
  name: 'Reviewer',
);
const _menu = BotMenu(
  run: BotRunOptions(
    models: [
      BotRunModel(id: 'fast', label: 'Fast'),
      BotRunModel(id: 'deep', label: 'Deep'),
    ],
    efforts: ['high'],
    stop: true,
  ),
);
const _active = BotBusyState(
  busy: true,
  source: BotBusySource.state,
  runId: 'r8fk2m1q',
  queuedCount: 2,
  canStop: true,
  steer: SteerSupport.native,
  you: BotRunRights(chat: true, model: true, steer: false, stop: true),
);

class _ActivityController extends Fake implements ChatController {
  BotBusyState state = _active;
  var supported = true;
  final refreshed = <String>[];

  @override
  Future<bool> supportsBotRuns(String botId) async => supported;

  @override
  Future<void> refreshBotRuns(
    Iterable<String> botIds, {
    bool force = true,
  }) async {
    refreshed.addAll(botIds);
  }

  @override
  BotBusyState botBusyState(String botId) => state;
}

void main() {
  Widget input({
    List<CommandBot> bots = const [_bot],
    bool group = false,
    Future<BotMenu> Function(String)? load,
    BotBusyState busy = BotBusyState.idle,
    Future<void> Function(String, List<String>, RunRequest?)? send,
    String? replySenderId,
  }) => localizedApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: MessageInput(
          onSend: (_) async {},
          runBots: bots,
          group: group,
          replySenderId: replySenderId,
          loadBotMenu: load ?? (_) async => _menu,
          botBusyOf: (_) => busy,
          onSendRun: send ?? (_, _, _) async {},
        ),
      ),
    ),
  );

  final l = l10nEn;
  final model = l.botRunNamed(l.botRunModel, l.botRunDefault);
  final effort = l.botRunNamed(l.botRunEffort, l.botRunAuto);

  Future<void> choose(WidgetTester tester, String control, String item) async {
    await tester.tap(find.text(control));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is ListTile &&
            widget.title is Text &&
            (widget.title! as Text).data == item,
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('no picker for a person, a legacy bot or a mode-only bot', (
    tester,
  ) async {
    for (final (bots, menu) in [
      (const <CommandBot>[], _menu),
      (const [_bot], const BotMenu()),
      (const [_bot], const BotMenu(run: BotRunOptions(stop: true))),
    ]) {
      await tester.pumpWidget(input(bots: bots, load: (_) async => menu));
      await tester.pump();
      expect(find.text(model), findsNothing);
      expect(find.text(effort), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'one message choices survive a local failure and reset after send',
    (tester) async {
      final sent = <RunRequest?>[];
      await tester.pumpWidget(
        input(
          send: (_, _, run) async {
            sent.add(run);
            if (sent.length == 1) throw StateError('local write failed');
          },
        ),
      );
      await tester.pump();
      expect(find.text(model), findsOneWidget);
      expect(find.text(effort), findsOneWidget);
      await tester.tap(find.text(model));
      await tester.pumpAndSettle();
      expect(find.text(l.botRunOnce), findsOneWidget);
      await tester.tap(find.text('Deep'));
      await tester.pumpAndSettle();
      await choose(tester, effort, 'high');

      await tester.enterText(find.byType(TextField), 'Review this');
      await tester.pump();
      await tester.tap(find.byTooltip(l.chatInputSend));
      await tester.pumpAndSettle();
      final selectedModel = l.botRunNamed(l.botRunModel, 'Deep');
      expect(find.text(selectedModel), findsOneWidget);
      expect(find.text('Review this'), findsOneWidget);
      expect(find.text(l.chatInputNotSaved), findsOneWidget);
      ScaffoldMessenger.of(
        tester.element(find.byType(TextField)),
      ).clearSnackBars();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip(l.chatInputSend));
      await tester.pumpAndSettle();
      expect(sent[0]!.toJson(), sent[1]!.toJson());
      expect(sent[1]!.model, 'deep');
      expect(sent[1]!.effort, 'high');
      expect(find.text(model), findsOneWidget);
      expect(find.text(effort), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'And this');
      await tester.pump();
      await tester.tap(find.byTooltip(l.chatInputSend));
      await tester.pump();
      expect(sent.last, isNull);
    },
  );

  testWidgets('disallowed models are hidden and a removed choice blocks send', (
    tester,
  ) async {
    var menu = _menu;
    var sent = 0;
    await tester.pumpWidget(
      input(
        load: (_) async => menu,
        busy: const BotBusyState(
          busy: false,
          source: BotBusySource.state,
          you: BotRunRights(
            chat: true,
            model: true,
            steer: false,
            stop: false,
            models: ['deep'],
          ),
        ),
        send: (_, _, _) async => sent++,
      ),
    );
    await tester.pump();
    await tester.tap(find.text(model));
    await tester.pumpAndSettle();
    expect(find.text('Fast'), findsNothing);
    await tester.tap(find.text('Deep'));
    await tester.pumpAndSettle();
    menu = const BotMenu();
    await tester.enterText(find.byType(TextField), 'Review this');
    await tester.pump();
    await tester.tap(find.byTooltip(l.chatInputSend));
    await tester.pumpAndSettle();
    expect(sent, 0);
    expect(find.text(l.botRunChooseAgain), findsOneWidget);
    ScaffoldMessenger.of(
      tester.element(find.byType(TextField)),
    ).clearSnackBars();
    await tester.pumpAndSettle();
    await choose(tester, l.botRunNamed(l.botRunModel, 'deep'), l.botRunDefault);
    await tester.tap(find.byTooltip(l.chatInputSend));
    await tester.pump();
    expect(sent, 1);
  });

  testWidgets('group addressing requires an explicit target with two bots', (
    tester,
  ) async {
    final sent = <(List<String>, RunRequest?)>[];
    await tester.pumpWidget(
      input(
        group: true,
        replySenderId: _bot.deviceId,
        bots: const [_bot, _other],
        send: (_, mentions, run) async => sent.add((mentions, run)),
      ),
    );
    await tester.pump();
    await choose(tester, model, 'Deep'); // The reply addresses Builder.
    await tester.enterText(find.byType(TextField), '@Reviewer check this');
    await tester.pump();
    expect(find.text(model), findsNothing);
    await choose(tester, l.botRunTarget, 'Reviewer');
    await choose(tester, model, 'Fast');
    await tester.tap(find.byTooltip(l.chatInputSend));
    await tester.pump();
    expect(sent.single.$1, [_other.deviceId]);
    expect(sent.single.$2!.bot, _other.deviceId);
    expect(sent.single.$2!.model, 'fast');
  });

  testWidgets(
    'busy mode, queue and named stop are bound to the addressed bot',
    (tester) async {
      final sent = <RunRequest?>[];
      await tester.pumpWidget(
        input(
          busy: _active,
          group: true,
          bots: const [_bot, _other],
          replySenderId: _other.deviceId,
          send: (_, _, run) async => sent.add(run),
        ),
      );
      await tester.pump();
      await tester.enterText(
        find.byType(TextField),
        '@Reviewer another request',
      );
      await tester.pump();
      await choose(tester, l.botRunUpdate, l.botRunQueue);
      await tester.tap(find.byTooltip(l.botRunQueue));
      await tester.pump();
      expect(sent.last!.mode, RunMode.queue);
      expect(sent.last!.runId, isNull);

      await tester.enterText(
        find.byType(TextField),
        '@Reviewer priority request',
      );
      await tester.pump();
      await choose(tester, l.botRunUpdate, l.botRunInterrupt);
      await tester.tap(find.byTooltip(l.botRunInterrupt));
      await tester.pump();
      expect(sent.last!.mode, RunMode.interrupt);
      expect(sent.last!.runId, _active.runId);

      await tester.enterText(find.byType(TextField), '/STOP@CT-BOT1-0000 all');
      await tester.pump();
      await tester.tap(find.byTooltip(l.chatInputSend));
      await tester.pump();
      expect(sent.last!.bot, _bot.deviceId);
      expect(sent.last!.runId, _active.runId);
      expect(sent.last!.mode, isNull);
    },
  );

  testWidgets('renders private typed results independently of reactions', (
    tester,
  ) async {
    final outcomes = {
      BotMessageOutcome.started: l.botRunStarted,
      BotMessageOutcome.steered: l.botRunSteered,
      BotMessageOutcome.restarted: l.botRunRestarted,
      BotMessageOutcome.queued: l.botRunPosition(3),
      BotMessageOutcome.interrupted: l.botRunInterrupted,
      BotMessageOutcome.done: l.botRunDone,
      BotMessageOutcome.refused: l.botRunRefused,
      BotMessageOutcome.dropped: l.botRunDropped,
    };
    final reasons = {
      BotRunReason.queueFull: l.botRunQueueFull,
      BotRunReason.notAllowed: l.botRunNotAllowed,
      BotRunReason.leftConversation: l.botRunLeft,
      BotRunReason.staleRun: l.botRunStale,
      BotRunReason.alreadyEnded: l.botRunAlreadyEnded,
      BotRunReason.modelNotAllowed: l.botRunModelIgnored(l.botRunModelDenied),
      BotRunReason.unknownModel: l.botRunModelIgnored(l.botRunModelUnknown),
      BotRunReason.stopAll: l.botRunQueueCleared,
      'new_reason': 'new_reason',
    };
    Future<void> pumpResult(BotRunResult result, {String targetId = 'm1'}) =>
        tester.pumpWidget(
          localizedApp(
            home: Scaffold(
              body: BotMessageRunStatus(
                messageId: targetId,
                bots: const [_bot],
                busyOf: (_) => BotBusyState(
                  busy: true,
                  source: BotBusySource.state,
                  myResults: [result],
                ),
                reactions: const [],
                group: false,
              ),
            ),
          ),
        );

    for (final entry in outcomes.entries) {
      final result = BotRunResult(
        messageId: 'm1',
        outcome: entry.key,
        position: entry.key == BotMessageOutcome.queued ? 3 : null,
      );
      await pumpResult(result);
      expect(find.text(entry.value), findsOneWidget);
      await pumpResult(result, targetId: 'm2');
      expect(find.text(entry.value), findsNothing);
    }
    for (final entry in reasons.entries) {
      final outcome =
          {
            BotRunReason.modelNotAllowed,
            BotRunReason.unknownModel,
          }.contains(entry.key)
          ? BotMessageOutcome.started
          : BotMessageOutcome.dropped;
      await pumpResult(
        BotRunResult(messageId: 'm1', outcome: outcome, reason: entry.key),
      );
      expect(
        find.text(l.botRunWithDetail(outcomes[outcome]!, entry.value)),
        findsOneWidget,
      );
    }
  });

  testWidgets(
    'legacy reactions render approximate states for bot reactions only',
    (tester) async {
      for (final (emoji, state) in [
        ('👀', l.botRunWorking),
        ('🧭', l.botRunSteered),
        ('⏳', l.botRunQueued),
        ('✅', l.botRunDone),
        ('👍', l.botRunDone),
        ('❌', l.botRunFailed),
        ('🛑', l.botRunStopped),
      ]) {
        await tester.pumpWidget(
          localizedApp(
            home: Scaffold(
              body: BotMessageRunStatus(
                messageId: 'm1',
                bots: const [_bot],
                busyOf: (_) => BotBusyState.idle,
                reactions: [
                  ReactionSummary(
                    emoji: emoji,
                    reactorIds: [_bot.deviceId],
                    mine: false,
                  ),
                  const ReactionSummary(
                    emoji: '🛑',
                    reactorIds: ['human'],
                    mine: false,
                  ),
                ],
                group: false,
              ),
            ),
          ),
        );
        expect(find.text(l.botRunApproximate(state)), findsOneWidget);
      }
    },
  );

  testWidgets(
    'activity queries bots, shows exact queue and reports Stop outcomes',
    (tester) async {
      final controller = _ActivityController();
      Future<void> pump() async {
        await tester.pumpWidget(
          localizedApp(
            home: Scaffold(
              body: BotChatActivity(controller: controller, bots: const [_bot]),
            ),
          ),
        );
        await tester.pump();
      }

      await pump();
      expect(controller.refreshed, [_bot.deviceId]);
      expect(
        find.text(
          l.botRunNamed(
            'Builder',
            l.botRunWithDetail(l.botRunWorking, l.botRunCount(2)),
          ),
        ),
        findsOneWidget,
      );
      controller.state = const BotBusyState(
        busy: true,
        phase: BotRunPhase.stopping,
        source: BotBusySource.state,
        canStop: true,
        runId: 'r8fk2m1q',
      );
      await pump();
      expect(
        find.text(l.botRunNamed('Builder', l.botRunStopping)),
        findsOneWidget,
      );

      for (final (outcome, label) in [
        (BotRunOutcome.stopped, l.botRunStopped),
        (BotRunOutcome.stopFailed, l.botRunStopFailed),
        (BotRunOutcome.detached, l.botRunDetached),
        (BotRunOutcome.failed, l.botRunFailed),
        (BotRunOutcome.done, l.botRunDone),
      ]) {
        controller.state = BotBusyState(
          busy: false,
          phase: BotRunPhase.ended,
          source: BotBusySource.state,
          outcome: outcome,
          sideEffects: BotRunSideEffects.unknown,
        );
        await pump();
        expect(
          find.text(
            l.botRunNamed(
              'Builder',
              l.botRunWithDetail(label, l.botRunEffectsUnknown),
            ),
          ),
          findsOneWidget,
        );
      }
      controller.state = BotBusyState.idle;
      await pump();
      expect(
        find.text(l.botRunNamed('Builder', l.botRunUnavailable)),
        findsOneWidget,
      );

      final legacy = _ActivityController()
        ..supported = false
        ..state = busyFromReactions(botReactionsOnNewest: {'⏳'});
      await tester.pumpWidget(
        localizedApp(
          home: Scaffold(
            body: BotChatActivity(controller: legacy, bots: const [_bot]),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.text(
          l.botRunNamed('Builder', l.botRunApproximate(l.botRunWorking)),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('run controls pump in every supported locale, including RTL', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(380, 660));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final locale in AppLocalizations.supportedLocales) {
      final local = lookupAppLocalizations(locale);
      await tester.pumpWidget(
        localizedApp(
          locale: locale,
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2)),
              child: Scaffold(
                body: MessageInput(
                  onSend: (_) async {},
                  runBots: const [_bot],
                  loadBotMenu: (_) async => _menu,
                  onSendRun: (_, _, _) async {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final control = find.text(
        local.botRunNamed(local.botRunModel, local.botRunDefault),
      );
      expect(control, findsOneWidget, reason: locale.toString());
      final context = tester.element(control);
      expect(
        Directionality.of(context),
        locale.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      );
      await tester.tap(control);
      await tester.pumpAndSettle();
      expect(find.text(local.botRunOnce), findsOneWidget);
      Navigator.of(tester.element(find.text(local.botRunOnce))).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: locale.toString());
    }
  });
}
