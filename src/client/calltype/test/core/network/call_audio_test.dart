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

  /// What the user answers to the Bluetooth prompt; null = no answer.
  BluetoothAccess? access = BluetoothAccess.granted;
  @override
  Future<BluetoothAccess> ensureBluetoothAccess() {
    calls.add('access');
    final answer = access;
    return answer == null
        ? Completer<BluetoothAccess>().future
        : Future.value(answer);
  }

  /// What the system reports as the route; null = it cannot tell.
  CallAudioOutput? route;
  @override
  Future<CallAudioOutput?> current() async => route;

  @override
  Stream<void> get changes => _changes.stream;
}

/// The pinned flutter_webrtc on iOS: `onDeviceChange` after every
/// speakerphone call, also the app's own.
class _EchoingPlatform extends FakeAudioPlatform {
  @override
  Future<void> setSpeakerphoneOn(bool on) async {
    await super.setSpeakerphoneOn(on);
    _changes.add(null);
  }

  @override
  Future<void> bluetoothElseSpeaker() async {
    await super.bluetoothElseSpeaker();
    _changes.add(null);
  }
}

class _NoNativeSide extends FakeAudioPlatform {
  @override
  Future<BluetoothAccess> ensureBluetoothAccess() =>
      throw StateError('MissingPluginException');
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

  // -- Review 3 of 1.9.0 -----------------------------------------------------

  test('prepare asks for Bluetooth access; a denial or a prompt nobody '
      'answers is logged and never holds the call', () {
    fakeAsync((async) {
      var done = 0;
      unawaited(router.prepare().then((_) => done++));
      async.flushMicrotasks();
      expect(done, 1);

      platform.access = BluetoothAccess.denied;
      unawaited(router.prepare().then((_) => done++));
      async.flushMicrotasks();
      expect(done, 2);

      platform.access = null;
      unawaited(router.prepare().then((_) => done++));
      async.elapse(CallAudioRouter.prepareTimeout - const Duration(seconds: 1));
      expect(done, 2);
      async.elapse(const Duration(seconds: 1));
      expect(done, 3);
      Diag.flush();
      async.flushMicrotasks();
    });
    expect(platform.calls.where((c) => c == 'access'), hasLength(3));
  });

  test('prepare logs why a headset is not offered, not the everyday '
      'grant', () async {
    await router.prepare();
    platform.access = BluetoothAccess.denied;
    await router.prepare();
    platform.access = BluetoothAccess.notNeeded;
    await router.prepare();
    await Diag.flush();
    final lines = [
      for (final line in await store.read())
        if (line.contains('bluetooth_access')) jsonDecode(line) as Map,
    ];
    expect(lines, hasLength(2));
    expect(lines.join(), allOf(contains('denied'), contains('notNeeded')));
  });

  test('a platform without the native side does not stop a call', () async {
    final unsupported = CallAudioRouter(
      platform: _NoNativeSide(),
      supported: true,
    );
    await unsupported.prepare();
    unsupported.dispose();
    final web = CallAudioRouter(platform: platform, supported: false);
    await web.prepare();
    web.dispose();
    expect(platform.calls, isEmpty);
  });

  test('iOS: the earpiece is the built-in microphone, the headset its '
      'hands-free input, by port type and never by name', () {
    const inputs = [
      (deviceId: 'uid-airpods', groupId: 'BluetoothHFP'),
      (deviceId: 'Built-In Microphone', groupId: 'MicrophoneBuiltIn'),
      (deviceId: 'uid-wired', groupId: 'MicrophoneWired'),
    ];
    expect(iosBuiltInMicrophone(inputs), 'Built-In Microphone');
    expect(iosBluetoothInput(inputs), 'uid-airpods');
    const named = [(deviceId: 'Bluetooth speaker', groupId: 'MicrophoneWired')];
    expect(iosBuiltInMicrophone(named), isNull);
    expect(iosBluetoothInput(named), isNull);
    expect(iosBuiltInMicrophone(const []), isNull);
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

  test('iOS reports a device change for every route it is given: with the '
      'same outputs nothing is routed again', () async {
    final echoing = _EchoingPlatform();
    final own = CallAudioRouter(platform: echoing, supported: true);
    addTearDown(own.dispose);
    await own.begin(video: false);
    await pumpEventQueue();
    expect(echoing.calls, ['speaker:false']);
    var notified = 0;
    own.addListener(() => notified++);
    echoing.plug(false);
    await pumpEventQueue();
    expect(echoing.calls, ['speaker:false']);
    expect(notified, 0);

    // A real change still routes, once.
    echoing.plug(true);
    await pumpEventQueue();
    expect(echoing.calls, ['speaker:false', 'bluetooth']);
    expect(own.output, CallAudioOutput.bluetooth);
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
    // Review 3: an incoming candidate is in the log too, by type only.
    signal.deliver('caller', 'ice-candidate', call, 'candidate:1 1 udp 1|0|0');
    signal.deliver('caller', 'Alice', call, 'x');
    signal.deliver('caller', 'hangup', call, 'invoice.pdf');
    await pumpEventQueue();
    expect(manager.state, CallState.ended);
    final signals = await logged('signal_in');
    expect(signals.map((s) => s['type']), [
      'offer',
      'ice-candidate',
      'other',
      'hangup',
    ]);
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

  // Review 3 of 1.9.0: a group connection that fails must be readable
  // from the report: entry, admission, every signal by type and peer, the
  // pair's ICE states, the end.
  test('a group call writes its signalling, peer states and end to the '
      'log, with short ids and no SDP', () async {
    const group = 'aaaaaaaa-1111-4222-8333-444444444444';
    const alice = 'bbbbbbbb-1111-4222-8333-444444444444';
    final hub = FakeGroupCallHub();
    final peers = _ListedPeers();
    final manager = GroupCallManager(
      signalRClient: hub,
      apiClient: FakeGroupCallApi(),
      peerFactory: peers.create,
      mediaFactory: (config) async => FakeStream(video: false, audio: true),
      rendererFactory: FakeRenderer.new,
    );
    await manager.start(group, video: false);
    hub.events.add({
      'groupId': group,
      'callId': call,
      'type': 'joined',
      'video': false,
      'participants': [alice],
      'maxParticipants': 6,
    });
    await pumpEventQueue();
    for (final signal in const [
      ('answer', 'v=0 secret-sdp'),
      ('ice-candidate', 'candidate:1 1 udp 1 10.1.2.3 9 typ host|0|0'),
      ('Alice', 'x'),
    ]) {
      hub.signals.add({
        'groupId': group,
        'callId': call,
        'senderId': alice,
        'signalType': signal.$1,
        'payload': signal.$2,
      });
    }
    await pumpEventQueue();
    expect(peers.all, isNotEmpty);
    peers.all.first.onIceConnectionState!(
      RTCIceConnectionState.RTCIceConnectionStateFailed,
    );
    hub.events.add({'groupId': group, 'callId': call, 'type': 'ended'});
    await pumpEventQueue();

    expect((await logged('enter')).single['group'], 'aaaa');
    expect((await logged('joined')).single, containsPair('others', 1));
    expect(
      (await logged('signal_out')).map((s) => s['type']),
      containsAll(['offer', 'ice-candidate']),
    );
    final incoming = await logged('signal_in');
    expect(incoming.map((s) => s['type']), [
      'answer',
      'ice-candidate',
      'other',
    ]);
    expect(incoming.first['from'], 'bbbb');
    final ice = (await logged('ice_state')).single;
    expect(ice['ice'], 'Failed');
    expect(ice['peer'], 'bbbb');
    expect((await logged('ended')).single['reason'], 'other');
    expect((await logged('end')).single['call'], call.substring(0, 8));
    final all = store.lines.join('\n');
    for (final secret in [group, alice, call, 'secret-sdp', '10.1.2.3']) {
      expect(all, isNot(contains(secret)));
    }
    expect(all, isNot(contains('Alice')));
    manager.dispose();
    await hub.events.close();
    await hub.signals.close();
  });
}

class _ListedPeers {
  final all = <FakePeer>[];
  Future<RTCPeerConnection> create(Map<String, dynamic> _) async {
    final peer = FakePeer();
    all.add(peer);
    return peer;
  }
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
