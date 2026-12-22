import 'dart:async';

/// A durable store owns the actual work. This foreground scheduler only retries
/// missing capabilities or transient failures, without spinning or losing an
/// event that arrives during a pass. Restart/reconnect can always trigger it.
class ProfileRetry {
  ProfileRetry({
    required this.active,
    required this.attempt,
    this.delay = const Duration(seconds: 30),
  });
  final bool Function() active;
  final Future<bool> Function() attempt;
  final Duration delay;
  Timer? _timer;
  Future<void>? _running;
  bool _again = false;
  bool _paused = false;

  Future<void> trigger() {
    if (_paused || !active()) return Future.value();
    _timer?.cancel();
    _timer = null;
    _again = true;
    return _running ??= _drain().whenComplete(() => _running = null);
  }

  Future<void> _drain() async {
    var retry = false;
    while (_again && !_paused && active()) {
      _again = false;
      try {
        retry = await attempt();
      } on Object {
        // Errors are surfaced by the explicit UI operation. Background work
        // remains durable and retries after a bounded delay, never logs keys.
        retry = true;
      }
    }
    if (retry && !_paused && active()) {
      _timer = Timer(delay, () => unawaited(trigger()));
    }
  }

  Future<void> pause() async {
    _paused = true;
    _again = false;
    _timer?.cancel();
    _timer = null;
    await _running;
  }

  void resume() {
    _paused = false;
    unawaited(trigger());
  }
}
