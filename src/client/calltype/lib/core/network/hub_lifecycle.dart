import 'dart:async';

import '../diag/diag.dart';

/// Keeps the hub connection in step with the app's place on screen on
/// phones (spec 2026-12-21-call-ring-fix-and-bug-report, D7).
///
/// WHY a backgrounded phone app disconnects: while its socket is up the
/// server takes the device for online, relays a call offer over the hub
/// and sends NO ring push. But a backgrounded app is frozen by Android or
/// suspended by iOS within seconds, with the socket still open for up to
/// 30 s on the server side: the offer goes into a process that cannot
/// ring, and "Jay does not activate at all". Offline for the server means
/// the pending call + VoIP / high-priority ring push path, the only one
/// that rings like a phone. Messages already arrive through pushes and
/// the background sync there.
///
/// It only parks when the device HAS a ring push route ([canRingOffline]):
/// without one the open socket is the only way anything arrives.
class HubLifecycle {
  HubLifecycle({
    required this.holdsHub,
    required this.canRingOffline,
    required this.disconnect,
    required this.connect,
    required this.reconnectNow,
    this.grace = Duration.zero,
    this.recheck = const Duration(seconds: 15),
  });

  /// A call or a tracked system ring needs the hub right now.
  final bool Function() holdsHub;
  final bool Function() canRingOffline;
  final Future<void> Function() disconnect;
  final void Function() connect;
  final void Function() reconnectNow;

  /// Time in the background before parking: a quick switch to another app
  /// and back should not drop and rebuild the connection (Android). iOS
  /// suspends too fast for a grace.
  final Duration grace;

  /// While something holds the hub in the background, look again this
  /// often: not everything that holds it reports its end (an upload whose
  /// message is sent right after it).
  final Duration recheck;

  bool _parked = false;
  bool _background = false;
  Timer? _timer;

  /// The hub was stopped here and must be connected again on resume
  /// (`reconnectNow` does nothing for a connection nobody wants).
  bool get parked => _parked;

  void onBackground() {
    _background = true;
    _schedule();
  }

  /// A call or ring ended (or began): a hub that was only up for a call
  /// answered in the background is parked again.
  void onCallsChanged() {
    if (_background) _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (grace == Duration.zero) {
      unawaited(park());
    } else {
      _timer = Timer(grace, () {
        _timer = null;
        unawaited(park());
      });
    }
  }

  /// Stops the hub unless a call holds it. [force]: a push wake (iOS
  /// background sync) parks regardless of the lifecycle state it sees.
  /// True when the hub was stopped.
  Future<bool> park({bool force = false}) async {
    if (holdsHub()) {
      if (_background && !force) {
        _timer?.cancel();
        _timer = Timer(recheck, () {
          _timer = null;
          unawaited(park());
        });
      }
      return false;
    }
    if (!force && (!_background || !canRingOffline())) return false;
    _parked = true;
    Diag.log('hub', 'park', {'forced': force});
    try {
      await disconnect();
    } catch (_) {}
    return true;
  }

  void onForeground() {
    _background = false;
    _timer?.cancel();
    _timer = null;
    if (_parked) {
      _parked = false;
      Diag.log('hub', 'unpark');
      connect();
    } else {
      // Spec 2026-12-15-send-reliability C3: a phone back from sleep often
      // holds a dead socket that still looks connected.
      reconnectNow();
    }
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
