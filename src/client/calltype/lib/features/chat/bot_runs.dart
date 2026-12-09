// ---------------------------------------------------------------------------
// bot_runs.dart - run state of bots in the app (state only, no widgets)
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md
// sections 2.1, 2.3 and 4. The picker, busy and stop widgets read this state
// (package S24); nothing here builds UI.
//
// WHY a separate store instead of rows: `bot-run-state` is a control type
// (no row, no unread, no notification) and only the newest state per bot
// and conversation key matters, so it lives in memory. After a restart or a
// reconnect the app asks the bot again (`bot-run-query`).
// ---------------------------------------------------------------------------

import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:calltype_core/spaces/capabilities.dart' show capabilityRuns;
import 'package:flutter/foundation.dart';

/// Where the busy state of a bot came from.
enum BotBusySource {
  /// The bot's newest `bot-run-state` (a bot with `runs1`).
  state,

  /// Derived from the bot's reactions on the user's own messages (an older
  /// bot): approximate, `you` and `queuedCount` are unknown.
  reactions,
}

/// The busy state of one bot in one conversation key (section 4).
@immutable
class BotBusyState {
  const BotBusyState({
    required this.busy,
    required this.source,
    this.runId,
    this.initiatorIsMe = false,
    this.queuedCount,
    this.canStop = false,
    this.steer,
    this.myResults = const [],
    this.you,
    this.stale = false,
    this.phase,
    this.outcome,
    this.sideEffects,
  });

  /// Nothing known: not busy, from reactions (the conservative default).
  static const idle = BotBusyState(
    busy: false,
    source: BotBusySource.reactions,
  );

  final bool busy;
  final BotBusySource source;

  /// The run a `steer`, `interrupt` or `/stop` should carry (2.1).
  final String? runId;
  final bool initiatorIsMe;

  /// Null = unknown (reaction fallback).
  final int? queuedCount;

  /// Whether a stop by this user will be honoured: the initiator, or
  /// `you.stop` from the state. With reactions only the user's own run.
  final bool canStop;

  /// What a steer would do now (`native`, `restart`, `queue`).
  final SteerSupport? steer;

  /// Outcomes of this user's own messages (steered, queued with position,
  /// refused, dropped with the reason...), newest state only.
  final List<BotRunResult> myResults;

  /// This user's rights for the bot here; null = unknown (reactions).
  final BotRunRights? you;

  /// A running state without an update for 15 minutes: shown as unknown,
  /// and a query is due.
  final bool stale;

  /// The run's phase from the state (null for reactions or idle).
  final BotRunPhase? phase;

  /// Set when the newest state reports an ended run.
  final BotRunOutcome? outcome;
  final BotRunSideEffects? sideEffects;
}

/// The conversation key of the run state (the peer for 1:1, the group, plus
/// the thread root).
String botRunKey(String botId, String conversation, String? threadRoot) =>
    '${botId.toLowerCase()}|${conversation.toLowerCase()}|${threadRoot ?? ''}';

/// The newest run state per bot and conversation key (section 2.3). One
/// app-wide instance ([shared]) fed by the inbox; chats listen to it.
class BotRunStore extends ChangeNotifier {
  BotRunStore({DateTime Function()? now}) : _now = now ?? DateTime.now;

  static final shared = BotRunStore();

  /// A non-ended state older than this is stale (2.3 "Freshness").
  static const staleAfter = Duration(minutes: 15);

  final DateTime Function() _now;
  final _states = <String, ({BotRunState state, DateTime at})>{};
  final _queried = <String, DateTime>{};

  /// Applies a decoded state the bot device [senderIdentityId] sent. The
  /// bot is the AUTHENTICATED sender, never the body's `bot` field: a state
  /// naming another bot is dropped. Keeps only the highest `seq` per key
  /// (sends may overtake each other). Returns true when it changed.
  bool apply(BotRunState state, {required String senderIdentityId}) {
    if (state.bot.toLowerCase() != senderIdentityId.toLowerCase()) {
      return false;
    }
    final key = botRunKey(state.bot, state.conversation, state.threadRoot);
    final known = _states[key];
    if (known != null && known.state.seq >= state.seq) return false;
    _states[key] = (state: state, at: _now());
    notifyListeners();
    return true;
  }

  /// The newest state of [botId] for the key, or null.
  BotRunState? stateOf(String botId, String conversation, String? threadRoot) =>
      _states[botRunKey(botId, conversation, threadRoot)]?.state;

  /// Whether the app has a state from this bot for the key.
  bool knows(String botId, String conversation, String? threadRoot) =>
      _states.containsKey(botRunKey(botId, conversation, threadRoot));

  /// The busy state for [myIdentityId]: from the newest state when there
  /// is one (also when reactions are off and for runs of other members),
  /// else [fallback] (the reaction-derived state of an older bot).
  BotBusyState busyState({
    required String botId,
    required String conversation,
    String? threadRoot,
    required String myIdentityId,
    BotBusyState fallback = BotBusyState.idle,
  }) {
    final entry = _states[botRunKey(botId, conversation, threadRoot)];
    if (entry == null) return fallback;
    final s = entry.state;
    final run = s.run;
    final me = myIdentityId.toLowerCase();
    final running = run != null && run.phase != BotRunPhase.ended;
    final stale = running && _now().difference(entry.at) > staleAfter;
    final initiatorIsMe = run != null && run.initiator.toLowerCase() == me;
    return BotBusyState(
      // A stale run is shown as unknown, not as busy.
      busy: running && !stale,
      source: BotBusySource.state,
      runId: running ? run.id : null,
      initiatorIsMe: initiatorIsMe,
      queuedCount: s.queued,
      canStop: running && !stale && (initiatorIsMe || s.you.stop),
      steer: running ? run.steer : null,
      myResults: s.results,
      you: s.you,
      stale: stale,
      phase: run?.phase,
      outcome: run?.phase == BotRunPhase.ended ? run?.outcome : null,
      sideEffects: run?.sideEffects,
    );
  }

  /// Whether a `bot-run-query` is due for the key: never asked or answered,
  /// or the known state is a stale running one. [force] (open, reconnect)
  /// asks unless the last query is younger than [minInterval], which keeps
  /// the bot's limit of 6 answers per minute out of reach.
  bool queryDue({
    required String botId,
    required String conversation,
    String? threadRoot,
    bool force = false,
    Duration minInterval = const Duration(seconds: 15),
  }) {
    final key = botRunKey(botId, conversation, threadRoot);
    final asked = _queried[key];
    final now = _now();
    if (asked != null && now.difference(asked) < minInterval) return false;
    if (force) return true;
    final entry = _states[key];
    if (entry == null) return true;
    final run = entry.state.run;
    return run != null &&
        run.phase != BotRunPhase.ended &&
        now.difference(entry.at) > staleAfter;
  }

  /// Records that a query for the key was sent now.
  void noteQueried(String botId, String conversation, String? threadRoot) =>
      _queried[botRunKey(botId, conversation, threadRoot)] = _now();

  /// Forget everything (sign out, wipe).
  void clear() {
    _states.clear();
    _queried.clear();
    notifyListeners();
  }
}

/// Bot reactions that mean "working" (👀 accepted, 🧭 steered, ⏳ queued)
/// and the final ones (✅ 👍 ❌ 🛑), section 3.2 and 4.
const botWorkingReactions = {'👀', '🧭', '⏳'};
const botFinalReactions = {'✅', '👍', '❌', '🛑'};

/// The reaction fallback for an older bot (section 4): busy when the
/// newest own message addressed to the bot carries a working reaction of
/// the bot and no final one, or a progress message of the bot with a Stop
/// button is visible. [botReactionsOnNewest] are the bot's emoji on that
/// message; [stopButtonRunId] the run id from a visible `run:stop:<id>`
/// button. Approximate: queue length and rights are unknown.
BotBusyState busyFromReactions({
  required Set<String> botReactionsOnNewest,
  String? stopButtonRunId,
}) {
  final working =
      botReactionsOnNewest.any(botWorkingReactions.contains) &&
      !botReactionsOnNewest.any(botFinalReactions.contains);
  final busy = working || stopButtonRunId != null;
  return BotBusyState(
    busy: busy,
    source: BotBusySource.reactions,
    runId: stopButtonRunId,
    // The user's own newest message is the one the bot works on.
    initiatorIsMe: working,
    canStop: busy,
  );
}

/// The conversation a bot's run state names for the app's conversation
/// [conversationId]: in a 1:1 chat with the bot (the conversation id IS the
/// bot) the state names the person, i.e. [myIdentityId]; in a group the
/// group (section 2.3).
String runStateConversation({
  required String conversationId,
  required String botId,
  required String myIdentityId,
}) => conversationId.toLowerCase() == botId.toLowerCase()
    ? myIdentityId.toLowerCase()
    : conversationId.toLowerCase();

/// The run id of a Stop button id (`run:stop:<runId>`, section 3.4).
String? runIdOfStopButton(String buttonId) {
  const prefix = 'run:stop:';
  if (!buttonId.startsWith(prefix)) return null;
  final id = buttonId.substring(prefix.length);
  return runIdPattern.hasMatch(id) ? id : null;
}

/// Keep the composer's command recognition aligned with the bot runtime.
bool isBotStopCommand(String text) => RegExp(
  r'^/stop(?:@[a-z0-9-]+)?(?:\s+all)?$',
  caseSensitive: false,
).hasMatch(text.trim());

/// The `run` key of an outgoing message (section 4), or null: attached only
/// when the target bot is ADDRESSED (1:1 with the bot, or a mention of or a
/// reply to that bot in a group) and the request asks for something. A
/// `steer`/`interrupt` (or `/stop`) carries [busy]'s run id when a run of
/// that bot is known and the request has none.
Map<String, dynamic>? runKeyFor({
  required RunRequest? run,
  required String conversationId,
  required bool isGroup,
  List<String> mentions = const [],
  String? replyToSenderId,
  BotBusyState? busy,
  bool isStopCommand = false,
}) {
  if (run == null) return null;
  final bot = run.bot.toLowerCase();
  final addressed = isGroup
      ? mentions.any((m) => m.toLowerCase() == bot) ||
            replyToSenderId?.toLowerCase() == bot
      : conversationId.toLowerCase() == bot;
  if (!addressed) return null;
  var request = run;
  final knownRun = busy?.busy == true ? busy?.runId : null;
  final controls =
      isStopCommand ||
      (knownRun != null && request.effectiveMode != RunMode.queue);
  if (request.runId == null && knownRun != null && controls) {
    request = RunRequest(
      bot: run.bot,
      model: run.model,
      effort: run.effort,
      mode: run.mode,
      runId: knownRun,
    );
  }
  if (!request.hasChoice) return null;
  final Map<String, dynamic> json;
  try {
    json = request.toJson();
  } on ArgumentError {
    return null;
  }
  // The whole object must stay valid on the wire (512 bytes, patterns);
  // anything else is not attached, the message stays a normal one.
  return parseRunRequest(json) == null ? null : json;
}

/// Sends `bot-run-query` (section 2.3) to bots that published `runs1`:
/// when a chat with such a bot opens and after a reconnect. One silent
/// single-device message per bot device; the bot answers that device only.
class BotRunQueries {
  BotRunQueries({
    required this.send,
    required this.capabilitiesOf,
    BotRunStore? store,
  }) : store = store ?? BotRunStore.shared;

  /// The single-device control send (the space control sender).
  final Future<void> Function({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  })
  send;

  /// The published capabilities of a bot device (cached by the caller).
  final Future<Set<String>> Function(String deviceId) capabilitiesOf;

  final BotRunStore store;

  Future<bool> supports(String botId) async =>
      (await capabilitiesOf(botId)).contains(capabilityRuns);

  /// Queries each of [botIds] (bot identity = its device) for the key, when
  /// due ([BotRunStore.queryDue]). [conversation] is the app's conversation
  /// id (the bot itself for a 1:1 chat, which the bot accepts); the state
  /// it answers names [stateConversation] (the user's identity for 1:1,
  /// [runStateConversation]), which keys the store. Bots without `runs1` are skipped (their
  /// busy state comes from reactions). Best effort: a failure is ignored,
  /// the next open or reconnect asks again. Returns the bots asked.
  Future<List<String>> query(
    Iterable<String> botIds, {
    required String conversation,
    required String stateConversation,
    String? threadRoot,
    bool force = false,
  }) async {
    final asked = <String>[];
    for (final raw in botIds) {
      final bot = raw.toLowerCase();
      if (!store.queryDue(
        botId: bot,
        conversation: stateConversation,
        threadRoot: threadRoot,
        force: force,
      )) {
        continue;
      }
      try {
        if (!await supports(bot)) continue;
        store.noteQueried(bot, stateConversation, threadRoot);
        await send(
          deviceId: bot,
          toIdentity: bot,
          type: botRunQueryType,
          body: BotRunQuery(
            conversation: conversation.toLowerCase(),
            threadRoot: threadRoot,
          ).encode(),
        );
        asked.add(bot);
      } catch (_) {
        // Offline or an old server: the reaction fallback still works.
      }
    }
    return asked;
  }
}
