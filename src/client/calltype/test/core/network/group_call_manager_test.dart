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

  /// Every media request, as `audio+video`, `audio` or `video`.
  late List<String> requests;

  /// Refuses a request of that kind (no webcam, permission denied).
  bool Function(String kind)? refuseMedia;

  GroupCallManager build({
    Duration ringTimeout = const Duration(seconds: 45),
    Duration aloneTimeout = const Duration(seconds: 60),
    Duration pairTimeout = const Duration(seconds: 10),
    Future<void> Function()? mediaGate,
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
      final audio = config['audio'] != false, video = config['video'] != false;
      final kind = [if (audio) 'audio', if (video) 'video'].join('+');
      requests.add(kind);
      await mediaGate?.call();
      if (refuseMedia?.call(kind) ?? false) throw StateError('NotFoundError');
      final stream = FakeStream(video: video, audio: audio);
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
    pairTimeout: pairTimeout,
  );

  setUp(() {
    hub = FakeGroupCallHub();
    peers = [];
    media = [];
    renderers = [];
    requests = [];
    refuseMedia = null;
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

  test('alone with the permission prompt unanswered: the call still ends', () {
    fakeAsync((async) {
      // The browser asks for the microphone and nobody answers.
      final prompt = Completer<void>();
      final m = build(mediaGate: () => prompt.future);
      m.start(_group, video: false);
      async.flushMicrotasks();
      event(joined([]));
      async.flushMicrotasks();
      expect(m.phase, GroupCallPhase.active);
      expect(media, isEmpty);
      async.elapse(const Duration(seconds: 61));
      expect(m.error, GroupCallError.nobodyJoined);
      expect(m.inCall, isFalse);
      expect(hub.invocations.last, ['LeaveGroupCall', _group, _call]);
      // Allowed after all: the late tracks are stopped, not kept.
      prompt.complete();
      async.flushMicrotasks();
      expect(media.single.disposed, isTrue);
      m.dispose();
    });
  });

  test('a drop closes that one pair at once and repairs nothing', () {
    fakeAsync((async) {
      final m = build();
      m.start(_group, video: false);
      async.flushMicrotasks();
      event(joined(['alice', 'zed']));
      async.flushMicrotasks();
      for (final peer in peers) {
        peer.onIceConnectionState!(
          RTCIceConnectionState.RTCIceConnectionStateConnected,
        );
      }
      hub.invocations.clear();

      // This person blocked zed (maybe on another device of theirs).
      event({'type': 'drop', 'deviceId': 'ZED'});
      async.flushMicrotasks();
      expect(peers.last.closed && peers.last.disposed, isTrue);
      expect(peers.first.closed, isFalse, reason: 'the rest of the mesh stays');
      expect(m.inCall, isTrue);
      expect(m.peers.map((p) => p.deviceId), ['alice', 'zed']);
      expect(m.peers.last.failed, isTrue);
      expect(m.peers.last.connection, isNull);

      async.elapse(const Duration(minutes: 2));
      expect(hub.sentSignals, isEmpty, reason: 'no offer to a cut pair');
      expect(m.peers.last.failed, isTrue);

      // A drop of another call is not ours.
      event({'type': 'drop', 'callId': 'other', 'deviceId': 'alice'});
      async.flushMicrotasks();
      expect(peers.first.closed, isFalse);
      event({'type': 'ended', 'reason': 'empty'});
      async.flushMicrotasks();
      m.dispose();
    });
  });

  test('roster, signals and the end are not held up by an open permission '
      'prompt', () {
    fakeAsync((async) {
      final prompt = Completer<void>();
      final m = build(mediaGate: () => prompt.future);
      m.start(_group, video: false);
      async.flushMicrotasks();
      event(joined([]));
      async.flushMicrotasks();
      expect(media, isEmpty, reason: 'the prompt is open');

      // Somebody joins while the starter still looks at the prompt: the
      // roster is applied, so the starter is not "alone" after a minute.
      event({
        'type': 'state',
        'version': 2,
        'participants': ['me', 'alice'],
      });
      signal('alice', 'offer', 'sdp');
      async.flushMicrotasks();
      expect(m.peers.map((p) => p.deviceId), ['alice']);
      expect(peers, isEmpty, reason: 'her offer waits for the microphone');
      async.elapse(const Duration(seconds: 61));
      expect(m.inCall, isTrue);
      expect(m.error, isNull);

      // Allowed: her offer is answered, in order.
      prompt.complete();
      async.flushMicrotasks();
      expect(media, hasLength(1));
      expect(hub.sentSignals.first, 'alice:answer');
      event({'type': 'ended', 'reason': 'empty'});
      async.flushMicrotasks();
      m.dispose();
    });
  });

  test(
    'removed while the permission prompt is open: the entry is abandoned',
    () {
      fakeAsync((async) {
        final prompt = Completer<void>();
        final m = build(mediaGate: () => prompt.future);
        m.join(_group, _call);
        async.flushMicrotasks();
        event(joined(['alice']));
        async.flushMicrotasks();
        expect(m.phase, GroupCallPhase.active);

        event({'type': 'ended', 'reason': 'removed', 'version': 3});
        async.flushMicrotasks();
        expect(m.inCall, isFalse);
        expect(m.error, GroupCallError.removed);

        prompt.complete();
        async.flushMicrotasks();
        expect(media.single.disposed, isTrue, reason: 'no microphone kept');
        expect(peers, isEmpty);
        expect(hub.sentSignals, isEmpty);
        m.dispose();
      });
    },
  );

  test('moved to another tab: this one stops its media without leaving, and '
      'a rejoin does not offer to a cut pair', () async {
    await manager.start(_group, video: false);
    event(joined(['alice', 'zed']));
    await pumpEventQueue();
    for (final peer in peers) {
      peer.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
    }
    // A block replayed by the server after a reconnect, then the rejoin.
    event({'type': 'drop', 'deviceId': 'zed'});
    await pumpEventQueue();
    hub.invocations.clear();
    event({
      ...joined(['alice', 'zed']),
      'rejoined': true,
    });
    await pumpEventQueue();
    expect(hub.sentSignals, isEmpty, reason: 'alice survived, zed is cut');
    expect(manager.peers.last.failed, isTrue);

    // The call button was pressed in another tab of this device.
    event({'type': 'ended', 'reason': 'moved', 'version': 3});
    await pumpEventQueue();
    expect(manager.inCall, isFalse);
    expect(manager.error, GroupCallError.elsewhere);
    expect(media.single.disposed, isTrue);
    expect(peers.every((p) => p.closed), isTrue);
    expect(hub.invocations, isEmpty, reason: 'the seat is not given up');

    // The call is not over: its roster still shows the banner.
    event({
      'type': 'state',
      'version': 3,
      'participants': ['me', 'alice', 'zed'],
    });
    await pumpEventQueue();
    expect(manager.ongoingIn(_group), isNotNull);
    expect(manager.joinedElsewhere(_group), isTrue);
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
      peers.single.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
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
    'the telephone button on a running VIDEO call joins by voice, the camera '
    'is opened only on request',
    () async {
      // A desktop without a webcam (or a denied camera permission): any
      // request that includes the camera fails as a whole.
      refuseMedia = (kind) => kind.contains('video');
      await manager.start(_group, video: false);
      event(joined(['alice'], video: true));
      await pumpEventQueue();

      expect(manager.isVideo, isTrue, reason: "the running call's kind wins");
      expect(manager.phase, GroupCallPhase.active);
      expect(manager.error, isNull);
      expect(manager.isCameraOff, isTrue);
      expect(requests, ['audio'], reason: 'the camera is not even asked for');
      expect(media.single.audio.single.enabled, isTrue);
      expect(peers.single.tracks, 1);
      expect(manager.localRenderer, isNull);
      // Nothing to send, but the others' cameras are asked for.
      expect(peers.single.receiveOnly, ['RTCRtpMediaTypeVideo:RecvOnly']);

      // The switch, with no camera to open: the call goes on by voice.
      manager.toggleCamera();
      await pumpEventQueue();
      expect(requests, ['audio', 'video']);
      expect(manager.isCameraOff, isTrue);
      expect(manager.cameraUnavailable, isTrue);
      expect(manager.phase, GroupCallPhase.active);
      expect(peers, hasLength(1), reason: 'nothing to renegotiate');

      // A camera was plugged in: the user switches it on, consent.
      refuseMedia = null;
      manager.toggleCamera();
      await pumpEventQueue();
      expect(manager.isCameraOff, isFalse);
      expect(manager.cameraUnavailable, isFalse);
      expect(media.last.videoTracks.single.enabled, isTrue);
      expect(manager.localRenderer?.srcObject, same(media.last));
      // Every pair gets the track through a fresh offer.
      expect(peers, hasLength(2));
      expect(peers.first.closed, isTrue);
      expect(peers.last.tracks, 2, reason: 'microphone + camera');
      expect(peers.last.receiveOnly, isEmpty, reason: 'the track negotiates');
      expect(hub.sentSignals.where((s) => s == 'alice:offer'), hasLength(2));

      // Off again only disables the track, on again asks for nothing new.
      manager.toggleCamera();
      expect(media.last.videoTracks.single.enabled, isFalse);
      manager.toggleCamera();
      await pumpEventQueue();
      expect(requests, hasLength(3));
      expect(peers, hasLength(2));

      await manager.leave();
      expect(media.every((m) => m.disposed), isTrue);
      expect(
        media
            .expand((m) => m.getTracks())
            .every((t) => (t as FakeTrack).stopped),
        isTrue,
      );

      // Asked for video: the camera is on from the start, one request.
      requests.clear();
      await manager.start(_group, video: true);
      event(joined(['alice'], video: true));
      await pumpEventQueue();
      expect(requests, ['audio+video']);
      expect(manager.isCameraOff, isFalse);
      expect(media.last.videoTracks.single.enabled, isTrue);
      expect(peers.last.receiveOnly, isEmpty);

      // A voice call negotiates no video at all.
      await manager.leave();
      await manager.start(_group, video: false);
      event(joined(['alice']));
      await pumpEventQueue();
      expect(peers.last.receiveOnly, isEmpty);
    },
  );

  test('the camera switched on while the microphone prompt is open is opened '
      'after it', () async {
    final gate = Completer<void>();
    manager.dispose();
    manager = build(mediaGate: () => gate.future);
    await manager.start(_group, video: false);
    event(joined(['alice'], video: true));
    await pumpEventQueue();
    expect(requests, ['audio']);
    manager.toggleCamera();
    gate.complete();
    await pumpEventQueue();
    expect(requests, ['audio', 'video']);
    expect(manager.isCameraOff, isFalse);
    expect(peers.last.tracks, 2);
  });

  test(
    'leaving with the permission prompt unanswered frees the event queue',
    () async {
      final gate = Completer<void>();
      manager.dispose();
      manager = build(mediaGate: () => gate.future);
      await manager.start(_group, video: true);
      event(joined(['alice'], video: true));
      await pumpEventQueue();
      expect(manager.phase, GroupCallPhase.active);
      expect(media, isEmpty, reason: 'the prompt is open');

      await manager.leave();
      await pumpEventQueue();
      expect(manager.inCall, isFalse);
      expect(manager.error, isNull);

      // Events are handled again: a ring of another group, a new banner.
      hub.events.add({
        'type': 'ring',
        'groupId': 'g2',
        'callId': 'c2',
        'callerId': 'bob',
        'video': false,
      });
      await pumpEventQueue();
      expect(manager.incoming?.groupId, 'g2');

      // The user answers the old prompt at last: nothing stays open.
      gate.complete();
      await pumpEventQueue();
      expect(media.single.disposed, isTrue);
      expect(
        media.single.getTracks().every((t) => (t as FakeTrack).stopped),
        isTrue,
      );
      expect(peers, isEmpty);
    },
  );

  test(
    'a rejoin offers again to every pair that was not connected yet',
    () async {
      await manager.start(_group, video: false);
      event(joined(['alice', 'bob']));
      await pumpEventQueue();
      // Alice answered and connected; Bob's answer was lost with the
      // SignalR connection.
      signal('alice', 'answer', 'v=0 answer');
      await pumpEventQueue();
      peers[0].onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      hub.invocations.clear();

      await manager.onConnected();
      event({
        ...joined(['alice', 'bob']),
        'rejoined': true,
      });
      await pumpEventQueue();
      expect(hub.sentSignals, ['bob:offer', 'bob:ice-candidate']);
      expect(peers, hasLength(3));
      expect(peers[0].closed, isFalse, reason: 'the live pair is kept');
      expect(peers[1].closed, isTrue);
    },
  );

  test('a pair that does not connect is offered again by the lower id', () {
    fakeAsync((async) {
      // Real-time free: the timeout is fake time.
      final m = build(pairTimeout: const Duration(seconds: 10));
      m.start(_group, video: false);
      async.flushMicrotasks();
      // "alice" sorts before "me", "zed" after: this device repairs only
      // its pair with zed, alice repairs hers with us.
      event(joined(['alice', 'zed']));
      async.flushMicrotasks();
      expect(hub.sentSignals.where((s) => s.endsWith(':offer')), [
        'alice:offer',
        'zed:offer',
      ]);
      // Crossed offers: zed offered at the same moment, both sides now
      // answer and nobody is answered.
      signal('zed', 'offer', 'v=0 offer');
      async.flushMicrotasks();
      hub.invocations.clear();

      async.elapse(const Duration(seconds: 11));
      expect(hub.sentSignals.where((s) => s.endsWith(':offer')), ['zed:offer']);
      final repaired = peers.last;
      expect(m.peers.last.connection, same(repaired));

      // It connects: no further offer.
      signal('zed', 'answer', 'v=0 answer');
      async.flushMicrotasks();
      repaired.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      hub.invocations.clear();
      async.elapse(const Duration(seconds: 60));
      expect(hub.sentSignals, isEmpty);

      // ICE fails later: three more offers, then the tile says failed.
      repaired.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateFailed,
      );
      async.elapse(const Duration(seconds: 120));
      expect(hub.sentSignals.where((s) => s.endsWith(':offer')), [
        'zed:offer',
        'zed:offer',
        'zed:offer',
      ]);
      expect(m.peers.last.failed, isTrue);
      // The pair with alice never connected either. Her side repairs (no
      // offer from here), but this side gives up after the same rounds:
      // signals dropped without a word must not leave "connecting" forever.
      expect(m.peers.first.failed, isTrue);
      expect(hub.sentSignals, isNot(contains('alice:offer')));
      // Her offer arriving after all still connects the pair.
      signal('alice', 'offer', 'v=0 offer');
      async.flushMicrotasks();
      peers.last.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      expect(m.peers.first.failed, isFalse);
      expect(m.peers.first.connected, isTrue);

      // Somebody new whose offer never arrives (zoe sorts after me).
      hub.invocations.clear();
      event({
        'type': 'state',
        'participants': ['alice', 'zed', 'me', 'zoe'],
        'video': false,
        'maxParticipants': 6,
      });
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 11));
      expect(hub.sentSignals.where((s) => s.endsWith(':offer')), ['zoe:offer']);
      m.dispose();
    });
  });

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
      // It may also be this device in another browser tab (the server
      // ignores the leave then): no Join is offered here either way.
      expect(manager.joinedElsewhere(_group), isTrue);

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
      expect(manager.joinedElsewhere(_group), isFalse);
    },
  );

  test('a ring and an entry report their group (conversation row)', () async {
    final seen = <String>[];
    manager.groupSeen = seen.add;
    hub.events.add({
      'type': 'ring',
      'groupId': 'G2',
      'callId': 'c2',
      'callerId': 'bob',
      'video': false,
    });
    await pumpEventQueue();
    expect(seen, ['g2']);
    manager.declineIncoming();
    await manager.start(_group, video: false);
    expect(seen, ['g2', _group]);
  });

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

  test('a call first heard of through a roster reports its group once (a new '
      'member of a group without messages has no conversation row)', () async {
    final seen = <String>[];
    manager.groupSeen = seen.add;
    // Added to the group while the call runs: no ring, only the roster.
    event({
      'type': 'state',
      'version': 2,
      'participants': ['alice', 'bob'],
    });
    await pumpEventQueue();
    expect(seen, [_group]);
    expect(manager.ongoingIn(_group), isNotNull);
    // Later rosters of the same call ask nothing again.
    event({
      'type': 'state',
      'version': 3,
      'participants': ['alice', 'bob', 'zed'],
    });
    await pumpEventQueue();
    expect(seen, [_group]);

    // App start or reconnect: the known call is not reported again, a call
    // in a group this device never saw is.
    hub.events.add({
      'type': 'sync',
      'calls': [
        {
          'groupId': _group,
          'callId': _call,
          'version': 3,
          'participants': ['alice', 'bob', 'zed'],
        },
        {
          'groupId': 'G7',
          'callId': 'c7',
          'version': 1,
          'participants': ['alice'],
        },
      ],
    });
    await pumpEventQueue();
    expect(seen, [_group, 'g7']);

    // A NEW call in the same group is a new discovery (the row may have
    // been deleted with the chat meanwhile).
    event({'type': 'ended', 'reason': 'empty', 'version': 4});
    hub.events.add({
      'type': 'state',
      'groupId': _group,
      'callId': 'c9',
      'version': 1,
      'participants': ['alice'],
    });
    await pumpEventQueue();
    expect(seen, [_group, 'g7', _group]);
  });

  test('a failing group callback does not lose the roster', () async {
    manager.groupSeen = (_) => throw StateError('no database');
    event({
      'type': 'state',
      'version': 2,
      'participants': ['alice'],
    });
    await pumpEventQueue();
    expect(manager.ongoingIn(_group), isNotNull);
  });

  test('another tab entered a call of another group: this tab stops its '
      'media and shows that it left, the call stays joinable', () async {
    await manager.start(_group, video: true);
    event(joined(['alice'], video: true));
    await pumpEventQueue();
    expect(manager.inCall, isTrue);
    expect(media, isNotEmpty);
    hub.invocations.clear();

    // To this connection only; the others just get a roster without me.
    event({'type': 'ended', 'reason': 'switched', 'version': 3});
    event({
      'type': 'state',
      'version': 3,
      'participants': ['alice'],
    });
    await pumpEventQueue();
    expect(manager.inCall, isFalse);
    expect(manager.phase, GroupCallPhase.ended);
    expect(manager.error, GroupCallError.switched);
    expect(
      media.every((m) => m.disposed),
      isTrue,
      reason: 'no live microphone',
    );
    expect(peers, isNotEmpty);
    expect(peers.every((p) => p.closed), isTrue);
    expect(hub.invocations, isEmpty, reason: 'the seat is already gone');
    // The call itself is not over.
    expect(manager.ongoingIn(_group), isNotNull);
    expect(manager.joinedElsewhere(_group), isFalse);

    // A reconnect must not take the seat back from the other tab.
    await manager.onConnected();
    expect(hub.invocations.where((i) => i.first == 'JoinGroupCall'), isEmpty);
  });

  test('switched of another call than mine changes nothing', () async {
    await manager.start(_group, video: false);
    event(joined(['alice']));
    await pumpEventQueue();
    hub.events.add({
      'type': 'ended',
      'groupId': 'g2',
      'callId': 'c2',
      'reason': 'switched',
      'version': 3,
    });
    await pumpEventQueue();
    expect(manager.inCall, isTrue);
    expect(manager.error, isNull);
  });
}
