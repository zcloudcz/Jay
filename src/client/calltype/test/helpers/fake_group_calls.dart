import 'dart:async';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Hub fake for group calls: records every invocation and lets a test
/// inject `GroupCall` / `GroupCallSignal` events. Device id `me`.
class FakeGroupCallHub extends SignalRClient {
  FakeGroupCallHub({super.deviceId = 'me'}) : super(baseUrl: 'http://unused');

  final events = StreamController<Map<String, dynamic>>.broadcast();
  final signals = StreamController<Map<String, dynamic>>.broadcast();
  final invocations = <List<Object>>[];

  /// Next start/join throws this text (the hub's HubException code).
  String? rejectWith;

  @override
  Stream<Map<String, dynamic>> get onGroupCall => events.stream;
  @override
  Stream<Map<String, dynamic>> get onGroupCallSignal => signals.stream;
  @override
  Stream<Map<String, dynamic>> get onCallSignal => const Stream.empty();

  void _reject() {
    final error = rejectWith;
    rejectWith = null;
    if (error != null) throw Exception('HubException: $error');
  }

  @override
  Future<void> startGroupCall(String groupId, {required bool video}) async {
    invocations.add(['StartGroupCall', groupId, video]);
    _reject();
  }

  @override
  Future<void> joinGroupCall(String groupId, String callId) async {
    invocations.add(['JoinGroupCall', groupId, callId]);
    _reject();
  }

  @override
  Future<void> leaveGroupCall(String groupId, String callId) async =>
      invocations.add(['LeaveGroupCall', groupId, callId]);

  @override
  Future<void> requestGroupCalls() async =>
      invocations.add(['RequestGroupCalls']);

  @override
  Future<void> sendGroupCallSignal(
    String groupId,
    String callId,
    String targetDeviceId,
    String signalType,
    String payload,
  ) async =>
      invocations.add(['GroupCallSignal', targetDeviceId, signalType, payload]);

  /// The signals sent, as `target:type`.
  List<String> get sentSignals => [
    for (final i in invocations)
      if (i.first == 'GroupCallSignal') '${i[1]}:${i[2]}',
  ];
}

class FakeGroupCallApi extends ApiClient {
  FakeGroupCallApi() : super(baseUrl: 'http://unused');
  @override
  Future<Map<String, dynamic>> getTurnCredentials(String deviceId) async => {};
  @override
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async => [
    const GroupMemberInfo(deviceId: 'alice', displayName: 'Alice'),
    const GroupMemberInfo(deviceId: 'bob', displayName: 'Bob'),
  ];
}

class FakeTrack implements MediaStreamTrack {
  FakeTrack(this.kind);
  @override
  final String kind;
  bool stopped = false;
  @override
  bool enabled = true;
  @override
  Future<void> stop() async => stopped = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeStream implements MediaStream {
  FakeStream({bool video = false, bool audio = true})
    : audio = [if (audio) FakeTrack('audio')],
      videoTracks = [if (video) FakeTrack('video')];
  final List<FakeTrack> audio;
  final List<FakeTrack> videoTracks;
  bool disposed = false;
  @override
  List<MediaStreamTrack> getTracks() => [...audio, ...videoTracks];
  @override
  List<MediaStreamTrack> getAudioTracks() => audio;
  @override
  List<MediaStreamTrack> getVideoTracks() => videoTracks;
  @override
  Future<void> dispose() async => disposed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeRenderer implements RTCVideoRenderer {
  @override
  MediaStream? srcObject;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeSender implements RTCRtpSender {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeTransceiver implements RTCRtpTransceiver {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A peer connection that records what the manager did with it.
class FakePeer implements RTCPeerConnection {
  bool closed = false;
  bool disposed = false;
  String? remoteType;
  final added = <String?>[];
  int tracks = 0;

  /// Transceivers added without a track, as `kind:direction`
  /// (negotiation direction of media this side does not send).
  final receiveOnly = <String>[];
  @override
  Future<RTCRtpTransceiver> addTransceiver({
    MediaStreamTrack? track,
    RTCRtpMediaType? kind,
    RTCRtpTransceiverInit? init,
  }) async {
    receiveOnly.add('${kind?.name}:${init?.direction?.name}');
    return FakeTransceiver();
  }

  @override
  void Function(RTCIceCandidate)? onIceCandidate;
  @override
  void Function(RTCTrackEvent)? onTrack;
  @override
  void Function(RTCIceConnectionState)? onIceConnectionState;
  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async => RTCSessionDescription('v=0 offer', 'offer');
  @override
  Future<RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async => RTCSessionDescription('v=0 answer', 'answer');
  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    // Real stacks start gathering here; the candidate must wait for the
    // offer/answer to be sent.
    onIceCandidate?.call(RTCIceCandidate('cand', '0', 0));
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    remoteType = description.type;
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async =>
      added.add(candidate.candidate);
  @override
  Future<RTCRtpSender> addTrack(
    MediaStreamTrack track, [
    MediaStream? stream,
  ]) async {
    tracks++;
    return FakeSender();
  }

  @override
  Future<List<RTCRtpSender>> getSenders() async => [];
  @override
  Future<void> close() async => closed = true;
  @override
  Future<void> dispose() async => disposed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
