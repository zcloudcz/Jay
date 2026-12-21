import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../diag/diag.dart';

/// Where a call plays (spec 2026-12-21-call-ring-fix-and-bug-report, E1).
enum CallAudioOutput { earpiece, speaker, bluetooth }

/// The platform calls behind [CallAudioRouter], so the routing rules are
/// testable without a phone.
abstract class CallAudioPlatform {
  /// The outputs the phone offers right now (a Bluetooth headset only
  /// while one is connected).
  Future<Set<CallAudioOutput>> outputs();

  /// Loudspeaker on, or off = the system's default call route: a
  /// connected Bluetooth or wired headset, else the earpiece.
  Future<void> setSpeakerphoneOn(bool on);

  /// A connected Bluetooth headset, else the loudspeaker.
  Future<void> bluetoothElseSpeaker();

  /// The earpiece although a headset is connected. False when the
  /// platform cannot do that (iOS through flutter_webrtc).
  Future<bool> forceEarpiece();

  /// Fires when a headset connects or disconnects.
  Stream<void> get changes;
}

/// flutter_webrtc's audio management: AudioSwitch on Android, the
/// AVAudioSession route on iOS (the session itself belongs to CallKit).
class WebRtcCallAudioPlatform implements CallAudioPlatform {
  final _changes = StreamController<void>.broadcast();
  bool _listening = false;

  static CallAudioOutput? _kind(MediaDeviceInfo device) {
    final text = '${device.deviceId} ${device.label}'.toLowerCase();
    if (text.contains('bluetooth')) return CallAudioOutput.bluetooth;
    if (text.contains('speaker')) return CallAudioOutput.speaker;
    if (text.contains('earpiece') || text.contains('receiver')) {
      return CallAudioOutput.earpiece;
    }
    return null;
  }

  @override
  Future<Set<CallAudioOutput>> outputs() async {
    final found = <CallAudioOutput>{
      CallAudioOutput.earpiece,
      CallAudioOutput.speaker,
    };
    for (final device in await Helper.audiooutputs) {
      if (_kind(device) == CallAudioOutput.bluetooth) {
        found.add(CallAudioOutput.bluetooth);
      }
    }
    return found;
  }

  @override
  Future<void> setSpeakerphoneOn(bool on) => Helper.setSpeakerphoneOn(on);

  @override
  Future<void> bluetoothElseSpeaker() =>
      Helper.setSpeakerphoneOnButPreferBluetooth();

  @override
  Future<bool> forceEarpiece() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    for (final device in await Helper.audiooutputs) {
      if (_kind(device) == CallAudioOutput.earpiece) {
        await Helper.selectAudioOutput(device.deviceId);
        return true;
      }
    }
    return false;
  }

  @override
  Stream<void> get changes {
    if (!_listening) {
      _listening = true;
      // One app-wide listener; flutter_webrtc has a single callback slot.
      navigator.mediaDevices.ondevicechange = (_) {
        if (!_changes.isClosed) _changes.add(null);
      };
    }
    return _changes.stream;
  }
}

/// Chooses and switches the audio output of the running call, 1:1 or
/// group (E1, echo research recommendation 1).
///
/// WHY a voice call starts on the earpiece: the loudspeaker next to the
/// microphone is what the other side hears as its own echo; hardware echo
/// cancelling copes with the earpiece and with a headset far better. A
/// video call is held at arm's length, so it starts on the loudspeaker.
/// A connected Bluetooth headset wins in both.
///
/// Phones only: on web and desktop the system picks the output and
/// [supported] is false (the in-call switch is hidden).
class CallAudioRouter extends ChangeNotifier {
  CallAudioRouter({CallAudioPlatform? platform, bool? supported})
    : _platform = platform ?? WebRtcCallAudioPlatform(),
      supported =
          supported ??
          (!kIsWeb &&
              (defaultTargetPlatform == TargetPlatform.android ||
                  defaultTargetPlatform == TargetPlatform.iOS));

  final CallAudioPlatform _platform;
  final bool supported;

  CallAudioOutput? _output;
  Set<CallAudioOutput> _outputs = const {};
  bool _picked = false;
  bool _video = false;
  int _session = 0;
  StreamSubscription<void>? _changes;

  /// Where the call plays; null outside a call or when not [supported].
  CallAudioOutput? get output => _output;

  /// What the user can switch to right now, in menu order.
  List<CallAudioOutput> get outputs => [
    for (final o in CallAudioOutput.values)
      if (_outputs.contains(o)) o,
  ];

  /// A call got its media: route it by the default rule.
  Future<void> begin({required bool video}) async {
    if (!supported) return;
    final session = ++_session;
    _video = video;
    _picked = false;
    _changes ??= _platform.changes.listen((_) => unawaited(_deviceChanged()));
    await _applyDefault(session, 'start');
  }

  /// Media connected. WHY again: on iOS the audio session is activated by
  /// CallKit at the answer, after [begin], and comes up on its own route.
  Future<void> reapply() async {
    final chosen = _output;
    if (!supported || chosen == null) return;
    await _route(chosen, _session, 'connected');
  }

  /// The user's choice from the in-call switch. It holds until the call
  /// ends or the chosen headset disconnects.
  Future<void> select(CallAudioOutput output) async {
    if (!supported || _output == null) return;
    _picked = true;
    await _route(output, _session, 'user');
  }

  /// The call ended. flutter_webrtc stops its own audio management with
  /// the peer connection; this only forgets the choice.
  void end() {
    if (_output == null && _changes == null) return;
    ++_session;
    _output = null;
    _outputs = const {};
    _picked = false;
    unawaited(_changes?.cancel());
    _changes = null;
    notifyListeners();
  }

  Future<Set<CallAudioOutput>> _available() async {
    try {
      return await _platform.outputs();
    } catch (_) {
      return const {CallAudioOutput.earpiece, CallAudioOutput.speaker};
    }
  }

  Future<void> _applyDefault(int session, String why) async {
    final available = await _available();
    if (session != _session) return;
    _outputs = available;
    final target = available.contains(CallAudioOutput.bluetooth)
        ? CallAudioOutput.bluetooth
        : (_video ? CallAudioOutput.speaker : CallAudioOutput.earpiece);
    await _route(target, session, why);
  }

  /// A headset connected: it takes the call, as on a phone call. The
  /// chosen headset disconnected: back to the default of this call.
  Future<void> _deviceChanged() async {
    final session = _session;
    final before = _outputs;
    final available = await _available();
    if (session != _session || _output == null) return;
    final had = before.contains(CallAudioOutput.bluetooth);
    final has = available.contains(CallAudioOutput.bluetooth);
    _outputs = available;
    if (has && !had || !has && _output == CallAudioOutput.bluetooth) {
      _picked = false;
    }
    if (_picked) {
      notifyListeners();
      return;
    }
    await _applyDefault(session, 'device_change');
  }

  Future<void> _route(CallAudioOutput target, int session, String why) async {
    var ok = true;
    try {
      switch (target) {
        case CallAudioOutput.speaker:
          await _platform.setSpeakerphoneOn(true);
        case CallAudioOutput.bluetooth:
          // Speaker off = headset first on both platforms; the explicit
          // call covers a platform that would fall to the earpiece.
          await _platform.bluetoothElseSpeaker();
        case CallAudioOutput.earpiece:
          final headset = _outputs.contains(CallAudioOutput.bluetooth);
          if (!headset || !await _platform.forceEarpiece()) {
            await _platform.setSpeakerphoneOn(false);
          }
      }
    } catch (_) {
      // Routing is best effort: the call goes on where the system put it.
      ok = false;
    }
    if (session != _session) return;
    _output = target;
    Diag.log('call', 'audio_route', {
      'out': target,
      'why': why,
      'bt': _outputs.contains(CallAudioOutput.bluetooth),
      'video': _video,
      'ok': ok,
    });
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_changes?.cancel());
    _changes = null;
    super.dispose();
  }
}

/// The echo figures of one `getStats` result (E1, recommendation 3), or
/// null when it has no local audio source. Numbers only: `erl` / `erle`
/// in dB when the platform reports them (WebRTC's echoReturnLoss and
/// echoReturnLossEnhancement), the microphone level in thousandths.
Map<String, Object?>? echoFields(List<StatsReport> stats) {
  num? number(Object? value) => value is num
      ? value
      : value is String
      ? num.tryParse(value)
      : null;
  num? erl;
  num? erle;
  num? level;
  var audio = false;
  for (final report in stats) {
    final values = report.values;
    final kind = values['kind'] ?? values['mediaType'];
    if (report.type == 'media-source' && kind == 'audio') {
      audio = true;
      level ??= number(values['audioLevel']);
    }
    if (kind != null && kind != 'audio') continue;
    erl ??= number(
      values['echoReturnLoss'] ?? values['googEchoCancellationReturnLoss'],
    );
    erle ??= number(
      values['echoReturnLossEnhancement'] ??
          values['googEchoCancellationReturnLossEnhancement'],
    );
  }
  if (!audio && erl == null && erle == null) return null;
  return {
    'erl': erl == null ? null : (erl * 10).round() / 10,
    'erle': erle == null ? null : (erle * 10).round() / 10,
    'mic': level == null ? null : (level * 1000).round(),
    'metrics': erl != null || erle != null,
  };
}

/// Writes the echo figures of a connected call to the diagnostic log
/// every [every] (E1): with the output and the phone model in the same
/// log, a report of "they hear themselves" can be tied to a device and a
/// route instead of guessed.
class EchoProbe {
  EchoProbe({
    required this.stats,
    required this.callId,
    this.output,
    this.every = const Duration(seconds: 10),
  });

  final Future<List<StatsReport>> Function() stats;
  final String? Function() callId;
  final CallAudioOutput? Function()? output;
  final Duration every;

  Timer? _timer;
  bool _busy = false;
  bool _saidUnavailable = false;

  void start() {
    _timer ??= Timer.periodic(every, (_) => unawaited(sample()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _saidUnavailable = false;
  }

  Future<void> sample() async {
    if (_busy) return;
    _busy = true;
    try {
      final fields = echoFields(await stats());
      if (fields == null) return;
      // A platform without the metrics says so once, not every tick.
      if (fields['metrics'] != true) {
        if (_saidUnavailable) return;
        _saidUnavailable = true;
      }
      Diag.log('call', 'echo', {
        ...fields,
        'out': output?.call(),
        'call': Diag.call(callId()),
      });
    } catch (_) {
      // Stats are diagnostics; a peer that is closing has none.
    } finally {
      _busy = false;
    }
  }
}
