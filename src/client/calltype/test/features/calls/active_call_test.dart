// Requirement B5 (Jay 1.8.0): the call in progress is reachable from every
// screen. The controller sees only the two call managers, so nothing here
// has a chat row, a member list or a database: that is the point.
import 'dart:async';
import 'dart:convert';

import 'package:calltype/app/session_overlay.dart';
import 'package:calltype/core/auth/app_lock.dart';

import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/core/network/hub_lifecycle.dart';
import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:calltype/features/calls/active_call.dart';
import 'package:calltype/features/calls/active_call_bar.dart';
import 'package:calltype/features/calls/call_screen.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../core/network/webrtc_manager_test.dart'
    show TestApi, TestMedia, TestPeer, TestRenderer, TestSignal, TestTrack;
import '../../helpers/fake_group_calls.dart';

// RTCVideoView listens to the renderer even before the first frame.
class _VideoRenderer extends TestRenderer {
  @override
  RTCVideoValue get value => RTCVideoValue.empty;
  @override
  bool get renderVideo => false;
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}

class _FailingLeaveHub extends FakeGroupCallHub {
  @override
  Future<void> leaveGroupCall(String groupId, String callId) async =>
      throw StateError('hub down');
}

class _PinLock extends AppLock {
  final check = Completer<bool>();

  @override
  Future<bool> isEnabled() => check.future;
  @override
  Future<bool> isBiometricEnabled() async => false;
  @override
  Future<bool> verifyPin(String pin) async => pin == '1234';
}

void main() {
  const group = 'g1';
  const call = 'c1';
  late TestSignal signal;
  late TestPeer directPeer;
  late TestMedia directMedia;
  late WebRTCManager direct;
  late FakeGroupCallHub hub;
  late List<FakePeer> groupPeers;
  late List<FakeStream> groupMedia;
  late GroupCallManager groups;
  late ActiveCallController controller;

  void build({FakeGroupCallHub? groupHub}) {
    signal = TestSignal();
    directPeer = TestPeer();
    directMedia = TestMedia(tracks: [TestTrack(), TestTrack()]);
    direct = WebRTCManager(
      signalRClient: signal,
      apiClient: TestApi(),
      myDeviceId: 'me',
      peerFactory: (_) async => directPeer,
      rendererFactory: _VideoRenderer.new,
      mediaFactory: (_) async => directMedia,
    );
    hub = groupHub ?? FakeGroupCallHub();
    groupPeers = [];
    groupMedia = [];
    groups = GroupCallManager(
      signalRClient: hub,
      apiClient: FakeGroupCallApi(),
      peerFactory: (_) async {
        final peer = FakePeer();
        groupPeers.add(peer);
        return peer;
      },
      mediaFactory: (config) async {
        final stream = FakeStream(
          video: config['video'] != false,
          audio: config['audio'] != false,
        );
        groupMedia.add(stream);
        return stream;
      },
      rendererFactory: FakeRenderer.new,
    );
    controller = ActiveCallController(calls: direct, groupCalls: groups);
  }

  tearDown(() async {
    controller.dispose();
    direct.dispose();
    groups.dispose();
    await signal.signals.close();
    await hub.events.close();
    await hub.signals.close();
  });

  Future<void> enterGroupCall({WidgetTester? tester}) async {
    await groups.start(group, video: false);
    hub.events.add({
      'groupId': group,
      'callId': call,
      'type': 'joined',
      'video': false,
      'participants': ['alice'],
      'maxParticipants': 6,
    });
    if (tester == null) {
      await pumpEventQueue();
    } else {
      await tester.pumpAndSettle();
    }
  }

  void ring() {
    signal.signals.add({
      'senderId': 'other',
      'signalType': 'offer',
      'payload': jsonEncode({
        'v': 1,
        'callId': '8c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f',
        'payload': 'v=0',
      }),
    });
  }

  // No contact, group row or member directory is available to this shell.
  Future<GoRouter> mountShell(
    WidgetTester tester,
    double width, {
    _PinLock? lock,
  }) async {
    // Create stream subscriptions inside the widget test's fake clock.
    build();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 800);
    tester.view.padding = const FakeViewPadding(top: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 24);
    addTearDown(tester.view.reset);
    final router = GoRouter(
      initialLocation: '/chats',
      routes: [
        GoRoute(
          path: '/call/:id',
          builder: (_, _) => CallScreen(webrtcManager: direct),
        ),
        for (final path in ['/chats', '/settings', '/group-call/:id'])
          GoRoute(
            path: path,
            builder: (_, state) => Scaffold(body: Text(state.uri.path)),
          ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: controller),
          if (lock != null) ...[
            Provider<AppLock>.value(value: lock),
            ChangeNotifierProvider.value(value: direct),
            ChangeNotifierProvider.value(value: groups),
          ],
        ],
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (_, child) {
            final bar = ActiveCallBar(router: router, child: child!);
            return lock == null
                ? bar
                : SessionOverlay(
                    openCall: (_) => router.push('/call/other'),
                    child: bar,
                  );
          },
        ),
      ),
    );
    if (lock == null || lock.check.isCompleted) await tester.pumpAndSettle();
    return router;
  }

  testWidgets('hang-up works before the initial lock check finishes', (
    tester,
  ) async {
    final lock = _PinLock();
    await mountShell(tester, 360, lock: lock);
    await direct.startCall('other');
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Call in progress'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.call_end));
    await tester.pump();
    expect(directMedia.disposed, isTrue);
    expect(directPeer.closed, isTrue);
    expect(directPeer.disposed, isTrue);
    lock.check.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Unlock'), findsOneWidget);
    expect(find.byIcon(Icons.call_end), findsNothing);
  });

  for (final width in [360.0, 1280.0]) {
    for (final isGroup in [false, true]) {
      testWidgets(
        'locked at $width, group=$isGroup: hang up only until PIN unlock',
        (tester) async {
          final lock = _PinLock()..check.complete(true);
          await mountShell(tester, width, lock: lock);
          final end = find.byIcon(Icons.call_end);
          final label = find.text('Call in progress');
          final resume = find.bySemanticsLabel(RegExp('Return to call'));
          final title = find.text(isGroup ? 'Group voice call' : 'Video call');
          Future<void> unlock() async {
            await tester.enterText(find.byType(TextField), '1234');
            await tester.tap(find.text('Unlock'));
            await tester.pumpAndSettle();
          }

          Future<void> relock() async {
            for (final state in [
              AppLifecycleState.inactive,
              AppLifecycleState.hidden,
              AppLifecycleState.paused,
              AppLifecycleState.hidden,
              AppLifecycleState.inactive,
              AppLifecycleState.resumed,
            ]) {
              tester.binding.handleAppLifecycleStateChanged(state);
            }
            await tester.pumpAndSettle();
            expect(find.text('Unlock'), findsOneWidget);
            expect(label, findsOneWidget);
            expect(end.hitTestable(), findsOneWidget);
            expect(find.bySemanticsLabel('End call'), findsOneWidget);
            expect(resume, findsNothing);
            expect(title, findsNothing);
            expect(find.text('/chats'), findsNothing);
            expect(find.textContaining(RegExp('alice|other|g1')), findsNothing);
            final hiddenTitle = find.text(
              isGroup ? 'Group voice call' : 'Video call',
              skipOffstage: false,
            );
            expect(hiddenTitle.hitTestable(), findsNothing);
            expect(
              Focus.of(tester.element(hiddenTitle)).canRequestFocus,
              isFalse,
            );
          }

          expect(find.text('Unlock'), findsOneWidget);
          expect(end, findsNothing);
          expect(label, findsNothing);
          await unlock();
          if (isGroup) {
            await enterGroupCall(tester: tester);
          } else {
            await direct.startCall('other', video: true);
            await tester.pumpAndSettle();
            await tester.pageBack();
            await tester.pumpAndSettle();
          }
          expect(title, findsOneWidget);
          await relock();
          await tester.tap(label);
          await tester.pumpAndSettle();
          expect(find.text('Unlock'), findsOneWidget);
          await unlock();
          expect(find.text('/chats'), findsOneWidget);
          expect(title.hitTestable(), findsOneWidget);
          expect(resume, findsOneWidget);
          expect(label, findsNothing);
          await relock();
          await tester.tap(end);
          await tester.pumpAndSettle();
          expect(controller.current, isNull);
          expect(end, findsNothing);
          expect(label, findsNothing);
          expect(find.text('Unlock'), findsOneWidget);
          expect(find.text('/chats'), findsNothing);
          if (isGroup) {
            expect(groupPeers.single.closed, isTrue);
            expect(groupMedia.single.disposed, isTrue);
            expect(
              groupMedia.single.getTracks().every(
                (t) => (t as FakeTrack).stopped,
              ),
              isTrue,
            );
          } else {
            expect(directPeer.closed, isTrue);
            expect(directMedia.disposed, isTrue);
            expect(directMedia.tracks.every((t) => t.stopped), isTrue);
          }
        },
      );

      testWidgets(
        'bar at $width, group=$isGroup: return, back, hang up without a chat',
        (tester) async {
          final router = await mountShell(tester, width);
          final end = find.byIcon(Icons.call_end);
          expect(end, findsNothing);
          if (isGroup) {
            await enterGroupCall(tester: tester);
            groupPeers.single.onIceConnectionState?.call(
              RTCIceConnectionState.RTCIceConnectionStateConnected,
            );
          } else {
            await direct.startCall('other', video: true);
          }
          await tester.pumpAndSettle();
          expect(find.text('/chats'), findsOneWidget);
          expect(
            find.text(isGroup ? 'Group voice call' : 'Video call'),
            findsOneWidget,
          );
          expect(
            find.text(isGroup ? 'Connected' : 'Connecting…'),
            findsOneWidget,
          );
          expect(end, findsOneWidget);
          expect(tester.getTopLeft(end).dy, greaterThanOrEqualTo(24));
          expect(
            find.bySemanticsLabel(RegExp('Return to call')),
            findsOneWidget,
          );
          router.push('/settings');
          await tester.pumpAndSettle();
          expect(find.text('/settings'), findsOneWidget);
          expect(end, findsOneWidget);
          await tester.tap(find.byIcon(isGroup ? Icons.call : Icons.videocam));
          await tester.pumpAndSettle();
          expect(
            isGroup ? find.text('/group-call/g1') : find.byType(CallScreen),
            findsOneWidget,
          );
          expect(find.bySemanticsLabel(RegExp('Return to call')), findsNothing);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(find.text('/settings'), findsOneWidget);
          // A modal barrier belongs to the navigator and must leave the
          // shell's hang-up action reachable.
          showDialog<void>(
            context: tester.element(find.text('/settings')),
            builder: (_) => const AlertDialog(content: Icon(Icons.info)),
          );
          await tester.pumpAndSettle();
          expect(find.byIcon(Icons.info), findsOneWidget);
          await tester.tap(end);
          await tester.pumpAndSettle();
          expect(end, findsNothing);
          expect(controller.current, isNull);
          expect(find.byIcon(Icons.info), findsOneWidget);
          if (isGroup) {
            expect(groupPeers.single.closed, isTrue);
            expect(groupMedia.single.disposed, isTrue);
            expect(
              groupMedia.single.getTracks().every(
                (t) => (t as FakeTrack).stopped,
              ),
              isTrue,
            );
          } else {
            expect(directPeer.closed, isTrue);
            expect(directMedia.disposed, isTrue);
            expect(directMedia.tracks.every((t) => t.stopped), isTrue);
          }
        },
      );
    }

    testWidgets(
      'Back minimizes a direct call at $width, End call releases it',
      (tester) async {
        final router = await mountShell(tester, width);
        await direct.startCall('other');
        router.go('/call/other');
        await tester.pumpAndSettle();
        expect(router.canPop(), isFalse);

        // System Back from a root call, then the arrow from a pushed call.
        for (final root in [true, false]) {
          expect(find.byType(CallScreen), findsOneWidget);
          expect(find.text('Audio call'), findsNothing);
          if (root) {
            await tester.binding.handlePopRoute();
          } else {
            await tester.pageBack();
          }
          await tester.pumpAndSettle();
          expect(find.text('/chats'), findsOneWidget);
          expect(router.canPop(), isFalse);
          expect(direct.state, isNot(CallState.ended));
          expect(directPeer.closed, isFalse);
          expect(directMedia.disposed, isFalse);
          expect(directMedia.tracks.every((track) => !track.stopped), isTrue);
          expect(signal.sent, isNot(contains('hangup')));
          await tester.tap(find.text('Audio call'));
          await tester.pumpAndSettle();
          expect(find.byType(CallScreen, skipOffstage: false), findsOneWidget);
        }

        await tester.tap(find.text('End call'));
        await tester.pumpAndSettle();
        expect(find.text('/chats'), findsOneWidget);
        expect(find.byIcon(Icons.call_end), findsNothing);
        expect(direct.state, CallState.ended);
        expect(directPeer.closed, isTrue);
        expect(directMedia.disposed, isTrue);
        expect(signal.sent.last, 'hangup');
      },
    );

    testWidgets('incoming ring at $width does not show the bar', (
      tester,
    ) async {
      final router = await mountShell(tester, width);
      ring();
      await tester.pumpAndSettle();
      expect(direct.isIncoming, isTrue);
      expect(find.byIcon(Icons.call_end), findsNothing);
      router.push('/call/other');
      await tester.pumpAndSettle();
      expect(find.byType(CallScreen), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('/chats'), findsOneWidget);
      expect(direct.state, CallState.ended);
      expect(signal.sent.last, 'hangup');
      expect(jsonDecode(signal.payloads.last)['payload'], 'declined');
    });
  }

  test('no call: nothing to show on any screen', () {
    build();
    expect(controller.current, isNull);
    expect(controller.visibleOn('/chats'), isFalse);
  });

  test('a 1:1 call is offered on every screen but its own, and hanging up '
      'from the bar stops the media and tells the peer', () async {
    build();
    var changes = 0;
    controller.addListener(() => changes++);
    await direct.startCall('other');

    final current = controller.current!;
    expect(current.kind, ActiveCallKind.direct);
    expect(current.route, '/call/other');
    expect(current.connected, isFalse);
    expect(changes, greaterThan(0));
    expect(controller.visibleOn('/chats'), isTrue);
    expect(controller.visibleOn('/settings/notifications'), isTrue);
    expect(controller.visibleOn('/chat/other?thread=x'), isTrue);
    expect(controller.visibleOn('/call/other'), isFalse);

    await controller.hangUp();
    expect(controller.current, isNull);
    expect(directMedia.disposed, isTrue);
    expect(directPeer.closed, isTrue);
    expect(signal.sent, contains('hangup'));
  });

  // Review 2 of 1.8.0: `ended` is where the manager rests after a call.
  test('a finished 1:1 call no longer holds the hub: a later push wake '
      'may park it again', () async {
    build();
    expect(callHoldsHub(calls: direct, groupCalls: groups), isFalse);

    await direct.startCall('other');
    expect(callHoldsHub(calls: direct, groupCalls: groups), isTrue);

    await controller.hangUp();
    expect(direct.state, CallState.ended, reason: 'never back to idle');
    expect(callHoldsHub(calls: direct, groupCalls: groups), isFalse);

    await enterGroupCall();
    expect(callHoldsHub(calls: direct, groupCalls: groups), isTrue);
    await controller.hangUp();
    expect(callHoldsHub(calls: direct, groupCalls: groups), isFalse);
  });

  // Review 1 of 1.9.0: iOS parks the hub with no grace. The cleanup of an
  // ended call notified first, the hub closed, and the hangup went into a
  // closing connection: the other phone stayed in the call.
  late List<String> order;
  late HubLifecycle lifecycle;

  void background() {
    order = [];
    lifecycle = HubLifecycle(
      holdsHub: () => callHoldsHub(calls: direct, groupCalls: groups),
      canRingOffline: () => true,
      disconnect: () async => order.add(
        'disconnect after ${[...signal.sent, for (final i in hub.invocations) i.first].join(',')}',
      ),
      connect: () {},
      reconnectNow: () {},
    );
    addTearDown(lifecycle.dispose);
    direct.addListener(lifecycle.onCallsChanged);
    groups.addListener(lifecycle.onCallsChanged);
  }

  test('1:1: the hangup leaves before the hub is parked', () async {
    build();
    background();
    await direct.startCall('other');
    lifecycle.onBackground();
    await pumpEventQueue();
    expect(order, isEmpty, reason: 'the call holds the hub');

    await direct.endCall();
    await pumpEventQueue();
    expect(directMedia.disposed, isTrue);
    expect(direct.sendingFinalSignal, isFalse);
    expect(order.single, endsWith(',hangup'));
    expect(lifecycle.parked, isTrue);
  });

  test('1:1: a hangup that cannot be sent does not hold the hub for '
      'ever', () async {
    build();
    background();
    await direct.startCall('other');
    lifecycle.onBackground();
    signal.rejectWith = 'socket closed';
    await direct.endCall();
    await pumpEventQueue();
    expect(direct.sendingFinalSignal, isFalse);
    expect(order, hasLength(1));
  });

  test('group: the leave goes out before the hub is parked', () async {
    build();
    background();
    await enterGroupCall();
    lifecycle.onBackground();
    await pumpEventQueue();
    expect(order, isEmpty);

    await groups.leave();
    await pumpEventQueue();
    expect(groups.sendingFinalSignal, isFalse);
    expect(order, hasLength(1));
    expect(order.single, endsWith('LeaveGroupCall'));
  });

  // 1.9.0, D8: CallKit rings, the offer is not here yet (manager idle).
  test('a system ring that waits for its offer holds the hub', () {
    build();
    expect(callHoldsHub(calls: direct, groupCalls: groups), isFalse);
    expect(
      callHoldsHub(calls: direct, groupCalls: groups, ringing: true),
      isTrue,
    );
  });

  test('an incoming call that still rings is the ring screen\'s, not the '
      'bar\'s', () async {
    build();
    ring();
    await pumpEventQueue();
    expect(direct.isIncoming, isTrue);
    expect(controller.current, isNull);
  });

  test('a group call with no chat row and no member profiles: still '
      'reachable, and hanging up releases microphone and peers', () async {
    build();
    await enterGroupCall();
    groupPeers.single.onIceConnectionState?.call(
      RTCIceConnectionState.RTCIceConnectionStateConnected,
    );

    final current = controller.current!;
    expect(current.kind, ActiveCallKind.group);
    expect(current.route, '/group-call/$group');
    expect(current.connected, isTrue);
    expect(controller.visibleOn('/chats'), isTrue);
    expect(controller.visibleOn('/group-call/$group'), isFalse);

    await controller.hangUp();
    expect(controller.current, isNull);
    expect(hub.invocations.last, ['LeaveGroupCall', group, call]);
    expect(groupPeers.single.closed, isTrue);
    expect(groupMedia.single.disposed, isTrue);
    expect(
      groupMedia.single.getTracks().every((t) => (t as FakeTrack).stopped),
      isTrue,
    );
  });

  test('hanging up with the hub down still stops the media', () async {
    build(groupHub: _FailingLeaveHub());
    await enterGroupCall();
    expect(controller.current, isNotNull);

    await controller.hangUp();
    expect(controller.current, isNull);
    expect(groupPeers.single.closed, isTrue);
    expect(groupMedia.single.disposed, isTrue);
  });
}
