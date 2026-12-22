// 1:1 call phases and local failures (spec
// 2026-12-21-call-ring-fix-and-bug-report, D1-D4). Each test failed on
// 1.8.1: one 45 s clock from the tap, silent local ends, one bad ICE
// candidate ending the call.

import 'dart:async';

import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../helpers/fake_calls.dart';

const call = '11223344-5566-4788-9900-aabbccddeeff';
const other = '99887766-5544-4788-9900-aabbccddeeff';

void main() {
  test('the ring window starts when the offer leaves: a caller whose '
      'microphone prompt took 41 s still rings the callee for 60 s', () {
    fakeAsync((async) {
      final media = Completer<MediaStream>();
      final signal = CallTestSignal(online: true);
      final caller = testCallManager(signal, mediaFactory: (_) => media.future);
      unawaited(caller.startCall('callee'));
      async.elapse(const Duration(seconds: 41));
      expect(caller.state, CallState.connecting, reason: 'still preparing');
      expect(signal.sent, isEmpty);

      media.complete(CallTestMedia());
      async.flushMicrotasks();
      expect(signal.sent.first, startsWith('offer'));
      // 1.8.1 hung up here, 4 s after the callee started to ring.
      async.elapse(const Duration(seconds: 5));
      expect(caller.state, CallState.ringing);
      async.elapse(const Duration(seconds: 54));
      expect(caller.state, CallState.ringing, reason: 'offer + 59 s');
      async.elapse(const Duration(seconds: 2));
      expect(caller.state, CallState.ended);
      expect(caller.error, CallError.noAnswer);
      expect(signal.sent.where((s) => s.startsWith('hangup')), hasLength(1));
      caller.dispose();
    });
  });

  test('mute and camera off pressed while the media is still being '
      'acquired: the tracks that arrive are disabled before they are sent', () {
    fakeAsync((async) {
      final media = Completer<MediaStream>();
      final signal = CallTestSignal(online: true);
      final peers = <_RecordingPeer>[];
      final caller = WebRTCManager(
        signalRClient: signal,
        apiClient: CallTestApi(),
        myDeviceId: 'me',
        peerFactory: (_) async {
          final peer = _RecordingPeer();
          peers.add(peer);
          return peer;
        },
        rendererFactory: CallTestRenderer.new,
        mediaFactory: (_) => media.future,
      );
      unawaited(caller.startCall('callee', video: true));
      // The Bluetooth prompt or the microphone permission is still open.
      async.elapse(const Duration(seconds: 10));
      expect(caller.state, CallState.connecting);
      caller.toggleMute();
      caller.toggleCamera();
      expect(caller.isMuted, isTrue);
      expect(caller.isCameraOff, isTrue);

      final stream = _VideoMedia();
      media.complete(stream);
      async.flushMicrotasks();
      expect(signal.sent.first, startsWith('offer'));
      // 1.8.1 sent a live microphone while the screen said muted.
      expect(peers.single.enabledWhenAdded, [false, false]);
      expect(stream.audio.single.enabled, isFalse);
      expect(stream.video.single.enabled, isFalse);

      // The switches still work on the published tracks.
      caller.toggleMute();
      expect(stream.audio.single.enabled, isTrue);
      expect(stream.video.single.enabled, isFalse);
      caller.dispose();
    });
  });

  test('a toggle pressed while the tracks are being added reaches the '
      'published stream', () {
    fakeAsync((async) {
      final signal = CallTestSignal(online: true);
      final stream = _VideoMedia();
      final gate = Completer<void>();
      final caller = WebRTCManager(
        signalRClient: signal,
        apiClient: CallTestApi(),
        myDeviceId: 'me',
        peerFactory: (_) async => _RecordingPeer(gate: gate.future),
        rendererFactory: CallTestRenderer.new,
        mediaFactory: (_) async => stream,
      );
      unawaited(caller.startCall('callee', video: true));
      async.flushMicrotasks();
      expect(signal.sent, isEmpty, reason: 'addTrack still pending');
      caller.toggleMute();
      gate.complete();
      async.flushMicrotasks();
      expect(signal.sent.first, startsWith('offer'));
      expect(stream.audio.single.enabled, isFalse);
      expect(stream.video.single.enabled, isTrue);
      caller.dispose();
    });
  });

  test('a caller stuck in setup gives up after 60 s without an offer', () {
    fakeAsync((async) {
      final signal = CallTestSignal(online: true);
      final caller = testCallManager(
        signal,
        mediaFactory: (_) => Completer<MediaStream>().future,
      );
      Object? thrown;
      unawaited(
        caller.startCall('callee').catchError((Object e) => thrown = e),
      );
      async.elapse(const Duration(seconds: 61));
      expect(caller.state, CallState.ended);
      expect(caller.error, CallError.cannotStart);
      expect(signal.sent.where((s) => s.startsWith('offer')), isEmpty);
      expect(thrown, isNull);
      caller.dispose();
    });
  });

  test('an answer near the end of the ring is not cut by the ring clock; '
      'the connect watchdog ends a call that never connects', () {
    fakeAsync((async) {
      final signal = CallTestSignal(online: true);
      final peers = <CallTestPeer>[];
      final caller = testCallManager(signal, peers: peers);
      unawaited(caller.startCall('callee'));
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 58));
      signal.deliver('callee', 'answer', caller.callId!);
      async.flushMicrotasks();
      expect(caller.state, CallState.connecting);
      // 1.8.1: "no answer" fired here although the callee had answered.
      async.elapse(const Duration(seconds: 10));
      expect(caller.state, CallState.connecting);
      peers.single.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      async.elapse(const Duration(minutes: 5));
      expect(caller.state, CallState.connected, reason: 'no timer left');
      caller.dispose();
    });

    fakeAsync((async) {
      final signal = CallTestSignal(online: true);
      final caller = testCallManager(signal);
      unawaited(caller.startCall('callee'));
      async.flushMicrotasks();
      signal.deliver('callee', 'answer', caller.callId!);
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 46));
      expect(caller.state, CallState.ended);
      expect(caller.error, CallError.connectionFailed);
      expect(signal.sent.last, 'hangup');
      caller.dispose();
    });
  });

  test('the callee rings 60 s from the offer; its timeout is a plain '
      'hangup, not "declined"; an accept stops the ring clock', () {
    fakeAsync((async) {
      final signal = CallTestSignal(online: true);
      final callee = testCallManager(signal);
      signal.deliver('caller', 'offer', call);
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 59));
      expect(callee.isIncoming, isTrue);
      async.elapse(const Duration(seconds: 2));
      expect(callee.state, CallState.ended);
      expect(signal.sent, ['hangup'], reason: 'nobody declined');
      callee.dispose();
    });

    fakeAsync((async) {
      final signal = CallTestSignal(online: true);
      final peers = <CallTestPeer>[];
      final callee = testCallManager(signal, peers: peers);
      signal.deliver('caller', 'offer', call);
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 58));
      unawaited(callee.acceptCall());
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 10));
      expect(callee.state, CallState.connecting);
      expect(signal.sent.where((s) => s.startsWith('hangup')), isEmpty);
      peers.single.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      async.elapse(const Duration(minutes: 2));
      expect(callee.state, CallState.connected);
      callee.dispose();
    });
  });

  test('a declined call still says "declined"', () async {
    final signal = CallTestSignal(online: true);
    final callee = testCallManager(signal);
    signal.deliver('caller', 'offer', call);
    await pumpEventQueue();
    await callee.endCall();
    expect(signal.sent, ['hangup declined']);
    callee.dispose();
  });

  test('ICE failure tells the peer and releases the peer connection', () async {
    final signal = CallTestSignal(online: true);
    final peers = <CallTestPeer>[];
    final caller = testCallManager(signal, peers: peers);
    await caller.startCall('callee');
    signal.deliver('callee', 'answer', caller.callId!);
    await pumpEventQueue();
    peers.single.onIceConnectionState!(
      RTCIceConnectionState.RTCIceConnectionStateFailed,
    );
    await pumpEventQueue();
    expect(caller.state, CallState.ended);
    expect(caller.error, CallError.connectionFailed);
    expect(signal.sent.last, 'hangup', reason: '1.8.1 ended silently');
    expect(peers.single.closed, isTrue);
    caller.dispose();
  });

  test('a failing signal handler tells the peer', () async {
    final signal = CallTestSignal(online: true);
    final peers = <CallTestPeer>[];
    final caller = WebRTCManager(
      signalRClient: signal,
      apiClient: CallTestApi(),
      myDeviceId: 'me',
      peerFactory: (_) async {
        final peer = _BadAnswerPeer();
        peers.add(peer);
        return peer;
      },
      rendererFactory: CallTestRenderer.new,
      mediaFactory: (_) async => CallTestMedia(),
    );
    await caller.startCall('callee');
    signal.deliver('callee', 'answer', caller.callId!);
    await pumpEventQueue();
    expect(caller.state, CallState.ended);
    expect(caller.error, CallError.connectionFailed);
    expect(signal.sent.last, 'hangup');
    expect(peers.single.closed, isTrue);
    caller.dispose();
  });

  test('disposing the manager during a call hangs up', () async {
    final signal = CallTestSignal(online: true);
    final caller = testCallManager(signal);
    await caller.startCall('callee');
    caller.dispose();
    await pumpEventQueue();
    expect(signal.sent.last, 'hangup');
  });

  test('an offer whose send failed after it may have been relayed is '
      'followed by a hangup', () async {
    final signal = CallTestSignal(online: true)..failSendOf = 'offer';
    final caller = testCallManager(signal);
    await expectLater(caller.startCall('callee'), throwsStateError);
    expect(caller.error, CallError.cannotStart);
    expect(signal.sent, ['hangup']);
    caller.dispose();
  });

  test('a business call hangs up through the business method, and a busy '
      'reply carries the scope of the offer it answers', () async {
    final signal = CallTestSignal(online: true);
    final caller = testCallManager(signal);
    await caller.startCall('callee', businessGroupId: 'group-1');
    // A second, anonymous caller while busy.
    signal.deliver('third', 'offer', other);
    await pumpEventQueue();
    expect(signal.sent.last, 'hangup busy');
    expect(signal.scopes.last, isNull, reason: 'not the running call\'s scope');
    await caller.endCall();
    expect(signal.sent.last, 'hangup');
    expect(signal.scopes.last, 'group-1', reason: '1.8.1 sent null here');
    caller.dispose();
  });

  test('a failing busy reply does not end the running call', () async {
    final signal = CallTestSignal(online: true);
    final caller = testCallManager(signal);
    await caller.startCall('callee');
    signal.failSendOf = 'hangup';
    signal.deliver('third', 'offer', other);
    await pumpEventQueue();
    expect(caller.state, CallState.ringing);
    expect(caller.error, isNull);
    signal.failSendOf = null;
    await caller.endCall();
    caller.dispose();
  });

  test('a rejected or empty ICE candidate does not end the call, early or '
      'live', () async {
    final signal = CallTestSignal(online: true);
    final peers = <CallTestPeer>[];
    final callee = testCallManager(signal, peers: peers);
    signal.deliver('caller', 'offer', call);
    // Early candidates, before the accept.
    signal.deliver('caller', 'ice-candidate', call, 'bad-early|0|0');
    signal.deliver('caller', 'ice-candidate', call, 'good-early|0|0');
    signal.deliver('caller', 'ice-candidate', call, '|0|0');
    await pumpEventQueue();
    await callee.acceptCall();
    peers.single.rejectCandidates = 'bad';
    // (the early flush ran inside acceptCall with the default peer; a second
    // round checks the live path)
    signal.deliver('caller', 'ice-candidate', call, 'bad-live|0|0');
    signal.deliver('caller', 'ice-candidate', call, 'good-live|0|0');
    signal.deliver('caller', 'ice-candidate', call, '|0|0');
    await pumpEventQueue();
    expect(callee.state, CallState.connecting);
    expect(callee.error, isNull);
    expect(peers.single.candidates, contains('good-live'));
    expect(peers.single.candidates, isNot(contains('')));
    expect(signal.sent.where((s) => s.startsWith('hangup')), isEmpty);
    await callee.endCall();
    callee.dispose();
  });

  test(
    'early candidates: one the peer refuses does not stop the accept',
    () async {
      final signal = CallTestSignal(online: true);
      final callee = WebRTCManager(
        signalRClient: signal,
        apiClient: CallTestApi(),
        myDeviceId: 'me',
        peerFactory: (_) async => CallTestPeer()..rejectCandidates = 'bad',
        rendererFactory: CallTestRenderer.new,
        mediaFactory: (_) async => CallTestMedia(),
      );
      signal.deliver('caller', 'offer', call);
      signal.deliver('caller', 'ice-candidate', call, 'bad-early|0|0');
      signal.deliver('caller', 'ice-candidate', call, 'good-early|0|0');
      await pumpEventQueue();
      await callee.acceptCall();
      expect(callee.state, CallState.connecting);
      expect(signal.sent, contains(startsWith('answer')));
      await callee.endCall();
      callee.dispose();
    },
  );
}

class _VideoMedia extends CallTestMedia {
  final video = [CallTestTrack()];
  @override
  List<MediaStreamTrack> getTracks() => [...audio, ...video];
  @override
  List<MediaStreamTrack> getVideoTracks() => video;
}

/// Records whether each track was enabled at the moment it was handed to
/// the peer connection (what would be sent).
class _RecordingPeer extends CallTestPeer {
  _RecordingPeer({this.gate});

  final Future<void>? gate;
  final enabledWhenAdded = <bool>[];

  @override
  Future<RTCRtpSender> addTrack(
    MediaStreamTrack track, [
    MediaStream? stream,
  ]) async {
    enabledWhenAdded.add(track.enabled);
    await gate;
    return CallTestSender();
  }
}

class _BadAnswerPeer extends CallTestPeer {
  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    if (description.type == 'answer') throw StateError('bad sdp');
  }
}
