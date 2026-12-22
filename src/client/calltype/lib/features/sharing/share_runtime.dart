import 'dart:async';

import 'share_intake.dart';
import 'share_send_service.dart';

/// Foreground-session lifecycle adapter, deliberately independent of widgets.
/// The owner forwards lock/lifecycle/call changes; no plugin is constructed in
/// a background/call-only engine. Presentation remains an explicit UI callback.
class ShareRuntime {
  ShareRuntime({
    required this.intake,
    required this.gate,
    required this.sender,
    required Future<bool> Function(SharedPayload) present,
    required this.onError,
  }) {
    _coordinator = ShareCoordinator(
      intake: intake,
      gate: gate,
      present: (payload) async {
        final session = gate.capture();
        if (await sender.cleanupCompleted(payload.id)) return true;
        session.check();
        return present(payload);
      },
    );
  }
  final ShareIntake intake;
  final ShareGate gate;
  final ShareSendService sender;
  final void Function(Object, StackTrace) onError;
  late final ShareCoordinator _coordinator;
  StreamSubscription<void>? _changes;
  Future<void>? _draining;
  bool _requested = false;
  bool _disposed = false;

  /// Call once after constructing the foreground session, before opening gate.
  void start() {
    if (_disposed) throw StateError('Share runtime disposed');
    _changes ??= intake.changes.listen((_) => refresh(), onError: onError);
    refresh();
  }

  /// Synchronous, BEFORE the asynchronous unlock check or lifecycle awaits.
  /// Closing invalidates every in-progress chooser/import lease, even if an
  /// immediate successful unlock follows before that await finishes.
  void close({bool paused = false}) {
    gate.close();
    if (paused) gate.resumed = false;
  }

  /// Only after onboarding + app-lock have confirmed this SAME identity.
  void activate({required bool onboarded, required bool callActive}) {
    if (_disposed) return;
    if (gate.identity != sender.identity) {
      throw StateError('Discard shares before switching identity');
    }
    gate.resumed = true;
    gate.onboarded = onboarded;
    gate.callActive = callActive;
    gate.unlocked = true;
    refresh();
  }

  void callChanged(bool active) {
    // A transient call must invalidate an old send action too.
    if (active) gate.close();
    gate.callActive = active;
    // On call end the owner revalidates unlock then calls activate.
    if (!active) refresh();
  }

  /// Startup, every resume/unlock, and native changed hints. Coalesce hints
  /// arriving during an await without dropping a newly staged batch.
  void refresh() {
    if (_disposed) return;
    _requested = true;
    if (_draining != null) return;
    _draining = Future<void>.microtask(_drain);
  }

  Future<void> _drain() async {
    try {
      while (_requested && !_disposed) {
        _requested = false;
        if (gate.canPresent) {
          await sender.pruneExpired();
          if (gate.canPresent) await _coordinator.drain();
        }
      }
    } catch (error, stack) {
      onError(error, stack);
    } finally {
      _draining = null;
      // A stale lease may throw after a fast unlock already requested
      // another scan. Never lose that resume just because the old scan failed.
      if (_requested && !_disposed) refresh();
    }
  }

  Future<void> get idle => _draining ?? Future.value();

  /// Reset/switch must complete this BEFORE assigning another identity. If
  /// native cleanup fails, propagate the failure and keep the new session shut.
  /// Native pending requires the main app in foreground, even though gate shut.
  Future<void> endSession({required bool discardPending}) async {
    close();
    if (discardPending) await sender.discardPending();
    await dispose();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    close();
    _coordinator.dispose();
    await _changes?.cancel();
    // Do not wait for a mounted chooser to finish. Its session lease is closed;
    // the UI must dismiss it or return false and must check before navigation.
  }
}
