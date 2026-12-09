/// Owner-signed bot delegation in the bot runtime (spec
/// docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md sections 2,
/// 2.1, 4, 6 and 7): the two modes, the pure decision policy shared by every
/// bridge, the relay projection, root enrollment and the durable state of
/// the list in force.
///
/// WHY one file for all of it: the decision ([DelegationPolicy]) and the
/// server admission ([deriveRelayProjection]) must come from the same list
/// with the same expiry rule, otherwise a grant could be in force on the bot
/// while the server still drops the grantee (or the other way round).
library;

import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/protocol_store.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/storage/secret_store.dart';

import 'bot_talk.dart';
import 'encrypted_file_store.dart';
import 'secret_files.dart';

/// Env `BOT_OWNER`: handle of the root owner; default the first handle of
/// `ALLOWED_HANDLES`.
const botOwnerSetting = 'BOT_OWNER';

/// Env `BOT_OWNER_KEY`: the root owner's key fingerprint (verified
/// enrollment, section 2.1).
const botOwnerKeySetting = 'BOT_OWNER_KEY';

/// Env `BOT_OWNER_RESET=1`: clears the pin and the list (recovery).
const botOwnerResetSetting = 'BOT_OWNER_RESET';

/// Command line flag of every bridge: `--owner-confirm <fingerprint>`.
const ownerConfirmFlag = '--owner-confirm';

/// Key of the delegation state in the bot's encrypted store.
const delegationStoreKey = 'delegation:state';

/// EX_CONFIG: a mismatched owner key or a broken setting.
const delegationConfigExitCode = 78;

/// Relay limits of section 6 (the server's bot-policy limits).
const maxRelayOwnerIds = 50;
const maxRelaySpaceIds = 20;
const maxRelayDirectSpaceIds = 20;
const maxRelayGroupIds = 40;

/// How long a space membership answer holds (section 4.2: cached 60 s and
/// invalidated by `SpaceChanged`).
const delegationSpaceCacheTtl = Duration(seconds: 60);

/// Backoff of a relay publish that got no answer (section 4.1 step 6).
const defaultRelayRetryDelays = [
  Duration(seconds: 5),
  Duration(seconds: 30),
  Duration(minutes: 2),
  Duration(minutes: 10),
  Duration(minutes: 30),
];

/// The notice for an addressed sender without `chat` (section 4.2), Czech
/// first like the other bridge notices.
const notAllowedNotice =
    'Tohoto bota nemůžete ovládat.\nYou are not allowed to command this bot.';

/// A setting or an enrollment check that must stop the bridge.
class DelegationConfigException implements Exception {
  const DelegationConfigException(this.message);
  final String message;
  int get exitCode => delegationConfigExitCode;
  @override
  String toString() => message;
}

/// `BOT_OWNER_KEY` / `--owner-confirm` input: spaces, dashes and case are
/// tolerated, the result is the canonical `xxxx xxxx ...` form, or null.
String? normalizeOwnerKeyFingerprint(String raw) {
  final hex = raw.toLowerCase().replaceAll(RegExp(r'[\s:-]'), '');
  if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(hex)) return null;
  return [for (var i = 0; i < 32; i += 4) hex.substring(i, i + 4)].join(' ');
}

// ---------------------------------------------------------------------------
// Decision policy (section 4.2)
// ---------------------------------------------------------------------------

/// The operator configuration of a bridge: what decides in mode `legacy`
/// and what the signed list's `policy` may keep in mode `signed`.
class OperatorAccess {
  const OperatorAccess({
    this.staticOwners = const {},
    this.groupMembers = false,
    this.publicDm = false,
  });

  /// `ALLOWED_HANDLES`, resolved: identity id (lower-case) -> handle.
  final Map<String, String> staticOwners;

  /// `GROUP_REPLIES=members`: human members of a group with an owner chat.
  final bool groupMembers;

  /// `PUBLIC_DM=on`: anyone chats in 1:1 within the public limits.
  final bool publicDm;
}

/// Who sends where (section 4.2). The runtime fills the space data only for
/// spaces a grant names, so nothing else is looked up.
class SenderContext {
  const SenderContext({
    required this.senderId,
    this.groupId,
    this.spaceId,
    this.groupIsOpenChannel = false,
    this.senderIsBot = false,
    this.ownerInGroup = false,
    this.senderSpaces = const {},
  });

  /// Identity (primary device id) of the sender.
  final String senderId;

  /// Null in 1:1.
  final String? groupId;

  /// The space of [groupId] when it is a channel of a granted space.
  final String? spaceId;
  final bool groupIsOpenChannel;
  final bool senderIsBot;

  /// The group has a member of [DelegationPolicy.groupOwnerIds].
  final bool ownerInGroup;

  /// Granted spaces the sender is a current member of.
  final Set<String> senderSpaces;
}

/// The scopes of one sender, with where `chat` came from.
class ScopeResult {
  const ScopeResult(this.scopes, {this.root = false, this.publicOnly = false});

  static const none = ScopeResult({});

  final Set<BotScope> scopes;

  /// The sender is the root owner (or, in mode `legacy`, a static owner):
  /// every scope everywhere.
  final bool root;

  /// `chat` comes ONLY from the public 1:1 rule: the public limits apply.
  final bool publicOnly;

  bool get chat => scopes.contains(BotScope.chat);
}

/// Pure decision over one snapshot of the delegation state.
class DelegationPolicy {
  DelegationPolicy({
    required this.mode,
    this.rootOwnerId,
    this.operator = const OperatorAccess(),
    this.list,
  });

  final BotDelegationMode mode;

  /// Pinned root owner identity (lower-case); null = not enrolled.
  final String? rootOwnerId;
  final OperatorAccess operator;

  /// The list in force (mode `signed` only).
  final BotDelegationList? list;

  bool get signed => mode == BotDelegationMode.signed && list != null;

  bool isRoot(String id) =>
      rootOwnerId != null && id.toLowerCase() == rootOwnerId;

  /// An "owner" in the sense of the bridges before this epic: every scope in
  /// every conversation. Mode `legacy`: root and `ALLOWED_HANDLES`; mode
  /// `signed`: the root owner only.
  bool isOwner(String id) =>
      isRoot(id) ||
      (!signed && operator.staticOwners.containsKey(id.toLowerCase()));

  /// Identities that make a group one "with an owner" (`GROUP_REPLIES`,
  /// bot talk, served groups).
  Set<String> get groupOwnerIds => {
    ?rootOwnerId,
    if (!signed) ...operator.staticOwners.keys,
  };

  /// `GROUP_REPLIES=members` still in force.
  bool get groupMembersOn =>
      operator.groupMembers && (!signed || list!.policy.groupMembers);

  /// `PUBLIC_DM=on` still in force.
  bool get publicDmOn =>
      operator.publicDm && (!signed || list!.policy.publicDm);

  /// Grants that apply to [c] at [nowMs] (exact matching, section 4.2).
  Iterable<BotGrant> matching(SenderContext c, int nowMs) sync* {
    final l = list;
    if (!signed || l == null) return;
    final sender = c.senderId.toLowerCase();
    final group = c.groupId?.toLowerCase();
    for (final g in l.grants) {
      if (g.expiresAt != null && g.expiresAt! <= nowMs) continue;
      final inList = g.inConversations;
      final applies = switch (g.kind) {
        GranteeKind.identity =>
          g.granteeId == sender &&
              (inList == null ? true : group != null && inList.contains(group)),
        GranteeKind.group =>
          group != null &&
              g.granteeId == group &&
              (inList == null || inList.contains(group)),
        GranteeKind.space =>
          c.senderSpaces.contains(g.granteeId) &&
              (group == null
                  ? g.direct
                  : c.spaceId == g.granteeId &&
                        (inList == null
                            ? c.groupIsOpenChannel
                            : inList.contains(group))),
      };
      if (applies) yield g;
    }
  }

  /// The scopes of [c] at [now] with their source.
  ScopeResult evaluate(SenderContext c, {required DateTime now}) {
    if (isOwner(c.senderId) && !c.senderIsBot) {
      return const ScopeResult({...BotScope.values}, root: true);
    }
    final scopes = <BotScope>{};
    for (final g in matching(c, now.millisecondsSinceEpoch)) {
      // Bots as senders: a grant gives them `chat` at most (4.2).
      if (c.senderIsBot) {
        if (g.kind == GranteeKind.identity &&
            g.scopes.contains(BotScope.chat)) {
          scopes.add(BotScope.chat);
        }
      } else {
        scopes.addAll(g.scopes);
      }
    }
    if (!c.senderIsBot &&
        c.groupId != null &&
        c.ownerInGroup &&
        groupMembersOn) {
      scopes.add(BotScope.chat);
    }
    if (c.groupId == null && publicDmOn && !scopes.contains(BotScope.chat)) {
      return ScopeResult({...scopes, BotScope.chat}, publicOnly: true);
    }
    return ScopeResult(scopes);
  }

  Set<BotScope> scopes(SenderContext c, {required DateTime now}) =>
      evaluate(c, now: now).scopes;

  bool allows(SenderContext c, BotScope scope, {required DateTime now}) =>
      scopes(c, now: now).contains(scope);

  /// Models [c] may choose: null = every advertised model, empty = none
  /// (no `model` scope).
  List<String>? modelsFor(SenderContext c, {required DateTime now}) {
    final result = evaluate(c, now: now);
    if (!result.scopes.contains(BotScope.model)) return const [];
    if (result.root) return null;
    final models = <String>{};
    for (final g in matching(c, now.millisecondsSinceEpoch)) {
      if (!g.scopes.contains(BotScope.model)) continue;
      if (g.models == null) return null;
      models.addAll(g.models!);
    }
    return models.toList()..sort();
  }
}

/// At most one [notAllowedNotice] per sender per hour (section 4.2).
class NotAllowedNotices {
  NotAllowedNotices({
    DateTime Function()? now,
    this.every = const Duration(hours: 1),
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final Duration every;
  final _last = <String, DateTime>{};

  /// True when [senderId] should get the notice now (and records it).
  bool take(String senderId) {
    final id = senderId.toLowerCase();
    final now = _now();
    final last = _last[id];
    if (last != null && now.difference(last) < every) return false;
    _last[id] = now;
    return true;
  }
}

// ---------------------------------------------------------------------------
// Relay projection (section 6)
// ---------------------------------------------------------------------------

/// What the server's inbound policy must admit for a list.
class RelayProjection {
  RelayProjection({
    required this.open,
    Iterable<String> ownerIds = const [],
    Iterable<String> spaceIds = const [],
    Iterable<String> directSpaceIds = const [],
    Iterable<String> groupIds = const [],
  }) : ownerIds = _sorted(ownerIds),
       spaceIds = _sorted(spaceIds),
       directSpaceIds = _sorted(directSpaceIds),
       groupIds = _sorted(groupIds);

  static List<String> _sorted(Iterable<String> ids) => List.unmodifiable(
    {for (final i in ids) i.toLowerCase()}.toList()..sort(),
  );

  /// Mode `open` (public bot): only with operator `PUBLIC_DM=on` AND
  /// `policy.publicDm`.
  final bool open;
  final List<String> ownerIds;
  final List<String> spaceIds;
  final List<String> directSpaceIds;
  final List<String> groupIds;

  String get mode => open ? 'open' : 'owners';

  /// `limit` when a list exceeds what the server accepts.
  bool get overflows =>
      ownerIds.length > maxRelayOwnerIds ||
      spaceIds.length > maxRelaySpaceIds ||
      directSpaceIds.length > maxRelayDirectSpaceIds ||
      groupIds.length > maxRelayGroupIds;

  Map<String, dynamic> toJson() => {
    'mode': mode,
    'ownerIds': ownerIds,
    'spaceIds': spaceIds,
    'directSpaceIds': directSpaceIds,
    'groupIds': groupIds,
  };

  @override
  bool operator ==(Object other) =>
      other is RelayProjection && jsonEncode(other) == jsonEncode(this);

  @override
  int get hashCode => jsonEncode(this).hashCode;
}

/// The projection of [list] at [nowMs]: `ownerIds` = root + identity
/// grantees, `spaceIds` = space grantees without `in`, `directSpaceIds` =
/// space grantees with `direct`, `groupIds` = group grantees + every `in`
/// id. Expired grants are left out.
RelayProjection deriveRelayProjection({
  required String rootOwnerId,
  required BotDelegationList list,
  required bool operatorPublicDm,
  required int nowMs,
}) {
  final owners = <String>{rootOwnerId};
  final spaces = <String>{};
  final direct = <String>{};
  final groups = <String>{};
  for (final g in list.grants) {
    if (g.expiresAt != null && g.expiresAt! <= nowMs) continue;
    switch (g.kind) {
      case GranteeKind.identity:
        owners.add(g.granteeId);
      case GranteeKind.space:
        if (g.inConversations == null) spaces.add(g.granteeId);
        if (g.direct) direct.add(g.granteeId);
      case GranteeKind.group:
        groups.add(g.granteeId);
    }
    groups.addAll(g.inConversations ?? const []);
  }
  return RelayProjection(
    open: operatorPublicDm && list.policy.publicDm,
    ownerIds: owners,
    spaceIds: spaces,
    directSpaceIds: direct,
    groupIds: groups,
  );
}

/// A space as the bot sees it (fresh `GET /spaces/{id}`).
class DelegationSpaceView {
  const DelegationSpaceView({required this.members, required this.channels});

  /// Identity ids of current members (the bot included).
  final Set<String> members;

  /// Channel group id -> open (true) or private (false).
  final Map<String, bool> channels;
}

/// The bot's memberships a list is validated against (section 4.1 step 4).
class BotMemberships {
  const BotMemberships({this.spaces = const {}, this.groups = const {}});

  /// Spaces the bot is a member of, by id.
  final Map<String, DelegationSpaceView> spaces;

  /// Groups and channels the bot is a member of.
  final Set<String> groups;
}

/// Section 4.1 step 4: null when [list]'s projection can be published,
/// else the `invalid_grant` to answer (`limit`, `not_a_member`, `bad_in`).
BotDelegationException? validateDelegation(
  BotDelegationList list,
  RelayProjection projection,
  BotMemberships memberships,
) {
  BotDelegationException invalid(String detail) =>
      BotDelegationException(BotDelegationReason.invalidGrant, detail: detail);
  if (projection.overflows) return invalid(BotDelegationDetail.limit);
  for (final g in list.grants) {
    switch (g.kind) {
      case GranteeKind.space:
        if (!memberships.spaces.containsKey(g.granteeId)) {
          return invalid(BotDelegationDetail.notAMember);
        }
      case GranteeKind.group:
        if (!memberships.groups.contains(g.granteeId)) {
          return invalid(BotDelegationDetail.notAMember);
        }
      case GranteeKind.identity:
        break;
    }
  }
  for (final g in list.grants) {
    for (final id in g.inConversations ?? const <String>[]) {
      if (!memberships.groups.contains(id)) {
        return invalid(BotDelegationDetail.badIn);
      }
      if (g.kind == GranteeKind.space &&
          !(memberships.spaces[g.granteeId]?.channels.containsKey(id) ??
              false)) {
        return invalid(BotDelegationDetail.badIn);
      }
      if (g.kind == GranteeKind.group && id != g.granteeId) {
        return invalid(BotDelegationDetail.badIn);
      }
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Durable state and the runtime controller (sections 2.1, 4.1)
// ---------------------------------------------------------------------------

/// The pinned root owner (section 2.1).
class RootOwnerPin {
  const RootOwnerPin({
    required this.ownerId,
    required this.keyFp,
    required this.signingKey,
    required this.verified,
  });

  final String ownerId;
  final String keyFp;
  final List<int> signingKey;
  final bool verified;

  RootOwnerPin copyWith({bool? verified}) => RootOwnerPin(
    ownerId: ownerId,
    keyFp: keyFp,
    signingKey: signingKey,
    verified: verified ?? this.verified,
  );

  Map<String, dynamic> toJson() => {
    'ownerId': ownerId,
    'keyFp': keyFp,
    'signingKey': base64Encode(signingKey),
    'verified': verified,
  };

  static RootOwnerPin? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['ownerId'], fp = raw['keyFp'], key = raw['signingKey'];
    final verified = raw['verified'];
    if (id is! String || fp is! String || key is! String || verified is! bool) {
      return null;
    }
    try {
      final bytes = base64Decode(key);
      if (bytes.length != 32 || ownerKeyFingerprint(bytes) != fp) return null;
      return RootOwnerPin(
        ownerId: id,
        keyFp: fp,
        signingKey: bytes,
        verified: verified,
      );
    } on FormatException {
      return null;
    }
  }

  BotRootOwner toWire() =>
      BotRootOwner(ownerId: ownerId, keyFp: keyFp, verified: verified);
}

/// The server answered the relay publish with a refusal ([code]); retrying
/// the same body would get the same answer.
class RelayRefused implements Exception {
  const RelayRefused(this.code);
  final String code;
  @override
  String toString() => 'RelayRefused($code)';
}

/// What the controller needs from the server.
abstract interface class DelegationServer {
  /// Identity of [handle], null when unknown.
  Future<String?> identityOfHandle(String handle);

  /// The signed identity bundle of [deviceId] (consumes one one-time
  /// pre-key; used once at enrollment).
  Future<Map<String, dynamic>?> keyBundle(String deviceId);

  /// `PUT /devices/{id}/bot-policy`. Throws [RelayRefused] for a 4xx with a
  /// code, anything else for a transient failure.
  Future<void> publishRelay(RelayProjection projection);

  /// Fresh view of [spaceId], null when the bot is not a member.
  Future<DelegationSpaceView?> space(String spaceId);

  /// Whether the bot is a member of [groupId] (fresh).
  Future<bool> botInGroup(String groupId);

  /// Identity ids of the members of [groupId] (cached is fine).
  Future<Set<String>> groupMembers(String groupId);
}

/// The answer of [BotDelegation.receive] and the recipients' hint.
typedef DelegationAnswer = ({BotDelegationState state, String? requestId});

/// The delegation controller of one bot device.
class BotDelegation {
  BotDelegation({
    required SecretStore store,
    required this.botId,
    required this.server,
    required IdentityStore identities,
    required void Function(String) log,
    DateTime Function()? now,
    this.relayRetryDelays = defaultRelayRetryDelays,
    this.spaceCacheTtl = delegationSpaceCacheTtl,
  }) : _store = store,
       _identities = identities,
       _log = log,
       _now = now ?? DateTime.now;

  final SecretStore _store;
  final String botId;
  final DelegationServer server;
  final IdentityStore _identities;
  final void Function(String) _log;
  final DateTime Function() _now;
  final List<Duration> relayRetryDelays;
  final Duration spaceCacheTtl;

  RootOwnerPin? _root;
  SignedBotDelegation? _signed;
  BotDelegationList? _list;
  int? _appliedAt;
  BotRelayState _relay = BotRelayState.pending;
  String? _relayError;

  /// Highest version ever applied; survives a reset (section 2.1).
  int _floor = 0;

  OperatorAccess _operator = const OperatorAccess();

  /// The isolation status for the state answers (AC-D13).
  BotIsolationStatus? Function() isolation = () => null;

  /// Called when a relay retry changed the relay state of the list in force
  /// (section 4.1 step 7): the runtime sends the state to the owner.
  void Function(BotDelegationState state)? onRelayChanged;

  final _changes = StreamController<void>.broadcast();

  /// Fires after the policy changed (a list applied, the operator
  /// configuration set, a reset).
  Stream<void> get changes => _changes.stream;

  Timer? _retryTimer;
  int _retryAttempt = 0;
  Timer? _expiryTimer;
  Future<void> _chain = Future.value();
  final _spaceCache = <String, ({DateTime at, DelegationSpaceView? view})>{};
  bool _closed = false;

  RootOwnerPin? get root => _root;
  BotDelegationMode get mode =>
      _list == null ? BotDelegationMode.legacy : BotDelegationMode.signed;
  bool get signed => _list != null;
  BotDelegationList? get list => _list;
  BotRelayState? get relay => signed ? _relay : null;
  String? get relayError => _relayError;
  OperatorAccess get operator => _operator;

  /// The decision snapshot right now.
  DelegationPolicy get policy => DelegationPolicy(
    mode: mode,
    rootOwnerId: _root?.ownerId,
    operator: _operator,
    list: _list,
  );

  /// Sets the operator configuration (bridges call it once at start).
  set operator(OperatorAccess value) {
    _operator = value;
    _changes.add(null);
  }

  /// Runs [task] after every earlier delegation step (apply, publish).
  Future<T> _serial<T>(Future<T> Function() task) {
    final result = _chain.then((_) => task());
    _chain = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Reads the stored state; an unreadable entry starts in mode `legacy`
  /// (logged), never with a half-read list.
  Future<void> load() async {
    final raw = await _store.read(delegationStoreKey);
    if (raw == null) return;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      _root = RootOwnerPin.fromJson(json['root']);
      _floor = json['floor'] as int? ?? 0;
      final signed = SignedBotDelegation.fromJson(json['list']);
      final parsed = signed == null
          ? null
          : parseBotDelegationPayload(signed.payload);
      if (signed != null && parsed != null && _root != null) {
        _signed = signed;
        _list = parsed;
        _appliedAt = json['appliedAt'] as int?;
        _relay =
            BotRelayState.values.asNameMap()[json['relay']] ??
            BotRelayState.pending;
        _relayError = json['relayError'] as String?;
      }
    } catch (e) {
      _log('Delegation state unreadable ($e); starting in legacy mode.');
    }
  }

  Future<void> _write() => _store.write(
    delegationStoreKey,
    jsonEncode({
      'v': 1,
      'root': _root?.toJson(),
      'list': _signed?.toJson(),
      'appliedAt': _appliedAt,
      'relay': _relay.name,
      'relayError': _relayError,
      'floor': _floor,
    }),
  );

  /// Root enrollment (section 2.1). [ownerHandle]: `BOT_OWNER`, else the
  /// first `ALLOWED_HANDLES` entry. [ownerKey]: `BOT_OWNER_KEY`. [reset]:
  /// `BOT_OWNER_RESET`. Throws [DelegationConfigException] (exit 78) on a
  /// key mismatch; an unknown handle or a network failure only leaves the
  /// bot unenrolled (logged; the next start tries again).
  Future<void> enroll({
    String? ownerHandle,
    String? ownerKey,
    bool reset = false,
  }) async {
    String? expected;
    if (ownerKey != null && ownerKey.trim().isNotEmpty) {
      expected = normalizeOwnerKeyFingerprint(ownerKey);
      if (expected == null) {
        throw DelegationConfigException(
          '$botOwnerKeySetting is not a key fingerprint (32 hex digits).',
        );
      }
    }
    if (reset) {
      _floor = [_floor, _list?.version ?? 0].reduce((a, b) => a > b ? a : b);
      _root = null;
      _signed = null;
      _list = null;
      _appliedAt = null;
      _relay = BotRelayState.pending;
      _relayError = null;
      await _write();
      _changes.add(null);
      _log(
        'Delegation reset: owner pin and signed list cleared, back to the '
        'operator configuration (next list must have a version above '
        '$_floor). Remove $botOwnerResetSetting from the configuration.',
      );
    }
    final pinned = _root;
    if (pinned != null) {
      if (expected != null && expected != pinned.keyFp) {
        throw DelegationConfigException(
          '$botOwnerKeySetting $expected does not match the pinned owner key '
          '${pinned.keyFp}. Start once with $botOwnerResetSetting=1 to pin '
          'another owner.',
        );
      }
      if (expected != null && !pinned.verified) {
        _root = pinned.copyWith(verified: true);
        await _write();
        _log('Owner key ${pinned.keyFp} verified.');
      }
      return;
    }
    final handle = ownerHandle?.trim();
    if (handle == null || handle.isEmpty) {
      _log('No root owner configured: delegation is off.');
      return;
    }
    final String? id;
    final Map<String, dynamic>? bundle;
    try {
      id = (await server.identityOfHandle(handle))?.toLowerCase();
      bundle = id == null ? null : await server.keyBundle(id);
    } catch (e) {
      _log(
        'Owner $handle could not be looked up ($e); enrollment retried at '
        'the next start.',
      );
      return;
    }
    if (id == null || bundle == null) {
      _log('Owner $handle is unknown to the server: delegation is off.');
      return;
    }
    final List<int> signingKey;
    try {
      await KeyManager.verifyIdentityBundle(bundle);
      signingKey = base64Decode(bundle['signingKey'] as String);
    } catch (e) {
      _log('Owner $handle has no valid signed identity ($e): delegation off.');
      return;
    }
    final fp = ownerKeyFingerprint(signingKey);
    if (expected != null && expected != fp) {
      throw DelegationConfigException(
        '$botOwnerKeySetting $expected does not match the key the server '
        'returned for $handle: $fp. Check the fingerprint in the owner\'s '
        'app; nothing was pinned.',
      );
    }
    final protocolPin = '${bundle['identityKey']}|${bundle['signingKey']}';
    final known = await _identities.pinnedIdentity(id);
    if (known != null && known != protocolPin) {
      throw DelegationConfigException(
        'The server returned another key for $handle than this bot pinned '
        'in its session. Nothing was pinned.',
      );
    }
    if (known == null) await _identities.pinIdentity(id, protocolPin);
    _root = RootOwnerPin(
      ownerId: id,
      keyFp: fp,
      signingKey: signingKey,
      verified: expected != null,
    );
    await _write();
    _changes.add(null);
    _log(
      expected != null
          ? 'Root owner $handle pinned and verified (key $fp).'
          : 'Root owner $handle pinned UNVERIFIED (key $fp). Compare with the '
                'owner\'s app and run: <bridge> $ownerConfirmFlag "$fp".',
    );
  }

  /// Whether a delegation message from [identityId] may be processed: the
  /// pinned root owner whose session key has the pinned fingerprint (2.1
  /// first contact).
  Future<bool> trusts(String identityId) async {
    final root = _root;
    if (root == null || identityId.toLowerCase() != root.ownerId) return false;
    final pin = await _identities.pinnedIdentity(root.ownerId);
    final parts = pin?.split('|');
    if (parts == null || parts.length != 2) return false;
    try {
      return ownerKeyFingerprint(base64Decode(parts[1])) == root.keyFp;
    } catch (_) {
      return false;
    }
  }

  bool isRootIdentity(String identityId) =>
      _root != null && identityId.toLowerCase() == _root!.ownerId;

  /// The state answer of this device; null when not enrolled (no `root`).
  BotDelegationState? state({
    required BotDelegationStatus status,
    String? requestId,
    String? reason,
    String? detail,
  }) {
    final root = _root;
    if (root == null) return null;
    final staticHandles = _operator.staticOwners.values
        .where((h) => h.isNotEmpty && h.length <= maxLegacyHandleLength)
        .take(maxLegacyStaticHandles)
        .toList();
    final list = _list;
    return BotDelegationState(
      deviceId: botId.toLowerCase(),
      requestId: status == BotDelegationStatus.current ? requestId : null,
      status: status,
      reason: reason,
      detail: detail,
      mode: mode,
      version: list?.version ?? 0,
      payloadHash: _signed == null ? null : botDelegationPayloadHash(_signed!),
      appliedAt: list == null ? null : _appliedAt,
      relay: list == null ? null : _relay,
      relayError: list != null && _relay == BotRelayState.failed
          ? _relayError
          : null,
      root: root.toWire(),
      list: _signed,
      legacy: BotLegacyConfig(
        staticHandles: staticHandles,
        groupMembers: _operator.groupMembers,
        publicDm: _operator.publicDm,
      ),
      isolation: isolation(),
      botTime: _now().millisecondsSinceEpoch,
    );
  }

  /// `bot-delegation-request` from a trusted sender: the `current` answer.
  BotDelegationState? answerRequest(String body) {
    final request = BotDelegationRequest.decode(body);
    if (request == null) return null;
    return state(
      status: BotDelegationStatus.current,
      requestId: request.requestId,
    );
  }

  /// `bot-delegation` from a trusted sender (section 4.1 steps 2 to 7).
  /// Null = no answer (undecodable body, or a membership lookup failed: the
  /// owner's resend retries).
  Future<BotDelegationState?> applyList(String body) => _serial(() async {
    final message = BotDelegationMessage.decode(body);
    final root = _root;
    if (message == null || root == null) return null;
    BotDelegationState? reject(BotDelegationException e) {
      _log(
        'Delegation list rejected: ${e.reason}'
        '${e.detail == null ? '' : ' (${e.detail})'}.',
      );
      return state(
        status: BotDelegationStatus.rejected,
        reason: e.reason,
        detail: e.detail,
      );
    }

    final nowMs = _now().millisecondsSinceEpoch;
    final BotDelegationList list;
    try {
      list = await verifyBotDelegation(
        message.list,
        ownerSigningKey: root.signingKey,
        expectedBotId: botId.toLowerCase(),
        expectedOwnerId: root.ownerId,
        minVersion: _list?.version ?? _floor + 1,
        nowMs: nowMs,
        storedPayload: _signed == null ? null : base64Decode(_signed!.payload),
        rootVerified: root.verified,
      );
    } on BotDelegationException catch (e) {
      return reject(e);
    }
    // Step 3: the same bytes again = idempotent replay.
    if (_list != null && list.version == _list!.version) {
      return state(status: BotDelegationStatus.applied);
    }
    // Step 4: the projection must be publishable before anything is stored.
    final projection = deriveRelayProjection(
      rootOwnerId: root.ownerId,
      list: list,
      operatorPublicDm: _operator.publicDm,
      nowMs: nowMs,
    );
    final BotMemberships memberships;
    try {
      memberships = await _memberships(list);
    } catch (e) {
      _log(
        'Delegation list v${list.version}: membership lookup failed ($e); '
        'not applied, the owner\'s resend retries.',
      );
      return null;
    }
    final invalid = validateDelegation(list, projection, memberships);
    if (invalid != null) return reject(invalid);
    // Step 5: ONE store write; from here on the new list decides.
    _signed = message.list;
    _list = list;
    _appliedAt = nowMs;
    _floor = list.version > _floor ? list.version : _floor;
    _relay = BotRelayState.pending;
    _relayError = null;
    await _write();
    _changes.add(null);
    _log(
      'Delegation list v${list.version} applied '
      '(${list.grants.length} grants).',
    );
    // Step 6: publish; a transient failure stays pending and is retried.
    await _publish(notify: false);
    _scheduleExpiry();
    return state(status: BotDelegationStatus.applied);
  });

  Future<BotMemberships> _memberships(BotDelegationList list) async {
    final spaceIds = <String>{};
    final groupIds = <String>{};
    for (final g in list.grants) {
      if (g.kind == GranteeKind.space) spaceIds.add(g.granteeId);
      if (g.kind == GranteeKind.group) groupIds.add(g.granteeId);
      groupIds.addAll(g.inConversations ?? const []);
    }
    final spaces = <String, DelegationSpaceView>{};
    for (final id in spaceIds) {
      final view = await server.space(id);
      _spaceCache[id] = (at: _now(), view: view);
      if (view != null && view.members.contains(botId.toLowerCase())) {
        spaces[id] = view;
      }
    }
    final groups = <String>{};
    for (final id in groupIds) {
      if (await server.botInGroup(id)) groups.add(id);
    }
    return BotMemberships(spaces: spaces, groups: groups);
  }

  /// Publishes the projection of the list in force (step 6). [notify]: send
  /// a state message when the relay state changed (a retry).
  Future<void> _publish({required bool notify}) async {
    final list = _list, root = _root;
    if (list == null || root == null || _closed) return;
    _retryTimer?.cancel();
    final before = (_relay, _relayError);
    final projection = deriveRelayProjection(
      rootOwnerId: root.ownerId,
      list: list,
      operatorPublicDm: _operator.publicDm,
      nowMs: _now().millisecondsSinceEpoch,
    );
    try {
      await server.publishRelay(projection);
      _relay = BotRelayState.published;
      _relayError = null;
      _retryAttempt = 0;
    } on RelayRefused catch (e) {
      _relay = BotRelayState.failed;
      _relayError = RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(e.code)
          ? e.code
          : 'refused';
      _log('Relay policy refused by the server: $_relayError.');
    } catch (e) {
      _relay = BotRelayState.pending;
      _relayError = null;
      _scheduleRetry();
      _log('Relay policy not published yet ($e); retrying.');
    }
    if ((_relay, _relayError) != before) {
      await _write();
      if (notify) {
        final s = state(status: BotDelegationStatus.applied);
        if (s != null) onRelayChanged?.call(s);
      }
    }
  }

  void _scheduleRetry() {
    if (_closed || relayRetryDelays.isEmpty) return;
    final delay =
        relayRetryDelays[_retryAttempt < relayRetryDelays.length
            ? _retryAttempt
            : relayRetryDelays.length - 1];
    _retryAttempt++;
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () => _serial(() => _publish(notify: true)));
  }

  void _scheduleExpiry() {
    _expiryTimer?.cancel();
    final list = _list;
    if (list == null || _closed) return;
    final nowMs = _now().millisecondsSinceEpoch;
    int? next;
    for (final g in list.grants) {
      final at = g.expiresAt;
      if (at != null && at > nowMs && (next == null || at < next)) next = at;
    }
    if (next == null) return;
    _expiryTimer = Timer(Duration(milliseconds: next - nowMs + 1), () {
      _changes.add(null);
      _serial(() async {
        await _publish(notify: true);
        _scheduleExpiry();
      });
    });
  }

  /// At start (section 4.1 step 6, crash recovery): the projection of a
  /// list in force is published again (a `pending` marker is the crash
  /// case; a `published` one is republished too, like the operator policy
  /// at every start, so a server that lost it is repaired), and the expiry
  /// timer is armed. Mode `legacy` does nothing (the bridge publishes the
  /// operator policy as before).
  Future<void> resume() => _serial(() async {
    if (_list == null) return;
    await _publish(notify: true);
    _scheduleExpiry();
  });

  /// Drops cached space views (`SpaceChanged`).
  void invalidateSpaces() => _spaceCache.clear();

  Future<DelegationSpaceView?> _space(String id) async {
    final cached = _spaceCache[id];
    if (cached != null && _now().difference(cached.at) < spaceCacheTtl) {
      return cached.view;
    }
    DelegationSpaceView? view;
    try {
      view = await server.space(id);
    } catch (_) {
      return null; // fail closed, not cached
    }
    _spaceCache[id] = (at: _now(), view: view);
    return view;
  }

  /// The context of [senderId] in [groupId] for [DelegationPolicy]: only
  /// the spaces a grant names are looked up (cached [spaceCacheTtl]).
  Future<SenderContext> contextOf(
    String senderId, {
    String? groupId,
    bool senderIsBot = false,
    Set<String> groupMembers = const {},
  }) async {
    final p = policy;
    final sender = senderId.toLowerCase();
    final group = groupId?.toLowerCase();
    String? spaceId;
    var open = false;
    final senderSpaces = <String>{};
    for (final g in p.list?.grants ?? const <BotGrant>[]) {
      if (g.kind != GranteeKind.space) continue;
      final view = await _space(g.granteeId);
      if (view == null) continue;
      if (view.members.contains(sender)) senderSpaces.add(g.granteeId);
      if (group != null && view.channels.containsKey(group)) {
        spaceId = g.granteeId;
        open = view.channels[group]!;
      }
    }
    final owners = p.groupOwnerIds;
    return SenderContext(
      senderId: sender,
      groupId: group,
      spaceId: spaceId,
      groupIsOpenChannel: open,
      senderIsBot: senderIsBot,
      ownerInGroup: groupMembers.any((m) => owners.contains(m.toLowerCase())),
      senderSpaces: senderSpaces,
    );
  }

  /// [DelegationPolicy.evaluate] for a sender, resolving its context.
  Future<ScopeResult> scopesOf(
    String senderId, {
    String? groupId,
    bool senderIsBot = false,
    Set<String> groupMembers = const {},
  }) async => policy.evaluate(
    await contextOf(
      senderId,
      groupId: groupId,
      senderIsBot: senderIsBot,
      groupMembers: groupMembers,
    ),
    now: _now(),
  );

  /// Pre-decrypt admission in mode `signed` (section 4.2): exactly what the
  /// relay projection admits. 1:1: an owner id, a member of a direct space,
  /// anyone when open. Group: a listed group, a group with an owner id as
  /// member, an open channel of a listed space.
  Future<bool> admits(String identityId, String? groupId) async {
    final list = _list, root = _root;
    if (list == null || root == null) return false;
    final p = deriveRelayProjection(
      rootOwnerId: root.ownerId,
      list: list,
      operatorPublicDm: _operator.publicDm,
      nowMs: _now().millisecondsSinceEpoch,
    );
    final id = identityId.toLowerCase();
    if (groupId == null) {
      if (p.ownerIds.contains(id) || p.open) return true;
      for (final s in p.directSpaceIds) {
        if ((await _space(s))?.members.contains(id) ?? false) return true;
      }
      return false;
    }
    final group = groupId.toLowerCase();
    if (p.groupIds.contains(group)) return true;
    for (final s in p.spaceIds) {
      if ((await _space(s))?.channels[group] ?? false) return true;
    }
    final members = await server.groupMembers(group);
    return members.any(p.ownerIds.contains);
  }

  Future<void> close() async {
    _closed = true;
    _retryTimer?.cancel();
    _expiryTimer?.cancel();
    await _chain;
    await _changes.close();
  }
}

/// `<bridge> --owner-confirm <fingerprint>` (section 2.1): compares with the
/// pin in [store] and marks it verified. Returns the line to print; throws
/// [DelegationConfigException] when nothing is pinned or it differs.
Future<String> confirmOwnerKey(SecretStore store, String fingerprint) async {
  final fp = normalizeOwnerKeyFingerprint(fingerprint);
  if (fp == null) {
    throw const DelegationConfigException(
      '$ownerConfirmFlag needs a key fingerprint (32 hex digits).',
    );
  }
  final raw = await store.read(delegationStoreKey);
  final json = raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  final root = RootOwnerPin.fromJson(json?['root']);
  if (json == null || root == null) {
    throw const DelegationConfigException(
      'No owner is pinned yet: start the bot once first.',
    );
  }
  if (root.keyFp != fp) {
    throw DelegationConfigException(
      'The pinned owner key is ${root.keyFp}, not $fp. Nothing changed. If '
      'the pin is wrong, start once with $botOwnerResetSetting=1.',
    );
  }
  if (root.verified) return 'Owner key $fp was already verified.';
  json['root'] = root.copyWith(verified: true).toJson();
  await store.write(delegationStoreKey, jsonEncode(json));
  return 'Owner key $fp verified.';
}

/// `BOT_OWNER_RESET` values that mean yes.
bool _truthy(String? v) =>
    const {'1', 'true', 'yes', 'on'}.contains(v?.trim().toLowerCase());

/// Enrollment from the bridge settings (section 2.1): `BOT_OWNER` (else the
/// first of [allowedHandles]), `BOT_OWNER_KEY`, `BOT_OWNER_RESET`. Throws
/// [DelegationConfigException] (exit 78).
Future<void> enrollFromSettings(
  BotDelegation delegation,
  Map<String, String> env, {
  required Iterable<String> allowedHandles,
}) {
  final owner = env[botOwnerSetting]?.trim();
  return delegation.enroll(
    ownerHandle: owner != null && owner.isNotEmpty
        ? owner.toUpperCase()
        : allowedHandles.firstOrNull,
    ownerKey: env[botOwnerKeySetting],
    reset: _truthy(env[botOwnerResetSetting]),
  );
}

/// Keeps [botTalk]'s owner set equal to the policy's group owners: the
/// operator owners in mode `legacy`, the root owner in mode `signed`.
void bindBotTalkOwners(BotDelegation delegation, BotTalkPolicy botTalk) {
  void sync() => botTalk.setOwners(delegation.policy.groupOwnerIds);
  if (delegation.signed) sync();
  delegation.changes.listen((_) {
    if (delegation.signed) sync();
  });
}

/// `<bridge> --owner-confirm <fingerprint>`: null when [args] do not ask for
/// it, else the exit code after printing the result with [out]. Needs only
/// the store and its key (offline).
Future<int?> runOwnerConfirm(
  List<String> args, {
  required String storePath,
  required Map<String, String> env,
  required void Function(String) out,
}) async {
  final i = args.indexOf(ownerConfirmFlag);
  if (i < 0) return null;
  if (i + 1 >= args.length) {
    out('$ownerConfirmFlag needs the fingerprint as the next argument.');
    return delegationConfigExitCode;
  }
  try {
    final key = EncryptedFileStore.parseKey(
      SecretSettings(env).read('BOT_STORE_KEY'),
    );
    final store = await EncryptedFileStore.open(storePath, key);
    out(await confirmOwnerKey(store, args[i + 1]));
    return 0;
  } on DelegationConfigException catch (e) {
    out(e.message);
    return e.exitCode;
  } on StateError catch (e) {
    out(e.message);
    return delegationConfigExitCode;
  }
}
