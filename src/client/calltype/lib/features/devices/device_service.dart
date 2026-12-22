import 'dart:async';
import 'dart:convert';
import '../profile/profile_store.dart';

import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/identity_key_sync.dart'
    show IdentitySigningKey, identityKeyServedPrefix;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/network/api_client.dart';
import '../../core/network/signalr_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import '../chat/mention_store.dart' show mentionKeyPrefix;
import '../threads/thread_store.dart' show draftMentionsKeyPrefix;
import '../chat/message_inbox_service.dart' show MessageProcessingQueue;
import '../bots/bot_delegation_service.dart'
    show botDelegationKeyPrefix, botDelegationQueuePrefix;
import '../groups/group_topic_store.dart' show groupTopicKeyPrefix;
import '../spaces/space_backup.dart' show deleteSpaceRows;
import '../spaces/space_control_queue.dart' show spaceControlKeyPrefix;

/// What a companion knows about its own link (shown on the chat list).
enum CompanionStatus {
  /// Not a companion, or a companion whose list verified.
  ok,

  /// The list this companion is in is missing or does not verify. Nothing is
  /// deleted: otherwise the server could force a wipe by lying (spec Part A,
  /// "Removing a device").
  cannotVerify,

  /// A verified, newer list no longer contains this device; its chats were
  /// deleted.
  removed,
}

/// BackupState key: the handle of the primary this device is linked to.
/// The hub's LinkOffer carries it; it is shown on the companion and used for
/// its "My identity" invite.
const linkedPrimaryHandleKey = 'linked_primary_handle';

/// BackupState key: the primary this device is a companion of. Written when a
/// verified list adds us, deleted inside the wipe transaction. It survives a
/// crash between "the removal was stored" and "the wipe ran": [open] finishes
/// the wipe when the marker is still there but the stored list no longer
/// contains us. Without it nothing would ever re-trigger the wipe, because
/// the removal is already stored and a refresh reports no change.
const companionOfKey = 'companion_of';

/// BackupState key: the copy of a former identity's signing key may still
/// be in the secret store. Written INSIDE the transaction of a wipe (or of
/// the reset before linking), deleted only after the secret store confirmed
/// the deletion.
///
/// WHY a marker of its own (review 10): the secret store is outside the
/// database transaction. The wipe deletes [companionOfKey] in it, so after
/// a crash, or a secret store that failed, between the two steps nothing
/// was left to say "the key of the identity this device left is still
/// here", and no later start cleaned it up. [companionOfKey] itself cannot
/// stay for that: at the next start it would run the whole wipe again and
/// delete what the user created since.
const identitySeedClearPendingKey = 'identity_seed_clear';

/// BackupState key: JSON list of our companions the server claims no longer
/// exist, waiting for the user's decision (see [DeviceService.reportVanishedCompanions]).
const vanishedCompanionsKey = 'vanished_companions';

/// backup_state key: the headers (id and title, nothing else) of the
/// ordinary groups this device was in when "disconnect and link" emptied
/// it, as a JSON list. Written by [DeviceService.resetForLinking], read and
/// removed by [DeviceService.restoreLinkStash].
///
/// WHY (review 13): the reset deletes every conversation, but the device
/// stays a MEMBER of its groups on the server, and the link moves those
/// rows to the identity it joins. Two things then had no local handle:
/// - a link the server refuses because of one of these groups
///   (`companion_last_admin`, `business_conversation_required`,
///   `group_device_limit`) tells the user to leave that group or appoint
///   an admin, on a device that no longer listed it;
/// - after a link that passed, a group nobody writes to stayed invisible
///   on every device of the identity (a device learns a group from its
///   first message, and there is no group list on the server: names are
///   end-to-end).
/// The headers come back when the link is applied or given up. Messages
/// are not kept: deleting them is what the user confirmed. Not a business
/// group (its row stays with the enrolled device and is never moved) and
/// not a channel (a device with spaces cannot be linked). Not exported by
/// backups.
const linkStashKey = 'link_stash:groups';

/// A change of this identity's own device list that contact sync acts on
/// (spec 2026-11-08-contact-sync).
enum OwnLinkEvent {
  /// This primary's verified list gained at least one companion.
  companionsAdded,

  /// This device just became a companion.
  becameCompanion,
}

/// Why [DeviceService.resetForLinking] refuses.
enum LinkResetRefusal {
  /// This device is a companion, or a primary that has companions.
  linkedDevices,

  /// This device is a member of a space on its own (review 14 of 1.5.0).
  spaces,
}

/// [DeviceService.resetForLinking] refused, see [reason]. Nothing was
/// deleted.
class LinkResetRefused implements Exception {
  const LinkResetRefused([this.reason = LinkResetRefusal.linkedDevices]);
  final LinkResetRefusal reason;
}

/// App-wide owner of this device's multi-device state (spec Part A).
///
/// Built before onboarding (the inbox needs a reference at startup) and
/// [open]ed once the device has an id. Every list refresh it starts runs in
/// [MessageProcessingQueue]: a refresh may create a session (ratchet state),
/// and the inbox and the outbox refresh through the same queue.
class DeviceService extends ChangeNotifier {
  DeviceService({
    required AppDatabase database,
    required ApiClient apiClient,
    required KeyManager keyManager,
    required SessionManager sessionManager,
    required SignalRClient signalRClient,
  }) : _db = database,
       _api = apiClient,
       _keys = keyManager,
       _sessions = sessionManager,
       _signalR = signalRClient;

  final AppDatabase _db;
  final ApiClient _api;
  final KeyManager _keys;
  final SessionManager _sessions;
  final SignalRClient _signalR;
  static const _uuid = Uuid();

  Future<void> Function()? beforeIdentityChange;
  DeviceDirectory? _directory;
  StreamSubscription<DeviceListChange>? _changes;
  StreamSubscription<Map<String, dynamic>>? _hints;
  CompanionStatus _status = CompanionStatus.ok;
  Future<void> _changeTail = Future.value();
  String? _pendingPrimary;
  bool _disposed = false;
  Set<String> _vanished = {};
  final _ownLinks = StreamController<OwnLinkEvent>.broadcast();

  /// See [OwnLinkEvent].
  Stream<OwnLinkEvent> get ownLinkEvents => _ownLinks.stream;

  bool get isOpen => _directory != null;

  DeviceDirectory get directory =>
      _directory ?? (throw StateError('This device is not registered yet.'));

  bool get isCompanion => _directory?.isCompanion ?? false;

  CompanionStatus get status => _status;

  /// Loads the verified lists for [deviceId]. Routing reads
  /// `selfIdentityId`, so this must finish before the hub delivers the first
  /// message (constraint 8).
  Future<void> open(String deviceId) async {
    if (_directory != null) return;
    final directory = DeviceDirectory(
      database: _db,
      apiClient: _api,
      selfDeviceId: deviceId,
      selfSigningKey: () async =>
          (await _keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: _keys.getPublicIdentityKey,
    );
    await directory.load();
    directory.beforeIdentityChange = () async {
      // A native staging failure must never prevent verified revocation.
      // Foreground shares stay closed and retry cleanup before rebinding.
      try {
        await beforeIdentityChange?.call();
      } on Object {
        // The stored foreground owner still prevents draft reassignment.
      }
    };
    _directory = directory;
    // Before anything else can read the key, and before the interrupted
    // wipe below (seed first, see [_wipe]).
    await _reconcileIdentityKey(directory);
    await _finishInterruptedWipe(directory);
    final saved = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(vanishedCompanionsKey))).getSingleOrNull();
    if (saved != null) {
      _vanished = {
        for (final id in jsonDecode(saved.value) as List) id as String,
      };
    }
    // One change at a time, in order (1.6.0). WHY: each change used to run
    // as its own unawaited future. A removal followed quickly by a new
    // link of this device could interleave: the wipe of the first ended
    // with "removed" on a device that was linked again. Chained, a
    // removal is fully applied before the link that follows it is handled.
    _changes = directory.changes.listen((change) {
      _changeTail = _changeTail
          .then((_) => _onChange(change))
          .catchError((Object _) {});
    });
    _hints = _signalR.onDeviceListChanged.listen((event) {
      final primary = (event['primaryDeviceId'] as String?)?.toLowerCase();
      // The event is only a hint to refetch and verify. Only our own
      // identity, or the primary we just consented to join, is worth a fetch:
      // anything else would let the server make us pin and store arbitrary
      // identities.
      if (primary == null ||
          (primary != directory.selfIdentityId && primary != _pendingPrimary)) {
        return;
      }
      unawaited(checkOwnList(primary));
    });
    _notify();
  }

  /// The new device consented to join [primaryDeviceId]; its next list hint
  /// is the one that makes this device a companion.
  void expectLink(String primaryDeviceId) =>
      _pendingPrimary = primaryDeviceId.toLowerCase();

  /// The user gave up waiting: hints from that primary are ignored again.
  void cancelExpectedLink() => _pendingPrimary = null;

  /// Whether this device consented to join [identityId] and the list that
  /// makes it a companion has not been applied yet. The identity key sync
  /// keeps a key from that identity until then (IdentityKeySync).
  bool expectsLinkTo(String identityId) =>
      _pendingPrimary != null && _pendingPrimary == identityId.toLowerCase();

  /// Puts back the group headers [resetForLinking] set aside (see
  /// [linkStashKey]) and removes the stash. Called when the link was
  /// applied (the identity is a member of these groups now, and
  /// ContactSyncService tells the other own devices) and when the user
  /// gives up linking (the device is still a member itself, and can leave
  /// a group or appoint an admin before it tries again). A header that
  /// exists is left alone. Returns how many were inserted.
  Future<int> restoreLinkStash() => MessageProcessingQueue.forDatabase(_db).run(
    () => _db.transaction(() async {
      final row = await (_db.select(
        _db.backupState,
      )..where((s) => s.key.equals(linkStashKey))).getSingleOrNull();
      if (row == null) return 0;
      var inserted = 0;
      for (final (id, title) in _decodeLinkStash(row.value)) {
        inserted += await _db
            .into(_db.conversations)
            .insert(
              ConversationsCompanion.insert(
                id: id,
                type: 'group',
                title: Value(title),
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.equals(linkStashKey))).go();
      return inserted;
    }),
  );

  /// Bad rows are skipped: a damaged stash must not block the link.
  static List<(String, String?)> _decodeLinkStash(String value) {
    Object? decoded;
    try {
      decoded = jsonDecode(value);
    } on FormatException {
      return const [];
    }
    if (decoded is! List) return const [];
    return [
      for (final e in decoded)
        if (e is Map && e['id'] is String && (e['title'] is String?))
          (e['id'] as String, e['title'] as String?),
    ];
  }

  /// Inside the reset's transaction, before the conversations go. An
  /// earlier stash is kept (a second reset of the still empty device, or
  /// one after a group arrived again, must not lose the first one).
  Future<void> _stashGroupsForLink() async {
    final old = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(linkStashKey))).getSingleOrNull();
    final groups = {
      if (old != null)
        for (final (id, title) in _decodeLinkStash(old.value)) id: title,
      for (final c
          in await (_db.select(_db.conversations)..where(
                (c) =>
                    c.type.equals('group') &
                    c.spaceId.isNull() &
                    c.organizationId.isNull(),
              ))
              .get())
        c.id: c.title,
    };
    if (groups.isEmpty) return;
    await _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: linkStashKey,
            value: jsonEncode([
              for (final g in groups.entries) {'id': g.key, 'title': g.value},
            ]),
          ),
        );
  }

  Future<String?> linkedPrimaryHandle() async =>
      (await (_db.select(_db.backupState)
                ..where((s) => s.key.equals(linkedPrimaryHandleKey)))
              .getSingleOrNull())
          ?.value;

  /// Re-reads and verifies the list this device belongs to: on a
  /// DeviceListChanged hint, on every hub connect (a hint sent while we were
  /// offline is lost) and after our own PUT (fan-out targets come from the
  /// STORED list, constraint 5).
  ///
  /// Without an argument it checks the primary we consented to join while we
  /// wait for the link: a hint missed while offline would otherwise lose it.
  Future<void> checkOwnList([String? primaryDeviceId]) =>
      MessageProcessingQueue.forDatabase(_db).run(() async {
        final directory = _directory;
        if (directory == null) return;
        primaryDeviceId ??= _pendingPrimary;
        // Most devices never link anything: no own list and not a companion
        // means there is nothing to re-check, and a reconnect costs nothing.
        if (primaryDeviceId == null &&
            !directory.isCompanion &&
            await _ownList() == null) {
          return;
        }
        try {
          await directory.refresh(
            primaryDeviceId ?? directory.selfIdentityId,
            ensurePinned: _ensureSession,
          );
          // refresh() answers null both for "unchanged" and for "the server
          // has no list". Only the second matters for a companion, and only a
          // direct look tells them apart.
          if (directory.isCompanion &&
              !await _serverListsUsIn(directory.selfIdentityId)) {
            // The server answered (not an error) that this device is in
            // no list of the identity it was linked to, and it served no
            // newer list of the primary that would have removed it: that
            // identity is gone. The copy of its signing key and its
            // transit key go now.
            //
            // WHY here (review 3 of 1.6.0): a companion that was removed
            // and whose primary was then deleted, all while it was
            // offline, is never shown the list that removed it. Its own
            // credentials stay valid, so the rejected-credentials cleanup
            // does not run either, and the start check trusts the stored
            // list that still names it. The seed stayed for good.
            //
            // WHY only the key and not the wipe: a missing list never
            // shrinks a stored one (a lying server must not be able to
            // delete conversations). The copy is different: without a
            // list the server serves it can sign nothing
            // (keyPairForSigning), so deleting it costs an honest
            // companion nothing it could use. A failure is retried at the
            // next connect.
            await _clearIdentitySeedFirst();
            _setStatus(CompanionStatus.cannotVerify);
            return;
          }
        } on DeviceListException {
          if (directory.isCompanion) _setStatus(CompanionStatus.cannotVerify);
          return;
        } catch (_) {
          // Offline, 429 or 5xx: no verdict about the list either way.
          return;
        }
        if (_status == CompanionStatus.cannotVerify) {
          _setStatus(CompanionStatus.ok);
        }
      });

  /// Whether the list the server serves FOR this device is one of
  /// [identityId]. Unverified server data, used only to delete the copy
  /// of the identity key (see [checkOwnList]).
  ///
  /// WHY not "the server has no list for us" (review 4 of 1.6.0): a
  /// device that was a primary before it became a companion keeps the
  /// (empty) list it signed then. Once it is removed and its new primary
  /// deleted, the server answers the lookup with THAT list, 200, and
  /// "no list" never came: the seed stayed for good. What matters is
  /// whose list it is.
  Future<bool> _serverListsUsIn(String identityId) async {
    final raw = await _api.getDeviceList(directory.selfDeviceId);
    final primary = raw?['primaryDeviceId'];
    return primary is String &&
        primary.toLowerCase() == identityId.toLowerCase();
  }

  /// Re-reads and verifies the device list of ANOTHER identity (a bot whose
  /// stored list the server contradicted), like the inbox does for a
  /// sender: inside the processing queue, where the ratchets and list
  /// writes run, and with real session pinning.
  ///
  /// WHY (review 4 of 1.6.0): BotDelegationService refreshed the
  /// directory directly with an empty pin callback. A bot device the new
  /// list names and this device has no pin for could then not be
  /// verified, and a refresh that retires sessions ran next to an
  /// encryption that used them.
  Future<void> refreshDevicesOf(String identityId) =>
      MessageProcessingQueue.forDatabase(_db).run(
        () => directory.refresh(
          identityId.toLowerCase(),
          ensurePinned: _ensureSession,
        ),
      );

  Future<void> _onChange(DeviceListChange change) async {
    final directory = _directory!;
    if (change.removed.contains(directory.selfDeviceId)) {
      await _wipe();
      return;
    }
    if (change.added.contains(directory.selfDeviceId)) {
      _pendingPrimary = null;
      await _setCompanionMarker(change.identityId);
      // Before the event: ContactSyncService announces what is restored
      // here to the other own devices when it hears becameCompanion.
      try {
        await restoreLinkStash();
      } on Object {
        // The stash stays; the groups still arrive with their next message.
      }
      _setStatus(CompanionStatus.ok);
      _emit(OwnLinkEvent.becameCompanion);
      return;
    }
    // Our own identity (as primary or as companion): screens re-read, but no
    // line; the user linked that device themselves.
    if (change.identityId == directory.selfIdentityId) {
      await _pruneVanished();
      _notify();
      // Also on a companion (1.5.0): every device that holds space keys
      // or the identity signing key serves a newly linked one, so the new
      // device does not wait for a phone that sleeps in the background.
      // Contact snapshots stay with the primary (ContactSync checks).
      if (change.added.isNotEmpty) {
        _emit(OwnLinkEvent.companionsAdded);
      }
      return;
    }
    // A FIRST list counts too: the first new reader of an existing
    // conversation is exactly what must never be silent.
    await _noteDeviceChange(change);
  }

  /// Applies the device-list changes a push wake without the app stored
  /// (DeviceDirectory.journalChanges, spec 2026-12-19-background-sync), in
  /// order and through the same [_onChange] as a live one: the "added a
  /// device" line, this device linked or removed, new own devices to
  /// serve. Call once the consumers of [ownLinkEvents] listen.
  ///
  /// WHY (review 4 of 1.8.0): the headless run stored the verified list
  /// with no listener, the app then saw an unchanged list, and the new
  /// reader of a conversation was never announced.
  ///
  /// A row is deleted after it was applied; a crash in between repeats
  /// one line at the next start, which is the safe side of the two.
  Future<void> replayDeviceChanges() {
    final run = _changeTail.then((_) async {
      final rows =
          await (_db.select(_db.backupState)
                ..where((s) => s.key.like('$deviceChangeJournalPrefix%'))
                ..orderBy([(s) => OrderingTerm.asc(s.key)]))
              .get();
      for (final row in rows) {
        if (_directory == null || _disposed) return;
        try {
          await _onChange(
            DeviceListChange.fromJson(
              jsonDecode(row.value) as Map<String, dynamic>,
            ),
          );
        } on Object {
          // An unreadable row cannot be retried into sense; drop it.
        }
        try {
          await (_db.delete(
            _db.backupState,
          )..where((s) => s.key.equals(row.key))).go();
        } on Object {
          // Stays for the next start.
        }
      }
    });
    _changeTail = run.catchError((Object _) {});
    return run;
  }

  /// Spec Part A, "What a peer sees": nothing happens silently, same
  /// principle as the visible auditor. One line per direction, not per
  /// device: the fact matters, not the count.
  Future<void> _noteDeviceChange(DeviceListChange change) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(change.identityId))).getSingleOrNull();
    // ponytail: direct conversations only. A group would need the line in
    // every group shared with that person; add it when users ask for it.
    if (conversation == null || conversation.type != 'direct') return;
    // A replayed change keeps the time the list was stored: the line
    // belongs before the messages the new device sent after it.
    final now = change.at ?? DateTime.now();
    for (final (kind, devices) in [
      ('added', change.added),
      ('removed', change.removed),
    ]) {
      if (devices.isEmpty) continue;
      await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              id: _uuid.v4(),
              conversationId: change.identityId,
              senderId: change.identityId,
              body: Value(kind),
              type: const Value('device-change'),
              status: const Value('delivered'),
              createdAt: now,
              receivedAt: Value(now),
            ),
          );
    }
  }

  Future<void> _setCompanionMarker(String primaryId) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(key: companionOfKey, value: primaryId),
      );

  /// The invariant of the identity key copy, checked at every start (see
  /// [IdentitySigningKey.reconcile]): only a current companion holds one,
  /// and only the key pinned for its primary. This is what deletes a copy
  /// no marker remembers: an account deletion that died half way, a
  /// reinstall that kept the secret store, a restored database.
  ///
  /// A failing secret store is not passed on (the app must still open);
  /// the copy cannot sign meanwhile on a device that is no companion, and
  /// the next start tries again.
  Future<void> _reconcileIdentityKey(DeviceDirectory directory) async {
    try {
      await IdentitySigningKey(
        keys: _keys,
        identities: DriftProtocolStore(_db),
        selfDeviceId: directory.selfDeviceId,
        selfIdentityId: () => directory.selfIdentityId,
      ).reconcile();
    } on Object {
      // See above.
    }
  }

  /// The own device list, re-read from the server and verified, inside
  /// the processing queue (where the ratchets and list writes run).
  /// Throws when it cannot be confirmed. Used before a companion signs
  /// for the identity ([IdentitySigningKey.keyPairForSigning]).
  Future<List<String>> verifiedOwnDevices() =>
      MessageProcessingQueue.forDatabase(
        _db,
      ).run(() => directory.refreshOwnDevices(ensurePinned: _ensureSession));

  /// FIRST step of every wipe (1.6.0): the identity key copy goes before
  /// any companion state is deleted. Answers whether it is gone.
  ///
  /// WHY first: the order used to be database, then secret store, with a
  /// marker for a crash in between. The marker was the only thing that
  /// remembered the job. Seed first needs none: after a crash right here
  /// the companion marker and the stored list that lacks this device are
  /// both still there, so the next start runs the (idempotent) wipe
  /// again; a crash before this line changed nothing.
  ///
  /// A failing secret store does not stop the wipe (the conversations of
  /// an identity this device left must still go): the caller then writes
  /// [identitySeedClearPendingKey], and [_reconcileIdentityKey] deletes
  /// the copy at the next start whatever the marker says.
  Future<bool> _clearIdentitySeedFirst() async {
    try {
      await _keys.clearSyncedIdentitySigningSeed();
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _markIdentitySeedClearPending() => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: identitySeedClearPendingKey,
          value: '1',
        ),
      );

  /// Second half of [identitySeedClearPendingKey]: the marker goes only
  /// after the secret store deleted the copy. A failure keeps the marker
  /// (the next start tries again) and is not passed on: the database half
  /// of the wipe is done and its caller must still finish (reload, status).
  /// Until then the copy cannot sign: IdentitySigningKey compares it with
  /// the current identity on every use.
  Future<void> _clearFormerIdentitySeed() async {
    try {
      await _keys.clearSyncedIdentitySigningSeed();
    } on Object {
      return;
    }
    await (_db.delete(
      _db.backupState,
    )..where((s) => s.key.equals(identitySeedClearPendingKey))).go();
  }

  /// Startup half of the wipe's crash safety (see [companionOfKey]).
  Future<void> _finishInterruptedWipe(DeviceDirectory directory) async {
    // A key deletion that did not finish. Not while linked: this device
    // may have been handed the key of its CURRENT identity since (a copy
    // of a former one is refused and deleted on use). The marker waits.
    if (!directory.isCompanion) {
      final pending =
          await (_db.select(_db.backupState)
                ..where((s) => s.key.equals(identitySeedClearPendingKey)))
              .getSingleOrNull();
      if (pending != null) await _clearFormerIdentitySeed();
    }
    final marker = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(companionOfKey))).getSingleOrNull();
    if (directory.isCompanion) {
      // Linked (also covers a link stored before the marker existed).
      if (marker == null) await _setCompanionMarker(directory.selfIdentityId);
      return;
    }
    if (marker == null) return;
    final stored = await (_db.select(
      _db.knownDeviceLists,
    )..where((l) => l.primaryDeviceId.equals(marker.value))).getSingleOrNull();
    // No stored list means we cannot tell "removed" from "never verified";
    // only a verified list that lacks us proves the removal.
    if (stored == null) return;
    final listed = parseDeviceListPayload(stored.payload).devices;
    if (listed.any((d) => d.deviceId == directory.selfDeviceId)) return;
    await _wipe();
  }

  /// A verified, newer list without this device: delete what it holds of the
  /// identity's conversations. Keys and registration stay, so the device is
  /// simply an empty, standalone device again.
  ///
  /// The stored device lists are KEPT on purpose: the list that removed us is
  /// the rollback floor (minVersion). Deleting it would let a hostile server
  /// replay the old list that still contains us, re-link us and then "remove"
  /// us again, wiping data the user created after the first wipe.
  Future<void> _wipe() => MessageProcessingQueue.forDatabase(_db).run(() async {
    final seedGone = await _clearIdentitySeedFirst();
    await _db.transaction(() async {
      await _db.delete(_db.messages).go();
      await _db.delete(_db.messageReactions).go();
      await _db.delete(_db.messagePins).go();
      await _db.delete(_db.pollVotes).go();
      await _db.delete(_db.conversations).go();
      await _db.delete(_db.contacts).go();
      await deleteSpaceRows(_db);
      await ProfileStore.of(_db).wipe();
      await (_db.delete(_db.backupState)..where(
            (s) =>
                s.key.like('outbox:%') |
                s.key.like('ownsync:%') |
                s.key.like('control:%') |
                s.key.like('$spaceControlKeyPrefix%') |
                s.key.like('$identityKeyServedPrefix%') |
                s.key.like('$botDelegationKeyPrefix%') |
                s.key.like('$botDelegationQueuePrefix%') |
                s.key.like('sendfail:%') |
                s.key.like('$mentionKeyPrefix%') |
                // Unsent composer texts and their picked mentions name chats
                // and people that are gone with this wipe.
                s.key.like('draft:%') |
                s.key.like('$draftMentionsKeyPrefix%') |
                s.key.like('read-upto:%') |
                s.key.like('chat-deleted:%') |
                s.key.like('$groupTopicKeyPrefix%') |
                s.key.equals(companionOfKey) |
                s.key.equals(linkedPrimaryHandleKey) |
                // Groups of a time before the identity this device just
                // left: its membership in them went to that identity.
                s.key.equals(linkStashKey),
          ))
          .go();
      if (!seedGone) await _markIdentitySeedClearPending();
    });
    // The identity signing key this companion was handed (spec
    // 2026-12-17-any-device-management C2) belongs to the identity it just
    // left and was deleted BEFORE the transaction above. Only when the
    // secret store failed there: one more try now, and the marker written
    // in the transaction keeps the job for the next start.
    // IdentitySigningKey also refuses a copy that does not match the
    // current identity.
    if (!seedGone) await _clearFormerIdentitySeed();
    await _directory!.load();
    _setStatus(CompanionStatus.removed);
  });

  /// "Disconnect this device and link it with your phone" (link UX, A3): the
  /// user chose to give up what this device holds so it can become a
  /// companion, which only an EMPTY device may (decision 3). Same deletion as
  /// [_wipe], plus the Signal sessions: the identity of this device is given
  /// up, so ratchets with its old contacts must not keep decrypting their
  /// messages here once it reads the phone's conversations. Keys and
  /// registration stay (the device id is what the QR code carries), and so do
  /// the stored device lists, for the rollback reason given at [_wipe].
  ///
  /// Throws [LinkResetRefused] for a primary with companions (its list would
  /// be orphaned and the companions could no longer be managed) and for a
  /// device that is a member of a space, see [linkResetRefusal].
  Future<void> resetForLinking() async {
    final directory = this.directory;
    final refusal = await linkResetRefusal();
    if (refusal != null) throw LinkResetRefused(refusal);
    await beforeIdentityChange?.call();
    await MessageProcessingQueue.forDatabase(_db).run(() async {
      // Seed first, like [_wipe]. A copy here is a stray from an earlier
      // link (a device that may reset is no companion), so deleting it
      // is right also when the reset is refused below.
      final seedGone = await _clearIdentitySeedFirst();
      await _db.transaction(() async {
        // Again inside the queue: a space this device was added to while
        // the user read the warning (the inbox runs in this queue too).
        // Inside the transaction for a space being CREATED: its key and
        // outbox entry are written in one transaction (SpaceService.create),
        // so this one sees both or neither, never a key it would delete
        // without the entry that refuses the reset.
        if (await _hasSpaces()) {
          throw const LinkResetRefused(LinkResetRefusal.spaces);
        }
        await _stashGroupsForLink();
        await _db.delete(_db.messages).go();
        await _db.delete(_db.messageReactions).go();
        await _db.delete(_db.messagePins).go();
        await _db.delete(_db.pollVotes).go();
        await _db.delete(_db.conversations).go();
        await _db.delete(_db.contacts).go();
        await _db.delete(_db.signalSessions).go();
        await deleteSpaceRows(_db);
        await ProfileStore.of(_db).wipe();
        await (_db.delete(_db.backupState)..where(
              (s) =>
                  s.key.like('outbox:%') |
                  s.key.like('ownsync:%') |
                  s.key.like('control:%') |
                  s.key.like('$spaceControlKeyPrefix%') |
                  s.key.like('$identityKeyServedPrefix%') |
                  s.key.like('$botDelegationKeyPrefix%') |
                  s.key.like('$botDelegationQueuePrefix%') |
                  s.key.like('sendfail:%') |
                  s.key.like('$mentionKeyPrefix%') |
                  // Unsent composer texts and their picked mentions name chats
                  // and people that are gone with this wipe.
                  s.key.like('draft:%') |
                  s.key.like('$draftMentionsKeyPrefix%') |
                  s.key.like('read-upto:%') |
                  s.key.like('chat-deleted:%') |
                  s.key.like('$groupTopicKeyPrefix%') |
                  s.key.equals(companionOfKey) |
                  s.key.equals(linkedPrimaryHandleKey) |
                  s.key.equals(vanishedCompanionsKey),
            ))
            .go();
        if (!seedGone) await _markIdentitySeedClearPending();
      });
      // A copy from an earlier link (see _wipe) must not meet a new one.
      if (!seedGone) await _clearFormerIdentitySeed();
      await directory.load();
    });
    _pendingPrimary = null;
    _vanished = {};
    _setStatus(CompanionStatus.ok);
  }

  /// Why this device cannot be emptied for linking right now, or null. The
  /// link screens ask BEFORE the user confirms a deletion.
  ///
  /// WHY spaces (review 14 of 1.5.0): the server refuses to link a device
  /// that is a member of a space on its own (409 `companion_has_spaces`:
  /// its rows are keyed by its id and could no longer be managed). That
  /// answer comes after the reset, and the reset deletes the space and
  /// channel keys. For a space whose only key holder is this device (its
  /// owner, alone or with members that are offline for good) nothing can
  /// bring them back: the group headers set aside for a refused link do
  /// not cover a space. So the reset is refused while a space is there;
  /// the user leaves it or transfers it first, which the server would ask
  /// for anyway.
  ///
  /// Decided from the local rows on purpose: they are what the reset
  /// would destroy, they are there offline, and a space this device has
  /// no row of has no key here to lose.
  ///
  /// An unfinished space operation counts as a space (review 16 of
  /// 1.5.0): `SpaceService.create` stores the key and its outbox entry
  /// first, and the space row only appears with the server's answer. When
  /// that answer is lost the server has the space, this device holds its
  /// only key and the entry that would finish the creation, and there is
  /// no row yet. The reset deleted both and the link was then refused
  /// (the device owns a space). Only a `create` entry counts, and not for
  /// a space the user has left since (a tombstone row): the other kinds
  /// belong to a space with a row, and a leftover entry of a space that
  /// is gone must not refuse the reset for good.
  Future<LinkResetRefusal?> linkResetRefusal() async {
    if (directory.isCompanion || (await companions()).isNotEmpty) {
      return LinkResetRefusal.linkedDevices;
    }
    return await _hasSpaces() ? LinkResetRefusal.spaces : null;
  }

  Future<bool> _hasSpaces() async =>
      (await (_db.select(_db.spaces)
                ..where((s) => s.deleted.equals(false))
                ..limit(1))
              .get())
          .isNotEmpty ||
      await _hasUnfinishedSpaceCreation();

  Future<bool> _hasUnfinishedSpaceCreation() async {
    final creating = await (_db.select(
      _db.spaceOutbox,
    )..where((o) => o.kind.equals('create'))).get();
    if (creating.isEmpty) return false;
    final left = {
      for (final s in await (_db.select(
        _db.spaces,
      )..where((s) => s.deleted.equals(true))).get())
        s.id,
    };
    return creating.any((o) => !left.contains(o.spaceId));
  }

  /// Account deletion (spec 2026-11-14-go-live D12): forgets the deleted
  /// identity so the onboarding route can [open] a new one in the same app
  /// process. The database rows are wiped by the caller.
  Future<void> close() async {
    await _changes?.cancel();
    await _hints?.cancel();
    _changes = null;
    _hints = null;
    _directory = null;
    _pendingPrimary = null;
    _vanished = {};
    _setStatus(CompanionStatus.ok);
  }

  Future<KnownDeviceList?> _ownList() =>
      (_db.select(_db.knownDeviceLists)
            ..where((l) => l.primaryDeviceId.equals(directory.selfDeviceId)))
          .getSingleOrNull();

  /// The companions in this primary's own verified list.
  Future<List<DeviceListEntry>> companions() async {
    final own = await _ownList();
    return own == null ? const [] : parseDeviceListPayload(own.payload).devices;
  }

  Future<void> addCompanion(DeviceListEntry entry) async {
    // Our own refresh rejects a list with an entry whose consent does not
    // verify, so signing one would freeze the list at the old version (the
    // server accepts it, we never store it, every later edit gets a 409).
    final consented = await verifyDeviceLinkConsent(
      consentSig: entry.consentSig,
      companionSigningKey: entry.signingKey,
      primaryDeviceId: directory.selfDeviceId,
      companionDeviceId: entry.deviceId,
    );
    if (!consented) throw const DeviceListException('missing_consent');
    await _publish(
      (current) => [
        for (final d in current)
          if (d.deviceId != entry.deviceId) d,
        entry,
      ],
    );
  }

  Future<void> removeCompanions(Set<String> deviceIds) => _publish(
    (current) => [
      for (final d in current)
        if (!deviceIds.contains(d.deviceId)) d,
    ],
  );

  /// Companions the server claims no longer exist and the user has not decided
  /// about yet.
  Set<String> get vanishedCompanions => Set.unmodifiable(_vanished);

  /// Constraint 5: a stale answer that leaves out one of OUR companions may
  /// mean the device deleted itself. It may also be a lying server, and
  /// re-signing without the device would then wipe a healthy companion (a
  /// verified removal is what triggers its wipe). So this only RECORDS the ids
  /// and the user decides ([confirmRemoveVanished] / [dismissVanished]).
  ///
  /// Only ids in our current verified list count: anything else is not ours to
  /// ask about. No network and no [MessageProcessingQueue] job, so callers
  /// already running inside that queue (the outbox repair) may call it
  /// fire-and-forget, or even await it, without waiting for themselves.
  Future<void> reportVanishedCompanions(Iterable<String> deviceIds) async {
    final directory = _directory;
    if (directory == null || directory.isCompanion) return;
    final own = {for (final d in await companions()) d.deviceId};
    final next = {
      ..._vanished,
      ...deviceIds.map((i) => i.toLowerCase()).where(own.contains),
    };
    if (next.length == _vanished.length) return;
    await _storeVanished(next);
  }

  /// A send was answered `device_list_stale` with [required] devices: an
  /// own companion missing from it may have vanished. Only a hint, recorded
  /// for the user to decide ([reportVanishedCompanions], it never re-signs
  /// on its own). Fire-and-forget: the sender calls it from inside the
  /// processing queue and must never wait for a queue job.
  void reportStaleFanout(Set<String> required) => unawaited(() async {
    if (!isOpen) return;
    final wanted = {for (final d in required) d.toLowerCase()};
    // devicesOf lists the primary first; only its companions can have
    // vanished.
    final own = await directory.devicesOf(directory.selfDeviceId);
    await reportVanishedCompanions(
      own.skip(1).where((d) => !wanted.contains(d)),
    );
  }());

  /// The user agreed: re-sign the list without the vanished devices.
  ///
  /// [ids] limits it to the rows the user confirmed (one prompt per device);
  /// the others stay pending. Without it every pending device is removed.
  Future<void> confirmRemoveVanished({Iterable<String>? ids}) async {
    final chosen = ids == null
        ? _vanished.toSet()
        : _vanished.intersection({for (final i in ids) i.toLowerCase()});
    if (chosen.isEmpty) return;
    await removeCompanions(chosen);
    await _storeVanished(_vanished.difference(chosen));
  }

  /// The user keeps them (they may know the device is fine). A later stale
  /// answer reports the device again, so a real vanishing is not lost.
  /// [ids] dismisses only those rows, like [confirmRemoveVanished].
  Future<void> dismissVanished({Iterable<String>? ids}) {
    if (ids == null) return _storeVanished({});
    final keep = _vanished.difference({for (final i in ids) i.toLowerCase()});
    return _storeVanished(keep);
  }

  /// Forgets reported ids that are no longer in our list (e.g. removed
  /// normally), so the prompt never asks about a device that is already gone.
  Future<void> _pruneVanished() async {
    if (_vanished.isEmpty) return;
    final own = {for (final d in await companions()) d.deviceId};
    final next = _vanished.where(own.contains).toSet();
    if (next.length != _vanished.length) await _storeVanished(next);
  }

  Future<void> _storeVanished(Set<String> ids) async {
    _vanished = ids;
    if (ids.isEmpty) {
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.equals(vanishedCompanionsKey))).go();
    } else {
      await _db
          .into(_db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: vanishedCompanionsKey,
              value: jsonEncode(ids.toList()),
            ),
          );
    }
    _notify();
  }

  /// Signs version + 1 of this primary's list with [edit] applied and
  /// uploads it (spec Part A, steps 5 and "Removing a device").
  Future<void> _publish(
    List<DeviceListEntry> Function(List<DeviceListEntry> current) edit,
  ) async {
    final directory = this.directory;
    if (directory.isCompanion) {
      throw StateError('Only the primary device signs its device list.');
    }
    for (var attempt = 1; ; attempt++) {
      final own = await _ownList();
      final signed = await signDeviceList(
        primarySigningKey: await _keys.getSigningKeyPair(),
        list: DeviceList(
          primaryDeviceId: directory.selfDeviceId,
          version: (own?.version ?? 0) + 1,
          devices: edit(
            own == null
                ? const []
                : parseDeviceListPayload(own.payload).devices,
          ),
        ),
      );
      try {
        await _api.putDeviceList(
          directory.selfDeviceId,
          payload: signed.payload,
          signature: signed.signature,
        );
        break;
      } on DioException catch (e) {
        final data = e.response?.data;
        final conflict =
            data is Map && data['error'] == 'device_list_version_conflict';
        // Two edits at once (spec Part C): load the newer list and sign
        // version + 1 of it. Bounded, so a server that keeps answering 409
        // produces an error instead of a loop.
        if (!conflict || attempt == 3) rethrow;
        await checkOwnList(directory.selfDeviceId);
      }
    }
    await checkOwnList(directory.selfDeviceId);
    _notify();
  }

  Future<void> _ensureSession(String deviceId) async {
    if (!await _sessions.hasSession(deviceId)) {
      await _sessions.initiateSession(
        deviceId,
        await _api.getKeyBundle(deviceId),
      );
    }
  }

  void _setStatus(CompanionStatus status) {
    _status = status;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _emit(OwnLinkEvent event) {
    if (!_ownLinks.isClosed) _ownLinks.add(event);
  }

  @override
  void dispose() {
    _disposed = true;
    _changes?.cancel();
    _hints?.cancel();
    _ownLinks.close();
    super.dispose();
  }
}
