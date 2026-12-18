// In-memory model of the spaces API (arch-spaces-channels.md 3.2) for the
// core flow tests: membership, derived channel membership, blobs with
// version / epoch / pending checks, invites, staged rekey and capabilities.
// It mirrors the server's refusal codes so SpaceService's error paths run
// against the same answers as in production.

import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_protocol/crypto/space_crypto.dart';

class FakeDevice {
  FakeDevice({
    required this.id,
    required this.identity,
    required this.bundle,
    this.isBot = false,
    this.handle = '',
  });
  final String id;

  /// Mutable: a device linked later moves to its primary's identity.
  String identity;
  Map<String, dynamic>? bundle;
  final bool isBot;
  final String handle;

  /// The profile name the device published (server `DisplayName`).
  String? displayName;
  List<String> capabilities = const [];
}

class FakeBlob {
  FakeBlob(
    this.version,
    this.keyKind,
    this.keyEpoch,
    this.updatedBy,
    this.authorRole,
    this.ciphertext,
  );
  int version;
  String keyKind;
  int keyEpoch;
  String updatedBy;
  String authorRole;
  Uint8List ciphertext;

  Map<String, dynamic> toJson() => {
    'version': version,
    'keyKind': keyKind,
    'keyEpoch': keyEpoch,
    'updatedBy': updatedBy,
    'authorRole': authorRole,
    'updatedAt': '2026-12-09T10:00:00Z',
    'ciphertext': base64Encode(ciphertext),
  };

  Map<String, dynamic> meta() => toJson()..remove('ciphertext');

  BlobDto dto() => BlobDto.fromJson(toJson())!;
}

class FakeKeyRow {
  FakeKeyRow(this.commitment, this.signature, this.signer, this.signerRole);
  final List<int> commitment;
  final List<int> signature;
  final String signer;
  final String signerRole;
}

class FakeChannel {
  FakeChannel(this.id, this.visibility, this.createdBy);
  final String id;
  String visibility;
  bool archived = false;
  int keyEpoch = 0;
  bool rekeyPending = false;
  final String createdBy;
  final members = <String>{};
}

class FakeInvite {
  FakeInvite(this.id, this.createdBy, this.hash, this.wrapped, this.keyEpoch);
  final String id;
  final String createdBy;
  final List<int> hash;
  List<int> wrapped;
  int keyEpoch;
  bool revoked = false;
  int? maxUses;
  int uses = 0;
  bool allowBots = false;
}

class FakeRekey {
  FakeRekey(
    this.id,
    this.scopeId,
    this.epoch,
    this.key,
    this.target,
    this.startedBy,
  );
  final String id;
  final String scopeId;
  final int epoch;
  final FakeKeyRow? key;
  final String? target;
  final String startedBy;
  final staged = <String, ({int base, Uint8List ct})>{};

  /// Like the server's `SpaceRekey.MemberRemoved`: a removal since begin.
  bool memberRemoved = false;
}

class FakeSpace {
  FakeSpace(this.id, this.defaultChannelId);
  final String id;
  String defaultChannelId;
  int keyEpoch = 1;
  bool rekeyPending = false;
  int memberVersion = 1;
  bool membersCanCreateChannels = true;
  bool membersCanInvite = false;
  String canvasEdit = 'admins';
  bool botsEditCanvas = false;
  final members = <String, String>{}; // identity -> role
  final channels = <String, FakeChannel>{};
  final keys = <String, FakeKeyRow>{}; // "<scope>/<epoch>"
  final blobs = <String, FakeBlob>{}; // "<scope>/<kind>"
  final invites = <String, FakeInvite>{};
  final rekeys = <String, FakeRekey>{};
}

SpaceApiException _err(int status, String code, [Map<String, dynamic>? x]) =>
    SpaceApiException(status, code, {'code': code, ...?x});

/// The server's default "api" budget: requests per fixed one-minute window
/// per device (Program.cs `RateLimiting:ApiPermitLimit`, pinned on the
/// server side by RateLimitTests). The rotation tests run against it.
const apiRequestsPerMinute = 100;

class FakeSpaceServer {
  final devices = <String, FakeDevice>{};

  /// False = a server without the hub's identity-bound relay (older than
  /// 1.5.0): see the test net in space_harness.dart.
  bool identityRelay = true;

  /// Requests per one-minute window per device; null = no limit (most
  /// tests are not about the budget). Over it a request answers 429 like
  /// the real limiter: fixed window, nothing queued.
  int? rateLimit;

  /// The limiter's clock (tests move it to the next window).
  DateTime Function() clock = DateTime.now;

  /// Every request, in order, with whether the limiter refused it.
  final requestLog = <({String device, String method, bool refused})>[];
  final _spent = <String, ({int window, int count})>{};

  int _window() => clock().millisecondsSinceEpoch ~/ 60000;

  /// Requests of [device] the limiter let through in the current window.
  int spentBy(String device) {
    final s = _spent[device];
    return s == null || s.window != _window() ? 0 : s.count;
  }

  /// Uses up [count] requests of [device]'s current window (other traffic
  /// of the same app: the budget is per device, not per feature).
  void spend(String device, int count) =>
      _spent[device] = (window: _window(), count: spentBy(device) + count);

  void _admit(String device, String method) {
    final limit = rateLimit;
    final refused = limit != null && spentBy(device) >= limit;
    requestLog.add((device: device, method: method, refused: refused));
    if (refused) throw _err(429, 'http_429');
    spend(device, 1);
  }

  /// Accepted requests of [device], by method name.
  List<String> acceptedBy(String device) => [
    for (final r in requestLog)
      if (r.device == device && !r.refused) r.method,
  ];

  final spaces = <String, FakeSpace>{};

  /// Signed device lists served by `GET /devices/{id}/device-list`, keyed
  /// by every device id the list names (primary and companions).
  final deviceLists = <String, Map<String, dynamic>>{};
  int _ids = 0;

  /// True = `PUT /groups/{id}/members` on a channel answers without the
  /// added identity, like a server before 1.5.0.
  bool oldChannelAddAnswer = false;

  /// When set, every request of these devices fails as offline.
  final offline = <String>{};

  /// Every ciphertext a device SUBMITTED to A17 stage, recorded before any
  /// check: what a real server has received even when it answers an error.
  final stageSubmissions =
      <({String device, String scopeId, String kind, List<int> ct})>[];

  /// Hook run before each request: (device, method name). A throw there
  /// simulates a crash or a lost answer.
  void Function(String device, String method)? beforeCall;

  /// Hook run after a successful request (the answer is lost if it throws).
  void Function(String device, String method)? afterCall;

  String identityOf(String device) => devices[device]?.identity ?? device;

  List<String> devicesOf(String identity) => [
    for (final d in devices.values)
      if (d.identity == identity) d.id,
  ]..sort((a, b) => a == identity ? -1 : (b == identity ? 1 : 0));

  FakeSpaceApi api(String deviceId) => FakeSpaceApi(this, deviceId);

  // ------------------------------------------------------------------
  // Helpers
  // ------------------------------------------------------------------

  FakeSpace space(String spaceId, String identity) {
    final s = spaces[spaceId];
    if (s == null || !s.members.containsKey(identity)) {
      throw _err(404, 'space_not_found');
    }
    return s;
  }

  bool isBot(String identity) => devices[identity]?.isBot ?? false;

  bool isAdmin(FakeSpace s, String identity) =>
      s.members[identity] == 'owner' || s.members[identity] == 'admin';

  List<String> managers(FakeSpace s, FakeChannel c) => [
    for (final m in c.members)
      if (m == c.createdBy || isAdmin(s, m)) m,
  ];

  void bump(FakeSpace s) => s.memberVersion++;

  String keyKindOf(FakeSpace s, String scopeId) {
    if (scopeId == s.id) return SpaceKeyKind.space;
    return s.channels[scopeId]!.visibility == 'private'
        ? SpaceKeyKind.private
        : SpaceKeyKind.open;
  }

  int keyEpochOf(FakeSpace s, String scopeId) {
    if (scopeId == s.id) return s.keyEpoch;
    final c = s.channels[scopeId]!;
    return c.visibility == 'private' ? c.keyEpoch : s.keyEpoch;
  }

  bool pendingOf(FakeSpace s, String scopeId) {
    if (scopeId == s.id) return s.rekeyPending;
    final c = s.channels[scopeId]!;
    return c.visibility == 'private' ? c.rekeyPending : s.rekeyPending;
  }

  bool inScope(FakeSpace s, String scopeId, String identity) {
    if (scopeId == s.id) return s.members.containsKey(identity);
    return s.channels[scopeId]?.members.contains(identity) ?? false;
  }

  Map<String, dynamic>? keyJson(FakeSpace s, String scopeId, int epoch) {
    final k = s.keys['$scopeId/$epoch'];
    if (k == null) return null;
    return {
      'epoch': epoch,
      'commitment': base64Encode(k.commitment),
      'signature': base64Encode(k.signature),
      'signer': k.signer,
      'signerRole': k.signerRole,
    };
  }

  String writerRole(FakeSpace s, String identity, String scopeId) {
    final role = s.members[identity]!;
    if (role == 'owner' || role == 'admin') return role;
    if (isBot(identity)) return 'bot';
    final c = s.channels[scopeId];
    if (c != null && managers(s, c).contains(identity)) return 'manager';
    return 'member';
  }

  /// Adds a human to every open channel (derived membership). A bot gets
  /// only the space row (decision D11: bots are added per channel), unless
  /// it joins by an invite ([botEntersDefaultChannel], A16).
  void addHuman(
    FakeSpace s,
    String identity,
    String role, {
    bool botEntersDefaultChannel = false,
  }) {
    s.members[identity] = role;
    if (!isBot(identity)) {
      for (final c in s.channels.values) {
        if (c.visibility == 'open') c.members.add(identity);
      }
    } else if (botEntersDefaultChannel) {
      s.channels[s.defaultChannelId]!.members.add(identity);
    }
    bump(s);
  }

  /// A7 effects.
  void removeIdentity(FakeSpace s, String identity) {
    s.members.remove(identity);
    final channels = <String>{};
    for (final c in s.channels.values) {
      if (c.members.remove(identity)) {
        channels.add(c.id);
        if (c.visibility == 'private') c.rekeyPending = true;
      }
    }
    for (final r in s.rekeys.values) {
      if (r.scopeId == s.id || channels.contains(r.scopeId)) {
        r.memberRemoved = true;
      }
    }
    for (final i in s.invites.values) {
      if (i.createdBy == identity) i.revoked = true;
    }
    s.rekeyPending = true;
    bump(s);
  }

  /// The server rule for a device that stops being a verifiable signer (a
  /// companion removed from its list, a deleted device;
  /// ChannelMutationService.FlagRekeyForLostSignersAsync): every scope
  /// whose current key it signed or that holds a blob it sealed gets a
  /// pending rotation.
  void flagLostSigner(String device) {
    for (final s in spaces.values) {
      if (keys(s, s.id, s.keyEpoch)?.signer == device ||
          s.blobs.values.any(
            (b) => b.updatedBy == device && b.keyKind != 'p',
          )) {
        s.rekeyPending = true;
      }
      for (final c in s.channels.values) {
        if (c.visibility != 'private') continue;
        if (keys(s, c.id, c.keyEpoch)?.signer == device ||
            s.blobs.entries.any(
              (e) =>
                  e.key.startsWith('${c.id}/') &&
                  e.value.updatedBy == device &&
                  e.value.keyKind == 'p',
            )) {
          c.rekeyPending = true;
        }
      }
    }
  }

  FakeKeyRow? keys(FakeSpace s, String scopeId, int epoch) =>
      s.keys['$scopeId/$epoch'];

  List<Map<String, dynamic>> slots(FakeSpace s, String scopeId) {
    final scopes = scopeId == s.id
        ? [
            s.id,
            for (final c in s.channels.values)
              if (c.visibility == 'open') c.id,
          ]
        : [scopeId];
    return [
      for (final scope in scopes)
        for (final kind in SpaceBlobKind.all)
          if (s.blobs['$scope/$kind'] != null)
            {
              'scopeId': scope,
              'kind': kind,
              'version': s.blobs['$scope/$kind']!.version,
            },
    ];
  }

  Map<String, dynamic> spaceJson(FakeSpace s, String identity) {
    final role = s.members[identity]!;
    final admin = role == 'owner' || role == 'admin';
    return {
      'spaceId': s.id,
      'role': role,
      'keyEpoch': s.keyEpoch,
      'rekeyPending': s.rekeyPending,
      'rekeyPendingSince': null,
      'memberVersion': s.memberVersion,
      'deviceCount': 0,
      'defaultChannelId': s.defaultChannelId,
      'key': keyJson(s, s.id, s.keyEpoch),
      'settings': {
        'membersCanCreateChannels': s.membersCanCreateChannels,
        'membersCanInvite': s.membersCanInvite,
        'canvasEdit': s.canvasEdit,
        'botsEditCanvas': s.botsEditCanvas,
      },
      'members': [
        for (final e in s.members.entries)
          {
            'deviceId': e.key,
            'role': e.value,
            'joinedAt': '2026-12-09T10:00:00Z',
            'userHandle': devices[e.key]?.handle ?? '',
            'displayName': devices[e.key]?.displayName,
            'isBot': isBot(e.key),
          },
      ],
      'channels': [
        for (final c in s.channels.values)
          if (c.members.contains(identity) || c.visibility == 'open' || admin)
            _channelJson(s, c, c.members.contains(identity)),
      ],
      'blobs': {
        'state': s.blobs['${s.id}/state']?.meta(),
        'canvas': s.blobs['${s.id}/canvas']?.meta(),
      },
    };
  }

  Map<String, dynamic> _channelJson(FakeSpace s, FakeChannel c, bool member) {
    final private = c.visibility == 'private';
    return {
      'groupId': c.id,
      'visibility': c.visibility,
      'archived': c.archived,
      'isMember': member,
      'memberCount': c.members.length,
      'deviceCount': 0,
      'keyEpoch': c.keyEpoch,
      'rekeyPending': c.rekeyPending,
      'key': private && member ? keyJson(s, c.id, c.keyEpoch) : null,
      'createdBy': c.createdBy,
      'managers': managers(s, c),
      'botDeviceIds': [
        for (final m in c.members)
          if (isBot(m)) m,
      ],
      'state': private && !member ? null : s.blobs['${c.id}/state']?.meta(),
      'canvas': private && !member ? null : s.blobs['${c.id}/canvas']?.meta(),
    };
  }

  String newId() {
    _ids++;
    return '00000000-0000-4000-8000-${_ids.toRadixString(16).padLeft(12, '0')}';
  }
}

class FakeSpaceApi implements SpaceApi {
  FakeSpaceApi(this.server, this.device);
  final FakeSpaceServer server;
  final String device;

  String get me => server.identityOf(device);

  // No "primary only" rule (server 1.5.0, spec
  // 2026-12-17-any-device-management C1): every call below is authorized
  // by [me], the identity; [device] is only recorded as signer and author.

  Future<T> _run<T>(String method, T Function() body) async {
    if (server.offline.contains(device)) {
      throw const SpaceApiException(0, 'offline');
    }
    server.beforeCall?.call(device, method);
    server._admit(device, method);
    final result = body();
    server.afterCall?.call(device, method);
    return result;
  }

  KeyDto? _k(Map<String, dynamic>? json) => KeyDto.fromJson(json);

  @override
  Future<int> createSpace({
    required String spaceId,
    required String defaultChannelId,
    required KeyProofDto key,
    required List<int> state,
    required List<int> defaultChannelState,
  }) => _run('createSpace', () {
    if (server.spaces.containsKey(spaceId)) throw _err(409, 'space_exists');
    final s = FakeSpace(spaceId, defaultChannelId);
    s.members[me] = 'owner';
    final c = FakeChannel(defaultChannelId, 'open', me)..members.add(me);
    s.channels[c.id] = c;
    s.keys['$spaceId/1'] = FakeKeyRow(
      key.commitment,
      key.signature,
      device,
      'owner',
    );
    s.blobs['$spaceId/state'] = FakeBlob(
      1,
      's',
      1,
      device,
      'owner',
      Uint8List.fromList(state),
    );
    s.blobs['$defaultChannelId/state'] = FakeBlob(
      1,
      'o',
      1,
      device,
      'owner',
      Uint8List.fromList(defaultChannelState),
    );
    server.spaces[spaceId] = s;
    return s.memberVersion;
  });

  @override
  Future<List<SpaceSummary>> listSpaces() => _run('listSpaces', () {
    return [
      for (final s in server.spaces.values)
        if (s.members.containsKey(me))
          SpaceSummary(
            spaceId: s.id,
            role: s.members[me]!,
            keyEpoch: s.keyEpoch,
            rekeyPending: s.rekeyPending,
            memberVersion: s.memberVersion,
            memberCount: s.members.length,
            defaultChannelId: s.defaultChannelId,
            stateVersion: s.blobs['${s.id}/state']?.version ?? 0,
          ),
    ];
  });

  @override
  Future<SpaceDto> getSpace(String spaceId) => _run('getSpace', () {
    final s = server.space(spaceId, me);
    return SpaceDto.fromJson(server.spaceJson(s, me));
  });

  @override
  Future<SpaceSettings> patchSpace(
    String spaceId, {
    bool? membersCanCreateChannels,
    bool? membersCanInvite,
    String? canvasEdit,
    bool? botsEditCanvas,
  }) => _run('patchSpace', () {
    final s = server.space(spaceId, me);
    if (!server.isAdmin(s, me)) throw _err(403, 'not_allowed');
    if (membersCanCreateChannels != null) {
      s.membersCanCreateChannels = membersCanCreateChannels;
    }
    if (membersCanInvite != null) s.membersCanInvite = membersCanInvite;
    if (canvasEdit != null) s.canvasEdit = canvasEdit;
    if (botsEditCanvas != null) s.botsEditCanvas = botsEditCanvas;
    return SpaceSettings.fromJson(server.spaceJson(s, me)['settings']);
  });

  @override
  Future<void> deleteSpace(String spaceId) => _run('deleteSpace', () {
    final s = server.space(spaceId, me);
    if (s.members[me] != 'owner') throw _err(403, 'not_allowed');
    server.spaces.remove(spaceId);
  });

  @override
  Future<({String identityId, String role})> addMember(
    String spaceId,
    String deviceId,
  ) => _run('addMember', () {
    final s = server.space(spaceId, me);
    if (!server.isAdmin(s, me)) throw _err(403, 'not_allowed');
    final identity = server.identityOf(deviceId);
    if (s.members.containsKey(identity)) throw _err(409, 'already_member');
    server.addHuman(s, identity, 'member');
    return (identityId: identity, role: 'member');
  });

  @override
  Future<void> removeMember(String spaceId, String deviceId) =>
      _run('removeMember', () {
        final s = server.space(spaceId, me);
        final target = server.identityOf(deviceId);
        if (target != me && !server.isAdmin(s, me)) {
          throw _err(403, 'not_allowed');
        }
        if (!s.members.containsKey(target)) throw _err(404, 'not_a_member');
        server.removeIdentity(s, target);
      });

  @override
  Future<String> setRole(String spaceId, String deviceId, String role) =>
      _run('setRole', () {
        final s = server.space(spaceId, me);
        if (s.members[me] != 'owner') throw _err(403, 'not_allowed');
        s.members[server.identityOf(deviceId)] = role;
        server.bump(s);
        return role;
      });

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
  }) => _run('createChannel', () {
    final s = server.space(spaceId, me);
    if (!server.isAdmin(s, me) && !s.membersCanCreateChannels) {
      throw _err(403, 'not_allowed');
    }
    if (s.channels.containsKey(groupId)) throw _err(409, 'channel_exists');
    if (visibility == 'open' && s.rekeyPending) {
      throw _err(409, 'rekey_pending');
    }
    if (visibility == 'open' && keyEpoch != null && keyEpoch != s.keyEpoch) {
      throw _err(409, 'stale_key_epoch');
    }
    final c = FakeChannel(groupId, visibility, me);
    if (visibility == 'open') {
      for (final m in s.members.keys) {
        if (!server.isBot(m)) c.members.add(m);
      }
    } else {
      c.members
        ..add(me)
        ..addAll(memberDeviceIds.map(server.identityOf));
      c.keyEpoch = 1;
      s.keys['$groupId/1'] = FakeKeyRow(
        key!.commitment,
        key.signature,
        device,
        server.writerRole(s, me, groupId) == 'member'
            ? 'manager'
            : server.writerRole(s, me, groupId),
      );
    }
    c.members.addAll(botDeviceIds.map(server.identityOf));
    s.channels[groupId] = c;
    final epoch = visibility == 'open' ? s.keyEpoch : 1;
    s.blobs['$groupId/state'] = FakeBlob(
      1,
      visibility == 'open' ? 'o' : 'p',
      epoch,
      device,
      server.isAdmin(s, me) ? s.members[me]! : 'manager',
      Uint8List.fromList(state),
    );
    server.bump(s);
  });

  @override
  Future<void> setChannelArchived(
    String spaceId,
    String groupId, {
    required bool archived,
  }) => _run('setChannelArchived', () {
    server.space(spaceId, me).channels[groupId]!.archived = archived;
  });

  @override
  Future<void> deleteChannel(String spaceId, String groupId) =>
      throw UnimplementedError();

  @override
  Future<void> setDefaultChannel(String spaceId, String groupId) =>
      throw UnimplementedError();

  @override
  Future<void> moveGroupIntoSpace(
    String groupId, {
    required String spaceId,
    required KeyProofDto key,
    required List<int> state,
  }) => throw UnimplementedError();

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
  }) => _run('createInvite', () {
    final s = server.space(spaceId, me);
    if (!server.isAdmin(s, me) && !s.membersCanInvite) {
      throw _err(403, 'not_allowed');
    }
    if (s.rekeyPending) throw _err(409, 'rekey_pending');
    if (keyEpoch != s.keyEpoch) throw _err(409, 'stale_key_epoch');
    final i = FakeInvite(inviteId, me, authTokenHash, wrappedKey, keyEpoch)
      ..maxUses = maxUses
      ..allowBots = allowBots;
    s.invites[inviteId] = i;
    return InviteDto(inviteId: inviteId, createdBy: me, keyEpoch: keyEpoch);
  });

  @override
  Future<List<InviteDto>> listInvites(String spaceId) =>
      _run('listInvites', () {
        final s = server.space(spaceId, me);
        return [
          for (final i in s.invites.values)
            InviteDto(
              inviteId: i.id,
              createdBy: i.createdBy,
              keyEpoch: i.keyEpoch,
              revoked: i.revoked,
              stale: i.keyEpoch != s.keyEpoch,
              uses: i.uses,
            ),
        ];
      });

  @override
  Future<void> revokeInvite(String spaceId, String inviteId) =>
      _run('revokeInvite', () {
        server.space(spaceId, me).invites[inviteId]?.revoked = true;
      });

  @override
  Future<void> rewrapInvite(
    String spaceId,
    String inviteId, {
    required List<int> wrappedKey,
    required int keyEpoch,
  }) => _run('rewrapInvite', () {
    final s = server.space(spaceId, me);
    final i = s.invites[inviteId];
    if (i == null || i.revoked) throw _err(404, 'invite_not_found');
    if (i.createdBy != me) throw _err(403, 'not_allowed');
    if (s.rekeyPending) throw _err(409, 'rekey_pending');
    i
      ..wrapped = wrappedKey
      ..keyEpoch = keyEpoch;
  });

  (FakeSpace, FakeInvite) _usable(String inviteId, List<int> authToken) {
    for (final s in server.spaces.values) {
      final i = s.invites[inviteId];
      if (i == null) continue;
      final ok =
          constantTimeEquals(inviteAuthTokenHash(authToken), i.hash) &&
          !i.revoked &&
          (i.maxUses == null || i.uses < i.maxUses!) &&
          i.keyEpoch == s.keyEpoch;
      if (ok) return (s, i);
    }
    throw _err(404, 'invite_not_found');
  }

  @override
  Future<InvitePreviewDto> previewInvite(
    String inviteId,
    List<int> authToken,
  ) => _run('previewInvite', () {
    final (s, i) = _usable(inviteId, authToken);
    return InvitePreviewDto.fromJson({
      'spaceId': s.id,
      'memberCount': s.members.length,
      'keyEpoch': s.keyEpoch,
      'key': server.keyJson(s, s.id, s.keyEpoch),
      'wrappedKey': base64Encode(i.wrapped),
      'state': s.blobs['${s.id}/state']?.toJson(),
    });
  });

  @override
  Future<JoinSpaceDto> joinSpace(String inviteId, List<int> authToken) =>
      _run('joinSpace', () {
        final (s, i) = _usable(inviteId, authToken);
        if (server.isBot(me) && !i.allowBots) {
          throw _err(403, 'bots_not_allowed');
        }
        if (!s.members.containsKey(me)) {
          server.addHuman(s, me, 'member', botEntersDefaultChannel: true);
          i.uses++;
        }
        return JoinSpaceDto.fromJson({
          'spaceId': s.id,
          'role': s.members[me],
          'keyEpoch': s.keyEpoch,
          'key': server.keyJson(s, s.id, s.keyEpoch),
          'wrappedKey': base64Encode(i.wrapped),
          'defaultChannelId': s.defaultChannelId,
        });
      });

  int _targetEpoch(FakeSpace s, String scopeId, String? target) {
    if (scopeId == s.id) return s.keyEpoch + 1;
    if (target == 'open') return s.keyEpoch;
    return s.channels[scopeId]!.keyEpoch + 1;
  }

  @override
  Future<RekeyBeginDto> beginRekey(
    String spaceId, {
    required String scopeId,
    required int epoch,
    KeyProofDto? key,
    String? targetVisibility,
  }) => _run('beginRekey', () {
    final s = server.space(spaceId, me);
    if (scopeId == s.id) {
      if (!server.isAdmin(s, me)) throw _err(403, 'not_allowed');
    } else {
      final c = s.channels[scopeId];
      if (c == null) throw _err(404, 'channel_not_found');
      if (!server.managers(s, c).contains(me) && !server.isAdmin(s, me)) {
        throw _err(403, 'not_allowed');
      }
      if (targetVisibility == 'open' && s.rekeyPending) {
        throw _err(409, 'rekey_pending');
      }
    }
    if (epoch != _targetEpoch(s, scopeId, targetVisibility)) {
      throw _err(409, 'stale_key_epoch');
    }
    for (final r in s.rekeys.values.toList()) {
      if (r.scopeId != scopeId) continue;
      if (r.startedBy == device) {
        s.rekeys.remove(r.id);
      } else {
        throw _err(409, 'rekey_in_progress');
      }
    }
    final id = server.newId();
    s.rekeys[id] = FakeRekey(
      id,
      scopeId,
      epoch,
      key == null
          ? null
          : FakeKeyRow(
              key.commitment,
              key.signature,
              device,
              server.isAdmin(s, me) ? s.members[me]! : 'manager',
            ),
      targetVisibility,
      device,
    );
    return RekeyBeginDto.fromJson({
      'rekeyId': id,
      'memberVersion': s.memberVersion,
      'slots': server.slots(s, scopeId),
    });
  });

  FakeRekey _rekey(FakeSpace s, String rekeyId) {
    final r = s.rekeys[rekeyId];
    if (r == null || r.startedBy != device) throw _err(404, 'rekey_not_found');
    return r;
  }

  @override
  Future<void> stageRekeyBlob(
    String spaceId,
    String rekeyId, {
    required String scopeId,
    required String kind,
    required int baseVersion,
    required List<int> ciphertext,
  }) => _run('stageRekeyBlob', () {
    server.stageSubmissions.add((
      device: device,
      scopeId: scopeId,
      kind: kind,
      ct: List<int>.of(ciphertext),
    ));
    final s = server.space(spaceId, me);
    final r = _rekey(s, rekeyId);
    final slot = server
        .slots(s, r.scopeId)
        .where((x) => x['scopeId'] == scopeId && x['kind'] == kind);
    if (slot.isEmpty) throw _err(400, 'invalid_slot');
    final current = s.blobs['$scopeId/$kind']!;
    if (current.version != baseVersion) {
      throw _err(409, 'version_conflict', {'current': current.toJson()});
    }
    r.staged['$scopeId/$kind'] = (
      base: baseVersion,
      ct: Uint8List.fromList(ciphertext),
    );
  });

  @override
  Future<void> commitRekey(
    String spaceId,
    String rekeyId, {
    required int memberVersion,
    Map<String, List<int>> invites = const {},
  }) => _run('commitRekey', () {
    final s = server.space(spaceId, me);
    final r = _rekey(s, rekeyId);
    if (r.epoch != _targetEpoch(s, r.scopeId, r.target)) {
      throw _err(409, 'stale_key_epoch');
    }
    if (r.memberRemoved || memberVersion != s.memberVersion) {
      throw _err(409, 'membership_changed', {
        'memberVersion': s.memberVersion,
        'removed': r.memberRemoved,
      });
    }
    final slots = server.slots(s, r.scopeId);
    final missing = [
      for (final x in slots)
        if (!r.staged.containsKey('${x['scopeId']}/${x['kind']}')) x,
    ];
    if (missing.isNotEmpty) {
      throw _err(409, 'rekey_incomplete', {'missing': missing});
    }
    for (final x in slots) {
      final key = '${x['scopeId']}/${x['kind']}';
      if (r.staged[key]!.base != x['version']) {
        throw _err(409, 'version_conflict', {
          'scopeId': x['scopeId'],
          'kind': x['kind'],
          'current': s.blobs[key]!.toJson(),
        });
      }
    }
    // Apply.
    final role = server.isAdmin(s, me) ? s.members[me]! : 'manager';
    if (r.scopeId == s.id) {
      s.keyEpoch = r.epoch;
      s.rekeyPending = false;
      s.keys['${s.id}/${r.epoch}'] = r.key!;
      for (final e in invites.entries) {
        final i = s.invites[e.key];
        if (i == null || i.revoked || i.createdBy != me) continue;
        i
          ..wrapped = e.value
          ..keyEpoch = r.epoch;
      }
    } else {
      final c = s.channels[r.scopeId]!;
      if (r.target == 'open') {
        c.visibility = 'open';
        for (final m in s.members.keys) {
          if (!server.isBot(m)) c.members.add(m);
        }
        server.bump(s);
      } else {
        c
          ..visibility = 'private'
          ..keyEpoch = r.epoch
          ..rekeyPending = false;
        s.keys['${c.id}/${r.epoch}'] = r.key!;
      }
    }
    for (final x in slots) {
      final scope = x['scopeId'] as String;
      final key = '$scope/${x['kind']}';
      final staged = r.staged[key]!;
      s.blobs[key] = FakeBlob(
        staged.base + 1,
        server.keyKindOf(s, scope),
        server.keyEpochOf(s, scope),
        device,
        role,
        staged.ct,
      );
    }
    s.rekeys.remove(rekeyId);
  });

  @override
  Future<BlobDto?> getBlob(String spaceId, String scopeId, String kind) =>
      _run('getBlob', () {
        final s = server.space(spaceId, me);
        if (!server.inScope(s, scopeId, me)) {
          throw _err(404, 'channel_not_found');
        }
        return s.blobs['$scopeId/$kind']?.dto();
      });

  @override
  Future<BlobWriteDto> putBlob(
    String spaceId,
    String scopeId,
    String kind, {
    required int baseVersion,
    required int keyEpoch,
    required List<int> ciphertext,
    String? keyKind,
  }) => _run('putBlob', () {
    final s = server.space(spaceId, me);
    if (!server.inScope(s, scopeId, me)) throw _err(404, 'channel_not_found');
    final role = server.writerRole(s, me, scopeId);
    final allowed = kind == 'state'
        ? (scopeId == s.id
              ? role == 'owner' || role == 'admin'
              : role != 'member' && role != 'bot')
        : spaceBlobWriteAllowed(
            kind: kind,
            spaceScope: scopeId == s.id,
            authorRole: role,
            canvasEdit: s.canvasEdit,
            botsEditCanvas: s.botsEditCanvas,
          );
    if (!allowed) throw _err(403, 'not_allowed');
    if (server.pendingOf(s, scopeId)) throw _err(409, 'rekey_pending');
    if (keyEpoch != server.keyEpochOf(s, scopeId) ||
        (keyKind != null && keyKind != server.keyKindOf(s, scopeId))) {
      throw _err(409, 'stale_key_epoch', {
        'keyEpoch': server.keyEpochOf(s, scopeId),
        'keyKind': server.keyKindOf(s, scopeId),
      });
    }
    final current = s.blobs['$scopeId/$kind'];
    if ((current?.version ?? 0) != baseVersion) {
      throw _err(409, 'version_conflict', {'current': current?.toJson()});
    }
    s.blobs['$scopeId/$kind'] = FakeBlob(
      baseVersion + 1,
      server.keyKindOf(s, scopeId),
      keyEpoch,
      device,
      role,
      Uint8List.fromList(ciphertext),
    );
    return BlobWriteDto(
      version: baseVersion + 1,
      keyEpoch: keyEpoch,
      authorRole: role,
    );
  });

  @override
  Future<void> putCapabilities(String deviceId, List<String> capabilities) =>
      _run('putCapabilities', () {
        if (deviceId != device) throw _err(403, 'forbidden');
        server.devices[deviceId]!.capabilities = List.of(capabilities);
      });

  @override
  Future<Map<String, List<String>>> queryCapabilities(List<String> deviceIds) =>
      _run('queryCapabilities', () {
        return {
          for (final id in deviceIds)
            if (server.devices[id] != null)
              id: server.devices[id]!.capabilities,
        };
      });

  ({FakeSpace space, FakeChannel channel}) _managed(String groupId) {
    for (final s in server.spaces.values) {
      final c = s.channels[groupId];
      if (c == null) continue;
      if (!s.members.containsKey(me)) throw _err(403, 'http_403');
      // CanManageChannelAsync: the owner, an admin, or a manager (the
      // creator while a member of the channel).
      if (!server.isAdmin(s, me) && !server.managers(s, c).contains(me)) {
        throw _err(403, 'http_403');
      }
      return (space: s, channel: c);
    }
    throw _err(404, 'http_404');
  }

  @override
  Future<String?> addChannelMember(String groupId, String deviceId) =>
      _run('addChannelMember', () {
        final (:space, :channel) = _managed(groupId);
        if (server.isBot(me)) throw _err(403, 'not_allowed');
        final target = server.identityOf(deviceId);
        if (!space.members.containsKey(target)) {
          throw _err(409, 'not_a_space_member');
        }
        if (channel.visibility == 'open' && !server.isBot(target)) {
          throw _err(409, 'open_channel');
        }
        if (!channel.members.add(target)) throw _err(409, 'already_member');
        server.bump(space);
        return server.oldChannelAddAnswer ? null : target;
      });

  @override
  Future<void> removeChannelMember(String groupId, String deviceId) =>
      _run('removeChannelMember', () {
        final target = server.identityOf(deviceId);
        if (target != me) _managed(groupId);
        for (final s in server.spaces.values) {
          final c = s.channels[groupId];
          if (c == null) continue;
          if (!c.members.contains(target)) throw _err(404, 'http_404');
          if (c.visibility == 'open' && !server.isBot(target)) {
            throw _err(409, 'open_channel');
          }
          c.members.remove(target);
          if (c.visibility == 'private') {
            c.rekeyPending = true;
            for (final r in s.rekeys.values) {
              if (r.scopeId == groupId) r.memberRemoved = true;
            }
          }
          server.bump(s);
          return;
        }
        throw _err(404, 'http_404');
      });

  @override
  Future<List<String>> channelMembers(String groupId) =>
      _run('channelMembers', () {
        for (final s in server.spaces.values) {
          final c = s.channels[groupId];
          if (c == null) continue;
          if (!c.members.contains(me)) throw _err(404, 'group_not_found');
          return c.members.toList();
        }
        throw _err(404, 'group_not_found');
      });

  @override
  Future<Map<String, dynamic>?> keyBundle(String deviceId) =>
      _run('keyBundle', () => server.devices[deviceId]?.bundle);

  @override
  Future<Map<String, dynamic>?> deviceList(String deviceId) =>
      _run('deviceList', () => server.deviceLists[deviceId]);

  /// Unused by the tests but part of the interface.
  KeyDto? keyOf(String spaceId, String scopeId, int epoch) =>
      _k(server.keyJson(server.spaces[spaceId]!, scopeId, epoch));
}
