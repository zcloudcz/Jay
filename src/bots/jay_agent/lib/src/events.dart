// ---------------------------------------------------------------------------
// events.dart - the event log with cursors (poll, subscribe, ack)
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 3.3.
//
// - A cursor is opaque, ordered and per daemon: `<boot>.<seq>`. A cursor of
//   another daemon run, or older than what is kept, answers -32005
//   `cursor_expired` with the oldest valid cursor.
// - Events are kept 24 hours, at most 10000, in memory. They are filtered
//   per token when DELIVERED (the caller passes the filter), never when
//   stored, so a token that loses rights stops seeing events at once.
// - `events.ack` moves the floor of one token kind: later polls of that kind
//   start after it; an event below the floors of every kind is dropped.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:math';

import 'backend.dart';
import 'errors.dart';

class StoredEvent {
  StoredEvent(this.seq, this.event);

  final int seq;
  final AgentEvent event;
}

class EventLog {
  EventLog({
    this.maxEvents = 10000,
    this.retention = const Duration(hours: 24),
    DateTime Function()? now,
    Random? random,
  }) : _now = now ?? DateTime.now,
       boot = List.generate(
         8,
         (_) => (random ?? Random.secure()).nextInt(16).toRadixString(16),
       ).join();

  final int maxEvents;
  final Duration retention;
  final DateTime Function() _now;

  /// Identifies this daemon run inside every cursor.
  final String boot;

  final _events = <StoredEvent>[];
  var _seq = 0;
  final _added = StreamController<void>.broadcast();
  final _floors = <String, int>{};

  String cursorOf(int seq) => '$boot.$seq';

  /// The cursor before the first kept event.
  String get oldest => cursorOf(_events.isEmpty ? _seq : _events.first.seq - 1);

  /// The newest cursor.
  String get head => cursorOf(_seq);

  /// Fires after every [add].
  Stream<void> get added => _added.stream;

  StoredEvent add(AgentEvent event) {
    _prune();
    final stored = StoredEvent(++_seq, event);
    _events.add(stored);
    if (_events.length > maxEvents) _events.removeAt(0);
    _added.add(null);
    return stored;
  }

  void _prune() {
    final cutoff = _now().toUtc().subtract(retention);
    _events.removeWhere((e) => e.event.at.isBefore(cutoff));
  }

  /// The sequence number a poll starts after. Null [cursor] = from the
  /// floor of [kind] (or everything kept).
  int start(String? cursor, String kind) {
    _prune();
    final floor = _floors[kind] ?? 0;
    if (cursor == null) {
      final first = _events.isEmpty ? _seq : _events.first.seq - 1;
      return max(first, floor);
    }
    final parts = cursor.split('.');
    final seq = parts.length == 2 ? int.tryParse(parts[1]) : null;
    if (parts.length != 2 || parts[0] != boot || seq == null || seq > _seq) {
      throw AgentException.conflict('cursor_expired', {'oldest': oldest});
    }
    final oldestSeq = _events.isEmpty ? _seq : _events.first.seq - 1;
    if (seq < oldestSeq) {
      throw AgentException.conflict('cursor_expired', {'oldest': oldest});
    }
    return max(seq, floor);
  }

  /// Events after [after], oldest first.
  Iterable<StoredEvent> after(int after) => _events.where((e) => e.seq > after);

  /// `events.ack`: [kind] does not want events up to [cursor] again.
  void ack(String cursor, String kind) {
    final seq = start(cursor, kind);
    _floors[kind] = max(_floors[kind] ?? 0, seq);
    // Dropped only when every kind that acked is past it: an operator's ack
    // must not take events from a run's poll, and the other way round.
    if (_floors.length >= 2) {
      final low = _floors.values.reduce(min);
      _events.removeWhere((e) => e.seq <= low);
    }
  }

  Future<void> close() => _added.close();
}
