import 'dart:async';
import 'package:calltype/features/profile/profile_retry.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'late capability and transient failure retry without reconnect or spin',
    () {
      fakeAsync((clock) {
        var calls = 0;
        final retry = ProfileRetry(
          active: () => true,
          attempt: () async {
            calls++;
            if (calls == 1) throw StateError('offline');
            return calls < 3;
          },
        );
        retry.trigger();
        clock.flushMicrotasks();
        expect(calls, 1);
        clock.elapse(const Duration(seconds: 29));
        expect(calls, 1);
        clock.elapse(const Duration(seconds: 1));
        clock.flushMicrotasks();
        expect(calls, 2);
        clock.elapse(const Duration(seconds: 30));
        clock.flushMicrotasks();
        expect(calls, 3);
        expect(clock.nonPeriodicTimerCount, 0);
        retry.pause();
      });
    },
  );

  test('event during a pass is not lost and wipe cancels retries', () {
    fakeAsync((clock) {
      var calls = 0;
      final release = Completer<bool>();
      final retry = ProfileRetry(
        active: () => true,
        attempt: () async {
          calls++;
          return calls == 1 ? release.future : true;
        },
      );
      retry.trigger();
      clock.flushMicrotasks();
      retry.trigger();
      release.complete(false);
      clock.flushMicrotasks();
      expect(calls, 2);
      retry.pause();
      clock.flushMicrotasks();
      clock.elapse(const Duration(minutes: 2));
      expect(calls, 2);
      expect(clock.nonPeriodicTimerCount, 0);
    });
  });

  test('offline or closed runtime never attempts network work', () {
    fakeAsync((clock) {
      final retry = ProfileRetry(
        active: () => false,
        attempt: () async => throw StateError('must not run'),
      );
      retry.trigger();
      clock.flushMicrotasks();
      clock.elapse(const Duration(minutes: 2));
      expect(clock.nonPeriodicTimerCount, 0);
    });
  });
}
