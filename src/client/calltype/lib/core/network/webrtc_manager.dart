import 'dart:async';
import 'dart:convert';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:calltype_core/network/api_client.dart';
import '../diag/diag.dart';
import 'call_audio.dart';
import 'signalr_client.dart';

enum CallState { idle, ringing, connecting, connected, ended }

/// Why a call failed. A code rather than text: this class has no BuildContext,
/// so the call screen maps it to a localized message.
enum CallError {
  connectionFailed,
  noAnswer,
  cannotStart,
  cannotAccept,
  userOffline,
  // H2: the hub rejected a BUSINESS offer outright (W2-F fail-closed rule /
  // group membership check). Distinct from the other errors above — no call
  // ever happened, so no CallReport is emitted for either of these.
  auditorUnavailable,
  notABusinessMember,
  // Call ringing spec R7: the callee declined (also from the lock screen
  // before the offer reached their app).
  declined,
}

class _CancelledCall implements Exception {}

/// One business call the app should archive as a `call-event` group message
/// when it ends (H2). Plain data — no JSON/transport knowledge here, that is
/// the sending listener's job. Never emitted for an anonymous call.
class CallReport {
  const CallReport({
    required this.callId,
    required this.businessGroupId,
    required this.role,
    required this.peerDeviceId,
    required this.startedAt,
    required this.endedAt,
    required this.media,
    required this.outcome,
  });
  final String callId;
  final String businessGroupId;
  final String role; // 'caller' | 'callee'
  final String peerDeviceId;
  final DateTime startedAt;
  final DateTime endedAt;
  final String media; // 'audio' | 'video'
  final String outcome; // 'completed' | 'missed' | 'rejected' | 'failed' | 'unavailable'
}

class WebRTCManager extends ChangeNotifier {
  WebRTCManager({
    required SignalRClient signalRClient,
    required ApiClient apiClient,
    required String myDeviceId,
    // Test-only: forces ICE relay so I03 can prove a relay candidate was
    // actually selected. Never enabled in production call setup.
    this.forceIceRelay = false,
    Future<RTCPeerConnection> Function(Map<String, dynamic>)? peerFactory,
    Future<MediaStream> Function(Map<String, dynamic>)? mediaFactory,
    RTCVideoRenderer Function()? rendererFactory,
    this.audio,
  }) : _signalR = signalRClient,
       _api = apiClient,
       _peerFactory = peerFactory ?? ((config) => createPeerConnection(config)),
       _mediaFactory =
           mediaFactory ??
           ((config) => navigator.mediaDevices.getUserMedia(config)),
       _rendererFactory = rendererFactory ?? RTCVideoRenderer.new {
    _subscription = _signalR.onCallSignal.listen((data) {
      final generation = _generation;
      _signals = _signals.then((_) => _handleSignal(data)).catchError((
        Object e,
        StackTrace stack,
      ) async {
        Diag.error('call_signal_failed', e, stack);
        if (generation == _generation && !_disposed) {
          // R6 (1.9.0): the peer is told. A silent local end left the other
          // phone in the call with a live microphone until its ICE failed.
          await _fail(CallError.connectionFailed, 'signal_error');
        }
      });
    });
  }
  final SignalRClient _signalR;
  final ApiClient _api;

  /// Audio output of the call (E1): earpiece for voice, loudspeaker for
  /// video, a connected headset first. Null in tests and for bots.
  final CallAudioRouter? audio;
  bool _audioBegun = false;
  late final _echo = EchoProbe(
    stats: () async => await _peer?.getStats() ?? const <StatsReport>[],
    callId: () => _callId,
    output: () => audio?.output,
  );

  /// Hangups of calls that already ended here and are still on their way
  /// to the peer.
  int _finalSignals = 0;

  /// True while the last signal of an ended call is being sent. WHY the
  /// hub must know (review 1 of 1.9.0): the call state is `ended` as soon
  /// as media is released, and a phone in the background parks its hub
  /// the moment no call holds it. The hangup was then sent into a closing
  /// connection, and the other phone stayed in the call with a live
  /// microphone. See [callHoldsHub].
  bool get sendingFinalSignal => _finalSignals > 0;

  /// The longest a final signal may hold the hub.
  static const finalSignalTimeout = Duration(seconds: 10);
  /// Diagnostic switch (Settings → Diagnostics): when true, new calls use
  /// `iceTransportPolicy: relay`, so media can only flow through TURN. Used to
  /// prove the TURN provider really relays audio/video. Deliberately kept in
  /// memory only — it resets on restart so nobody stays stuck on the slower,
  /// metered relay path by accident. Applies to the NEXT call, not a live one.
  bool forceIceRelay;

  /// True while a GROUP call is joining or running (group calls G14): an
  /// incoming 1:1 offer is then answered "busy" and no 1:1 call starts.
  /// Set by the app after both managers exist.
  bool Function()? otherCallActive;

  void setForceIceRelay(bool value) {
    if (forceIceRelay == value) return;
    forceIceRelay = value;
    notifyListeners();
  }
  final Future<RTCPeerConnection> Function(Map<String, dynamic>) _peerFactory;
  final Future<MediaStream> Function(Map<String, dynamic>) _mediaFactory;
  final RTCVideoRenderer Function() _rendererFactory;
  late StreamSubscription<Map<String, dynamic>> _subscription;
  Future<void> _signals = Future.value();
  RTCPeerConnection? _peer;
  MediaStream? _local;
  RTCVideoRenderer? localRenderer;
  RTCVideoRenderer? remoteRenderer;
  final _earlyIce = <RTCIceCandidate>[];
  final _localIce = <RTCIceCandidate>[];
  bool _remoteDescriptionSet = false;
  bool _localDescriptionSent = false;
  bool _disposed = false;
  int _generation = 0;
  Timer? _timeout;
  CallState _state = CallState.idle;
  CallState get state => _state;
  String? _remoteDeviceId;
  String? get remoteDeviceId => _remoteDeviceId;
  String? _offer;
  String? _callId;

  /// The id of the current call (outgoing or incoming), null when idle.
  String? get callId => _callId;

  /// Caller side: the server reported that the callee's phone is ringing
  /// through CallKit / a full-screen notification (call ringing spec R5).
  bool _remoteRinging = false;
  bool get isRemoteRinging => _remoteRinging;

  /// Incoming calls that ring in the system UI (CallKit / Android full-screen
  /// notification) instead of the in-app ringing screen; lowercase ids.
  final _systemCalls = <String>{};
  final _finishedCalls = <String>{};
  // H2: business-call bookkeeping, so a CallReport can be built when the
  // call ends. Null for an anonymous call throughout.
  String? _businessGroupId;
  String? get businessGroupId => _businessGroupId;
  String? _callRole; // 'caller' | 'callee'
  DateTime? _callStartedAt;
  bool _callConnectedOnce = false;
  final _callReports = StreamController<CallReport>.broadcast();
  Stream<CallReport> get callReports => _callReports.stream;
  bool get isIncoming => _offer != null && _state == CallState.ringing;

  /// The current incoming call rings in the system UI, so the app must not
  /// show its own ringing screen / notification for it.
  bool get ringsInSystemUi =>
      isIncoming && _systemCalls.contains(_callId?.toLowerCase());

  /// Marks [callId] as ringing in the system UI (spec section 2: an offer for
  /// a call that CallKit already reported takes the accept path, not the
  /// in-app ringing UI). May be called before the offer arrives.
  void markSystemCall(String callId) {
    if (_systemCalls.add(callId.toLowerCase())) {
      if (_systemCalls.length > 16) _systemCalls.remove(_systemCalls.first);
      notifyListeners();
    }
  }

  bool _isMuted = false;
  bool get isMuted => _isMuted;

  /// Remote media stream, kept so the speaker toggle can silence incoming
  /// audio without touching the peer connection.
  MediaStream? _remote;
  bool _isSpeakerMuted = false;
  bool get isSpeakerMuted => _isSpeakerMuted;
  bool _isCameraOff = false;
  bool get isCameraOff => _isCameraOff;
  bool _isVideo = false;
  bool get isVideo => _isVideo;
  CallError? _error;
  CallError? get error => _error;
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  bool _active(int generation) => !_disposed && generation == _generation;
  void _check(int generation) {
    if (!_active(generation)) throw _CancelledCall();
  }

  /// How long a call rings, on both sides (1.9.0: 60 s, was 45 s).
  static const ringTimeout = Duration(seconds: 60);

  /// Caller: TURN credentials, permission prompt and media before the offer.
  static const setupTimeout = Duration(seconds: 60);

  /// From the answer (caller) or the accept (callee) to connected media.
  static const connectTimeout = Duration(seconds: 45);

  /// One watchdog per phase. WHY not one clock for the whole call (the
  /// 1.8.1 defect): a single 45 s timer armed at `startCall` also counted
  /// the caller's TURN request and microphone prompt, so an offer that left
  /// late rang only for the rest, and a call accepted near the end was cut
  /// by the "no answer" timer while it was connecting.
  void _arm(String name, Duration wait, CallError error) {
    _timeout?.cancel();
    final generation = _generation;
    Diag.log('call', 'timer_arm', {
      'timer': name,
      'ms': wait,
      'call': Diag.call(_callId),
    });
    _timeout = Timer(wait, () {
      if (_active(generation) && _state != CallState.connected) {
        Diag.log('call', 'timer_fired', {
          'timer': name,
          'call': Diag.call(_callId),
        });
        unawaited(_fail(error, 'timeout_$name'));
      }
    });
  }

  void _setState(CallState next) {
    if (next == _state) return;
    Diag.log('call', 'state', {
      'from': _state,
      'to': next,
      'call': Diag.call(_callId),
    });
    _state = next;
  }

  /// Why the current call ends, for the diagnostic log only.
  String? _endCause;

  /// Ends the call because of a local [error]. The peer gets a plain
  /// `hangup` (never `declined`: nobody declined), media is released first.
  Future<void> _fail(CallError error, String cause) {
    _error = error;
    _endCause ??= cause;
    return endCall(reason: '');
  }

  Future<void> startCall(
    String targetDeviceId, {
    bool video = false,
    String? businessGroupId,
  }) async {
    if (_disposed || _state != CallState.idle && _state != CallState.ended) {
      return;
    }
    if (otherCallActive?.call() ?? false) {
      _error = CallError.cannotStart;
      throw StateError('busy_in_group_call');
    }
    final generation = ++_generation;
    _error = null;
    _remoteDeviceId = targetDeviceId;
    _callId = const Uuid().v4();
    _remoteRinging = false;
    _isVideo = video;
    _businessGroupId = businessGroupId;
    _setState(CallState.connecting);
    notifyListeners();
    Diag.log('call', 'out_start', {
      'call': Diag.call(_callId),
      'to': Diag.id(targetDeviceId),
      'video': video,
      'business': businessGroupId != null,
    });
    _arm('setup', setupTimeout, CallError.cannotStart);
    var offered = false;
    try {
      await _prepare(video, generation);
      _check(generation);
      final peer = _peer!;
      final offer = await peer.createOffer({});
      _check(generation);
      await peer.setLocalDescription(offer);
      _check(generation);
      // Set this before sending; the remote answer can beat invoke completion.
      _setState(CallState.ringing);
      // The ring window starts when the offer leaves, not at the tap.
      _arm('ring', ringTimeout, CallError.noAnswer);
      notifyListeners();
      offered = true;
      await _sendSignal(targetDeviceId, 'offer', offer.sdp!);
      _check(generation);
      // Only reached once the hub accepted the offer — a business rejection
      // (auditor_unavailable / not_a_business_member) throws out of the line
      // above, so no report is ever built for a call that never happened.
      _callRole = 'caller';
      _callStartedAt = DateTime.now();
      await _sendBufferedIce(generation);
    } on _CancelledCall {
      return;
    } catch (e, stack) {
      if (!_active(generation)) return;
      Diag.error('call_start_failed', e, stack);
      final message = e.toString();
      if (businessGroupId != null && message.contains('auditor_unavailable')) {
        _error = CallError.auditorUnavailable;
      } else if (businessGroupId != null &&
          message.contains('not_a_business_member')) {
        _error = CallError.notABusinessMember;
      } else {
        _error = CallError.cannotStart;
      }
      _endCause ??= 'start_failed';
      if (offered && _error == CallError.cannotStart) {
        // The invoke can fail AFTER the hub relayed the offer (the socket
        // was replaced meanwhile): the callee would ring on for a call
        // that no longer exists here. Best effort, like every hangup.
        await endCall(reason: '');
      } else {
        await _cleanup();
      }
      rethrow;
    }
  }

  Future<void> acceptCall() async {
    if (isIncoming) {
      await answerCall(_remoteDeviceId!, _offer!, video: _isVideo);
    }
  }

  Future<void> answerCall(
    String callerDeviceId,
    String offerSdp, {
    bool video = false,
  }) async {
    if (_remoteDeviceId != callerDeviceId || !isIncoming) return;
    final generation = _generation;
    _setState(CallState.connecting);
    _offer = null;
    // Accepted: the ring clock must not cut a call that is connecting.
    _arm('connect', connectTimeout, CallError.connectionFailed);
    notifyListeners();
    try {
      await _prepare(video, generation);
      _check(generation);
      final peer = _peer!;
      await peer.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));
      _check(generation);
      await _flushIce(generation);
      _check(generation);
      final answer = await peer.createAnswer({});
      _check(generation);
      await peer.setLocalDescription(answer);
      _check(generation);
      await _sendSignal(callerDeviceId, 'answer', answer.sdp!);
      _check(generation);
      await _sendBufferedIce(generation);
    } on _CancelledCall {
      return;
    } catch (e, stack) {
      if (!_active(generation)) return;
      Diag.error('call_accept_failed', e, stack);
      await _fail(CallError.cannotAccept, 'accept_failed');
    }
  }

  Future<void> _prepare(bool video, int generation) async {
    RTCPeerConnection? peer;
    MediaStream? media;
    RTCVideoRenderer? localVideo;
    RTCVideoRenderer? remoteVideo;
    var published = false;
    try {
      final credentials = await _api.getTurnCredentials(_signalR.deviceId);
      _check(generation);
      Diag.log('call', 'turn_ready', {'call': Diag.call(_callId)});
      final servers = <Map<String, dynamic>>[];
      final urls = credentials['urls'];
      if (urls is List && urls.isNotEmpty ||
          urls is String && urls.isNotEmpty) {
        servers.add({
          'urls': urls,
          'username': credentials['username'],
          'credential': credentials['credential'],
        });
      }
      final stun = credentials['stunUrls'];
      if (stun is List && stun.isNotEmpty) servers.add({'urls': stun});
      localVideo = _rendererFactory();
      remoteVideo = _rendererFactory();
      await localVideo.initialize();
      _check(generation);
      await remoteVideo.initialize();
      _check(generation);
      peer = await _peerFactory({
        'iceServers': servers,
        'sdpSemantics': 'unified-plan',
        if (forceIceRelay) 'iceTransportPolicy': 'relay',
      });
      _check(generation);
      peer.onIceCandidate = (candidate) {
        if (!_active(generation) || candidate.candidate == null) return;
        if (!_localDescriptionSent) {
          if (_localIce.length < 256) _localIce.add(candidate);
        } else {
          unawaited(_sendIce(candidate, generation));
        }
      };
      peer.onTrack = (event) {
        if (_active(generation) && event.streams.isNotEmpty) {
          _remote = event.streams.first;
          remoteRenderer?.srcObject = _remote;
          // Tracks can arrive after the user already tapped "speaker off".
          _applySpeakerMute();
        }
      };
      peer.onIceConnectionState = (state) {
        if (!_active(generation)) return;
        Diag.log('call', 'ice_state', {
          'ice': state.name.replaceFirst('RTCIceConnectionState', ''),
          'call': Diag.call(_callId),
        });
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          _timeout?.cancel();
          if (!_callConnectedOnce) {
            // CallKit activates the audio session at the answer: the
            // route chosen at media time is applied to that session.
            unawaited(audio?.reapply());
            _echo.start();
          }
          _setState(CallState.connected);
          _callConnectedOnce = true;
          notifyListeners();
        } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          unawaited(_fail(CallError.connectionFailed, 'ice_failed'));
        }
      };
      // Before the microphone opens: flutter_webrtc starts its Android
      // audio management with it and looks for a headset only then.
      await audio?.prepare();
      _check(generation);
      media = await _mediaFactory({
        // Explicit constraints, not `true` — some platforms (notably web)
        // don't turn on echo cancellation by default, which is the acoustic
        // echo/feedback loop reported in beta (speaker -> mic -> back to
        // remote peer). All three are supported by every getUserMedia
        // backend flutter_webrtc targets.
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': true,
        },
        // Without a size hint browsers and phones capture at the camera's
        // native resolution (often 720p/1080p), which stutters on mobile
        // uplinks and over a TURN relay (beta feedback 2026-09-18: "video is
        // choppy"). `ideal` is a preference, not a requirement, so a camera
        // that cannot do it still opens.
        'video': video
            ? {
                'facingMode': 'user',
                'width': {'ideal': 640},
                'height': {'ideal': 480},
                'frameRate': {'ideal': 24},
              }
            : false,
      });
      _check(generation);
      Diag.log('call', 'media_ready', {'call': Diag.call(_callId)});
      // Before a peer connection or a renderer gets them: see
      // [_applyLocalFlags].
      _applyLocalFlags(media);
      for (final track in media.getTracks()) {
        await peer.addTrack(track, media);
        _check(generation);
      }
      localVideo.srcObject = media;
      _peer = peer;
      _local = media;
      localRenderer = localVideo;
      remoteRenderer = remoteVideo;
      published = true;
      // Again: a toggle pressed while the tracks were being added found no
      // published stream to change.
      _applyLocalFlags();
      _audioBegun = audio != null;
      unawaited(audio?.begin(video: video));
      notifyListeners();
    } finally {
      // Until publication these resources belong to this preparation, never to
      // a later call which may already be running after cancellation.
      if (!published) await _release(peer, media, localVideo, remoteVideo);
    }
  }

  Future<void> _sendSignal(
    String target,
    String type,
    String payload, {
    String? callId,
  }) {
    final id = callId ?? _callId;
    if (id == null) return Future.value();
    return _sendRaw(target, type, payload, id, _businessGroupId);
  }

  /// Every signal of a business call (offer, ice, hangup, answer) carries
  /// the same businessGroupId, on both sides. See H1 for why this must be
  /// a separate hub method rather than a 4th CallSignal argument. The scope
  /// is a parameter because a hangup is sent after the cleanup cleared it.
  Future<void> _sendRaw(
    String target,
    String type,
    String payload,
    String callId,
    String? businessGroupId,
  ) {
    Diag.log('call', 'signal_out', {
      'type': Diag.oneOf(type, diagSignalTypes),
      'call': Diag.call(callId),
      'to': Diag.id(target),
      if (type == 'hangup' && payload.isNotEmpty)
        'reason': Diag.oneOf(payload, diagHangupReasons),
    });
    return _signalR.sendCallSignal(
      target,
      type,
      jsonEncode({'v': 1, 'callId': callId, 'payload': payload}),
      businessGroupId: businessGroupId,
    );
  }

  Future<void> _sendIce(RTCIceCandidate candidate, int generation) async {
    if (!_active(generation) || _remoteDeviceId == null) return;
    try {
      await _sendSignal(
        _remoteDeviceId!,
        'ice-candidate',
        '${candidate.candidate}|${candidate.sdpMid}|${candidate.sdpMLineIndex}',
      );
    } catch (_) {}
  }

  Future<void> _sendBufferedIce(int generation) async {
    _check(generation);
    _localDescriptionSent = true;
    final pending = List<RTCIceCandidate>.of(_localIce);
    _localIce.clear();
    for (final candidate in pending) {
      _check(generation);
      await _sendIce(candidate, generation);
    }
  }

  Future<void> _flushIce(int generation) async {
    _check(generation);
    _remoteDescriptionSet = true;
    final pending = List<RTCIceCandidate>.of(_earlyIce);
    _earlyIce.clear();
    for (final candidate in pending) {
      _check(generation);
      await _addCandidate(candidate);
    }
  }

  /// One candidate the peer connection refuses (a network family this
  /// device lacks, a duplicate) must not end the call: the others connect.
  Future<void> _addCandidate(RTCIceCandidate candidate) async {
    try {
      await _peer?.addCandidate(candidate);
    } catch (_) {
      Diag.log('call', 'ice_candidate_rejected', {'call': Diag.call(_callId)});
    }
  }

  Future<void> _handleSignal(Map<String, dynamic> data) async {
    if (_disposed) return;
    final sender = data['senderId'] as String?;
    final type = data['signalType'] as String?;
    final raw = data['payload'];
    if (raw is! String) return;
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map ||
        decoded['v'] != 1 ||
        decoded['payload'] is! String ||
        decoded['callId'] is! String) {
      return;
    }
    final callId = decoded['callId'] as String;
    if (!RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(callId)) {
      return;
    }
    final payload = decoded['payload'] as String;
    if (sender == null || type == null) return;
    // Type and reason are the PEER's words: only known ones are written,
    // anything else as `other` (a hangup payload could carry a name or any
    // text into the log and a bug report). ICE candidates too (type only):
    // "the other side sent none" is what a call that never connects looks
    // like, and outgoing ones were already logged (review 3 of 1.9.0).
    Diag.log('call', 'signal_in', {
      'type': Diag.oneOf(type, diagSignalTypes),
      'call': Diag.call(callId),
      'from': Diag.id(sender),
      if (type == 'hangup' && payload.isNotEmpty)
        'reason': Diag.oneOf(payload, diagHangupReasons),
    });
    if (type == 'offer') {
      if (_finishedCalls.contains(callId) || callId == _callId) return;
      if (_state != CallState.idle && _state != CallState.ended ||
          (otherCallActive?.call() ?? false)) {
        // The reply belongs to the OTHER caller's offer: its scope, and a
        // failure to send it must not end the call that is running.
        final scope = data['businessGroupId'];
        try {
          await _sendRaw(
            sender,
            'hangup',
            'busy',
            callId,
            scope is String ? scope : null,
          );
        } catch (_) {}
        return;
      }
      if (!payload.startsWith('v=0')) return;
      ++_generation;
      _remoteDeviceId = sender;
      _callId = callId;
      _offer = payload;
      _isVideo = payload.contains('m=video');
      _error = null;
      // The relayed event carries businessGroupId on the outer envelope
      // (never inside the encrypted-by-convention SDP payload) — null for an
      // anonymous call. This is what the answer/ice/hangup we send back use.
      final groupId = data['businessGroupId'];
      _businessGroupId = groupId is String ? groupId : null;
      _callRole = 'callee';
      _callStartedAt = DateTime.now();
      _callConnectedOnce = false;
      _setState(CallState.ringing);
      _arm('ring', ringTimeout, CallError.noAnswer);
      notifyListeners();
      return;
    }
    if (sender != _remoteDeviceId || callId != _callId) return;
    final generation = _generation;
    switch (type) {
      case 'answer':
        if (_peer != null && _offer == null && _state == CallState.ringing) {
          await _peer!.setRemoteDescription(
            RTCSessionDescription(payload, 'answer'),
          );
          _check(generation);
          await _flushIce(generation);
          _check(generation);
          if (_state != CallState.connected) {
            _setState(CallState.connecting);
            // Answered: from here only the connect watchdog may end it.
            _arm('connect', connectTimeout, CallError.connectionFailed);
          }
          notifyListeners();
        }
      case 'ice-candidate':
        final parts = payload.split('|');
        // An empty candidate is the end-of-candidates mark of some
        // browsers; flutter_webrtc throws on it on some platforms.
        if (parts.length != 3 || parts[0].isEmpty || _earlyIce.length >= 256) {
          return;
        }
        final candidate = RTCIceCandidate(
          parts[0],
          parts[1] == 'null' ? null : parts[1],
          int.tryParse(parts[2]),
        );
        if (_remoteDescriptionSet && _peer != null) {
          await _addCandidate(candidate);
        } else {
          _earlyIce.add(candidate);
        }
      case 'hangup':
        // R7: a decline from the callee's lock screen (or its in-app decline
        // button) carries the payload "declined".
        if (payload == 'declined' &&
            _offer == null &&
            _state == CallState.ringing) {
          _error = CallError.declined;
        }
        _endCause ??= 'remote_hangup';
        await _cleanup();
      case 'ringing':
        // R5: the callee is offline but its phone rings through a VoIP / ring
        // push. Keep ringing until answer, hangup or the ring timeout.
        if (_offer == null && _state == CallState.ringing && !_remoteRinging) {
          _remoteRinging = true;
          notifyListeners();
        }
      case 'cancelled':
        // R6: the caller gave up before this device received the offer.
        if (_offer != null && _state == CallState.ringing) {
          _endCause ??= 'remote_cancelled';
          await _cleanup();
        }
      case 'unavailable':
        // Server-generated reply to our offer: the callee has no live
        // connection, so ringing on would only end in the ring timeout.
        // Only meaningful for the caller while still ringing.
        if (_offer == null && _state == CallState.ringing) {
          _error = CallError.userOffline;
          _endCause ??= 'remote_unavailable';
          await _cleanup();
        }
    }
  }

  /// Redacted diagnostic for I03: which candidate type/protocol won, and for
  /// which call. Never returns SDP or IP addresses — those are personal
  /// network data and must not end up in logs or evidence files.
  Future<Map<String, String>?> getSelectedCandidateSummary() async {
    final peer = _peer;
    final callId = _callId;
    if (peer == null || callId == null) return null;
    final stats = await peer.getStats();
    final pair = stats.where(
      (r) =>
          r.type == 'candidate-pair' &&
          (r.values['state'] == 'succeeded' || r.values['nominated'] == true),
    );
    if (pair.isEmpty) return null;
    final localId = pair.first.values['localCandidateId'];
    final local = stats.where(
      (r) => r.type == 'local-candidate' && r.id == localId,
    );
    if (local.isEmpty) return null;
    final values = local.first.values;
    return {
      'type': '${values['candidateType']}',
      'protocol': '${values['protocol']}',
      'callId': callId,
    };
  }

  /// Ends the call from this side. [reason] is the hangup payload; by
  /// default an unanswered incoming call is `declined` (R7), so the caller
  /// can tell "declined" apart from a hang-up. A timeout or a failure
  /// passes an empty reason: nobody declined.
  Future<void> endCall({String? reason}) async {
    final target = _remoteDeviceId;
    final callId = _callId;
    final scope = _businessGroupId;
    final payload = reason ?? (isIncoming ? 'declined' : '');
    _endCause ??= payload.isEmpty ? 'local_hangup' : 'local_declined';
    final send = target != null && callId != null;
    // Counted BEFORE the cleanup notifies: its listeners park the hub of a
    // backgrounded phone at once when nothing holds it.
    if (send) _finalSignals++;
    // Detach immediately; slow network signalling must not keep media active.
    final cleanup = _cleanup();
    if (send) {
      try {
        await _sendRaw(
          target,
          'hangup',
          payload,
          callId,
          scope,
        ).timeout(finalSignalTimeout);
      } catch (_) {
      } finally {
        _finalSignals--;
        // The hub is free again: a backgrounded phone parks it now.
        notifyListeners();
      }
    }
    await cleanup;
  }

  /// Takes back [markSystemCall] when the system call UI could not be shown,
  /// so the in-app ringing screen and notification take the call.
  void unmarkSystemCall(String callId) {
    if (_systemCalls.remove(callId.toLowerCase())) notifyListeners();
  }

  /// Mute from the system call UI (CallKit / Android call notification).
  void setMuted(bool muted) {
    if (_isMuted != muted) toggleMute();
  }

  void toggleMute() {
    _isMuted = !_isMuted;
    _applyLocalFlags();
    notifyListeners();
  }

  void toggleCamera() {
    _isCameraOff = !_isCameraOff;
    _applyLocalFlags();
    notifyListeners();
  }

  /// The mic and camera switches as they are NOW, on [media] or on the
  /// published local stream. WHY: both switches are on the connecting
  /// screen while TURN credentials, the Bluetooth prompt (up to 30 s) and
  /// the media permission are still pending; pressed then they had no
  /// track to disable, and the tracks that arrived later were sent live
  /// while the screen said muted / camera off. Every local track passes
  /// through here before it reaches a peer connection or a renderer (same
  /// rule as GroupCallManager).
  void _applyLocalFlags([MediaStream? media]) {
    final stream = media ?? _local;
    if (stream == null) return;
    for (final track in stream.getAudioTracks()) {
      track.enabled = !_isMuted;
    }
    for (final track in stream.getVideoTracks()) {
      track.enabled = !_isCameraOff;
    }
  }

  /// Silences what we HEAR (the microphone toggle controls what we SEND).
  /// Disabling the remote audio tracks works identically on web and native,
  /// unlike per-platform speaker/volume APIs.
  void toggleSpeaker() {
    _isSpeakerMuted = !_isSpeakerMuted;
    _applySpeakerMute();
    notifyListeners();
  }

  void _applySpeakerMute() {
    for (final track in _remote?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !_isSpeakerMuted;
    }
  }

  /// H2: builds and emits the one [CallReport] for this call, if it was a
  /// business call that actually started (offer sent and accepted, or offer
  /// received). Must run before the fields it reads are cleared below.
  void _emitReportIfNeeded() {
    final groupId = _businessGroupId;
    final peer = _remoteDeviceId;
    final callId = _callId;
    final startedAt = _callStartedAt;
    final role = _callRole;
    if (groupId == null ||
        peer == null ||
        callId == null ||
        startedAt == null ||
        role == null) {
      return;
    }
    _callReports.add(
      CallReport(
        callId: callId,
        businessGroupId: groupId,
        role: role,
        peerDeviceId: peer,
        startedAt: startedAt,
        endedAt: DateTime.now(),
        media: _isVideo ? 'video' : 'audio',
        outcome: _deriveOutcome(),
      ),
    );
  }

  String _deriveOutcome() {
    if (_callConnectedOnce) return 'completed';
    switch (_error) {
      case CallError.noAnswer:
        return 'missed';
      case CallError.userOffline:
        return 'unavailable';
      case CallError.connectionFailed:
      case CallError.cannotStart:
      case CallError.cannotAccept:
        return 'failed';
      default:
        // Hung up by either side before connecting, with no recorded error:
        // the callee declined, or the caller gave up while still ringing.
        return 'rejected';
    }
  }

  Future<void> _cleanup() async {
    ++_generation;
    _timeout?.cancel();
    _echo.stop();
    if (_audioBegun) {
      _audioBegun = false;
      audio?.end();
    }
    if (_callId != null) {
      Diag.log('call', 'end', {
        'call': Diag.call(_callId),
        'cause': _endCause ?? 'cleanup',
        'state': _state,
        'error': _error,
        'connected': _callConnectedOnce,
      });
    }
    _endCause = null;
    _emitReportIfNeeded();
    _setState(CallState.ended);
    _offer = null;
    _remoteDescriptionSet = false;
    _localDescriptionSent = false;
    _earlyIce.clear();
    _localIce.clear();
    _remoteDeviceId = null;
    _businessGroupId = null;
    _callRole = null;
    _callStartedAt = null;
    _callConnectedOnce = false;
    final completedId = _callId;
    if (completedId != null) {
      _finishedCalls.add(completedId);
      if (_finishedCalls.length > 32) {
        _finishedCalls.remove(_finishedCalls.first);
      }
    }
    _callId = null;
    _remoteRinging = false;
    _isMuted = false;
    _isSpeakerMuted = false;
    _isCameraOff = false;
    _remote = null;
    final peer = _peer;
    _peer = null;
    final local = _local;
    _local = null;
    final localVideo = localRenderer;
    localRenderer = null;
    final remoteVideo = remoteRenderer;
    remoteRenderer = null;
    notifyListeners();
    await _release(peer, local, localVideo, remoteVideo);
  }

  Future<void> _release(
    RTCPeerConnection? peer,
    MediaStream? local,
    RTCVideoRenderer? localVideo,
    RTCVideoRenderer? remoteVideo,
  ) async {
    // Each native resource gets its cleanup attempt even if another fails.
    for (final track in local?.getTracks() ?? <MediaStreamTrack>[]) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await local?.dispose();
    } catch (_) {}
    try {
      await peer?.close();
    } catch (_) {}
    // close() alone leaks (review 5 of 1.8.0): flutter_webrtc frees the
    // native observer, and on Android stops its audio routing manager,
    // only in dispose(). Without it every finished call left the audio
    // route and native objects behind. Its own try: a close() that threw
    // must not skip it. Same order as GroupCallManager._releasePeer.
    try {
      await peer?.dispose();
    } catch (_) {}
    for (final renderer in [localVideo, remoteVideo]) {
      try {
        renderer?.srcObject = null;
        await renderer?.dispose();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    // Leaving a call by tearing the app's session down (account wipe,
    // restart of the services) is still leaving a call: the peer is told.
    final target = _remoteDeviceId;
    final callId = _callId;
    if (target != null &&
        callId != null &&
        _state != CallState.idle &&
        _state != CallState.ended) {
      unawaited(
        _sendRaw(
          target,
          'hangup',
          '',
          callId,
          _businessGroupId,
        ).catchError((Object _) {}),
      );
    }
    _disposed = true;
    _subscription.cancel();
    _timeout?.cancel();
    _endCause ??= 'disposed';
    unawaited(_cleanup());
    _callReports.close();
    super.dispose();
  }
}
