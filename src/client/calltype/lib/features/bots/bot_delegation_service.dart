// ---------------------------------------------------------------------------
// bot_delegation_service.dart - the owner's side of owner-signed bot
// delegation (package S21; no widgets, screens are S22)
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-delegation.md
// sections 3.2, 5, 7 and 8.
//
// Rules, and why:
// - Only a device that holds the identity signing key signs: the primary
//   and, since 1.6.0, every linked device that was handed its copy
//   (any-device-management C2, identityKeyCopyEnabled). A linked device
//   signs only after its own device list was confirmed with the server in
//   that call (fail closed). A device without the key reads the same data
//   and gets `canSign: false`.
// - The state of a version is derived from the acks of EVERY bot device in
//   the bot's verified device list (D29): one device acking does not make a
//   list applied while another still honours the old one.
// - A state answer is accepted only from a device of the bot identity, only
//   for a bot this device requested (matching requestId) or sent a list to,
//   and a returned list is shown only when it verifies with the owner's OWN
//   key (AC-C10): a bot cannot invent a list.
// - The record lives in `backup_state` under `bot-delegation:<botId>` (no
//   schema change), travels in backups and history transfer as the
//   additive `botDelegations` section and is deleted by wipe.
// - Incoming states are queued durably by the inbox inside its transaction
//   ([BotDelegationStateQueue]), like the space control messages, and
//   handled after the commit.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/crypto/space_crypto.dart' show constantTimeEquals;
import 'package:calltype_core/devices/identity_key_sync.dart'
    show IdentityNotConfirmed, IdentitySigningKey, identityKeyCopyEnabled;
import 'package:calltype_core/network/signalr_client.dart'
    show NotIdentityDevice;
import 'package:cryptography/cryptography.dart' show SimpleKeyPair;
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:drift/drift.dart';

/// `backup_state` key prefix of the per-bot record (section 5).
const botDelegationKeyPrefix = 'bot-delegation:';

/// `backup_state` key prefix of queued `bot-delegation-state` messages.
/// Not exported by backups, deleted by wipe and resetForLinking.
const botDelegationQueuePrefix = 'botdelegctl:';

/// Top-level key of the backup / history transfer section.
const botDelegationsBackupKey = 'botDelegations';

/// The control types of epic C; the app receives only the state, the other
/// two are acked and dropped if they ever arrive.
const botDelegationControlTypes = {
  botDelegationType,
  botDelegationRequestType,
  botDelegationStateType,
};

/// Status of the newest list this device sent (section 5 table, section 7).
enum BotDelegationProgress {
  /// No bot device answered for this version yet.
  pending,

  /// Some bot devices applied it, others not yet.
  partial,

  /// Every bot device applied it and every relay is published.
  applied,

  /// Every device applied it, but a relay is pending or failed: the grants
  /// are in force on the bot, some grantees cannot reach it yet.
  appliedDeliveryPending,

  /// A bot device refused it (reason, detail); the previous list stays.
  rejected,
}

/// Why [BotDelegationService.publish] refused to sign.
enum BotDelegationRefusal {
  /// This device does not hold the identity signing key (yet). Since 1.5.0
  /// every verified linked device is sent a copy (spec
  /// 2026-12-17-any-device-management C2), so this is a companion that was
  /// not served yet (linked a moment ago, or every other device of the
  /// identity is offline or runs an older app). The name is historic.
  notPrimary,

  /// No state answer names this identity and key as the bot's root owner.
  notRootOwner,

  /// The list breaks a rule every bot would reject (shape, limits).
  invalidList,

  /// The list was prepared from another base than the one tracked now:
  /// another device published or revoked meanwhile. Nothing was signed;
  /// the caller starts again from the current snapshot.
  staleBase,

  /// A linked device could not confirm with the server that it still
  /// belongs to the identity (offline, the list cannot be verified, the
  /// server has no list). Nothing was signed (1.6.0: a companion signs
  /// for the identity only after a list refresh that succeeded).
  cannotVerify,
}

class BotDelegationRefused implements Exception {
  const BotDelegationRefused(this.reason, [this.detail]);
  final BotDelegationRefusal reason;
  final String? detail;
  @override
  String toString() => 'BotDelegationRefused(${reason.name}, $detail)';
}

/// What one bot device last reported.
class BotDelegationDeviceAck {
  const BotDelegationDeviceAck({
    required this.status,
    required this.version,
    required this.at,
    this.botTime,
    this.payloadHash,
    this.relay,
    this.relayError,
    this.reason,
    this.detail,
  });

  final BotDelegationStatus status;
  final int version;
  final int? botTime;
  final String? payloadHash;
  final BotRelayState? relay;
  final String? relayError;
  final String? reason;
  final String? detail;

  /// Ms since epoch this device received the answer.
  final int at;

  Map<String, dynamic> toJson() => {
    'status': status.name,
    'botTime': botTime,
    'version': version,
    'payloadHash': payloadHash,
    'relay': relay?.name,
    'relayError': relayError,
    'reason': reason,
    'detail': detail,
    'at': at,
  };

  static BotDelegationDeviceAck? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final status = BotDelegationStatus.values.asNameMap()[raw['status']];
    final version = raw['version'], at = raw['at'];
    if (status == null || version is! int || at is! int) return null;
    String? text(Object? v) => v is String ? v : null;
    return BotDelegationDeviceAck(
      status: status,
      version: version,
      at: at,
      botTime: raw['botTime'] is int ? raw['botTime'] as int : null,
      payloadHash: text(raw['payloadHash']),
      relay: BotRelayState.values.asNameMap()[raw['relay']],
      relayError: text(raw['relayError']),
      reason: text(raw['reason']),
      detail: text(raw['detail']),
    );
  }
}

/// The stored record of one bot (section 5).
class _Record {
  SignedBotDelegation? signed;
  int? sentAt;
  String? requestId;
  final acks = <String, BotDelegationDeviceAck>{};
  BotRootOwner? root;
  BotIsolationStatus? isolation;
  BotLegacyConfig? legacy;
  BotDelegationMode? mode;
  SignedBotDelegation? inForce;
  SignedBotDelegation? reported;
  int? appliedAt;
  BotDelegationProgress? status;
  String? reason;
  String? detail;

  /// A list this device signed was still waiting (or rejected) when the
  /// bot reported another list of the same or a higher version: somebody
  /// changed the delegation from another device meanwhile. Cleared by the
  /// next publish.
  bool superseded = false;

  /// What [signed] was built on, as payload hashes: first the list the bot
  /// was known to hold when the chain of own edits started ('' = no list),
  /// then every own list signed since that the bot never confirmed. Null
  /// in a record written before 1.5.0 (the version rule alone applies).
  ///
  /// WHY: a version number does not say what a list descends from. An
  /// offline desktop can sign v2 and v3 on top of v1 while the phone
  /// revokes a grant in ITS v2; the bot then reports v2, which is lower
  /// than the desktop's v3 but not an ancestor of it. See [_tracked].
  List<String>? basis;

  /// Bot devices the server said are gone for good (no longer a device of
  /// the bot, or no key bundle), each with the version of the bot's stored
  /// device list at that moment (0 = no stored list). Such a device is
  /// not counted as one that owes an answer while that version is still
  /// the stored one, see [BotDelegationService._botDevices].
  final gone = <String, int>{};

  bool get known => signed != null || requestId != null || root != null;

  Map<String, dynamic> toJson() => {
    'signed': signed?.toJson(),
    'sentAt': sentAt,
    'requestId': requestId,
    'status': status?.name,
    'reason': reason,
    'detail': detail,
    'acks': {for (final e in acks.entries) e.key: e.value.toJson()},
    'root': root?.toJson(),
    'isolation': isolation?.toJson(),
    'legacy': legacy?.toJson(),
    'mode': mode?.name,
    'inForce': inForce?.toJson(),
    'reported': reported?.toJson(),
    'appliedAt': appliedAt,
    if (superseded) 'superseded': true,
    'basis': ?basis,
    if (gone.isNotEmpty) 'gone': gone,
  };

  static _Record parse(String? raw) {
    final r = _Record();
    if (raw == null) return r;
    Object? json;
    try {
      json = jsonDecode(raw);
    } on FormatException {
      return r;
    }
    if (json is! Map) return r;
    r.signed = SignedBotDelegation.fromJson(json['signed']);
    r.sentAt = json['sentAt'] is int ? json['sentAt'] as int : null;
    r.requestId = json['requestId'] is String
        ? json['requestId'] as String
        : null;
    final acks = json['acks'];
    if (acks is Map) {
      for (final e in acks.entries) {
        final ack = BotDelegationDeviceAck.fromJson(e.value);
        if (e.key is String && ack != null) r.acks[e.key as String] = ack;
      }
    }
    r.root = BotRootOwner.fromJson(json['root']);
    r.isolation = BotIsolationStatus.fromJson(json['isolation']);
    r.legacy = BotLegacyConfig.fromJson(json['legacy']);
    r.mode = BotDelegationMode.values.asNameMap()[json['mode']];
    r.inForce = SignedBotDelegation.fromJson(json['inForce']);
    r.reported = SignedBotDelegation.fromJson(json['reported']);
    r.appliedAt = json['appliedAt'] is int ? json['appliedAt'] as int : null;
    r.status = BotDelegationProgress.values.asNameMap()[json['status']];
    r.reason = json['reason'] is String ? json['reason'] as String : null;
    r.detail = json['detail'] is String ? json['detail'] as String : null;
    r.superseded = json['superseded'] == true;
    final basis = json['basis'];
    if (basis is List && basis.every((h) => h is String)) {
      r.basis = basis.cast<String>().toList();
    }
    final gone = json['gone'];
    if (gone is Map) {
      for (final e in gone.entries) {
        if (e.key is String && e.value is int) {
          r.gone[e.key as String] = e.value as int;
        }
      }
    }
    return r;
  }
}

/// Everything the delegation screen needs for one bot (section 8).
class BotDelegationSnapshot {
  const BotDelegationSnapshot({
    required this.botId,
    required this.answered,
    required this.isMine,
    required this.keyMismatch,
    required this.canSign,
    required this.isPrimary,
    required this.devicesTotal,
    required this.devicesApplied,
    required this.acks,
    this.deviceProgress = const {},
    this.reported,
    this.ownFingerprint,
    this.root,
    this.mode,
    this.legacy,
    this.inForce,
    this.sent,
    this.status,
    this.reason,
    this.detail,
    this.relay,
    this.relayError,
    this.isolation,
    this.appliedAt,
    this.draftSuperseded = false,
    this.baseHash = '',
  });

  final String botId;

  /// A state answer was ever received (an old runtime never answers: no
  /// delegation UI, section 5).
  final bool answered;

  /// The bot pinned this identity AND this key (AC-C15).
  final bool isMine;

  /// The bot pinned this identity with ANOTHER key: show the warning.
  final bool keyMismatch;

  /// [isMine] on a device that holds the identity signing key.
  final bool canSign;

  /// This device holds the identity signing key: the primary always, a
  /// companion once it was sent the copy (spec
  /// 2026-12-17-any-device-management C2; never in 1.5.0, where the copy
  /// is switched off, so there it does mean "is the primary device").
  final bool isPrimary;
  final String? ownFingerprint;
  final BotRootOwner? root;
  final BotDelegationMode? mode;

  /// The operator configuration (static handles and switches); in mode
  /// `legacy` it decides, in mode `signed` it grants nothing.
  final BotLegacyConfig? legacy;

  /// The list the bot reports in force, verified with the own key.
  final BotDelegationList? inForce;

  /// The newest list this device signed.
  final BotDelegationList? sent;

  /// A newer signed list reported by the bot, e.g. on a companion.
  final BotDelegationList? reported;

  BotDelegationList? get trackedList => reported ?? sent ?? inForce;

  /// Identifies the signed list [trackedList] was parsed from (empty when
  /// there is none). An edit prepared from this snapshot hands it to
  /// [BotDelegationService.publish] as `expectedBase`.
  final String baseHash;

  final BotDelegationProgress? status;
  final String? reason;
  final String? detail;

  /// Bot devices in the verified device list, and how many applied [sent].
  final int devicesTotal;
  final int devicesApplied;
  final Map<String, BotDelegationDeviceAck> acks;
  final Map<String, BotDelegationProgress> deviceProgress;

  /// The worst relay state over the devices that applied [sent].
  final BotRelayState? relay;
  final String? relayError;

  /// Epic D status (AC-D13); null = unknown (old runtime).
  final BotIsolationStatus? isolation;
  final int? appliedAt;

  /// The change this device sent never took effect: the bot holds a list
  /// another of the user's devices published meanwhile ([reported]). The
  /// unsent change is NOT sent again; the next edit starts from
  /// [reported], and the screen should say that the change was replaced.
  final bool draftSuperseded;
}

/// The first list proposed from the operator configuration (section 5,
/// "Migration from mode legacy"): reviewed and confirmed by the owner.
class BotDelegationProposal {
  const BotDelegationProposal({
    required this.policy,
    required this.grants,
    required this.unresolvedHandles,
  });

  final BotDelegationPolicy policy;
  final List<BotGrant> grants;

  /// Static handles the server did not know (shown, not granted).
  final List<String> unresolvedHandles;
}

/// The app-wide delegation service (section 5).
class BotDelegationService {
  BotDelegationService({
    required AppDatabase database,
    required DeviceDirectory Function() directory,
    required KeyManager keyManager,
    required SpaceControlSender Function() sender,
    Future<String?> Function(String handle)? resolveHandle,
    DateTime Function()? now,
    this.requestTimeout = const Duration(seconds: 10),
    bool identityKeyCopy = identityKeyCopyEnabled,
    Future<List<String>> Function()? verifiedOwnDevices,
    Future<void> Function(String identityId)? refreshDevices,
  }) : _db = database,
       _verifiedOwnDevices = verifiedOwnDevices,
       _refreshDevices = refreshDevices,
       _identityKeyCopy = identityKeyCopy,
       _directory = directory,
       _keys = keyManager,
       _sender = sender,
       _resolveHandle = resolveHandle,
       _now = now ?? DateTime.now;

  final AppDatabase _db;
  final DeviceDirectory Function() _directory;
  final KeyManager _keys;
  final SpaceControlSender Function() _sender;
  final Future<String?> Function(String handle)? _resolveHandle;
  final DateTime Function() _now;

  /// The own device list, re-read from the server and verified; throws
  /// when it cannot be confirmed (see
  /// [IdentitySigningKey.keyPairForSigning]). Null: the directory's own
  /// refresh.
  final Future<List<String>> Function()? _verifiedOwnDevices;

  /// Re-reads and verifies the device list of a bot the way the app does
  /// for every other identity: in the message processing queue and with
  /// session pinning (DeviceService.refreshDevicesOf). Null (tests of this
  /// class alone): the directory directly, without pinning.
  final Future<void> Function(String identityId)? _refreshDevices;

  /// Whether a companion may sign with a copy of the identity key. Only
  /// tests of the kept C2 code pass true (see [identityKeyCopyEnabled]).
  final bool _identityKeyCopy;

  /// How long [load] waits for the bot's `current` answers.
  final Duration requestTimeout;

  final _changes = StreamController<String>.broadcast();
  final _waiters = <String, Completer<void>>{};
  final _loads = <String, Future<bool>>{};

  /// Bot devices that answered a request, by requestId (for [load]).
  final _answered = <String, Set<String>>{};

  /// Bot ids whose record changed (an answer arrived, a list was sent).
  Stream<String> get changes => _changes.stream;

  String _key(String botId) => '$botDelegationKeyPrefix${botId.toLowerCase()}';

  Future<_Record> _read(String botId) async => _Record.parse(
    (await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(_key(botId)))).getSingleOrNull())?.value,
  );

  Future<void> _write(String botId, _Record r) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: _key(botId),
          value: jsonEncode(r.toJson()),
        ),
      );

  /// The identity signing key as this device holds it: the own key on the
  /// primary, the copy a companion was sent (spec
  /// 2026-12-17-any-device-management C2). Built per use: the directory is
  /// not open before onboarding.
  IdentitySigningKey get _identityKey {
    final d = _directory();
    return IdentitySigningKey(
      keys: _keys,
      identities: DriftProtocolStore(_db),
      selfDeviceId: d.selfDeviceId,
      selfIdentityId: () => d.selfIdentityId,
      copyEnabled: _identityKeyCopy,
    );
  }

  /// The PUBLIC identity signing key of this user: the own key on the
  /// primary, the primary's pinned key on a companion.
  Future<List<int>?> _ownSigningKey() => _identityKey.publicKey();

  /// The owner key fingerprint of this user ("your owner key", section 2.1).
  Future<String?> ownFingerprint() async {
    final key = await _ownSigningKey();
    return key == null ? null : ownerKeyFingerprint(key);
  }

  /// The bot's devices as its stored, signed device list names them.
  Future<List<String>> _listedBotDevices(String botId) async =>
      (await _directory().devicesOf(
        botId.toLowerCase(),
      )).map((d) => d.toLowerCase()).toList();

  Future<int> _botListVersion(String botId) async =>
      (await (_db.select(_db.knownDeviceLists)
                ..where((l) => l.primaryDeviceId.equals(botId.toLowerCase())))
              .getSingleOrNull())
          ?.version ??
      0;

  static List<String> _present(
    List<String> listed,
    _Record r,
    int listVersion,
  ) => r.gone.isEmpty
      ? listed
      : [
          for (final d in listed)
            if (r.gone[d] != listVersion) d,
        ];

  /// The bot devices that can still answer: the listed ones without those
  /// the server reported gone under the SAME stored list ([_markGone]).
  ///
  /// WHY (review 3 of 1.6.0): a linked bot device that deletes itself
  /// loses its server rows, but the bot's signed device list is not
  /// signed again by that. Re-reading the list returns the same bytes, the
  /// vanished device kept counting, and a revocation stayed `partial` for
  /// good. A newer verified list has another version: the marks stop
  /// applying and the list alone decides again.
  Future<List<String>> _botDevices(String botId) async {
    final listed = await _listedBotDevices(botId);
    if (listed.length < 2) return listed;
    final r = await _read(botId);
    if (r.gone.isEmpty) return listed;
    return _present(listed, r, await _botListVersion(botId));
  }

  /// [device] got a definitive "gone" from the server for a send and the
  /// re-read list still names it: it stops counting (see [_botDevices])
  /// and the status is derived again over the devices that are left.
  /// Never the bot's primary: an identity without it has no device that
  /// could hold a list, and "every device applied" must not become true
  /// over an empty set.
  Future<void> _markGone(String botId, String device) async {
    final id = botId.toLowerCase();
    final d = device.toLowerCase();
    if (d == id) return;
    await _updateRecords(() async {
      final listed = await _listedBotDevices(id);
      if (!listed.contains(d)) return;
      final version = await _botListVersion(id);
      final r = await _read(id);
      if (!r.known) return;
      r.gone.removeWhere((_, v) => v != version);
      r.gone[d] = version;
      final devices = _present(listed, r, version);
      final tracked = _tracked(r);
      final derived = _derive(r, devices, tracked);
      r.status = derived.status;
      r.reason = derived.reason;
      r.detail = derived.detail;
      // Every device that is left already holds the tracked list.
      if (tracked != null && derived.applied == devices.length) {
        final now = parseBotDelegationPayload(tracked.payload)?.version;
        final current = r.inForce == null
            ? null
            : parseBotDelegationPayload(r.inForce!.payload)?.version;
        if (now != null && (current == null || now > current)) {
          r.inForce = tracked;
        }
      }
      await _write(id, r);
      _changes.add(id);
    });
    // A request round that only waited for this device.
    for (final MapEntry(key: requestId, value: waiter)
        in _waiters.entries.toList()) {
      if (waiter.isCompleted) continue;
      if ((await _read(id)).requestId != requestId) continue;
      final answered = _answered[requestId] ?? const <String>{};
      if ((await _botDevices(id)).every(answered.contains)) {
        if (!waiter.isCompleted) waiter.complete();
      }
    }
  }

  /// The current data of [botId] from the local record.
  Future<BotDelegationSnapshot> snapshot(String botId) async {
    final id = botId.toLowerCase();
    final r = await _read(id);
    final devices = await _botDevices(id);
    final fp = await ownFingerprint();
    final self = _directory().selfIdentityId;
    final holdsKey = await _identityKey.canSign;
    final root = r.root;
    final isMine = root != null && root.ownerId == self && root.keyFp == fp;
    final sent = r.signed == null
        ? null
        : parseBotDelegationPayload(r.signed!.payload);
    final tracked = _tracked(r);
    final derived = _derive(r, devices, tracked);
    return BotDelegationSnapshot(
      botId: id,
      answered: r.acks.isNotEmpty,
      isMine: isMine,
      keyMismatch: root != null && root.ownerId == self && root.keyFp != fp,
      canSign: isMine && holdsKey,
      isPrimary: holdsKey,
      ownFingerprint: fp,
      root: root,
      mode: r.mode,
      legacy: r.legacy,
      inForce: r.inForce == null
          ? null
          : parseBotDelegationPayload(r.inForce!.payload),
      sent: sent,
      reported: tracked != null && tracked == r.reported
          ? parseBotDelegationPayload(tracked.payload)
          : null,
      status: derived.status,
      reason: derived.reason,
      detail: derived.detail,
      devicesTotal: devices.length,
      devicesApplied: derived.applied,
      acks: Map.unmodifiable({for (final id in devices) id: ?r.acks[id]}),
      deviceProgress: Map.unmodifiable(derived.devices),
      relay: derived.relay,
      relayError: derived.relayError,
      isolation: r.isolation,
      appliedAt: r.appliedAt,
      draftSuperseded:
          (r.superseded || _unverifiedLegacyDraft(r)) && tracked != r.signed,
      baseHash: _hashOf(tracked),
    );
  }

  /// The list everything else works from (status, the base of the next
  /// edit, what may be resent).
  ///
  /// WHY the bot's verified report wins over an own list that is still
  /// pending, partial or rejected: since 1.5.0 every linked device can
  /// publish. If the phone revokes a grant while the desktop has an edit
  /// outstanding, the desktop's copy is a stale draft. Keeping it as the
  /// base would make the desktop's next change re-publish the revoked
  /// grant at a higher version, silently restoring access. So the newer
  /// authenticated list replaces the draft, and the draft is never sent
  /// again (resend and resendPending only send the tracked list).
  ///
  /// The same holds for a draft with a HIGHER version than the report:
  /// what counts is whether the bot's list is one the draft was built on
  /// ([_Record.basis]). A report outside that chain means another device
  /// published in between, whatever the numbers say, and sending the
  /// draft would undo that device's change (a revocation above all).
  ///
  /// A draft WITHOUT a recorded ancestry (signed by an app before 1.5.0)
  /// cannot be shown to descend from the bot's list, so it is treated as
  /// not descending from it: unknown is unverified, never "version order
  /// will do". Otherwise an upgraded phone resent its old pending v3 over
  /// the v2 in which a companion had revoked a grant. The user sees the
  /// bot's list with the "draft discarded" notice and makes the change
  /// again. Only a list every bot device confirmed ([_Record.inForce])
  /// needs no ancestry.
  SignedBotDelegation? _tracked(_Record r) {
    final local = r.signed ?? r.inForce;
    final reported = r.reported;
    if (local == null || reported == null) return local ?? reported;
    if (local == reported) return local;
    final basis = r.basis;
    if (r.signed != null &&
        r.signed != r.inForce &&
        (basis == null || !basis.contains(_hashOf(reported)))) {
      return reported;
    }
    final localVersion = parseBotDelegationPayload(local.payload)?.version ?? 0;
    final remoteVersion =
        parseBotDelegationPayload(reported.payload)?.version ?? 0;
    if (remoteVersion > localVersion) return reported;
    // Two devices signed the same version at once: the bot holds the
    // other one and can never accept ours (the version is not higher).
    if (remoteVersion == localVersion &&
        botDelegationPayloadHash(reported) != botDelegationPayloadHash(local)) {
      return reported;
    }
    return local;
  }

  /// An own draft from before 1.5.0 (no ancestry) that the bot's report
  /// replaced, see [_tracked]: shown with the same notice as a draft that
  /// lost while this app was running.
  bool _unverifiedLegacyDraft(_Record r) =>
      r.signed != null &&
      r.basis == null &&
      (r.status == BotDelegationProgress.pending ||
          r.status == BotDelegationProgress.partial ||
          r.status == BotDelegationProgress.rejected);

  /// Whether a bot device is known to HOLD [list]: it is the list the bot
  /// reported or the one in force, or a device answered with its hash (a
  /// `rejected` answer names the held list too).
  bool _confirmed(_Record r, SignedBotDelegation list) {
    if (list == r.reported || list == r.inForce) return true;
    final hash = botDelegationPayloadHash(list);
    return hash != null && r.acks.values.any((a) => a.payloadHash == hash);
  }

  /// One value per list, also for a payload that cannot be hashed
  /// (malformed base64): the payload itself, never the "no list" value.
  static String _hashOf(SignedBotDelegation? list) =>
      list == null ? '' : botDelegationPayloadHash(list) ?? list.payload;

  /// Section 5 table over every bot device.
  ({
    BotDelegationProgress? status,
    String? reason,
    String? detail,
    int applied,
    BotRelayState? relay,
    String? relayError,
    Map<String, BotDelegationProgress> devices,
  })
  _derive(_Record r, List<String> devices, SignedBotDelegation? signed) {
    if (signed == null) {
      return (
        status: null,
        reason: null,
        detail: null,
        applied: 0,
        relay: null,
        relayError: null,
        devices: const {},
      );
    }
    final version = parseBotDelegationPayload(signed.payload)?.version;
    final hash = botDelegationPayloadHash(signed);
    var applied = 0;
    BotDelegationDeviceAck? rejected;
    BotRelayState? relay = BotRelayState.published;
    String? relayError;
    final progress = <String, BotDelegationProgress>{};
    for (final d in devices) {
      progress[d] = BotDelegationProgress.pending;
      final ack = r.acks[d];
      if (ack == null) continue;
      // WHY a `rejected` answer counts when the tracked list is not our
      // draft: the rejection is about the draft, while its version and
      // hash name the list the device HOLDS. After a same-version
      // collision that is exactly the replacement tracked now; ignoring it
      // left the replacement shown as pending for good.
      final hasIt =
          (ack.status != BotDelegationStatus.rejected || signed != r.signed) &&
          ack.version == version &&
          ack.payloadHash == hash;
      if (hasIt) {
        applied++;
        progress[d] = ack.relay == BotRelayState.published
            ? BotDelegationProgress.applied
            : BotDelegationProgress.appliedDeliveryPending;
        if (ack.relay == BotRelayState.failed) {
          relay = BotRelayState.failed;
          relayError = ack.relayError;
        } else if (ack.relay != BotRelayState.published &&
            relay != BotRelayState.failed) {
          relay = BotRelayState.pending;
        }
      } else if (signed == r.signed &&
          ack.status == BotDelegationStatus.rejected &&
          ack.at >= (r.sentAt ?? 0)) {
        rejected = ack;
        progress[d] = BotDelegationProgress.rejected;
      }
    }
    final BotDelegationProgress status;
    if (rejected != null) {
      status = BotDelegationProgress.rejected;
    } else if (applied == 0) {
      status = BotDelegationProgress.pending;
    } else if (applied < devices.length) {
      status = BotDelegationProgress.partial;
    } else if (relay == BotRelayState.published) {
      status = BotDelegationProgress.applied;
    } else {
      status = BotDelegationProgress.appliedDeliveryPending;
    }
    return (
      status: status,
      reason: rejected?.reason,
      detail: rejected?.detail,
      applied: applied,
      relay: applied == 0 ? null : relay,
      relayError: relayError,
      devices: progress,
    );
  }

  /// Asks every bot device for its state (fresh requestId), waits up to
  /// [requestTimeout] for all `current` answers, then returns what is known
  /// (the local copy when nobody answered).
  Future<BotDelegationSnapshot> load(String botId) async {
    final id = botId.toLowerCase();
    await _ask(id);
    return snapshot(id);
  }

  /// One request round per bot at a time (a second requestId would make
  /// the answers to the first look stale). True when EVERY bot device
  /// answered with its current state inside [requestTimeout].
  Future<bool> _ask(String id) => _loads.putIfAbsent(
    id,
    () => _request(id).whenComplete(() {
      _loads.remove(id);
    }),
  );

  Future<bool> _request(String id) async {
    if ((await _botDevices(id)).isEmpty) return false;
    final requestId = newSpaceUuid();
    final waiter = Completer<void>();
    await _updateRecords(() async {
      final r = await _read(id);
      r.requestId = requestId;
      await _write(id, r);
      _waiters[requestId] = waiter;
    });
    // An unreachable device simply does not answer; the local copy stays
    // what the screen shows.
    await _sendToBotDevices(
      id,
      botDelegationRequestType,
      BotDelegationRequest(requestId).encode(),
    );
    try {
      await waiter.future.timeout(requestTimeout);
      return true;
    } on TimeoutException {
      // Old runtime or offline bot: the local copy.
      return false;
    } finally {
      _waiters.remove(requestId);
      _answered.remove(requestId);
    }
  }

  /// A queued `bot-delegation-state` (section 5): accepted only from a
  /// device of the bot identity, for a bot this device requested or sent a
  /// list to; a list that does not verify with the own key is dropped
  /// (AC-C10). Returns normally when handled or dropped.
  Future<void> handleState({
    required String body,
    required String senderDeviceId,
    required String senderIdentityId,
  }) => _updateRecords(
    () => _handleState(
      body: body,
      senderDeviceId: senderDeviceId,
      senderIdentityId: senderIdentityId,
    ),
  );

  // Keep request correlation, submitted lists and acknowledgements from
  // overwriting each other. Sends happen outside this queue.
  Future<T> _updateRecords<T>(Future<T> Function() update) {
    final run = _recordUpdates.then((_) => update());
    _recordUpdates = run.then((_) {}, onError: (Object _, StackTrace _) {});
    return run;
  }

  Future<void> _recordUpdates = Future.value();

  Future<void> _handleState({
    required String body,
    required String senderDeviceId,
    required String senderIdentityId,
  }) async {
    final state = BotDelegationState.decode(body);
    if (state == null) return;
    final botId = senderIdentityId.toLowerCase();
    if (state.deviceId != senderDeviceId.toLowerCase()) return;
    final listed = await _listedBotDevices(botId);
    if (!listed.contains(state.deviceId)) return;
    final r = await _read(botId);
    if (!r.known) return;
    if (state.status == BotDelegationStatus.current &&
        (r.requestId == null || state.requestId != r.requestId)) {
      return; // a stale answer to an older request
    }
    final list = state.list;
    BotDelegationList? verified;
    if (list != null) {
      verified = await _verify(botId, list);
      if (verified == null ||
          botDelegationPayloadHash(list) != state.payloadHash) {
        return;
      }
    }
    // A device that answers is there, whatever a send was told before.
    r.gone.remove(state.deviceId);
    final devices = _present(listed, r, await _botListVersion(botId));
    r.root = state.root;
    r.isolation = state.isolation ?? r.isolation;
    r.legacy = state.legacy ?? r.legacy;
    r.mode = state.mode;
    // Recorded before the status below is overwritten with the status of
    // the bot's list: the notice must outlive this answer.
    if (_unverifiedLegacyDraft(r) && _tracked(r) != r.signed) {
      r.superseded = true;
    }
    final ownDraft =
        r.signed != null &&
        _tracked(r) == r.signed &&
        (r.status == BotDelegationProgress.pending ||
            r.status == BotDelegationProgress.partial ||
            r.status == BotDelegationProgress.rejected);
    if (verified != null) {
      final lastReport = r.reported == null
          ? null
          : parseBotDelegationPayload(r.reported!.payload);
      if (lastReport == null || verified.version > lastReport.version) {
        r.reported = list;
      }
    }
    final tracked = _tracked(r);
    // An unfinished own list just lost against the bot's report.
    if (ownDraft && tracked != r.signed) r.superseded = true;
    final previousAck = r.acks[state.deviceId];
    final currentHash = r.signed == null
        ? null
        : botDelegationPayloadHash(r.signed!);
    // Refreshing a bot that still has the old list must not erase a
    // rejection of our draft. Only while the draft is still the tracked
    // list: once the bot's own list replaced it (decided above, so this
    // comes after the report was taken in), the rejection describes an
    // obsolete draft and the answer must update what the device holds.
    if (!(state.status == BotDelegationStatus.current &&
        tracked == r.signed &&
        previousAck?.status == BotDelegationStatus.rejected &&
        previousAck!.at >= (r.sentAt ?? 0) &&
        currentHash != null &&
        state.payloadHash != currentHash)) {
      r.acks[state.deviceId] = BotDelegationDeviceAck(
        status: state.status,
        botTime: state.botTime,
        version: state.version,
        payloadHash: state.payloadHash,
        relay: state.relay,
        relayError: state.relayError,
        reason: state.reason,
        detail: state.detail,
        at: _now().millisecondsSinceEpoch,
      );
    }
    final derived = _derive(r, devices, tracked);
    if (verified != null &&
        devices.every((id) => r.acks[id]?.payloadHash == state.payloadHash)) {
      final current = r.inForce == null
          ? null
          : parseBotDelegationPayload(r.inForce!.payload);
      if (current == null ||
          verified.version > current.version ||
          (verified.version == current.version &&
              state.appliedAt != null &&
              (r.appliedAt == null || state.appliedAt! > r.appliedAt!))) {
        r.inForce = list;
        r.appliedAt = state.appliedAt;
      }
    }
    r.status = derived.status;
    r.reason = derived.reason;
    r.detail = derived.detail;
    await _write(botId, r);
    _changes.add(botId);
    // Every bot device answered this request: [load] may return.
    final requestId = state.requestId;
    final waiter = requestId == null ? null : _waiters[requestId];
    if (waiter != null && !waiter.isCompleted) {
      final answered = _answered.putIfAbsent(requestId!, () => {})
        ..add(state.deviceId);
      if (devices.every(answered.contains) && !waiter.isCompleted) {
        waiter.complete();
      }
    }
  }

  Future<BotDelegationList?> _verify(
    String botId,
    SignedBotDelegation list,
  ) async {
    final key = await _ownSigningKey();
    if (key == null) return null;
    try {
      // Authorship only: the version floor and the clock are the bot's
      // checks, so they are relaxed here.
      return await verifyBotDelegation(
        list,
        ownerSigningKey: key,
        expectedBotId: botId,
        expectedOwnerId: _directory().selfIdentityId,
        minVersion: 1,
        nowMs: _now().add(const Duration(days: 3650)).millisecondsSinceEpoch,
      );
    } on BotDelegationException {
      return null;
    }
  }

  /// The proposed first list from the operator configuration: one
  /// `identity` grant per static handle (never the own identity: the root
  /// owner has every scope anyway) and the two legacy switches. While the
  /// root key is unverified the privileged scopes are left out, because
  /// the bot would reject them (`root_unverified`).
  Future<BotDelegationProposal?> proposeFirstList(String botId) async {
    final r = await _read(botId.toLowerCase());
    final legacy = r.legacy;
    if (legacy == null) return null;
    final self = _directory().selfIdentityId;
    final scopes = {
      ...BotScope.values.where(
        (s) =>
            ((r.root?.verified ?? false) || !BotScope.privileged.contains(s)) &&
            (r.isolation?.mode != BotIsolationMode.unisolated ||
                (s != BotScope.agent && s != BotScope.secrets)),
      ),
    };
    final grants = <BotGrant>[];
    final unresolved = <String>[];
    final seen = <String>{};
    for (final handle in legacy.staticHandles) {
      String? id;
      try {
        id = (await _resolveHandle?.call(handle))?.toLowerCase();
      } catch (_) {
        id = null;
      }
      if (id == null) {
        unresolved.add(handle);
        continue;
      }
      if (id == self || !seen.add(id)) continue;
      grants.add(
        BotGrant(
          kind: GranteeKind.identity,
          granteeId: id,
          scopes: scopes,
          label: handle.length <= 40 ? handle : null,
        ),
      );
    }
    return BotDelegationProposal(
      policy: BotDelegationPolicy(
        groupMembers: legacy.groupMembers,
        publicDm: legacy.publicDm,
      ),
      grants: grants,
      unresolvedHandles: unresolved,
    );
  }

  /// Signs and sends a new version: the highest version a bot device is
  /// known to hold + 1. Throws [BotDelegationRefused].
  ///
  /// WHY an own list the bot never confirmed does not raise the version
  /// (the next edit REPLACES such a draft at the same version instead of
  /// following it): every linked device can publish, and the bot accepts
  /// any correctly signed list with a higher version. A draft at v2 that
  /// never arrived, edited again as v3, would be accepted over the v2 in
  /// which another device revoked a grant meanwhile, and re-issue it. A
  /// list that is always "confirmed + 1" makes the bot's own version rule
  /// the predecessor check: whatever another device got accepted since
  /// this device last heard from the bot has at least that version, so
  /// ours is refused and the bot's list replaces it here ([_tracked]).
  /// The price: when the unconfirmed draft does arrive first (bot was
  /// offline, both lists queued), the newer edit is rejected, shown as
  /// such, and has to be made again. To keep that rare the bot is asked
  /// first while a draft is unconfirmed, so a draft it already holds
  /// counts as confirmed.
  ///
  /// [expectedBase] is the [BotDelegationSnapshot.baseHash] of the
  /// snapshot [policy] and [grants] were prepared from. WHY it is compared
  /// here, inside the record queue, and not by the caller: a whole list is
  /// handed in, and another device's revocation can be recorded between
  /// the caller's own check and this serialized step. Signing the prepared
  /// list then would re-issue the revoked grant at the next version. With
  /// a changed base nothing is signed (`staleBase`). Null skips the check
  /// (a caller that has no snapshot, tests of the plain flow).
  Future<BotDelegationSnapshot> publish(
    String botId, {
    required BotDelegationPolicy policy,
    required List<BotGrant> grants,
    String? expectedBase,
  }) async {
    final id = botId.toLowerCase();
    // The key that will sign, decided BEFORE anything is prepared and
    // outside the record queue (it asks the server on a companion).
    //
    // WHY (1.6.0): the stored state alone used to decide. A linked device
    // that was removed while it was offline still read "companion with
    // the pinned key" there and signed a grant list as the owner. Now a
    // companion signs only after its list was confirmed in this call; a
    // device that is no longer listed loses the copy on the spot and is
    // refused below like any device without the key.
    final SimpleKeyPair? signingKey;
    try {
      signingKey = await _identityKey.keyPairForSigning(
        verifiedOwnDevices:
            _verifiedOwnDevices ??
            () => _directory().refreshOwnDevices(ensurePinned: (_) async {}),
      );
    } on IdentityNotConfirmed {
      throw const BotDelegationRefused(BotDelegationRefusal.cannotVerify);
    }
    // Outside the record queue: the answers are handled inside it.
    final before = await _read(id);
    final draft = before.signed;
    if (draft != null &&
        _tracked(before) == draft &&
        !_confirmed(before, draft)) {
      // No answer (bot offline) is fine: the version below then replaces
      // the draft instead of following it. An answer that changes the
      // tracked list ends in `staleBase` below.
      await _ask(id);
    }
    final signed = await _updateRecords(() async {
      final current = await snapshot(id);
      if (expectedBase != null && expectedBase != current.baseHash) {
        throw const BotDelegationRefused(BotDelegationRefusal.staleBase);
      }
      if (!current.isPrimary) {
        throw const BotDelegationRefused(BotDelegationRefusal.notPrimary);
      }
      if (!current.isMine) {
        throw const BotDelegationRefused(BotDelegationRefusal.notRootOwner);
      }
      final r = await _read(id);
      var version = 0;
      final own = r.signed;
      for (final v in [
        if (own != null && _confirmed(r, own)) current.sent?.version,
        current.inForce?.version,
        if (r.reported != null)
          parseBotDelegationPayload(r.reported!.payload)?.version,
        ...r.acks.values.map((a) => a.version),
      ]) {
        if (v != null && v > version) version = v;
      }
      final list = BotDelegationList(
        botId: id,
        ownerId: _directory().selfIdentityId,
        version: version + 1,
        issuedAt: _now().millisecondsSinceEpoch,
        policy: policy,
        grants: grants,
      );
      final SignedBotDelegation payload;
      try {
        // The IDENTITY key (bots verify against the pinned owner key), on
        // a companion its synced copy, confirmed at the top of this call.
        // Compared with what the device holds NOW: the identity can have
        // changed while this call waited for the record queue.
        final held = await _identityKey.keyPair();
        if (signingKey == null ||
            held == null ||
            !constantTimeEquals(
              (await held.extractPublicKey()).bytes,
              (await signingKey.extractPublicKey()).bytes,
            )) {
          throw const BotDelegationRefused(BotDelegationRefusal.notPrimary);
        }
        payload = await signBotDelegation(list, signingKey);
      } on BotDelegationException catch (e) {
        throw BotDelegationRefused(
          BotDelegationRefusal.invalidList,
          e.detail ?? e.reason,
        );
      }
      // What this list descends from (see [_Record.basis]): an own list
      // the bot never confirmed extends its chain, anything else (the
      // bot's report, a confirmed list, no list) starts a new one.
      final previous = r.signed;
      final unconfirmedOwn =
          previous != null &&
          _tracked(r) == previous &&
          r.reported != previous &&
          r.inForce != previous;
      if (!unconfirmedOwn) {
        r.basis = [current.baseHash];
      } else {
        // A draft without ancestry is tracked only while the bot reported
        // nothing else, so its chain starts at what is in force.
        final chain = r.basis ?? [_hashOf(r.inForce)];
        // Bounded: the acknowledged root and the latest own lists.
        r.basis = [
          chain.first,
          ...chain.skip(chain.length > 32 ? chain.length - 31 : 1),
          current.baseHash,
        ];
      }
      r.signed = payload;
      r.sentAt = _now().millisecondsSinceEpoch;
      r.status = BotDelegationProgress.pending;
      r.reason = null;
      r.detail = null;
      r.superseded = false;
      await _write(id, r);
      _changes.add(id);
      return payload;
    });
    await _sendList(id, signed);
    return snapshot(id);
  }

  Future<void> _sendList(String botId, SignedBotDelegation signed) async {
    // A failed send stays pending; [resend] / [resendPending] repeats the
    // same bytes.
    await _sendToBotDevices(
      botId,
      botDelegationType,
      BotDelegationMessage(signed).encode(),
    );
  }

  /// One message of [type] to every device of the bot, for both callers
  /// (a signed list, a state request).
  ///
  /// A device the server no longer counts as the bot's is handled in one
  /// place:
  /// - [NotIdentityDevice]: the bot removed it from its list and our
  ///   stored copy is behind. It was sent nothing (the sender binds every
  ///   message to the bot's CURRENT devices).
  /// - [SpaceControlUndelivered]: it has no key bundle any more (deleted,
  ///   or it left the bot), so nothing was encrypted and the bound relay
  ///   never got to refuse it.
  /// Both: the bot's list is re-read and the device stops counting as one
  /// that owes an answer ([_markGone]: a device that deleted itself stays
  /// in the bot's signed list, so the re-read alone does not help).
  ///
  /// WHY passes and not one loop (review 4 of 1.6.0): the recipients used
  /// to be read once, before the loop. A re-read that REPLACED a removed
  /// device with a new one left the new device without the revocation in
  /// this call, and it kept acting on the old list until some later
  /// resend. After a pass that re-read the list, the devices the list
  /// names now and that were not tried yet get the same bytes. Bounded: a
  /// list that keeps changing under the loop is left to the resend.
  Future<void> _sendToBotDevices(String botId, String type, String body) async {
    final tried = <String>{};
    for (var pass = 0; pass < 3; pass++) {
      final targets = [
        for (final d in await _botDevices(botId))
          if (tried.add(d)) d,
      ];
      if (targets.isEmpty) return;
      var reread = false;
      for (final d in targets) {
        try {
          await _sender().send(
            deviceId: d,
            toIdentity: botId,
            type: type,
            body: body,
          );
        } on NotIdentityDevice {
          await _refreshBotDevices(botId);
          await _markGone(botId, d);
          reread = true;
        } on SpaceControlUndelivered {
          await _refreshBotDevices(botId);
          await _markGone(botId, d);
          reread = true;
        } catch (_) {
          // Offline or refused for now: the caller's retry path.
        }
      }
      if (!reread) return;
    }
  }

  /// Re-reads the bot's device list after the server said a stored device
  /// is no longer the bot's. Best effort: on a failure the stored list
  /// stays and the status keeps waiting for that device, as before.
  ///
  /// Through [_refreshDevices] in the app: the same queued refresh with
  /// session pinning every other list goes through. Called outside the
  /// processing queue (the sends of the loop enter it one by one).
  Future<void> _refreshBotDevices(String botId) async {
    final id = botId.toLowerCase();
    try {
      final refresh = _refreshDevices;
      if (refresh != null) {
        await refresh(id);
      } else {
        await _directory().refresh(id, ensurePinned: (_) async {});
      }
      _changes.add(id);
    } catch (_) {
      // See above.
    }
  }

  /// Publishes what [change] makes of the tracked list. The base is read
  /// again when another device changed it between the read and the
  /// serialized publish, so a revocation is always applied to the list
  /// that is current, never to a stale copy.
  Future<BotDelegationSnapshot> _change(
    String botId,
    List<BotGrant> Function(List<BotGrant> grants) change,
  ) async {
    for (var attempt = 0; ; attempt++) {
      final s = await snapshot(botId);
      final base = s.trackedList;
      try {
        return await publish(
          botId,
          policy:
              base?.policy ??
              const BotDelegationPolicy(groupMembers: false, publicDm: false),
          grants: change(base?.grants ?? const <BotGrant>[]),
          expectedBase: s.baseHash,
        );
      } on BotDelegationRefused catch (e) {
        if (e.reason != BotDelegationRefusal.staleBase || attempt >= 4) {
          rethrow;
        }
      }
    }
  }

  /// A new version without [grant] (matched by its canonical JSON).
  Future<BotDelegationSnapshot> revoke(String botId, BotGrant grant) {
    final drop = jsonEncode(grant.toJson());
    return _change(
      botId,
      (grants) => [
        for (final g in grants)
          if (jsonEncode(g.toJson()) != drop) g,
      ],
    );
  }

  /// A new version with no grants (the policy switches are kept).
  Future<BotDelegationSnapshot> revokeAll(String botId) =>
      _change(botId, (_) => const []);

  /// The identity signing key arrived on this device (IdentityKeySync):
  /// every known bot is announced as changed, so an open delegation screen
  /// reads its snapshot again and stops being read only. Without this the
  /// screen only heard bot answers and stayed read only until reopened.
  Future<void> signingKeyChanged() async {
    final rows = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.like('$botDelegationKeyPrefix%'))).get();
    if (_changes.isClosed) return;
    for (final row in rows) {
      _changes.add(row.key.substring(botDelegationKeyPrefix.length));
    }
  }

  /// The own list of [id] when it may be sent again, else null.
  ///
  /// WHY the bot is asked first: a resend happens after this device was
  /// away (a failed send, a reconnect, a restart), which is exactly when
  /// another of the user's devices may have published. The local record
  /// cannot know that; only the bot's current list can. So the draft goes
  /// out again only when every bot device answered now and what it holds
  /// is still a list the draft was built on ([_tracked]). No answer (bot
  /// offline): nothing is sent, the next start, reconnect or manual
  /// resend asks again. A draft is never pushed blind.
  Future<SignedBotDelegation?> _resendable(String id) async {
    var r = await _read(id);
    if (r.signed == null || _tracked(r) != r.signed) return null;
    if (!await _ask(id)) return null;
    r = await _read(id);
    final signed = r.signed;
    if (signed == null || _tracked(r) != signed) return null;
    // Every device already holds it: nothing to repair.
    if (r.status == BotDelegationProgress.applied ||
        r.status == BotDelegationProgress.appliedDeliveryPending) {
      return null;
    }
    return signed;
  }

  /// Sends the newest list again: same version, same bytes (idempotent on
  /// the bot; repairs a lost answer). Only after the bot confirmed that it
  /// still holds a list this one was built on, see [_resendable].
  Future<void> resend(String botId) async {
    final id = botId.toLowerCase();
    if (!(await snapshot(id)).canSign) return;
    final signed = await _resendable(id);
    if (signed != null) await _sendList(id, signed);
  }

  /// Resends every list that is still `pending` or `partial` (the automatic
  /// resend of a transient send failure, run at start and reconnect), each
  /// under the rule of [_resendable].
  Future<void> resendPending() async {
    // Any device that can sign resends: the bytes are the same whichever
    // device sends them, and the bot ignores a version it already has.
    if (!await _identityKey.canSign) return;
    final rows = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.like('$botDelegationKeyPrefix%'))).get();
    for (final row in rows) {
      final r = _Record.parse(row.value);
      if (r.signed == null || _tracked(r) != r.signed) continue;
      if (r.status != BotDelegationProgress.pending &&
          r.status != BotDelegationProgress.partial) {
        continue;
      }
      final id = row.key.substring(botDelegationKeyPrefix.length);
      final signed = await _resendable(id);
      if (signed != null) await _sendList(id, signed);
    }
  }

  Future<void> close() => _changes.close();
}

/// Durable hand-off of `bot-delegation-state` from the inbox (same pattern
/// as SpaceControlQueue): written in the inbox transaction, handled after
/// the commit, again at every start; a row is deleted once handled.
class BotDelegationStateQueue {
  BotDelegationStateQueue({required AppDatabase database, this.handler})
    : _db = database;

  final AppDatabase _db;

  /// Null until the device is open; rows wait until then.
  Future<void> Function({
    required String body,
    required String senderDeviceId,
    required String senderIdentityId,
  })?
  handler;

  Future<void>? _draining;
  bool _again = false;

  Future<void> enqueue({
    required String messageId,
    required String body,
    required String senderDeviceId,
    required String senderIdentityId,
  }) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: '$botDelegationQueuePrefix$messageId',
          value: jsonEncode({
            'body': body,
            'device': senderDeviceId.toLowerCase(),
            'identity': senderIdentityId.toLowerCase(),
          }),
        ),
      );

  Future<void> drain() {
    if (_draining != null) {
      _again = true;
      return _draining!;
    }
    final run = _drain().whenComplete(() => _draining = null);
    _draining = run;
    return run;
  }

  Future<void> _drain() async {
    do {
      _again = false;
      final handle = handler;
      if (handle == null) return;
      final rows =
          await (_db.select(_db.backupState)
                ..where((s) => s.key.like('$botDelegationQueuePrefix%'))
                ..orderBy([(s) => OrderingTerm.asc(s.rowId)]))
              .get();
      for (final row in rows) {
        Map? entry;
        try {
          final decoded = jsonDecode(row.value);
          if (decoded is Map) entry = decoded;
        } on FormatException {
          entry = null;
        }
        final body = entry?['body'], device = entry?['device'];
        final identity = entry?['identity'];
        if (body is String && device is String && identity is String) {
          try {
            await handle(
              body: body,
              senderDeviceId: device,
              senderIdentityId: identity,
            );
          } catch (_) {
            continue; // kept for the next drain
          }
        }
        await (_db.delete(
          _db.backupState,
        )..where((s) => s.key.equals(row.key))).go();
      }
    } while (_again);
  }
}

/// The `botDelegations` backup section: every per-bot record as stored.
Future<List<Map<String, Object?>>> botDelegationBackupSection(
  AppDatabase db,
) async => [
  for (final row in await (db.select(
    db.backupState,
  )..where((s) => s.key.like('$botDelegationKeyPrefix%'))).get())
    if (jsonDecode(row.value) case final Map<String, dynamic> record)
      {
        'botId': row.key.substring(botDelegationKeyPrefix.length),
        'record': record,
      },
];

/// Imports a `botDelegations` section leniently: a malformed entry is
/// skipped; an existing record on this device wins (it is newer).
Future<void> importBotDelegations(AppDatabase db, Object? section) async {
  if (section is! List) return;
  final uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  for (final e in section) {
    if (e is! Map) continue;
    final botId = e['botId'], record = e['record'];
    if (botId is! String || !uuid.hasMatch(botId) || record is! Map) continue;
    await db
        .into(db.backupState)
        .insert(
          BackupStateCompanion.insert(
            key: '$botDelegationKeyPrefix$botId',
            value: jsonEncode(_Record.parse(jsonEncode(record)).toJson()),
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }
}
