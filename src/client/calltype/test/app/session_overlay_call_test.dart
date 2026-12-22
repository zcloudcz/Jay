import 'package:calltype/features/sharing/share_intake.dart';
import 'package:calltype/features/sharing/foreground_shares.dart';
import 'package:calltype/app/notification_routes.dart';
import 'dart:async';
import 'dart:convert';

import 'package:calltype/app/session_overlay.dart';
import 'package:calltype/core/auth/app_lock.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../helpers/fake_group_calls.dart';
import '../helpers/localized_app.dart';

class _Shares implements ShareLifecycle {
  final gate = ShareGate()..identity = 'me';
  bool get active => gate.canPresent;
  @override
  void loseDesktopFocus() => gate.loseDesktopFocus();
  @override
  void activate() {
    gate
      ..unlocked = true
      ..resumed = true
      ..onboarded = true;
  }
  @override
  void callChanged(bool value) { if (value) close(); }
  @override
  void close({bool paused = false}) => gate.close();
  @override
  Future<void> dispose() async => close();
}

class _Signal extends SignalRClient {
  _Signal() : super(baseUrl: 'http://unused', deviceId: 'me');
  final signals = StreamController<Map<String, dynamic>>.broadcast();
  @override
  Stream<Map<String, dynamic>> get onCallSignal => signals.stream;
  @override
  Future<void> sendCallSignal(String peer, String type, String payload, {String? businessGroupId}) async {}

  void offer(String callId) => signals.add({
    'senderId': 'caller',
    'signalType': 'offer',
    'payload': jsonEncode({'v': 1, 'callId': callId, 'payload': 'v=0\r\nm=audio'}),
  });

  void hangup(String callId) => signals.add({
    'senderId': 'caller',
    'signalType': 'hangup',
    'payload': jsonEncode({'v': 1, 'callId': callId, 'payload': ''}),
  });
}

/// Beta finding 2026-09-18: "the first call connects, the second one usually
/// cannot be established". The overlay cleared its "call screen is open" flag
/// only when the pushed route's future completed — but the call screen closes
/// with `context.go('/chats')`, and go_router never completes a push() future
/// whose page was removed by go(). After the first call the flag stayed set, so
/// the next call never opened the call screen and the callee could not accept.
void main() {
  testWidgets('every new call opens the call screen, not only the first one', (tester) async {
    FlutterSecureStorage.setMockInitialValues({}); // no PIN -> overlay is unlocked
    final signal = _Signal();
    final calls = WebRTCManager(
      signalRClient: signal,
      apiClient: ApiClient(baseUrl: 'http://unused'),
      myDeviceId: 'me',
    );
    addTearDown(calls.dispose);
    final opened = <String>[];
    final shares = _Shares();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider.value(value: AppLock(secureStorage: SecureStorage())),
          ChangeNotifierProvider.value(value: calls),
        ],
        // openCall stands in for router.push: like the real one after go(), it
        // never reports back that the screen was closed.
        child: localizedApp(home: SessionOverlay(shares: shares, openCall: opened.add, child: const SizedBox())),
      ),
    );
    await tester.pumpAndSettle();

    expect(shares.active,isTrue);
    final copying = shares.gate.captureDrop();
    signal.offer('00000000-0000-4000-8000-000000000001');
    await tester.pumpAndSettle();
    expect(opened, ['caller']);
    expect(shares.active,isFalse);
    expect(shares.gate.canStageDrop, isFalse);

    signal.hangup('00000000-0000-4000-8000-000000000001');
    await tester.pumpAndSettle();
    expect(calls.state, CallState.ended);
    expect(shares.active,isTrue);
    expect(copying.check, throwsStateError);
    pendingNotificationRoute.value='/chats/other';
    expect(shares.active,isFalse);
    pendingNotificationRoute.value=null;

    signal.offer('00000000-0000-4000-8000-000000000002');
    await tester.pumpAndSettle();
    expect(opened, ['caller', 'caller'], reason: 'the second incoming call must open the call screen too');

    // Decline, so the 45 s ring timeout is not left pending when the test ends.
    await calls.endCall();
    await tester.pumpAndSettle();
  });

  testWidgets('a group call ring opens the group call screen once', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final hub = FakeGroupCallHub();
    final calls = WebRTCManager(
      signalRClient: hub,
      apiClient: ApiClient(baseUrl: 'http://unused'),
      myDeviceId: 'me',
    );
    final groupCalls = GroupCallManager(signalRClient: hub, apiClient: FakeGroupCallApi());
    addTearDown(() {
      groupCalls.dispose();
      calls.dispose();
    });
    final opened = <String>[];
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider.value(value: AppLock(secureStorage: SecureStorage())),
          ChangeNotifierProvider.value(value: calls),
          ChangeNotifierProvider.value(value: groupCalls),
        ],
        child: localizedApp(
          home: SessionOverlay(openGroupCall: opened.add, child: const SizedBox()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    hub.events.add({'type': 'ring', 'groupId': 'g1', 'callId': 'c1', 'callerId': 'alice', 'video': false});
    await tester.pumpAndSettle();
    expect(opened, ['g1']);
    // Later notifications of the same ring (names loaded, state) do not
    // push the screen again.
    hub.events.add({'type': 'state', 'groupId': 'g1', 'callId': 'c1', 'participants': ['alice']});
    await tester.pumpAndSettle();
    expect(opened, ['g1']);

    groupCalls.declineIncoming();
    await tester.pumpAndSettle();

    // A ring that is over before the frame that would open it (the app was
    // in the background and a sibling device answered): no screen.
    hub.events.add({'type': 'ring', 'groupId': 'g2', 'callId': 'c2', 'callerId': 'alice', 'video': false});
    hub.events.add({'type': 'ended', 'groupId': 'g2', 'callId': 'c2', 'reason': 'empty'});
    await tester.pumpAndSettle();
    expect(groupCalls.incoming, isNull);
    expect(opened, ['g1']);
  });
}
