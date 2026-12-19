import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/features/calls/group_call_banner.dart';
import 'package:calltype/features/calls/group_call_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_group_calls.dart';
import '../../helpers/localized_app.dart';

void main() {
  late FakeGroupCallHub hub;
  late GroupCallManager manager;

  // Built inside each test body, not in setUp: widget tests run in a fake
  // async zone, and stream deliveries scheduled from setUp's real zone
  // would never be pumped.
  void make() {
    hub = FakeGroupCallHub();
    manager = GroupCallManager(
      signalRClient: hub,
      apiClient: FakeGroupCallApi(),
      peerFactory: (_) async => FakePeer(),
      mediaFactory: (_) async => FakeStream(),
      rendererFactory: FakeRenderer.new,
    );
    addTearDown(() async {
      manager.dispose();
      await hub.events.close();
      await hub.signals.close();
    });
  }

  Future<void> pumpScreen(WidgetTester tester, {List<String>? closed}) async {
    await tester.pumpWidget(
      localizedApp(
        home: GroupCallScreen(
          manager: manager,
          groupId: 'g1',
          groupTitle: 'Climbing',
          onClose: (_) => closed?.add('closed'),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a ring shows the group, the caller and Join / Decline', (
    tester,
  ) async {
    make();
    hub.events.add({
      'type': 'ring',
      'groupId': 'g1',
      'callId': 'c1',
      'callerId': 'alice',
      'video': true,
    });
    await tester.pump();
    final closed = <String>[];
    await pumpScreen(tester, closed: closed);

    expect(find.text('Climbing'), findsWidgets);
    expect(find.text(l10nEn.groupCallCalling('Alice')), findsOneWidget);
    expect(find.text(l10nEn.groupCallIncomingVideo), findsOneWidget);
    expect(find.text(l10nEn.callDecline), findsOneWidget);

    await tester.tap(find.text(l10nEn.groupCallJoin));
    await tester.pump();
    expect(hub.invocations.last, ['JoinGroupCall', 'g1', 'c1']);
    expect(manager.inCall, isTrue);
  });

  testWidgets('decline clears the ring and closes the screen', (tester) async {
    make();
    hub.events.add({
      'type': 'ring',
      'groupId': 'g1',
      'callId': 'c1',
      'callerId': 'bob',
      'video': false,
    });
    await tester.pump();
    final closed = <String>[];
    await pumpScreen(tester, closed: closed);
    await tester.tap(find.text(l10nEn.callDecline));
    await tester.pump();
    expect(manager.incoming, isNull);
    expect(closed, ['closed']);
    expect(hub.invocations, isEmpty);
  });

  testWidgets('in the call: own tile, a tile per participant, Leave', (
    tester,
  ) async {
    make();
    final closed = <String>[];
    await pumpScreen(tester, closed: closed);
    await manager.start('g1', video: false);
    hub.events.add({
      'type': 'joined',
      'groupId': 'g1',
      'callId': 'c1',
      'video': false,
      'participants': ['alice'],
      'maxParticipants': 6,
    });
    await tester.pumpAndSettle();

    expect(find.text(l10nEn.groupCallYou), findsOneWidget);
    expect(
      find.text('Alice · ${l10nEn.callStateConnecting}'),
      findsOneWidget,
      reason: 'not connected yet',
    );
    expect(find.text(l10nEn.groupCallParticipants(2)), findsOneWidget);
    expect(find.text(l10nEn.callMic), findsOneWidget);
    expect(find.text(l10nEn.callCamera), findsNothing, reason: 'voice call');

    await tester.tap(find.text(l10nEn.groupCallLeave));
    await tester.pumpAndSettle();
    expect(hub.invocations.last, ['LeaveGroupCall', 'g1', 'c1']);
    expect(closed, ['closed']);
    expect(manager.phase, GroupCallPhase.idle);
  });

  testWidgets('removed from the group: the end state says why', (tester) async {
    make();
    await manager.start('g1', video: false);
    hub.events.add({
      'type': 'joined',
      'groupId': 'g1',
      'callId': 'c1',
      'video': false,
      'participants': <String>[],
      'maxParticipants': 6,
    });
    await tester.pump();
    await pumpScreen(tester);
    expect(find.text(l10nEn.groupCallWaiting), findsOneWidget);

    hub.events.add({
      'type': 'ended',
      'groupId': 'g1',
      'callId': 'c1',
      'reason': 'removed',
    });
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.groupCallErrorRemoved), findsOneWidget);
    expect(find.text(l10nEn.callClose), findsOneWidget);
  });

  testWidgets('the chat banner offers Join, or Back to call when inside', (
    tester,
  ) async {
    const info = GroupCallInfo(
      groupId: 'g1',
      callId: 'c1',
      video: false,
      participants: ['alice', 'bob'],
      maxParticipants: 6,
    );
    var taps = 0;
    Widget banner(bool joined) => localizedApp(
      home: Scaffold(
        body: GroupCallBanner(info: info, joined: joined, onJoin: () => taps++),
      ),
    );
    await tester.pumpWidget(banner(false));
    expect(find.text(l10nEn.groupCallInProgress), findsOneWidget);
    expect(find.text(l10nEn.groupCallParticipants(2)), findsOneWidget);
    await tester.tap(find.text(l10nEn.groupCallJoin));
    expect(taps, 1);

    await tester.pumpWidget(banner(true));
    expect(find.text(l10nEn.groupCallReturn), findsOneWidget);
  });

  test('group calls: regular groups on the primary only', () {
    expect(
      groupCallsAllowed(group: true, business: false, companion: false),
      isTrue,
    );
    expect(
      groupCallsAllowed(group: false, business: false, companion: false),
      isFalse,
    );
    expect(
      groupCallsAllowed(group: true, business: true, companion: false),
      isFalse,
    );
    expect(
      groupCallsAllowed(group: true, business: false, companion: true),
      isFalse,
    );
  });
}
