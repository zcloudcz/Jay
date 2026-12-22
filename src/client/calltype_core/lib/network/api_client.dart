import 'dart:async';

import 'package:calltype_protocol/crypto/push_seal.dart' show base64UrlNoPad;
import 'package:dio/dio.dart';

import '../auth/auth_service.dart';
import '../push/gateway_keys.dart' show PushGatewayOffer;
import 'bot_dtos.dart';
import 'channel_dtos.dart';
import 'group_dtos.dart';
import 'mfa_api.dart' show MfaRequiredException;

/// REST client for the CallType backend API.
///
/// Wraps [Dio] to provide typed methods for every server endpoint the
/// client needs. Each method documents the endpoint it calls and the
/// shape of its response so callers don't need to guess at JSON keys.
///
/// When an [AuthService] is provided, every request carries the device's
/// JWT as a Bearer header (all server endpoints except registration,
/// health, and the auth endpoints themselves require it). A 401 response
/// triggers ONE forced token refresh + retry — this covers token expiry
/// between the local freshness check and the server's validation.
///
/// The base URL is injected via constructor so the app can point at
/// different environments (localhost during dev, staging, production)
/// without rebuilding.
class ApiClient {
  ApiClient({
    required String baseUrl,
    AuthService? authService,
    Dio? dio,
    DateTime Function() now = DateTime.now,
    Duration connectTimeout = const Duration(seconds: 15),
    Duration requestTimeout = const Duration(seconds: 30),
  }) : _dio = dio ?? Dio(BaseOptions(baseUrl: baseUrl)),
       _now = now {
    // First, so every later interceptor and the adapter see the limits.
    _dio.interceptors.add(_DeadlineInterceptor(connectTimeout, requestTimeout));
    // Dio runs request interceptors in the order they were added, and the
    // LAST one to write the Authorization header wins. The step-up interceptor
    // therefore goes AFTER the auth one: added first, its header was silently
    // overwritten by the normal device token and every admin call kept
    // answering mfa_required (found by the live E2E run — the contract tests
    // had built the client without an AuthService and could not see it).
    if (authService != null) {
      _dio.interceptors.add(_AuthInterceptor(authService, _dio));
    }
    _dio.interceptors.add(_StepUpInterceptor(this));
  }

  final Dio _dio;
  final DateTime Function() _now;

  Dio get transport => _dio;

  // -- MFA step-up token (N03c) ------------------------------------------
  // Kept IN MEMORY ONLY — never written to SecretStore, never logged. It
  // proves a recent TOTP/backup-code check to org/emergency admin endpoints
  // (MfaAuthHelper.RequireStepUp on the server) and must never reach the
  // SignalR hub, which authenticates with the normal device JWT via
  // AuthService directly and never touches this ApiClient/Dio instance.
  String? _stepUpToken;
  DateTime? _stepUpExpiresAt;

  /// Stashes the step-up token returned by `verifyMfa` so subsequent
  /// requests carry it automatically. [expiresAt] is the server's own
  /// expiry; a small safety margin is applied when deciding whether it is
  /// still usable (see [_StepUpInterceptor]).
  void setStepUpToken(String token, DateTime expiresAt) {
    _stepUpToken = token;
    _stepUpExpiresAt = expiresAt;
  }

  /// Drops the step-up token immediately (explicit logout/step-down, or the
  /// interceptor discovering it has expired).
  void clearStepUp() {
    _stepUpToken = null;
    _stepUpExpiresAt = null;
  }

  /// A small margin before the server-declared expiry, same idea as
  /// [AuthService]'s token refresh margin — never send a token that is
  /// about to be rejected mid-flight.
  static const _stepUpExpiryMargin = Duration(seconds: 30);

  String? get _validStepUpToken {
    final token = _stepUpToken;
    final expiresAt = _stepUpExpiresAt;
    if (token == null || expiresAt == null) return null;
    if (!_now().isBefore(expiresAt.subtract(_stepUpExpiryMargin))) {
      clearStepUp();
      return null;
    }
    return token;
  }

  Future<Map<String, dynamic>> createGroup(
    String name,
    List<String> memberDeviceIds, {
    String? organizationId,
  }) async {
    // Business groups have their own endpoint (E02): the server adds the
    // organization's auditor member atomically and checks enrollment. The
    // anonymous request stays byte-identical to before Business mode existed.
    final response = organizationId == null
        ? await _dio.post<Map<String, dynamic>>(
            '/groups',
            data: {'name': name, 'memberDeviceIds': memberDeviceIds},
          )
        : await _dio.post<Map<String, dynamic>>(
            '/groups/business',
            data: {
              'organizationId': organizationId,
              'memberDeviceIds': memberDeviceIds,
            },
          );
    return response.data!;
  }

  /// Current standalone memberships for this identity, independent of history.
  Future<List<String>> getGroupIds() async {
    final response = await _dio.get<List<dynamic>>('/groups');
    return response.data!.cast<String>().map((id) => id.toLowerCase()).toList();
  }

  Future<List<String>> getGroupMembers(String groupId) async {
    final response = await _dio.get<List<dynamic>>('/groups/$groupId/members');
    return response.data!
        .map((member) => (member as Map)['deviceId'] as String)
        .toList();
  }

  /// Like [getGroupMembers] but keeps the profile fields the server returns per
  /// member (used for @mention suggestions and sender names in groups).
  ///
  /// `userHandle`, `displayName` and `isBot` are optional on purpose: servers
  /// deployed before they were added return only deviceId/role/joinedAt.
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async {
    final response = await _dio.get<List<dynamic>>('/groups/$groupId/members');
    return response.data!.map((member) {
      final m = member as Map;
      return GroupMemberInfo(
        deviceId: m['deviceId'] as String,
        userHandle: m['userHandle'] as String?,
        displayName: m['displayName'] as String?,
        isBot: m['isBot'] == true,
        role: (m['role'] as String?) ?? 'member',
        joinedAt: m['joinedAt'] is String
            ? DateTime.tryParse(m['joinedAt'] as String)?.toUtc()
            : null,
      );
    }).toList();
  }

  // -- Bot conversations + mutes (2026-11-05 contract) ------------------------

  /// DELETE /groups/{id}/members/{deviceId}. An admin removes anybody; any
  /// device of an identity may remove that identity's own member device
  /// (leaving, spec 2026-11-09-delete-chats-contacts D5). The last admin
  /// gets 409 with `code: last_admin`.
  Future<void> removeGroupMember(String groupId, String deviceId) =>
      _dio.delete<void>('/groups/$groupId/members/$deviceId');

  /// PUT /groups/{id}/members (admin only; in a space channel the server
  /// applies the channel rules instead). The agent API (arch-agent-api.md
  /// 3.1, `channels.members.add`) uses it for the bot's own identity.
  Future<void> addGroupMember(String groupId, String deviceId) =>
      _dio.put<void>('/groups/$groupId/members', data: {'deviceId': deviceId});

  /// GET /groups/{id}: the bot-talk setting and the caller's mute of the
  /// group. An old server omits both fields; they then read as "off".
  Future<GroupDetails> getGroup(String groupId) async {
    final response = await _dio.get<Map<String, dynamic>>('/groups/$groupId');
    return GroupDetails.fromJson(groupId, response.data ?? const {});
  }

  /// PUT /groups/{id}/bot-talk (admin only). Returns the stored setting.
  Future<BotTalkSettings> setGroupBotTalk(
    String groupId,
    BotTalkSettings settings,
  ) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/groups/$groupId/bot-talk',
      data: settings.toJson(),
    );
    return BotTalkSettings.fromJson(response.data);
  }

  /// PUT /groups/{id}/topic (admin only, spec 2026-11-13-group-topics S2):
  /// records a new topic version on the server. The content is NOT sent; the
  /// caller sends it E2E as `group-topic` with the returned version.
  Future<GroupTopicRecord> recordGroupTopic(String groupId) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/groups/$groupId/topic',
      data: const <String, dynamic>{},
    );
    final record = GroupTopicRecord.fromJson(response.data);
    if (record == null) {
      throw const FormatException('Invalid topic record from the server');
    }
    return record;
  }

  /// PUT /groups/{id}/members/{deviceId}/role (admin only, spec S1):
  /// [role] is `admin` or `member`. 409 `last_admin` when demoting the only
  /// admin, 400 `bot_cannot_be_admin`, 409 `auditor_immutable`.
  Future<void> setGroupMemberRole(
    String groupId,
    String deviceId,
    String role,
  ) => _dio.put<void>(
    '/groups/$groupId/members/$deviceId/role',
    data: {'role': role},
  );

  /// PUT /groups/{id}/mute -> 204. Mutes this device's pushes for the group.
  Future<void> setGroupMute(String groupId, MuteSetting mute) =>
      _dio.put<void>('/groups/$groupId/mute', data: mute.toJson());

  /// PUT /mutes/direct/{peerDeviceId} -> 204. Mutes the 1:1 conversation with
  /// the peer's whole identity (the server resolves its primary device).
  Future<void> setDirectMute(String peerDeviceId, MuteSetting mute) =>
      _dio.put<void>('/mutes/direct/$peerDeviceId', data: mute.toJson());

  /// GET /mutes: every mute of the calling device.
  Future<List<MuteEntry>> getMutes() async {
    final response = await _dio.get<List<dynamic>>('/mutes');
    return [
      for (final row in response.data ?? const [])
        if (row is Map) MuteEntry.fromJson(row),
    ];
  }

  // -- Background sync (spec 2026-12-19-background-sync) -----------------------

  /// GET /messages/pending: one page of this device's queued messages, in
  /// the shape of the hub's `ReceiveMessage` plus an opaque `cursor`. Reads
  /// only: the device does not become online for the hub. An older server
  /// answers 404 (DioException); the caller then leaves the sync alone.
  Future<PendingMessagesPage> getPendingMessages({
    String? after,
    int limit = 50,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/messages/pending',
      queryParameters: {'after': ?after, 'limit': limit},
    );
    final data = response.data ?? const {};
    return PendingMessagesPage(
      messages: [
        for (final row in data['messages'] as List? ?? const [])
          if (row is Map) Map<String, dynamic>.from(row),
      ],
      more: data['more'] == true,
    );
  }

  /// POST /messages/ack -> 204: acknowledges stored messages (1..100 per
  /// call, idempotent), exactly like the hub's `AcknowledgeMessage`.
  Future<void> acknowledgeMessages(
    List<({String senderId, String messageId})> items,
  ) => _dio.post<void>(
    '/messages/ack',
    data: {
      'items': [
        for (final i in items)
          {'senderId': i.senderId, 'messageId': i.messageId},
      ],
    },
  );

  /// POST /calls/pending/{callId}/decline -> 204: declines a call that
  /// rings on this device from its ring push, without the hub (call
  /// ringing spec R7, 1.9.0). WHY not the hub: the Android app is not
  /// running when "Decline" is pressed on the system call screen, and a
  /// hub connection made only for that registers the device as online
  /// (see MessageEndpoints on the server). The caller gets the same
  /// `hangup` / `declined` as from the hub's `DeclinePendingCall`. 204
  /// also when nothing is pending; a server before 1.9.0 answers 404
  /// (DioException) and the caller rings on to its timeout as before.
  Future<void> declinePendingCall(String callId) =>
      _dio.post<void>('/calls/pending/${Uri.encodeComponent(callId)}/decline');

  // -- Bot commands (2026-11-05 agent messaging contract) ---------------------

  /// GET /devices/{id}/bot-commands: the "/" commands a bot published. Empty
  /// for a non-bot or a bot without a list; 404 (DioException) for an unknown
  /// device.
  Future<List<BotCommand>> getBotCommands(String deviceId) async =>
      (await getBotMenu(deviceId)).commands;

  /// GET /devices/{id}/bot-commands with the additive `run` field: the menu
  /// and the advertised run options in one request (so one cache entry
  /// covers both). [BotMenu.run] is null without options or on an old
  /// server.
  Future<BotMenu> getBotMenu(String deviceId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/devices/$deviceId/bot-commands',
    );
    return BotMenu.fromJson(response.data);
  }

  /// PUT /devices/{id}/bot-run-options (bot only, self only): replaces the
  /// advertised run options; null clears them. Returns the stored options,
  /// null after a clear. 400 `invalid_bot_run_options`, 403 `not_a_bot`, and
  /// 404 from a server older than the endpoint (DioException).
  Future<BotRunOptions?> setBotRunOptions(
    String deviceId,
    BotRunOptions? options,
  ) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/devices/$deviceId/bot-run-options',
      // An empty object is the clear (no lists, no defaults, no flags).
      data: options?.toJson() ?? <String, dynamic>{},
    );
    return options == null ? null : BotRunOptions.fromJson(response.data);
  }

  /// PUT /devices/{id}/bot-commands: replaces this bot's list (empty = clear).
  /// Only the bot device itself may call it. Returns the list as stored.
  Future<List<BotCommand>> setBotCommands(
    String deviceId,
    List<BotCommand> commands,
  ) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/devices/$deviceId/bot-commands',
      data: {
        'commands': [for (final c in commands) c.toJson()],
      },
    );
    return BotCommand.listFromJson(response.data);
  }

  /// PUT /devices/{id}/bot-policy (bot only, self only): who may message
  /// this bot through the server (spec 2026-11-09-bot-access A1). [mode] is
  /// `open` or `owners`; [owners] are handles. The spaces extension
  /// (arch-delegation.md 6, the relay projection of a delegation list) adds
  /// [ownerIds] (identity ids; handles and ids together max 50),
  /// [spaceIds] (open channels of those spaces, max 20), [directSpaceIds]
  /// (1:1 from members of those spaces, max 20) and [groupIds] (exactly
  /// those groups, max 40); the bot must be a member of every listed space
  /// and group (400 `not_a_member`). Empty lists are left out of the body,
  /// so a bot without grants sends exactly the old body. Returns the stored
  /// owner handles.
  Future<List<String>> setBotPolicy(
    String deviceId, {
    required String mode,
    List<String> owners = const [],
    List<String> ownerIds = const [],
    List<String> spaceIds = const [],
    List<String> directSpaceIds = const [],
    List<String> groupIds = const [],
  }) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/devices/$deviceId/bot-policy',
      data: {
        'mode': mode,
        'owners': owners,
        if (ownerIds.isNotEmpty) 'ownerIds': ownerIds,
        if (spaceIds.isNotEmpty) 'spaceIds': spaceIds,
        if (directSpaceIds.isNotEmpty) 'directSpaceIds': directSpaceIds,
        if (groupIds.isNotEmpty) 'groupIds': groupIds,
      },
    );
    return [
      for (final h in (response.data?['owners'] as List? ?? const []))
        h as String,
    ];
  }

  /// GET /devices/{id}/one-time-prekeys/count (self only): how many of this
  /// device's one-time pre-keys the server still holds.
  Future<int> getOneTimePreKeyCount(String deviceId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/devices/$deviceId/one-time-prekeys/count',
    );
    return response.data?['count'] as int? ?? 0;
  }

  /// POST /devices/{id}/one-time-prekeys (self only): adds pre-keys, items
  /// `{keyId, publicKey}` (max 100 per call). Returns the new stored count.
  Future<int> uploadOneTimePreKeys(
    String deviceId,
    List<Map<String, dynamic>> oneTimePreKeys,
  ) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/devices/$deviceId/one-time-prekeys',
      data: {'oneTimePreKeys': oneTimePreKeys},
    );
    return response.data?['count'] as int? ?? 0;
  }

  // -- Device registration ---------------------------------------------------

  /// Registers a new anonymous device with the server.
  ///
  /// Uploads the device's public identity key, signed pre-key, and a batch
  /// of one-time pre-keys required for X3DH key agreement. The server
  /// assigns a device UUID and a human-readable handle (CT-XXXX-XXXX).
  ///
  /// [oneTimePreKeys] items are `{ keyId: int, publicKey: base64 }` — the
  /// keyId comes back to us later in pre-key messages so we can look up
  /// the matching private key locally.
  ///
  /// POST /devices
  Future<Map<String, dynamic>> registerDevice({
    required String identityKey,
    required String signedPreKey,
    required List<Map<String, dynamic>> oneTimePreKeys,
    String? signingKey,
    String? signature,
    bool? isBot,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/devices',
      data: {
        'identityKey': identityKey,
        'signedPreKey': signedPreKey,
        'oneTimePreKeys': oneTimePreKeys,
        'signingKey': signingKey,
        'signature': signature,
        // Self-declared and immutable server-side; only headless bots send
        // it. Omitted (not false) for the app so its request is unchanged.
        'isBot': ?isBot,
      },
    );
    return response.data!;
  }

  Future<Map<String, dynamic>> findDeviceByHandle(String handle) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/devices/by-handle/${Uri.encodeComponent(handle)}',
    );
    return response.data!;
  }

  /// The public profile of [deviceId]: `{deviceId, userHandle, isBot,
  /// displayName}`, the same fields as [findDeviceByHandle]. Unlike
  /// [getKeyBundle] it consumes no one-time pre-key, so it is safe for
  /// lookups such as naming a chat or adding its peer as a contact.
  ///
  /// GET /devices/{deviceId}/profile
  Future<Map<String, dynamic>> getDeviceProfile(String deviceId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/devices/${Uri.encodeComponent(deviceId)}/profile',
    );
    return response.data!;
  }

  // -- Key bundle ------------------------------------------------------------

  /// Fetches the X3DH key bundle for a remote device.
  ///
  /// The bundle contains the identity key, signed pre-key, and one
  /// one-time pre-key (consumed on use). The initiating device uses
  /// this bundle to perform X3DH and establish a Double Ratchet session
  /// without requiring the recipient to be online.
  ///
  /// GET /devices/{deviceId}/key-bundle
  Future<Map<String, dynamic>> getKeyBundle(String deviceId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/devices/$deviceId/key-bundle',
    );
    return response.data!;
  }

  // -- Multi-device ----------------------------------------------------------

  /// The signed device list [deviceId] belongs to (as primary or companion),
  /// or null when it is in none. The result is UNVERIFIED server data: pass
  /// it through DeviceDirectory.refresh, never use it directly.
  ///
  /// GET /devices/{deviceId}/device-list
  Future<Map<String, dynamic>?> getDeviceList(String deviceId) async {
    try {
      final response = await _dio.get<Map<String, dynamic>>(
        '/devices/$deviceId/device-list',
      );
      return response.data;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// The list [deviceId] itself SIGNED as a primary, also when it is a
  /// companion of another identity by now (then [getDeviceList] answers
  /// with that identity's list). Null when it never signed one. A server
  /// before 1.5.0 ignores the parameter and answers like [getDeviceList]:
  /// the caller must check `primaryDeviceId`. Raw and unverified like
  /// [getDeviceList]; only DeviceDirectory uses it.
  ///
  /// A separate method, not a parameter of [getDeviceList]: that one is
  /// overridden by many fakes, and an old fake answering this question
  /// with the current list would be the old server's behaviour anyway.
  ///
  /// GET /devices/{deviceId}/device-list?own=true
  Future<Map<String, dynamic>?> getOwnSignedDeviceList(String deviceId) async {
    try {
      final response = await _dio.get<Map<String, dynamic>>(
        '/devices/$deviceId/device-list',
        queryParameters: {'own': 'true'},
      );
      return response.data;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// Uploads a new version of this device's own list. 409 means the version
  /// did not grow or a listed device already belongs to another identity.
  ///
  /// PUT /devices/{primaryDeviceId}/device-list
  Future<void> putDeviceList(
    String primaryDeviceId, {
    required String payload,
    required String signature,
  }) => _dio.put<void>(
    '/devices/$primaryDeviceId/device-list',
    data: {'payload': payload, 'signature': signature},
  );

  // -- TURN credentials ------------------------------------------------------

  /// Fetches time-limited TURN relay credentials for WebRTC calls.
  ///
  /// TURN is needed when direct peer-to-peer connections fail due to
  /// symmetric NATs or restrictive firewalls. The credentials expire
  /// after [ttlSeconds] to limit abuse.
  ///
  /// GET /turn/credentials?deviceId={deviceId}
  Future<Map<String, dynamic>> getTurnCredentials(String deviceId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/turn/credentials',
      queryParameters: {'deviceId': deviceId},
    );
    return response.data!;
  }

  // -- Account (optional registration) ---------------------------------------

  /// Registers an optional account for cloud backup and multi-device sync.
  ///
  /// The [authKey] is derived client-side from the user's passphrase via
  /// Argon2id — the server only ever sees the derived key, never the raw
  /// passphrase. Registration is optional; the app works fully without it.
  ///
  /// POST /accounts
  Future<Map<String, dynamic>> registerAccount({
    required String email,
    required String authKey,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/accounts',
      data: {'email': email, 'authKey': authKey},
    );
    return response.data!;
  }

  /// Authenticates an existing account.
  ///
  /// Returns an account ID on success. Used when setting up a new device
  /// on an existing account (multi-device) or restoring from backup.
  ///
  /// POST /accounts/login
  Future<Map<String, dynamic>> login({
    required String email,
    required String authKey,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/accounts/login',
      data: {'email': email, 'authKey': authKey},
    );
    return response.data!;
  }

  // -- Push notifications -----------------------------------------------------

  /// Registers or updates the device's push notification token on the server.
  ///
  /// Called at app startup and whenever the platform token refreshes. The
  /// server uses it for a generic, localized "New message" push (never any
  /// content) while the device has no SignalR connection.
  ///
  /// [platform] is `fcm`, `apns` or `webpush` (for `webpush` [token] is the
  /// browser's `PushSubscription.toJSON()` as a JSON string). [locale] picks
  /// the language of those generic texts; the server stores it per device.
  ///
  /// PUT /devices/{deviceId}/push-token
  Future<void> updatePushToken({
    required String deviceId,
    required String token,
    required String platform,
    String? locale,
    bool ringCalls = false,
  }) async {
    await _dio.put(
      '/devices/$deviceId/push-token',
      data: {
        'token': token,
        'platform': platform,
        // Omitted, not null, when unknown: the server then keeps English
        // (contract 1.1 "default null = en") and the body stays what
        // callers without a locale always sent.
        'locale': ?locale,
        // Call ringing spec R2: an FCM device that shows a full-screen
        // incoming call for a data-only ring push says so explicitly. Only
        // sent when true, so other platforms keep the old body.
        if (ringCalls) 'ringCalls': true,
      },
    );
  }

  /// Registers the iOS PushKit (VoIP) token that lets the server ring this
  /// device through CallKit while the app is closed (call ringing spec 1.1).
  /// [token] is lowercase hex, 64..200 characters.
  ///
  /// PUT /devices/{deviceId}/voip-token
  Future<void> updateVoipToken({
    required String deviceId,
    required String token,
  }) async {
    await _dio.put('/devices/$deviceId/voip-token', data: {'token': token});
  }

  /// Forgets the VoIP token (notifications off, token invalidated).
  ///
  /// DELETE /devices/{deviceId}/voip-token
  Future<void> deleteVoipToken(String deviceId) async {
    await _dio.delete('/devices/$deviceId/voip-token');
  }

  /// Which private push gateway key the server uses
  /// (arch-private-push.md 4.1), or null when it has no gateway (404) or the
  /// body is not the documented shape. Callers seal ONLY to a key pinned in
  /// the build (`selectPinnedGatewayKey`); this answer only names it.
  /// Other errors are thrown so a transient failure is not mistaken for
  /// "no gateway" (which would downgrade a sealed device to a raw token).
  ///
  /// GET /push/gateway-key (anonymous)
  Future<PushGatewayOffer?> getPushGatewayKey() async {
    try {
      final response = await _dio.get<Object?>('/push/gateway-key');
      return PushGatewayOffer.fromJson(response.data);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// Registers a SEALED alert token (arch-private-push.md 4.1): the server
  /// stores the blob it cannot open, replacing any raw token in one update.
  /// [providerClass] is `fcm`, `apns` or `webpush`; [pushKey] the device's
  /// 32-byte key the server encrypts push data with.
  ///
  /// PUT /devices/{deviceId}/push-token
  Future<void> registerSealedPush({
    required String deviceId,
    required String providerClass,
    required String sealedToken,
    required String keyId,
    required List<int> pushKey,
    String? locale,
    bool ringCalls = false,
  }) async {
    await _dio.put(
      '/devices/$deviceId/push-token',
      data: {
        'platform': 'gateway',
        'class': providerClass,
        'token': sealedToken,
        'keyId': keyId,
        'pushKey': base64UrlNoPad(pushKey),
        'locale': ?locale,
        if (ringCalls) 'ringCalls': true,
      },
    );
  }

  /// Registers a SEALED iOS VoIP token (`apns-voip`), independent of the
  /// alert token; [pushKey] is the same key the alert registration sends.
  ///
  /// PUT /devices/{deviceId}/voip-token
  Future<void> registerSealedVoip({
    required String deviceId,
    required String sealedToken,
    required String keyId,
    required List<int> pushKey,
  }) async {
    await _dio.put(
      '/devices/$deviceId/voip-token',
      data: {
        'platform': 'gateway',
        'token': sealedToken,
        'keyId': keyId,
        'pushKey': base64UrlNoPad(pushKey),
      },
    );
  }

  /// Forgets this device's push token, platform and locale (notifications
  /// turned off, logout). Idempotent on the server.
  ///
  /// DELETE /devices/{deviceId}/push-token
  Future<void> deletePushToken(String deviceId) async {
    await _dio.delete('/devices/$deviceId/push-token');
  }

  /// The server's VAPID public key (base64url, uncompressed P-256) for a Web
  /// Push subscription, or null when Web Push is not configured (404).
  ///
  /// GET /push/webpush-key (anonymous)
  Future<String?> getWebPushPublicKey() async {
    try {
      final response = await _dio.get<Map<String, dynamic>>(
        '/push/webpush-key',
      );
      final key = response.data?['publicKey'];
      return key is String && key.isNotEmpty ? key : null;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  // -- Profile -----------------------------------------------------------------

  /// Sets (or clears, with null) the device's own display name.
  ///
  /// Optional, anonymous-friendly: contacts see the handle until the device
  /// owner sets a name here. Same trust level as the handle — plaintext
  /// discovery metadata the server stores, never message content.
  ///
  /// PUT /devices/{deviceId}/profile
  Future<void> updateDisplayName({
    required String deviceId,
    required String? displayName,
  }) async {
    await _dio.put(
      '/devices/$deviceId/profile',
      data: {'displayName': displayName},
    );
  }

  // -- Channels ---------------------------------------------------------------
  // Public one-way broadcast channels. Unlike everything above, channel
  // content is plaintext on the server (NOT end-to-end encrypted). All JSON
  // field names are kept in channel_dtos.dart — do not inline them here.

  /// POST /channels → 201 with the full channel profile. 403
  /// `account_required` when the device has no linked registered account,
  /// 409 `channel_limit_reached` over the per-account limit.
  Future<ChannelInfo> createChannel(String name, String description) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/channels',
      data: createChannelBody(name, description),
    );
    return ChannelInfo.fromJson(response.data!);
  }

  /// PATCH /channels/{id} (owner/admin) — null = leave unchanged. Returns
  /// the updated profile.
  Future<ChannelInfo> updateChannel(
    String channelId, {
    String? name,
    String? description,
  }) async {
    final response = await _dio.patch<Map<String, dynamic>>(
      '/channels/$channelId',
      data: updateChannelBody(name: name, description: description),
    );
    return ChannelInfo.fromJson(response.data!);
  }

  /// DELETE /channels/{id} (owner) — soft delete; followers get the
  /// `ChannelDeleted` hub event.
  Future<void> deleteChannel(String channelId) =>
      _dio.delete<void>('/channels/$channelId');

  /// GET /channels/{idOrHandle} — public profile, never a follower list.
  Future<ChannelInfo> getChannel(String idOrHandle) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/channels/${Uri.encodeComponent(idOrHandle)}',
    );
    return ChannelInfo.fromJson(response.data!);
  }

  /// GET /channels/mine — followed + administered channels with unread counts.
  Future<List<ChannelInfo>> getMyChannels() async {
    final response = await _dio.get<dynamic>('/channels/mine');
    return parseList(response.data).map(ChannelInfo.fromJson).toList();
  }

  /// POST /channels/{id}/follow — idempotent.
  Future<void> followChannel(String channelId) =>
      _dio.post<void>('/channels/$channelId/follow');

  /// DELETE /channels/{id}/follow — idempotent.
  Future<void> unfollowChannel(String channelId) =>
      _dio.delete<void>('/channels/$channelId/follow');

  /// GET /channels/{id}/posts — [before] / [after] are UTC ISO-8601 cursors.
  Future<List<ChannelPostDto>> getChannelPosts(
    String channelId, {
    String? before,
    String? after,
    int? limit,
  }) async {
    final response = await _dio.get<dynamic>(
      '/channels/$channelId/posts',
      queryParameters: postsQuery(before: before, after: after, limit: limit),
    );
    return parseList(response.data)
        .map((json) => ChannelPostDto.fromJson(json, channelId: channelId))
        .toList();
  }

  /// POST /channels/{id}/posts → the stored post (201). Repeating the same
  /// [postId] answers 200 with the ALREADY stored post, so a retry after a
  /// timeout cannot publish twice and still learns the server's createdAt.
  Future<ChannelPostDto> createChannelPost(
    String channelId, {
    required String postId,
    required String kind,
    required String body,
    String? attachmentBlobPath,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/channels/$channelId/posts',
      data: createPostBody(
        postId: postId,
        kind: kind,
        body: body,
        attachmentBlobPath: attachmentBlobPath,
      ),
    );
    return ChannelPostDto.fromJson(response.data!, channelId: channelId);
  }

  /// DELETE /channels/{id}/posts/{postId} — admin soft delete (tombstone).
  Future<void> deleteChannelPost(String channelId, String postId) =>
      _dio.delete<void>('/channels/$channelId/posts/$postId');

  /// PUT / DELETE /channels/{id}/posts/{postId}/reaction — null removes it.
  /// Returns the post's fresh totals.
  Future<ChannelPostTotals> setChannelReaction(
    String channelId,
    String postId,
    String? emoji,
  ) async {
    final path = '/channels/$channelId/posts/$postId/reaction';
    final response = emoji == null
        ? await _dio.delete<Map<String, dynamic>>(path)
        : await _dio.put<Map<String, dynamic>>(path, data: reactionBody(emoji));
    return ChannelPostTotals.fromJson(response.data!);
  }

  /// PUT /channels/{id}/posts/{postId}/vote → the post's fresh totals.
  Future<ChannelPostTotals> voteChannelPoll(
    String channelId,
    String postId,
    int optionIndex,
  ) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/channels/$channelId/posts/$postId/vote',
      data: voteBody(optionIndex),
    );
    return ChannelPostTotals.fromJson(response.data!);
  }

  /// POST /channels/{id}/attachments (multipart field `file`) → blob path.
  Future<String> uploadChannelAttachment(
    String channelId,
    List<int> bytes,
    String fileName,
  ) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/channels/$channelId/attachments',
      data: FormData.fromMap({
        // The server whitelists on this part's content type (415 otherwise);
        // without it dio would send application/octet-stream.
        'file': MultipartFile.fromBytes(
          bytes,
          filename: fileName,
          contentType: switch (channelImageContentType(fileName)) {
            final type? => DioMediaType.parse(type),
            null => null,
          },
        ),
      }),
    );
    return parseUploadedBlobPath(response.data!);
  }

  /// GET /channels/{id}/attachments/{name} — needs the Bearer header, so the
  /// UI cannot simply hand the URL to an image widget.
  Future<List<int>> getChannelAttachment(
    String channelId,
    String blobPath,
  ) async {
    // The route takes the file name; the post carries the full blob path.
    final name = blobPath.split('/').last;
    final response = await _dio.get<List<int>>(
      '/channels/$channelId/attachments/${Uri.encodeComponent(name)}',
      options: Options(responseType: ResponseType.bytes),
    );
    return response.data!;
  }

  /// POST /channels/{id}/report → 200 `{reportId, createdAt}`, the receipt
  /// shown to the reporter (DSA Art. 16(4)); returns the report number, or
  /// 0 from an older server that answered 204. The reporter's identity is
  /// never shown to the channel's admins.
  Future<int> reportChannel(
    String channelId, {
    String? postId,
    required String reason,
    String category = 'terms',
    String? contactEmail,
    bool goodFaith = false,
  }) async {
    final response = await _dio.post<dynamic>(
      '/channels/$channelId/report',
      data: reportBody(
        reason,
        postId: postId,
        category: category,
        contactEmail: contactEmail,
        goodFaith: goodFaith,
      ),
    );
    return parseReportReceipt(response.data);
  }

  /// GET /channels/reports/mine: this device's reports with their outcome,
  /// newest first.
  Future<List<MyReport>> getMyReports() async {
    final response = await _dio.get<dynamic>('/channels/reports/mine');
    return parseList(response.data).map(MyReport.fromJson).toList();
  }

  /// GET /channels/{id}/moderation (owner / admin / publisher, else 403):
  /// statements of reasons for decisions taken on the channel.
  Future<List<ModerationStatement>> getChannelModeration(
    String channelId,
  ) async {
    final response = await _dio.get<dynamic>('/channels/$channelId/moderation');
    return parseList(response.data).map(ModerationStatement.fromJson).toList();
  }

  /// GET /channels/{id}/admins — owner only (403 otherwise).
  Future<List<ChannelAdminDto>> getChannelAdmins(String channelId) async {
    final response = await _dio.get<dynamic>('/channels/$channelId/admins');
    return parseList(response.data).map(ChannelAdminDto.fromJson).toList();
  }

  /// PUT / DELETE /channels/{id}/admins/{deviceId}, owner only. [role] is
  /// 'admin' or 'publisher'; PUT on an existing member changes its role.
  Future<void> setChannelAdmin(
    String channelId,
    String deviceId, {
    required bool admin,
    String role = channelRoleAdmin,
  }) {
    final path = '/channels/$channelId/admins/$deviceId';
    return admin
        ? _dio.put<void>(path, data: channelAdminRoleBody(role))
        : _dio.delete<void>(path);
  }
}

/// Dio interceptor that attaches a valid step-up token (if any) as Bearer,
/// overriding the normal device JWT for that one request, and turns a 403
/// `mfa_required` response into a typed [MfaRequiredException] so callers
/// can catch it instead of poking at raw Dio error bodies (see `withMfa` in
/// mfa_api.dart).
class _StepUpInterceptor extends Interceptor {
  _StepUpInterceptor(this._client);

  final ApiClient _client;

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    final token = _client._validStepUpToken;
    if (token != null) {
      options.headers['Authorization'] = 'Bearer $token';
    }
    handler.next(options);
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final body = err.response?.data;
    if (err.response?.statusCode == 403 &&
        body is Map &&
        body['code'] == 'mfa_required') {
      handler.reject(
        DioException(
          requestOptions: err.requestOptions,
          response: err.response,
          type: err.type,
          error: const MfaRequiredException(),
        ),
      );
      return;
    }
    handler.next(err);
  }
}

/// Gives every ordinary API call a deadline (spec
/// 2026-12-15-send-reliability D9).
///
/// WHY: Dio has no timeout unless one is set. A request on a half-dead
/// network (the phone changed network, a proxy swallowed the answer) then
/// neither completes nor fails. A send that waits for such a member-list
/// or key-bundle request holds the message queue: no later message goes
/// out and nothing incoming is decrypted, also after the connection is
/// back. With a limit it fails as a timeout, which the outbox treats as
/// transient and retries.
///
/// Bulk transfers are left alone (streamed or multipart bodies, byte and
/// stream responses: media chunks, backups, exports): they legitimately
/// take minutes, have their own cancel and resume, and on web the limit
/// would be a cap on the WHOLE transfer (the browser adapter turns
/// connect + receive timeout into one `xhr.timeout`). A limit a caller or
/// the injected Dio already set is kept.
class _DeadlineInterceptor extends Interceptor {
  _DeadlineInterceptor(this._connect, this._request);

  final Duration _connect;
  final Duration _request;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final bulk =
        options.data is Stream ||
        options.data is FormData ||
        options.responseType == ResponseType.bytes ||
        options.responseType == ResponseType.stream;
    if (!bulk) {
      options.connectTimeout ??= _connect;
      options.receiveTimeout ??= _request;
      // Only with a body: the browser adapter warns about a send timeout
      // on a request that sends nothing.
      if (options.data != null) options.sendTimeout ??= _request;
    }
    handler.next(options);
  }
}

/// Dio interceptor that attaches the device JWT and retries once on 401.
///
/// Request flow:
///   - Ask [AuthService] for a token. Null (device not registered yet) means
///     the request goes out unauthenticated — registration and health checks
///     must work without credentials.
///   - On 401: force-refresh the token and replay the request exactly once.
///     The `_retriedFlag` in request extras prevents infinite retry loops
///     when credentials are genuinely invalid (e.g. device deleted server-side).
class _AuthInterceptor extends Interceptor {
  _AuthInterceptor(this._authService, this._dio);

  final AuthService _authService;
  final Dio _dio;

  /// Marker in RequestOptions.extra so a replayed request is never
  /// retried a second time.
  static const _retriedFlag = 'auth_retried';

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    // The auth endpoints themselves must never carry a Bearer header —
    // they ARE the mechanism that issues tokens.
    if (!options.path.startsWith('/auth/')) {
      final String? token;
      try {
        token = await _authService.getToken();
      } catch (e, s) {
        // WHY reject and not let it throw: Dio does not await this
        // callback, it waits for the HANDLER. An exception thrown here
        // (token exchange failed: app started offline) is lost and the
        // request never completes. A send waiting for it then holds the
        // message queue for ever, also after the network is back.
        handler.reject(
          e is DioException
              ? e.copyWith(requestOptions: options)
              : DioException(
                  requestOptions: options,
                  type: e is TimeoutException
                      ? DioExceptionType.connectionTimeout
                      : DioExceptionType.connectionError,
                  error: e,
                  stackTrace: s,
                  message: 'Token exchange failed: $e',
                ),
        );
        return;
      }
      if (token != null) {
        options.headers['Authorization'] = 'Bearer $token';
      }
    }
    handler.next(options);
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final options = err.requestOptions;
    final alreadyRetried = options.extra[_retriedFlag] == true;

    if (err.response?.statusCode != 401 ||
        alreadyRetried ||
        options.path.startsWith('/auth/')) {
      handler.next(err);
      return;
    }

    // The server rejected our token even though the local cache considered
    // it fresh (clock skew, server restart with new signing key, …).
    // Refresh once and replay.
    try {
      final String? token;
      try {
        token = await _authService.getToken(forceRefresh: true);
      } on DioException {
        rethrow;
      } catch (_) {
        // Same reason as in onRequest: an exception that is not passed to
        // the handler leaves the request pending for ever.
        handler.next(err);
        return;
      }
      if (token == null) {
        handler.next(err);
        return;
      }

      options.headers['Authorization'] = 'Bearer $token';
      options.extra[_retriedFlag] = true;
      if (options.data is FormData) {
        options.data = (options.data as FormData).clone();
      }

      final response = await _dio.fetch<dynamic>(options);
      handler.resolve(response);
    } on DioException catch (retryErr) {
      // The retry itself failed — surface the NEW error (it carries the
      // fresher status code / message).
      handler.next(retryErr);
    }
  }
}

/// One member of a group as reported by `GET /groups/{id}/members`.
class GroupMemberInfo {
  const GroupMemberInfo({
    required this.deviceId,
    this.userHandle,
    this.displayName,
    this.isBot = false,
    this.role = 'member',
    this.joinedAt,
  });

  final String deviceId;

  /// When the member joined the group (the `ask:` boundary "before the bot
  /// joined", arch-canvas-search-ask.md 3.1); null when not sent.
  final DateTime? joinedAt;

  /// `admin`, `member` or `auditor` (business groups). Old servers already
  /// sent it; `member` is only the fallback for a malformed row.
  final String role;

  /// `CT-XXXX-XXXX`; null when talking to an older server.
  final String? userHandle;

  /// The member's own (server-side) profile name, not a local contact rename.
  final String? displayName;
  final bool isBot;
}

/// One page of `GET /messages/pending`. Each message is the map the hub's
/// `ReceiveMessage` carries (`messageId`, `senderId`, `senderPrimaryId`,
/// `encryptedBody`, `createdAt`, `groupId`) plus `cursor`.
class PendingMessagesPage {
  const PendingMessagesPage({required this.messages, required this.more});

  final List<Map<String, dynamic>> messages;

  /// The server cut the page; ask again after the last `cursor`.
  final bool more;
}
