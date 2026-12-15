// The native "network changed" signal (spec 2026-12-15-send-reliability C3).

import 'dart:async';

import 'package:calltype/core/network/reconnect_triggers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a changed network signature triggers once per change; the first '
      'reading, an equal reading and a failed reading do not', () async {
    var signature = 'wlan0|192.168.1.10';
    var fails = false;
    var changes = 0;
    late void Function(Timer) tick;
    Duration? every;
    final timer = _NeverTimer();
    final watcher = NetworkChangeWatcher(
      signature: () async => fails ? throw StateError('no reading') : signature,
      onChange: () => changes++,
      periodic: (interval, callback) {
        every = interval;
        tick = callback;
        return timer;
      },
    );
    expect(every, const Duration(seconds: 3));

    Future<void> poll() async {
      tick(timer);
      await pumpEventQueue();
    }

    // The baseline is read at once, before the first tick.
    await pumpEventQueue();
    await poll();
    expect(changes, 0);

    // Read before the first tick: a change inside the first interval
    // counts (it used to become the baseline and was missed).
    signature = 'wlan0|192.168.1.11';
    await poll();
    expect(changes, 1);
    signature = 'wlan0|192.168.1.10';
    await poll();
    changes = 0;

    // Wi-Fi to mobile data.
    signature = 'rmnet0|10.20.30.40';
    await poll();
    expect(changes, 1);
    await poll();
    expect(changes, 1);

    // A failed reading neither triggers nor loses the baseline.
    fails = true;
    await poll();
    fails = false;
    await poll();
    expect(changes, 1);

    // No network at all, then back.
    signature = '';
    await poll();
    signature = 'wlan0|192.168.1.10';
    await poll();
    expect(changes, 3);

    watcher.stop();
    expect(timer.cancelled, isTrue);
    signature = 'other';
    await poll();
    expect(changes, 3, reason: 'stopped');
  });
}

class _NeverTimer implements Timer {
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => 0;
}
