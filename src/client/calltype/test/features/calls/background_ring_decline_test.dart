// "Decline" on the Android system call screen while the app is not running
// (1.9.0, C5; review 3): the push isolate tells the server, and only for a
// decline.

import 'dart:async';

import 'package:calltype/core/diag/diag.dart';
import 'package:calltype/features/calls/call_ring.dart';
import 'package:calltype/features/calls/callkit_ring_platform.dart';
import 'package:calltype/l10n/app_localizations_en.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_test/flutter_test.dart';

const callId = '11223344-5566-4788-9900-aabbccddeeff';

void main() {
  final params = ringParams(
    const IncomingRing(callId: callId),
    AppLocalizationsEn(),
  );
  late MemoryDiagStore store;

  setUp(() {
    store = MemoryDiagStore();
    Diag.open(DiagLog(writer: 'bg', store: store));
  });

  tearDown(() {
    Diag.current?.close();
    Diag.open(null);
  });

  test('a decline is sent with the call id of the ring', () async {
    final declined = <String>[];
    await onBackgroundRingEvent(
      CallEventActionCallDecline(params),
      decline: (id) async => declined.add(id),
    );
    expect(declined, [callId]);
    final log = (await store.read()).join('\n');
    expect(log, contains('bg_decline_sent'));
    expect(log, isNot(contains(callId)), reason: 'only the short call id');
  });

  test('accept, timeout and end send nothing', () async {
    final declined = <String>[];
    for (final event in <CallEvent?>[
      CallEventActionCallAccept(params),
      CallEventActionCallTimeout(params.id),
      CallEventActionCallEnded(params),
      null,
    ]) {
      await onBackgroundRingEvent(
        event,
        decline: (id) async => declined.add(id),
      );
    }
    expect(declined, isEmpty);
  });

  test('a failed request is logged and never thrown (the caller rings on '
      'to its timeout)', () async {
    await onBackgroundRingEvent(
      CallEventActionCallDecline(params),
      decline: (_) async => throw TimeoutException('offline'),
    );
    final log = (await store.read()).join('\n');
    expect(log, contains('bg_decline_failed'));
    expect(log, isNot(contains('bg_decline_sent')));
  });
}
