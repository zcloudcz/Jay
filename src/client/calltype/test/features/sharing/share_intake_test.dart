import 'dart:async';

import 'package:calltype/features/sharing/native_share_intake.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const id = '00000000-0000-4000-8000-000000000001';
Map<String, Object?> manifest({
  List<Object?> items = const [],
  String text = 'hello',
}) => {
  'v': 1,
  'id': id,
  'createdAt': 1797897600000,
  'text': text,
  'items': items,
};

class FakeIntake implements ShareIntake {
  List<SharedPayload> rows = [SharedPayload.parse(manifest())];
  final cleared = <String>[];
  bool failClear = false;
  Completer<void>? listing;
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Future<List<SharedPayload>> pending() async {
    await listing?.future;
    return rows;
  }

  @override
  Future<void> clear(String id) async {
    if (failClear) throw StateError('disk');
    cleared.add(id);
    rows.removeWhere((r) => r.id == id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  ShareGate openGate() => ShareGate()
    ..identity = 'me'
    ..resumed = true
    ..onboarded = true
    ..unlocked = true;

  test('a lock and immediate unlock invalidate a captured send lease', () {
    final gate = openGate();
    final session = gate.capture();
    session.check();
    gate.close();
    gate.unlocked = true;
    expect(gate.canPresent, isTrue);
    expect(session.check, throwsStateError);
    gate.capture().check();
  });

  test(
    'valid manifests retain measured files and reject malformed/oversize input',
    () {
      final row = {
        'path': '/private/shares/$id/0',
        'name': 'photo.png',
        'mime': 'image/png',
        'size': 100,
      };
      expect(
        SharedPayload.parse(manifest(items: [row])).items.single.size,
        100,
      );
      for (final item in [
        {...row, 'name': '../db'},
        {...row, 'size': -1},
        {...row, 'size': maxShareBatchBytes + 1},
        {...row, 'mime': 'image/png\nscript'},
      ]) {
        expect(
          () => SharedPayload.parse(manifest(items: [item])),
          throwsFormatException,
        );
      }
      expect(
        () =>
            SharedPayload.parse(manifest(text: 'x' * (maxShareTextBytes + 1))),
        throwsFormatException,
      );
      expect(
        () => SharedPayload.parse(
          manifest(items: List.filled(maxShareItems + 1, row)),
        ),
        throwsFormatException,
      );
      expect(
        () => SharedPayload.parse(
          manifest(
            items: [
              {...row, 'size': maxShareBatchBytes},
              row,
            ],
          ),
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'locked, unonboarded, paused and ringing gates never present or consume',
    () async {
      for (final close in <void Function(ShareGate)>[
        (g) => g.unlocked = false,
        (g) => g.onboarded = false,
        (g) => g.resumed = false,
        (g) => g.callActive = true,
        (g) => g.identity = null,
      ]) {
        final gate = openGate();
        close(gate);
        final intake = FakeIntake();
        var presented = 0;
        final coordinator = ShareCoordinator(
          intake: intake,
          gate: gate,
          present: (_) async {
            presented++;
            return true;
          },
        );
        await coordinator.drain();
        expect(presented, 0);
        expect(intake.cleared, isEmpty);
      }
    },
  );

  test(
    'lock/session is rechecked after listing, without fixed waits',
    () async {
      final intake = FakeIntake()..listing = Completer<void>();
      final gate = openGate();
      var presented = 0;
      final coordinator = ShareCoordinator(
        intake: intake,
        gate: gate,
        present: (_) async {
          presented++;
          return true;
        },
      );
      final pending = coordinator.drain();
      gate.close();
      intake.listing!.complete();
      await pending;
      expect(presented, 0);
      expect(intake.cleared, isEmpty);
    },
  );

  test(
    'cancelled chooser keeps draft; successful import consumes once even if locking follows',
    () async {
      final intake = FakeIntake();
      final gate = openGate();
      var accept = false;
      var presentations = 0;
      final coordinator = ShareCoordinator(
        intake: intake,
        gate: gate,
        present: (_) async {
          presentations++;
          if (accept) gate.close();
          return accept;
        },
      );
      await coordinator.drain();
      expect(intake.cleared, isEmpty);
      accept = true;
      await coordinator.drain();
      expect(presentations, 2);
      expect(intake.cleared, [id]);
    },
  );

  test(
    'failed native clear retries cleanup without presenting an imported batch again',
    () async {
      final intake = FakeIntake()..failClear = true;
      final gate = openGate();
      var presentations = 0;
      final coordinator = ShareCoordinator(
        intake: intake,
        gate: gate,
        present: (_) async {
          presentations++;
          return true;
        },
      );
      await expectLater(coordinator.drain(), throwsStateError);
      intake.failClear = false;
      await coordinator.drain();
      expect(presentations, 1);
      expect(intake.cleared, [id]);
    },
  );

  test('concurrent drain never shows two chooser screens', () async {
    final intake = FakeIntake();
    final gate = openGate();
    final ready = Completer<void>();
    final done = Completer<bool>();
    var presentations = 0;
    final coordinator = ShareCoordinator(
      intake: intake,
      gate: gate,
      present: (_) {
        presentations++;
        ready.complete();
        return done.future;
      },
    );
    final first = coordinator.drain();
    await ready.future;
    await coordinator.drain();
    done.complete(true);
    await first;
    expect(presentations, 1);
    expect(intake.cleared, [id]);
  });

  test(
    'native channel parses pending manifests and uses explicit clear',
    () async {
      const channel = MethodChannel('jay/share-test');
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            if (call.method == 'pending') return [manifest()];
            if (call.method == 'clear') expect(call.arguments, id);
            return null;
          });
      final intake = NativeShareIntake(channel: channel);
      expect((await intake.pending()).single.text, 'hello');
      await intake.clear(id);
      expect(calls, ['pending', 'clear']);
      await intake.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    },
  );
}
