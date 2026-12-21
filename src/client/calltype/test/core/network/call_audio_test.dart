// Audio output of calls and echo diagnostics (spec
// 2026-12-21-call-ring-fix-and-bug-report, E1): a voice call starts on the
// earpiece, a video call on the loudspeaker, a connected headset first;
// the user's switch holds; the echo figures and the route are in the
// diagnostic log; a peer's words never are.

import 'dart:async';
import 'dart:convert';

import 'package:calltype/core/diag/diag.dart';
import 'package:calltype/core/network/call_audio.dart';
import 'package:calltype/core/network/group_call_manager.dart';
import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../helpers/fake_calls.dart';
import '../../helpers/fake_group_calls.dart';

class FakeAudioPlatform implements CallAudioPlatform {
  var available = {CallAudioOutput.earpiece, CallAudioOutput.speaker};
  final calls = <String>[];
  bool canForceEarpiece = true;
  bool fail = false;
  final _changes = StreamController<void>.broadcast(sync: true);

  void plug(bool headset) {
    available = {
      CallAudioOutput.earpiece,
      CallAudioOutput.speaker,
      if (headset) CallAudioOutput.bluetooth,
    };
    _changes.add(null);
  }

  @override
  Future<Set<CallAudioOutput>> outputs() async => available;
  @override
  Future<void> setSpeakerphoneOn(bool on) async {
    if (fail) throw StateError('no audio manager');
    calls.add('speaker:$on');
  }

  @override
  Future<void> bluetoothElseSpeaker() async => calls.add('bluetooth');
  @override
  Future<bool> forceEarpiece() async {
    if (canForceEarpiece) calls.add('earpiece');
    return canForceEarpiece;
  }

  /// What the system reports as the route; null = it cannot tell.
  CallAudioOutput? route;
  @override
  Future<CallAudioOutput?> current() async => route;

  @override
  Stream<void> get changes => _changes.stream;
}

const call = '11223344-5566-4788-9900-aabbccddeeff';

void main() {
  late FakeAudioPlatform platform;
  late CallAudioRouter router;
  late MemoryDiagStore store;

  setUp(() {
    platform = FakeAudioPlatform();
    router = CallAudioRouter(platform: platform, supported: true);
    store = MemoryDiagStore();
    Diag.open(DiagLog(writer: 'ui', store: store));
  });

  tearDown(() {
    Diag.current?.close();
    Diag.open(null);
    router.dispose();
  });

  Future<List<Map<String, dynamic>>> logged(String event) async {
    await Diag.flush();
    return [
      for (final line in store.lines)
        if ((jsonDecode(line) as Map)['e'] == event)
          ((jsonDecode(line) as Map)['d'] as Map).cast<String, dynamic>(),
    ];
  }

  test('a voice call starts on the earpiece, a video call on the '
      'loudspeaker', () async {
    await router.begin(video: false);
    expect(router.output, CallAudioOutput.earpiece);
    expect(platform.calls, ['speaker:false']);
    expect(router.outputs, [CallAudioOutput.earpiece, CallAudioOutput.speaker]);
    router.end();
    expect(router.output, isNull);

    platform.calls.clear();
    await router.begin(video: true);
    expect(router.output, CallAudioOutput.speaker);
    expect(platform.calls, ['speaker:true']);
  });

  test('a connected Bluetooth headset takes voice and video calls', () async {
    platform.available.add(CallAudioOutput.bluetooth);
    await router.begin(video: false);
    expect(router.output, CallAudioOutput.bluetooth);
    router.end();
    await router.begin(video: true);
    expect(router.output, CallAudioOutput.bluetooth);
    expect(platform.calls, ['bluetooth', 'bluetooth']);
    expect(router.outputs, CallAudioOutput.values);
  });

  test('the switch: the choice holds, also against the default; a headset '
      'that connects takes the call, one that leaves gives it back', () async {
    await router.begin(video: false);
    await router.select(CallAudioOutput.speaker);
    expect(router.output, CallAudioOutput.speaker);
    // CallKit activated the session: the CHOICE is applied again.
    await router.reapply();
    expect(platform.calls, ['speaker:false', 'speaker:true', 'speaker:true']);

    platform.plug(true);
    await pumpEventQueue();
    expect(router.output, CallAudioOutput.bluetooth);

    // Earpiece although the headset is connected.
    platform.calls.clear();
    await router.select(CallAudioOutput.earpiece);
    expect(platform.calls, ['earpiece']);
    expect(router.output, CallAudioOutput.earpiece);
    // Where the platform cannot force it, the system route is asked for.
    platform.canForceEarpiece = false;
    platform.calls.clear();
    await router.select(CallAudioOutput.earpiece);
    expect(platform.calls, ['speaker:false']);

    await router.select(CallAudioOutput.bluetooth);
    platform.plug(false);
    await pumpEventQueue();
    expect(router.output, CallAudioOutput.earpiece, reason: 'voice default');
    expect(router.outputs, isNot(contains(CallAudioOutput.bluetooth)));
  });

  test('routing is best effort and is written to the log; no route outside '
      'a call or on web and desktop', () async {
    platform.fail = true;
    await router.begin(video: true);
    expect(router.output, CallAudioOutput.speaker);
    final routes = await logged('audio_route');
    expect(routes.single, {
      'out': 'speaker',
      'asked': 'speaker',
      'why': 'start',
      'bt': false,
      'video': true,
      'ok': false,
    });
    router.end();
    await router.select(CallAudioOutput.speaker);
    expect(router.output, isNull);

    final desktop = CallAudioRouter(platform: platform, supported: false);
    await desktop.begin(video: false);
    expect(desktop.output, isNull);
    expect(desktop.outputs, isEmpty);
    desktop.dispose();
  });

  // Review 2 of 1.9.0: the headset was found by the word "bluetooth" in
  // its NAME, and on iOS only in the current route.
  test('a headset is known by its type, never by its name', () {
    // iOS: port type in the group id, port UID in the device id.
    expect(
      callAudioKind(deviceId: '00:1A:7D-tsco', groupId: 'BluetoothHFP'),
      CallAudioOutput.bluetooth,
    );
    expect(
      callAudioKind(deviceId: 'uid', groupId: 'BluetoothA2DPOutput'),
      CallAudioOutput.bluetooth,
    );
    expect(
      callAudioKind(deviceId: 'Built-In Receiver', groupId: 'Receiver'),
      CallAudioOutput.earpiece,
    );
    expect(
      callAudioKind(deviceId: 'Speaker', groupId: 'Speaker'),
      CallAudioOutput.speaker,
    );
    expect(callAudioKind(deviceId: 'uid', groupId: 'Headphones'), isNull);
    // Android: AudioSwitch's kind in both ids.
    expect(
      callAudioKind(deviceId: 'bluetooth', groupId: 'bluetooth'),
      CallAudioOutput.bluetooth,
    );
    expect(callAudioKind(deviceId: 'earpiece'), CallAudioOutput.earpiece);
    expect(callAudioKind(deviceId: 'wired-headset'), isNull);
    // A device id that merely contains a word is no type.
    expect(
      callAudioKind(deviceId: 'my bluetooth speaker', groupId: 'Headphones'),
      isNull,
    );
  });

  test('iOS on the loudspeaker: the connected headset stays in the switch '
      '(it is an available input), and the route shown is the real one', () {
    const bt = CallAudioOutput.bluetooth;
    const speaker = CallAudioOutput.speaker;
    const earpiece = CallAudioOutput.earpiece;
    // Current route = loudspeaker only; the headset is an input.
    expect(callAudioOutputs(outputs: [speaker], inputs: [null, bt]), {
      earpiece,
      speaker,
      bt,
    });
    expect(callAudioOutputs(outputs: [speaker], inputs: [null]), {
      earpiece,
      speaker,
    });
    expect(callAudioRoute([speaker]), speaker);
    // The plugin's extra "Speaker" entry next to the real port.
    expect(callAudioRoute([speaker, earpiece]), earpiece);
    expect(callAudioRoute([speaker, bt]), bt);
    // A wired headset: none of the three.
    expect(callAudioRoute([speaker, null]), isNull);
    expect(callAudioRoute(const []), isNull);
  });

  test('the switch shows where the system put the call, not only what was '
      'asked', () async {
    platform.plug(true);
    await router.begin(video: false);
    expect(router.output, CallAudioOutput.bluetooth);
    // iOS: the earpiece cannot be forced past a connected headset.
    platform
      ..canForceEarpiece = false
      ..route = CallAudioOutput.bluetooth;
    await router.select(CallAudioOutput.earpiece);
    expect(router.output, CallAudioOutput.bluetooth);
    expect(router.outputs, contains(CallAudioOutput.bluetooth));
    // The loudspeaker: taken, and the headset can still be chosen.
    platform.route = CallAudioOutput.speaker;
    await router.select(CallAudioOutput.speaker);
    expect(router.output, CallAudioOutput.speaker);
    expect(router.outputs, contains(CallAudioOutput.bluetooth));
    // The system moves the route on its own: the switch follows.
    platform.route = CallAudioOutput.bluetooth;
    platform.plug(true);
    await pumpEventQueue();
    expect(router.output, CallAudioOutput.bluetooth);
    // A platform that cannot tell: what was asked is shown.
    platform.route = null;
    await router.select(CallAudioOutput.speaker);
    expect(router.output, CallAudioOutput.speaker);
  });

  test('echo figures of a stats result: numbers only', () {
    expect(echoFields(const []), isNull);
    final fields = echoFields([
      StatsReport('a', 'media-source', 0, {
        'kind': 'audio',
        'audioLevel': 0.2504,
        'echoReturnLoss': -30.04,
        'echoReturnLossEnhancement': '18.26',
        'trackIdentifier': 'Alice',
      }),
      StatsReport('v', 'media-source', 0, {'kind': 'video'}),
    ])!;
    expect(fields, {'erl': -30.0, 'erle': 18.3, 'mic': 250, 'metrics': true});
    // A platform without the metrics.
    expect(
      echoFields([
        StatsReport('a', 'media-source', 0, {'kind': 'audio'}),
      ])!['metrics'],
      isFalse,
    );
  });

  test('a connected 1:1 call: route at media time, echo figures every '
      '10 s with the output, nothing after the call', () {
    fakeAsync((async) {
      // A log of this zone: its writes run on the fake clock.
      Diag.open(DiagLog(writer: 'ui', store: store));
      List<Map<String, dynamic>> echoes() => [
        for (final line in store.lines)
          if ((jsonDecode(line) as Map)['e'] == 'echo')
            ((jsonDecode(line) as Map)['d'] as Map).cast<String, dynamic>(),
      ];
      final peers = <CallTestPeer>[];
      final signal = CallTestSignal(online: true);
      final manager = WebRTCManager(
        signalRClient: signal,
        apiClient: CallTestApi(),
        myDeviceId: 'me',
        peerFactory: (_) async {
          final peer = _StatsPeer();
          peers.add(peer);
          return peer;
        },
        rendererFactory: CallTestRenderer.new,
        mediaFactory: (_) async => CallTestMedia(),
        audio: router,
      );
      unawaited(manager.startCall('callee'));
      async.flushMicrotasks();
      expect(router.output, CallAudioOutput.earpiece);
      peers.single.onIceConnectionState!(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      async.elapse(const Duration(seconds: 25));
      var echo = echoes();
      expect(echo, hasLength(2));
      expect(echo.first['erle'], 21.5);
      expect(echo.first['out'], 'earpiece');
      expect(echo.first['call'], isNotNull);

      unawaited(manager.endCall());
      async.flushMicrotasks();
      expect(router.output, isNull);
      async.elapse(const Duration(seconds: 30));
      echo = echoes();
      expect(echo, hasLength(2));
      manager.dispose();
      Diag.current?.close();
    });
  });

  // Review 1 of 1.9.0: the hangup payload and the signal type are the
  // peer's words.
  test('a hangup payload or signal type from the peer never reaches the '
      'log as written', () async {
    final signal = CallTestSignal(online: true);
    final manager = testCallManager(signal);
    signal.deliver('caller', 'offer', call);
    await pumpEventQueue();
    signal.deliver('caller', 'Alice', call, 'x');
    signal.deliver('caller', 'hangup', call, 'invoice.pdf');
    await pumpEventQueue();
    expect(manager.state, CallState.ended);
    final signals = await logged('signal_in');
    expect(signals.map((s) => s['type']), ['offer', 'other', 'hangup']);
    expect(signals.last['reason'], 'other');
    final all = store.lines.join('\n');
    expect(all, isNot(contains('Alice')));
    expect(all, isNot(contains('invoice')));
    // And the report check agrees with what was written.
    expect(
      (await Diag.current!.snapshot()).lines,
      hasLength(store.lines.length),
    );
    manager.dispose();
  });

  test('a group call routes like a 1:1 call and shows the viewer\'s name '
      'for a participant, live', () async {
    final hub = FakeGroupCallHub();
    final nicknames = <String, String>{};
    final manager = GroupCallManager(
      signalRClient: hub,
      apiClient: FakeGroupCallApi(),
      peerFactory: (_) async => FakePeer(),
      mediaFactory: (config) async => FakeStream(
        video: config['video'] != false,
        audio: config['audio'] != false,
      ),
      rendererFactory: FakeRenderer.new,
      audio: router,
      nickname: (id) => nicknames[id],
    );
    await manager.start('g1', video: true);
    hub.events.add({
      'groupId': 'g1',
      'callId': 'c1',
      'type': 'joined',
      'video': true,
      'participants': ['alice'],
      'maxParticipants': 6,
    });
    await pumpEventQueue();
    expect(router.output, CallAudioOutput.speaker);
    expect(manager.nameOf('alice'), 'Alice', reason: 'profile name');

    var rebuilt = 0;
    manager.addListener(() => rebuilt++);
    nicknames['alice'] = 'Sis';
    manager.namesChanged();
    expect(rebuilt, 1);
    expect(manager.nameOf('alice'), 'Sis');

    await manager.leave();
    expect(router.output, isNull);
    manager.dispose();
    await hub.events.close();
    await hub.signals.close();
  });
}

class _StatsPeer extends CallTestPeer {
  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async => [
    StatsReport('a', 'media-source', 0, {
      'kind': 'audio',
      'audioLevel': 0.1,
      'echoReturnLoss': -12,
      'echoReturnLossEnhancement': 21.5,
    }),
  ];
}
