import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:calltype_core/network/api_client.dart';

import 'signalr_client.dart';

/// Group calls (spec docs/superpowers/specs/2026-11-08-group-calls.md).
///
/// Full mesh: one [RTCPeerConnection] per other participant. The server only
/// keeps the roster and relays offer/answer/ICE between participants, media
/// stay end-to-end encrypted by DTLS-SRTP like a 1:1 call.
///
/// Glare-free by construction (G9): a newcomer offers to everybody the
/// server listed in its `joined` event; existing participants only ever
/// answer. An `offer` from a peer always replaces any old connection to it.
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
    this.ringTimeout = const Duration(seconds: 45),
    this.aloneTimeout = const Duration(seconds: 60),
  }) : _signalR = signalRClient,
       _api = apiClient,
       _peerFactory = peerFactory ?? ((config) => createPeerConnection(config)),
       _mediaFactory =
           mediaFactory ??
           ((config) => navigator.mediaDevices.getUserMedia(config)),
       _rendererFactory = rendererFactory ?? RTCVideoRenderer.new {
    _subscriptions = [
      _signalR.onGroupCall.listen((e) => _serial(() => _onEvent(e))),
      _signalR.onGroupCallSignal.listen((e) => _serial(() => _onSignal(e))),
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

  /// The diagnostic "force TURN relay" switch of the 1:1 manager, so the
  /// acceptance test of relayed group calls uses the same switch.
  bool Function()? forceIceRelay;

  /// The identity of this device (the primary's id on a linked device).
  /// Null = this device is its own identity. A function because a device
  /// learns that it is a companion after the manager exists.
  String? Function()? selfIdentity;

  String get _me => _signalR.deviceId.toLowerCase();
  String get _myIdentity =>
      (selfIdentity?.call() ?? _signalR.deviceId).toLowerCase();

  final Duration ringTimeout;
  final Duration aloneTimeout;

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
  RTCVideoRenderer? _localRenderer;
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

  /// The call of [groupId] runs with ANOTHER device of this person in it:
  /// the banner says so and offers no Join (one device per person).
  bool joinedElsewhere(String groupId) {
    final info = _ongoing[groupId.toLowerCase()];
    if (info == null) return false;
    return info.participants.any(
      (d) => d != _me && info.identityOf(d) == _myIdentity,
    );
  }

  /// The member's profile name or handle; null until the members loaded.
  /// Asked with a DEVICE id; the name belongs to its identity.
  String? nameOf(String deviceId) => _names[identityOf(deviceId)];

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Every event and signal runs in arrival order, one at a time: a signal
  /// must never be handled while the `joined` before it still prepares media.
  void _serial(Future<void> Function() step) {
    _queue = _queue.then((_) => step()).catchError((Object _) {});
  }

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
    if (_incoming?.groupId == groupId) _clearIncoming();
    notifyListeners();
    unawaited(_loadNames(groupId));
    try {
      await invoke();
      return true;
    } catch (e) {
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
    final teardown = _teardown();
    if (groupId != null && callId != null) {
      try {
        await _signalR.leaveGroupCall(groupId, callId);
      } catch (_) {}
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
    for (final track in _local?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !_isMuted;
    }
    notifyListeners();
  }

  void toggleCamera() {
    _isCameraOff = !_isCameraOff;
    if (!_isCameraOff) _askedVideo = true;
    for (final track in _local?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !_isCameraOff;
    }
    notifyListeners();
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
    }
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
    _ongoing
      ..clear()
      ..addAll(running);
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
    _ringTimer?.cancel();
    _ringTimer = Timer(ringTimeout, () {
      if (_incoming?.callId == callId) {
        _clearIncoming();
        notifyListeners();
      }
    });
    unawaited(_loadNames(groupId));
    notifyListeners();
  }

  void _clearIncoming() {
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
    _ongoing[groupId] = info;
    _afterRoster(info);
    if (_phase == GroupCallPhase.active && _callId == callId) {
      _applyRoster(info.participants);
    }
    notifyListeners();
  }

  /// Drops the connection to everyone who left the roster (leave, removal,
  /// a lost connection after the server's grace).
  void _applyRoster(List<String> participants) {
    final me = _signalR.deviceId.toLowerCase();
    _roster = participants;
    for (final id in _peers.keys.toList()) {
      if (!participants.contains(id)) unawaited(_closePeer(id));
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
    if (_video && !_askedVideo && _local == null) _isCameraOff = true;
    _maxParticipants = info.maxParticipants;
    if (e['rang'] == false) _nobodyRung = true;
    final me = _signalR.deviceId.toLowerCase();
    if (!rejoin) _roster = [...others, me];
    _phase = GroupCallPhase.active;
    notifyListeners();
    if (_local == null) {
      try {
        await _prepareMedia(generation);
      } catch (_) {
        if (generation != _generation) return;
        _error = GroupCallError.cannotStart;
        await leave();
        return;
      }
    }
    if (generation != _generation) return;
    if (others.isEmpty && !rejoin) _armAloneTimer(callId);
    for (final id in others) {
      final existing = _peers[id];
      // A rejoin keeps connections that survived the signalling outage.
      if (existing?.connection != null && !existing!.failed) continue;
      try {
        await _offerTo(id, generation);
      } catch (_) {
        // One broken pair must not keep the newcomer from the others.
        _peers[id]?.failed = true;
        notifyListeners();
      }
      if (generation != _generation) return;
    }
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
    try {
      await _signalR.sendGroupCallSignal(
        groupId,
        callId,
        remoteId,
        type,
        payload,
      );
    } catch (_) {
      // The peer left between roster and send (not_in_group_call): the next
      // state removes it anyway.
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
    final media = await _mediaFactory({
      // Same echo handling as 1:1 calls (beta feedback on speaker echo).
      'audio': {
        'echoCancellation': true,
        'noiseSuppression': true,
        'autoGainControl': true,
      },
      // Smaller than 1:1 (640x480 @ 24): every frame is encoded once per
      // other participant in a mesh (spec section 6).
      'video': _video
          ? {
              'facingMode': 'user',
              'width': {'ideal': 480},
              'height': {'ideal': 360},
              'frameRate': {'ideal': 15},
            }
          : false,
    });
    // Before anything shows or sends them: see [_applyLocalFlags].
    _applyLocalFlags(media);
    RTCVideoRenderer? renderer;
    try {
      if (generation != _generation) throw StateError('cancelled');
      if (_video) {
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
    // Again: a toggle pressed while the renderer initialized.
    _applyLocalFlags(media);
    _local = media;
    _localRenderer = renderer;
    notifyListeners();
  }

  /// The mic and camera switches as they are NOW, on tracks that were just
  /// acquired. WHY: the toggles are on screen while TURN credentials and
  /// the media permission are still pending; pressed then they had no
  /// track to disable, and the tracks that arrived later were live while
  /// the screen said muted / camera off. Every local track passes through
  /// here before it reaches a renderer or a peer connection.
  void _applyLocalFlags(MediaStream media) {
    for (final track in media.getAudioTracks()) {
      track.enabled = !_isMuted;
    }
    for (final track in media.getVideoTracks()) {
      track.enabled = !_isCameraOff;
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
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        peer.connected = true;
        peer.failed = false;
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        // No ICE restart in v1 (spec section 6): the tile says so, a leave
        // and rejoin rebuilds the pair.
        peer.connected = false;
        peer.failed = true;
      }
      notifyListeners();
    };
    for (final track in _local!.getTracks()) {
      await connection.addTrack(track, _local!);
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
    _aloneTimer?.cancel();
    _aloneTimer = null;
    final wasIn = _phase != GroupCallPhase.idle;
    _phase = wasIn ? GroupCallPhase.ended : GroupCallPhase.idle;
    final peers = _peers.values.toList();
    _peers.clear();
    final local = _local;
    final localRenderer = _localRenderer;
    _local = null;
    _localRenderer = null;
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
        final name = m.displayName ?? m.userHandle;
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
