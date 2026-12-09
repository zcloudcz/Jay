/// Owner-signed bot delegation lists
/// (docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md section 3.1).
///
/// The root owner of a bot signs a list that says who may command the bot
/// and with which scopes. The bot verifies it offline with the owner's
/// PINNED Ed25519 signing key, so the server can neither forge nor widen a
/// list, and it never sees one (the list travels E2E to the bot).
///
/// WHY the verifier re-encodes and compares bytes (as `verifyDeviceList`
/// does): the signature covers the exact payload bytes, and one list must
/// have exactly one encoding. Otherwise two devices (or the bot and the app)
/// could read different grants out of the same signed bytes, and an equal
/// version with "the same" content in another spelling would slip past the
/// replay rule.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

/// Signature domain. Never rename: every signed list would stop verifying.
const _domain = 'CallType-BotDelegation-v1';

/// Version of the list format.
const botDelegationVersion = 1;

/// Largest payload in UTF-8 bytes.
const maxBotDelegationPayloadBytes = 16 * 1024;

/// Most grants in one list.
const maxBotGrants = 100;

/// Distinct grantees per kind: exactly what the relay policy can admit
/// (50 identities with the root owner, 20 spaces, 40 group ids together with
/// every `in` id).
const maxIdentityGrantees = 49;
const maxSpaceGrantees = 20;
const maxGroupGrantees = 20;
const maxRelayGroupIds = 40;

/// Limits inside one grant.
const maxGrantModels = 20;
const maxGrantIn = 20;
const maxGrantLabelLength = 40;

/// How far `issuedAt` may be ahead of the bot's clock.
const botDelegationMaxSkewMs = 10 * 60 * 1000;

/// Largest integer a JSON number keeps exactly in JavaScript.
const _maxSafeInt = 9007199254740991;

final _canonicalUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _modelId = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');

/// Reject reasons (section 4.1), sent back in `bot-delegation-state`.
abstract final class BotDelegationReason {
  static const badSignature = 'bad_signature';
  static const wrongBot = 'wrong_bot';
  static const wrongOwner = 'wrong_owner';
  static const notCanonical = 'not_canonical';
  static const staleVersion = 'stale_version';
  static const clockSkew = 'clock_skew';
  static const invalidGrant = 'invalid_grant';

  static const all = {
    badSignature,
    wrongBot,
    wrongOwner,
    notCanonical,
    staleVersion,
    clockSkew,
    invalidGrant,
  };
}

/// Details of [BotDelegationReason.invalidGrant]. `notAMember` and `badIn`
/// need the bot's memberships and are decided by the bot runtime, not by
/// [verifyBotDelegation].
abstract final class BotDelegationDetail {
  /// A grant does not have the shape of section 3.1 (scopes, ids, models,
  /// `in`, `direct`, label, expiry).
  static const malformed = 'malformed';

  /// More grants or grantees than the relay can admit.
  static const limit = 'limit';

  /// The root owner key is not verified and a grant gives a third party
  /// `agent`, `actions`, `secrets` or `approve`.
  static const rootUnverified = 'root_unverified';

  /// The bot is not in a granted space or group.
  static const notAMember = 'not_a_member';

  /// An `in` id is not a group the bot is in, or not a channel of the
  /// granted space.
  static const badIn = 'bad_in';
}

class BotDelegationException implements Exception {
  const BotDelegationException(this.reason, {this.detail});

  /// One of [BotDelegationReason].
  final String reason;

  /// One of [BotDelegationDetail] for `invalid_grant`, else null.
  final String? detail;

  @override
  String toString() =>
      'BotDelegationException: $reason${detail == null ? '' : ' ($detail)'}';
}

/// What a grantee may do. `delegate` (signing the list) belongs to the root
/// owner only and is not grantable, so it is not a value here.
enum BotScope {
  chat,
  steer,
  model,
  actions,
  approve,
  agent,
  secrets;

  static BotScope? fromWire(Object? value) {
    for (final s in values) {
      if (s.name == value) return s;
    }
    return null;
  }

  /// Scopes a grant may give a third party only when the root owner key is
  /// verified (section 2.1).
  static const privileged = {actions, approve, agent, secrets};
}

enum GranteeKind {
  identity,
  space,
  group;

  static GranteeKind? fromWire(Object? value) {
    for (final k in values) {
      if (k.name == value) return k;
    }
    return null;
  }
}

class BotGrant {
  BotGrant({
    required this.kind,
    required this.granteeId,
    required Set<BotScope> scopes,
    this.models,
    this.inConversations,
    this.direct = false,
    this.expiresAt,
    this.label,
  }) : scopes = Set.unmodifiable(scopes);

  final GranteeKind kind;

  /// Identity, space or group id (lower-case UUID).
  final String granteeId;

  /// 1..7 scopes. Encoded in [BotScope] declaration order, so a set has one
  /// encoding.
  final Set<BotScope> scopes;

  /// 1..20 model ids the grantee may choose (meaningful with `model`).
  final List<String>? models;

  /// 1..20 group ids (wire key `in`) that narrow the grant.
  final List<String>? inConversations;

  /// Kind `space` only: the grant also applies in 1:1 with a current member.
  final bool direct;

  /// Ms since epoch; null = no expiry.
  final int? expiresAt;

  /// The owner's note, 1..40 characters.
  final String? label;

  bool isExpired(int nowMs) => expiresAt != null && expiresAt! <= nowMs;

  /// The canonical object. Key order: grantee, scopes, models, in, direct,
  /// expiresAt, label; optional keys are omitted when absent.
  Map<String, dynamic> toJson() => {
    'grantee': {'kind': kind.name, 'id': granteeId},
    'scopes': [
      for (final s in BotScope.values)
        if (scopes.contains(s)) s.name,
    ],
    if (models != null) 'models': models,
    if (inConversations != null) 'in': inConversations,
    if (direct) 'direct': true,
    if (expiresAt != null) 'expiresAt': expiresAt,
    if (label != null) 'label': label,
  };

  @override
  String toString() => 'BotGrant(${kind.name}:$granteeId, ${scopes.length})';
}

class BotDelegationPolicy {
  const BotDelegationPolicy({
    required this.groupMembers,
    required this.publicDm,
  });

  /// Keep the operator's `GROUP_REPLIES=members` rule. Can only narrow it.
  final bool groupMembers;

  /// Keep the operator's `PUBLIC_DM=on`. Can only narrow it.
  final bool publicDm;

  Map<String, dynamic> toJson() => {
    'groupMembers': groupMembers,
    'publicDm': publicDm,
  };
}

class BotDelegationList {
  BotDelegationList({
    required this.botId,
    required this.ownerId,
    required this.version,
    required this.issuedAt,
    required this.policy,
    required List<BotGrant> grants,
  }) : grants = List.unmodifiable(grants);

  final String botId;
  final String ownerId;

  /// Positive, strictly increasing per bot.
  final int version;

  /// Ms since epoch.
  final int issuedAt;
  final BotDelegationPolicy policy;
  final List<BotGrant> grants;

  Map<String, dynamic> toJson() => {
    'v': botDelegationVersion,
    'botId': botId,
    'ownerId': ownerId,
    'version': version,
    'issuedAt': issuedAt,
    'policy': policy.toJson(),
    'grants': [for (final g in grants) g.toJson()],
  };

  /// The exact signed payload: compact JSON, keys in the order of the spec.
  Uint8List canonicalBytes() => utf8.encode(jsonEncode(toJson()));
}

/// The list as it travels and is stored: base64 payload + base64 signature.
class SignedBotDelegation {
  const SignedBotDelegation({required this.payload, required this.signature});

  final String payload;
  final String signature;

  Map<String, dynamic> toJson() => {'payload': payload, 'signature': signature};

  /// Null for anything that is not `{payload: string, signature: string}`
  /// of a plausible size. Never throws; the content is checked by
  /// [verifyBotDelegation].
  static SignedBotDelegation? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final payload = raw['payload'];
    final signature = raw['signature'];
    if (payload is! String || signature is! String) return null;
    if (payload.isEmpty || payload.length > _maxPayloadBase64) return null;
    if (signature.isEmpty || signature.length > 128) return null;
    return SignedBotDelegation(payload: payload, signature: signature);
  }

  @override
  bool operator ==(Object other) =>
      other is SignedBotDelegation &&
      other.payload == payload &&
      other.signature == signature;

  @override
  int get hashCode => Object.hash(payload, signature);
}

/// Base64 length of the largest payload.
const _maxPayloadBase64 = (maxBotDelegationPayloadBytes + 2) ~/ 3 * 4;

/// `payloadHash` of the state message: base64 SHA-256 of the payload bytes.
/// Null when [signed] is not valid base64.
String? botDelegationPayloadHash(SignedBotDelegation signed) {
  try {
    return base64Encode(
      hash.sha256.convert(base64Decode(signed.payload)).bytes,
    );
  } on FormatException {
    return null;
  }
}

/// The owner key fingerprint of section 2.1: the first 16 bytes of SHA-256
/// over the Ed25519 identity signing public key, lower-case hex in 8 groups
/// of 4 (`3f2a 9c41 07be 55d0 a1c3 9e77 0b42 6f18`).
String ownerKeyFingerprint(List<int> ed25519PublicKey) {
  if (ed25519PublicKey.length != 32) {
    throw ArgumentError.value(
      ed25519PublicKey.length,
      'ed25519PublicKey',
      'not 32 bytes',
    );
  }
  final digest = hash.sha256.convert(ed25519PublicKey).bytes.sublist(0, 16);
  final hex = [
    for (final b in digest) b.toRadixString(16).padLeft(2, '0'),
  ].join();
  return [for (var i = 0; i < 32; i += 4) hex.substring(i, i + 4)].join(' ');
}

/// True for the exact fingerprint format of [ownerKeyFingerprint].
bool isOwnerKeyFingerprint(Object? value) =>
    value is String &&
    RegExp(r'^[0-9a-f]{4}( [0-9a-f]{4}){7}$').hasMatch(value);

List<int> _message(List<int> payload) => [
  ...utf8.encode(_domain),
  0,
  ...payload,
];

/// Signs [list] with the root owner's identity signing key (primary device).
/// Throws [BotDelegationException] when the list breaks a rule that
/// [verifyBotDelegation] checks on its own (shape, limits), so a list that
/// every bot would reject is never sent.
Future<SignedBotDelegation> signBotDelegation(
  BotDelegationList list,
  SimpleKeyPair ownerSigningKey,
) async {
  final payload = list.canonicalBytes();
  final parsed = payload.length > maxBotDelegationPayloadBytes
      ? null
      : _parseList(payload);
  if (parsed == null) {
    throw const BotDelegationException(BotDelegationReason.notCanonical);
  }
  _checkGrants(
    parsed.grantsRaw,
    parsed.ownerId,
    rootVerified: true,
    header: parsed,
    payload: payload,
  );
  final signature = await Ed25519().sign(
    _message(payload),
    keyPair: ownerSigningKey,
  );
  return SignedBotDelegation(
    payload: base64Encode(payload),
    signature: base64Encode(signature.bytes),
  );
}

/// Verifies a signed list and returns it. Throws [BotDelegationException]
/// with the reason of section 4.1, checked in this order:
///
/// 1. `not_canonical`: the payload is not base64 or above 16 KiB;
/// 2. `bad_signature`: the signature does not verify with
///    [ownerSigningKey] (the PINNED key, never one from the message);
/// 3. `not_canonical`: the payload is not a v1 list object;
/// 4. `wrong_bot`, `wrong_owner`;
/// 5. `stale_version`: `version` < [minVersion], or [storedPayload] is given
///    and the list has its version with different bytes;
/// 6. `clock_skew`: `issuedAt` more than 10 minutes ahead of [nowMs];
/// 7. `invalid_grant` / `malformed`: a grant breaks a shape rule;
/// 8. `not_canonical`: re-encoding differs from the payload bytes;
/// 9. `invalid_grant` / `limit`: more grants or grantees than the relay can
///    admit;
/// 10. `invalid_grant` / `root_unverified`: [rootVerified] is false and a
///     grant gives somebody other than the root owner a privileged scope.
///
/// [minVersion] is the version floor: the stored version when a list is
/// stored (then pass its bytes as [storedPayload]; the same bytes again are
/// an idempotent replay the caller recognises by comparing), or the highest
/// version ever applied + 1 after an owner reset, or 1. `not_a_member` and
/// `bad_in` need memberships and are checked by the bot runtime afterwards.
Future<BotDelegationList> verifyBotDelegation(
  SignedBotDelegation signed, {
  required List<int> ownerSigningKey,
  required String expectedBotId,
  required String expectedOwnerId,
  required int minVersion,
  required int nowMs,
  List<int>? storedPayload,
  bool rootVerified = true,
}) async {
  if (ownerSigningKey.length != 32) {
    throw ArgumentError.value(
      ownerSigningKey.length,
      'ownerSigningKey',
      'not 32 bytes',
    );
  }
  const notCanonical = BotDelegationException(BotDelegationReason.notCanonical);
  const badSignature = BotDelegationException(BotDelegationReason.badSignature);
  if (signed.payload.length > _maxPayloadBase64) throw notCanonical;
  late final Uint8List payload;
  try {
    payload = base64Decode(signed.payload);
  } on FormatException {
    throw notCanonical;
  }
  if (payload.isEmpty || payload.length > maxBotDelegationPayloadBytes) {
    throw notCanonical;
  }
  late final Uint8List signature;
  try {
    signature = base64Decode(signed.signature);
  } on FormatException {
    throw badSignature;
  }
  if (signature.length != 64) throw badSignature;
  final valid = await Ed25519().verify(
    _message(payload),
    signature: Signature(
      signature,
      publicKey: SimplePublicKey(ownerSigningKey, type: KeyPairType.ed25519),
    ),
  );
  if (!valid) throw badSignature;

  final parsed = _parseList(payload);
  if (parsed == null) throw notCanonical;
  if (parsed.botId != expectedBotId.toLowerCase()) {
    throw const BotDelegationException(BotDelegationReason.wrongBot);
  }
  if (parsed.ownerId != expectedOwnerId.toLowerCase()) {
    throw const BotDelegationException(BotDelegationReason.wrongOwner);
  }
  const stale = BotDelegationException(BotDelegationReason.staleVersion);
  if (parsed.version < minVersion) throw stale;
  if (storedPayload != null) {
    final stored = _parseList(storedPayload);
    if (stored != null) {
      if (parsed.version < stored.version) throw stale;
      if (parsed.version == stored.version &&
          !_sameBytes(payload, storedPayload)) {
        throw stale;
      }
    }
  }
  if (parsed.issuedAt > nowMs + botDelegationMaxSkewMs) {
    throw const BotDelegationException(BotDelegationReason.clockSkew);
  }
  final list = _checkGrants(
    parsed.grantsRaw,
    parsed.ownerId,
    rootVerified: rootVerified,
    header: parsed,
    payload: payload,
  );
  return list!;
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The top level of a list, grants still raw.
class _ParsedHeader {
  _ParsedHeader({
    required this.botId,
    required this.ownerId,
    required this.version,
    required this.issuedAt,
    required this.policy,
    required this.grantsRaw,
  });

  final String botId;
  final String ownerId;
  final int version;
  final int issuedAt;
  final BotDelegationPolicy policy;
  final List grantsRaw;
}

_ParsedHeader? _parseList(List<int> payload) {
  Object? json;
  try {
    json = jsonDecode(utf8.decode(payload));
  } on FormatException {
    return null;
  }
  if (json is! Map || json['v'] != botDelegationVersion) return null;
  final botId = json['botId'];
  final ownerId = json['ownerId'];
  final version = json['version'];
  final issuedAt = json['issuedAt'];
  final policy = json['policy'];
  final grants = json['grants'];
  if (botId is! String || !_canonicalUuid.hasMatch(botId)) return null;
  if (ownerId is! String || !_canonicalUuid.hasMatch(ownerId)) return null;
  if (version is! int || version < 1 || version > _maxSafeInt) return null;
  if (issuedAt is! int || issuedAt < 0 || issuedAt > _maxSafeInt) return null;
  if (policy is! Map) return null;
  final groupMembers = policy['groupMembers'];
  final publicDm = policy['publicDm'];
  if (groupMembers is! bool || publicDm is! bool) return null;
  if (grants is! List) return null;
  return _ParsedHeader(
    botId: botId,
    ownerId: ownerId,
    version: version,
    issuedAt: issuedAt,
    policy: BotDelegationPolicy(groupMembers: groupMembers, publicDm: publicDm),
    grantsRaw: grants,
  );
}

const _malformed = BotDelegationException(
  BotDelegationReason.invalidGrant,
  detail: BotDelegationDetail.malformed,
);

List<String>? _idList(Object? raw, {required int max, RegExp? pattern}) {
  if (raw == null) return null;
  if (raw is! List || raw.isEmpty || raw.length > max) throw _malformed;
  final out = <String>[];
  for (final v in raw) {
    if (v is! String || !(pattern ?? _canonicalUuid).hasMatch(v)) {
      throw _malformed;
    }
    if (out.contains(v)) throw _malformed;
    out.add(v);
  }
  return out;
}

BotGrant _parseGrant(Object? raw) {
  if (raw is! Map) throw _malformed;
  final grantee = raw['grantee'];
  if (grantee is! Map) throw _malformed;
  final kind = GranteeKind.fromWire(grantee['kind']);
  final id = grantee['id'];
  if (kind == null || id is! String || !_canonicalUuid.hasMatch(id)) {
    throw _malformed;
  }
  final rawScopes = raw['scopes'];
  if (rawScopes is! List ||
      rawScopes.isEmpty ||
      rawScopes.length > BotScope.values.length) {
    throw _malformed;
  }
  final scopes = <BotScope>{};
  for (final s in rawScopes) {
    final scope = BotScope.fromWire(s);
    // `delegate` and unknown names are not grantable.
    if (scope == null || !scopes.add(scope)) throw _malformed;
  }
  final models = _idList(raw['models'], max: maxGrantModels, pattern: _modelId);
  final inIds = _idList(raw['in'], max: maxGrantIn);
  final direct = raw['direct'];
  if (direct != null && direct is! bool) throw _malformed;
  if (direct == true && kind != GranteeKind.space) throw _malformed;
  final expiresAt = raw['expiresAt'];
  if (expiresAt != null &&
      (expiresAt is! int || expiresAt < 0 || expiresAt > _maxSafeInt)) {
    throw _malformed;
  }
  final label = raw['label'];
  if (label != null &&
      (label is! String ||
          label.isEmpty ||
          label.length > maxGrantLabelLength)) {
    throw _malformed;
  }
  return BotGrant(
    kind: kind,
    granteeId: id,
    scopes: scopes,
    models: models,
    inConversations: inIds,
    direct: direct == true,
    expiresAt: expiresAt as int?,
    label: label as String?,
  );
}

/// Parses and checks the grants. With [header] and [payload] it also runs
/// the canonical comparison and returns the verified list.
BotDelegationList? _checkGrants(
  List grantsRaw,
  String ownerId, {
  required bool rootVerified,
  _ParsedHeader? header,
  List<int>? payload,
}) {
  if (grantsRaw.length > maxBotGrants) {
    throw const BotDelegationException(
      BotDelegationReason.invalidGrant,
      detail: BotDelegationDetail.limit,
    );
  }
  final grants = [for (final g in grantsRaw) _parseGrant(g)];

  BotDelegationList? list;
  if (header != null) {
    list = BotDelegationList(
      botId: header.botId,
      ownerId: header.ownerId,
      version: header.version,
      issuedAt: header.issuedAt,
      policy: header.policy,
      grants: grants,
    );
    if (!_sameBytes(list.canonicalBytes(), payload!)) {
      throw const BotDelegationException(BotDelegationReason.notCanonical);
    }
  }

  // Grantee limits, counted as the relay projection would admit them
  // (arch-delegation.md section 6). Expired grants count too: the limit must
  // hold for the list as signed, whatever the clock says later.
  final identities = <String>{};
  final spaces = <String>{};
  final groups = <String>{};
  final relayGroups = <String>{};
  for (final g in grants) {
    switch (g.kind) {
      case GranteeKind.identity:
        // The root owner is always admitted; naming it costs nothing.
        if (g.granteeId != ownerId) identities.add(g.granteeId);
      case GranteeKind.space:
        spaces.add(g.granteeId);
      case GranteeKind.group:
        groups.add(g.granteeId);
        relayGroups.add(g.granteeId);
    }
    relayGroups.addAll(g.inConversations ?? const []);
  }
  if (identities.length > maxIdentityGrantees ||
      spaces.length > maxSpaceGrantees ||
      groups.length > maxGroupGrantees ||
      relayGroups.length > maxRelayGroupIds) {
    throw const BotDelegationException(
      BotDelegationReason.invalidGrant,
      detail: BotDelegationDetail.limit,
    );
  }

  if (!rootVerified) {
    for (final g in grants) {
      final onlyRoot = g.kind == GranteeKind.identity && g.granteeId == ownerId;
      if (!onlyRoot && g.scopes.any(BotScope.privileged.contains)) {
        throw const BotDelegationException(
          BotDelegationReason.invalidGrant,
          detail: BotDelegationDetail.rootUnverified,
        );
      }
    }
  }
  return list;
}

/// Parses a payload WITHOUT verifying it. Only for bytes that were verified
/// before they were stored. Null when it is not a valid list.
BotDelegationList? parseBotDelegationPayload(String payload) {
  try {
    final bytes = base64Decode(payload);
    final header = _parseList(bytes);
    if (header == null) return null;
    return _checkGrants(
      header.grantsRaw,
      header.ownerId,
      rootVerified: true,
      header: header,
      payload: bytes,
    );
  } on FormatException {
    return null;
  } on BotDelegationException {
    return null;
  }
}
