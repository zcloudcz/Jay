// ---------------------------------------------------------------------------
// active_call.dart - the call in progress, for every screen of the app
// ---------------------------------------------------------------------------
// Requirement B5 (Jay 1.8.0; 1.7.0 review 6, P1): an ongoing 1:1 or group
// call must be reachable from ANYWHERE: a persistent "call in progress" bar
// with return-to-call and hang-up.
//
// WHY its own controller: until now the only ways back to a call were the
// chat row (group call banner) and the call screen itself. A user who left
// the group call screen and then deleted or left the chat, or whose members
// request failed, had a live microphone and nothing on screen to stop it.
// This controller therefore depends on NOTHING but the two call managers,
// which hold the media: no chat list, no member profiles, no database. If a
// manager says a call runs, the bar has a route back and a hang-up that
// works.
//
// The bar itself (widget, texts) lives in the app shell and only renders
// this state.
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/network/group_call_manager.dart';
import '../../core/network/webrtc_manager.dart';

enum ActiveCallKind { direct, group }

/// The call this device is in right now.
@immutable
class ActiveCall {
  const ActiveCall({
    required this.kind,
    required this.id,
    required this.video,
    required this.connected,
  });

  final ActiveCallKind kind;

  /// The remote device id (1:1) or the group id. A name for it is the
  /// bar's business and must be optional there: the chat may be gone.
  final String id;
  final bool video;

  /// False while the call is still being set up (ringing out, joining).
  final bool connected;

  /// The call screen of this call on the app router.
  String get route => switch (kind) {
    ActiveCallKind.direct => '/call/$id',
    ActiveCallKind.group => '/group-call/$id',
  };

  @override
  bool operator ==(Object other) =>
      other is ActiveCall &&
      other.kind == kind &&
      other.id == id &&
      other.video == video &&
      other.connected == connected;

  @override
  int get hashCode => Object.hash(kind, id, video, connected);
}

/// Whether a call needs the hub right now (its signalling runs over it),
/// so a push wake must not stop it (UiPushSync, iOS).
///
/// WHY not `state != CallState.idle` (review 2 of 1.8.0): a finished 1:1
/// call leaves the manager in `ended` until the next call, never back in
/// `idle`. After the first call of an app run the hub was therefore never
/// parked again: every push wake left a socket behind that iOS suspended,
/// the server took the device for online and sent no further pushes.
///
/// [ringing] (1.9.0, D8): a call that rings in the system UI and still
/// waits for its offer. The manager is idle then, but the offer arrives
/// over this very connection: parking it lost the call.
bool callHoldsHub({
  required WebRTCManager calls,
  required GroupCallManager groupCalls,
  bool ringing = false,
}) {
  if (ringing || groupCalls.inCall) return true;
  // A call that ended HERE while its hangup / leave is still being sent:
  // parking now would close the connection under it, and the other side
  // would stay in the call (review 1 of 1.9.0).
  if (calls.sendingFinalSignal || groupCalls.sendingFinalSignal) return true;
  return switch (calls.state) {
    CallState.idle || CallState.ended => false,
    CallState.ringing || CallState.connecting || CallState.connected => true,
  };
}

class ActiveCallController extends ChangeNotifier {
  ActiveCallController({
    required WebRTCManager calls,
    required GroupCallManager groupCalls,
  }) : _calls = calls,
       _groupCalls = groupCalls {
    _current = _read();
    _calls.addListener(_onChange);
    _groupCalls.addListener(_onChange);
  }

  final WebRTCManager _calls;
  final GroupCallManager _groupCalls;
  ActiveCall? _current;
  bool _disposed = false;

  /// The call in progress, null when there is none. An INCOMING call that
  /// still rings is not one: its ring screen owns accept and decline.
  ActiveCall? get current => _current;

  /// Whether the bar belongs on the screen at [path]: a call runs and
  /// [path] is not that call's own screen (which has the controls).
  bool visibleOn(String? path) {
    final call = _current;
    if (call == null) return false;
    if (path == null) return true;
    return Uri.tryParse(path)?.path.toLowerCase() != call.route.toLowerCase();
  }

  /// Ends the call for this device. Always stops microphone, camera and
  /// peer connections: both managers release their media before (and
  /// whatever becomes of) the signalling, and a failure of one manager
  /// never keeps the other from being stopped. Never throws.
  Future<void> hangUp() async {
    // Both, not only the one [current] names: this is the user's "stop
    // everything", and a manager with nothing running does nothing.
    final group = _groupCalls.inCall ? _guard(_groupCalls.leave) : null;
    final direct = _directActive ? _guard(_calls.endCall) : null;
    await group;
    await direct;
  }

  static Future<void> _guard(Future<void> Function() end) async {
    try {
      await end();
    } on Object {
      // The managers tear the media down first; nothing left to do here.
    }
  }

  bool get _directActive {
    final state = _calls.state;
    if (_calls.remoteDeviceId == null) return false;
    return state == CallState.connecting ||
        state == CallState.connected ||
        (state == CallState.ringing && !_calls.isIncoming);
  }

  ActiveCall? _read() {
    final groupId = _groupCalls.groupId;
    if (_groupCalls.inCall && groupId != null) {
      return ActiveCall(
        kind: ActiveCallKind.group,
        id: groupId,
        video: _groupCalls.isVideo,
        connected: _groupCalls.phase == GroupCallPhase.active,
      );
    }
    if (_directActive) {
      return ActiveCall(
        kind: ActiveCallKind.direct,
        id: _calls.remoteDeviceId!,
        video: _calls.isVideo,
        connected: _calls.state == CallState.connected,
      );
    }
    return null;
  }

  void _onChange() {
    final next = _read();
    if (next == _current) return;
    _current = next;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _calls.removeListener(_onChange);
    _groupCalls.removeListener(_onChange);
    super.dispose();
  }
}
