import 'dart:async';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart'
    show
        BotContextItem,
        BotRunStopped,
        ContextAnnouncer,
        ContextKind,
        ContextTrust,
        MutationFlight,
        RunNotCancelable,
        RunTexts;

import 'a2a_client.dart';
import 'a2a_protocol.dart';
import 'commands.dart';
import 'state_store.dart';

/// Where the bridge writes into a chat. The Jay glue implements it on top
/// of the bot runtime; tests implement it with a list.
///
/// WHY an interface instead of `BotMessage` directly: all A2A behaviour
/// (state machine, polling, progress throttling) is then testable without
/// a server, a hub or E2E sessions.
abstract class ChatSink {
  /// Sends [text] as a message that can later be edited (the progress note).
  Future<ProgressHandle> progress(String text);

  /// Sends [text] as a normal reply.
  Future<void> reply(String text);
}

/// A sent progress message.
abstract class ProgressHandle {
  /// Replaces its text (a Jay `edit`).
  Future<void> update(String text);
}

/// A progress message that can be closed: the last edit also removes its
/// buttons (the run's Stop button, arch-steering-model.md 3.4). Optional, so
/// test sinks keep implementing [ProgressHandle] only.
abstract class ClosableProgress implements ProgressHandle {
  /// Replaces the text and removes the buttons.
  Future<void> close(String text);

  /// Sends [text] as a new message in place of a [close] that failed
  /// (calltype_bot `sendInstead`). WHY not a plain reply: the failed edit
  /// may have arrived after all, and another bot must not act on the same
  /// answer twice.
  Future<void> resend(String text);

  /// The turn was stopped: [text] is a closing status, never an answer.
  /// Removes the buttons like [close], but other bots start no turn on it.
  Future<void> stop(String text);
}

/// A stop of the turn (arch-steering-model.md 3.3, 3.4): `CancelTask` for
/// the agent's task; without a task yet (the blocking send is still in
/// flight) the bridge can only stop listening, which the runtime reports as
/// `detached`. An agent that refuses ([rpcTaskNotCancelable]) keeps
/// running: [cancel] throws [RunNotCancelable] (`stop_failed`) and the turn
/// keeps polling until the task settles.
class A2aTurnCancel {
  A2aTurnCancel(this._client, {void Function(String)? log})
    : _log = log ?? ((_) {});

  final A2aClient _client;
  final void Function(String) _log;
  final _stop = Completer<void>();

  /// The agent's task of this turn, once the send returned one.
  String? taskId;

  /// True when the cancel could only stop listening.
  bool get detached => _detached;
  bool _detached = false;

  /// Completes when the turn must stop waiting for the agent.
  Future<void> get stopped => _stop.future;
  bool get isStopped => _stop.isCompleted;

  /// [RunControl.cancel] of the turn.
  Future<void> cancel() async {
    final id = taskId;
    if (id == null) {
      _detached = true;
    } else {
      try {
        await _client.cancelTask(id, timeout: const Duration(seconds: 30));
      } on A2aException catch (e) {
        if (e.rpcCode == rpcTaskNotCancelable) {
          _log('A2A: task $id is not cancelable; it keeps running.');
          throw RunNotCancelable('task $id');
        }
        // Gone or unreachable: nothing more to wait for.
        _log('A2A: CancelTask $id: $e');
        _detached = true;
      }
    }
    if (!_stop.isCompleted) _stop.complete();
  }
}

/// The turn was stopped; its output is not delivered.
class _TurnStopped implements Exception {
  const _TurnStopped();
}

/// Runs [call] as a mutating call of the turn's run (`RunHandle.mutating`,
/// arch-steering-model.md 3.6).
typedef A2aMutating =
    Future<T> Function<T>(String method, Future<T> Function() call);

/// The name of the A2A send in the run's in-flight marker and in the
/// notice of a recovered turn ("An action may have completed (...)").
const sendMutation = 'the message to the agent';

/// Replies are cut into chunks of this many characters (same as the Hermes
/// bridge): readability, and far below the hub's envelope limit.
const maxReplyChars = 4000;

/// Splits a long reply into chunks of at most [limit] characters, preferring
/// a line break, then a space, so words stay whole.
///
/// WHY a copy of the Hermes bridge's function instead of a dependency on
/// that package: `hermes_bridge` drags in its own bot policy and endpoint
/// code; twenty lines are cheaper than that coupling.
List<String> splitMessage(String text, {int limit = maxReplyChars}) {
  final chunks = <String>[];
  var rest = text.trim();
  while (rest.length > limit) {
    var cut = rest.lastIndexOf('\n', limit);
    if (cut < limit ~/ 2) cut = rest.lastIndexOf(' ', limit);
    if (cut < limit ~/ 2) cut = limit;
    chunks.add(rest.substring(0, cut).trimRight());
    rest = rest.substring(cut).trimLeft();
  }
  if (rest.isNotEmpty) chunks.add(rest);
  return chunks;
}

/// Put in front of an `ask:` turn (arch-canvas-search-ask.md 3.3). A2A has
/// no per-message switch that turns an agent's tools off, so this line is
/// guidance, not enforcement; what the bridge enforces is that the excerpt
/// never continues an open task (see [A2aBridge.handle]).
const askReadOnlyHint =
    '[Read-only question: answer from the text of this message only. Do '
    'not use tools and do not start, continue or confirm any action.]';

/// User-facing texts, in one place.
abstract final class BridgeTexts {
  static const working = 'Working on it...';
  static const reset =
      'New conversation started. The agent no longer sees '
      'the earlier messages of this chat.';
  static const empty = '(The agent sent an empty reply.)';
  static const needsInput = 'The agent needs more information.';
  static const canceled = 'The agent canceled the task.';
  static String timeout(Duration d) =>
      'The agent did not finish within ${d.inSeconds} seconds.';
  static String failed(String reason) =>
      reason.isEmpty ? 'The agent failed.' : 'The agent failed: $reason';
  static String rejected(String reason) =>
      '${reason.isEmpty ? 'The agent rejected the request.' : 'The agent rejected the request: $reason'}'
      '\n(Send /reset to start a new conversation.)';
  static String authRequired(String reason) =>
      'The agent asks for an authorization this bridge cannot provide'
      '${reason.isEmpty ? '.' : ': $reason'}';
  static String auth(int status) =>
      'The agent refused the bridge\'s credentials (HTTP $status). The bot '
      'operator has to check A2A_TOKEN.';
  static const unreachable =
      'The agent is unreachable or answered with an error. Please try again later.';
}

/// The A2A side of the bot: one [handle] call per incoming chat message.
///
/// The runtime runs handlers of ONE conversation one after another, so per
/// conversation there is never more than one A2A exchange in flight; the
/// state read at the start of [handle] is still valid at its end.
class A2aBridge {
  A2aBridge({
    required this.client,
    required this.state,
    required AgentCard card,
    this.timeout = const Duration(seconds: 300),
    this.pollInterval = const Duration(seconds: 3),
    this.maxProgressEdits = 30,
    this.log = _noLog,
  }) {
    final menu = commandsFromSkills(card.skills);
    commands = List.unmodifiable(menu.commands);
    _skills = menu.skills;
  }

  static void _noLog(String _) {}

  final A2aClient client;
  final StateStore state;
  final Duration timeout;
  final Duration pollInterval;

  /// WHY a cap on edits: an old Jay client throws on the unknown `edit`
  /// type and the server keeps those envelopes queued for it until the TTL
  /// (contract, compatibility section). Unbounded progress edits on a long
  /// task would pile up there.
  final int maxProgressEdits;
  final void Function(String) log;

  /// When the agent hears the group topic and the space and channel canvas
  /// (T2, arch-canvas-search-ask.md 1.3): per conversation key AND agent
  /// context (`contextId`), persisted in the state file.
  late final ContextAnnouncer _context = ContextAnnouncer(
    load: (key) async => state.announced(key),
    save: state.setAnnounced,
  );

  /// Published as the bot's "/" menu.
  late final List<A2aCommand> commands;
  late final Map<String, A2aSkill> _skills;

  /// Answers [text] from conversation key [conversationId] (the
  /// conversation id, or `<conversationId>#<rootId>` in a thread: own
  /// `contextId` and open task per thread) into [sink].
  /// [senderLabel] (a handle) is prefixed in groups so the agent knows who
  /// of several people is speaking.
  ///
  /// Returns true when the turn ended in an error text (timeout, agent
  /// unreachable, a failed/rejected/canceled/auth-required task) instead of
  /// an answer: the runtime then ends with ❌ instead of ✅ (spec
  /// 2026-11-11-bot-ack-reactions).
  ///
  /// Typed context (arch-canvas-search-ask.md 1.3): [context] items (group
  /// topic, space and channel canvas) go as leading text parts on the first
  /// turn of a conversation key in this bridge run, whenever a version
  /// changes, and whenever the agent context is new (no `contextId` yet, a
  /// new one from the agent, `/reset`); the told versions are kept in the
  /// state store. [groupTopic] / [groupTopicVersion] (spec
  /// 2026-11-13-group-topics) are a topic item when [context] has none, and
  /// the topic is metadata `jayGroupTopic` on every group turn that has
  /// one. [groupContext] (`[Meanwhile in the group: ...]`) is a leading
  /// text part too. An `ask:` message goes as it is (body with the
  /// excerpt): the agent keeps its context. [ask] marks such a turn: its
  /// text is a question, never a slash command, so a question starting
  /// with `/reset` or a skill name neither erases the context nor selects
  /// a skill.
  ///
  /// [mutating] is the durable mutation guard of the turn's run
  /// (`RunHandle.mutating`): every SendMessage goes through it (see
  /// [_submit]). Null = no run (tests of the exchange alone).
  Future<bool> handle({
    required String conversationId,
    required String text,
    required ChatSink sink,
    String? senderLabel,
    String? groupTopic,
    int? groupTopicVersion,
    String? groupContext,
    List<BotContextItem> context = const [],
    A2aTurnCancel? cancel,
    String? note,
    bool ask = false,
    A2aMutating? mutating,
  }) async {
    var outgoing = text.trim();
    if (outgoing.isEmpty) return false;

    final slash = ask ? null : parseSlashCommand(outgoing);
    if (slash != null && slash.command == resetCommand) {
      await _context.forget(conversationId);
      await state.reset(conversationId);
      await sink.reply(BridgeTexts.reset);
      return false;
    }
    final skill = slash == null ? null : _skills[slash.command];
    if (skill != null) {
      // A2A has no "invoke skill X" field in a message; a readable prefix is
      // what every LLM-backed agent understands.
      outgoing = slash!.args.isEmpty
          ? '[Skill: ${skill.id}]'
          : '[Skill: ${skill.id}] ${slash.args}';
    }
    if (senderLabel != null) outgoing = '[from $senderLabel] $outgoing';
    final items = [
      ...context,
      if (groupTopic != null &&
          groupTopic.isNotEmpty &&
          !context.any((c) => c.kind == ContextKind.groupTopic))
        BotContextItem(
          kind: ContextKind.groupTopic,
          trust: ContextTrust.members,
          text: groupTopic,
          version: groupTopicVersion,
        ),
    ];
    final before = state.get(conversationId).contextId;
    final due = await _context.take(conversationId, before ?? '', items);
    final leading = [
      ...due.map(ContextAnnouncer.block),
      ?groupContext,
      if (ask) askReadOnlyHint,
    ];
    // WHY an `ask:` never continues a task: an `input-required` task waits
    // for the user's next message and may act on it (a pending "shall I
    // deploy?"). A history excerpt sent as that input could advance the
    // action. The ask goes out as a NEW task in the same context, and the
    // waiting task stays in its own slot of the state store: every write of
    // an ask turn goes through [_remember] and never touches it.
    final metadata = groupTopic == null || groupTopic.isEmpty
        ? null
        : <String, Object?>{'jayGroupTopic': groupTopic};

    final deadline = DateTime.now().add(timeout);
    final run = _Run(
      this,
      sink,
      cancel: cancel,
      note: note,
      mutating: mutating,
    );
    try {
      return await _exchange(
        conversationId,
        outgoing,
        deadline,
        run,
        leading: leading,
        metadata: metadata,
        resume: !ask,
      );
    } on _TurnStopped {
      // The runtime reports the stop; the progress note says so.
      await run.stopped();
      return false;
    } on TimeoutException {
      if (cancel?.isStopped ?? false) {
        await run.stopped();
        return false;
      }
      log('A2A: timeout in conversation $conversationId');
      await run.deliver(BridgeTexts.timeout(timeout));
    } on A2aException catch (e) {
      log('A2A: $e');
      await run.deliver(
        e.isAuth ? BridgeTexts.auth(e.httpStatus!) : BridgeTexts.unreachable,
      );
    } on IOException catch (e) {
      log('A2A: $e');
      await run.deliver(BridgeTexts.unreachable);
    } finally {
      // The agent named the context only in its answer: what was told
      // belongs to it. A DIFFERENT id than before is a new context, which
      // hears everything on the next turn (AC-F15).
      final after = state.get(conversationId).contextId;
      if (before == null && after != null) {
        _context.rebind(conversationId, after);
      }
      if (ask) {
        // The ask's own task is never kept either (an agent that answers a
        // read-only question with "need input" gets no follow-up into it):
        // its slot is emptied once the turn is over. A crash before this
        // line leaves only that slot behind, which nothing resumes.
        final now = state.get(conversationId);
        if (now.askTaskId != null) {
          await state.setAsk(
            conversationId,
            contextId: now.contextId,
            askTaskId: null,
          );
        }
      }
    }
    return true;
  }

  /// Persists what a turn learned. An ordinary turn owns the resumable
  /// task; an `ask:` turn ([ask]) writes its task into the separate ask
  /// slot and carries the ordinary task over unchanged (one atomic write,
  /// see [StateStore.setAsk]).
  Future<void> _remember(
    String conversationId, {
    required bool ask,
    String? contextId,
    String? taskId,
  }) => ask
      ? state.setAsk(conversationId, contextId: contextId, askTaskId: taskId)
      : state.set(
          conversationId,
          ConversationState(contextId: contextId, taskId: taskId),
        );

  Duration _remaining(DateTime deadline) {
    final left = deadline.difference(DateTime.now());
    if (left <= Duration.zero) throw TimeoutException(null, timeout);
    return left;
  }

  /// True = the turn failed (see [handle]).
  Future<bool> _exchange(
    String conversationId,
    String text,
    DateTime deadline,
    _Run run, {
    List<String> leading = const [],
    Map<String, Object?>? metadata,
    bool resume = true,
  }) async {
    final stored = state.get(conversationId);
    // An `ask:` turn: the remembered task is not named and no write of
    // this turn may touch it (see [handle] and [_remember]).
    final ask = !resume;
    final before = resume
        ? stored
        : ConversationState(contextId: stored.contextId);
    A2aResult result;
    try {
      result = await _submit(
        run,
        (onSubmitted) => client.sendMessage(
          text,
          contextId: before.contextId,
          taskId: before.taskId,
          leadingTexts: leading,
          metadata: metadata,
          timeout: _remaining(deadline),
          onSubmitted: onSubmitted,
        ),
      );
    } on A2aException catch (e) {
      // WHY retry without the task: the remembered input-required task may
      // have expired or been finished on the agent side (restart, timeout),
      // and the agent then refuses the taskId (TaskNotFound, terminal task).
      // The user's message is still meant for the conversation, so send it
      // once more as a new task in the same context.
      if (before.taskId == null || e.rpcCode == null) rethrow;
      log('A2A: task ${before.taskId} refused ($e); sending as a new task.');
      await _remember(conversationId, ask: ask, contextId: before.contextId);
      result = await _submit(
        run,
        (onSubmitted) => client.sendMessage(
          text,
          contextId: before.contextId,
          leadingTexts: leading,
          metadata: metadata,
          timeout: _remaining(deadline),
          onSubmitted: onSubmitted,
        ),
      );
    }

    final contextId = result.contextId ?? before.contextId;
    final cancel = run.cancel;
    if (cancel != null && cancel.isStopped) {
      // Stopped while the send was in flight (detached): the answer that
      // came anyway is dropped; the context is kept.
      await _remember(conversationId, ask: ask, contextId: contextId);
      throw const _TurnStopped();
    }
    switch (result) {
      case A2aMessage():
        // A direct message closes nothing and opens nothing: no task to keep.
        await _remember(conversationId, ask: ask, contextId: contextId);
        await run.deliver(
          result.text.isEmpty ? BridgeTexts.empty : result.text,
        );
        return false;
      case A2aTask():
        var task = result;
        cancel?.taskId = task.id;
        while (!task.state.isSettled) {
          await run.showProgress(task.statusText);
          await Future.any([
            Future<void>.delayed(_min(pollInterval, _remaining(deadline))),
            ?cancel?.stopped,
          ]);
          if (cancel != null && cancel.isStopped) {
            // Canceled (or detached): the task is not continued.
            await _remember(
              conversationId,
              ask: ask,
              contextId: task.contextId ?? contextId,
            );
            throw const _TurnStopped();
          }
          task = await _poll(task.id, deadline);
        }
        return _settle(
          conversationId,
          task,
          task.contextId ?? contextId,
          run,
          ask: ask,
        );
    }
  }

  static Duration _min(Duration a, Duration b) => a < b ? a : b;

  /// One SendMessage as a mutation of the turn's run (arch-steering-model.md
  /// 3.6), reported to [MutationFlight.current] like a relay send, an API
  /// request or a named action of the LLM bridge.
  ///
  /// WHY the send is a mutation: the message is an instruction ("deploy
  /// it"), and an agent that accepted it starts acting. Outside the guard a
  /// crash after the agent had the message left no trace on disk, and
  /// recovery sent the same instruction a second time. Now:
  /// - the in-flight marker is on disk BEFORE the request (`mutating`);
  /// - the step is open from the moment the connection stands;
  /// - the agent's answer (a message or a task) settles it as accepted: a
  ///   side effect of the run, so a crash while the task is polled does not
  ///   send again;
  /// - a failure after submission (timeout, dropped connection, 5xx, a
  ///   stop while in flight) leaves it open: the marker stays, recovery
  ///   does not send again and tells the sender the outcome is unknown;
  /// - an answer that says the agent did not take it ([_refused]) or a
  ///   connection that was never made changed nothing: no mark, a
  ///   recovered turn may send.
  Future<A2aResult> _submit(
    _Run run,
    Future<A2aResult> Function(void Function() onSubmitted) send,
  ) async {
    Future<A2aResult> guarded() async {
      final flight = MutationFlight.current;
      final step = Object();
      try {
        final result = await _orStopped(
          run.cancel,
          send(() => flight?.submitted(step)),
        );
        flight?.accepted(step);
        return result;
      } on A2aException catch (e) {
        if (_refused(e)) flight?.refused(step);
        rethrow;
      }
    }

    final mutating = run.mutating;
    if (mutating == null) return guarded();
    try {
      return await mutating(sendMutation, guarded);
    } on BotRunStopped {
      // The run is already stopping: nothing new goes to the agent.
      throw const _TurnStopped();
    }
  }

  /// The agent answered and did NOT take the message: a JSON-RPC error on
  /// a normal HTTP answer, or an HTTP refusal (the same rule as
  /// `MutationBoundary`: below 500 and not 408). A 5xx, also one with an
  /// error body, may come from a proxy in front of an agent that has it.
  static bool _refused(A2aException e) {
    final status = e.httpStatus;
    if (status == null) return e.rpcCode != null;
    return status < 500 && status != 408;
  }

  /// [send], unless the turn is stopped first: the blocking send cannot be
  /// cancelled on the agent (no task id yet), so the bridge stops waiting
  /// and the runtime reports `detached`; a late answer is dropped.
  static Future<A2aResult> _orStopped(
    A2aTurnCancel? cancel,
    Future<A2aResult> send,
  ) {
    if (cancel == null) return send;
    // A send that fails after the stop must not surface as unhandled.
    send.ignore();
    return Future.any([
      send,
      cancel.stopped.then<A2aResult>((_) => throw const _TurnStopped()),
    ]);
  }

  /// One GetTask, retried on transient errors until [deadline].
  ///
  /// WHY only transient errors are swallowed: a 5xx or a dropped connection
  /// during a long task says nothing about the task itself; an auth or
  /// protocol error will not heal by asking again.
  Future<A2aTask> _poll(String taskId, DateTime deadline) async {
    while (true) {
      final left = _remaining(deadline);
      try {
        final cap = const Duration(seconds: 30);
        return await client.getTask(taskId, timeout: left < cap ? left : cap);
      } on A2aException catch (e) {
        if (!e.isTransient) rethrow;
        log('A2A: GetTask $taskId: $e (retrying)');
      } on IOException catch (e) {
        log('A2A: GetTask $taskId: $e (retrying)');
      } on TimeoutException {
        log('A2A: GetTask $taskId timed out (retrying)');
      }
      await Future<void>.delayed(_min(pollInterval, _remaining(deadline)));
    }
  }

  /// Delivers the task's outcome; true when it is an error (see [handle]).
  Future<bool> _settle(
    String conversationId,
    A2aTask task,
    String? contextId,
    _Run run, {
    required bool ask,
  }) async {
    final text = task.text;
    // Only input-required keeps the task: the next message answers it.
    // auth-required is also "interrupted", but the bridge cannot complete
    // an auth flow, so the user's next message starts a new task instead.
    final keepTask =
        task.state == TaskState.inputRequired && task.id.isNotEmpty;
    await _remember(
      conversationId,
      ask: ask,
      contextId: contextId,
      taskId: keepTask ? task.id : null,
    );
    final reason = _short(text);
    final answer = switch (task.state) {
      TaskState.completed => text.isEmpty ? BridgeTexts.empty : text,
      TaskState.inputRequired => text.isEmpty ? BridgeTexts.needsInput : text,
      TaskState.authRequired => BridgeTexts.authRequired(reason),
      TaskState.failed => BridgeTexts.failed(reason),
      TaskState.rejected => BridgeTexts.rejected(reason),
      TaskState.canceled => BridgeTexts.canceled,
      _ => text.isEmpty ? BridgeTexts.empty : text,
    };
    await run.deliver(answer);
    return const {
      TaskState.authRequired,
      TaskState.failed,
      TaskState.rejected,
      TaskState.canceled,
    }.contains(task.state);
  }

  /// Error reasons come from the agent and may be long stack traces; the
  /// chat gets a readable excerpt (the full text is the agent's to log).
  static String _short(String text) {
    final t = text.trim();
    return t.length <= 500 ? t : '${t.substring(0, 497)}...';
  }
}

/// Per-message progress bookkeeping.
class _Run {
  _Run(this.bridge, this.sink, {this.cancel, this.note, this.mutating});

  final A2aBridge bridge;
  final ChatSink sink;
  final A2aTurnCancel? cancel;

  /// The durable mutation guard of the turn's run, or null (no run).
  final A2aMutating? mutating;

  /// A line in front of the answer ("(Model choice ignored: ...)").
  final String? note;
  ProgressHandle? _progress;
  String? _shown;
  var _edits = 0;

  static String _progressText(String status) {
    final s = status.trim();
    if (s.isEmpty) return BridgeTexts.working;
    final short = s.length <= 300 ? s : '${s.substring(0, 297)}...';
    return '${BridgeTexts.working}\n$short';
  }

  /// Posts the progress message once, then edits it only when the agent's
  /// status text CHANGES (not on every poll) and at most
  /// [A2aBridge.maxProgressEdits] times.
  Future<void> showProgress(String status) async {
    final text = _progressText(status);
    if (text == _shown) return;
    final existing = _progress;
    if (existing == null) {
      _progress = await sink.progress(text);
    } else {
      if (_edits >= bridge.maxProgressEdits) return;
      _edits++;
      await existing.update(text);
    }
    _shown = text;
  }

  /// The final answer: the progress message becomes its first chunk (so the
  /// chat does not keep a stale "Working on it..."), further chunks follow
  /// as replies.
  Future<void> deliver(String text) async {
    final chunks = splitMessage(note == null ? text : '$note\n$text');
    if (chunks.isEmpty) return;
    var rest = chunks;
    final progress = _progress;
    if (progress != null) {
      try {
        await (progress is ClosableProgress
            ? progress.close(chunks.first)
            : progress.update(chunks.first));
        rest = chunks.sublist(1);
      } catch (e) {
        // An edit can fail; the answer must still arrive. A closable
        // progress sends it as a stand-in for the edit, so a bot that did
        // get the edit does not act twice.
        bridge.log('A2A: progress edit failed ($e); replying instead.');
        if (progress is ClosableProgress) {
          await progress.resend(chunks.first);
          rest = chunks.sublist(1);
        }
      }
    }
    for (final chunk in rest) {
      await sink.reply(chunk);
    }
  }

  /// The turn was stopped (3.4): the progress note says so and loses its
  /// Stop button; nothing new is posted.
  Future<void> stopped() async {
    final progress = _progress;
    if (progress == null) return;
    try {
      await (progress is ClosableProgress
          ? progress.stop(RunTexts.stoppedMark)
          : progress.update(RunTexts.stoppedMark));
    } catch (e) {
      bridge.log('A2A: progress edit failed ($e).');
    }
  }
}
