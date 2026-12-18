// ---------------------------------------------------------------------------
// space_control_queue.dart - durable hand-off of `space-key` and
// `space-key-request` from the inbox to SpaceService
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md 5.4 ("Both types are in the app's
// controlTypes: no row, no unread, no notification, marker control:<id>.
// Never exported, never forwarded").
//
// WHY a queue instead of calling SpaceService inside the inbox: the inbox
// decrypts inside one drift transaction (the ratchet step and the stored
// result commit together), and SpaceService answers a key message only
// after a FRESH `GET /spaces/{id}` (5.4 step 1). A network call inside that
// transaction would stall every other incoming message, and an offline
// device would have to leave the message unacked. So the inbox only writes
// the decrypted control message into `backup_state` in its transaction
// (durable: a killed app still has it), acks it, and this queue processes
// it after the commit, again at every start and connect. A row is deleted
// once SpaceService handled it or refused it for good; a network failure
// leaves it for the next drain.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/messaging/identity_key.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

/// `backup_state` key prefix of queued space control messages. Not exported
/// by backups (they select their prefixes explicitly), deleted by wipe and
/// resetForLinking.
const spaceControlKeyPrefix = 'spacectl:';

/// The control types of the spaces epic (arch-spaces-channels.md 5.4), plus
/// `identity-key` (spec 2026-12-17-any-device-management C2): it has the
/// same needs (durable hand-off out of the inbox transaction, no row, no
/// notification, never exported), so it rides the same queue.
const spaceControlTypes = {
  spaceKeyType,
  spaceKeyRequestType,
  identityKeyType,
  // 1.6.0: a companion without the identity key asks its own devices.
  identityKeyRequestType,
};

/// What the queue calls for one message; returns normally when the message
/// is done (handled or dropped), throws to keep it for a later drain.
/// Seals and opens the bodies of [sealedControlTypes] for their wait in
/// the database: KeyManager.sealIdentityKeyInTransit and
/// openIdentityKeyInTransit in the app.
typedef SpaceControlSeal = ({
  Future<String> Function(String body) seal,
  Future<String?> Function(String sealed) open,
});

/// Types whose body is a secret that must never reach the database in
/// clear text: the identity signing seed (see
/// KeyManager.sealIdentityKeyInTransit for the WHY). Space keys are not
/// in it: they live in this same database once accepted.
const sealedControlTypes = {identityKeyType};

typedef SpaceControlHandler =
    Future<void> Function({
      required String type,
      required String body,
      required String senderDeviceId,
      required String senderIdentityId,
    });

class SpaceControlQueue {
  SpaceControlQueue({
    required AppDatabase database,
    this.handler,
    SpaceControlSeal? seal,
  }) : _db = database,
       _seal = seal;

  final AppDatabase _db;

  /// Null: a [sealedControlTypes] message is not stored at all (fail
  /// closed; only tests that never see such a message leave it out).
  final SpaceControlSeal? _seal;

  /// Null until the device is open (a fresh install gets its identity during
  /// onboarding); rows wait until then.
  SpaceControlHandler? handler;

  Future<void>? _draining;
  bool _again = false;

  /// Called by the inbox INSIDE its transaction: the row commits together
  /// with the ratchet step and the `control:` marker.
  Future<void> enqueue({
    required String messageId,
    required String type,
    required String body,
    required String senderDeviceId,
    required String senderIdentityId,
  }) async {
    var stored = body;
    final sealed = sealedControlTypes.contains(type);
    if (sealed) {
      // WHY a failure drops the message instead of failing the inbox
      // transaction: the message would be redelivered and fail again for
      // as long as the secret store is broken, holding up every other
      // message behind it. Dropped, the holder sends the key again when
      // its served marker runs out (identityKeyServedTtl). Never stored
      // in clear text.
      try {
        final seal = _seal;
        if (seal == null) return;
        stored = await seal.seal(body);
      } on Object {
        return;
      }
    }
    await _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: '$spaceControlKeyPrefix$messageId',
            value: jsonEncode({
              'type': type,
              'body': stored,
              if (sealed) 'sealed': true,
              'device': senderDeviceId.toLowerCase(),
              'identity': senderIdentityId.toLowerCase(),
            }),
          ),
        );
  }

  /// Processes every queued row, oldest key first. Concurrent calls share
  /// one run (a second call while running schedules one more pass).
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
                ..where((s) => s.key.like('$spaceControlKeyPrefix%'))
                ..orderBy([(s) => OrderingTerm.asc(s.rowId)]))
              .get();
      for (final row in rows) {
        Map<String, dynamic>? entry;
        try {
          final decoded = jsonDecode(row.value);
          if (decoded is Map<String, dynamic>) entry = decoded;
        } on FormatException {
          entry = null;
        }
        final type = entry?['type'];
        var body = entry?['body'];
        final device = entry?['device'], identity = entry?['identity'];
        if (type is String && sealedControlTypes.contains(type)) {
          // A row of such a type that is not marked sealed (written by a
          // build before the seal) is opened as nothing: dropped below,
          // never handled from clear text. Unreadable (the transit key
          // went with an unlink since): dropped too. A failing secret
          // store keeps the row for the next drain.
          try {
            body = entry?['sealed'] == true && body is String
                ? await _seal?.open(body)
                : null;
          } on Object {
            return;
          }
        }
        if (type is String &&
            body is String &&
            device is String &&
            identity is String) {
          try {
            await handle(
              type: type,
              body: body,
              senderDeviceId: device,
              senderIdentityId: identity,
            );
          } on SpaceApiException catch (e) {
            // Offline, 429 or a server error: the answer may differ later.
            // Any other status is a final answer about this message.
            if (e.isOffline || e.status == 429 || e.status >= 500) return;
          } on Object {
            // A transport error outside the API layer (session, hub): keep
            // the row; the next connect retries.
            return;
          }
        }
        await (_db.delete(
          _db.backupState,
        )..where((s) => s.key.equals(row.key))).go();
      }
    } while (_again);
  }
}
