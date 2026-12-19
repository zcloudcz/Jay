import 'dart:async';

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
  late List<FakeRenderer> renderers;
  var busy = false;
  String? identity;

  GroupCallManager build({
    Duration ringTimeout = const Duration(seconds: 45),
    Duration aloneTimeout = const Duration(seconds: 60),
  }) => GroupCallManager(
    signalRClient: hub,
    apiClient: FakeGroupCallApi(),
    otherCallActive: () => busy,
    selfIdentity: () => identity,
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
    rendererFactory: () {
      final renderer = FakeRenderer();
      renderers.add(renderer);
      return renderer;
    },
    ringTimeout: ringTimeout,
    aloneTimeout: aloneTimeout,
  );

  setUp(() {
    hub = FakeGroupCallHub();
    peers = [];
    media = [];
    renderers = [];
    busy = false;
    identity = null;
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
    expect(peers.single.disposed, isTrue, reason: 'native resources freed');
    expect(media.single.disposed, isTrue);
    expect(manager.isMuted, isFalse);
  });

  test('every replaced or dropped peer connection is disposed', () async {
    await manager.start(_group, video: false);
    event(joined(['alice']));
    await pumpEventQueue();
    // Alice rejoins: her offer replaces the connection to her.
    signal('alice', 'offer', 'v=0 offer');
    await pumpEventQueue();
    expect(peers, hasLength(2));
    expect(peers.first.disposed, isTrue);
    expect(peers.last.disposed, isFalse);
    // She leaves the roster.
    event({
      'type': 'state',
      'participants': ['me'],
      'video': false,
      'maxParticipants': 6,
    });
    await pumpEventQueue();
    expect(peers.last.closed, isTrue);
    expect(peers.last.disposed, isTrue);
  });

  test(
    'the telephone button on a running VIDEO call joins with the camera off',
    () async {
      await manager.start(_group, video: false);
      event(joined(['alice'], video: true));
      await pumpEventQueue();

      expect(manager.isVideo, isTrue, reason: "the running call's kind wins");
      expect(manager.isCameraOff, isTrue);
      expect(media.single.videoTracks.single.enabled, isFalse);
      expect(media.single.audio.single.enabled, isTrue);
      expect(peers.single.tracks, 2, reason: 'the track is there, disabled');

      // The user switches the camera on: consent.
      manager.toggleCamera();
      expect(media.single.videoTracks.single.enabled, isTrue);
      await manager.leave();

      // Asked for video: the camera is on from the start.
      await manager.start(_group, video: true);
      event(joined(['alice'], video: true));
      await pumpEventQueue();
      expect(manager.isCameraOff, isFalse);
      expect(media.last.videoTracks.single.enabled, isTrue);
    },
  );

  test(
    'mute and camera off pressed while the media are still pending hold',
    () async {
      final gate = Completer<void>();
      manager.dispose();
      manager = GroupCallManager(
        signalRClient: hub,
        apiClient: FakeGroupCallApi(),
        peerFactory: (_) async {
          final peer = FakePeer();
          peers.add(peer);
          return peer;
        },
        // The permission prompt (or TURN) takes its time.
        mediaFactory: (config) async {
          await gate.future;
          final stream = FakeStream(video: config['video'] != false);
          media.add(stream);
          return stream;
        },
        rendererFactory: FakeRenderer.new,
      );
      await manager.start(_group, video: true);
      event(joined(['alice'], video: true));
      await pumpEventQueue();
      expect(manager.phase, GroupCallPhase.active);
      expect(media, isEmpty, reason: 'no track exists yet');

      manager.toggleMute();
      manager.toggleCamera();
      gate.complete();
      await pumpEventQueue();

      expect(manager.isMuted, isTrue);
      expect(manager.isCameraOff, isTrue);
      expect(media.single.audio.single.enabled, isFalse);
      expect(media.single.videoTracks.single.enabled, isFalse);
      expect(peers.single.tracks, 2, reason: 'sent, but disabled');
    },
  );

  test(
    'removed and added back during the call: the banner returns, join works',
    () async {
      event({
        'type': 'state',
        'participants': ['alice'],
        'video': false,
        'maxParticipants': 6,
        'version': 3,
      });
      await pumpEventQueue();
      event({'type': 'ended', 'reason': 'removed', 'version': 3});
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNull);

      // A roster from before the removal that was still on its way.
      event({
        'type': 'state',
        'participants': ['alice', 'bob'],
        'video': false,
        'maxParticipants': 6,
        'version': 2,
      });
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNull);

      // Added back: the server sends the roster of the same call again.
      event({
        'type': 'state',
        'participants': ['alice'],
        'video': false,
        'maxParticipants': 6,
        'version': 3,
      });
      await pumpEventQueue();
      expect(manager.ongoingIn(_group)?.callId, _call);

      expect(await manager.join(_group, _call), isTrue);
      event({
        ...joined(['alice']),
        'version': 4,
      });
      await pumpEventQueue();
      expect(manager.phase, GroupCallPhase.active);
      expect(hub.sentSignals, contains('alice:offer'));

      // A call that really ended still never comes back.
      event({'type': 'ended', 'reason': 'empty', 'version': 5});
      await pumpEventQueue();
      event({
        'type': 'state',
        'participants': ['alice'],
        'video': false,
        'maxParticipants': 6,
        'version': 6,
      });
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNull);
    },
  );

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

  // -- 1.7.0: identities, versions, sync ------------------------------------

  Map<String, dynamic> state(
    List<Object> participants, {
    int? version,
    String callId = _call,
  }) => {
    'type': 'state',
    'groupId': _group,
    'callId': callId,
    'participants': participants,
    'video': false,
    'maxParticipants': 6,
    'version': ?version,
  };

  Map<String, String> device(String id, [String? identityId]) => {
    'deviceId': id,
    'identityId': identityId ?? id,
  };

  test(
    'a state older than the one applied does not close a live peer',
    () async {
      await manager.start(_group, video: false);
      event({...joined([]), 'version': 1});
      await pumpEventQueue();
      // Alice and Bob join at the same moment; the broadcast of the first
      // join arrives AFTER the one of the second.
      event(state(['me', 'alice', 'bob'], version: 3));
      signal('bob', 'offer', 'v=0 offer');
      await pumpEventQueue();
      expect(peers, hasLength(1));
      event(state(['me', 'alice'], version: 2));
      await pumpEventQueue();
      expect(
        peers.single.closed,
        isFalse,
        reason: 'the stale roster lacks bob',
      );
      expect(manager.peers.map((p) => p.deviceId), ['alice', 'bob']);
      expect(manager.ongoingIn(_group)?.version, 3);

      // A newer one does apply.
      event(state(['me', 'alice'], version: 4));
      await pumpEventQueue();
      expect(peers.single.closed, isTrue);
    },
  );

  test(
    'sync replaces the known calls and an ended call never comes back',
    () async {
      event(state(['alice'], version: 1));
      hub.events.add({
        ...state(['bob'], version: 1, callId: 'c2'),
        'groupId': 'g2',
      });
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNotNull);
      expect(manager.ongoingIn('g2'), isNotNull);

      // The phone was offline when c1 ended (or the server restarted): the
      // answer to RequestGroupCalls lists only what still runs.
      hub.events.add({
        'type': 'sync',
        'calls': [
          {
            ...state(['bob', 'carol'], version: 2, callId: 'c2'),
            'groupId': 'g2',
          },
        ],
      });
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNull);
      expect(manager.ongoingIn('g2')?.participants, ['bob', 'carol']);

      hub.events.add({'type': 'sync', 'calls': <Object>[]});
      await pumpEventQueue();
      expect(manager.ongoingIn('g2'), isNull);

      // A state that was still on its way when the call ended.
      event(state(['alice'], version: 1));
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNotNull);
      event({'type': 'ended', 'reason': 'closed', 'version': 2});
      event(state(['alice'], version: 1));
      event({'type': 'ring', 'callerId': 'alice', 'video': false});
      await pumpEventQueue();
      expect(manager.ongoingIn(_group), isNull);
      expect(manager.incoming, isNull);
    },
  );

  test(
    'listed in a call this device is not in: it leaves (no ghost)',
    () async {
      // A leave that never reached the server, an app restart or a page
      // reload during a call: the server still lists this device.
      event(state(['alice', 'me'], version: 5));
      await pumpEventQueue();
      expect(hub.invocations, [
        ['LeaveGroupCall', _group, _call],
      ]);

      hub.invocations.clear();
      hub.events.add({
        'type': 'sync',
        'calls': [
          state(['me'], version: 6, callId: 'c9'),
        ],
      });
      await pumpEventQueue();
      expect(hub.invocations, [
        ['LeaveGroupCall', _group, 'c9'],
      ]);

      // In the call (or joining it) the same roster is simply mine.
      hub.invocations.clear();
      await manager.start(_group, video: false);
      hub.events.add({...joined([]), 'groupId': _group, 'callId': 'c10'});
      hub.events.add(state(['me'], version: 1, callId: 'c10'));
      await pumpEventQueue();
      expect(hub.invocations.map((i) => i.first), ['StartGroupCall']);
    },
  );

  test(
    'a voice call gets a renderer per peer (web plays audio through it)',
    () async {
      await manager.start(_group, video: false);
      event(joined(['alice', 'bob']));
      await pumpEventQueue();
      expect(renderers, hasLength(2));
      expect(manager.localRenderer, isNull, reason: 'own voice is not played');
      final remote = FakeStream();
      peers.first.onTrack!(
        RTCTrackEvent(streams: [remote], track: remote.audio.first),
      );
      expect(renderers.first.srcObject, same(remote));
      expect(manager.peers.first.hasVideo, isFalse);
    },
  );

  test(
    'my identity answered on another device: the ring stops, no Join',
    () async {
      // This device is the web companion of identity "phone".
      identity = 'phone';
      event({
        'type': 'ring',
        'callerId': 'alice-web',
        'callerIdentityId': 'alice',
        'video': false,
      });
      await pumpEventQueue();
      expect(manager.incoming, isNotNull);
      expect(
        manager.nameOf('alice-web'),
        'Alice',
        reason: 'the caller is a web companion; the name is its identity',
      );
      expect(manager.identityOf('alice-web'), 'alice');
      expect(manager.joinedElsewhere(_group), isFalse);

      // Somebody else joining keeps it ringing.
      event(state([device('alice-web', 'alice'), device('bob')], version: 2));
      await pumpEventQueue();
      expect(manager.incoming, isNotNull);

      // The phone of the same person answers.
      event(
        state([
          device('alice-web', 'alice'),
          device('bob'),
          device('phone'),
        ], version: 3),
      );
      await pumpEventQueue();
      expect(manager.incoming, isNull);
      expect(manager.joinedElsewhere(_group), isTrue);
      expect(manager.isMine('phone'), isTrue);
      expect(manager.isMine('bob'), isFalse);
      expect(
        hub.invocations,
        isEmpty,
        reason: 'the phone is not a ghost of mine',
      );

      // A ring that arrives after that state does not start ringing again.
      hub.events.add({
        'type': 'ring',
        'groupId': _group,
        'callId': _call,
        'callerId': 'alice-web',
        'video': false,
      });
      await pumpEventQueue();
      expect(manager.incoming, isNull);
    },
  );

  test('names belong to the identity, tiles to the device', () async {
    await manager.start(_group, video: false);
    event({
      ...joined([]),
      'participants': [device('alice-web', 'alice'), device('bob')],
    });
    await pumpEventQueue();
    expect(manager.peers.map((p) => p.deviceId), ['alice-web', 'bob']);
    expect(manager.nameOf('alice-web'), 'Alice');
    expect(manager.nameOf('bob'), 'Bob');
    expect(hub.sentSignals.where((s) => s.endsWith(':offer')), [
      'alice-web:offer',
      'bob:offer',
    ]);
  });

  test('the new refusals map to their own errors', () async {
    hub.rejectWith = 'group_call_elsewhere';
    expect(await manager.start(_group, video: false), isFalse);
    expect(manager.error, GroupCallError.elsewhere);
    hub.rejectWith = 'channel_archived';
    expect(await manager.start(_group, video: false), isFalse);
    expect(manager.error, GroupCallError.archived);
    hub.rejectWith = 'not_a_group_member';
    expect(await manager.join(_group, _call), isFalse);
    expect(manager.error, GroupCallError.removed);
  });

  test('a start above the ring limit says that nobody was rung', () async {
    await manager.start(_group, video: false);
    event({...joined([]), 'rang': false});
    await pumpEventQueue();
    expect(manager.nobodyRung, isTrue);
  });
}
