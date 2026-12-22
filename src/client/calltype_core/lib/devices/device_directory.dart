import 'dart:async';
import 'dart:convert';

import 'package:calltype_protocol/crypto/device_list.dart';
import '../network/api_client.dart';
import '../storage/database.dart';

/// `backup_state` key prefix of a [DeviceListChange] stored with nobody
/// listening (see [DeviceDirectory.journalChanges]). The rest of the key
/// sorts in the order the changes were stored.
const deviceChangeJournalPrefix = 'devicechange:';

/// What changed in an identity's device list (drives the "contact added a
/// device" notice).
class DeviceListChange {
  const DeviceListChange({
    required this.identityId,
    required this.added,
    required this.removed,
    this.firstList = false,
    this.at,
  });

  /// A journal row's value; throws on anything else.
  factory DeviceListChange.fromJson(Map<String, dynamic> json) =>
      DeviceListChange(
        identityId: json['identityId'] as String,
        added: {for (final id in json['added'] as List) id as String},
        removed: {for (final id in json['removed'] as List) id as String},
        firstList: json['firstList'] == true,
        at: DateTime.fromMillisecondsSinceEpoch(json['at'] as int),
      );

  Map<String, dynamic> toJson(DateTime at) => {
    'identityId': identityId,
    'added': added.toList(),
    'removed': removed.toList(),
    'firstList': firstList,
    'at': at.millisecondsSinceEpoch,
  };

  /// When the list was stored, for a change replayed from the journal
  /// (its notice belongs before the messages that followed it). Null for
  /// a live change: now.
  final DateTime? at;
  final String identityId;
  final Set<String> added;
  final Set<String> removed;

  /// True when nothing was stored for this identity before: the first fetch
  /// of a list that may have existed for a long time. Its devices are not
  /// news to the user, so the app shows no "added a device" line for it.
  final bool firstList;
}

/// Where an incoming message belongs.
class InboundRoute {
  const InboundRoute({
    required this.conversationId,
    required this.senderIdentityId,
    required this.own,
  });
  final String conversationId;

  /// What to store in `messages.senderId`: the identity, never a companion's
  /// device id, so "mine vs theirs", delete-for-everyone and reply quotes
  /// keep working without knowing about devices.
  final String senderIdentityId;

  /// True for a copy of a message another of OUR devices sent.
  final bool own;
}

/// This device's view of who owns which device.
///
/// "Identity" is the primary device id: the id contacts, conversations and
/// `messages.senderId` use. Everything here is local and verified; the only
/// network call is [refresh], and what it fetches is checked against a key
/// this device pinned itself before it is stored.
class DeviceDirectory {
  DeviceDirectory({
    required AppDatabase database,
    required ApiClient apiClient,
    required String selfDeviceId,
    required Future<String> Function() selfSigningKey,
    required Future<String> Function() selfIdentityKey,
    this.journalChanges = false,
  }) : _db = database,
       _api = apiClient,
       _selfSigningKey = selfSigningKey,
       _selfIdentityKey = selfIdentityKey,
       // Ids are compared as strings everywhere below and the codec only
       // accepts lowercase, so a differently-cased id would never match.
       selfDeviceId = selfDeviceId.toLowerCase(),
       _selfIdentityId = selfDeviceId.toLowerCase();

  final AppDatabase _db;
  final ApiClient _api;
  final Future<String> Function() _selfSigningKey;

  /// Base64 public X25519 identity key of this device (callers pass
  /// `keyManager.getPublicIdentityKey`).
  final Future<String> Function() _selfIdentityKey;

  /// Serializes [refresh]: two overlapping refreshes (push event plus manual
  /// pull) must not interleave their read-verify-write steps.
  Future<void> _tail = Future.value();

  /// True where nothing listens to [changes] (a push wake without the app,
  /// spec 2026-12-19-background-sync): every change is also written to
  /// `backup_state` IN the transaction that stores the list, and the app
  /// replays it at its next start (DeviceService.replayDeviceChanges).
  ///
  /// WHY (review 4 of 1.8.0): the "contact added a device" line, the
  /// companion wipe and the hand-out of keys to a new own device all hang
  /// on [changes]. A headless run stored the verified list with no
  /// listener; the app then found the list unchanged and never told the
  /// user about the new reader of the conversation.
  final bool journalChanges;
  int _journalSeq = 0;

  final _changes = StreamController<DeviceListChange>.broadcast();

  /// Call inside the transaction that stores the list [change] describes.
  Future<void> _journal(DeviceListChange change) async {
    if (!journalChanges) return;
    if (change.added.isEmpty && change.removed.isEmpty) return;
    final now = DateTime.now();
    final order =
        '${now.microsecondsSinceEpoch.toString().padLeft(20, '0')}-'
        '${(_journalSeq++).toString().padLeft(6, '0')}';
    await _db
        .into(_db.backupState)
        .insert(
          BackupStateCompanion.insert(
            key: '$deviceChangeJournalPrefix$order',
            value: jsonEncode(change.toJson(now)),
          ),
        );
  }

  /// Every change [refresh] stored, whoever asked for it (inbox, outbox
  /// reconcile, a DeviceListChanged hint). The app derives the "contact added
  /// a device" line and the companion wipe from this ONE stream: callers such
  /// as FanoutSender.reconcile refresh internally and do not hand their
  /// changes back.
  Stream<DeviceListChange> get changes => _changes.stream;

  /// The transport address of this device (hub connection, sessions).
  final String selfDeviceId;

  String _selfIdentityId;

  /// "Me" in conversations. Equals [selfDeviceId] unless this device is a
  /// companion. Call [load] once at startup before reading it.
  String get selfIdentityId => _selfIdentityId;

  bool get isCompanion => _selfIdentityId != selfDeviceId;

  /// Foreground owners invalidate identity-bound work before a switch.
  Future<void> Function()? beforeIdentityChange;

  Future<void> load() async {
    final next = await identityOf(selfDeviceId);
    if (next != _selfIdentityId) await beforeIdentityChange?.call();
    _selfIdentityId = next;
  }

  Future<String> identityOf(String deviceId) async {
    deviceId = deviceId.toLowerCase();
    final row = await (_db.select(
      _db.knownDeviceListMembers,
    )..where((m) => m.deviceId.equals(deviceId))).getSingleOrNull();
    return row?.primaryDeviceId ?? deviceId;
  }

  /// The primary first, then its verified companions.
  Future<List<String>> devicesOf(String identityId) async {
    identityId = identityId.toLowerCase();
    final rows = await (_db.select(
      _db.knownDeviceListMembers,
    )..where((m) => m.primaryDeviceId.equals(identityId))).get();
    return [identityId, ...rows.map((r) => r.deviceId)];
  }

  /// Every device a message to [identityIds] must be encrypted for: all
  /// their devices plus our own other devices (so they see what we sent).
  Future<List<String>> fanoutTargets(Iterable<String> identityIds) async {
    final targets = <String>{};
    for (final id in {
      ...identityIds.map((i) => i.toLowerCase()),
      _selfIdentityId,
    }) {
      targets.addAll(await devicesOf(id));
    }
    targets.remove(selfDeviceId);
    return targets.toList();
  }

  /// Fetches the list [deviceId] is in and stores it if, and only if, it
  /// verifies. [deviceId] may be any device id: it is resolved to the identity
  /// it is CURRENTLY attributed to and that identity's list is fetched, so a
  /// removed companion (which the server no longer finds in any list) still
  /// gets its stale attribution replaced. Returns what changed, or null when there is no list or it is
  /// the one already stored.
  ///
  /// [ensurePinned] must make sure the PRIMARY's identity is pinned (start a
  /// session with it). Only called when no pin exists yet: that is the same
  /// trust-on-first-use moment as a first message to a new contact.
  ///
  /// [ensurePinned] must not call [refresh] on this directory: calls are
  /// serialized, so a nested refresh would wait for itself forever.
  ///
  /// A device attributed to identity A moves to B only after A's list was
  /// refreshed without it; that refresh is part of this call
  /// ([_settleFormerOwners]), and `device_claimed_by_other_identity` means
  /// A's current list still names the device or could not be read.
  /// A standalone identity we know (a contact) moves by its own consent
  /// under the keys we pinned for it, see [_isClaimedElsewhere].
  ///
  /// Throws [DeviceListException] when the server serves something that does
  /// not verify. What was stored before stays untouched in that case, and a
  /// missing list never deletes a stored one: otherwise the server could
  /// shrink or wipe a verified list by lying.
  Future<DeviceListChange?> refresh(
    String deviceId, {
    required Future<void> Function(String primaryDeviceId) ensurePinned,
  }) {
    final run = _tail.then((_) => _refresh(deviceId, ensurePinned));
    // The chain survives a failed refresh; the caller still gets the error.
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// The devices of OUR identity (primary first) after a refresh of the own
  /// list that SUCCEEDED just now: the server served the list and it is the
  /// stored one or verified as its successor. Throws when the fetch fails,
  /// the list does not verify, or the server has no list although a
  /// verified one is stored here (it cannot be confirmed, and a missing
  /// list never shrinks a stored one).
  ///
  /// WHY next to [devicesOf]: the stored list is a snapshot. A caller that
  /// hands out secrets to "our own devices" (space keys) must not trust a
  /// snapshot whose refresh is still pending or failed: a companion the
  /// primary revoked meanwhile would still be in it.
  ///
  /// Same [ensurePinned] contract and serialization as [refresh].
  Future<List<String>> refreshOwnDevices({
    required Future<void> Function(String primaryDeviceId) ensurePinned,
  }) {
    final run = _tail.then((_) async {
      await _refresh(selfDeviceId, ensurePinned, requireList: true);
      // Read after the refresh: it may have moved us to another identity
      // (linked) or back to our own (removed).
      return devicesOf(_selfIdentityId);
    });
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<DeviceListChange?> _refresh(
    String deviceId,
    Future<void> Function(String primaryDeviceId) ensurePinned, {
    bool requireList = false,
  }) async {
    deviceId = deviceId.toLowerCase();
    // A removed companion is in no list any more, so the server answers 404 for
    // its own id and a missing list never deletes a stored one: the device
    // would stay attributed to its old owner forever. Asking for the stored
    // owner's list instead returns the newer list without it.
    final fetchId = await identityOf(deviceId);
    final raw = await _api.getDeviceList(fetchId);
    if (raw == null) {
      // Nothing stored and nothing served is a plain single-device
      // identity. A stored list the server no longer shows is unconfirmed.
      if (requireList && (await devicesOf(fetchId)).length > 1) {
        throw const DeviceListException('list_missing');
      }
      return null;
    }
    final served = (raw['primaryDeviceId'] as String).toLowerCase();
    if (served != fetchId && deviceId != fetchId) {
      // We asked for the identity a COMPANION is attributed to and got
      // another identity's list: that primary has become a companion
      // itself. The list it signed last decides what became of the device
      // we asked about.
      //
      // WHY (review 15 of 1.5.0): for THIS device as the companion, the
      // served list is "unrelated" (it does not name us), so a companion
      // that was offline while its primary removed it and then joined
      // another identity never applied its removal. It kept its companion
      // state, and with it the identity signing key (C2) and space keys.
      final change = await _applyOwnListOf(fetchId, ensurePinned);
      if (await identityOf(deviceId) != fetchId) return change;
    }
    return _apply(raw, deviceId, fetchId, ensurePinned);
  }

  /// Fetches the list [identity] signed itself (`?own=true`) and applies it
  /// through the normal path of [_apply]: verified under the pinned key,
  /// newer than the stored one, with the change event (and so the wipe of
  /// this device when it is no longer listed). Returns null when nothing
  /// was applied.
  ///
  /// Never an error of its own (old server, offline, a lie): the stored
  /// list stays and the caller goes on as if nothing had been asked.
  Future<DeviceListChange?> _applyOwnListOf(
    String identity,
    Future<void> Function(String primaryDeviceId) ensurePinned,
  ) async {
    try {
      final raw = await _api.getOwnSignedDeviceList(identity);
      if (raw == null ||
          (raw['primaryDeviceId'] as String).toLowerCase() != identity) {
        return null;
      }
      return await _apply(raw, identity, identity, ensurePinned);
    } catch (_) {
      return null;
    }
  }

  /// Verifies the served list [raw] and stores it. [deviceId] is the device
  /// the caller asked about, [fetchId] the identity it was resolved to.
  Future<DeviceListChange?> _apply(
    Map<String, dynamic> raw,
    String deviceId,
    String fetchId,
    Future<void> Function(String primaryDeviceId) ensurePinned,
  ) async {
    final primary = (raw['primaryDeviceId'] as String).toLowerCase();
    final signed = SignedDeviceList(
      raw['payload'] as String,
      raw['signature'] as String,
    );
    final stored = await (_db.select(
      _db.knownDeviceLists,
    )..where((l) => l.primaryDeviceId.equals(primary))).getSingleOrNull();
    if (stored != null &&
        stored.payload == signed.payload &&
        stored.signature == signed.signature) {
      return null;
    }
    final list = await verifyDeviceList(
      signed: signed,
      primarySigningKey: await _signingKeyOf(primary, ensurePinned),
      expectedPrimaryDeviceId: primary,
      minVersion: (stored?.version ?? 0) + 1,
    );
    final before = (await devicesOf(primary)).toSet()..remove(primary);
    final after = list.devices.map((d) => d.deviceId).toSet();
    // Being listed makes THIS device a companion, so the list must carry our
    // real keys. The entry's own consent signature proves nothing about us:
    // the attacker chooses the key it was made with. Only our keys can.
    for (final entry in list.devices) {
      if (entry.deviceId != selfDeviceId) continue;
      if (entry.identityKey != await _selfIdentityKey() ||
          entry.signingKey != await _selfSigningKey()) {
        throw const DeviceListException('self_not_consented');
      }
    }
    // The server answers "the list of X" from its own records, so it can hand
    // back any validly signed list (e.g. an attacker's). Only a list that
    // actually concerns the device we asked about (or the identity it was
    // resolved to) may change our view.
    if (primary != deviceId && primary != fetchId && !after.contains(deviceId)) {
      throw const DeviceListException('unrelated_list');
    }
    await _settleFormerOwners(list, primary, ensurePinned);
    final pinnedNow = await _pinKnownStandalones(list, primary, ensurePinned);
    await _settleFormerPrimaries(list, primary, ensurePinned);
    final change = DeviceListChange(
      identityId: primary,
      added: after.difference(before),
      removed: before.difference(after),
      // `stored` is safe to use here: refreshes are serialized, and the
      // transaction below re-checks that nothing newer arrived meanwhile.
      firstList: stored == null,
    );
    await _db.transaction(() async {
      final current = await (_db.select(
        _db.knownDeviceLists,
      )..where((l) => l.primaryDeviceId.equals(primary))).getSingleOrNull();
      if (current != null && current.version >= list.version) {
        throw const DeviceListException('rollback');
      }
      // Attribution to another identity must never be forced by a list that
      // other identity did not sign. A device may move between identities
      // only after its old owner's list was refreshed without it.
      for (final entry in list.devices) {
        if (await _isClaimedElsewhere(entry, primary)) {
          throw const DeviceListException('device_claimed_by_other_identity');
        }
      }
      // Same check as assertListedKeys, moved to write time: a list must never
      // claim a device whose real keys we already pinned (e.g. Bob messaged us
      // first and a hostile list now names him with the attacker's keys).
      // Stored once, such a list would attribute him to the attacker for good.
      for (final entry in list.devices) {
        final pinned = await _pinOf(entry.deviceId);
        if (pinned != null &&
            pinned != '${entry.identityKey}|${entry.signingKey}') {
          throw const DeviceListException('listed_keys_mismatch');
        }
      }
      await _db
          .into(_db.knownDeviceLists)
          .insertOnConflictUpdate(
            KnownDeviceListsCompanion.insert(
              primaryDeviceId: primary,
              version: list.version,
              payload: signed.payload,
              signature: signed.signature,
            ),
          );
      await (_db.delete(
        _db.knownDeviceListMembers,
      )..where((m) => m.primaryDeviceId.equals(primary))).go();
      for (final device in list.devices) {
        await _db
            .into(_db.knownDeviceListMembers)
            .insert(
              KnownDeviceListMembersCompanion.insert(
                deviceId: device.deviceId,
                primaryDeviceId: primary,
              ),
            );
      }
      await _retireSessionsOf(after.difference(before).difference(pinnedNow));
      await _journal(change);
    });
    // Our own membership may just have changed (linked or removed).
    if (before.contains(selfDeviceId) || after.contains(selfDeviceId)) {
      await load();
    }
    _changes.add(change);
    return change;
  }

  /// Forgets which session we SEND on for every device in [added]: a
  /// session we hold with a device at the moment a list first attributes
  /// it to an identity was made before we knew it there. The next message
  /// to it starts a new handshake. Runs in the transaction that stores the list, so nothing
  /// is encrypted for the device under its new identity before this.
  ///
  /// WHY (review 14 of 1.5.0): a used device is emptied before it is
  /// linked ("disconnect and link") and its sessions go with that, while
  /// everybody who talked to it keeps theirs. A sender picks the active
  /// session by the lowest session id, so a new session the device opens
  /// does not replace the dead one either: whatever was encrypted for it
  /// under the old session was lost on arrival. The phone that links it
  /// sent the identity signing key (C2) and the space keys exactly that
  /// way and recorded them as served.
  ///
  /// WHY only the active row and not the `<device>:<sid>` archives: the
  /// list does not say whether the device was emptied (a companion that
  /// was removed and is linked again keeps its sessions), and a session
  /// the device opened a moment ago may already be among them. Receiving
  /// goes by the session id in the envelope, so with the archives kept
  /// every order works: its old and its new sessions still decrypt here,
  /// and both sides settle on the lowest id of the sessions both hold. A
  /// dead archive is never chosen again (only a session that was just
  /// used can become the active one). Cost: one extra handshake.
  ///
  /// WHY every added device, whether we "know" it or not (review 16 of
  /// 1.5.0; until then only a contact or a device with a stored list): a
  /// session needs neither. A former group peer has one with a device it
  /// never saved as a contact, and it kept encrypting group copies for
  /// the emptied device on it. Nothing stored here tells such a session
  /// from a young one, so none is trusted.
  ///
  /// WHY that costs almost nothing: the inbox reads the list of an
  /// unknown sender BEFORE it decrypts its first message, and a sender
  /// starts its session after the refresh that named the device, so a
  /// companion met the usual way has no session yet when its list is
  /// stored. Left is a companion whose list could not be verified at its
  /// first message (one extra handshake when it finally is), and the
  /// session [_pinKnownStandalones] started a moment ago, which the
  /// caller leaves out.
  Future<void> _retireSessionsOf(Set<String> added) async {
    for (final device in added) {
      if (device == selfDeviceId) continue;
      await (_db.delete(
        _db.signalSessions,
      )..where((s) => s.address.equals(device))).go();
    }
  }

  /// Before a list that names a device we hold as a COMPANION OF ANOTHER
  /// identity is judged: reads that identity's current list through the
  /// normal path ([_apply]: verified under its pinned key, newer than the
  /// stored one, with the change event). When it signed the device out,
  /// the stale row is gone and the transaction judges the new list on its
  /// own merits.
  ///
  /// WHY (review 16 of 1.5.0): "a device moves only after its old owner's
  /// list was refreshed without it" was left to the caller, and no caller
  /// did it. A primary that had learned device D as a companion of A
  /// refused its OWN new list for good once A removed D and D was linked
  /// here: the server had accepted the link, and this primary could
  /// neither see the device nor send it the identity signing key and the
  /// space keys. The same for any peer that still held A's old list.
  ///
  /// WHY this does not weaken the refusal: only a list A signed, newer
  /// than the stored one, can remove the row. Nothing served, an old
  /// list, a list that still names the device or one that does not verify
  /// leave it, and the transaction refuses as before.
  ///
  /// An owner that became a companion itself is answered with its new
  /// identity's list; the list it signed last is asked for then
  /// ([_applyOwnListOf], a 1.5.0 server).
  ///
  /// [_settlingOwners] stops two stale lists that name each other's
  /// devices from asking for each other without end.
  ///
  /// Never an error of its own (offline, 429, a lie): see above.
  Future<void> _settleFormerOwners(
    DeviceList list,
    String primary,
    Future<void> Function(String primaryDeviceId) ensurePinned,
  ) async {
    for (final entry in list.devices) {
      final member = await (_db.select(
        _db.knownDeviceListMembers,
      )..where((m) => m.deviceId.equals(entry.deviceId))).getSingleOrNull();
      if (member == null || member.primaryDeviceId == primary) continue;
      final owner = member.primaryDeviceId;
      if (!_settlingOwners.add(owner)) continue;
      try {
        final raw = await _api.getDeviceList(owner);
        if (raw != null &&
            (raw['primaryDeviceId'] as String).toLowerCase() == owner) {
          await _apply(raw, owner, owner, ensurePinned);
        } else {
          await _applyOwnListOf(owner, ensurePinned);
        }
      } catch (_) {
        // The stored attribution stays; see the method comment.
      } finally {
        _settlingOwners.remove(owner);
      }
    }
  }

  final _settlingOwners = <String>{};

  /// Before a list that names a device we know as a PRIMARY WITH
  /// COMPANIONS is judged: asks the server for the list that device signed
  /// last ([ApiClient.getOwnSignedDeviceList]) and stores it when it is a
  /// verified, newer and EMPTY list. The stale companion rows are gone
  /// then, and [_isClaimedElsewhere] sees a standalone identity whose move
  /// it can check.
  ///
  /// WHY (review 14 of 1.5.0): a primary that removed its companions and
  /// was then linked to another identity is answered with THAT identity's
  /// list by the ordinary request, so a peer that missed the removal could
  /// never learn it and refused the new list for good.
  ///
  /// WHY this does not weaken the refusal: the list is verified like any
  /// refresh of that primary (its pinned signing key, a version above the
  /// stored one), so only the device itself can have said "I have no
  /// companions". A list that still has companions is not applied here,
  /// Without a pin there is nothing to verify against and nothing is asked.
  ///
  /// A former primary that has THIS device in its stored list goes through
  /// [_applyOwnListOf] instead (review 15 of 1.5.0): whatever newer list it
  /// signed is applied by the normal path, which wipes this device when the
  /// list no longer names it. Skipping it here left a removed companion
  /// linked for good.
  ///
  /// Never an error of its own (old server, offline, a lie): the stored
  /// rows stay and the transaction refuses the list as before.
  Future<void> _settleFormerPrimaries(
    DeviceList list,
    String primary,
    Future<void> Function(String primaryDeviceId) ensurePinned,
  ) async {
    for (final entry in list.devices) {
      final device = entry.deviceId;
      if (device == selfDeviceId || device == primary) continue;
      final before = {
        for (final m in await (_db.select(
          _db.knownDeviceListMembers,
        )..where((m) => m.primaryDeviceId.equals(device))).get())
          m.deviceId,
      };
      if (before.isEmpty) continue;
      if (before.contains(selfDeviceId)) {
        await _applyOwnListOf(device, ensurePinned);
        continue;
      }
      final pinned = await _pinOf(device);
      if (pinned == null) continue;
      try {
        final raw = await _api.getOwnSignedDeviceList(device);
        if (raw == null ||
            (raw['primaryDeviceId'] as String).toLowerCase() != device) {
          continue;
        }
        final signed = SignedDeviceList(
          raw['payload'] as String,
          raw['signature'] as String,
        );
        final stored = await (_db.select(
          _db.knownDeviceLists,
        )..where((l) => l.primaryDeviceId.equals(device))).getSingleOrNull();
        final own = await verifyDeviceList(
          signed: signed,
          primarySigningKey: pinned.split('|')[1],
          expectedPrimaryDeviceId: device,
          minVersion: (stored?.version ?? 0) + 1,
        );
        if (own.devices.isNotEmpty) continue;
        final emptied = DeviceListChange(
          identityId: device,
          added: const {},
          removed: before,
          firstList: false,
        );
        final applied = await _db.transaction(() async {
          final current = await (_db.select(
            _db.knownDeviceLists,
          )..where((l) => l.primaryDeviceId.equals(device))).getSingleOrNull();
          if (current != null && current.version >= own.version) return false;
          await _db
              .into(_db.knownDeviceLists)
              .insertOnConflictUpdate(
                KnownDeviceListsCompanion.insert(
                  primaryDeviceId: device,
                  version: own.version,
                  payload: signed.payload,
                  signature: signed.signature,
                ),
              );
          await (_db.delete(
            _db.knownDeviceListMembers,
          )..where((m) => m.primaryDeviceId.equals(device))).go();
          await _journal(emptied);
          return true;
        });
        if (applied) _changes.add(emptied);
      } catch (_) {
        // Anything the server can cause (no such list, a malformed or
        // unverifiable answer, no network) leaves the stored list as it
        // is; see the method comment.
        continue;
      }
    }
  }

  /// True when the device of [entry] already belongs to an identity other
  /// than [primary] and this list does not prove that it moved: it is a
  /// companion of someone else, a primary with companions of its own, our
  /// own identity (when we are a companion), or a standalone identity we
  /// know (a contact, a stored empty list) whose keys we cannot match.
  ///
  /// The one move a list may make by itself (review 10 of 1.5.0): a
  /// STANDALONE identity we know becomes a companion, when the entry
  /// carries exactly the keys we pinned for that device.
  ///
  /// WHY that is a proof and not the "silent move" this check exists to
  /// stop: the entry's consent is a signature over (primary, device) that
  /// [verifyDeviceList] checked against the entry's signing key. With the
  /// entry's keys equal to our pin, that key is the one the device itself
  /// showed us in its own sessions, so the device's holder agreed to join
  /// exactly this primary; the list's author cannot make that signature.
  /// Without a pin the consent proves nothing (the author picks the key),
  /// so an unpinned contact stays refused. [_pinKnownStandalones] takes
  /// the missing pin first, the way a first message would.
  ///
  /// WHY it is needed: a device that was used on its own (it has contacts
  /// and group rows) can be linked after its user emptied it. The server
  /// then lists its groups under the new identity and the hub requires
  /// every device of that identity, the former standalone device among
  /// them. A group peer that had it as a contact refused the list for
  /// good, could never verify the required device, and no message of that
  /// peer reached the group any more (`server_requires_unverified_device`).
  ///
  /// Still refused: a device listed by ANOTHER identity (that owner's
  /// newer list must drop it first), and a primary that has companions in
  /// its stored list (they would be left attributed to a companion;
  /// [_settleFormerPrimaries] first fetches the final list it signed).
  Future<bool> _isClaimedElsewhere(DeviceListEntry entry, String primary) async {
    final device = entry.deviceId;
    if (device == primary) return true;
    final member = await (_db.select(
      _db.knownDeviceListMembers,
    )..where((m) => m.deviceId.equals(device))).getSingleOrNull();
    if (member != null && member.primaryDeviceId != primary) return true;
    if (isCompanion && device == _selfIdentityId) return true;
    final companions =
        await (_db.select(_db.knownDeviceListMembers)
              ..where((m) => m.primaryDeviceId.equals(device))
              ..limit(1))
            .get();
    if (companions.isNotEmpty) return true;
    // THIS device, asked to join [primary] (1.6.0, V2a). WHY it needs no
    // pin of itself: a device that once had companions keeps its own
    // stored list (now empty, the rollback floor), so the rule below asked
    // for a pinned session with ITSELF, which never exists, and a former
    // primary could not become a companion although the server had
    // accepted the link. For itself the proof is stronger than a pin and
    // was made by the caller: the entry carries this device's real
    // identity and signing keys, and the consent signature in it verified
    // against that signing key. The two refusals above still hold for it
    // (listed by another identity, own list still has companions).
    if (device == selfDeviceId) return false;
    final list = await (_db.select(
      _db.knownDeviceLists,
    )..where((l) => l.primaryDeviceId.equals(device))).getSingleOrNull();
    final contact = await (_db.select(
      _db.contacts,
    )..where((c) => c.deviceId.equals(device))).getSingleOrNull();
    if (list == null && contact == null) return false;
    final pinned = await _pinOf(device);
    return pinned == null ||
        pinned != '${entry.identityKey}|${entry.signingKey}';
  }

  /// Takes the missing pin of every listed device that we know as a
  /// STANDALONE identity (a contact, a stored empty list) but never had a
  /// session with, through the normal session start ([ensurePinned], the
  /// same callback that pins a primary). Runs before the write transaction
  /// (it is network work); the transaction then compares the pin with the
  /// entry, see [_isClaimedElsewhere].
  ///
  /// WHY (review 11 of 1.5.0): adding a contact stores no keys until the
  /// first handshake. When such a contact was linked to another identity
  /// before we ever wrote to it, the transition could not be verified, the
  /// list was refused for good and every group send that requires the
  /// device failed.
  ///
  /// WHY this is not weaker than the pin rule: the pin comes from the key
  /// bundle the server serves for that device id, exactly the trust a
  /// first message to the contact has always had. A list whose author
  /// wrote other keys into the entry still fails against it. Only a server
  /// that works together with the author can pass, and that server could
  /// hand us wrong keys for a never-messaged contact anyway.
  ///
  /// A failure here (no bundle, network) is not an error of its own: the
  /// device stays unpinned and the transaction refuses the list as before.
  ///
  /// Returns the devices whose session was started here: it is seconds
  /// old, so [_retireSessionsOf] leaves it in use.
  Future<Set<String>> _pinKnownStandalones(
    DeviceList list,
    String primary,
    Future<void> Function(String) ensurePinned,
  ) async {
    final started = <String>{};
    for (final entry in list.devices) {
      final device = entry.deviceId;
      if (device == selfDeviceId || device == primary) continue;
      if (await _pinOf(device) != null) continue;
      // A companion we already hold in a list is not a standalone
      // identity: under this primary it is pinned at its session start,
      // under another one the list is refused whatever the pin says.
      final member = await (_db.select(
        _db.knownDeviceListMembers,
      )..where((m) => m.deviceId.equals(device))).getSingleOrNull();
      if (member != null) continue;
      final own = await (_db.select(
        _db.knownDeviceLists,
      )..where((l) => l.primaryDeviceId.equals(device))).getSingleOrNull();
      final contact = await (_db.select(
        _db.contacts,
      )..where((c) => c.deviceId.equals(device))).getSingleOrNull();
      if (own == null && contact == null) continue;
      try {
        await ensurePinned(device);
        started.add(device);
      } catch (_) {
        // Left unpinned: refused by the transaction.
      }
    }
    return started;
  }

  /// Decides the conversation and the stored sender for an incoming message.
  /// [to] comes from INSIDE the decrypted payload and is honoured only for
  /// copies sent by our own devices; a peer cannot steer a message into
  /// another conversation with it.
  ///
  /// Callers must [refresh] the sender first: a companion whose list was never
  /// fetched is treated as its own identity.
  Future<InboundRoute> routeInbound({
    required String senderDeviceId,
    String? groupId,
    String? to,
  }) async {
    final sender = await identityOf(senderDeviceId);
    final own = sender == _selfIdentityId;
    if (own && groupId == null && to == null) {
      throw const DeviceListException('own_copy_without_to');
    }
    return InboundRoute(
      conversationId: groupId ?? (own ? to! : sender),
      senderIdentityId: sender,
      own: own,
    );
  }

  /// `<identityKey>|<signingKey>` that the signed list holds for the listed
  /// companion [deviceId], in the format of the pin; null when the device is
  /// not a listed companion (a primary is pinned directly, on first contact).
  /// Lets a caller check a key bundle BEFORE pinning it: a pin cannot be
  /// taken back, see [assertListedKeys].
  Future<String?> expectedKeysOf(String deviceId) async {
    deviceId = deviceId.toLowerCase();
    final identity = await identityOf(deviceId);
    if (identity == deviceId) return null;
    final stored = await (_db.select(
      _db.knownDeviceLists,
    )..where((l) => l.primaryDeviceId.equals(identity))).getSingleOrNull();
    if (stored == null) return null;
    for (final d in parseDeviceListPayload(stored.payload).devices) {
      if (d.deviceId == deviceId) return '${d.identityKey}|${d.signingKey}';
    }
    return null;
  }

  /// Throws when the keys this device pinned for a companion (at session
  /// start) are not the keys its primary signed into the list. Catches a
  /// server that swaps a companion's key bundle, and a signer who lists a
  /// stranger's device id with a key pair of her own (consent only proves
  /// that the key written in the entry agreed).
  ///
  /// Call it only after a session with [deviceId] exists: both session paths
  /// pin (initiateSession, and decryptMessage for a pre-key message). No pin
  /// means nothing ties the entry to the device, so it fails closed.
  Future<void> assertListedKeys(String deviceId) async {
    deviceId = deviceId.toLowerCase();
    final identity = await identityOf(deviceId);
    if (identity == deviceId) return; // a primary: pinned directly, not listed
    final pinned = await _pinOf(deviceId);
    if (pinned == null) {
      throw const DeviceListException('listed_device_not_pinned');
    }
    final stored = await (_db.select(
      _db.knownDeviceLists,
    )..where((l) => l.primaryDeviceId.equals(identity))).getSingleOrNull();
    if (stored == null) {
      throw const DeviceListException('listed_device_unknown');
    }
    final entry = parseDeviceListPayload(stored.payload).devices.firstWhere(
      (d) => d.deviceId == deviceId,
      orElse: () => throw const DeviceListException('listed_device_unknown'),
    );
    if (pinned != '${entry.identityKey}|${entry.signingKey}') {
      throw const DeviceListException('listed_keys_mismatch');
    }
  }

  Future<String?> _pinOf(String deviceId) async => (await (_db.select(
    _db.backupState,
  )..where((r) => r.key.equals('peer_identity:$deviceId'))).getSingleOrNull())
      ?.value;

  Future<String> _signingKeyOf(
    String primary,
    Future<void> Function(String) ensurePinned,
  ) async {
    if (primary == selfDeviceId) return _selfSigningKey();
    var pinned = await _pinOf(primary);
    if (pinned == null) {
      await ensurePinned(primary);
      pinned = await _pinOf(primary);
    }
    if (pinned == null) throw const DeviceListException('primary_not_pinned');
    // Stored by SessionManager as "<identityKey>|<signingKey>".
    return pinned.split('|')[1];
  }
}
