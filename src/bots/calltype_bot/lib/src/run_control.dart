/// Steering, queue, stop and run state of a bot (spec
/// docs/superpowers/specs/2026-12-09-spaces/arch-steering-model.md sections
/// 2.3, 3 and 5).
///
/// [RunCoordinator] is the state machine of section 3.2, one per bot, keyed
/// by conversation key (thread-aware). It never sends anything itself: the
/// runtime ([RunHost], implemented by `CallTypeBot`) reacts, replies, sends
/// run states and starts turns. That keeps the rules testable without
/// crypto and keeps the hot runtime file small.
///
/// WHY state transitions are synchronous: cancel, completion and every
/// reply effect must be serialized per key (section 3.6). Dart runs one
/// event at a time, so a transition that does not await in between is
/// atomic; that is the "lock". Waiting (kill timeout, provider cancel)
/// happens outside the transitions.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:calltype_core/crypto/bot_delegation.dart' show BotScope;
import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';

import 'encrypted_file_store.dart';

export 'package:calltype_core/messaging/run_options.dart'
    show
        RunMode,
        RunRequest,
        parseRunRequest,
        runEffortPattern,
        runIdPattern,
        runKey,
        runModelIdPattern;
export 'package:calltype_core/messaging/run_state.dart'
    show
        BotMessageOutcome,
        BotRunInfo,
        BotRunQuery,
        BotRunResult,
        BotRunOutcome,
        BotRunPhase,
        BotRunReason,
        BotRunRights,
        BotRunSideEffects,
        BotRunState,
        SteerSupport,
        botRunQueryType,
        botRunStateType,
        maxBotRunModels;

/// What happened to a message that arrived while its key was busy.
enum BusyOutcome { steered, restarted, queued, interrupted, refused }

/// Busy handling of [CallTypeBot.onMessage] (section 3.1).
class BusyPolicy {
  const BusyPolicy({
    this.maxQueued = 10,
    this.enabled = true,
    this.stopCommand = true,
  });

  /// Messages waiting per conversation key; more are refused.
  final int maxQueued;

  /// False = the behaviour before this epic: a message during a turn waits
  /// silently in the handler queue, no run state, no `/stop`.
  final bool enabled;

  /// The runtime handles `/stop` and `/stop all` itself (section 3.4). A
  /// bridge whose operator defined its own `stop` command turns this off.
  final bool stopCommand;
}

/// Timings of the stop path (section 3.4); tests shorten them.
class RunTimings {
  const RunTimings({
    this.killTimeout = const Duration(seconds: 10),
    this.detachAfter = const Duration(seconds: 60),
    this.coalesce = const Duration(seconds: 1),
  });

  /// A cancelled backend that ends within this was `stopped`.
  final Duration killTimeout;

  /// After `stop_failed` the key stays busy at most this long (`detached`).
  final Duration detachAfter;

  /// At most one run state per recipient and key per this.
  final Duration coalesce;
}

/// The rights a run acts with: its initiator's effective scopes in that
/// conversation when the run started (section 3.6).
class RunAuthority {
  const RunAuthority({
    required this.initiatorId,
    required this.scopes,
    required this.conversationKey,
  });

  final String initiatorId;
  final Set<BotScope> scopes;
  final String conversationKey;

  /// The privileged scopes this run holds: a steer from somebody else must
  /// cover all of them (otherwise it would ride on more authority than its
  /// sender has).
  Set<BotScope> get privileged => scopes.intersection(BotScope.privileged);

  /// [other] covers every privileged scope of this run.
  bool coveredBy(Set<BotScope> other) => other.containsAll(privileged);
}

/// The provider cannot be stopped (e.g. an A2A agent that answers "not
/// cancelable"): the stop result is `stop_failed`.
class RunNotCancelable implements Exception {
  const RunNotCancelable([this.detail]);
  final String? detail;
  @override
  String toString() => 'RunNotCancelable(${detail ?? ''})';
}

/// Thrown by a reply of a run that is stopping or ended: its output is
/// dropped by run id (section 3.6).
class BotRunStopped implements Exception {
  const BotRunStopped(this.runId);
  final String runId;
  @override
  String toString() => 'BotRunStopped($runId)';
}

/// How a bridge's turn can be steered and cancelled (section 3.1).
class RunControl {
  RunControl({
    required this.support,
    this.inject,
    required this.cancel,
    this.detachOnCancel = false,
    this.detachWhen,
  }) : assert(support != SteerSupport.native || inject != null);

  /// What a steer does for this provider.
  final SteerSupport support;

  /// `native`: hands [RunSubject.text] to the running provider; true =
  /// accepted. False (the run is ending) sends the message to the queue.
  final Future<bool> Function(RunSubject message)? inject;

  /// Stops the provider (kill, abort, `tasks/cancel`). May throw
  /// [RunNotCancelable].
  final Future<void> Function() cancel;

  /// The backend cannot really be stopped; cancel only stops listening, so
  /// a stop is reported `detached` (Hermes without a stop endpoint).
  final bool detachOnCancel;

  /// Decided at cancel time instead of up front: a bridge that only learns
  /// during the run whether its backend has a stop endpoint (Hermes: the
  /// run id arrives with the first stream event) answers true when the
  /// cancel could only stop listening.
  final bool Function()? detachWhen;

  /// The run ends `detached` instead of `stopped` when cancelled.
  bool get detaches => detachOnCancel || (detachWhen?.call() ?? false);
}

/// Why a run is being cancelled.
enum CancelReason { stop, interrupt, restart, revoked }

/// One message as the coordinator sees it. [ref] is the runtime's own
/// object (a `BotMessage`), never inspected here.
class RunSubject {
  RunSubject({
    required this.id,
    required this.senderId,
    required this.conversationKey,
    required this.conversationId,
    this.groupId,
    this.threadRoot,
    this.request,
    this.createdAt,
    this.text = '',
    this.ref,
    this.ask = false,
    this.redacted = false,
  });

  final String id;

  /// The sender's identity (lower-case).
  final String senderId;
  final String conversationKey;
  final String conversationId;
  final String? groupId;
  final String? threadRoot;

  /// The `run` object addressed to THIS bot, or null.
  final RunRequest? request;

  /// The sender's `createdAt` (only the typed `/stop` rule reads it).
  final DateTime? createdAt;
  final String text;
  final Object? ref;

  /// A valid `ask:` message (arch-canvas-search-ask.md 3.3): it must run as
  /// its own read-only turn, so it is never steered into a run, never
  /// merged by a restart, and an ordinary message never merges into it.
  final bool ask;

  /// Restored from a durable record that kept no content (an `ask:` whose
  /// excerpt must not reach the queue file): it cannot run again, its
  /// sender is told to ask again.
  final bool redacted;
}

/// A turn in progress for one conversation key (section 3.1).
class RunHandle {
  RunHandle._({
    required this.id,
    required this.subject,
    required this.authority,
    required this.control,
    required this.startedAt,
    this.merged = const [],
  });

  /// Random, `^[a-z0-9]{12}$`: in button ids, the run state and controls.
  final String id;

  /// The message that started the run (M1).
  final RunSubject subject;

  /// Earlier messages merged into this run by a restart (M1 when this run
  /// answers M1 + M2), oldest first.
  final List<RunSubject> merged;
  final RunAuthority authority;
  final RunControl control;
  final DateTime startedAt;

  String get conversationKey => subject.conversationKey;
  String get initiatorId => authority.initiatorId;

  /// Messages steered into this run (they share its final reaction).
  final steered = <RunSubject>[];

  BotRunPhase get phase => _phase;
  var _phase = BotRunPhase.running;

  /// Set when [phase] is `ended`.
  BotRunOutcome? get outcome => _outcome;
  BotRunOutcome? _outcome;

  /// Why it is being cancelled, or null.
  CancelReason? get cancelReason => _cancelReason;
  CancelReason? _cancelReason;

  /// A reply was sent or an action completed.
  bool get hasSideEffects => _sideEffects;
  var _sideEffects = false;

  /// A mutating call or action in flight (the oldest one), or one whose
  /// outcome stayed uncertain (see [mutating]), or null.
  String? get inFlight => _flights.isNotEmpty
      ? _flights.values.first
      : _uncertain.values.firstOrNull;

  /// WHY one entry per call: the RPC server dispatches requests
  /// concurrently, so two mutations of one run can overlap. With a single
  /// slot the first to finish (or fail) would clear the marker of the one
  /// still running, and a crash after that one committed would replay the
  /// turn as if nothing had happened.
  final _flights = <Object, String>{};

  /// Name of the call that was in flight when the run was cancelled.
  /// Also a call whose submission failed with an unknown outcome.
  String? get ambiguousMethod => _ambiguous ?? _uncertain.values.firstOrNull;
  String? _ambiguous;

  BotRunSideEffects get sideEffects => ambiguousMethod != null
      ? BotRunSideEffects.unknown
      : _sideEffects
      ? BotRunSideEffects.some
      : BotRunSideEffects.none;

  /// Output of this run is still wanted (it is not stopping or ended).
  bool get acceptsOutput => _phase == BotRunPhase.running;

  final _ended = Completer<void>();

  /// Completes when the run ended (also when it was detached).
  Future<void> get ended => _ended.future;

  final _detached = Completer<void>();

  /// Completes when the runtime gave up waiting for the backend; the turn's
  /// handler may still run but nothing of it is sent.
  Future<void> get detached => _detached.future;

  /// Records a completed reply (the runtime calls it after a send).
  void markSideEffect() {
    if (!_sideEffects) {
      _sideEffects = true;
      _onSideEffect?.call(this);
    }
  }

  void Function(RunHandle)? _onSideEffect;
  Future<void>? Function(RunHandle, String)? _beforeMutation;
  void Function(RunHandle)? _afterMutation;

  /// Mutations that were handed to the relay or the API and then failed:
  /// nobody knows whether they committed. Keyed by the mutation's stable
  /// key (a reply's message id), or by the flight itself when it has none. An entry keeps
  /// [inFlight] set, so the durable marker stays on disk and a restart
  /// reports an uncertain side effect instead of running the turn again.
  final _uncertain = <Object, String>{};

  /// Runs a mutating call or action of this run. Refused once the run is
  /// stopping (no new tool call after a stop). A cancel while it is in
  /// flight makes [sideEffects] `unknown` with [method] named.
  ///
  /// One call can make SEVERAL changes, each with its own boundary (a
  /// `groups.create` is an API request that creates the group, another
  /// that takes the topic version, then the topic message through the
  /// relay). How a FAILED call is recorded depends on how far each of them
  /// got; the code at the boundary reports that through
  /// [MutationFlight.current] (the relay send routine and, for API
  /// requests, `MutationBoundary`):
  /// - nothing reached the relay or the server, or the server refused it:
  ///   nothing happened, the marker is cleared;
  /// - one step was accepted and a LATER step threw (the next request, the
  ///   local bookkeeping): the accepted step IS a side effect, recorded as
  ///   one. WHY per step: with only the relay reporting, a group that was
  ///   created followed by a failed topic looked like "nothing happened",
  ///   the marker was cleared, and a crash later in the turn let recovery
  ///   run the request again and create a second group;
  /// - a step was submitted and the submission failed: the relay or the
  ///   server may or may not have stored it. WHY the marker stays:
  ///   clearing it here made a crash later in the same turn look
  ///   side-effect free, and recovery answered a second time. A later
  ///   successful attempt with the same key (a retried reply keeps its
  ///   message id) settles it.
  Future<T> mutating<T>(String method, Future<T> Function() call) async {
    if (!acceptsOutput) throw BotRunStopped(id);
    final flight = MutationFlight._();
    _flights[flight] = method;
    // WHY durable before the call: if the process dies after the mutation
    // committed but before markSideEffect reached the disk, a replay would
    // treat the turn as side-effect free and run the action again. The
    // in-flight marker makes a restart report an uncertain side effect
    // instead. A failed write refuses the mutation.
    // Null when there is no durable record to mark (no queue file): then
    // the call starts synchronously, as before.
    final marking = _beforeMutation?.call(this, method);
    try {
      if (marking != null) {
        await marking;
        if (!acceptsOutput) throw BotRunStopped(id);
      }
      final result = await runZoned(
        call,
        zoneValues: {MutationFlight._zoneKey: flight},
      );
      markSideEffect();
      return result;
    } catch (_) {
      if (flight._anyAccepted) markSideEffect();
      for (final key in flight._pending) {
        _uncertain[key] = method;
      }
      rethrow;
    } finally {
      flight._closed = true;
      _flights.remove(flight);
      for (final key in flight._settled) {
        _uncertain.remove(key);
      }
      // Reached only when the process is alive. With every call resolved
      // and none uncertain the marker goes; otherwise it stays on disk.
      _afterMutation?.call(this);
    }
  }

  BotRunInfo info() => BotRunInfo(
    id: id,
    phase: _phase,
    initiator: initiatorId,
    startedAt: startedAt.millisecondsSinceEpoch,
    steer: control.support,
    outcome: _phase == BotRunPhase.ended ? _outcome : null,
    sideEffects: _phase == BotRunPhase.ended ? sideEffects : null,
  );

  @override
  String toString() => 'RunHandle($id, $conversationKey, $_phase)';
}

/// How far one [RunHandle.mutating] call got, reported by the code that
/// talks to the relay or to the API, once per change the call makes.
///
/// WHY a zone value and not a parameter: the mutation closures come from
/// the bridges and reach the relay through many public send methods; the
/// places that know a boundary are the runtime's send routine and the HTTP
/// client, far below them. They ask for [current] and report; outside a
/// mutation [current] is null and nothing is recorded.
final class MutationFlight {
  MutationFlight._();

  static final _zoneKey = Object();

  /// The mutation this code runs in, or null.
  static MutationFlight? get current {
    final f = Zone.current[_zoneKey];
    return f is MutationFlight && !f._closed ? f : null;
  }

  /// The steps that were submitted and are neither accepted nor refused,
  /// by key (the flight itself stands for a step without one). WHY a set:
  /// one call has several boundaries (see [RunHandle.mutating]) and each
  /// is settled on its own; a single flag let the acceptance of one step
  /// hide another that was still open.
  final _pending = <Object>{};
  var _anyAccepted = false;
  var _closed = false;
  final _settled = <Object>{};

  /// About to hand a step to the relay or the server: from here on a
  /// failure leaves its outcome unknown. [key] names it across attempts (a
  /// message id that a retry reuses).
  void submitted([Object? key]) {
    if (_closed) return;
    _pending.add(key ?? this);
  }

  /// The relay or the server accepted the step: it is committed. An
  /// earlier uncertain attempt with the same [key] is settled by this one
  /// (receivers drop the duplicate id).
  void accepted([Object? key]) {
    if (_closed) return;
    _pending.remove(key ?? this);
    _anyAccepted = true;
    if (key != null) _settled.add(key);
  }

  /// The step is KNOWN to have had no effect (the server answered that it
  /// refused the request, or the connection was never made).
  void refused([Object? key]) {
    if (_closed) return;
    _pending.remove(key ?? this);
  }
}

/// Result of a `/stop` or a Stop button press.
enum StopResult { stopped, stopFailed, detached, alreadyEnded, notAllowed }

/// What the coordinator says about a message for a key.
enum AdmitDecision {
  /// The key is idle: run the message now (the normal queue path).
  start,

  /// Handled (steered, queued, refused, or waiting for an interrupt).
  handled,
}

/// The runtime side of the coordinator. Every method must not throw (log
/// and carry on); the coordinator does not catch for it.
abstract class RunHost {
  /// The bot's identity id (lower-case).
  String get botId;

  /// The effective scopes of [identity] in the conversation of [s] now.
  Future<Set<BotScope>> scopesOf(String identity, RunSubject s);

  /// Re-authorization at dequeue (section 3.6): null = may start, else a
  /// [BotRunReason] (`left_conversation`, `not_allowed`, model reasons).
  Future<String?> reauthorize(RunSubject s);

  /// Puts [s] into the conversation's handler queue as a new turn; [merged]
  /// are earlier messages a restart merges into it.
  void dispatch(RunSubject s, {List<RunSubject> merged = const []});

  /// A reaction of the bot on [s] (no-op with reactions off).
  Future<void> react(RunSubject s, String emoji);

  /// A short text answer to [s] in its conversation.
  Future<void> notice(RunSubject s, String text);

  /// Acknowledges [s] to the server (it is now kept by the coordinator).
  Future<void> ack(RunSubject s);

  /// Sends [state] to the `runs1` devices of [identity]; [device] limits it
  /// to the device that asked (a query answer).
  Future<void> sendState(String identity, BotRunState state, {String? device});

  /// Rights of [identity] for the key of [s] while [run] is current.
  Future<BotRunRights> rightsOf(String identity, RunSubject s, RunHandle? run);

  /// The stored form of [s] (durable queue) and back; null = cannot be
  /// stored or restored (it is then not kept across a restart).
  Map<String, dynamic>? serialize(RunSubject s);
  Future<RunSubject?> restore(Map<String, dynamic> json);

  void log(String line);
}

/// Texts of the runtime (English; the app shows the run state in its own
/// language).
abstract final class RunTexts {
  static const queueFull =
      'The bot is busy and its queue is full. Try again later.';
  static const alreadyEnded = 'That task has already ended.';
  static const stopped = 'Stopped.';
  static const stopFailed =
      'The task did not stop in time. It may still finish; nothing more of '
      'it will be sent.';
  static const detached =
      'Stopped listening. The task may continue in the background; nothing '
      'more of it will be sent.';
  static const notAllowed = 'You may not stop this task.';
  static const restartFailed =
      'Your earlier request was interrupted by a restart of the bot.';
  static const sideEffects = 'An action may have completed.';

  /// A queued `ask:` lost to a restart: its excerpt is never written to
  /// the queue file, so it cannot be replayed.
  static const askLost =
      'Your question was not answered because the bot restarted. Please '
      'ask again.';
  static String ambiguous(String method) =>
      'An action may have completed ($method was in progress).';

  /// The notice of a message dropped at dequeue (epic C wording).
  static const dropped =
      'Your message was not run: you no longer have access to this bot '
      'here.';

  /// The first line of an answer whose model choice was ignored.
  static String modelIgnored(String reason) => switch (reason) {
    BotRunReason.unknownModel => '(Model choice ignored: unknown model)',
    _ => '(Model choice ignored: not allowed)',
  };

  /// The marker of a progress message whose run was stopped.
  static const stoppedMark = '(stopped)';
}

/// Run state is sent to at most this many identities per key.
const maxRunStateRecipients = 20;

/// A query keeps its sender a recipient for this long.
const runQueryInterest = Duration(minutes: 15);

/// Answers to queries per identity per minute.
const maxRunQueriesPerMinute = 6;

/// A typed `/stop` older than the run's start minus this is late.
const lateStopSlack = Duration(minutes: 2);

class _Queued {
  _Queued(this.subject, this.stored, {this.interrupt = false, this.merge});
  final RunSubject subject;

  /// Completes when the queue's own effects (ack, ⏳ or 🧭) were sent: a
  /// dequeued turn must never put its 👀 and final emoji before them.
  final ready = Completer<void>();
  final Map<String, dynamic>? stored;
  final bool interrupt;

  /// A restart: these merged messages are answered together with [subject].
  final List<RunSubject>? merge;
}

class _Key {
  _Key(this.key);
  final String key;
  RunHandle? run;

  /// Set from dispatch to the end of that turn: the key is occupied by a
  /// turn the coordinator started, even before its bridge began a run.
  RunSubject? dispatched;
  final queue = <_Queued>[];

  /// A dequeue of this key is in progress (see RunCoordinator._next).
  bool dequeuing = false;
  int seq = 0;

  /// Per identity: the newest results of its own messages (max 10).
  final results = <String, List<BotRunResult>>{};

  /// Query senders and when they asked.
  final interest = <String, DateTime>{};

  /// The last subject seen for this key (for `conversation`/`threadRoot`
  /// of a state when idle).
  RunSubject? last;

  /// Ended run shown in the next state, then cleared.
  RunHandle? endedRun;

  bool get busy => run != null || dispatched != null || queue.isNotEmpty;
}

/// Durable queue of a bot (section 5): `<store>.queue`, an
/// [EncryptedFileStore] whose key is derived from the store key, never the
/// plaintext SQLite.
class RunQueueFile {
  RunQueueFile(this._store);

  final EncryptedFileStore _store;
  static const _key = 'runs';

  Future<Map<String, dynamic>> read() async {
    final raw = await _store.read(_key);
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  Future<void> write(Map<String, dynamic> value) => value.isEmpty
      ? _store.delete(_key)
      : _store.write(_key, jsonEncode(value));
}

/// The steering state machine of one bot (sections 3.2, 3.4, 3.6).
class RunCoordinator {
  RunCoordinator({
    required this.host,
    this.policy = const BusyPolicy(),
    this.killTimeout = const Duration(seconds: 10),
    this.detachAfter = const Duration(seconds: 60),
    this.coalesce = const Duration(seconds: 1),
    this.file,
    DateTime Function()? now,
    Random? random,
  }) : _now = now ?? DateTime.now,
       _random = random ?? Random.secure();

  final RunHost host;
  final BusyPolicy policy;

  /// How long a cancelled backend may take to end (`stopped`), section 3.4.
  final Duration killTimeout;

  /// After a `stop_failed`, the key stays busy at most this long, then the
  /// run is `detached`.
  final Duration detachAfter;

  /// At most one state per identity and key per [coalesce].
  final Duration coalesce;

  /// The durable queue; null = in memory only (tests, a store without key).
  final RunQueueFile? file;
  final DateTime Function() _now;
  final Random _random;

  final _keys = <String, _Key>{};
  final _queries = <String, List<DateTime>>{};
  final _lastSent = <String, DateTime>{};
  final _pending = <String, Timer>{};
  final _sending = <Future<void>>{};

  /// The durable entries: key -> {queue: [...], running: {...}?}.
  final _durable = <String, Map<String, dynamic>>{};
  Future<void> _fileTail = Future.value();

  _Key _k(String key) => _keys.putIfAbsent(key, () => _Key(key));

  /// The run of [key], or null.
  RunHandle? current(String key) => _keys[key]?.run;

  /// Waiting messages of [key].
  int queued(String key) => _keys[key]?.queue.length ?? 0;

  /// Every key with a run or a queue (diagnostics, tests).
  Iterable<RunHandle> get runs => [
    for (final k in _keys.values)
      if (k.run != null) k.run!,
  ];

  String _newRunId() {
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return List.generate(
      12,
      (_) => alphabet[_random.nextInt(alphabet.length)],
    ).join();
  }

  // -- Admission (section 3.2) ----------------------------------------------

  /// An admitted, addressed message [s]: [AdmitDecision.start] when its key
  /// is idle (run it now), else the busy rules decide.
  Future<AdmitDecision> admit(RunSubject s) async {
    final k = _k(s.conversationKey);
    k.last = s;
    if (!policy.enabled || !k.busy) return AdmitDecision.start;
    final run = k.run;
    if (run == null || run.phase != BotRunPhase.running) {
      // Occupied by a dispatched turn, or the run is ending: wait in order.
      await _enqueue(k, s);
      return AdmitDecision.handled;
    }
    final request = s.request;
    if (request?.runId != null && request!.runId != run.id) {
      // A control for a run that ended: an ordinary message (stale_run).
      await _enqueue(k, s, reason: BotRunReason.staleRun);
      return AdmitDecision.handled;
    }
    final mode = request?.effectiveMode ?? RunMode.steer;
    if (mode == RunMode.queue) {
      await _enqueue(k, s);
      return AdmitDecision.handled;
    }
    // An `ask:` turn is read-only (no tools, no actions). Steering or a
    // restart merge would put its excerpt into a tool-enabled turn, or an
    // ordinary instruction into the read-only one, so either side being an
    // `ask:` makes the message wait for its own turn.
    if (s.ask || run.subject.ask || run.merged.any((m) => m.ask)) {
      if (mode == RunMode.interrupt) {
        // Interrupt runs the message as its own turn after the run ends;
        // no merge happens, so it stays allowed (permission checked below).
      } else {
        await _enqueue(k, s);
        return AdmitDecision.handled;
      }
    }
    final scopes = s.senderId == run.initiatorId
        ? const <BotScope>{}
        : await host.scopesOf(s.senderId, s);
    final mayControl =
        s.senderId == run.initiatorId ||
        (scopes.contains(BotScope.steer) && run.authority.coveredBy(scopes));
    // The run may have ended while the scopes were read.
    if (!identical(k.run, run) || run.phase != BotRunPhase.running) {
      await _enqueue(k, s);
      return AdmitDecision.handled;
    }
    if (!mayControl) {
      // Without permission (or with fewer privileged scopes than the run):
      // its own turn later, never injected (AC-E3, AC-E12).
      await _enqueue(k, s);
      return AdmitDecision.handled;
    }
    if (mode == RunMode.interrupt) {
      await _interrupt(k, run, s);
      return AdmitDecision.handled;
    }
    switch (run.control.support) {
      case SteerSupport.native:
        var accepted = false;
        try {
          accepted = await run.control.inject!(s);
        } catch (e) {
          host.log('Steer into run ${run.id} failed: ${e.runtimeType}');
        }
        if (accepted && run.phase == BotRunPhase.running) {
          run.steered.add(s);
          _result(k, s, BotMessageOutcome.steered);
          _touch(k);
          await host.ack(s);
          await host.react(s, AckEmoji.steered);
          return AdmitDecision.handled;
        }
        await _enqueue(k, s);
        return AdmitDecision.handled;
      case SteerSupport.restart:
        // A restart answers the original prompt again, so it is allowed
        // only while nothing of the run can have taken effect: no completed
        // side effect AND no mutation still in flight (it may commit while
        // the run is being cancelled).
        if (s.senderId == run.initiatorId &&
            !run.hasSideEffects &&
            run.inFlight == null) {
          await _restart(k, run, s);
          return AdmitDecision.handled;
        }
        await _enqueue(k, s);
        return AdmitDecision.handled;
      case SteerSupport.queue:
        await _enqueue(k, s);
        return AdmitDecision.handled;
    }
  }

  Future<void> _enqueue(_Key k, RunSubject s, {String? reason}) async {
    if (k.queue.length >= policy.maxQueued) {
      _result(k, s, BotMessageOutcome.refused, reason: BotRunReason.queueFull);
      _touch(k);
      await host.ack(s);
      await host.react(s, AckEmoji.failed);
      await host.notice(s, RunTexts.queueFull);
      return;
    }
    final stored = host.serialize(s);
    final q = _Queued(s, stored);
    k.queue.add(q);
    try {
      // Durable BEFORE the reaction and the state (section 5), and before
      // the ack: once acked, the file is the only copy.
      final saved = await _persistOk();
      _positions(k, reason: reason, subject: s);
      _touch(k);
      await _ackIfKept(s, saved: saved);
      await host.react(s, AckEmoji.queued);
    } finally {
      q.ready.complete();
    }
  }

  /// Rewrites the `queued` results with their positions.
  void _positions(_Key k, {String? reason, RunSubject? subject}) {
    for (var i = 0; i < k.queue.length; i++) {
      final q = k.queue[i];
      if (q.interrupt || q.merge != null) continue;
      _result(
        k,
        q.subject,
        BotMessageOutcome.queued,
        position: i + 1,
        reason: identical(q.subject, subject) ? reason : null,
        keepReason: !identical(q.subject, subject),
      );
    }
  }

  /// Acks a message that waits in the queue only when the queue file holds
  /// a complete copy of it. Otherwise (a failed write, or an `ask:` whose
  /// excerpt never goes to disk) the ack waits for the end of its turn
  /// (the handler acks then), so the relay keeps its copy meanwhile and a
  /// failed write is never reported as delivered.
  Future<void> _ackIfKept(RunSubject s, {required bool saved}) async {
    if (!saved) {
      host.log('Run queue not saved: message ${s.id} is kept in memory only.');
      return;
    }
    if (s.ask) return;
    await host.ack(s);
  }

  Future<void> _interrupt(_Key k, RunHandle run, RunSubject s) async {
    // M2 starts right after R ends, ahead of the waiting messages.
    final q = _Queued(s, host.serialize(s), interrupt: true);
    k.queue.insert(0, q);
    try {
      final saved = await _persistOk();
      _result(k, s, BotMessageOutcome.interrupted);
      _positions(k);
      await _ackIfKept(s, saved: saved);
    } finally {
      q.ready.complete();
    }
    unawaited(_cancel(k, run, CancelReason.interrupt));
  }

  Future<void> _restart(_Key k, RunHandle run, RunSubject s) async {
    final merge = [...run.merged, run.subject];
    final q = _Queued(s, host.serialize(s), merge: merge);
    k.queue.insert(0, q);
    // WHY the cancel starts before the first await: it turns the run
    // `stopping` synchronously, which refuses every new mutation. Were the
    // queue file written first, a tool call could start (and commit) in
    // that gap and the merged prompt would then run it a second time. The
    // dequeue still waits for [q.ready], so the order of effects is kept.
    unawaited(_cancel(k, run, CancelReason.restart));
    try {
      final saved = await _persistOk();
      _result(k, s, BotMessageOutcome.restarted);
      _positions(k);
      await _ackIfKept(s, saved: saved);
      await host.react(s, AckEmoji.steered);
    } finally {
      q.ready.complete();
    }
  }

  // -- Run lifecycle ----------------------------------------------------------

  /// A bridge registers the turn of [s] (section 3.1).
  RunHandle begin(
    RunSubject s,
    RunControl control,
    RunAuthority authority, {
    List<RunSubject> merged = const [],
    String? choiceReason,
  }) {
    final k = _k(s.conversationKey);
    final previous = k.run;
    if (previous != null && previous.phase != BotRunPhase.ended) {
      // Two turns of one key never overlap in the handler queue; a second
      // begin means a bridge began twice. The newer one wins.
      host.log('Run ${previous.id} replaced by a new run on its key.');
    }
    final run = RunHandle._(
      id: _newRunId(),
      subject: s,
      authority: authority,
      control: control,
      startedAt: _now(),
      merged: merged,
    );
    run._beforeMutation = (r, method) {
      final d = _durable[r.conversationKey]?['running'];
      if (d is! Map || d['id'] != s.id || file == null) return null;
      d['inFlight'] = method;
      return _persistOk().then((ok) {
        if (!ok) throw StateError('run queue not saved before $method');
      });
    };
    run._afterMutation = (r) {
      final d = _durable[r.conversationKey]?['running'];
      if (d is! Map || d['id'] != s.id) return;
      // Another mutation of this run is still in flight, or one ended with
      // an unknown outcome: the marker stays on disk (the file already says
      // "in flight", no write needed).
      final other = r.inFlight;
      if (other != null) {
        d['inFlight'] = other;
      } else if (d.remove('inFlight') != null) {
        unawaited(_persist());
      }
    };
    run._onSideEffect = (r) {
      final d = _durable[r.conversationKey]?['running'];
      if (d is Map && d['id'] == s.id) {
        d['sideEffects'] = true;
        unawaited(_persist());
      }
    };
    k.run = run;
    k.last = s;
    _result(k, s, BotMessageOutcome.started, reason: choiceReason);
    for (final m in merged) {
      _result(k, m, BotMessageOutcome.started);
    }
    final d = _durable[s.conversationKey]?['running'];
    if (d is Map && d['id'] == s.id) {
      d['runId'] = run.id;
      d['startedAt'] = run.startedAt.millisecondsSinceEpoch;
      unawaited(_persist());
    }
    _touch(k);
    return run;
  }

  /// The turn of [s] ended (its handler returned or threw). [run] is the
  /// handle the bridge began, or null when it began none. Returns the
  /// ended run (outcome set) or null.
  RunHandle? finish(RunSubject s, RunHandle? run, {required bool failed}) {
    final k = _k(s.conversationKey);
    if (run != null && run._phase != BotRunPhase.ended) {
      final stopping = run._phase == BotRunPhase.stopping;
      _end(
        run,
        stopping
            ? (run.control.detaches
                  ? BotRunOutcome.detached
                  // Ended after the kill timeout: stays reported stop_failed.
                  : run._outcome == BotRunOutcome.stopFailed
                  ? BotRunOutcome.stopFailed
                  : BotRunOutcome.stopped)
            : failed
            ? BotRunOutcome.failed
            : BotRunOutcome.done,
      );
      if (!stopping && !failed) {
        for (final m in [run.subject, ...run.merged, ...run.steered]) {
          _result(k, m, BotMessageOutcome.done);
        }
      }
    }
    if (identical(k.run, run)) {
      k.endedRun = run;
      k.run = null;
    }
    if (identical(k.dispatched, s) || k.dispatched?.id == s.id) {
      k.dispatched = null;
    }
    final d = _durable[s.conversationKey];
    if (d != null && d['running'] is Map && d['running']['id'] == s.id) {
      d.remove('running');
      unawaited(_persist());
    }
    _touch(k);
    unawaited(_next(k));
    return run;
  }

  void _end(RunHandle run, BotRunOutcome outcome) {
    if (run._phase == BotRunPhase.ended) return;
    if (run.inFlight != null && run._cancelReason != null) {
      run._ambiguous = run.inFlight;
    }
    run._phase = BotRunPhase.ended;
    run._outcome = outcome;
    host.log(
      'Run ${run.id} on ${run.conversationKey} ended: ${outcome.wire}, '
      'side effects ${run.sideEffects.name}.',
    );
    if (!run._ended.isCompleted) run._ended.complete();
  }

  /// Takes the next queued message, re-authorized with the rights of now.
  ///
  /// WHY the head stays in the queue until it is dispatched: the durable
  /// lists are rebuilt from memory on every write (also one caused by
  /// another conversation). A head removed before the awaits below would
  /// vanish from the file while it has no `running` record yet, and a crash
  /// in that window would lose an acknowledged message. It leaves the
  /// queue in the same synchronous step that records it as running (or as
  /// dropped). Staying queued also keeps the key busy, so a message that
  /// arrives meanwhile cannot start ahead of it.
  Future<void> _next(_Key k) async {
    // One dequeue per key at a time: the head is still in the queue during
    // the awaits, so a second caller would take the same message.
    if (k.dequeuing) return;
    k.dequeuing = true;
    try {
      // After close nothing new starts: a run that ends during shutdown
      // must not dispatch the next queued message into a closing runtime.
      // The queue stays in the durable file and is replayed on the next
      // start.
      while (!_closed &&
          !_held &&
          k.run == null &&
          k.dispatched == null &&
          k.queue.isNotEmpty) {
        final q = k.queue.first;
        final s = q.subject;
        String? reason;
        if (q.merge == null) {
          try {
            reason = await host.reauthorize(s);
          } catch (e) {
            reason = BotRunReason.notAllowed;
          }
        }
        // `/stop all` emptied the queue, or an interrupt went ahead.
        if (!identical(k.queue.firstOrNull, q)) continue;
        if (reason != null &&
            reason != BotRunReason.modelNotAllowed &&
            reason != BotRunReason.unknownModel) {
          k.queue.removeAt(0);
          _dropDurable(k.key, s.id);
          unawaited(_persist());
          _result(k, s, BotMessageOutcome.dropped, reason: reason);
          _positions(k);
          _touch(k);
          // Its ack may have been held back (an unsaved write, an `ask:`):
          // a dropped message is final, the relay copy can go.
          await host.ack(s);
          await host.react(s, AckEmoji.failed);
          await host.notice(s, RunTexts.dropped);
          continue;
        }
        await q.ready.future;
        if (_closed || k.run != null || k.dispatched != null) return;
        if (!identical(k.queue.firstOrNull, q)) continue;
        k.queue.removeAt(0);
        k.dispatched = s;
        _moveToRunning(k.key, s);
        _positions(k);
        _touch(k);
        host.dispatch(s, merged: q.merge ?? const []);
        return;
      }
    } finally {
      k.dequeuing = false;
    }
  }

  // -- Stop (section 3.4) -----------------------------------------------------

  /// `/stop` (or `/stop all`) from [s], or the Stop button ([runId] from the
  /// button id). [typed] = a typed command without a run id (old app): the
  /// late-stop rule of section 3.4 applies.
  Future<({StopResult result, RunHandle? run})> stop(
    RunSubject s, {
    bool all = false,
    String? runId,
  }) async {
    final k = _k(s.conversationKey);
    final run = k.run;
    final id = runId ?? s.request?.runId;
    if (run == null ||
        run.phase == BotRunPhase.ended ||
        (id != null && id != run.id) ||
        (id == null &&
            s.createdAt != null &&
            s.createdAt!.isBefore(run.startedAt.subtract(lateStopSlack)))) {
      if (id != null) {
        _result(
          k,
          s,
          BotMessageOutcome.refused,
          reason: BotRunReason.alreadyEnded,
        );
        _touch(k);
      }
      return (result: StopResult.alreadyEnded, run: null);
    }
    if (s.senderId != run.initiatorId &&
        !(await host.scopesOf(s.senderId, s)).contains(BotScope.steer)) {
      _result(k, s, BotMessageOutcome.refused, reason: BotRunReason.notAllowed);
      _touch(k);
      return (result: StopResult.notAllowed, run: run);
    }
    if (!identical(k.run, run) || run.phase == BotRunPhase.ended) {
      // Completion won the race while the scopes were read. The queue now
      // belongs to a successor (or waits for one): `/stop all` must not
      // clear it.
      return (result: StopResult.alreadyEnded, run: null);
    }
    // _cancel turns the run `stopping` synchronously, before its first
    // await, so nothing dequeues between that and dropping the queue.
    final cancelling = _cancel(k, run, CancelReason.stop);
    if (all) await _dropQueue(k);
    final result = await cancelling;
    return (result: result, run: run);
  }

  Future<void> _dropQueue(_Key k) async {
    final dropped = List.of(k.queue);
    k.queue.clear();
    for (final q in dropped) {
      _dropDurable(k.key, q.subject.id);
      _result(
        k,
        q.subject,
        BotMessageOutcome.dropped,
        reason: BotRunReason.stopAll,
      );
    }
    await _persist();
    _touch(k);
    for (final q in dropped) {
      await host.ack(q.subject);
      await host.react(q.subject, AckEmoji.failed);
    }
  }

  /// Cancels [run]: stopping -> the provider is cancelled -> it ends within
  /// [killTimeout] (`stopped`) or not (`stop_failed`, then `detached` after
  /// [detachAfter]). A run that already ended reports `already_ended`.
  Future<StopResult> _cancel(_Key k, RunHandle run, CancelReason reason) async {
    if (run._phase == BotRunPhase.ended) return StopResult.alreadyEnded;
    if (run._phase == BotRunPhase.stopping) {
      await run.ended;
      return _resultOf(run);
    }
    run._phase = BotRunPhase.stopping;
    run._cancelReason = reason;
    if (run.inFlight != null) run._ambiguous = run.inFlight;
    _touch(k);
    var cancelable = true;
    try {
      await run.control.cancel();
    } on RunNotCancelable catch (e) {
      cancelable = false;
      host.log('Run ${run.id} cannot be cancelled: ${e.detail ?? ''}');
    } catch (e) {
      host.log('Cancel of run ${run.id} failed: ${e.runtimeType}');
    }
    if (cancelable && run._phase != BotRunPhase.ended) {
      await run.ended.timeout(killTimeout, onTimeout: () {});
    }
    if (run._phase == BotRunPhase.ended) return _resultOf(run);
    // stop_failed: reported now; the key stays busy until the backend
    // ends, at most [detachAfter], then the run is detached.
    run._outcome = BotRunOutcome.stopFailed;
    _touch(k);
    unawaited(
      run.ended.timeout(
        detachAfter,
        onTimeout: () {
          if (run._phase != BotRunPhase.ended) {
            _end(run, BotRunOutcome.detached);
            if (!run._detached.isCompleted) run._detached.complete();
          }
        },
      ),
    );
    return StopResult.stopFailed;
  }

  StopResult _resultOf(RunHandle run) => switch (run._outcome) {
    BotRunOutcome.detached => StopResult.detached,
    BotRunOutcome.stopFailed => StopResult.stopFailed,
    BotRunOutcome.stopped => StopResult.stopped,
    // Completion won: the run is reported done, the stop gets nothing.
    _ => StopResult.alreadyEnded,
  };

  /// A delegation or membership change (section 3.6): a running run whose
  /// initiator lost `chat` or left is cancelled.
  Future<void> reevaluate(Future<bool> Function(RunHandle run) allowed) async {
    for (final k in List.of(_keys.values)) {
      final run = k.run;
      if (run == null || run.phase != BotRunPhase.running) continue;
      bool ok;
      try {
        ok = await allowed(run);
      } catch (_) {
        ok = true; // unknown: the next change or the dequeue check decides
      }
      if (!ok && identical(k.run, run)) {
        host.log('Run ${run.id} cancelled: its initiator lost access.');
        unawaited(_cancel(k, run, CancelReason.revoked));
      }
    }
  }

  // -- Run state (section 2.3) ------------------------------------------------

  void _result(
    _Key k,
    RunSubject s,
    BotMessageOutcome outcome, {
    String? reason,
    int? position,
    bool keepReason = false,
  }) {
    final list = k.results.putIfAbsent(s.senderId, () => []);
    final i = list.indexWhere((r) => r.messageId == s.id);
    final previous = i < 0 ? null : list[i];
    final r = BotRunResult(
      messageId: s.id,
      outcome: outcome,
      reason: keepReason ? previous?.reason : reason,
      position: outcome == BotMessageOutcome.queued ? (position ?? 1) : null,
    );
    if (i >= 0) list.removeAt(i);
    list.add(r);
    while (list.length > 10) {
      list.removeAt(0);
    }
  }

  /// Identities that get the state of [k]: the initiator, senders with
  /// messages steered into or queued behind the run, recent query senders;
  /// at most [maxRunStateRecipients], the first two groups first.
  List<String> recipients(String key) {
    final k = _keys[key];
    if (k == null) return const [];
    final out = <String>[];
    void add(String id) {
      if (!out.contains(id) && out.length < maxRunStateRecipients) out.add(id);
    }

    final run = k.run ?? k.endedRun;
    if (run != null) {
      add(run.initiatorId);
      for (final m in [...run.merged, ...run.steered]) {
        add(m.senderId);
      }
    }
    if (k.dispatched != null) add(k.dispatched!.senderId);
    for (final q in k.queue) {
      add(q.subject.senderId);
    }
    // Senders whose message was just refused or dropped still learn why.
    for (final e in k.results.entries) {
      if (e.value.isNotEmpty &&
          const {
            BotMessageOutcome.refused,
            BotMessageOutcome.dropped,
          }.contains(e.value.last.outcome)) {
        add(e.key);
      }
    }
    final now = _now();
    k.interest.removeWhere((_, at) => now.difference(at) > runQueryInterest);
    for (final id in k.interest.keys) {
      add(id);
    }
    return out;
  }

  /// The state of [key] as [identity] gets it.
  Future<BotRunState?> stateFor(String identity, String key) async {
    final k = _keys[key];
    final s = k?.last;
    if (k == null || s == null) return null;
    final run = k.run ?? k.endedRun;
    k.seq = max(k.seq + 1, _seqBase);
    final you = await host.rightsOf(identity, s, k.run);
    return BotRunState(
      bot: host.botId,
      conversation: s.conversationId.toLowerCase(),
      threadRoot: s.threadRoot,
      seq: k.seq,
      at: _now().millisecondsSinceEpoch,
      run: run?.info(),
      queued: k.queue.length.clamp(0, maxBotRunQueue),
      results: List.of(k.results[identity] ?? const []),
      you: you,
    );
  }

  /// WHY seq starts at the clock: it must grow per key across a restart
  /// of the bridge (the app keeps only the highest); milliseconds since the
  /// epoch is above every value of the previous process unless the clock
  /// goes back or a key sees more than 1000 states a second.
  late final int _seqBase = _now().millisecondsSinceEpoch;

  /// Schedules the state of [k] for its recipients, coalesced.
  void _touch(_Key k) {
    if (!policy.enabled) return;
    for (final identity in recipients(k.key)) {
      _schedule(identity, k.key);
    }
  }

  /// Sends the state of [key] to [identity] now (tests) or coalesced.
  void _schedule(String identity, String key) {
    final id = '$identity|$key';
    if (_pending.containsKey(id)) return;
    final last = _lastSent[id];
    final now = _now();
    final wait = last == null ? Duration.zero : coalesce - now.difference(last);
    _pending[id] = Timer(wait.isNegative ? Duration.zero : wait, () {
      _pending.remove(id);
      _lastSent[id] = _now();
      late final Future<void> sending;
      sending =
          () async {
            try {
              final state = await stateFor(identity, key);
              if (state != null) await host.sendState(identity, state);
            } catch (e) {
              host.log('Run state for $key not sent: ${e.runtimeType}');
            }
          }().whenComplete(() {
            _sending.remove(sending);
            _clearEnded(key);
          });
      _sending.add(sending);
    });
  }

  void _clearEnded(String key) {
    final k = _keys[key];
    if (k == null || k.endedRun == null) return;
    if (_pending.keys.any((p) => p.endsWith('|$key')) || _sending.isNotEmpty) {
      return;
    }
    k.endedRun = null;
  }

  /// A `bot-run-query` of [identity] from [device] about the key of [s]:
  /// answered (also when idle) unless it exceeds the rate limit. The
  /// caller checked that the bot admits the sender there.
  Future<bool> query(String identity, String device, RunSubject s) async {
    final now = _now();
    final recent = _queries.putIfAbsent(identity, () => [])
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
    if (recent.length >= maxRunQueriesPerMinute) return false;
    recent.add(now);
    final k = _k(s.conversationKey);
    k.last ??= s;
    k.interest[identity] = now;
    final state = await stateFor(identity, s.conversationKey);
    if (state == null) return false;
    await host.sendState(identity, state, device: device);
    return true;
  }

  bool _closed = false;

  /// Waits for every scheduled state (tests, shutdown).
  Future<void> flush() async {
    while (_pending.isNotEmpty || _sending.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Stops scheduled states and waits for the durable queue's last write.
  Future<void> close() async {
    _closed = true;
    for (final t in _pending.values) {
      t.cancel();
    }
    _pending.clear();
    await _fileTail;
  }

  // -- Durable queue (section 5) ---------------------------------------------

  Map<String, dynamic> _entry(String key) =>
      _durable.putIfAbsent(key, () => {'queue': <Map<String, dynamic>>[]});

  void _dropDurable(String key, String id) {
    final d = _durable[key];
    if (d == null) return;
    (d['queue'] as List).removeWhere((e) => e is Map && e['id'] == id);
  }

  void _moveToRunning(String key, RunSubject s) {
    final d = _durable[key];
    if (d == null) return;
    final list = d['queue'] as List;
    final i = list.indexWhere((e) => e is Map && e['id'] == s.id);
    if (i < 0) return;
    final e = (list.removeAt(i) as Map).cast<String, dynamic>();
    d['running'] = {...e, 'sideEffects': false};
    unawaited(_persist());
  }

  /// [_persist], true when the file write succeeded (or there is no file).
  Future<bool> _persistOk() async {
    var ok = true;
    await _persist(onError: () => ok = false);
    return ok;
  }

  Future<void> _persist({void Function()? onError}) {
    // Rebuild the queue lists from memory (order, interrupts at the head).
    for (final k in _keys.values) {
      final stored = [
        for (final q in k.queue)
          if (q.stored != null)
            {
              'id': q.subject.id,
              'm': q.stored,
              if (q.interrupt) 'interrupt': true,
              if (q.merge != null)
                'merge': [for (final m in q.merge!) ?host.serialize(m)],
            },
      ];
      if (stored.isEmpty && _durable[k.key]?['running'] == null) {
        _durable.remove(k.key);
      } else {
        _entry(k.key)['queue'] = stored;
      }
    }
    final f = file;
    if (f == null) return Future.value();
    final snapshot = jsonDecode(jsonEncode(_durable)) as Map<String, dynamic>;
    final result = _fileTail.then((_) => f.write(snapshot));
    _fileTail = result.catchError((Object e) {
      host.log('Run queue not saved: ${e.runtimeType}');
      onError?.call();
    });
    return _fileTail;
  }

  /// [restore], then [resume] at once: for a host that can already send.
  /// The runtime calls the two halves around its hub connection instead.
  Future<void> replay() async {
    await restore();
    await resume();
  }

  /// Recovered turns wait for [resume]; see [restore].
  var _held = false;

  /// What [restore] found to tell senders (a turn failed by the restart);
  /// sent by [resume].
  final _restartNotices = <Future<void> Function()>[];

  /// Restores the durable queue after a restart (section 3.6 "Bridge
  /// restart") into memory, WITHOUT dispatching or sending anything: each
  /// message will start as its OWN run under its OWN sender's authority,
  /// re-authorized at dequeue. The run that was in progress goes back to
  /// the head without side effects; with side effects its sender gets
  /// `failed` and it is not run again.
  ///
  /// WHY two steps (startup gate): the runtime restores BEFORE it connects
  /// the hub, so recovered messages stay ahead of anything the server
  /// delivers now. Dispatching here let a fast recovered turn use up its
  /// reply attempts during the connection handshake, finish and drop its
  /// durable entry with the answer lost; restart-failure notices were sent
  /// into the same void. Everything that needs the connection waits for
  /// [resume], which the runtime calls once the hub is connected (no
  /// timeout: a bot that never connects never answers, and its queue stays
  /// on disk). A key with restored messages counts as busy meanwhile, so a
  /// new message for it queues behind them.
  Future<void> restore() async {
    final f = file;
    if (f == null) return;
    _held = true;
    final saved = await f.read();
    for (final e in saved.entries) {
      final key = e.key;
      final value = e.value;
      if (value is! Map) continue;
      final k = _k(key);
      // WHY merged messages come back as turns of their own: the contract
      // (3.6 "Bridge restart") starts every recovered message
      // independently, under its own sender's authority of NOW. A restored
      // merge would skip the dequeue re-authorization, so a sender who lost
      // access while the bot was down would still be answered.
      Future<void> addStandalone(Object? merged) async {
        if (merged is! List) return;
        for (final m in merged) {
          if (m is! Map) continue;
          RunSubject? r;
          try {
            r = await host.restore(m.cast<String, dynamic>());
          } catch (e) {
            host.log(
              'A merged message could not be restored: '
              '${e.runtimeType}',
            );
          }
          if (r == null || k.queue.any((q) => q.subject.id == r!.id)) continue;
          if (r.redacted) {
            await _askLost(r);
            continue;
          }
          k.queue.add(_Queued(r, host.serialize(r))..ready.complete());
        }
      }

      final running = value['running'];
      if (running is Map) {
        final s = await _restoreEntry(running);
        if (s != null) {
          k.last = s;
          if (s.redacted) {
            await _askLost(s);
          } else if (running['sideEffects'] == true ||
              running['inFlight'] != null) {
            // An unresolved in-flight marker: the mutation may have
            // committed, so the turn is never run again.
            await _failedByRestart(k, s, running);
          } else {
            await addStandalone(running['merge']);
            k.queue.add(_Queued(s, host.serialize(s))..ready.complete());
          }
        }
      }
      for (final raw in (value['queue'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final s = await _restoreEntry(raw);
        if (s == null) continue;
        if (s.redacted) {
          await _askLost(s);
          continue;
        }
        k.last = s;
        await addStandalone(raw['merge']);
        // The run a restart cancelled may still have been `running` in the
        // file: it is already queued above, once.
        if (k.queue.any((q) => q.subject.id == s.id)) continue;
        k.queue.add(
          _Queued(s, host.serialize(s), interrupt: raw['interrupt'] == true)
            ..ready.complete(),
        );
      }
    }
    await _persist();
  }

  /// Opens the startup gate (see [restore]): sends the restart-failure
  /// notices and dispatches the recovered turns. Call it once the host can
  /// send (the hub is connected).
  Future<void> resume() async {
    if (!_held) return;
    _held = false;
    for (final k in List.of(_keys.values)) {
      if (k.queue.isNotEmpty) {
        host.log('Replaying ${k.queue.length} queued message(s) of ${k.key}.');
        _positions(k);
        unawaited(_next(k));
      }
    }
    while (_restartNotices.isNotEmpty) {
      await _restartNotices.removeAt(0)();
    }
  }

  Future<RunSubject?> _restoreEntry(Map raw) async {
    final m = raw['m'];
    if (m is! Map) return null;
    try {
      return await host.restore(m.cast<String, dynamic>());
    } catch (e) {
      host.log('A queued message could not be restored: ${e.runtimeType}');
      return null;
    }
  }

  /// A restored `ask:` without content: its sender is told to ask again,
  /// but only once the runtime is connected ([announceLost]).
  Future<void> _askLost(RunSubject s) async {
    _lost.add(s);
  }

  final _lost = <RunSubject>[];

  /// Tells the senders of the `ask:` messages [replay] could not restore
  /// to ask again. The runtime calls it AFTER connecting: [replay] runs
  /// before the connection, where a reaction or a notice cannot be sent.
  Future<void> announceLost() async {
    while (_lost.isNotEmpty) {
      final s = _lost.first;
      await host.react(s, AckEmoji.failed);
      await host.notice(s, RunTexts.askLost);
      await host.ack(s);
      _lost.removeAt(0);
    }
  }

  /// The coordinator holds the message [id] (waiting, dispatched, running,
  /// or a lost `ask:` not announced yet): the runtime acks a re-delivery of
  /// it without treating it as lost.
  bool holds(String id) {
    if (_lost.any((s) => s.id == id)) return true;
    for (final k in _keys.values) {
      if (k.dispatched?.id == id || k.queue.any((q) => q.subject.id == id)) {
        return true;
      }
      final run = k.run;
      if (run != null &&
          [run.subject, ...run.merged, ...run.steered].any((m) => m.id == id)) {
        return true;
      }
    }
    return false;
  }

  Future<void> _failedByRestart(_Key k, RunSubject s, Map running) async {
    final runId = running['runId'];
    final startedAt = running['startedAt'];
    final run = RunHandle._(
      id: runId is String && runIdPattern.hasMatch(runId) ? runId : _newRunId(),
      subject: s,
      authority: RunAuthority(
        initiatorId: s.senderId,
        scopes: const {},
        conversationKey: s.conversationKey,
      ),
      control: RunControl(support: SteerSupport.queue, cancel: () async {}),
      startedAt: startedAt is int
          ? DateTime.fromMillisecondsSinceEpoch(startedAt)
          : _now(),
    );
    run._sideEffects = true;
    final inFlight = running['inFlight'];
    if (inFlight is String) run._ambiguous = inFlight;
    _end(run, BotRunOutcome.failed);
    _result(k, s, BotMessageOutcome.started);
    k.endedRun = run;
    _touch(k);
    // Sent by [resume]: before the hub is connected they would be lost.
    _restartNotices.add(() async {
      await host.react(s, AckEmoji.failed);
      await host.notice(
        s,
        '${RunTexts.restartFailed} '
        '${inFlight is String ? RunTexts.ambiguous(inFlight) : RunTexts.sideEffects}',
      );
    });
  }
}

/// The reactions of the busy outcomes (section 3.2); the runtime maps them
/// to its [AckReactions] (and drops them with reactions off).
abstract final class AckEmoji {
  static const steered = '🧭';
  static const queued = '⏳';
  static const stopped = '🛑';
  static const failed = '❌';
}

/// Parses `/stop`, `/stop all` (also `/stop@handle`). Null for anything
/// else.
({bool all})? parseStopCommand(String text) {
  final m = RegExp(
    r'^/stop(?:@[A-Za-z0-9-]+)?(?:\s+(all))?\s*$',
    caseSensitive: false,
  ).firstMatch(text.trim());
  if (m == null) return null;
  return (all: m.group(1) != null);
}

/// The Stop button of a run's progress message (section 3.4).
const runStopButtonPrefix = 'run:stop:';

/// The run id of a Stop button id, or null.
String? runIdOfStopButton(String buttonId) {
  if (!buttonId.startsWith(runStopButtonPrefix)) return null;
  final id = buttonId.substring(runStopButtonPrefix.length);
  return runIdPattern.hasMatch(id) ? id : null;
}
