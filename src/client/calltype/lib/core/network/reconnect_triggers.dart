import 'dart:async';

import 'reconnect_triggers_stub.dart'
    if (dart.library.js_interop) 'reconnect_triggers_web.dart'
    if (dart.library.io) 'reconnect_triggers_io.dart'
    as platform;

/// Starts the platform's "the network may be back" signals (spec
/// 2026-12-15-send-reliability C3) and calls [onTrigger] for each:
///
/// - web: the browser's `online` event, the tab becoming visible, a page
///   restored from the back/forward cache;
/// - iOS, Android, Windows, macOS, Linux: a change of the device's network
///   addresses (Wi-Fi to mobile data, a VPN, a new lease), see
///   [NetworkChangeWatcher].
///
/// The app's return to the foreground is not here: main.dart has one
/// AppLifecycleListener for that. Returns the function that stops them.
void Function() startReconnectTriggers(void Function() onTrigger) =>
    platform.startReconnectTriggers(onTrigger);

/// Reports when the network this device is on changed, by comparing a
/// [signature] of it every [interval].
///
/// WHY polling instead of a connectivity plugin: the only thing needed is
/// "something changed, look at the connection now", and dart:io answers
/// that on every native platform. A plugin would add native code on five
/// platforms for the same bit. The poll is one local call (no network
/// traffic), and a missed or false change costs nothing: the reconnect
/// loop runs anyway and a trigger on a healthy connection is one probe.
class NetworkChangeWatcher {
  NetworkChangeWatcher({
    required Future<String> Function() signature,
    required void Function() onChange,
    Duration interval = const Duration(seconds: 3),
    Timer Function(Duration, void Function(Timer)) periodic = Timer.periodic,
  }) : _signature = signature,
       _onChange = onChange {
    _timer = periodic(interval, (_) => unawaited(check()));
    // The baseline is read NOW, not at the first tick: a network that
    // changes within the first interval after the app started is then
    // already a change.
    unawaited(check());
  }

  final Future<String> Function() _signature;
  final void Function() _onChange;
  late final Timer _timer;
  String? _last;
  bool _checking = false;
  bool _stopped = false;

  /// One comparison. The first reading (taken when the watcher starts)
  /// only sets the baseline, and a
  /// reading that fails is skipped (the next one compares again).
  Future<void> check() async {
    if (_checking || _stopped) return;
    _checking = true;
    try {
      final now = await _signature();
      final before = _last;
      _last = now;
      if (!_stopped && before != null && before != now) _onChange();
    } catch (_) {
      // No reading this time.
    } finally {
      _checking = false;
    }
  }

  void stop() {
    _stopped = true;
    _timer.cancel();
  }
}
