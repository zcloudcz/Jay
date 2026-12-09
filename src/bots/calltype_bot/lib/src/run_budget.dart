// ---------------------------------------------------------------------------
// run_budget.dart - provider concurrency and thread key bounds of a bot
// ---------------------------------------------------------------------------
// Contract: arch-threads.md section 7 ("Bot runtime, concurrency" and
// "Bot runtime, context keys").
//
// WHY budgets at all: threads make the handler queue per conversation KEY,
// so one busy channel could otherwise start one provider run per thread at
// once (cost, rate limits, memory of CLI providers). The budgets cap that
// across every key, whatever the access policy says about WHO may ask.
// WHY a bound on thread keys: any admitted member can name a root nobody has
// seen; each key may carry history or a provider session in a bridge.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:io';

/// Default of `BOT_MAX_PARALLEL_RUNS` (per bot identity).
const defaultMaxParallelRuns = 4;

/// Default of `BOT_MAX_PARALLEL_RUNS_PER_GROUP`.
const defaultMaxParallelRunsPerGroup = 2;

/// Default of `BOT_MAX_THREAD_KEYS_PER_GROUP`.
const defaultMaxThreadKeysPerGroup = 50;

/// A positive integer from [env] under [name], else [fallback]. A typo must
/// not disable a bound, so anything that is not a positive number falls
/// back to the default.
int positiveSetting(String name, int fallback, {Map<String, String>? env}) {
  final raw = (env ?? Platform.environment)[name];
  final value = raw == null ? null : int.tryParse(raw.trim());
  return value == null || value < 1 ? fallback : value;
}

/// A granted run slot; [release] exactly once (later calls are no-ops).
class RunSlot {
  RunSlot._(this._budget, this.groupId);

  final RunBudget _budget;
  final String? groupId;
  var _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _budget._release(this);
  }
}

/// Counting semaphore with a global and a per-group limit.
///
/// Waiters are served in arrival order, but a waiter whose group is full
/// does not block a later waiter of another group (no head-of-line blocking
/// across channels).
class RunBudget {
  RunBudget({
    this.maxRuns = defaultMaxParallelRuns,
    this.maxRunsPerGroup = defaultMaxParallelRunsPerGroup,
  }) : assert(maxRuns > 0 && maxRunsPerGroup > 0);

  final int maxRuns;
  final int maxRunsPerGroup;

  var _running = 0;
  final _perGroup = <String, int>{};
  final _waiters = <({String? groupId, Completer<RunSlot> completer})>[];

  /// Runs in progress.
  int get running => _running;

  /// Runs in progress in [groupId].
  int runningIn(String groupId) => _perGroup[groupId.toLowerCase()] ?? 0;

  /// Turns waiting for a slot.
  int get waiting => _waiters.length;

  bool _fits(String? group) =>
      _running < maxRuns &&
      (group == null || (_perGroup[group] ?? 0) < maxRunsPerGroup);

  RunSlot _grant(String? group) {
    _running++;
    if (group != null) _perGroup[group] = (_perGroup[group] ?? 0) + 1;
    return RunSlot._(this, group);
  }

  /// Waits for a slot. [groupId] null = a 1:1 conversation (global limit
  /// only).
  Future<RunSlot> acquire(String? groupId) {
    final group = groupId?.toLowerCase();
    if (_waiters.isEmpty && _fits(group)) return Future.value(_grant(group));
    final completer = Completer<RunSlot>();
    _waiters.add((groupId: group, completer: completer));
    _drain();
    return completer.future;
  }

  /// Runs [task] inside a slot.
  Future<T> run<T>(String? groupId, Future<T> Function() task) async {
    final slot = await acquire(groupId);
    try {
      return await task();
    } finally {
      slot.release();
    }
  }

  void _release(RunSlot slot) {
    _running--;
    final group = slot.groupId;
    if (group != null) {
      final left = (_perGroup[group] ?? 1) - 1;
      if (left <= 0) {
        _perGroup.remove(group);
      } else {
        _perGroup[group] = left;
      }
    }
    _drain();
  }

  void _drain() {
    for (var i = 0; i < _waiters.length && _running < maxRuns;) {
      final w = _waiters[i];
      if (_fits(w.groupId)) {
        _waiters.removeAt(i);
        w.completer.complete(_grant(w.groupId));
      } else {
        i++;
      }
    }
  }
}

/// The thread keys of each group that may carry state (history, a provider
/// session), least recently used first.
///
/// Only a message that ADDRESSES the bot creates a key ([use]); the runtime
/// asks [has] before it hands thread chatter over as context, so roots
/// nobody addressed the bot in never grow state.
class ThreadKeyBook {
  ThreadKeyBook({this.maxPerGroup = defaultMaxThreadKeysPerGroup})
    : assert(maxPerGroup > 0);

  final int maxPerGroup;

  /// group id -> root id -> last use (ms since epoch), in use order (a Dart
  /// map literal keeps insertion order).
  final _groups = <String, Map<String, int>>{};

  bool isLoaded(String groupId) => _groups.containsKey(groupId.toLowerCase());

  /// Restores a persisted list (oldest first), keeping the newest
  /// [maxPerGroup].
  void load(String groupId, Iterable<(String, int)> entries) {
    final map = <String, int>{};
    final sorted = entries.toList()..sort((a, b) => a.$2.compareTo(b.$2));
    for (final (root, at) in sorted) {
      map.remove(root.toLowerCase());
      map[root.toLowerCase()] = at;
    }
    while (map.length > maxPerGroup) {
      map.remove(map.keys.first);
    }
    _groups[groupId.toLowerCase()] = map;
  }

  /// Entries of [groupId], least recently used first.
  List<(String, int)> entries(String groupId) => [
    for (final e in (_groups[groupId.toLowerCase()] ?? const {}).entries)
      (e.key, e.value),
  ];

  /// Root ids of [groupId] with a key, least recently used first.
  List<String> roots(String groupId) =>
      (_groups[groupId.toLowerCase()]?.keys ?? const <String>[]).toList();

  bool has(String groupId, String rootId) =>
      _groups[groupId.toLowerCase()]?.containsKey(rootId.toLowerCase()) ??
      false;

  /// Marks the key of [rootId] used now (creating it when missing) and drops
  /// the least recently used IDLE keys above [maxPerGroup]. [isBusy] names
  /// roots with a running or queued turn; they are never dropped (the bound
  /// is then exceeded until they finish). Returns whether the key is new
  /// and the dropped root ids.
  ({bool created, List<String> evicted}) use(
    String groupId,
    String rootId, {
    required int now,
    bool Function(String rootId)? isBusy,
  }) {
    final map = _groups.putIfAbsent(groupId.toLowerCase(), () => {});
    final root = rootId.toLowerCase();
    final created = map.remove(root) == null;
    map[root] = now;
    final evicted = <String>[];
    if (map.length > maxPerGroup) {
      for (final candidate in map.keys.toList()) {
        if (map.length <= maxPerGroup) break;
        if (candidate == root || (isBusy?.call(candidate) ?? false)) continue;
        map.remove(candidate);
        evicted.add(candidate);
      }
    }
    return (created: created, evicted: evicted);
  }

  /// Forgets every key of [groupId] (the bot left it).
  void forget(String groupId) => _groups.remove(groupId.toLowerCase());
}
