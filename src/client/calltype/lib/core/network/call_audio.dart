import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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
  /// platform cannot do that (no built-in microphone or earpiece listed).
  Future<bool> forceEarpiece();

  /// Where the call plays now, as the system reports it; null when the
  /// platform cannot tell (Android through flutter_webrtc, a wired
  /// headset).
  Future<CallAudioOutput?> current();

  /// Fires when a headset connects or disconnects.
  Stream<void> get changes;

  /// Before the call opens its media: makes sure the app may use a
  /// connected Bluetooth headset, asking the user when it has to
  /// (Android 12+, "Nearby devices"). See [BluetoothAccess].
  Future<BluetoothAccess> ensureBluetoothAccess();
}

/// Whether a call may use a Bluetooth headset (Android 12+).
enum BluetoothAccess {
  /// Allowed, or the platform has no such permission.
  granted,

  /// No headset is connected: nothing was asked.
  notNeeded,

  /// A headset is connected and the user (or the lock screen) said no:
  /// the call runs on the earpiece or the loudspeaker.
  denied,
}

/// The built-in microphone among iOS audio inputs (`groupId` = the
/// AVAudioSession port type), or null.
///
/// WHY an INPUT for the earpiece (review 3 of 1.9.0): iOS has no "use the
/// receiver" call. While a Bluetooth headset is connected every route
/// without the speaker override goes to the headset; the route follows
/// the preferred input, and the built-in microphone pairs with the
/// receiver.
String? iosBuiltInMicrophone(
  Iterable<({String deviceId, String? groupId})> inputs,
) {
  for (final input in inputs) {
    if (input.groupId?.toLowerCase() == 'microphonebuiltin') {
      return input.deviceId;
    }
  }
  return null;
}

/// The hands-free input of a connected Bluetooth headset among iOS audio
/// inputs, or null: preferring it again undoes [iosBuiltInMicrophone].
String? iosBluetoothInput(
  Iterable<({String deviceId, String? groupId})> inputs,
) {
  for (final input in inputs) {
    if (callAudioKind(deviceId: input.deviceId, groupId: input.groupId) ==
        CallAudioOutput.bluetooth) {
      return input.deviceId;
    }
  }
  return null;
}

/// The output kind of an audio device flutter_webrtc lists (1.5.2).
///
/// WHY never the label: it is the name the user or the maker gave the
/// device ("AirPods Pro" has no "bluetooth" in it, a speaker box may be
/// called anything), so a headset was missed or mistaken (review 2 of
/// 1.9.0). The type is in the other fields: Android puts AudioSwitch's
/// kind (`bluetooth`, `speaker`, `earpiece`, `wired-headset`) into both
/// ids; iOS puts the AVAudioSession port TYPE (`BluetoothHFP`,
/// `BluetoothA2DPOutput`, `BluetoothLE`, `Speaker`, `Receiver`) into the
/// group id and the port's UID into the device id.
CallAudioOutput? callAudioKind({required String deviceId, String? groupId}) {
  final type = (groupId == null || groupId.isEmpty ? deviceId : groupId)
      .toLowerCase();
  if (type.startsWith('bluetooth')) return CallAudioOutput.bluetooth;
  if (type == 'speaker') return CallAudioOutput.speaker;
  if (type == 'earpiece' || type == 'receiver') {
    return CallAudioOutput.earpiece;
  }
  return null;
}

/// What a call can play on, from flutter_webrtc's device lists.
///
/// [inputs] matter on iOS only: its output list is the CURRENT route, so
/// a connected headset vanished from it as soon as the call was switched
/// to the loudspeaker and could not be chosen again. The available
/// inputs keep listing a connected hands-free headset.
Set<CallAudioOutput> callAudioOutputs({
  required Iterable<CallAudioOutput?> outputs,
  Iterable<CallAudioOutput?> inputs = const [],
}) => {
  CallAudioOutput.earpiece,
  CallAudioOutput.speaker,
  if (outputs.contains(CallAudioOutput.bluetooth) ||
      inputs.contains(CallAudioOutput.bluetooth))
    CallAudioOutput.bluetooth,
};

/// The route an iOS output list shows, or null when it is none of the
/// three (a wired headset). The plugin adds a "Speaker" entry next to a
/// single other port, so the loudspeaker is the route only when nothing
/// else is listed.
CallAudioOutput? callAudioRoute(Iterable<CallAudioOutput?> outputs) {
  final kinds = outputs.toList();
  if (kinds.isEmpty) return null;
  if (kinds.contains(CallAudioOutput.bluetooth)) {
    return CallAudioOutput.bluetooth;
  }
  if (kinds.contains(CallAudioOutput.earpiece)) return CallAudioOutput.earpiece;
  return kinds.every((k) => k == CallAudioOutput.speaker)
      ? CallAudioOutput.speaker
      : null;
}

/// flutter_webrtc's audio management: AudioSwitch on Android, the
/// AVAudioSession route on iOS (the session itself belongs to CallKit).
class WebRtcCallAudioPlatform implements CallAudioPlatform {
  final _changes = StreamController<void>.broadcast();
  bool _listening = false;

  static CallAudioOutput? _kind(MediaDeviceInfo device) =>
      callAudioKind(deviceId: device.deviceId, groupId: device.groupId);

  static bool get _isIos => defaultTargetPlatform == TargetPlatform.iOS;

  @override
  Future<Set<CallAudioOutput>> outputs() async => callAudioOutputs(
    outputs: (await Helper.audiooutputs).map(_kind),
    inputs: _isIos
        ? (await Helper.enumerateDevices('audioinput')).map(_kind)
        : const [],
  );

  @override
  Future<CallAudioOutput?> current() async =>
      _isIos ? callAudioRoute((await Helper.audiooutputs).map(_kind)) : null;

  @override
  Future<void> setSpeakerphoneOn(bool on) => Helper.setSpeakerphoneOn(on);

  static const _channel = MethodChannel('jay/call_audio');

  static Future<List<({String deviceId, String? groupId})>> _inputs() async => [
    for (final d in await Helper.enumerateDevices('audioinput'))
      (deviceId: d.deviceId, groupId: d.groupId),
  ];

  /// Android 12+ only: AudioSwitch (inside flutter_webrtc) reads the
  /// BLUETOOTH_CONNECT permission when the call's audio starts and, when
  /// it is missing, never lists a headset. Jay neither declared nor asked
  /// for it, so a connected headset stayed silent (review 3 of 1.9.0).
  /// The native side (MainActivity) asks only while a Bluetooth audio
  /// device is connected, at most once per app start, never on the lock
  /// screen.
  @override
  Future<BluetoothAccess> ensureBluetoothAccess() async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return BluetoothAccess.granted;
    }
    return switch (await _channel.invokeMethod<String>('ensureBluetooth')) {
      'granted' => BluetoothAccess.granted,
      'not_needed' => BluetoothAccess.notNeeded,
      _ => BluetoothAccess.denied,
    };
  }

  @override
  Future<void> bluetoothElseSpeaker() async {
    await Helper.setSpeakerphoneOnButPreferBluetooth();
    if (!_isIos) return;
    // After an explicit earpiece the built-in microphone is still the
    // preferred input and would keep the call off the headset.
    final headset = iosBluetoothInput(await _inputs());
    if (headset != null) await Helper.selectAudioInput(headset);
  }

  @override
  Future<bool> forceEarpiece() async {
    if (_isIos) {
      final microphone = iosBuiltInMicrophone(await _inputs());
      if (microphone == null) return false;
      // The category first: setting it can reset the preferred input.
      await Helper.setSpeakerphoneOn(false);
      await Helper.selectAudioInput(microphone);
      return true;
    }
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

  /// What was asked for last; [_output] is what the system reports.
  CallAudioOutput? _target;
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

  /// How long [prepare] waits for the user's answer to the permission
  /// prompt; the call then goes on without a headset.
  static const prepareTimeout = Duration(seconds: 30);

  /// Before a call opens its microphone: Bluetooth access (Android 12+).
  /// Never throws and never holds a call back for longer than
  /// [prepareTimeout]; a denial only means no headset in the switch.
  Future<void> prepare() async {
    if (!supported) return;
    Object? access;
    try {
      access = await _platform.ensureBluetoothAccess().timeout(prepareTimeout);
    } on TimeoutException {
      access = 'timeout';
    } catch (_) {
      // A build without the native side (tests, an old engine).
      access = 'error';
    }
    // `granted` is the everyday case and says nothing new.
    if (access != BluetoothAccess.granted) {
      Diag.log('call', 'bluetooth_access', {'access': access});
    }
  }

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
    final chosen = _target;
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
    _target = null;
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

  Future<CallAudioOutput?> _actual() async {
    try {
      return await _platform.current();
    } catch (_) {
      return null;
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
    if (has && !had || !has && _target == CallAudioOutput.bluetooth) {
      _picked = false;
    }
    // WHY nothing is routed for the same set of outputs: on iOS the plugin
    // reports a device change for every speakerphone call, also our own.
    // Applying the default again answered each event with a new one, and a
    // call without a headset reconfigured its audio without end.
    if (_picked || setEquals(before, available)) {
      // The choice (or the default) holds; what is shown follows the
      // system (iOS reports a route change here too).
      final actual = await _actual();
      if (session != _session || _output == null) return;
      if (actual != null && actual != _output) {
        _output = actual;
        notifyListeners();
      }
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
    // Shown and logged: where the system really put the call (iOS keeps
    // a connected headset when the earpiece is asked for), else what was
    // asked.
    final actual = await _actual();
    if (session != _session) return;
    _target = target;
    _output = actual ?? target;
    Diag.log('call', 'audio_route', {
      'out': _output,
      'asked': target,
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
