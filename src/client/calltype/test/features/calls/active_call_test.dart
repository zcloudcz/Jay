// Requirement B5 (Jay 1.8.0): the call in progress is reachable from every
// screen. The controller sees only the two call managers, so nothing here
// has a chat row, a member list or a database: that is the point.
import 'dart:convert';

import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:calltype/features/calls/active_call.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../core/network/webrtc_manager_test.dart'
    show TestApi, TestMedia, TestPeer, TestRenderer, TestSignal;
import '../../helpers/fake_group_calls.dart';

class _FailingLeaveHub extends FakeGroupCallHub {
  @override
  Future<void> leaveGroupCall(String groupId, String callId) async =>
      throw StateError('hub down');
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
    directMedia = TestMedia();
    direct = WebRTCManager(
      signalRClient: signal,
      apiClient: TestApi(),
      myDeviceId: 'me',
      peerFactory: (_) async => directPeer,
      rendererFactory: TestRenderer.new,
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

  setUp(build);

  tearDown(() async {
    controller.dispose();
    direct.dispose();
    groups.dispose();
    await signal.signals.close();
    await hub.events.close();
    await hub.signals.close();
  });

  Future<void> enterGroupCall() async {
    await groups.start(group, video: false);
    hub.events.add({
      'groupId': group,
      'callId': call,
      'type': 'joined',
      'video': false,
      'participants': ['alice'],
      'maxParticipants': 6,
    });
    await pumpEventQueue();
  }

  test('no call: nothing to show on any screen', () {
    expect(controller.current, isNull);
    expect(controller.visibleOn('/chats'), isFalse);
  });

  test('a 1:1 call is offered on every screen but its own, and hanging up '
      'from the bar stops the media and tells the peer', () async {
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

  test('an incoming call that still rings is the ring screen\'s, not the '
      'bar\'s', () async {
    signal.signals.add({
      'senderId': 'other',
      'signalType': 'offer',
      'payload': jsonEncode({
        'v': 1,
        'callId': '8c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f',
        'payload': 'v=0',
      }),
    });
    await pumpEventQueue();
    expect(direct.isIncoming, isTrue);
    expect(controller.current, isNull);
  });

  test('a group call with no chat row and no member profiles: still '
      'reachable, and hanging up releases microphone and peers', () async {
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
    controller.dispose();
    direct.dispose();
    groups.dispose();
    await signal.signals.close();
    await hub.events.close();
    await hub.signals.close();
    build(groupHub: _FailingLeaveHub());
    await enterGroupCall();
    expect(controller.current, isNotNull);

    await controller.hangUp();
    expect(controller.current, isNull);
    expect(groupPeers.single.closed, isTrue);
    expect(groupMedia.single.disposed, isTrue);
  });
}
