import 'dart:async';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/signalr_client.dart'
    show
        IdentityRelayUnsupported,
        NotIdentityDevice,
        NotOwnDevice,
        OwnDeviceRelayUnsupported,
        SilentMethodUnsupported;
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:dio/dio.dart';

// The spaces model is the core's in-memory server (package S08), shared on
// purpose: the app flows then run against exactly the refusal codes and
// derived memberships the core service tests pin.
import '../../../calltype_core/test/spaces/support/fake_space_server.dart';
import 'test_device.dart';

export '../../../calltype_core/test/spaces/support/fake_space_server.dart'
    show FakeSpaceServer, FakeSpaceApi, FakeSpace, FakeChannel, FakeDevice;

/// In-memory stand-in for the parts of the API and hub that multi-device
/// needs. Like the real server it stores device lists as opaque signed bytes
/// and never verifies them, and its fan-out completeness check mirrors
/// MessengerHub.FanoutAsync, so clients are tested against the real rules.
class FakeMultiDeviceServer {
  final devices = <String, TestDevice>{};

  /// primary id -> the GET /devices/{id}/device-list body.
  final lists = <String, Map<String, dynamic>>{};

  /// companion id -> primary id (the server's DeviceListMembers).
  final members = <String, String>{};
  final groups = <String, List<String>>{};
  final inboxes = <String, StreamController<Map<String, dynamic>>>{};

  /// Every device id a client asked the list for, in order.
  final deviceListRequests = <String>[];
  final hubs = <String, FakeHubClient>{};

  /// (companion, primary) pairs the companion consented to through the hub's
  /// LinkConsent; the real server keeps them in a cache for 10 minutes and
  /// PUT device-list demands one for every NEW companion.
  final consents = <(String, String)>{};
  final _services = <DeviceService>[];

  /// Spaces, channels, blobs, invites, staged rekey and capabilities
  /// (arch-spaces-channels.md 3.2), one model for every device.
  final spaceServer = FakeSpaceServer();

  /// When true, every space change sends `SpaceChanged {spaceId, reason}`
  /// to the hubs of every device of the members before and after it (3.3).
  /// Off by default so "every peer offline" is the normal case.
  bool spaceEvents = false;

  /// Registers [device] with the spaces model: its identity ([primary] for a
  /// companion), key bundle (signer resolution), bot flag and handle.
  /// Capabilities are published by the device itself (A20) at sync.
  Future<void> registerSpaceDevice(
    TestDevice device, {
    String? primary,
    bool isBot = false,
    String handle = 'CT-TEST-0000',
  }) async {
    spaceServer.devices[device.id] = FakeDevice(
      id: device.id,
      identity: primary ?? device.id,
      bundle: await device.keyBundle(includeOneTime: false),
      isBot: isBot,
      handle: handle,
    );
  }

  /// [deviceId]'s view of the spaces API.
  SpaceApi spaceApiFor(String deviceId) => _EventingSpaceApi(this, deviceId);

  /// Members of a standalone group, or of a channel (derived membership).
  List<String> groupMembers(String groupId) {
    final group = groups[groupId];
    if (group != null) return group;
    for (final s in spaceServer.spaces.values) {
      final c = s.channels[groupId];
      if (c != null) return c.members.toList();
    }
    throw StateError('unknown group $groupId');
  }

  /// `SpaceChanged` to every device of [identities].
  void emitSpaceChanged(
    String spaceId,
    Iterable<String> identities, {
    String reason = 'members',
  }) {
    for (final identity in identities.toSet()) {
      for (final device in devicesOf(identity)) {
        final hub = hubs[device]?.spaceChanged;
        if (hub != null && !hub.isClosed) {
          hub.add({'spaceId': spaceId, 'reason': reason});
        }
      }
    }
  }

  void add(TestDevice device) {
    devices[device.id] = device;
    inboxes[device.id] = StreamController<Map<String, dynamic>>();
  }

  String primaryOf(String deviceId) => members[deviceId] ?? deviceId;

  /// DeviceListChanged hints kept back per device ([holdListHints]): the
  /// hint is slower than the messages that follow the list write.
  final heldListHints = <String, List<Map<String, dynamic>>>{};

  void holdListHints(String deviceId) => heldListHints[deviceId] = [];

  void releaseListHints(String deviceId) {
    final hub = hubs[deviceId]?.listChanged;
    for (final hint in heldListHints.remove(deviceId) ?? const []) {
      if (hub != null && !hub.isClosed) hub.add(hint);
    }
  }

  Set<String> devicesOf(String identityId) => {
    identityId,
    for (final e in members.entries)
      if (e.value == identityId) e.key,
  };

  /// The GET body of [primaryId]'s list, signed by [signer], naming
  /// [entries] as (device id, device whose keys and consent go into the entry).
  Future<Map<String, dynamic>> signedList(
    TestDevice signer,
    String primaryId,
    int version,
    List<(String, TestDevice)> entries,
  ) async {
    final signed = await signDeviceList(
      primarySigningKey: await signer.keys.getSigningKeyPair(),
      list: DeviceList(
        primaryDeviceId: primaryId,
        version: version,
        devices: [
          for (final (id, owner) in entries)
            DeviceListEntry(
              deviceId: id,
              identityKey: await owner.keys.getPublicIdentityKey(),
              signingKey: (await owner.keys
                  .getSignedIdentityBundle())['signingKey']!,
              consentSig: await signDeviceLinkConsent(
                companionSigningKey: await owner.keys.getSigningKeyPair(),
                primaryDeviceId: primaryId,
                companionDeviceId: id,
              ),
            ),
        ],
      ),
    );
    return {
      'primaryDeviceId': primaryId,
      'version': version,
      'payload': signed.payload,
      'signature': signed.signature,
    };
  }

  /// [primary] signs a list of [companions], as a successful PUT would store it.
  Future<void> link(
    TestDevice primary,
    List<TestDevice> companions, {
    required int version,
  }) async => store(
    await signedList(primary, primary.id, version, [
      for (final c in companions) (c.id, c),
    ]),
  );

  /// What MessengerHub.LinkConsent records when [companion] consents.
  void recordConsent(String companion, String primary) =>
      consents.add((companion, primary));

  /// The HTTP 409 the real endpoint answers with.
  static DioException conflict(String primary, String error) {
    final request = RequestOptions(path: '/devices/$primary/device-list');
    return DioException(
      requestOptions: request,
      response: Response(
        requestOptions: request,
        statusCode: 409,
        data: {'error': error},
      ),
    );
  }

  void store(Map<String, dynamic> body) {
    final primary = body['primaryDeviceId'] as String;
    lists[primary] = body;
    // The spaces model resolves a caller to its identity at request time,
    // like the real server: a device linked (or removed) later changes
    // identity for the spaces API too.
    for (final e in members.entries) {
      if (e.value == primary) spaceServer.devices[e.key]?.identity = e.key;
    }
    members.removeWhere((_, p) => p == primary);
    for (final d in parseDeviceListPayload(body['payload'] as String).devices) {
      members[d.deviceId] = primary;
      spaceServer.devices[d.deviceId]?.identity = primary;
    }
  }

  /// A server before spec 2026-12-15-send-reliability B1: a fan-out whose
  /// required device set is empty is rejected instead of accepted.
  bool rejectEmptyFanout = false;

  /// MessengerHub.FanoutAsync: the declared devices must be exactly every
  /// device of the target identities and of the sender's own identity, minus
  /// the sending device; otherwise `device_list_stale:<required>`.
  void fanout({
    required String sender,
    required Set<String> identities,
    required String messageId,
    required Map<String, String> payloads,
    String? groupId,
  }) {
    final required = <String>{
      for (final identity in {...identities, primaryOf(sender)})
        ...devicesOf(identity),
    }..remove(sender);
    final declared = payloads.keys.toSet();
    if (declared.length != required.length || !declared.containsAll(required)) {
      throw Exception('HubException: device_list_stale:${required.join(',')}');
    }
    // The real hub: a call without payloads was an error until spec
    // 2026-12-15-send-reliability B1 (nobody has to get the message).
    if (payloads.isEmpty && rejectEmptyFanout) {
      throw Exception(
        'HubException: Fan-out payloads must target declared recipients',
      );
    }
    for (final entry in payloads.entries) {
      final envelope = {
        'senderId': sender,
        'messageId': messageId,
        'encryptedBody': entry.value,
        'groupId': groupId,
      };
      if (offline.contains(entry.key)) {
        // MessageQueueService: `ON CONFLICT DO NOTHING`, the FIRST stored
        // copy of a message id stays whatever a retry carries (pinned by
        // MessengerHubTests: a same-id resend never replaces ciphertext).
        queued.putIfAbsent((entry.key, messageId), () => envelope);
      } else {
        inboxes[entry.key]?.add(envelope);
      }
    }
  }

  /// Devices that are not connected: their copies wait in [queued] until
  /// [comeOnline].
  final offline = <String>{};
  final queued = <(String, String), Map<String, dynamic>>{};

  void comeOnline(String deviceId) {
    offline.remove(deviceId);
    for (final key in queued.keys.where((k) => k.$1 == deviceId).toList()) {
      inboxes[deviceId]?.add(queued.remove(key)!);
    }
  }

  /// Every (device, messageId) a fan-out leg stored, and every push the
  /// hub would send for it (an offline recipient of a plain call; own
  /// devices are never pushed). Arch-threads.md section 4: the real hub
  /// pushes again when a plain call repeats a stored message, so
  /// [pushes] keeps duplicates and tests assert there are none.
  final storedCopies = <(String, String)>{};
  final pushes = <(String, String)>[];

  /// One leg of a split group fan-out (SendReliableGroupFanout[Silent]
  /// with a declared device set): completeness is checked on [declared],
  /// only [payloads] are stored and delivered, a copy already stored is not
  /// delivered again.
  void fanoutPart({
    required String sender,
    required Set<String> identities,
    required String messageId,
    required Set<String> declared,
    required Map<String, String> payloads,
    required bool silent,
    String? groupId,
  }) {
    final required = <String>{
      for (final identity in {...identities, primaryOf(sender)})
        ...devicesOf(identity),
    }..remove(sender);
    if (declared.length != required.length || !declared.containsAll(required)) {
      throw Exception('HubException: device_list_stale:${required.join(',')}');
    }
    if (payloads.isEmpty || !declared.containsAll(payloads.keys)) {
      throw Exception(
        'HubException: Fan-out payloads must target declared recipients',
      );
    }
    final own = devicesOf(primaryOf(sender));
    for (final entry in payloads.entries) {
      if (!silent && !own.contains(entry.key)) {
        pushes.add((entry.key, messageId));
      }
      if (!storedCopies.add((entry.key, messageId))) continue;
      inboxes[entry.key]?.add({
        'senderId': sender,
        'messageId': messageId,
        'encryptedBody': entry.value,
        'groupId': groupId,
      });
    }
  }

  /// [device]'s view of device lists, against this server.
  DeviceDirectory directoryFor(TestDevice device) => DeviceDirectory(
    database: device.db,
    apiClient: FakeDeviceApi(this),
    selfDeviceId: device.id,
    selfSigningKey: () async =>
        (await device.keys.getSignedIdentityBundle())['signingKey']!,
    selfIdentityKey: device.keys.getPublicIdentityKey,
  );

  /// What a first message does before a list can be verified: a session with
  /// the primary, which pins its keys.
  Future<void> Function(String) pinFor(TestDevice device) => (id) async {
    if (!await device.sessions.hasSession(id)) {
      await device.sessions.initiateSession(id, await devices[id]!.keyBundle());
    }
  };

  /// An opened DeviceService for [device]; its hub is [hubs][device.id].
  Future<DeviceService> deviceServiceFor(TestDevice device) async {
    final hub = hubs[device.id] = FakeHubClient(this, device.id);
    final service = DeviceService(
      database: device.db,
      apiClient: FakeDeviceApi(this),
      keyManager: device.keys,
      sessionManager: device.sessions,
      signalRClient: hub,
    );
    await service.open(device.id);
    _services.add(service);
    return service;
  }

  Future<void> close() async {
    for (final service in _services) {
      service.dispose();
    }
    for (final hub in hubs.values) {
      hub.dispose();
    }
    // Not awaited: close() of a single-subscription controller that never
    // had a listener completes only when somebody listens, i.e. never.
    for (final inbox in inboxes.values) {
      unawaited(inbox.close());
    }
  }
}

class FakeDeviceApi extends ApiClient {
  FakeDeviceApi(this.server) : super(baseUrl: 'http://unused');
  final FakeMultiDeviceServer server;

  @override
  Future<Map<String, dynamic>> getKeyBundle(String deviceId) =>
      server.devices[deviceId]!.keyBundle();

  /// Runs while a device-list request is open (a stale repair paused on
  /// the network); shared by every instance, reset it in the test.
  static Future<void> Function()? duringDeviceList;

  @override
  Future<Map<String, dynamic>?> getDeviceList(String deviceId) async {
    server.deviceListRequests.add(deviceId);
    await duringDeviceList?.call();
    return server.lists[server.primaryOf(deviceId)];
  }

  /// Mirrors DeviceListEndpoints.PutDeviceList: version must grow, a device
  /// is in one identity only, listed devices must be registered, a NEW
  /// companion needs its LinkConsent, and old members, new members and the
  /// primary get a DeviceListChanged hint afterwards. Signatures are not
  /// checked (the real server does not either).
  @override
  Future<void> putDeviceList(
    String primaryDeviceId, {
    required String payload,
    required String signature,
  }) async {
    final list = parseDeviceListPayload(payload);
    final ids = [for (final d in list.devices) d.deviceId];
    final current = server.lists[primaryDeviceId]?['version'] as int?;
    if (current != null && list.version <= current) {
      throw FakeMultiDeviceServer.conflict(
        primaryDeviceId,
        'device_list_version_conflict',
      );
    }
    if (server.members.containsKey(primaryDeviceId)) {
      throw FakeMultiDeviceServer.conflict(
        primaryDeviceId,
        'device_list_member_conflict',
      );
    }
    if (ids.any((id) => !server.devices.containsKey(id))) {
      throw FakeMultiDeviceServer.conflict(
        primaryDeviceId,
        'device_list_unknown_device',
      );
    }
    if (ids.any(
      (id) =>
          (server.members[id] ?? primaryDeviceId) != primaryDeviceId ||
          server.devicesOf(id).length > 1,
    )) {
      throw FakeMultiDeviceServer.conflict(
        primaryDeviceId,
        'device_list_member_conflict',
      );
    }
    final oldMembers = server.devicesOf(primaryDeviceId)
      ..remove(primaryDeviceId);
    final added = ids.where((id) => !oldMembers.contains(id)).toList();
    if (added.any((id) => !server.consents.contains((id, primaryDeviceId)))) {
      throw FakeMultiDeviceServer.conflict(
        primaryDeviceId,
        'device_list_consent_missing',
      );
    }
    server.store({
      'primaryDeviceId': primaryDeviceId,
      'version': list.version,
      'payload': payload,
      'signature': signature,
    });
    // A consent is single use, like the real cache entry.
    for (final id in added) {
      server.consents.remove((id, primaryDeviceId));
    }
    for (final id in {...oldMembers, ...ids, primaryDeviceId}) {
      final hint = {
        'primaryDeviceId': primaryDeviceId,
        'version': list.version,
      };
      if (server.heldListHints.containsKey(id)) {
        server.heldListHints[id]!.add(hint);
        continue;
      }
      final hub = server.hubs[id]?.listChanged;
      if (hub != null && !hub.isClosed) hub.add(hint);
    }
  }

  @override
  Future<List<String>> getGroupMembers(String groupId) async =>
      server.groupMembers(groupId);

  /// Runs while a member list request is open (the world changing during
  /// the round trip); shared by every instance, reset it in the test.
  static Future<void> Function()? duringGroupMemberInfos;

  /// An unknown group answers 404 like the server answers a group the
  /// caller cannot read (no caller identity is modelled here).
  @override
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async {
    await duringGroupMemberInfos?.call();
    final List<String> members;
    try {
      members = server.groupMembers(groupId);
    } on StateError {
      final options = RequestOptions(path: '/groups/$groupId/members');
      throw DioException(
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: 404),
      );
    }
    return [for (final m in members) GroupMemberInfo(deviceId: m)];
  }
}

/// The core's fake spaces API plus the hub events of 3.3 when
/// [FakeMultiDeviceServer.spaceEvents] is on.
class _EventingSpaceApi extends FakeSpaceApi {
  _EventingSpaceApi(this.multi, String deviceId)
    : super(multi.spaceServer, deviceId);
  final FakeMultiDeviceServer multi;

  Set<String> _members(String spaceId) =>
      server.spaces[spaceId]?.members.keys.toSet() ?? <String>{};

  Future<T> _emit<T>(String spaceId, Future<T> Function() call) async {
    final before = _members(spaceId);
    final result = await call();
    if (multi.spaceEvents) {
      multi.emitSpaceChanged(spaceId, {...before, ..._members(spaceId)});
    }
    return result;
  }

  @override
  Future<SpaceSettings> patchSpace(
    String spaceId, {
    bool? membersCanCreateChannels,
    bool? membersCanInvite,
    String? canvasEdit,
    bool? botsEditCanvas,
  }) => _emit(
    spaceId,
    () => super.patchSpace(
      spaceId,
      membersCanCreateChannels: membersCanCreateChannels,
      membersCanInvite: membersCanInvite,
      canvasEdit: canvasEdit,
      botsEditCanvas: botsEditCanvas,
    ),
  );

  @override
  Future<void> deleteSpace(String spaceId) =>
      _emit(spaceId, () => super.deleteSpace(spaceId));

  @override
  Future<({String identityId, String role})> addMember(
    String spaceId,
    String deviceId,
  ) => _emit(spaceId, () => super.addMember(spaceId, deviceId));

  @override
  Future<void> removeMember(String spaceId, String deviceId) =>
      _emit(spaceId, () => super.removeMember(spaceId, deviceId));

  @override
  Future<String> setRole(String spaceId, String deviceId, String role) =>
      _emit(spaceId, () => super.setRole(spaceId, deviceId, role));

  @override
  Future<void> createChannel(
    String spaceId, {
    required String groupId,
    required String visibility,
    required List<int> state,
    List<String> memberDeviceIds = const [],
    List<String> botDeviceIds = const [],
    KeyProofDto? key,
    int? keyEpoch,
  }) => _emit(
    spaceId,
    () => super.createChannel(
      spaceId,
      groupId: groupId,
      visibility: visibility,
      state: state,
      memberDeviceIds: memberDeviceIds,
      botDeviceIds: botDeviceIds,
      key: key,
      keyEpoch: keyEpoch,
    ),
  );

  @override
  Future<void> setChannelArchived(
    String spaceId,
    String groupId, {
    required bool archived,
  }) => _emit(
    spaceId,
    () => super.setChannelArchived(spaceId, groupId, archived: archived),
  );

  @override
  Future<void> deleteChannel(String spaceId, String groupId) =>
      _emit(spaceId, () => super.deleteChannel(spaceId, groupId));

  @override
  Future<JoinSpaceDto> joinSpace(String inviteId, List<int> authToken) async {
    final joined = await super.joinSpace(inviteId, authToken);
    if (multi.spaceEvents) {
      multi.emitSpaceChanged(joined.spaceId, _members(joined.spaceId));
    }
    return joined;
  }

  @override
  Future<void> commitRekey(
    String spaceId,
    String rekeyId, {
    required int memberVersion,
    Map<String, List<int>> invites = const {},
  }) => _emit(
    spaceId,
    () => super.commitRekey(
      spaceId,
      rekeyId,
      memberVersion: memberVersion,
      invites: invites,
    ),
  );

  @override
  Future<BlobWriteDto> putBlob(
    String spaceId,
    String scopeId,
    String kind, {
    required int baseVersion,
    required int keyEpoch,
    required List<int> ciphertext,
    String? keyKind,
  }) => _emit(
    spaceId,
    () => super.putBlob(
      spaceId,
      scopeId,
      kind,
      baseVersion: baseVersion,
      keyEpoch: keyEpoch,
      keyKind: keyKind,
      ciphertext: ciphertext,
    ),
  );
}

/// The app's SignalRClient with the hub replaced by [FakeMultiDeviceServer]
/// and the link / list events injectable by the test.
class FakeHubClient extends SignalRClient {
  FakeHubClient(this.server, String deviceId)
    : super(baseUrl: 'http://unused', deviceId: deviceId);
  final FakeMultiDeviceServer server;
  final offers = StreamController<Map<String, dynamic>>.broadcast();
  final consents = StreamController<Map<String, dynamic>>.broadcast();
  final listChanged = StreamController<Map<String, dynamic>>.broadcast();
  final spaceChanged = StreamController<Map<String, dynamic>>.broadcast();
  final sentOffers = <String>[];
  final sentConsents = <(String, String)>[];
  final acks = <String>[];

  /// Message ids sent through a `...Silent` hub method (no push offline).
  final silentSends = <String>[];

  @override
  Stream<Map<String, dynamic>> get onLinkOffer => offers.stream;
  @override
  Stream<Map<String, dynamic>> get onLinkConsent => consents.stream;
  @override
  Stream<Map<String, dynamic>> get onDeviceListChanged => listChanged.stream;
  @override
  Stream<Map<String, dynamic>> get onSpaceChanged => spaceChanged.stream;

  @override
  Future<void> sendDirectFanout(
    String recipientIdentityId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) async {
    if (failDirectSends) throw Exception('offline');
    if (silent) silentSends.add(messageId);
    server.fanout(
      sender: deviceId,
      identities: {recipientIdentityId},
      messageId: messageId,
      payloads: encryptedPayloads,
    );
  }

  /// Message ids of single-device sends (`SendReliableMessage`), by
  /// recipient device: what a form answer to a bot goes through.
  final directSends = <(String recipient, String messageId)>[];

  /// Makes every 1:1 send (single-device and fan-out) fail like a lost
  /// connection.
  bool failDirectSends = false;

  @override
  Future<void> sendMessage(
    String recipientDeviceId,
    String encryptedBodyBase64, {
    String? messageId,
    bool silent = false,
  }) async {
    if (failDirectSends) throw Exception('offline');
    final id = messageId ?? 'direct-${directSends.length}';
    directSends.add((recipientDeviceId, id));
    server.inboxes[recipientDeviceId]?.add({
      'senderId': deviceId,
      'messageId': id,
      'encryptedBody': encryptedBodyBase64,
      'groupId': null,
    });
  }

  /// Message ids that went through the checked own-device relay
  /// (`SendReliableOwnDeviceMessageSilent`): space keys for own devices.
  /// They are in [directSends] too.
  final ownDeviceSends = <(String recipient, String messageId)>[];

  /// A server without the checked own-device relay.
  bool noOwnDeviceRelay = false;

  @override
  bool get ownDeviceRelayUnsupported => noOwnDeviceRelay;

  /// Mirrors MessengerHub.SendReliableOwnDeviceMessageSilent: stored only
  /// while the SERVER has sender and recipient in one identity.
  @override
  Future<void> sendOwnDeviceMessage(
    String recipientDeviceId,
    String encryptedBodyBase64, {
    required String messageId,
    String? identityId,
    bool namedOnly = false,
  }) async {
    if (failDirectSends) throw Exception('offline');
    if (noOwnDeviceRelay) throw const OwnDeviceRelayUnsupported();
    if (recipientDeviceId == deviceId ||
        server.primaryOf(recipientDeviceId) != server.primaryOf(deviceId) ||
        (identityId != null && identityId != server.primaryOf(deviceId))) {
      throw const NotOwnDevice();
    }
    ownDeviceSends.add((recipientDeviceId, messageId));
    await sendMessage(
      recipientDeviceId,
      encryptedBodyBase64,
      messageId: messageId,
      silent: true,
    );
  }

  /// Sends that went through the identity-bound relay
  /// (`SendReliableIdentityDeviceMessageSilent`): space keys for devices of
  /// OTHER members. Accepted ones are in [directSends] too.
  final identityBoundSends =
      <({String identity, String recipient, bool refused})>[];

  /// A server without the identity-bound relay.
  bool noIdentityRelay = false;

  @override
  bool get identityRelayUnsupported => noIdentityRelay;

  /// Mirrors MessengerHub.SendReliableIdentityDeviceMessageSilent: stored
  /// only while the SERVER has the recipient in the named identity.
  @override
  Future<void> sendIdentityDeviceMessage(
    String recipientIdentityId,
    String recipientDeviceId,
    String encryptedBodyBase64, {
    required String messageId,
  }) async {
    if (failDirectSends) throw Exception('offline');
    if (noIdentityRelay) throw const IdentityRelayUnsupported();
    final refused =
        recipientDeviceId == deviceId ||
        server.primaryOf(recipientDeviceId) != recipientIdentityId;
    identityBoundSends.add((
      identity: recipientIdentityId,
      recipient: recipientDeviceId,
      refused: refused,
    ));
    if (refused) throw const NotIdentityDevice();
    await sendMessage(
      recipientDeviceId,
      encryptedBodyBase64,
      messageId: messageId,
      silent: true,
    );
  }

  /// Every group fan-out call this device made, in order: whole sends
  /// (`part: false`) and split thread legs (`part: true`).
  final fanoutCalls =
      <({String messageId, bool silent, bool part, Set<String> devices})>[];

  /// A server without the `...Silent` hub methods (arch-threads.md 4).
  bool noSilentTwin = false;

  /// When it answers true for a message id, its group fan-out (whole or a
  /// split leg) fails like a lost connection.
  bool Function(String messageId)? failFanout;

  @override
  bool get silentUnsupported => noSilentTwin;

  /// A server without the `...Silent` methods that this connection has not
  /// discovered yet: the first silent call learns it (like the core client).
  bool silentMissingUndiscovered = false;

  /// Whether a [silent] call goes out loud (fallback) or throws, mirroring
  /// core `_invokeReliable` on an old server.
  bool _silentFallsBack(bool silent, bool fallbackToLoud) {
    if (!silent || !silentMissingUndiscovered) return false;
    silentMissingUndiscovered = false;
    noSilentTwin = true;
    if (!fallbackToLoud) throw const SilentMethodUnsupported();
    return true;
  }

  /// Runs before each split leg with the number of legs sent so far (tests
  /// change the group's membership between the two legs).
  Future<void> Function(int legsSent)? beforeLeg;
  var _legs = 0;

  @override
  Future<void> sendGroupFanoutPart(
    String groupId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    required Iterable<String> declared,
    bool silent = false,
    bool fallbackToLoud = true,
  }) async {
    if (failFanout?.call(messageId) ?? false) throw Exception('offline');
    if (_silentFallsBack(silent, fallbackToLoud)) silent = false;
    await beforeLeg?.call(_legs);
    _legs++;
    server.fanoutPart(
      sender: deviceId,
      identities: server.groupMembers(groupId).toSet(),
      messageId: messageId,
      declared: declared.toSet(),
      payloads: encryptedPayloads,
      silent: silent,
      groupId: groupId,
    );
    fanoutCalls.add((
      messageId: messageId,
      silent: silent,
      part: true,
      devices: encryptedPayloads.keys.toSet(),
    ));
    if (silent) silentSends.add(messageId);
  }

  @override
  Future<void> sendGroupFanout(
    String groupId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) async {
    if (failFanout?.call(messageId) ?? false) throw Exception('offline');
    if (silent) silentSends.add(messageId);
    server.fanout(
      sender: deviceId,
      identities: server.groupMembers(groupId).toSet(),
      messageId: messageId,
      payloads: encryptedPayloads,
      groupId: groupId,
    );
    fanoutCalls.add((
      messageId: messageId,
      silent: silent,
      part: false,
      devices: encryptedPayloads.keys.toSet(),
    ));
  }

  @override
  Future<void> acknowledgeMessage(String senderId, String messageId) async =>
      acks.add(messageId);

  @override
  Future<void> sendLinkOffer(String targetDeviceId) async =>
      sentOffers.add(targetDeviceId);

  @override
  Future<void> sendLinkConsent(
    String primaryDeviceId,
    String consentSig,
  ) async {
    sentConsents.add((primaryDeviceId, consentSig));
    server.recordConsent(deviceId, primaryDeviceId);
  }

  @override
  void dispose() {
    offers.close();
    consents.close();
    listChanged.close();
    spaceChanged.close();
    super.dispose();
  }
}

/// Polls [condition]. DeviceService reacts to list changes on a stream, so
/// tests wait for the effect instead of guessing how many event-loop turns
/// it takes. Plain `test()` only (real time).
Future<void> until(FutureOr<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition never held');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
