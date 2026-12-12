// ---------------------------------------------------------------------------
// space_backup.dart - the spaces sections of the backup file and of the
// history transfer between own devices (package S09)
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md section 4: "Backup and history transfer
// carry Spaces, SpaceKeys (status current only), SpaceInvitesLocal and the
// new columns (additive JSON sections spaces, spaceKeys, spaceInvites,
// imported leniently); SpaceMembers is a cache and is not exported."
//
// Rules, and why:
// - Additive only: the frozen 1.0.0 importer (package S03) ignores unknown
//   top-level keys and unknown conversation keys, so a new file still
//   restores on an old app (as plain groups in its chat list).
// - Lenient import: a bad row is skipped, never a failed restore. A channel
//   conversation whose space row did not survive keeps its history and
//   simply shows in Home.
// - A restored space has memberVersion 0 and no roster: the first sync sees
//   it as changed and refetches roster, keys and names from the server, and
//   a space this identity is no longer in is marked removed (flow 8).
// - Only `current` keys travel (never staged or pending ones: those are not
//   verified, or not committed).
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/spaces/lost_channels.dart'
    show ownKeysServedKeyPrefix;
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

const _roles = {'owner', 'admin', 'member'};
const _visibilities = {'open', 'private'};

/// Deletes every space row of this device (wipe after removal from the
/// device list, and resetForLinking): spaces, roster cache, keys, invite
/// secrets, pending operations, and the canvas and thread rows that hang off
/// channel conversations (those conversations are deleted by the caller in
/// the same transaction). Key material must never outlive the identity's
/// data on this device.
Future<void> deleteSpaceRows(AppDatabase db) async {
  await db.delete(db.spaces).go();
  await db.delete(db.spaceMembers).go();
  await db.delete(db.spaceKeys).go();
  await db.delete(db.spaceInvitesLocal).go();
  await db.delete(db.spaceOutbox).go();
  await db.delete(db.canvases).go();
  await db.delete(db.canvasVersions).go();
  await db.delete(db.threads).go();
  // Which own devices already got the keys: with the keys gone the markers
  // mean nothing, and a device linked later must be served from scratch.
  await (db.delete(
    db.backupState,
  )..where((s) => s.key.like('$ownKeysServedKeyPrefix%'))).go();
}

/// The three top-level sections, read in the caller's transaction.
Future<Map<String, Object?>> spaceBackupSections(AppDatabase db) async {
  final spaces = await (db.select(
    db.spaces,
  )..where((s) => s.deleted.equals(false))).get();
  final spaceIds = {for (final s in spaces) s.id};
  final channelScopes = {
    for (final c in await (db.select(
      db.conversations,
    )..where((c) => c.spaceId.isNotNull())).get())
      if (spaceIds.contains(c.spaceId)) c.id,
  };
  final keys = await (db.select(
    db.spaceKeys,
  )..where((k) => k.status.equals('current'))).get();
  final invites = await db.select(db.spaceInvitesLocal).get();
  return {
    'spaces': [
      for (final s in spaces)
        {
          'id': s.id,
          'role': s.role,
          'keyEpoch': s.keyEpoch,
          'defaultChannelId': s.defaultChannelId,
          'stateVersion': s.stateVersion,
          'stateJson': s.stateJson,
          'settingsJson': s.settingsJson,
          'sortOrder': s.sortOrder,
          'memberCount': s.memberCount,
          'joinedAt': s.joinedAt?.toUtc().toIso8601String(),
        },
    ],
    'spaceKeys': [
      for (final k in keys)
        if (spaceIds.contains(k.scopeId) || channelScopes.contains(k.scopeId))
          {
            'scopeId': k.scopeId,
            'epoch': k.epoch,
            'key': base64Encode(k.key),
            'commitment': base64Encode(k.commitment),
            'receivedAt': k.receivedAt.toUtc().toIso8601String(),
          },
    ],
    'spaceInvites': [
      for (final i in invites)
        if (spaceIds.contains(i.spaceId))
          {
            'inviteId': i.inviteId,
            'spaceId': i.spaceId,
            'secret': base64Encode(i.secret),
            'keyEpoch': i.keyEpoch,
            'createdAt': i.createdAt.toUtc().toIso8601String(),
            'expiresAt': i.expiresAt?.toUtc().toIso8601String(),
          },
    ],
  };
}

/// The additive keys of one backup `conversations` row.
Map<String, Object?> spaceConversationColumns(Conversation c) => {
  if (c.spaceId != null) 'spaceId': c.spaceId,
  if (c.channelVisibility != null) 'channelVisibility': c.channelVisibility,
  if (c.spaceId != null) 'channelArchived': c.channelArchived,
  if (c.spaceId != null) 'channelStateVersion': c.channelStateVersion,
};

/// The parsed spaces sections of a backup, ready to write.
class SpaceBackupImport {
  SpaceBackupImport._(this.spaceIds, this._spaces, this._invites, this._keys);

  /// Spaces of the archive that survived validation.
  final Set<String> spaceIds;
  final List<SpacesCompanion> _spaces;
  final List<SpaceInvitesLocalCompanion> _invites;
  final List<Map<String, dynamic>> _keys;

  /// [conversation] with the space columns of its backup [row]; a row that
  /// names a space the archive does not carry stays a Home conversation.
  ConversationsCompanion withChannel(
    ConversationsCompanion conversation,
    Map<String, dynamic> row,
  ) {
    final spaceId = row['spaceId'];
    if (spaceId is! String || !spaceIds.contains(spaceId)) return conversation;
    if (conversation.type.value != 'group') return conversation;
    final visibility = row['channelVisibility'];
    final version = row['channelStateVersion'];
    return conversation.copyWith(
      spaceId: Value(spaceId),
      channelVisibility: Value(
        _visibilities.contains(visibility) ? visibility as String : 'open',
      ),
      channelArchived: Value(row['channelArchived'] == true),
      channelStateVersion: Value(version is int && version >= 0 ? version : 0),
    );
  }

  /// Writes the rows (insert-or-ignore, like every restore row: what this
  /// device has already is newer). Keys only for scopes of an imported
  /// space or of a channel conversation now stored under one.
  Future<void> write(AppDatabase db) async {
    if (_spaces.isEmpty) return;
    final channelScopes = {
      for (final c in await (db.select(
        db.conversations,
      )..where((c) => c.spaceId.isIn(spaceIds))).get())
        c.id,
    };
    await db.batch((batch) {
      batch.insertAll(db.spaces, _spaces, mode: InsertMode.insertOrIgnore);
      batch.insertAll(
        db.spaceInvitesLocal,
        _invites,
        mode: InsertMode.insertOrIgnore,
      );
      for (final k in _keys) {
        final scopeId = k['scopeId'] as String;
        if (!spaceIds.contains(scopeId) && !channelScopes.contains(scopeId)) {
          continue;
        }
        batch.insert(
          db.spaceKeys,
          SpaceKeysCompanion.insert(
            scopeId: scopeId,
            epoch: k['epoch'] as int,
            key: k['key'] as Uint8List,
            commitment: k['commitment'] as Uint8List,
            status: const Value('current'),
            receivedAt: k['receivedAt'] as DateTime,
          ),
          mode: InsertMode.insertOrIgnore,
        );
      }
    });
  }
}

Uint8List? _bytes32(Object? value) {
  if (value is! String) return null;
  try {
    final bytes = base64Decode(value);
    return bytes.length == 32 ? bytes : null;
  } on FormatException {
    return null;
  }
}

DateTime? _date(Object? value) =>
    value is String ? DateTime.tryParse(value)?.toUtc() : null;

int _int(Object? value, {int min = 0}) =>
    value is int && value >= min ? value : min;

/// Parses the spaces sections of [input]; anything malformed is skipped.
SpaceBackupImport parseSpaceBackup(Map<String, dynamic> input) {
  final spaces = <SpacesCompanion>[];
  final ids = <String>{};
  final rawSpaces = input['spaces'];
  if (rawSpaces is List) {
    for (final s in rawSpaces) {
      if (s is! Map) continue;
      final id = s['id'];
      final role = s['role'];
      if (!isCanonicalSpaceId(id) || !_roles.contains(role)) continue;
      if (!ids.add(id as String)) continue;
      // The decrypted state is kept only when it still validates; else the
      // first sync fetches it again (version 0 = never applied).
      final stateJson = s['stateJson'];
      var validState = false;
      if (stateJson is String) {
        try {
          validState = SpaceState.fromJson(jsonDecode(stateJson)) != null;
        } on FormatException {
          validState = false;
        }
      }
      final settings = s['settingsJson'];
      final defaultChannel = s['defaultChannelId'];
      spaces.add(
        SpacesCompanion.insert(
          id: id,
          role: role as String,
          keyEpoch: Value(_int(s['keyEpoch'])),
          defaultChannelId: Value(
            isCanonicalSpaceId(defaultChannel)
                ? defaultChannel as String
                : null,
          ),
          stateVersion: Value(validState ? _int(s['stateVersion']) : 0),
          stateJson: Value(validState ? stateJson as String : null),
          settingsJson: Value(settings is String ? settings : null),
          sortOrder: Value(_int(s['sortOrder'])),
          memberCount: Value(_int(s['memberCount'])),
          joinedAt: Value(_date(s['joinedAt'])),
        ),
      );
    }
  }
  final invites = <SpaceInvitesLocalCompanion>[];
  final rawInvites = input['spaceInvites'];
  if (rawInvites is List) {
    for (final i in rawInvites) {
      if (i is! Map) continue;
      final secret = _bytes32(i['secret']);
      final createdAt = _date(i['createdAt']);
      if (!isCanonicalSpaceId(i['inviteId']) ||
          !ids.contains(i['spaceId']) ||
          secret == null ||
          createdAt == null) {
        continue;
      }
      invites.add(
        SpaceInvitesLocalCompanion.insert(
          inviteId: i['inviteId'] as String,
          spaceId: i['spaceId'] as String,
          secret: secret,
          keyEpoch: _int(i['keyEpoch'], min: 1),
          createdAt: createdAt,
          expiresAt: Value(_date(i['expiresAt'])),
        ),
      );
    }
  }
  final keys = <Map<String, dynamic>>[];
  final rawKeys = input['spaceKeys'];
  if (rawKeys is List) {
    for (final k in rawKeys) {
      if (k is! Map) continue;
      final key = _bytes32(k['key']);
      final commitment = _bytes32(k['commitment']);
      final epoch = k['epoch'];
      if (!isCanonicalSpaceId(k['scopeId']) ||
          key == null ||
          commitment == null ||
          epoch is! int ||
          epoch < 1) {
        continue;
      }
      keys.add({
        'scopeId': k['scopeId'],
        'epoch': epoch,
        'key': key,
        'commitment': commitment,
        'receivedAt': _date(k['receivedAt']) ?? DateTime.now().toUtc(),
      });
    }
  }
  return SpaceBackupImport._(ids, spaces, invites, keys);
}
