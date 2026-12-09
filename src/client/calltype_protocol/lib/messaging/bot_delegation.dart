/// Control messages of owner-signed bot delegation
/// (docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md section 3.2):
/// `bot-delegation` (owner to each bot device), `bot-delegation-request`
/// (owner device to each bot device) and `bot-delegation-state` (bot device
/// to the owner's capable devices).
///
/// All three are single-device reliable silent sends; the payload `body` is
/// the JSON string encoded here. The list itself is verified by
/// `verifyBotDelegation` (lib/crypto/bot_delegation.dart); decoding never
/// trusts it.
///
/// WHY decode returns null instead of throwing: the body comes from another
/// device. Reason, detail and relay error codes are kept as text when they
/// match the code pattern, so a newer bot's code reaches the app, which shows
/// a generic explanation for a code it does not know.
library;

import 'dart:convert';

import '../crypto/bot_delegation.dart';

/// Payload `type` carrying a signed list (owner primary to a bot device).
const botDelegationType = 'bot-delegation';

/// Payload `type` asking a bot device for its current state.
const botDelegationRequestType = 'bot-delegation-request';

/// Payload `type` of a bot device's answer.
const botDelegationStateType = 'bot-delegation-state';

/// Largest `bot-delegation` body in UTF-8 bytes (a 16 KiB payload is about
/// 21.9 KiB of base64).
const maxBotDelegationBodyBytes = 24 * 1024;

/// Largest `bot-delegation-state` body in UTF-8 bytes (it may carry the list).
const maxBotDelegationStateBytes = 32 * 1024;

/// Largest `bot-delegation-request` body in UTF-8 bytes.
const maxBotDelegationRequestBytes = 512;

/// Most static handles reported in `legacy.static`.
const maxLegacyStaticHandles = 50;

/// Longest handle reported in `legacy.static`.
const maxLegacyHandleLength = 32;

/// Longest isolation backend name.
const maxIsolationBackendLength = 32;

/// Largest integer a JSON number keeps exactly in JavaScript.
const _maxSafeInt = 9007199254740991;

final _canonicalUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _code = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final _backend = RegExp(r'^[a-z0-9_.-]{1,32}$');

bool _uuid(Object? value) => value is String && _canonicalUuid.hasMatch(value);

bool _ms(Object? value) => value is int && value >= 0 && value <= _maxSafeInt;

String? _codeOrNull(Object? value) =>
    value is String && _code.hasMatch(value) ? value : null;

Map? _decodeObject(Object? body, int maxBytes) {
  if (body is! String || body.length > maxBytes) return null;
  if (utf8.encode(body).length > maxBytes) return null;
  try {
    final json = jsonDecode(body);
    return json is Map ? json : null;
  } on FormatException {
    return null;
  }
}

T? _byName<T extends Enum>(List<T> values, Object? value) {
  for (final v in values) {
    if (v.name == value) return v;
  }
  return null;
}

/// `type: bot-delegation`: `{"v":1,"list":{"payload","signature"}}`.
class BotDelegationMessage {
  const BotDelegationMessage(this.list);

  final SignedBotDelegation list;

  /// The `body` string; throws [ArgumentError] when a receiver would drop it.
  String encode() {
    final body = jsonEncode({'v': 1, 'list': list.toJson()});
    if (decode(body) == null) {
      throw ArgumentError.value(body.length, 'list', 'not a valid delegation');
    }
    return body;
  }

  /// Parses a received `body`; null when invalid. The list is NOT verified.
  static BotDelegationMessage? decode(Object? body) {
    final json = _decodeObject(body, maxBotDelegationBodyBytes);
    if (json == null || json['v'] != 1) return null;
    final list = SignedBotDelegation.fromJson(json['list']);
    return list == null ? null : BotDelegationMessage(list);
  }
}

/// `type: bot-delegation-request`: `{"v":1,"requestId":"<uuid>"}`.
class BotDelegationRequest {
  const BotDelegationRequest(this.requestId);

  /// Fresh lower-case UUID, echoed by a `current` answer.
  final String requestId;

  String encode() {
    final body = jsonEncode({'v': 1, 'requestId': requestId});
    if (decode(body) == null) {
      throw ArgumentError.value(requestId, 'requestId', 'not a canonical uuid');
    }
    return body;
  }

  static BotDelegationRequest? decode(Object? body) {
    final json = _decodeObject(body, maxBotDelegationRequestBytes);
    if (json == null || json['v'] != 1) return null;
    final id = json['requestId'];
    return _uuid(id) ? BotDelegationRequest(id as String) : null;
  }
}

/// `status` of a state answer.
enum BotDelegationStatus {
  /// This list is now the decision policy of the answering device.
  applied,

  /// The list was refused (`reason`, `detail`); the previous one stays.
  rejected,

  /// Answer to a `bot-delegation-request`.
  current,
}

/// `mode` of a bot device.
enum BotDelegationMode {
  /// No signed list was ever applied: the operator configuration decides.
  legacy,

  /// Grants come only from the signed list.
  signed,
}

/// `relay`: whether the server's inbound policy matches the list.
enum BotRelayState { published, pending, failed }

/// `isolation.mode` (epic D).
enum BotIsolationMode {
  verified('verified'),
  unisolated('unisolated'),
  notApplicable('not_applicable');

  const BotIsolationMode(this.wire);
  final String wire;

  static BotIsolationMode? fromWire(Object? value) {
    for (final m in values) {
      if (m.wire == value) return m;
    }
    return null;
  }
}

/// The pinned root owner (`root`), always present in a state answer.
class BotRootOwner {
  const BotRootOwner({
    required this.ownerId,
    required this.keyFp,
    required this.verified,
  });

  final String ownerId;

  /// [ownerKeyFingerprint] format.
  final String keyFp;
  final bool verified;

  Map<String, dynamic> toJson() => {
    'ownerId': ownerId,
    'keyFp': keyFp,
    'verified': verified,
  };

  static BotRootOwner? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final ownerId = raw['ownerId'];
    final keyFp = raw['keyFp'];
    final verified = raw['verified'];
    if (!_uuid(ownerId) || !isOwnerKeyFingerprint(keyFp) || verified is! bool) {
      return null;
    }
    return BotRootOwner(
      ownerId: ownerId as String,
      keyFp: keyFp as String,
      verified: verified,
    );
  }
}

/// The operator configuration (`legacy`), shown read only and used to
/// propose the first list.
class BotLegacyConfig {
  const BotLegacyConfig({
    required this.staticHandles,
    required this.groupMembers,
    required this.publicDm,
  });

  /// `ALLOWED_HANDLES` (wire key `static`).
  final List<String> staticHandles;
  final bool groupMembers;
  final bool publicDm;

  Map<String, dynamic> toJson() => {
    'static': staticHandles,
    'groupMembers': groupMembers,
    'publicDm': publicDm,
  };

  static BotLegacyConfig? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final handles = raw['static'];
    final groupMembers = raw['groupMembers'];
    final publicDm = raw['publicDm'];
    if (handles is! List ||
        handles.length > maxLegacyStaticHandles ||
        groupMembers is! bool ||
        publicDm is! bool) {
      return null;
    }
    final list = <String>[];
    for (final h in handles) {
      if (h is! String ||
          h.isEmpty ||
          h.length > maxLegacyHandleLength ||
          h.trim() != h) {
        return null;
      }
      list.add(h);
    }
    return BotLegacyConfig(
      staticHandles: list,
      groupMembers: groupMembers,
      publicDm: publicDm,
    );
  }
}

/// Isolation status of the model process on the bot host (`isolation`).
class BotIsolationStatus {
  const BotIsolationStatus({required this.mode, this.backend, this.checkedAt});

  final BotIsolationMode mode;

  /// Backend name (`bwrap`, `sandbox-exec`, `windows-user`), if any.
  final String? backend;

  /// Ms since epoch of the last probe.
  final int? checkedAt;

  Map<String, dynamic> toJson() => {
    'mode': mode.wire,
    'backend': backend,
    'checkedAt': checkedAt,
  };

  /// Null for an unknown mode (a newer runtime): the app shows "unknown".
  static BotIsolationStatus? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final mode = BotIsolationMode.fromWire(raw['mode']);
    final backend = raw['backend'];
    final checkedAt = raw['checkedAt'];
    if (mode == null) return null;
    return BotIsolationStatus(
      mode: mode,
      backend: backend is String && _backend.hasMatch(backend) ? backend : null,
      checkedAt: _ms(checkedAt) ? checkedAt as int : null,
    );
  }
}

/// `type: bot-delegation-state`: what ONE bot device has in force.
class BotDelegationState {
  const BotDelegationState({
    required this.deviceId,
    required this.status,
    required this.mode,
    required this.version,
    required this.root,
    required this.botTime,
    this.requestId,
    this.reason,
    this.detail,
    this.payloadHash,
    this.appliedAt,
    this.relay,
    this.relayError,
    this.list,
    this.legacy,
    this.isolation,
  });

  /// The answering bot device.
  final String deviceId;

  /// Echo of the request for [BotDelegationStatus.current]; else null.
  final String? requestId;
  final BotDelegationStatus status;

  /// A [BotDelegationReason] (or a newer code) for `rejected`.
  final String? reason;

  /// A [BotDelegationDetail] (or a newer code).
  final String? detail;
  final BotDelegationMode mode;

  /// Version in force; 0 = mode `legacy`, no list.
  final int version;

  /// Base64 SHA-256 of the payload bytes in force (`botDelegationPayloadHash`).
  final String? payloadHash;

  /// Ms since epoch the list in force was applied.
  final int? appliedAt;
  final BotRelayState? relay;

  /// Server error code for [BotRelayState.failed].
  final String? relayError;
  final BotRootOwner root;

  /// The list in force. The app verifies it with its OWN key before showing.
  final SignedBotDelegation? list;
  final BotLegacyConfig? legacy;

  /// Null from an old runtime or for an unknown mode.
  final BotIsolationStatus? isolation;

  /// The bot's clock (explains `clock_skew`).
  final int botTime;

  /// The `body` string; throws [ArgumentError] when a receiver would drop it.
  String encode() {
    final body = jsonEncode({
      'v': 1,
      'deviceId': deviceId,
      'requestId': requestId,
      'status': status.name,
      'reason': reason,
      'detail': detail,
      'mode': mode.name,
      'version': version,
      'payloadHash': payloadHash,
      'appliedAt': appliedAt,
      'relay': relay?.name,
      'relayError': relayError,
      'root': root.toJson(),
      'list': list?.toJson(),
      if (legacy != null) 'legacy': legacy!.toJson(),
      if (isolation != null) 'isolation': isolation!.toJson(),
      'botTime': botTime,
    });
    final decoded = decode(body);
    if (decoded == null ||
        decoded.reason != reason ||
        decoded.detail != detail ||
        decoded.relayError != relayError ||
        (decoded.legacy == null) != (legacy == null) ||
        (decoded.isolation == null) != (isolation == null)) {
      throw ArgumentError.value(
        status.name,
        'status',
        'not a valid delegation state',
      );
    }
    return body;
  }

  /// Parses a received `body`; null when invalid. Consistency rules:
  /// `current` needs a `requestId` (other statuses ignore it); `rejected`
  /// needs a `reason`; version 0 means mode `legacy` with no list and no
  /// hash; a version above 0 needs the list, its hash and the relay state.
  static BotDelegationState? decode(Object? body) {
    final json = _decodeObject(body, maxBotDelegationStateBytes);
    if (json == null || json['v'] != 1) return null;
    final deviceId = json['deviceId'];
    final status = _byName(BotDelegationStatus.values, json['status']);
    final mode = _byName(BotDelegationMode.values, json['mode']);
    final version = json['version'];
    final root = BotRootOwner.fromJson(json['root']);
    final botTime = json['botTime'];
    if (!_uuid(deviceId) || status == null || mode == null || root == null) {
      return null;
    }
    if (version is! int || version < 0 || version > _maxSafeInt) return null;
    if (!_ms(botTime)) return null;

    String? requestId;
    if (status == BotDelegationStatus.current) {
      if (!_uuid(json['requestId'])) return null;
      requestId = json['requestId'] as String;
    }
    final reason = _codeOrNull(json['reason']);
    if (status == BotDelegationStatus.rejected && reason == null) return null;

    final rawList = json['list'];
    final list = rawList == null ? null : SignedBotDelegation.fromJson(rawList);
    if (rawList != null && list == null) return null;
    final rawHash = json['payloadHash'];
    final payloadHash = rawHash is String && _isHash(rawHash) ? rawHash : null;
    if (rawHash != null && payloadHash == null) return null;
    final relay = _byName(BotRelayState.values, json['relay']);
    if (json['relay'] != null && relay == null) return null;
    final appliedAt = json['appliedAt'];
    if (appliedAt != null && !_ms(appliedAt)) return null;

    if (version == 0) {
      if (mode != BotDelegationMode.legacy || list != null) return null;
      if (payloadHash != null) return null;
    } else {
      if (mode != BotDelegationMode.signed) return null;
      if (list == null || payloadHash == null || relay == null) return null;
    }

    final rawLegacy = json['legacy'];
    final legacy = rawLegacy == null
        ? null
        : BotLegacyConfig.fromJson(rawLegacy);
    if (rawLegacy != null && legacy == null) return null;

    return BotDelegationState(
      deviceId: deviceId as String,
      requestId: requestId,
      status: status,
      reason: reason,
      detail: _codeOrNull(json['detail']),
      mode: mode,
      version: version,
      payloadHash: payloadHash,
      appliedAt: appliedAt as int?,
      relay: relay,
      relayError: relay == BotRelayState.failed
          ? _codeOrNull(json['relayError'])
          : null,
      root: root,
      list: list,
      legacy: legacy,
      isolation: BotIsolationStatus.fromJson(json['isolation']),
      botTime: botTime as int,
    );
  }
}

bool _isHash(String value) {
  if (value.length != 44) return false;
  try {
    return base64Decode(value).length == 32;
  } on FormatException {
    return false;
  }
}
