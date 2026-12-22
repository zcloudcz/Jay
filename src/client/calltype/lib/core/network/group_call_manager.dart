import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:calltype_core/network/api_client.dart';

import '../diag/diag.dart';
import 'call_audio.dart';
import 'webrtc_manager.dart' show WebRTCManager;
import 'signalr_client.dart';

/// Group calls (spec docs/superpowers/specs/2026-11-08-group-calls.md).
///
/// Full mesh: one [RTCPeerConnection] per other participant. The server only
/// keeps the roster and relays offer/answer/ICE between participants, media
/// stay end-to-end encrypted by DTLS-SRTP like a 1:1 call.
///
/// Glare-free by construction (G9): a newcomer offers to everybody the
/// server listed in its `joined` event; existing participants answer. An
/// `offer` from a peer always replaces any old connection to it.
///
/// One way to repair or change a pair: a fresh offer. A device that turned
/// its camera on, or that came back from a signalling outage with a pair
/// that never connected, offers again. Two such offers can cross (both
/// sides then hold an answering connection nobody answers), and an offer or
/// answer can be lost: a pair that is not connected [pairTimeout] after its
/// last attempt is offered again by the device with the LOWER id, a few
/// times. That one rule heals every such case without a new signal type.
/// The other device waits just as long and then shows the pair as failed
/// too, so no tile stays "connecting" for good on either side.
///
/// Devices and identities: the mesh runs between DEVICES (`deviceId`), a
/// person is an IDENTITY (`identityId`, the primary device id). Any device
/// of a member may be in a call, one device per person. Names, "is this
/// me" and the ring are decided by identity.
///
/// Ordering: roster events carry a per-call `version`; an event older than
/// the last one applied is dropped (the broadcasts of two joins can overtake
/// each other), an ended call never comes back (`ended` with reason
/// `removed` is not the end of the call, only of this device's membership:
/// a newer roster brings the call back), and `sync` (the answer to
/// RequestGroupCalls) REPLACES the known calls, so a call that ended while
/// this device was offline or was lost in a server restart disappears.

/// Lifecycle of THIS device's participation.
enum GroupCallPhase { idle, joining, active, ended }

/// Why a group call could not start or stopped. Codes, not text: the screen
/// maps them to localized messages.
enum GroupCallError {
  cannotStart,
  full,
  ended,
  removed,
  nobodyJoined,
  busy,

  /// Another device of this person is in the call (`group_call_elsewhere`).
  elsewhere,

  /// The channel was archived: read only, no calls (`channel_archived`).
  archived,

  /// Another tab of this device entered a call of ANOTHER group, which took
  /// this device out of the call here (`ended` with reason `switched`).
  switched,
}

/// A call running in a group, as the last `state` event described it.
@immutable
class GroupCallInfo {
  const GroupCallInfo({
    required this.groupId,
    required this.callId,
    required this.video,
    required this.participants,
    required this.maxParticipants,
    this.identities = const {},
    this.version = 0,
  });

  final String groupId;
  final String callId;
  final bool video;

  /// The participating DEVICES, in join order.
  final List<String> participants;
  final int maxParticipants;

  /// Identity of each participating device (a device missing here is its
  /// own identity).
  final Map<String, String> identities;

  /// The server's roster version of this call; 0 when it sent none.
  final int version;

  String identityOf(String deviceId) => identities[deviceId] ?? deviceId;
}

/// A ring this device has not answered yet.
@immutable
class IncomingGroupCall {
  const IncomingGroupCall({
    required this.groupId,
    required this.callId,
    required this.callerId,
    required this.video,
  });

  final String groupId;
  final String callId;
  final String callerId;
  final bool video;
}

/// The connection to one other participant.
class GroupCallPeer {
  GroupCallPeer(this.deviceId);

  final String deviceId;
  RTCPeerConnection? connection;
  RTCVideoRenderer? renderer;
  MediaStream? stream;
  bool connected = false;
  bool failed = false;
  bool _remoteDescriptionSet = false;
  bool _localDescriptionSent = false;
  final _earlyIce = <RTCIceCandidate>[];
  final _localIce = <RTCIceCandidate>[];

  /// Whether a remote video track is being shown.
  bool get hasVideo =>
      renderer != null && (stream?.getVideoTracks().isNotEmpty ?? false);
}

class GroupCallManager extends ChangeNotifier {
  GroupCallManager({
    required SignalRClient signalRClient,
    required ApiClient apiClient,
    this.otherCallActive,
    this.forceIceRelay,
    this.selfIdentity,
    Future<RTCPeerConnection> Function(Map<String, dynamic>)? peerFactory,
    Future<MediaStream> Function(Map<String, dynamic>)? mediaFactory,
    RTCVideoRenderer Function()? rendererFactory,
    this.ringTimeout = const Duration(seconds: 60),
    this.aloneTimeout = const Duration(seconds: 60),
    this.pairTimeout = const Duration(seconds: 10),
    this.groupSeen,
    this.audio,
    this.nickname,
  }) : _signalR = signalRClient,
       _api = apiClient,
       _peerFactory = peerFactory ?? ((config) => createPeerConnection(config)),
       _mediaFactory =
           mediaFactory ??
           ((config) => navigator.mediaDevices.getUserMedia(config)),
       _rendererFactory = rendererFactory ?? RTCVideoRenderer.new {
    _subscriptions = [
      _signalR.onGroupCall.listen((e) => _serial(() => _onEvent(e))),
      _signalR.onGroupCallSignal.listen((e) => _needsMedia(() => _onSignal(e))),
    ];
  }

  final SignalRClient _signalR;
  final ApiClient _api;
  final Future<RTCPeerConnection> Function(Map<String, dynamic>) _peerFactory;
  final Future<MediaStream> Function(Map<String, dynamic>) _mediaFactory;
  final RTCVideoRenderer Function() _rendererFactory;

  /// True while a 1:1 call is ringing or running (G14). Set by the app after
  /// both managers exist, because each one asks the other.
  bool Function()? otherCallActive;

  /// Audio output of the call, shared with the 1:1 manager (E1).
  final CallAudioRouter? audio;
  bool _audioBegun = false;
  bool _audioConnected = false;
  late final _echo = EchoProbe(
    // The local audio source is the same towards every participant: the
    // first connected pair speaks for the call.
    stats: () async {
      for (final peer in _peers.values) {
        final connection = peer.connection;
        if (peer.connected && connection != null) {
          return connection.getStats();
        }
      }
      return const <StatsReport>[];
    },
    callId: () => _callId,
    output: () => audio?.output,
  );

  /// The viewer's own name for an identity (their contact nickname), read
  /// at every [nameOf]: the one naming rule of the app (MemberNames), so a
  /// call tile shows the same name as the member list, and a rename shows
  /// at once. Null: profile names only.
  final String? Function(String identityId)? nickname;

  /// The contact names changed: the tiles are built again.
  void namesChanged() => notifyListeners();

  int _finalSignals = 0;

  /// True while the `leave` of a call this device already left is being
  /// sent; the hub must stay up for it (see `callHoldsHub`).
  bool get sendingFinalSignal => _finalSignals > 0;

  /// The diagnostic "force TURN relay" switch of the 1:1 manager, so the
  /// acceptance test of relayed group calls uses the same switch.
  bool Function()? forceIceRelay;

  /// The identity of this device (the primary's id on a linked device).
  /// Null = this device is its own identity. A function because a device
  /// learns that it is a companion after the manager exists.
  String? Function()? selfIdentity;

  String get _me => _signalR.deviceId.toLowerCase();
  String get localIdentity => _myIdentity;
  String get _myIdentity =>
      (selfIdentity?.call() ?? _signalR.deviceId).toLowerCase();

  /// Called with the group id when a call of it rings here, is entered or
  /// is first heard of through a roster (`state`, `sync`).
  /// WHY: a call stores no message, so a group created a moment ago (no
  /// message yet) has no local conversation row; the app creates one, or
  /// the chat behind the call screen and the chat list do not know it.
  /// WHY rosters too: somebody just added to a group nobody wrote in, and
  /// every member of a group too big to ring, gets nothing but the roster;
  /// without a row there is no chat to show the banner and its Join in.
  void Function(String groupId)? groupSeen;

  final Duration ringTimeout;
  final Duration aloneTimeout;

  /// How long a pair may stay unconnected before it is offered again.
  final Duration pairTimeout;

  /// Offers of the repair rule per peer and call; then the tile says
  /// "failed" (two networks that cannot reach each other stay that way).
  static const _maxPairRepairs = 3;

  late final List<StreamSubscription<Map<String, dynamic>>> _subscriptions;
  Future<void> _queue = Future.value();
  bool _disposed = false;
  int _generation = 0;

  final _ongoing = <String, GroupCallInfo>{};
  final _names = <String, String>{};

  /// Identity of every device seen in a roster or ring: names are stored
  /// per identity (a member row is a person), tiles are per device.
  final _identityOf = <String, String>{};

  /// Last roster version applied per call, and the calls that ended
  /// (both bounded): what makes late and repeated events harmless.
  final _versions = <String, int>{};
  final _endedCalls = <String>{};

  /// True when the last call this device STARTED rang nobody (the group is
  /// above the server's ring limit): members only see the banner.
  bool _nobodyRung = false;
  bool get nobodyRung => _nobodyRung;
  IncomingGroupCall? _incoming;

  /// Calls that already rang here (bounded): a declined or timed-out ring
  /// never comes back for the same call.
  final _rang = <String>{};
  Timer? _ringTimer;
  Timer? _aloneTimer;

  GroupCallPhase _phase = GroupCallPhase.idle;
  String? _groupId;
  String? _callId;
  bool _video = false;

  /// Whether the user requested video on entry or later enabled the
  /// camera. The running call's kind wins over it, the camera does not:
  /// see [_onJoined].
  bool _askedVideo = false;
  int _maxParticipants = 0;
  List<String> _roster = const [];
  final _peers = <String, GroupCallPeer>{};
  List<Map<String, dynamic>> _iceServers = const [];
  MediaStream? _local;

  /// The camera when it was opened AFTER the microphone (a voice entry
  /// into a video call asks for audio only). Its own stream: tracks are
  /// not moved between streams, the platforms tie a track to the stream it
  /// was captured with.
  MediaStream? _camera;
  bool _cameraPending = false;
  bool _cameraUnavailable = false;
  RTCVideoRenderer? _localRenderer;

  /// Pending media requests (the permission prompt): [_teardown] completes
  /// them, so a request nobody answers holds nothing up.
  final _mediaCancels = <Completer<void>>{};
  final _pairTimers = <String, Timer>{};
  final _pairRepairs = <String, int>{};

  /// Participants the server cut from this device (`drop`, a block): never
  /// offered to again in this call, also not by a rejoin.
  final _dropped = <String>{};

  /// Non-null while the local media of a call that was just entered are
  /// still being acquired (TURN credentials, the permission prompt): the
  /// steps that need them, in arrival order. See [_needsMedia].
  List<Future<void> Function()>? _parked;

  /// Whom the pending entry offers to once its media are there.
  List<String> _joinOthers = const [];
  bool _isMuted = false;
  bool _isCameraOff = false;
  bool _isSpeakerMuted = false;
  GroupCallError? _error;

  GroupCallPhase get phase => _phase;
  bool get inCall =>
      _phase == GroupCallPhase.joining || _phase == GroupCallPhase.active;
  String? get groupId => _groupId;
  String? get callId => _callId;
  bool get isVideo => _video;
  int get maxParticipants => _maxParticipants;
  IncomingGroupCall? get incoming => _incoming;
  GroupCallError? get error => _error;
  bool get isMuted => _isMuted;
  bool get isCameraOff => _isCameraOff;

  /// Only the automatic camera-off choice needs an explanation.
  bool get cameraOffByDefault => _video && !_askedVideo && _isCameraOff;

  /// The user asked for the camera and it could not be opened (no camera,
  /// permission denied): the call goes on by voice, the screen says why
  /// the switch fell back.
  bool get cameraUnavailable => _cameraUnavailable;

  bool get isSpeakerMuted => _isSpeakerMuted;
  RTCVideoRenderer? get localRenderer => _localRenderer;

  /// The other participants, in join order (the server's roster).
  List<GroupCallPeer> get peers => [
    for (final id in _roster)
      if (id != _signalR.deviceId) _peers[id] ?? GroupCallPeer(id),
  ];

  /// The call running in [groupId], if any (chat banner, join late).
  GroupCallInfo? ongoingIn(String groupId) => _ongoing[groupId.toLowerCase()];

  /// The identity of a participating device (itself when unknown).
  String identityOf(String deviceId) {
    deviceId = deviceId.toLowerCase();
    return _identityOf[deviceId] ?? deviceId;
  }

  /// True for a device of this person (this device or a sibling).
  bool isMine(String deviceId) => identityOf(deviceId) == _myIdentity;

  /// The call of [groupId] runs with this person in it, but not HERE:
  /// another device of theirs, or this device in another browser tab (two
  /// tabs share the device id). The banner says so and offers no Join
  /// (one seat per person).
  bool joinedElsewhere(String groupId) {
    groupId = groupId.toLowerCase();
    final info = _ongoing[groupId];
    if (info == null) return false;
    final here = inCall && _groupId == groupId;
    return info.participants.any(
      (d) => info.identityOf(d) == _myIdentity && (d != _me || !here),
    );
  }

  /// The member's profile name or handle; null until the members loaded.
  /// Asked with a DEVICE id; the name belongs to its identity.
  String? nameOf(String deviceId) {
    final identity = identityOf(deviceId);
    return nickname?.call(identity) ?? _names[identity];
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Every event and signal runs in arrival order, one at a time: a signal
  /// must never be handled while the `joined` before it still prepares media.
  void _serial(Future<void> Function() step) {
    _queue = _queue.then((_) => step()).catchError((Object _) {});
  }

  /// A step that builds or feeds peer connections (signals, repairs): in
  /// the queue like everything else, but held back while the media of the
  /// entry are pending and run right after the entry's own offers. WHY the
  /// queue itself does not wait for the media any more: `getUserMedia`
  /// does not return while the permission prompt is open, and with the
  /// `joined` step waiting for it nothing behind it ran. Somebody removed
  /// meanwhile kept the prompt and never saw `ended`, and a starter whose
  /// call WAS joined never saw that roster and left as "nobody joined".
  /// Roster, ring, sync and end events need no media and are not held.
  void _needsMedia(Future<void> Function() step) => _serial(() async {
    final parked = _parked;
    if (parked != null) {
      parked.add(step);
      return;
    }
    await step();
  });

  bool _busyElsewhere() => otherCallActive?.call() ?? false;

  // -- Public actions --------------------------------------------------------

  /// Starts a call in [groupId] or joins the one already running there.
  /// False when it could not; [error] says why.
  Future<bool> start(String groupId, {required bool video}) => _enter(
    groupId.toLowerCase(),
    video,
    () => _signalR.startGroupCall(groupId, video: video),
  );

  /// Joins the running call [callId] in [groupId] (banner, incoming ring).
  Future<bool> join(String groupId, String callId) {
    groupId = groupId.toLowerCase();
    final known = _ongoing[groupId];
    final video = known?.video ?? (_incoming?.video ?? false);
    return _enter(
      groupId,
      video,
      () => _signalR.joinGroupCall(groupId, callId),
    );
  }

  Future<bool> acceptIncoming() async {
    final ring = _incoming;
    if (ring == null) return false;
    return join(ring.groupId, ring.callId);
  }

  void declineIncoming() {
    if (_incoming == null) return;
    _clearIncoming();
    notifyListeners();
  }

  Future<bool> _enter(
    String groupId,
    bool video,
    Future<void> Function() invoke,
  ) async {
    if (_disposed) return false;
    if (inCall && _groupId == groupId) return true;
    if (inCall || _busyElsewhere()) {
      _error = GroupCallError.busy;
      notifyListeners();
      return false;
    }
    ++_generation;
    _phase = GroupCallPhase.joining;
    _groupId = groupId;
    _callId = null;
    _video = video;
    _askedVideo = video;
    _roster = const [];
    _error = null;
    _nobodyRung = false;
    _cameraUnavailable = false;
    if (_incoming?.groupId == groupId) _clearIncoming();
    notifyListeners();
    groupSeen?.call(groupId);
    unawaited(_loadNames(groupId));
    Diag.log('gcall', 'enter', {'group': Diag.id(groupId), 'video': video});
    try {
      await invoke();
      return true;
    } catch (e, stack) {
      // The hub's refusal code (group_call_full, ...) is kept by the
      // log's own error filter; nothing else of the text is.
      Diag.error('gcall_enter_failed', e, stack);
      final message = e.toString();
      _error = message.contains('group_call_full')
          ? GroupCallError.full
          : message.contains('group_call_not_found')
          ? GroupCallError.ended
          : message.contains('group_call_elsewhere')
          ? GroupCallError.elsewhere
          : message.contains('channel_archived')
          ? GroupCallError.archived
          : message.contains('not_a_group_member')
          ? GroupCallError.removed
          : GroupCallError.cannotStart;
      await _teardown();
      return false;
    }
  }

  /// Leaves the call; it goes on for the others.
  Future<void> leave() async {
    final groupId = _groupId;
    final callId = _callId;
    Diag.log('gcall', 'leave', {'call': Diag.call(callId)});
    final send = groupId != null && callId != null;
    // Counted before the teardown notifies, like the 1:1 hangup: a phone
    // in the background parks its hub as soon as no call holds it, and
    // the others would keep this device in the call.
    if (send) _finalSignals++;
    final teardown = _teardown();
    if (send) {
      try {
        await _signalR
            .leaveGroupCall(groupId, callId)
            .timeout(WebRTCManager.finalSignalTimeout);
      } catch (_) {
      } finally {
        _finalSignals--;
        notifyListeners();
      }
    }
    await teardown;
  }

  /// After every SignalR (re)connect: refresh the banners and, when this
  /// device is in a call, rejoin it (G12) so the server keeps it in.
  Future<void> onConnected() async {
    try {
      await _signalR.requestGroupCalls();
    } catch (_) {}
    final groupId = _groupId;
    final callId = _callId;
    if (_phase != GroupCallPhase.active || groupId == null || callId == null) {
      return;
    }
    try {
      await _signalR.joinGroupCall(groupId, callId);
    } catch (e) {
      if (_callId != callId) return;
      _error = e.toString().contains('group_call_full')
          ? GroupCallError.full
          : GroupCallError.ended;
      await _teardown();
    }
  }

  void toggleMute() {
    _isMuted = !_isMuted;
    _applyLocalFlags();
    notifyListeners();
  }

  void toggleCamera() {
    _isCameraOff = !_isCameraOff;
    if (!_isCameraOff) {
      _askedVideo = true;
      _cameraUnavailable = false;
    }
    _applyLocalFlags();
    // The microphone is open but no camera was asked for yet (a voice
    // entry into a video call): it is opened now, on the user's request.
    // While the microphone is still pending, [_prepareMedia] does it.
    if (_local != null) _openCameraIfWanted(_generation);
    notifyListeners();
  }

  bool get _hasCamera =>
      _camera != null || (_local?.getVideoTracks().isNotEmpty ?? false);

  static const _cameraConstraints = <String, dynamic>{
    'facingMode': 'user',
    'width': {'ideal': 480},
    'height': {'ideal': 360},
    'frameRate': {'ideal': 15},
  };

  void _openCameraIfWanted(int generation) {
    if (!_video || _isCameraOff || _hasCamera || _cameraPending) return;
    _cameraPending = true;
    unawaited(
      _openCamera(generation).whenComplete(() => _cameraPending = false),
    );
  }

  /// Opens the camera during a call and offers again to everybody, so each
  /// pair gets the new track through the one path that sets a pair up
  /// (a fresh offer replaces the connection). Not in the event queue: the
  /// permission prompt may stay open for minutes.
  Future<void> _openCamera(int generation) async {
    MediaStream? camera;
    RTCVideoRenderer? renderer;
    try {
      camera = await _acquire({'audio': false, 'video': _cameraConstraints});
      if (camera.getVideoTracks().isEmpty) throw StateError('no camera');
      if (generation != _generation) throw StateError('cancelled');
      renderer = _rendererFactory();
      await renderer.initialize();
      renderer.srcObject = camera;
      if (generation != _generation || _local == null || _hasCamera) {
        throw StateError('cancelled');
      }
    } catch (_) {
      await _releaseMedia(camera, renderer);
      if (generation == _generation && !_hasCamera) {
        // No camera or no permission: the call goes on by voice and the
        // switch falls back, instead of a call that claims to send video.
        _isCameraOff = true;
        _cameraUnavailable = true;
        notifyListeners();
      }
      return;
    }
    _camera = camera;
    _localRenderer = renderer;
    // The switch may have been turned off again during the prompt.
    _applyLocalFlags();
    notifyListeners();
    _serial(() => _offerToAll(generation));
  }

  Future<void> _offerToAll(int generation) async {
    for (final id in List.of(_roster)) {
      if (generation != _generation || _phase != GroupCallPhase.active) return;
      if (id == _me || !_roster.contains(id)) continue;
      await _offerOrFail(id, generation);
    }
  }

  /// One broken pair must not keep this device from the others.
  Future<void> _offerOrFail(String id, int generation) async {
    try {
      await _offerTo(id, generation);
    } catch (_) {
      if (generation != _generation) return;
      _peers[id]?.failed = true;
      _watchPair(id);
      notifyListeners();
    }
  }

  /// Silences what we HEAR from everybody (the mic toggle controls what we
  /// send), same meaning as the 1:1 sound toggle.
  void toggleSpeaker() {
    _isSpeakerMuted = !_isSpeakerMuted;
    for (final peer in _peers.values) {
      _applySpeaker(peer);
    }
    notifyListeners();
  }

  void _applySpeaker(GroupCallPeer peer) {
    for (final track in peer.stream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !_isSpeakerMuted;
    }
  }

  /// What an `ended` event may say (the server's words, see [Diag.oneOf]).
  static const _endReasons = {'moved', 'switched', 'removed', 'ended'};

  // -- Server events ---------------------------------------------------------

  Future<void> _onEvent(Map<String, dynamic> e) async {
    if (_disposed) return;
    final type = e['type'];
    if (type == 'sync') {
      _onSync(e);
      return;
    }
    final rawGroup = e['groupId'];
    final rawCall = e['callId'];
    if (rawGroup is! String || rawCall is! String) return;
    // Server GUIDs are lowercase; normalized anyway because group ids also
    // come from local storage and routes.
    final groupId = rawGroup.toLowerCase();
    final callId = rawCall.toLowerCase();
    // An ended call never comes back: a `state` or `ring` that was still
    // on its way when `ended` arrived would resurrect its banner.
    if (type != 'ended' && _endedCalls.contains(callId)) return;
    switch (type) {
      case 'ring':
        _onRing(e, groupId, callId);
      case 'joined':
        _noteVersion(callId, e);
        await _onJoined(e, groupId, callId);
      case 'state':
        if (_stale(callId, e)) return;
        _noteVersion(callId, e);
        _onState(e, groupId, callId);
      case 'ended':
        await _onEnded(e, groupId, callId);
      case 'drop':
        await _onDrop(e, groupId, callId);
    }
  }

  /// The server cut the pair with one participant: this person blocked
  /// them during the call (here or on another device of theirs). The
  /// connection is closed NOW, so nothing more is sent to or played from
  /// them; both stay in the call and the tile shows the failed state. No
  /// repair: the server drops every signal between the two.
  Future<void> _onDrop(
    Map<String, dynamic> e,
    String groupId,
    String callId,
  ) async {
    final raw = e['deviceId'];
    if (raw is! String || !inCall || _groupId != groupId) return;
    if (_callId != null && _callId != callId) return;
    final id = raw.toLowerCase();
    _pairTimers.remove(id)?.cancel();
    _pairRepairs[id] = _maxPairRepairs;
    _dropped.add(id);
    Diag.log('gcall', 'pair_dropped', {
      'call': Diag.call(callId),
      'peer': Diag.id(id),
    });
    await _closePeer(id);
    if (_roster.contains(id)) _peers[id] = GroupCallPeer(id)..failed = true;
    notifyListeners();
  }

  static int _versionOf(Map<String, dynamic> e) =>
      (e['version'] as num?)?.toInt() ?? 0;

  /// Older than what was already applied for this call. Equal is let
  /// through: `joined` and the `state` after it carry the same roster.
  bool _stale(String callId, Map<String, dynamic> e) {
    final version = _versionOf(e);
    return version > 0 && version < (_versions[callId] ?? 0);
  }

  void _noteVersion(String callId, Map<String, dynamic> e) {
    final version = _versionOf(e);
    if (version <= (_versions[callId] ?? 0)) return;
    _versions.remove(callId);
    _versions[callId] = version;
    if (_versions.length > 64) _versions.remove(_versions.keys.first);
  }

  /// Participants are `{deviceId, identityId}`; a bare id is a device that
  /// is its own identity.
  static (List<String>, Map<String, String>) _participants(Object? raw) {
    final devices = <String>[];
    final identities = <String, String>{};
    if (raw is List) {
      for (final p in raw) {
        if (p is String) {
          devices.add(p.toLowerCase());
        } else if (p is Map && p['deviceId'] is String) {
          final device = (p['deviceId'] as String).toLowerCase();
          devices.add(device);
          final identity = p['identityId'];
          if (identity is String) identities[device] = identity.toLowerCase();
        }
      }
    }
    return (devices, identities);
  }

  /// The answer to RequestGroupCalls: every call running in my groups and
  /// channels. It REPLACES what was known, so a banner of a call that ended
  /// while this device was offline (or died with a server restart) goes.
  void _onSync(Map<String, dynamic> e) {
    final calls = e['calls'];
    if (calls is! List) return;
    final running = <String, GroupCallInfo>{};
    for (final raw in calls) {
      if (raw is! Map) continue;
      final call = raw.cast<String, dynamic>();
      final groupId = call['groupId'], callId = call['callId'];
      if (groupId is! String || callId is! String) continue;
      final id = callId.toLowerCase();
      if (_endedCalls.contains(id)) continue;
      final known = _ongoing[groupId.toLowerCase()];
      // A snapshot older than a state that arrived meanwhile keeps the
      // newer roster.
      final info = known != null && known.callId == id && _stale(id, call)
          ? known
          : _info(call, groupId.toLowerCase(), id);
      _noteVersion(id, call);
      running[info.groupId] = info;
    }
    // Before the replace: only calls this device had not heard of.
    final discovered = [
      for (final info in running.values)
        if (_ongoing[info.groupId]?.callId != info.callId) info.groupId,
    ];
    _ongoing
      ..clear()
      ..addAll(running);
    discovered.forEach(_reportGroup);
    final ring = _incoming;
    if (ring != null && running[ring.groupId]?.callId != ring.callId) {
      _clearIncoming();
    }
    for (final info in running.values) {
      _afterRoster(info);
    }
    notifyListeners();
  }

  /// Consequences of a roster (state or sync) outside the peer mesh.
  void _afterRoster(GroupCallInfo info) {
    // My own identity answered on another device (or the call changed):
    // this device stops ringing.
    final ring = _incoming;
    if (ring != null &&
        ring.groupId == info.groupId &&
        (ring.callId != info.callId ||
            info.participants.any((d) => info.identityOf(d) == _myIdentity))) {
      _clearIncoming();
    }
    // The server lists THIS device in a call it is not in: a leave that
    // never reached the server, an app restart or a page reload during a
    // call. Without this the ghost holds a seat and keeps the call (and
    // everybody's banner) alive for as long as this device stays online.
    // The same roster is seen by a second browser tab while the first one
    // is in the call; the SERVER tells the two apart (it honours this
    // leave only when the connection the call lives on is gone).
    final here = inCall && _groupId == info.groupId;
    if (info.participants.contains(_me) && !here) {
      unawaited(
        _signalR
            .leaveGroupCall(info.groupId, info.callId)
            .catchError((Object _) {}),
      );
    }
  }

  void _onRing(Map<String, dynamic> e, String groupId, String callId) {
    final callerId = e['callerId'];
    if (callerId is! String) return;
    final callerIdentity = e['callerIdentityId'];
    if (callerIdentity is String) {
      _identityOf[callerId.toLowerCase()] = callerIdentity.toLowerCase();
    }
    // Already answered on another device of mine (the state beat the ring).
    if (joinedElsewhere(groupId)) return;
    // One call at a time (G14): no ring over a running call.
    if (inCall || _busyElsewhere() || !_rang.add(callId)) return;
    if (_rang.length > 32) _rang.remove(_rang.first);
    _incoming = IncomingGroupCall(
      groupId: groupId,
      callId: callId,
      callerId: callerId.toLowerCase(),
      video: e['video'] == true,
    );
    Diag.log('gcall', 'ring', {
      'call': Diag.call(callId),
      'group': Diag.id(groupId),
    });
    _ringTimer?.cancel();
    _ringTimer = Timer(ringTimeout, () {
      if (_incoming?.callId == callId) {
        Diag.log('gcall', 'ring_timeout', {'call': Diag.call(callId)});
        _clearIncoming();
        notifyListeners();
      }
    });
    groupSeen?.call(groupId);
    unawaited(_loadNames(groupId));
    notifyListeners();
  }

  void _clearIncoming() {
    if (_incoming != null) {
      Diag.log('gcall', 'ring_cleared', {'call': Diag.call(_incoming!.callId)});
    }
    _ringTimer?.cancel();
    _ringTimer = null;
    _incoming = null;
  }

  GroupCallInfo _info(Map<String, dynamic> e, String groupId, String callId) {
    final (devices, identities) = _participants(e['participants']);
    _identityOf.addAll(identities);
    if (_identityOf.length > 512) _identityOf.remove(_identityOf.keys.first);
    return GroupCallInfo(
      groupId: groupId,
      callId: callId,
      video: e['video'] == true,
      participants: devices,
      maxParticipants: (e['maxParticipants'] as num?)?.toInt() ?? 0,
      identities: identities,
      version: _versionOf(e),
    );
  }

  void _onState(Map<String, dynamic> e, String groupId, String callId) {
    final info = _info(e, groupId, callId);
    // Once per call, not per roster event: the app answers with a request.
    final discovered = _ongoing[groupId]?.callId != callId;
    _ongoing[groupId] = info;
    if (discovered) _reportGroup(groupId);
    _afterRoster(info);
    if (_phase == GroupCallPhase.active && _callId == callId) {
      _applyRoster(info.participants);
    }
    notifyListeners();
  }

  /// A callback of the app must never break the handling of a roster.
  void _reportGroup(String groupId) {
    try {
      groupSeen?.call(groupId);
    } catch (_) {}
  }

  /// Drops the connection to everyone who left the roster (leave, removal,
  /// a lost connection after the server's grace).
  void _applyRoster(List<String> participants) {
    final me = _signalR.deviceId.toLowerCase();
    _roster = participants;
    for (final id in _peers.keys.toList()) {
      if (!participants.contains(id)) unawaited(_closePeer(id));
    }
    for (final id in {..._pairTimers.keys, ..._pairRepairs.keys}) {
      if (!participants.contains(id)) _forgetPair(id);
    }
    // Somebody new: their offer is on its way. If it never comes (lost
    // with their connection), the repair rule offers instead.
    for (final id in participants) {
      if (id != me && _peers[id] == null && !_pairTimers.containsKey(id)) {
        _watchPair(id);
      }
    }
    if (participants.any((id) => id != me)) {
      _aloneTimer?.cancel();
      _aloneTimer = null;
    }
  }

  Future<void> _onJoined(
    Map<String, dynamic> e,
    String groupId,
    String callId,
  ) async {
    if (!inCall || _groupId != groupId) return;
    final generation = _generation;
    // `rejoined` (server): still in the roster, the others kept their
    // connections. A fresh join after the grace means they dropped theirs,
    // so ours are stale too.
    final rejoin =
        _phase == GroupCallPhase.active &&
        _callId == callId &&
        e['rejoined'] == true;
    if (!rejoin) {
      for (final id in _peers.keys.toList()) {
        await _closePeer(id);
      }
    }
    final info = _info(e, groupId, callId);
    final others = info.participants;
    _callId = callId;
    _video = info.video;
    // The call that already runs is a video call, but this person pressed
    // the telephone button (or joined a call whose kind was unknown): they
    // join it with the camera OFF and switch it on themselves. A camera is
    // never sent to others without having been asked for.
    // The camera is not even opened then (see [_prepareMedia]).
    if (_video && !_askedVideo && _local == null) _isCameraOff = true;
    _maxParticipants = info.maxParticipants;
    if (e['rang'] == false) _nobodyRung = true;
    final me = _signalR.deviceId.toLowerCase();
    if (!rejoin) _roster = [...others, me];
    _phase = GroupCallPhase.active;
    Diag.log('gcall', 'joined', {
      'call': Diag.call(callId),
      'others': others.length,
      'rejoin': rejoin,
      'video': _video,
      'media': _local != null,
    });
    notifyListeners();
    // Armed on admission, BEFORE the media: the call exists on the server
    // from now on and shows a banner to everybody. With the timer behind
    // the media, a permission prompt nobody answered kept an empty call
    // alive for good. The leave it triggers abandons the pending request.
    if (others.isEmpty && !rejoin) _armAloneTimer(callId);
    if (_parked != null) {
      // A second `joined` (a reconnect) while the media of the first are
      // still pending: the one request serves both.
      _joinOthers = others;
      return;
    }
    if (_local == null) {
      // NOT awaited: the queue goes on with roster and end events while
      // the permission prompt is open (see [_needsMedia]).
      _joinOthers = others;
      _parked = [];
      unawaited(_finishEntry(generation));
      return;
    }
    await _connect(others, generation);
  }

  /// The media of the entry, then (back in the queue) its offers and the
  /// steps that were held for them. Every part checks the generation: a
  /// leave, a removal or the end of the call meanwhile abandons it.
  Future<void> _finishEntry(int generation) async {
    try {
      await _prepareMedia(generation);
      Diag.log('gcall', 'media_ready', {'call': Diag.call(_callId)});
    } catch (e, stack) {
      if (generation != _generation) return;
      Diag.error('gcall_media_failed', e, stack);
      _parked = null;
      _error = GroupCallError.cannotStart;
      await leave();
      return;
    }
    if (generation != _generation) return;
    _serial(() async {
      if (generation != _generation) return;
      final parked = _parked ?? const [];
      _parked = null;
      // Only who is still there: somebody may have left during the prompt.
      // Who joined meanwhile offers to us.
      await _connect(_joinOthers.where(_roster.contains).toList(), generation);
      for (final step in parked) {
        if (generation != _generation) return;
        await step();
      }
    });
  }

  Future<void> _connect(List<String> others, int generation) async {
    if (generation != _generation) return;
    for (final id in others) {
      // Cut by the server (a block): its signals are dropped anyway.
      if (_dropped.contains(id)) continue;
      final existing = _peers[id];
      // A rejoin keeps the connections that survived the signalling
      // outage, the CONNECTED ones. A pair that was still being set up is
      // offered again: its answer (or the offer we never saw) may have
      // been lost with the connection, and nothing would ever finish it.
      if (existing != null && existing.connected && !existing.failed) continue;
      await _offerOrFail(id, generation);
      if (generation != _generation) return;
    }
  }

  // -- Pair repair -----------------------------------------------------------

  /// (Re)starts the wait for the pair with [id] to connect.
  void _watchPair(String id) {
    _pairTimers[id]?.cancel();
    _pairTimers[id] = Timer(pairTimeout, () {
      _pairTimers.remove(id);
      _needsMedia(() => _repairPair(id));
    });
  }

  void _forgetPair(String id) {
    _pairTimers.remove(id)?.cancel();
    _pairRepairs.remove(id);
    _dropped.remove(id);
  }

  /// The pair with [id] did not connect in time: crossed offers, a lost
  /// offer or answer, failed ICE. The device with the lower id offers
  /// again (ONE side, or the two repairs would cross like the offers did);
  /// the other side answers, as it answers any offer.
  ///
  /// BOTH sides count the same rounds and end in "failed". WHY the higher
  /// id too: when the signals of a pair are dropped without a word (the
  /// server does that between a blocked pair) or the other device is
  /// stuck, no offer ever reaches it, and its tile said "connecting" for
  /// as long as the call ran. An offer that does arrive later still
  /// connects the pair and clears the failed state.
  Future<void> _repairPair(String id) async {
    if (_disposed || _phase != GroupCallPhase.active || _local == null) return;
    if (!_roster.contains(id)) return;
    final peer = _peers[id];
    if (peer != null && peer.connected && !peer.failed) return;
    final repairs = _pairRepairs[id] ?? 0;
    Diag.log('gcall', 'pair_repair', {
      'call': Diag.call(_callId),
      'peer': Diag.id(id),
      'round': repairs,
      'gave_up': repairs >= _maxPairRepairs,
    });
    if (repairs >= _maxPairRepairs) {
      // A tile of its own when no offer ever came: [peers] hands out a
      // fresh object per read otherwise, and the state would be lost.
      final tile = _peers[id] ??= GroupCallPeer(id);
      if (!tile.failed) {
        tile.failed = true;
        notifyListeners();
      }
      return;
    }
    _pairRepairs[id] = repairs + 1;
    if (_me.compareTo(id) > 0) {
      // The other side offers; this one only waits another round.
      _watchPair(id);
      return;
    }
    await _offerOrFail(id, _generation);
  }

  void _armAloneTimer(String callId) {
    _aloneTimer?.cancel();
    _aloneTimer = Timer(aloneTimeout, () {
      final me = _signalR.deviceId.toLowerCase();
      if (_callId == callId && _roster.every((id) => id == me)) {
        _error = GroupCallError.nobodyJoined;
        unawaited(leave());
      }
    });
  }

  Future<void> _onEnded(
    Map<String, dynamic> e,
    String groupId,
    String callId,
  ) async {
    if (_callId == callId || _incoming?.callId == callId) {
      Diag.log('gcall', 'ended', {
        'call': Diag.call(callId),
        'reason': Diag.oneOf(e['reason'], _endReasons),
        'phase': _phase,
      });
    }
    if (e['reason'] == 'moved') {
      // Sent to this connection only: the call goes on and this device is
      // still in it, but in another tab, which took the seat (a call
      // button pressed there). This tab must stop capturing; the call is
      // neither over nor left, so no leave is sent and the banner stays
      // ("in this call elsewhere", from the next roster).
      if (_callId == callId) {
        _error = GroupCallError.elsewhere;
        await _teardown();
      }
      return;
    }
    if (e['reason'] == 'switched') {
      // Sent to this connection only: another tab of this device entered a
      // call of ANOTHER group, and one device is in one call, so the server
      // took it out of this one. The call goes on for the others (its
      // banner stays and offers Join again), but the roster that follows
      // only lacks this device, which stops nothing: without this event
      // the tab would keep its microphone, camera and peer connections
      // open in a call it is no longer part of. No leave: the seat is gone.
      final joiningHere =
          _phase == GroupCallPhase.joining && _groupId == groupId;
      if (_callId == callId || joiningHere) {
        _error = GroupCallError.switched;
        await _teardown();
      }
      return;
    }
    final removed = e['reason'] == 'removed';
    if (removed) {
      // Not the end of the CALL: this device left its audience, the call
      // runs on. Somebody removed and added back during the call gets its
      // roster again (state, sync) and may join; only rosters from before
      // the removal stay out, by their version.
      _noteVersion(callId, e);
    } else {
      _endedCalls.add(callId);
      if (_endedCalls.length > 64) _endedCalls.remove(_endedCalls.first);
      _versions.remove(callId);
    }
    if (_ongoing[groupId]?.callId == callId) _ongoing.remove(groupId);
    if (_incoming?.callId == callId) _clearIncoming();
    // Removed while still joining: the joined event will never come.
    final joiningHere = _phase == GroupCallPhase.joining && _groupId == groupId;
    if (_callId == callId || (removed && joiningHere)) {
      _error = removed ? GroupCallError.removed : null;
      await _teardown();
    }
    if (removed) _ongoing.remove(groupId);
    notifyListeners();
  }

  // -- Signals ---------------------------------------------------------------

  Future<void> _onSignal(Map<String, dynamic> e) async {
    if (_disposed || _phase != GroupCallPhase.active) return;
    final sender = (e['senderId'] as String?)?.toLowerCase();
    final type = e['signalType'];
    final payload = e['payload'];
    if ('${e['callId']}'.toLowerCase() != _callId ||
        '${e['groupId']}'.toLowerCase() != _groupId) {
      return;
    }
    if (sender == null || payload is! String || type is! String) return;
    if (sender == _signalR.deviceId.toLowerCase()) return;
    // The type is the PEER's word: only known ones are written.
    Diag.log('gcall', 'signal_in', {
      'type': Diag.oneOf(type, diagSignalTypes),
      'call': Diag.call(_callId),
      'from': Diag.id(sender),
    });
    final generation = _generation;
    switch (type) {
      case 'offer':
        await _answer(sender, payload, generation);
      case 'answer':
        final peer = _peers[sender];
        final connection = peer?.connection;
        if (peer == null || connection == null || peer._remoteDescriptionSet) {
          return;
        }
        await connection.setRemoteDescription(
          RTCSessionDescription(payload, 'answer'),
        );
        await _flushEarlyIce(peer);
        unawaited(_capVideoBitrate(connection));
      case 'ice-candidate':
        final parts = payload.split('|');
        if (parts.length != 3) return;
        final candidate = RTCIceCandidate(
          parts[0],
          parts[1] == 'null' ? null : parts[1],
          int.tryParse(parts[2]),
        );
        // ICE can only follow its offer (one hub connection keeps order),
        // but a candidate may still beat setRemoteDescription here.
        final peer = _peers.putIfAbsent(sender, () => GroupCallPeer(sender));
        final connection = peer.connection;
        if (connection != null && peer._remoteDescriptionSet) {
          await connection.addCandidate(candidate);
        } else if (peer._earlyIce.length < 256) {
          peer._earlyIce.add(candidate);
        }
    }
  }

  Future<void> _offerTo(String remoteId, int generation) async {
    final peer = await _createPeer(remoteId, generation);
    if (peer == null) return;
    final connection = peer.connection!;
    // A video call entered by voice sends no camera, but must still SEE
    // the others. An offer describes video only when the connection has a
    // video transceiver, and without a local video track there is none:
    // the cameras of everybody already in the call stayed black until
    // some later offer. A receive-only one asks for their video. (The
    // answering side needs nothing: it answers the offerer's video line.)
    if (_video && !_hasCamera) {
      try {
        await connection.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
        );
      } catch (_) {
        // The call still works by voice.
      }
    }
    final offer = await connection.createOffer({});
    await connection.setLocalDescription(offer);
    if (generation != _generation) return;
    await _send(remoteId, 'offer', offer.sdp!);
    await _flushLocalIce(peer);
  }

  Future<void> _answer(String remoteId, String sdp, int generation) async {
    final previous = _peers[remoteId];
    // Candidates that arrived before this offer belong to it; anything else
    // from an older connection is stale.
    final early = previous?.connection == null
        ? List.of(previous?._earlyIce ?? <RTCIceCandidate>[])
        : <RTCIceCandidate>[];
    final peer = await _createPeer(remoteId, generation);
    if (peer == null) return;
    peer._earlyIce.addAll(early);
    final connection = peer.connection!;
    await connection.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
    await _flushEarlyIce(peer);
    final answer = await connection.createAnswer({});
    await connection.setLocalDescription(answer);
    if (generation != _generation) return;
    await _send(remoteId, 'answer', answer.sdp!);
    await _flushLocalIce(peer);
    unawaited(_capVideoBitrate(connection));
  }

  Future<void> _flushEarlyIce(GroupCallPeer peer) async {
    peer._remoteDescriptionSet = true;
    final pending = List.of(peer._earlyIce);
    peer._earlyIce.clear();
    for (final candidate in pending) {
      await peer.connection?.addCandidate(candidate);
    }
  }

  Future<void> _flushLocalIce(GroupCallPeer peer) async {
    peer._localDescriptionSent = true;
    final pending = List.of(peer._localIce);
    peer._localIce.clear();
    for (final candidate in pending) {
      await _sendIce(peer.deviceId, candidate);
    }
  }

  Future<void> _sendIce(String remoteId, RTCIceCandidate candidate) => _send(
    remoteId,
    'ice-candidate',
    '${candidate.candidate}|${candidate.sdpMid}|${candidate.sdpMLineIndex}',
  );

  Future<void> _send(String remoteId, String type, String payload) async {
    final groupId = _groupId;
    final callId = _callId;
    if (groupId == null || callId == null) return;
    Diag.log('gcall', 'signal_out', {
      'type': Diag.oneOf(type, diagSignalTypes),
      'call': Diag.call(callId),
      'to': Diag.id(remoteId),
    });
    try {
      await _signalR.sendGroupCallSignal(
        groupId,
        callId,
        remoteId,
        type,
        payload,
      );
    } catch (e, stack) {
      // The peer left between roster and send (not_in_group_call): the next
      // state removes it anyway. Logged: a hub that is down looks the same
      // from here and is what a failed connection is made of.
      Diag.error('gcall_signal_failed', e, stack);
    }
  }

  /// Section 6 of the spec: 500 kbit/s per video sender keeps a 4-way mesh
  /// near 1.65 Mbit/s uplink. Best-effort: not every platform applies
  /// sender parameters, the capture size below is the fallback cap.
  Future<void> _capVideoBitrate(RTCPeerConnection connection) async {
    if (!_video) return;
    try {
      for (final sender in await connection.getSenders()) {
        if (sender.track?.kind != 'video') continue;
        final parameters = sender.parameters;
        final encodings = parameters.encodings;
        if (encodings == null || encodings.isEmpty) continue;
        for (final encoding in encodings) {
          encoding.maxBitrate = 500000;
        }
        await sender.setParameters(parameters);
      }
    } catch (_) {}
  }

  // -- Media and peers -------------------------------------------------------

  Future<void> _prepareMedia(int generation) async {
    final credentials = await _api.getTurnCredentials(_signalR.deviceId);
    final servers = <Map<String, dynamic>>[];
    final urls = credentials['urls'];
    if (urls is List && urls.isNotEmpty || urls is String && urls.isNotEmpty) {
      servers.add({
        'urls': urls,
        'username': credentials['username'],
        'credential': credentials['credential'],
      });
    }
    final stun = credentials['stunUrls'];
    if (stun is List && stun.isNotEmpty) servers.add({'urls': stun});
    if (generation != _generation) throw StateError('cancelled');
    // Before the microphone opens, as in a 1:1 call (Bluetooth access).
    await audio?.prepare();
    if (generation != _generation) throw StateError('cancelled');
    final media = await _acquire({
      // Same echo handling as 1:1 calls (beta feedback on speaker echo).
      'audio': {
        'echoCancellation': true,
        'noiseSuppression': true,
        'autoGainControl': true,
      },
      // Smaller than 1:1 (640x480 @ 24): every frame is encoded once per
      // other participant in a mesh (spec section 6).
      // The camera is asked for only when it is wanted NOW. WHY: one
      // request for microphone and camera fails as a whole on a desktop
      // without a webcam or when the camera permission is denied, and
      // somebody who pressed the telephone button on a running video call
      // could then not even join by voice. Wanted later, it is opened
      // then ([_openCamera]).
      'video': _video && !_isCameraOff ? _cameraConstraints : false,
    });
    // Before anything shows or sends them: see [_applyLocalFlags].
    _applyLocalFlags(media);
    RTCVideoRenderer? renderer;
    try {
      if (generation != _generation) throw StateError('cancelled');
      if (media.getVideoTracks().isNotEmpty) {
        renderer = _rendererFactory();
        await renderer.initialize();
        renderer.srcObject = media;
      }
      if (generation != _generation) throw StateError('cancelled');
    } catch (_) {
      await _releaseMedia(media, renderer);
      rethrow;
    }
    _iceServers = servers;
    _local = media;
    _localRenderer = renderer;
    _audioBegun = audio != null;
    unawaited(audio?.begin(video: _video));
    // Again: a toggle pressed while the renderer initialized.
    _applyLocalFlags();
    // The camera switch was turned on while only the microphone was asked.
    _openCameraIfWanted(generation);
    notifyListeners();
  }

  /// A media request that [_teardown] can abandon. WHY: `getUserMedia`
  /// does not return while the browser's permission prompt is open, and
  /// the `joined` that waits for it runs in the one event queue; somebody
  /// who left with the prompt unanswered got no ring, no banner update and
  /// no new call until they answered it. Tracks that arrive after the
  /// request was abandoned are stopped at once (no camera light left on).
  Future<MediaStream> _acquire(Map<String, dynamic> constraints) {
    final result = Completer<MediaStream>();
    final cancel = Completer<void>();
    _mediaCancels.add(cancel);
    _mediaFactory(constraints).then(
      (media) {
        _mediaCancels.remove(cancel);
        if (result.isCompleted) {
          unawaited(_releaseMedia(media, null));
        } else {
          result.complete(media);
        }
      },
      onError: (Object error, StackTrace stack) {
        _mediaCancels.remove(cancel);
        if (!result.isCompleted) result.completeError(error, stack);
      },
    );
    unawaited(
      cancel.future.then((_) {
        if (!result.isCompleted) result.completeError(StateError('cancelled'));
      }),
    );
    return result.future;
  }

  /// The mic and camera switches as they are NOW, on tracks that were just
  /// acquired. WHY: the toggles are on screen while TURN credentials and
  /// the media permission are still pending; pressed then they had no
  /// track to disable, and the tracks that arrived later were live while
  /// the screen said muted / camera off. Every local track passes through
  /// here before it reaches a renderer or a peer connection. Without
  /// [media]: every local track there is (the toggles).
  void _applyLocalFlags([MediaStream? media]) {
    for (final stream in media != null ? [media] : [_local, _camera].nonNulls) {
      for (final track in stream.getAudioTracks()) {
        track.enabled = !_isMuted;
      }
      for (final track in stream.getVideoTracks()) {
        track.enabled = !_isCameraOff;
      }
    }
  }

  Future<GroupCallPeer?> _createPeer(String remoteId, int generation) async {
    await _closePeer(remoteId);
    final connection = await _peerFactory({
      'iceServers': _iceServers,
      'sdpSemantics': 'unified-plan',
      if (forceIceRelay?.call() ?? false) 'iceTransportPolicy': 'relay',
    });
    // A renderer per peer for VOICE calls too, exactly like 1:1 calls: on
    // the web flutter_webrtc plays remote audio only through a renderer
    // (it creates the audio element when the renderer gets the stream), so
    // a voice group call without one is silent in the browser.
    final renderer = _rendererFactory();
    try {
      await renderer.initialize();
    } catch (_) {
      await _releasePeer(connection, renderer);
      rethrow;
    }
    if (generation != _generation || _local == null) {
      await _releasePeer(connection, renderer);
      return null;
    }
    final peer = GroupCallPeer(remoteId)
      ..connection = connection
      ..renderer = renderer;
    _peers[remoteId] = peer;
    _watchPair(remoteId);
    connection.onIceCandidate = (candidate) {
      if (generation != _generation || _peers[remoteId] != peer) return;
      if (candidate.candidate == null) return;
      if (peer._localDescriptionSent) {
        unawaited(_sendIce(remoteId, candidate));
      } else if (peer._localIce.length < 256) {
        peer._localIce.add(candidate);
      }
    };
    connection.onTrack = (event) {
      if (_peers[remoteId] != peer || event.streams.isEmpty) return;
      peer.stream = event.streams.first;
      peer.renderer?.srcObject = peer.stream;
      _applySpeaker(peer);
      notifyListeners();
    };
    connection.onIceConnectionState = (state) {
      if (_peers[remoteId] != peer) return;
      Diag.log('gcall', 'ice_state', {
        'ice': state.name.replaceFirst('RTCIceConnectionState', ''),
        'call': Diag.call(_callId),
        'peer': Diag.id(remoteId),
      });
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        peer.connected = true;
        peer.failed = false;
        _forgetPair(remoteId);
        if (!_audioConnected) {
          _audioConnected = true;
          unawaited(audio?.reapply());
          _echo.start();
        }
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        // No ICE restart in v1 (spec section 6): the tile says so, a leave
        // and rejoin rebuilds the pair.
        peer.connected = false;
        peer.failed = true;
        _watchPair(remoteId);
      }
      notifyListeners();
    };
    final local = _local!;
    // A camera opened later travels in the same remote stream as the
    // microphone: the other side shows one stream per person.
    final tracks = [...local.getTracks(), ...?_camera?.getVideoTracks()];
    for (final track in tracks) {
      await connection.addTrack(track, local);
    }
    notifyListeners();
    return peer;
  }

  Future<void> _closePeer(String remoteId) async {
    final peer = _peers.remove(remoteId);
    if (peer == null) return;
    notifyListeners();
    await _releasePeer(peer.connection, peer.renderer);
  }

  Future<void> _releasePeer(
    RTCPeerConnection? connection,
    RTCVideoRenderer? renderer,
  ) async {
    try {
      await connection?.close();
    } catch (_) {}
    // close() alone leaks: flutter_webrtc frees the native observers (and
    // on Android stops its audio switch manager) only in dispose(), and a
    // mesh call opens and closes a connection per participant and rejoin.
    try {
      await connection?.dispose();
    } catch (_) {}
    try {
      renderer?.srcObject = null;
      await renderer?.dispose();
    } catch (_) {}
  }

  Future<void> _releaseMedia(
    MediaStream? media,
    RTCVideoRenderer? renderer,
  ) async {
    for (final track in media?.getTracks() ?? <MediaStreamTrack>[]) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await media?.dispose();
    } catch (_) {}
    try {
      renderer?.srcObject = null;
      await renderer?.dispose();
    } catch (_) {}
  }

  Future<void> _teardown() async {
    ++_generation;
    _echo.stop();
    _audioConnected = false;
    if (_audioBegun) {
      _audioBegun = false;
      audio?.end();
    }
    _aloneTimer?.cancel();
    _aloneTimer = null;
    final wasIn = _phase != GroupCallPhase.idle;
    if (wasIn) {
      Diag.log('gcall', 'end', {
        'call': Diag.call(_callId),
        'from': _phase,
        'error': _error,
        'peers': _peers.length,
      });
    }
    _phase = wasIn ? GroupCallPhase.ended : GroupCallPhase.idle;
    final peers = _peers.values.toList();
    _peers.clear();
    final local = _local;
    final camera = _camera;
    final localRenderer = _localRenderer;
    _local = null;
    _camera = null;
    _localRenderer = null;
    for (final timer in _pairTimers.values) {
      timer.cancel();
    }
    _pairTimers.clear();
    _pairRepairs.clear();
    _dropped.clear();
    // Steps held for the media of this entry are dropped with it.
    _parked = null;
    _joinOthers = const [];
    // Whoever waits for a permission prompt stops waiting.
    for (final cancel in _mediaCancels.toList()) {
      if (!cancel.isCompleted) cancel.complete();
    }
    _mediaCancels.clear();
    _callId = null;
    _roster = const [];
    _isMuted = false;
    _isCameraOff = false;
    _isSpeakerMuted = false;
    _askedVideo = false;
    notifyListeners();
    for (final peer in peers) {
      await _releasePeer(peer.connection, peer.renderer);
    }
    await _releaseMedia(local, localRenderer);
    await _releaseMedia(camera, null);
  }

  /// Back to idle once the ended screen was closed, so the next call (and
  /// a ring) starts from a clean state.
  void reset() {
    if (inCall) return;
    _phase = GroupCallPhase.idle;
    _groupId = null;
    _error = null;
    notifyListeners();
  }

  Future<void> _loadNames(String groupId) async {
    try {
      final members = await _api.getGroupMemberInfos(groupId);
      for (final m in members) {
        // An empty profile name is no name (MemberNames rule).
        final profile = m.displayName?.trim() ?? '';
        final name = profile.isEmpty ? m.userHandle : profile;
        // The member row is the identity (primary device id).
        if (name != null && name.isNotEmpty) {
          _names[m.deviceId.toLowerCase()] = name;
        }
      }
      notifyListeners();
    } catch (_) {
      // Names are cosmetic; the tiles fall back to a short id.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    _ringTimer?.cancel();
    unawaited(_teardown());
    super.dispose();
  }
}
