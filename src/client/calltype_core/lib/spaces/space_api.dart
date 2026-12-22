// ---------------------------------------------------------------------------
// space_api.dart - DTOs and REST calls A1-A21 of the spaces API
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md
// section 3.2. Everything here is UNVERIFIED server data: keys and blobs are
// checked by SpaceService / CanvasReader before anything is stored or shown.
//
// WHY an interface ([SpaceApi]) on top of the Dio implementation: SpaceService
// and CanvasReader are shared by the app and the bots, and their flows (join
// with every peer offline, rotation crash at every step) are tested against
// an in-memory fake server. A fake that implements one interface stays far
// simpler and faster than a fake HTTP adapter.
// ---------------------------------------------------------------------------

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../network/api_client.dart';

/// A refusal or transport failure of a spaces endpoint.
///
/// [code] is the server's `code` (`space_full`, `rekey_pending`, ...);
/// `offline` when no answer arrived; `http_<status>` when the body had none.
class SpaceApiException implements Exception {
  const SpaceApiException(
    this.status,
    this.code, [
    this.body = const {},
    this.retryAfter,
  ]);

  /// Preserve the transport hint for foreground retries without exposing Dio.
  final String? retryAfter;

  /// HTTP status, 0 when the request never got an answer.
  final int status;
  final String code;

  /// The full error body (extras such as `current`, `missing`,
  /// `memberVersion`, `keyEpoch`).
  final Map<String, dynamic> body;

  bool get isOffline => status == 0;

  @override
  String toString() => 'SpaceApiException($status $code)';
}

Uint8List _b64(Object? value) => base64Decode(value as String);

DateTime? _date(Object? value) =>
    value == null ? null : DateTime.parse(value as String).toUtc();

String _id(Object? value) => (value as String).toLowerCase();

String? _idOrNull(Object? value) => value == null ? null : _id(value);

/// `KeyDto`: the commitment and signature of a random key as the server
/// stores it (`SpaceKeyEpochs`).
class KeyDto {
  const KeyDto({
    required this.epoch,
    required this.commitment,
    required this.signature,
    required this.signer,
    required this.signerRole,
  });

  final int epoch;
  final Uint8List commitment;
  final Uint8List signature;

  /// Device id of the generating device.
  final String signer;
  final String signerRole;

  static KeyDto? fromJson(Object? json) {
    if (json is! Map) return null;
    return KeyDto(
      epoch: json['epoch'] as int,
      commitment: _b64(json['commitment']),
      signature: _b64(json['signature']),
      signer: _id(json['signer']),
      signerRole: json['signerRole'] as String,
    );
  }
}

/// `{commitment, signature}` of a request body.
class KeyProofDto {
  const KeyProofDto({required this.commitment, required this.signature});
  final List<int> commitment;
  final List<int> signature;

  Map<String, dynamic> toJson() => {
    'commitment': base64Encode(commitment),
    'signature': base64Encode(signature),
  };
}

/// Blob summary without the ciphertext (`BlobMetaDto`).
class BlobMeta {
  const BlobMeta({
    required this.version,
    required this.keyKind,
    required this.keyEpoch,
    required this.updatedBy,
    required this.authorRole,
    this.updatedAt,
  });

  final int version;
  final String keyKind;
  final int keyEpoch;
  final String? updatedBy;
  final String authorRole;
  final DateTime? updatedAt;

  static BlobMeta? fromJson(Object? json) {
    if (json is! Map) return null;
    return BlobMeta(
      version: json['version'] as int,
      keyKind: json['keyKind'] as String,
      keyEpoch: json['keyEpoch'] as int,
      updatedBy: _idOrNull(json['updatedBy']),
      authorRole: json['authorRole'] as String,
      updatedAt: _date(json['updatedAt']),
    );
  }
}

/// A18 answer: a sealed blob of one slot.
class BlobDto {
  const BlobDto({
    required this.version,
    required this.keyKind,
    required this.keyEpoch,
    required this.updatedBy,
    required this.authorRole,
    required this.ciphertext,
    this.updatedAt,
  });

  final int version;
  final String keyKind;
  final int keyEpoch;
  final String updatedBy;
  final String authorRole;
  final DateTime? updatedAt;
  final Uint8List ciphertext;

  static BlobDto? fromJson(Object? json) {
    if (json is! Map) return null;
    return BlobDto(
      version: json['version'] as int,
      keyKind: json['keyKind'] as String,
      keyEpoch: json['keyEpoch'] as int,
      updatedBy: _id(json['updatedBy']),
      authorRole: json['authorRole'] as String,
      updatedAt: _date(json['updatedAt']),
      ciphertext: _b64(json['ciphertext']),
    );
  }
}

class SpaceSettings {
  const SpaceSettings({
    this.membersCanCreateChannels = true,
    this.membersCanInvite = false,
    this.canvasEdit = 'admins',
    this.botsEditCanvas = false,
  });

  final bool membersCanCreateChannels;
  final bool membersCanInvite;

  /// `admins` or `members`.
  final String canvasEdit;
  final bool botsEditCanvas;

  Map<String, dynamic> toJson() => {
    'membersCanCreateChannels': membersCanCreateChannels,
    'membersCanInvite': membersCanInvite,
    'canvasEdit': canvasEdit,
    'botsEditCanvas': botsEditCanvas,
  };

  static SpaceSettings fromJson(Object? json) {
    if (json is! Map) return const SpaceSettings();
    return SpaceSettings(
      membersCanCreateChannels: json['membersCanCreateChannels'] != false,
      membersCanInvite: json['membersCanInvite'] == true,
      canvasEdit: json['canvasEdit'] == 'members' ? 'members' : 'admins',
      botsEditCanvas: json['botsEditCanvas'] == true,
    );
  }
}

class SpaceMemberDto {
  const SpaceMemberDto({
    required this.deviceId,
    required this.role,
    required this.userHandle,
    this.displayName,
    this.isBot = false,
    this.joinedAt,
  });

  /// Primary device id of the member identity.
  final String deviceId;
  final String role;
  final String userHandle;
  final String? displayName;
  final bool isBot;
  final DateTime? joinedAt;

  static SpaceMemberDto fromJson(Map json) => SpaceMemberDto(
    deviceId: _id(json['deviceId']),
    role: json['role'] as String,
    userHandle: (json['userHandle'] as String?) ?? '',
    displayName: json['displayName'] as String?,
    isBot: json['isBot'] == true,
    joinedAt: _date(json['joinedAt']),
  );
}

class ChannelDto {
  const ChannelDto({
    required this.groupId,
    required this.visibility,
    this.archived = false,
    this.isMember = true,
    this.memberCount = 0,
    this.deviceCount = 0,
    this.keyEpoch = 0,
    this.rekeyPending = false,
    this.rekeyPendingSince,
    this.key,
    this.createdBy,
    this.managers = const [],
    this.botDeviceIds = const [],
    this.state,
    this.canvas,
  });

  final String groupId;

  /// `open` or `private`.
  final String visibility;
  final bool archived;
  final bool isMember;
  final int memberCount;
  final int deviceCount;

  /// Private channel key epoch (0 = never had its own key).
  final int keyEpoch;
  final bool rekeyPending;
  final DateTime? rekeyPendingSince;

  /// Set for private channels the caller is a member of.
  final KeyDto? key;
  final String? createdBy;
  final List<String> managers;
  final List<String> botDeviceIds;
  final BlobMeta? state;
  final BlobMeta? canvas;

  bool get isPrivate => visibility == 'private';

  static ChannelDto fromJson(Map json) => ChannelDto(
    groupId: _id(json['groupId']),
    visibility: json['visibility'] as String,
    archived: json['archived'] == true,
    isMember: json['isMember'] != false,
    memberCount: (json['memberCount'] as int?) ?? 0,
    deviceCount: (json['deviceCount'] as int?) ?? 0,
    keyEpoch: (json['keyEpoch'] as int?) ?? 0,
    rekeyPending: json['rekeyPending'] == true,
    rekeyPendingSince: _date(json['rekeyPendingSince']),
    key: KeyDto.fromJson(json['key']),
    createdBy: _idOrNull(json['createdBy']),
    managers: [for (final m in (json['managers'] as List? ?? const [])) _id(m)],
    botDeviceIds: [
      for (final b in (json['botDeviceIds'] as List? ?? const [])) _id(b),
    ],
    state: BlobMeta.fromJson(json['state']),
    canvas: BlobMeta.fromJson(json['canvas']),
  );
}

/// A3 answer (`SpaceDto`).
class SpaceDto {
  const SpaceDto({
    required this.spaceId,
    required this.role,
    required this.keyEpoch,
    required this.memberVersion,
    required this.defaultChannelId,
    this.rekeyPending = false,
    this.rekeyPendingSince,
    this.deviceCount = 0,
    this.key,
    this.settings = const SpaceSettings(),
    this.members = const [],
    this.channels = const [],
    this.state,
    this.canvas,
  });

  final String spaceId;

  /// The caller's role.
  final String role;
  final int keyEpoch;
  final bool rekeyPending;
  final DateTime? rekeyPendingSince;
  final int memberVersion;
  final int deviceCount;
  final String defaultChannelId;
  final KeyDto? key;
  final SpaceSettings settings;
  final List<SpaceMemberDto> members;
  final List<ChannelDto> channels;
  final BlobMeta? state;
  final BlobMeta? canvas;

  SpaceMemberDto? member(String identityId) {
    for (final m in members) {
      if (m.deviceId == identityId) return m;
    }
    return null;
  }

  ChannelDto? channel(String groupId) {
    for (final c in channels) {
      if (c.groupId == groupId) return c;
    }
    return null;
  }

  static SpaceDto fromJson(Map json) {
    final blobs = json['blobs'];
    return SpaceDto(
      spaceId: _id(json['spaceId']),
      role: json['role'] as String,
      keyEpoch: json['keyEpoch'] as int,
      rekeyPending: json['rekeyPending'] == true,
      rekeyPendingSince: _date(json['rekeyPendingSince']),
      memberVersion: json['memberVersion'] as int,
      deviceCount: (json['deviceCount'] as int?) ?? 0,
      defaultChannelId: _id(json['defaultChannelId']),
      key: KeyDto.fromJson(json['key']),
      settings: SpaceSettings.fromJson(json['settings']),
      members: [
        for (final m in (json['members'] as List? ?? const []))
          SpaceMemberDto.fromJson(m as Map),
      ],
      channels: [
        for (final c in (json['channels'] as List? ?? const []))
          ChannelDto.fromJson(c as Map),
      ],
      state: blobs is Map ? BlobMeta.fromJson(blobs['state']) : null,
      canvas: blobs is Map ? BlobMeta.fromJson(blobs['canvas']) : null,
    );
  }
}

/// One row of A2 (`GET /spaces`).
class SpaceSummary {
  const SpaceSummary({
    required this.spaceId,
    required this.role,
    required this.keyEpoch,
    required this.memberVersion,
    required this.defaultChannelId,
    this.rekeyPending = false,
    this.memberCount = 0,
    this.stateVersion = 0,
  });

  final String spaceId;
  final String role;
  final int keyEpoch;
  final bool rekeyPending;
  final int memberVersion;
  final int memberCount;
  final String defaultChannelId;
  final int stateVersion;

  static SpaceSummary fromJson(Map json) => SpaceSummary(
    spaceId: _id(json['spaceId']),
    role: json['role'] as String,
    keyEpoch: json['keyEpoch'] as int,
    rekeyPending: json['rekeyPending'] == true,
    memberVersion: json['memberVersion'] as int,
    memberCount: (json['memberCount'] as int?) ?? 0,
    defaultChannelId: _id(json['defaultChannelId']),
    stateVersion: (json['stateVersion'] as int?) ?? 0,
  );
}

class InviteDto {
  const InviteDto({
    required this.inviteId,
    required this.createdBy,
    required this.keyEpoch,
    this.createdAt,
    this.expiresAt,
    this.maxUses,
    this.uses = 0,
    this.revoked = false,
    this.allowBots = false,
    this.stale = false,
  });

  final String inviteId;
  final String createdBy;
  final DateTime? createdAt;
  final DateTime? expiresAt;
  final int? maxUses;
  final int uses;
  final bool revoked;
  final bool allowBots;
  final int keyEpoch;
  final bool stale;

  static InviteDto fromJson(Map json) => InviteDto(
    inviteId: _id(json['inviteId']),
    createdBy: _id(json['createdBy']),
    createdAt: _date(json['createdAt']),
    expiresAt: _date(json['expiresAt']),
    maxUses: json['maxUses'] as int?,
    uses: (json['uses'] as int?) ?? 0,
    revoked: json['revoked'] == true,
    allowBots: json['allowBots'] == true,
    keyEpoch: json['keyEpoch'] as int,
    stale: json['stale'] == true,
  );
}

/// A16 preview.
class InvitePreviewDto {
  const InvitePreviewDto({
    required this.spaceId,
    required this.memberCount,
    required this.keyEpoch,
    required this.key,
    required this.wrappedKey,
    this.state,
  });

  final String spaceId;
  final int memberCount;
  final int keyEpoch;
  final KeyDto key;
  final Uint8List wrappedKey;
  final BlobDto? state;

  static InvitePreviewDto fromJson(Map json) => InvitePreviewDto(
    spaceId: _id(json['spaceId']),
    memberCount: (json['memberCount'] as int?) ?? 0,
    keyEpoch: json['keyEpoch'] as int,
    key: KeyDto.fromJson(json['key'])!,
    wrappedKey: _b64(json['wrappedKey']),
    state: BlobDto.fromJson(json['state']),
  );
}

/// A16 join.
class JoinSpaceDto {
  const JoinSpaceDto({
    required this.spaceId,
    required this.role,
    required this.keyEpoch,
    required this.key,
    required this.wrappedKey,
    required this.defaultChannelId,
  });

  final String spaceId;
  final String role;
  final int keyEpoch;
  final KeyDto key;
  final Uint8List wrappedKey;
  final String defaultChannelId;

  static JoinSpaceDto fromJson(Map json) => JoinSpaceDto(
    spaceId: _id(json['spaceId']),
    role: json['role'] as String,
    keyEpoch: json['keyEpoch'] as int,
    key: KeyDto.fromJson(json['key'])!,
    wrappedKey: _b64(json['wrappedKey']),
    defaultChannelId: _id(json['defaultChannelId']),
  );
}

class RekeySlot {
  const RekeySlot({
    required this.scopeId,
    required this.kind,
    required this.version,
  });

  final String scopeId;
  final String kind;
  final int version;

  static RekeySlot fromJson(Map json) => RekeySlot(
    scopeId: _id(json['scopeId']),
    kind: json['kind'] as String,
    version: json['version'] as int,
  );
}

/// A17 begin.
class RekeyBeginDto {
  const RekeyBeginDto({
    required this.rekeyId,
    required this.memberVersion,
    required this.slots,
    this.expiresAt,
  });

  final String rekeyId;
  final int memberVersion;
  final List<RekeySlot> slots;
  final DateTime? expiresAt;

  static RekeyBeginDto fromJson(Map json) => RekeyBeginDto(
    rekeyId: _id(json['rekeyId']),
    memberVersion: json['memberVersion'] as int,
    slots: [
      for (final s in (json['slots'] as List? ?? const []))
        RekeySlot.fromJson(s as Map),
    ],
    expiresAt: _date(json['expiresAt']),
  );
}

/// A19 answer.
class BlobWriteDto {
  const BlobWriteDto({
    required this.version,
    required this.keyEpoch,
    required this.authorRole,
  });

  final int version;
  final int keyEpoch;
  final String authorRole;

  static BlobWriteDto fromJson(Map json) => BlobWriteDto(
    version: json['version'] as int,
    keyEpoch: json['keyEpoch'] as int,
    authorRole: json['authorRole'] as String,
  );
}

/// The spaces endpoints A1-A21, plus the two device lookups the signer
/// resolver needs. Implementations throw [SpaceApiException].
abstract interface class SpaceApi {
  /// A1. Returns the new member version.
  Future<int> createSpace({
    required String spaceId,
    required String defaultChannelId,
    required KeyProofDto key,
    required List<int> state,
    required List<int> defaultChannelState,
  });

  /// A2.
  Future<List<SpaceSummary>> listSpaces();

  /// A3.
  Future<SpaceDto> getSpace(String spaceId);

  /// A4.
  Future<SpaceSettings> patchSpace(
    String spaceId, {
    bool? membersCanCreateChannels,
    bool? membersCanInvite,
    String? canvasEdit,
    bool? botsEditCanvas,
  });

  /// A5.
  Future<void> deleteSpace(String spaceId);

  /// A6. Returns the identity the server added ([deviceId] may be a
  /// companion: the server resolves it to its primary) and its role.
  Future<({String identityId, String role})> addMember(
    String spaceId,
    String deviceId,
  );

  /// A7 (also leaving, with the own identity).
  Future<void> removeMember(String spaceId, String deviceId);

  /// A8.
  Future<String> setRole(String spaceId, String deviceId, String role);

  /// A9.
  ///
  /// [keyEpoch] (open channels): the space key epoch [state] was sealed
  /// under; the server answers 409 `stale_key_epoch` when it is not current.
  Future<void> createChannel(
    String spaceId, {
    required String groupId,
    required String visibility,
    required List<int> state,
    List<String> memberDeviceIds = const [],
    List<String> botDeviceIds = const [],
    KeyProofDto? key,
    int? keyEpoch,
  });

  /// A10.
  Future<void> setChannelArchived(
    String spaceId,
    String groupId, {
    required bool archived,
  });

  /// A11.
  Future<void> deleteChannel(String spaceId, String groupId);

  /// A12.
  Future<void> setDefaultChannel(String spaceId, String groupId);

  /// A13.
  Future<void> moveGroupIntoSpace(
    String groupId, {
    required String spaceId,
    required KeyProofDto key,
    required List<int> state,
  });

  /// A14.
  Future<InviteDto> createInvite(
    String spaceId, {
    required String inviteId,
    required List<int> authTokenHash,
    required List<int> wrappedKey,
    required int keyEpoch,
    DateTime? expiresAt,
    int? maxUses,
    bool allowBots = false,
  });

  /// A15 list.
  Future<List<InviteDto>> listInvites(String spaceId);

  /// A15 revoke.
  Future<void> revokeInvite(String spaceId, String inviteId);

  /// A15 re-wrap.
  Future<void> rewrapInvite(
    String spaceId,
    String inviteId, {
    required List<int> wrappedKey,
    required int keyEpoch,
  });

  /// A16 preview.
  Future<InvitePreviewDto> previewInvite(String inviteId, List<int> authToken);

  /// A16 join.
  Future<JoinSpaceDto> joinSpace(String inviteId, List<int> authToken);

  /// A17 begin.
  Future<RekeyBeginDto> beginRekey(
    String spaceId, {
    required String scopeId,
    required int epoch,
    KeyProofDto? key,
    String? targetVisibility,
  });

  /// A17 stage.
  Future<void> stageRekeyBlob(
    String spaceId,
    String rekeyId, {
    required String scopeId,
    required String kind,
    required int baseVersion,
    required List<int> ciphertext,
  });

  /// A17 commit. [invites] maps invite id -> re-wrapped key.
  Future<void> commitRekey(
    String spaceId,
    String rekeyId, {
    required int memberVersion,
    Map<String, List<int>> invites = const {},
  });

  /// A18; null when the slot has no blob (`no_blob`).
  Future<BlobDto?> getBlob(String spaceId, String scopeId, String kind);

  /// A19. [keyKind] is the kind of key the ciphertext was sealed under
  /// (`space`, `open`, `private`): the server refuses a write whose kind is
  /// not the scope's current one (a channel converted since the writer
  /// last looked), like a stale epoch.
  Future<BlobWriteDto> putBlob(
    String spaceId,
    String scopeId,
    String kind, {
    required int baseVersion,
    required int keyEpoch,
    required List<int> ciphertext,
    String? keyKind,
  });

  /// A20: the FULL current list.
  Future<void> putCapabilities(String deviceId, List<String> capabilities);

  /// A21.
  Future<Map<String, List<String>>> queryCapabilities(List<String> deviceIds);

  /// `GET /groups/{id}/members`: identity ids of a channel's members.
  Future<List<String>> channelMembers(String groupId);

  /// `PUT /groups/{id}/members` on a channel (arch 3.2, "Existing group
  /// endpoints on a channel"): a channel manager, the owner or an admin
  /// adds a SPACE member; a person only to a private channel (409
  /// `open_channel`), a bot to any channel. 409 `not_a_space_member`,
  /// `already_member`, `space_full`, `space_device_limit`.
  ///
  /// Returns the identity the server added ([deviceId] may be a companion),
  /// or null when the server does not say (before 1.5.0).
  Future<String?> addChannelMember(String groupId, String deviceId);

  /// `DELETE /groups/{id}/members/{deviceId}` on a channel: a bot from any
  /// channel, a person from a private one (409 `open_channel` otherwise).
  Future<void> removeChannelMember(String groupId, String deviceId);

  /// `GET /devices/{id}/key-bundle`; null when the device is gone.
  Future<Map<String, dynamic>?> keyBundle(String deviceId);

  /// `GET /devices/{id}/device-list`; null when the device is in none.
  Future<Map<String, dynamic>?> deviceList(String deviceId);
}

/// [SpaceApi] over the app's [ApiClient] (auth, step-up and refresh come
/// from its Dio interceptors).
class DioSpaceApi implements SpaceApi {
  DioSpaceApi(this._client);

  final ApiClient _client;

  Dio get _dio => _client.transport;

  Future<T> _call<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on DioException catch (e) {
      final response = e.response;
      if (response == null) {
        throw const SpaceApiException(0, 'offline');
      }
      final data = response.data;
      final body = data is Map
          ? data.cast<String, dynamic>()
          : const <String, dynamic>{};
      final code = body['code'] ?? body['error'];
      throw SpaceApiException(
        response.statusCode ?? 0,
        code is String ? code : 'http_${response.statusCode}',
        Map<String, dynamic>.of(body),
        response.headers.value('retry-after'),
      );
    }
  }

  Future<Map> _get(String path) => _call(() async {
    final r = await _dio.get<Object>(path);
    return r.data as Map;
  });

  Future<Object?> _send(String method, String path, [Object? data]) =>
      _call(() async {
        final r = await _dio.request<Object>(
          path,
          data: data,
          options: Options(method: method),
        );
        return r.data;
      });

  @override
  Future<int> createSpace({
    required String spaceId,
    required String defaultChannelId,
    required KeyProofDto key,
    required List<int> state,
    required List<int> defaultChannelState,
  }) async {
    final r =
        await _send('POST', '/spaces', {
              'spaceId': spaceId,
              'defaultChannelId': defaultChannelId,
              'key': key.toJson(),
              'state': base64Encode(state),
              'defaultChannelState': base64Encode(defaultChannelState),
            })
            as Map;
    return r['memberVersion'] as int;
  }

  @override
  Future<List<SpaceSummary>> listSpaces() => _call(() async {
    final r = await _dio.get<List<dynamic>>('/spaces');
    return [for (final s in r.data!) SpaceSummary.fromJson(s as Map)];
  });

  @override
  Future<SpaceDto> getSpace(String spaceId) async =>
      SpaceDto.fromJson(await _get('/spaces/$spaceId'));

  @override
  Future<SpaceSettings> patchSpace(
    String spaceId, {
    bool? membersCanCreateChannels,
    bool? membersCanInvite,
    String? canvasEdit,
    bool? botsEditCanvas,
  }) async => SpaceSettings.fromJson(
    await _send('PATCH', '/spaces/$spaceId', {
      'membersCanCreateChannels': ?membersCanCreateChannels,
      'membersCanInvite': ?membersCanInvite,
      'canvasEdit': ?canvasEdit,
      'botsEditCanvas': ?botsEditCanvas,
    }),
  );

  @override
  Future<void> deleteSpace(String spaceId) =>
      _send('DELETE', '/spaces/$spaceId');

  @override
  Future<({String identityId, String role})> addMember(
    String spaceId,
    String deviceId,
  ) async {
    final r =
        await _send('PUT', '/spaces/$spaceId/members', {'deviceId': deviceId})
            as Map;
    return (
      // Always present (SpaceRoleResponse); the fallback is for a fake.
      identityId: (r['deviceId'] as String? ?? deviceId).toLowerCase(),
      role: r['role'] as String,
    );
  }

  @override
  Future<void> removeMember(String spaceId, String deviceId) =>
      _send('DELETE', '/spaces/$spaceId/members/$deviceId');

  @override
  Future<String> setRole(String spaceId, String deviceId, String role) async {
    final r =
        await _send('PUT', '/spaces/$spaceId/members/$deviceId/role', {
              'role': role,
            })
            as Map;
    return r['role'] as String;
  }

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
  }) => _send('POST', '/spaces/$spaceId/channels', {
    'groupId': groupId,
    'visibility': visibility,
    'memberDeviceIds': memberDeviceIds,
    'botDeviceIds': botDeviceIds,
    'state': base64Encode(state),
    'key': ?key?.toJson(),
    'keyEpoch': ?keyEpoch,
  });

  @override
  Future<void> setChannelArchived(
    String spaceId,
    String groupId, {
    required bool archived,
  }) => _send('PATCH', '/spaces/$spaceId/channels/$groupId', {
    'archived': archived,
  });

  @override
  Future<void> deleteChannel(String spaceId, String groupId) =>
      _send('DELETE', '/spaces/$spaceId/channels/$groupId');

  @override
  Future<void> setDefaultChannel(String spaceId, String groupId) =>
      _send('PUT', '/spaces/$spaceId/default-channel', {'groupId': groupId});

  @override
  Future<void> moveGroupIntoSpace(
    String groupId, {
    required String spaceId,
    required KeyProofDto key,
    required List<int> state,
  }) => _send('PUT', '/groups/$groupId/space', {
    'spaceId': spaceId,
    'key': key.toJson(),
    'state': base64Encode(state),
  });

  @override
  Future<InviteDto> createInvite(
    String spaceId, {
    required String inviteId,
    required List<int> authTokenHash,
    required List<int> wrappedKey,
    required int keyEpoch,
    DateTime? expiresAt,
    int? maxUses,
    bool allowBots = false,
  }) async => InviteDto.fromJson(
    await _send('POST', '/spaces/$spaceId/invites', {
          'inviteId': inviteId,
          'authTokenHash': base64Encode(authTokenHash),
          'wrappedKey': base64Encode(wrappedKey),
          'keyEpoch': keyEpoch,
          'expiresAt': ?expiresAt?.toUtc().toIso8601String(),
          'maxUses': ?maxUses,
          'allowBots': allowBots,
        })
        as Map,
  );

  @override
  Future<List<InviteDto>> listInvites(String spaceId) => _call(() async {
    final r = await _dio.get<List<dynamic>>('/spaces/$spaceId/invites');
    return [for (final i in r.data!) InviteDto.fromJson(i as Map)];
  });

  @override
  Future<void> revokeInvite(String spaceId, String inviteId) =>
      _send('DELETE', '/spaces/$spaceId/invites/$inviteId');

  @override
  Future<void> rewrapInvite(
    String spaceId,
    String inviteId, {
    required List<int> wrappedKey,
    required int keyEpoch,
  }) => _send('PUT', '/spaces/$spaceId/invites/$inviteId/key', {
    'wrappedKey': base64Encode(wrappedKey),
    'keyEpoch': keyEpoch,
  });

  @override
  Future<InvitePreviewDto> previewInvite(
    String inviteId,
    List<int> authToken,
  ) async => InvitePreviewDto.fromJson(
    await _send('POST', '/spaces/invites/preview', {
          'inviteId': inviteId,
          'authToken': base64Encode(authToken),
        })
        as Map,
  );

  @override
  Future<JoinSpaceDto> joinSpace(String inviteId, List<int> authToken) async =>
      JoinSpaceDto.fromJson(
        await _send('POST', '/spaces/join', {
              'inviteId': inviteId,
              'authToken': base64Encode(authToken),
            })
            as Map,
      );

  @override
  Future<RekeyBeginDto> beginRekey(
    String spaceId, {
    required String scopeId,
    required int epoch,
    KeyProofDto? key,
    String? targetVisibility,
  }) async => RekeyBeginDto.fromJson(
    await _send('POST', '/spaces/$spaceId/rekey', {
          'scopeId': scopeId,
          'epoch': epoch,
          'key': ?key?.toJson(),
          'targetVisibility': ?targetVisibility,
        })
        as Map,
  );

  @override
  Future<void> stageRekeyBlob(
    String spaceId,
    String rekeyId, {
    required String scopeId,
    required String kind,
    required int baseVersion,
    required List<int> ciphertext,
  }) => _send('PUT', '/spaces/$spaceId/rekey/$rekeyId/blobs/$scopeId/$kind', {
    'baseVersion': baseVersion,
    'ciphertext': base64Encode(ciphertext),
  });

  @override
  Future<void> commitRekey(
    String spaceId,
    String rekeyId, {
    required int memberVersion,
    Map<String, List<int>> invites = const {},
  }) => _send('POST', '/spaces/$spaceId/rekey/$rekeyId/commit', {
    'memberVersion': memberVersion,
    'invites': [
      for (final e in invites.entries)
        {'inviteId': e.key, 'wrappedKey': base64Encode(e.value)},
    ],
  });

  @override
  Future<BlobDto?> getBlob(String spaceId, String scopeId, String kind) async {
    try {
      return BlobDto.fromJson(
        await _get('/spaces/$spaceId/blobs/$scopeId/$kind'),
      );
    } on SpaceApiException catch (e) {
      if (e.code == 'no_blob') return null;
      rethrow;
    }
  }

  @override
  Future<BlobWriteDto> putBlob(
    String spaceId,
    String scopeId,
    String kind, {
    required int baseVersion,
    required int keyEpoch,
    required List<int> ciphertext,
    String? keyKind,
  }) async => BlobWriteDto.fromJson(
    await _send('PUT', '/spaces/$spaceId/blobs/$scopeId/$kind', {
          'baseVersion': baseVersion,
          'keyEpoch': keyEpoch,
          'keyKind': ?keyKind,
          'ciphertext': base64Encode(ciphertext),
        })
        as Map,
  );

  @override
  Future<void> putCapabilities(String deviceId, List<String> capabilities) =>
      _send('PUT', '/devices/$deviceId/capabilities', {
        'capabilities': capabilities,
      });

  @override
  Future<Map<String, List<String>>> queryCapabilities(
    List<String> deviceIds,
  ) async {
    final r =
        await _send('POST', '/devices/capabilities/query', {
              'deviceIds': deviceIds,
            })
            as Map;
    return {
      for (final e in r.entries)
        (e.key as String).toLowerCase(): [
          for (final c in e.value as List) c as String,
        ],
    };
  }

  @override
  Future<List<String>> channelMembers(String groupId) => _call(
    () => _client.getGroupMembers(groupId),
  ).then((ids) => [for (final id in ids) id.toLowerCase()]);

  @override
  Future<String?> addChannelMember(String groupId, String deviceId) async {
    final r = await _send('PUT', '/groups/$groupId/members', {
      'deviceId': deviceId,
    });
    final added = r is Map ? r['deviceId'] : null;
    return added is String ? added.toLowerCase() : null;
  }

  @override
  Future<void> removeChannelMember(String groupId, String deviceId) =>
      _send('DELETE', '/groups/$groupId/members/$deviceId');

  @override
  Future<Map<String, dynamic>?> keyBundle(String deviceId) async {
    try {
      return await _call(() => _client.getKeyBundle(deviceId));
    } on SpaceApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<Map<String, dynamic>?> deviceList(String deviceId) =>
      _call(() => _client.getDeviceList(deviceId));
}

/// `apiClient.spaces` for the app and the bots.
extension SpaceApiClient on ApiClient {
  SpaceApi get spaces => DioSpaceApi(this);
}
