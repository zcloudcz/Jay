// HubLifecycle (spec 2026-12-21-call-ring-fix-and-bug-report, D7/D8): a
// phone in the background goes offline for the server so calls ring
// through the push path, but never under a call or a ring.

import 'package:calltype/core/network/hub_lifecycle.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> log;
  late bool holds;
  late bool canRing;

  HubLifecycle build({Duration grace = Duration.zero}) => HubLifecycle(
    holdsHub: () => holds,
    canRingOffline: () => canRing,
    disconnect: () async => log.add('disconnect'),
    connect: () => log.add('connect'),
    reconnectNow: () => log.add('probe'),
    grace: grace,
  );

  setUp(() {
    log = [];
    holds = false;
    canRing = true;
  });

  test('background parks the hub at once, foreground connects again', () {
    fakeAsync((async) {
      final hub = build();
      hub.onBackground();
      async.flushMicrotasks();
      expect(log, ['disconnect']);
      expect(hub.parked, isTrue);
      hub.onForeground();
      expect(log, ['disconnect', 'connect']);
      expect(hub.parked, isFalse);
    });
  });

  test('a grace keeps a quick app switch connected', () {
    fakeAsync((async) {
      final hub = build(grace: const Duration(seconds: 5));
      hub.onBackground();
      async.elapse(const Duration(seconds: 4));
      hub.onForeground();
      async.elapse(const Duration(seconds: 10));
      expect(log, ['probe'], reason: 'never parked, only probed on resume');

      hub.onBackground();
      async.elapse(const Duration(seconds: 5));
      expect(log, ['probe', 'disconnect']);
    });
  });

  test('a call or a tracked ring holds the hub; it is parked when that '
      'ends in the background', () {
    fakeAsync((async) {
      final hub = build();
      holds = true;
      hub.onBackground();
      async.flushMicrotasks();
      expect(log, isEmpty);
      expect(hub.parked, isFalse);

      holds = false;
      hub.onCallsChanged();
      async.flushMicrotasks();
      expect(log, ['disconnect']);
    });
  });

  test('a holder that does not report its end (an upload) is looked at '
      'again; back in the foreground the look stops', () {
    fakeAsync((async) {
      final hub = build();
      holds = true;
      hub.onBackground();
      async.elapse(const Duration(seconds: 40));
      expect(log, isEmpty);
      holds = false;
      async.elapse(const Duration(seconds: 15));
      expect(log, ['disconnect']);

      hub.onForeground();
      holds = true;
      hub.onBackground();
      hub.onForeground();
      holds = false;
      async.elapse(const Duration(minutes: 1));
      expect(log, ['disconnect', 'connect', 'probe']);
    });
  });

  test('without a ring push route the socket stays: it is the only way '
      'anything arrives', () {
    fakeAsync((async) {
      canRing = false;
      final hub = build();
      hub.onBackground();
      async.flushMicrotasks();
      expect(log, isEmpty);
      hub.onForeground();
      expect(log, ['probe']);
    });
  });

  test('a push wake parks regardless of the lifecycle, but not under a '
      'ring that waits for its offer', () async {
    final hub = build();
    holds = true;
    expect(await hub.park(force: true), isFalse);
    expect(log, isEmpty);
    holds = false;
    canRing = false;
    expect(await hub.park(force: true), isTrue);
    expect(log, ['disconnect']);
    hub.onForeground();
    expect(log, ['disconnect', 'connect']);
  });

  test('calls changing in the foreground never park', () {
    fakeAsync((async) {
      final hub = build();
      hub.onCallsChanged();
      async.flushMicrotasks();
      expect(log, isEmpty);
    });
  });
}
