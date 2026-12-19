import 'dart:async';

import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/features/calls/group_call_banner.dart';
import 'package:calltype/features/calls/group_call_screen.dart';
import 'package:calltype/shared/widgets/avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../helpers/fake_group_calls.dart';
import '../../helpers/localized_app.dart';

void main() {
  late FakeGroupCallHub hub;
  late GroupCallManager manager;

  // Built inside each test body, not in setUp: widget tests run in a fake
  // async zone, and stream deliveries scheduled from setUp's real zone
  // would never be pumped.
  void make({Future<FakeStream>? media, Future<FakeStream>? camera}) {
    hub = FakeGroupCallHub();
    manager = GroupCallManager(
      signalRClient: hub,
      apiClient: FakeGroupCallApi(),
      peerFactory: (_) async => FakePeer(),
      mediaFactory: (constraints) async {
        if (constraints['audio'] == false) return camera ?? FakeStream();
        return media ?? FakeStream();
      },
      rendererFactory: _PreviewRenderer.new,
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
      'callerId': 'alice-laptop',
      'callerIdentityId': 'alice',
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

  Future<void> enterVideoByVoice(
    WidgetTester tester,
    Future<FakeStream> camera,
  ) async {
    make(camera: camera);
    await manager.start('g1', video: false);
    hub.events.add({
      'type': 'joined',
      'groupId': 'g1',
      'callId': 'c1',
      'video': true,
      'participants': [],
    });
    await tester.pump();
    await pumpScreen(tester);
  }

  testWidgets('voice entry keeps the avatar until camera access is granted', (
    tester,
  ) async {
    final camera = Completer<FakeStream>();
    await enterVideoByVoice(tester, camera.future);
    expect(manager.localRenderer, isNull);
    expect(find.byIcon(Icons.videocam_off), findsOneWidget);
    expect(find.text(l10nEn.groupCallCameraOffHint), findsOneWidget);
    expect(find.byType(LetterAvatar), findsOneWidget);
    expect(find.byType(RTCVideoView), findsNothing);

    await tester.tap(find.byIcon(Icons.videocam_off));
    await tester.pump();
    expect(find.byIcon(Icons.videocam), findsOneWidget);
    expect(manager.localRenderer, isNull);
    expect(find.byType(LetterAvatar), findsOneWidget);
    expect(find.text(l10nEn.groupCallCameraOffHint), findsNothing);

    final stream = FakeStream(video: true, audio: false);
    camera.complete(stream);
    await tester.pumpAndSettle();
    expect(find.byType(RTCVideoView), findsOneWidget);
    expect(stream.videoTracks.single.enabled, isTrue);
    expect(find.text(l10nEn.groupCallCameraOffHint), findsNothing);

    await tester.tap(find.byIcon(Icons.videocam));
    await tester.pump();
    expect(find.text(l10nEn.groupCallCameraOffHint), findsNothing);
    await manager.leave();
  });

  testWidgets('camera refusal restores the off switch and explains why', (
    tester,
  ) async {
    final camera = Completer<FakeStream>();
    await enterVideoByVoice(tester, camera.future);
    await tester.tap(find.byIcon(Icons.videocam_off));
    await tester.pump();
    camera.completeError(StateError('permission denied'));
    await tester.pumpAndSettle();

    expect(manager.inCall, isTrue);
    expect(find.byIcon(Icons.videocam_off), findsOneWidget);
    expect(find.byType(LetterAvatar), findsOneWidget);
    expect(find.byType(RTCVideoView), findsNothing);
    expect(find.text(l10nEn.groupCallCameraUnavailable), findsOneWidget);
    expect(find.text(l10nEn.groupCallCameraOffHint), findsNothing);
    await manager.leave();
  });

  testWidgets('mic and camera choices survive joining and pending media', (
    tester,
  ) async {
    final media = Completer<FakeStream>();
    make(media: media.future);
    await pumpScreen(tester);
    await manager.start('g1', video: true);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pump();
    expect(find.text(l10nEn.callMicOff), findsOneWidget);

    hub.events.add({
      'type': 'joined',
      'groupId': 'g1',
      'callId': 'c1',
      'video': true,
      'participants': [],
    });
    await tester.pump();
    await tester.tap(find.byIcon(Icons.videocam));
    await tester.pump();
    expect(find.byIcon(Icons.videocam_off), findsOneWidget);

    final stream = FakeStream(video: true);
    media.complete(stream);
    await tester.pumpAndSettle();
    expect(manager.localRenderer, isNotNull);
    expect(stream.audio.single.enabled, isFalse);
    expect(stream.videoTracks.single.enabled, isFalse);
    expect(find.text(l10nEn.callMicOff), findsOneWidget);
    expect(find.text(l10nEn.callCameraOff), findsOneWidget);
    expect(find.text(l10nEn.groupCallCameraOffHint), findsNothing);
    await manager.leave();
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
      'participants': [
        {'deviceId': 'alice-laptop', 'identityId': 'alice'},
      ],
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

  testWidgets('cut and unanswered video pairs keep a failed avatar tile', (
    tester,
  ) async {
    make();
    await manager.start('g1', video: false);
    hub.events.add({
      'type': 'joined',
      'groupId': 'g1',
      'callId': 'c1',
      'video': true,
      'participants': [
        {'deviceId': 'zed', 'identityId': 'bob'},
      ],
    });
    await tester.pump();
    // Alice arrives later and never offers, so no connection is created.
    hub.events.add({
      'type': 'state',
      'groupId': 'g1',
      'callId': 'c1',
      'video': true,
      'participants': [
        {'deviceId': 'me', 'identityId': 'me'},
        {'deviceId': 'alice-laptop', 'identityId': 'alice'},
        {'deviceId': 'zed', 'identityId': 'bob'},
      ],
    });
    await tester.pump();
    await pumpScreen(tester);
    hub.events.add({
      'type': 'drop',
      'groupId': 'g1',
      'callId': 'c1',
      'deviceId': 'zed',
    });
    await tester.pumpAndSettle();
    expect(find.text('Bob · ${l10nEn.groupCallPeerFailed}'), findsOneWidget);
    expect(find.text('Alice · ${l10nEn.callStateConnecting}'), findsOneWidget);
    // Advance the fake clock through the initial deadline and three retries.
    await tester.pump(manager.pairTimeout * 4);
    await tester.pumpAndSettle();
    expect(find.text('Alice · ${l10nEn.groupCallPeerFailed}'), findsOneWidget);
    expect(find.text('Bob · ${l10nEn.groupCallPeerFailed}'), findsOneWidget);
    expect(find.byType(LetterAvatar), findsNWidgets(3));
    expect(find.byType(RTCVideoView), findsNothing);
    for (final peer in manager.peers) {
      expect(peer.connection, isNull);
      expect(peer.renderer, isNull);
    }
    await manager.leave();
  });

  for (final (reason, message) in [
    ('removed', l10nEn.groupCallErrorRemoved),
    ('moved', l10nEn.groupCallErrorElsewhere),
  ]) {
    testWidgets('the end screen explains $reason without leaving the call', (
      tester,
    ) async {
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
      final closed = <String>[];
      await pumpScreen(tester, closed: closed);
      expect(find.text(l10nEn.groupCallWaiting), findsOneWidget);

      hub.events.add({
        'type': 'ended',
        'groupId': 'g1',
        'callId': 'c1',
        'reason': reason,
      });
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      await tester.tap(find.text(l10nEn.callClose));
      await tester.pumpAndSettle();
      expect(closed, ['closed']);
      expect(hub.invocations, [
        ['StartGroupCall', 'g1', false],
      ]);
    });
  }

  testWidgets(
    'the banner offers Join, Back to call or an other-device notice',
    (tester) async {
      const info = GroupCallInfo(
        groupId: 'g1',
        callId: 'c1',
        video: false,
        participants: ['alice', 'bob'],
        maxParticipants: 6,
      );
      var taps = 0;
      Widget banner(bool joined, {bool elsewhere = false}) => localizedApp(
        home: Scaffold(
          body: GroupCallBanner(
            info: info,
            joined: joined,
            joinedElsewhere: elsewhere,
            onJoin: () => taps++,
          ),
        ),
      );
      await tester.pumpWidget(banner(false));
      expect(find.text(l10nEn.groupCallInProgress), findsOneWidget);
      expect(find.text(l10nEn.groupCallParticipants(2)), findsOneWidget);
      await tester.tap(find.text(l10nEn.groupCallJoin));
      expect(taps, 1);

      await tester.pumpWidget(banner(true));
      expect(find.text(l10nEn.groupCallReturn), findsOneWidget);

      await tester.pumpWidget(banner(false, elsewhere: true));
      expect(find.text(l10nEn.groupCallElsewhere), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
    },
  );

  for (final (code, message) in [
    ('group_call_elsewhere', l10nEn.groupCallErrorElsewhere),
    ('channel_archived', l10nEn.groupCallErrorArchived),
    ('not_a_group_member', l10nEn.groupCallErrorRemoved),
  ]) {
    testWidgets('refused join shows the reason for $code', (tester) async {
      make();
      hub.rejectWith = code;
      expect(await manager.join('g1', 'c1'), isFalse);
      await pumpScreen(tester);
      expect(find.text(message), findsOneWidget);
    });
  }

  testWidgets('a silent start explains the lack of ringing only while alone', (
    tester,
  ) async {
    make();
    await manager.start('g1', video: false);
    hub.events.add({
      'type': 'joined',
      'groupId': 'g1',
      'callId': 'c1',
      'participants': <String>[],
      'rang': false,
    });
    await pumpScreen(tester);
    expect(find.text(l10nEn.groupCallNobodyRung), findsOneWidget);
    hub.events.add({
      'type': 'state',
      'groupId': 'g1',
      'callId': 'c1',
      'participants': ['me', 'alice'],
    });
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.groupCallNobodyRung), findsNothing);
    expect(find.text(l10nEn.groupCallParticipants(2)), findsOneWidget);
    // The call ends inside the test body: the manager waits for the pair
    // with alice to connect (a timer), and no timer may outlive the body.
    hub.events.add({
      'type': 'ended',
      'groupId': 'g1',
      'callId': 'c1',
      'reason': 'empty',
    });
    await tester.pumpAndSettle();
  });

  test('group calls are available on any device in writable human groups', () {
    bool allowed({
      bool group = true,
      bool business = false,
      bool readOnly = false,
      bool otherHuman = true,
    }) => groupCallsAllowed(
      group: group,
      business: business,
      readOnly: readOnly,
      otherHuman: otherHuman,
    );
    expect(allowed(), isTrue);
    expect(allowed(group: false), isFalse);
    expect(allowed(business: true), isFalse);
    expect(allowed(readOnly: true), isFalse);
    expect(allowed(otherHuman: false), isFalse);
  });
}

/// Let RTCVideoView build without a platform texture or frame updates.
class _PreviewRenderer extends FakeRenderer {
  @override
  bool get renderVideo => false;
  @override
  RTCVideoValue get value => RTCVideoValue.empty;
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}
