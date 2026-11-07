import 'package:calltype/core/network/group_call_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../helpers/fake_group_calls.dart';

const _group = 'g1';
const _call = 'c1';

void main() {
  late FakeGroupCallHub hub;
  late List<FakePeer> peers;
  late List<FakeStream> media;
  late GroupCallManager manager;
  var busy = false;

  GroupCallManager build({
    Duration ringTimeout = const Duration(seconds: 45),
    Duration aloneTimeout = const Duration(seconds: 60),
  }) => GroupCallManager(
    signalRClient: hub,
    apiClient: FakeGroupCallApi(),
    otherCallActive: () => busy,
    peerFactory: (_) async {
      final peer = FakePeer();
      peers.add(peer);
      return peer;
    },
    mediaFactory: (config) async {
      final stream = FakeStream(video: config['video'] != false);
      media.add(stream);
      return stream;
    },
    rendererFactory: FakeRenderer.new,
    ringTimeout: ringTimeout,
    aloneTimeout: aloneTimeout,
  );

  setUp(() {
    hub = FakeGroupCallHub();
    peers = [];
    media = [];
    busy = false;
    manager = build();
  });

  tearDown(() async {
    manager.dispose();
    await hub.events.close();
    await hub.signals.close();
  });

  void event(Map<String, dynamic> e) =>
      hub.events.add({'groupId': _group, 'callId': _call, ...e});

  void signal(String sender, String type, String payload) => hub.signals.add({
    'groupId': _group,
    'callId': _call,
    'senderId': sender,
    'signalType': type,
    'payload': payload,
  });

  Map<String, dynamic> joined(List<String> others, {bool video = false}) => {
    'type': 'joined',
    'video': video,
    'participants': others,
    'maxParticipants': video ? 4 : 6,
  };

  test(
    'the newcomer offers to everybody already in the call, offer before ICE',
    () async {
      expect(await manager.start(_group, video: false), isTrue);
      expect(hub.invocations.first, ['StartGroupCall', _group, false]);
      expect(manager.phase, GroupCallPhase.joining);

      event(joined(['alice', 'bob']));
      await pumpEventQueue();

      expect(manager.phase, GroupCallPhase.active);
      expect(manager.callId, _call);
      expect(peers, hasLength(2));
      expect(peers.every((p) => p.tracks == 1), isTrue, reason: 'audio only');
      expect(hub.sentSignals, [
        'alice:offer',
        'alice:ice-candidate',
        'bob:offer',
        'bob:ice-candidate',
      ]);
      expect(manager.peers.map((p) => p.deviceId), ['alice', 'bob']);
      expect(manager.nameOf('alice'), 'Alice');

      signal('alice', 'answer', 'v=0 answer');
      signal('alice', 'ice-candidate', 'remote|0|0');
      await pumpEventQueue();
      expect(peers.first.remoteType, 'answer');
      expect(peers.first.added, ['remote']);
    },
  );

  test(
    'an existing participant answers an offer and keeps early ICE',
    () async {
      await manager.start(_group, video: false);
      event(joined([]));
      await pumpEventQueue();
      expect(peers, isEmpty, reason: 'alone: nobody to offer to');

      event({
        'type': 'state',
        'participants': ['me', 'alice'],
        'video': false,
        'maxParticipants': 6,
      });
      // ICE may beat the offer's processing; it belongs to the new peer.
      signal('alice', 'ice-candidate', 'early|0|0');
      signal('alice', 'offer', 'v=0 offer');
      await pumpEventQueue();

      expect(peers, hasLength(1));
      expect(peers.single.remoteType, 'offer');
      expect(peers.single.added, ['early']);
      expect(hub.sentSignals, ['alice:answer', 'alice:ice-candidate']);
      expect(manager.ongoingIn(_group)?.participants, ['me', 'alice']);

      // A second offer (alice rejoined after an app restart) replaces the
      // old connection instead of adding another one.
      signal('alice', 'offer', 'v=0 offer');
      await pumpEventQueue();
      expect(peers, hasLength(2));
      expect(peers.first.closed, isTrue);
      expect(manager.peers.single.connection, same(peers.last));
    },
  );

  test('signals of another call or from myself are ignored', () async {
    await manager.start(_group, video: false);
    event(joined([]));
    await pumpEventQueue();
    hub.signals.add({
      'groupId': _group,
      'callId': 'other',
      'senderId': 'alice',
      'signalType': 'offer',
      'payload': 'v=0',
    });
    signal('me', 'offer', 'v=0');
    await pumpEventQueue();
    expect(peers, isEmpty);
  });

  test(
    'a roster change closes the departed peer, removal ends the call',
    () async {
      await manager.start(_group, video: true);
      event(joined(['alice', 'bob'], video: true));
      await pumpEventQueue();
      expect(manager.isVideo, isTrue);
      expect(peers.first.tracks, 2, reason: 'audio + camera');
      expect(manager.localRenderer, isNotNull);

      event({
        'type': 'state',
        'participants': ['alice', 'me'],
        'video': true,
        'maxParticipants': 4,
      });
      await pumpEventQueue();
      expect(peers[1].closed, isTrue, reason: 'bob left');
      expect(peers[0].closed, isFalse);
      expect(manager.peers.map((p) => p.deviceId), ['alice']);

      event({'type': 'ended', 'reason': 'removed'});
      await pumpEventQueue();
      expect(manager.inCall, isFalse);
      expect(manager.phase, GroupCallPhase.ended);
      expect(manager.error, GroupCallError.removed);
      expect(peers[0].closed, isTrue);
      expect(media.single.disposed, isTrue);
      expect(
        media.single.getTracks().every((t) => (t as FakeTrack).stopped),
        isTrue,
      );
      expect(manager.ongoingIn(_group), isNull);

      manager.reset();
      expect(manager.phase, GroupCallPhase.idle);
      expect(manager.error, isNull);
    },
  );

  test('a full call or an ended call cannot be joined', () async {
    hub.rejectWith = 'group_call_full';
    expect(await manager.join(_group, _call), isFalse);
    expect(manager.error, GroupCallError.full);
    expect(manager.inCall, isFalse);

    hub.rejectWith = 'group_call_not_found';
    expect(await manager.join(_group, _call), isFalse);
    expect(manager.error, GroupCallError.ended);
  });

  test('one call at a time across 1:1 and group calls', () async {
    busy = true;
    expect(await manager.start(_group, video: false), isFalse);
    expect(manager.error, GroupCallError.busy);
    expect(hub.invocations, isEmpty);

    // A ring during a 1:1 call is ignored.
    event({'type': 'ring', 'callerId': 'alice', 'video': false});
    await pumpEventQueue();
    expect(manager.incoming, isNull);
  });

  test('a ring is shown, accepted via join, and times out', () {
    fakeAsync((async) {
      final m = build(ringTimeout: const Duration(seconds: 45));
      event({'type': 'ring', 'callerId': 'alice', 'video': true});
      async.flushMicrotasks();
      expect(m.incoming?.callerId, 'alice');
      expect(m.incoming?.video, isTrue);

      async.elapse(const Duration(seconds: 46));
      expect(m.incoming, isNull, reason: 'stopped ringing after 45 s');

      event({'type': 'ring', 'callerId': 'alice', 'video': false});
      async.flushMicrotasks();
      expect(m.incoming, isNull, reason: 'the same call does not ring twice');

      hub.events.add({
        'type': 'ring',
        'groupId': _group,
        'callId': 'c2',
        'callerId': 'bob',
        'video': false,
      });
      async.flushMicrotasks();
      m.acceptIncoming();
      async.flushMicrotasks();
      expect(hub.invocations.last, ['JoinGroupCall', _group, 'c2']);
      expect(m.incoming, isNull);
      m.dispose();
    });
  });

  test('declining only clears the ring', () async {
    event({'type': 'ring', 'callerId': 'alice', 'video': false});
    await pumpEventQueue();
    expect(manager.incoming, isNotNull);
    manager.declineIncoming();
    expect(manager.incoming, isNull);
    expect(hub.invocations, isEmpty);
  });

  test('alone for too long: leaves with nobodyJoined', () {
    fakeAsync((async) {
      final m = build(aloneTimeout: const Duration(seconds: 60));
      m.start(_group, video: false);
      async.flushMicrotasks();
      event(joined([]));
      async.flushMicrotasks();
      expect(m.phase, GroupCallPhase.active);
      async.elapse(const Duration(seconds: 61));
      expect(m.error, GroupCallError.nobodyJoined);
      expect(m.inCall, isFalse);
      expect(hub.invocations.last, ['LeaveGroupCall', _group, _call]);
      m.dispose();
    });
  });

  test(
    'a reconnect refreshes banners and rejoins without new offers',
    () async {
      await manager.start(_group, video: false);
      event(joined(['alice']));
      await pumpEventQueue();
      expect(peers, hasLength(1));
      hub.invocations.clear();

      await manager.onConnected();
      expect(hub.invocations, [
        ['RequestGroupCalls'],
        ['JoinGroupCall', _group, _call],
      ]);
      event({
        ...joined(['alice']),
        'rejoined': true,
      });
      await pumpEventQueue();
      expect(peers, hasLength(1), reason: 'the live connection survived');

      // Back after the grace: the server dropped us, alice closed her side,
      // so the old connection is stale and we offer again.
      await manager.onConnected();
      event(joined(['alice']));
      await pumpEventQueue();
      expect(peers, hasLength(2));
      expect(peers.first.closed, isTrue);
      expect(hub.sentSignals.last, 'alice:ice-candidate');

      // The call ended while we were away.
      hub.rejectWith = 'group_call_not_found';
      await manager.onConnected();
      expect(manager.inCall, isFalse);
      expect(manager.error, GroupCallError.ended);
    },
  );

  test('leave tells the server and releases everything', () async {
    await manager.start(_group, video: false);
    event(joined(['alice']));
    await pumpEventQueue();
    peers.single.onIceConnectionState?.call(
      RTCIceConnectionState.RTCIceConnectionStateConnected,
    );
    expect(manager.peers.single.connected, isTrue);
    manager.toggleMute();
    expect(media.single.audio.single.enabled, isFalse);

    await manager.leave();
    expect(hub.invocations.last, ['LeaveGroupCall', _group, _call]);
    expect(peers.single.closed, isTrue);
    expect(media.single.disposed, isTrue);
    expect(manager.isMuted, isFalse);
  });

  test('ended (empty) clears the banner of a call I am not in', () async {
    event({
      'type': 'state',
      'participants': ['alice'],
      'video': false,
      'maxParticipants': 6,
    });
    await pumpEventQueue();
    expect(manager.ongoingIn('G1'), isNotNull, reason: 'ids are normalized');
    event({'type': 'ended', 'reason': 'empty'});
    await pumpEventQueue();
    expect(manager.ongoingIn(_group), isNull);
  });
}
