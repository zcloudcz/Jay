import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/network/group_dtos.dart';
import 'package:flutter/foundation.dart';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';

/// The last known mutes of this device, kept in `backup_state` (local only,
/// never in a backup) for a push wake without the app (spec
/// 2026-12-19-background-sync): the background sync asks `GET /mutes`
/// first and falls back to this. WHY it must exist at all: the server only
/// skips the push of the muted chat itself; a wake for chat A also fetches
/// the queued messages of muted chat B, and without the mutes those would
/// notify.
class MuteSnapshot {
  MuteSnapshot(this._db);

  final AppDatabase _db;

  static const key = 'mutes:snapshot';

  Future<void> save(Map<String, MuteSetting> mutes) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: key,
          value: jsonEncode({
            for (final e in mutes.entries) e.key: e.value.toJson(),
          }),
        ),
      );

  /// Null when no snapshot exists or it is unreadable: the mutes are then
  /// UNKNOWN, which is not the same as "nothing is muted".
  Future<Map<String, MuteSetting>?> load() async {
    final row = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(key))).getSingleOrNull();
    if (row == null) return null;
    try {
      final json = jsonDecode(row.value) as Map<String, dynamic>;
      return {
        for (final e in json.entries) e.key: MuteSetting.fromJson(e.value),
      };
    } on Object {
      return null;
    }
  }

  /// The cache shape of [MuteController] from `GET /mutes`.
  static Map<String, MuteSetting> fromEntries(Iterable<MuteEntry> entries) => {
    for (final e in entries)
      if ((e.groupId ?? e.peerDeviceId) != null)
        (e.groupId ?? e.peerDeviceId)!.toLowerCase(): e.setting,
  };
}

/// How long a mute chosen in the mute dialog lasts.
enum MuteDuration {
  oneHour(Duration(hours: 1)),
  eightHours(Duration(hours: 8)),
  oneWeek(Duration(days: 7)),

  /// Until the user turns it off again (`until: null` on the wire).
  forever(null);

  const MuteDuration(this.duration);
  final Duration? duration;

  /// The wire value for [mode] chosen now. "Off" never carries an until:
  /// the server deletes the mute row for it anyway.
  MuteSetting settingFor(MuteMode mode, DateTime now) => MuteSetting(
    mode: mode,
    until: mode == MuteMode.off || duration == null
        ? null
        : now.toUtc().add(duration!),
  );
}

/// In-memory cache of this device's conversation mutes (spec D6).
///
/// WHY in memory and not a drift table: mutes live on the server per device
/// (the server is what skips the push), `GET /mutes` is one small request,
/// and the list only needs icons and the badge filter. A persisted copy would
/// add a schema migration on web and iOS just to show an icon a second
/// earlier on cold start, and could drift from the server truth.
///
/// Keys are lower-cased conversation ids: a group id, or for a 1:1 the
/// peer's identity id. That is the same id the app files a direct
/// conversation under (the sender's IDENTITY, i.e. its primary device), and
/// `GET /mutes` reports the peer's PRIMARY device, so the two line up without
/// any mapping table.
class MuteController extends ChangeNotifier {
  MuteController({
    required ApiClient apiClient,
    DateTime Function()? clock,
    MuteSnapshot? snapshot,
  }) : _api = apiClient,
       _snapshot = snapshot,
       _clock = clock ?? DateTime.now;

  final ApiClient _api;

  /// Where every change of the cache is mirrored for the background sync.
  final MuteSnapshot? _snapshot;
  final DateTime Function() _clock;
  final Map<String, MuteSetting> _mutes = {};
  Timer? _expiryTimer;
  bool _disposed = false;
  bool _known = false;

  /// False until the cache was filled once, by the server or from the
  /// snapshot. An empty cache that was never filled says nothing about
  /// what is muted (an offline start, a failed `GET /mutes`), and a push
  /// sync must not read it as "nothing is muted" (review 2 of 1.8.0).
  bool get known => _known;

  /// Makes the cache known if it can: the server first (at most
  /// [timeout]), else the stored snapshot. Does nothing once known: this
  /// device is the only writer of its own mutes.
  Future<bool> ensureKnown({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (_known) return true;
    try {
      await load().timeout(timeout);
    } on Object {
      // Offline: the snapshot is next.
    }
    if (_known || _disposed) return _known;
    try {
      final stored = await _snapshot?.load();
      if (stored != null && !_known && !_disposed) {
        _mutes
          ..clear()
          ..addAll(stored);
        _known = true;
        _changed();
      }
    } on Object {
      // Stays unknown.
    }
    return _known;
  }

  /// Replaces the cache with the server's list. Failures propagate so the
  /// caller decides; the previous cache stays (stale icons beat no icons).
  Future<void> load() async {
    final entries = await _api.getMutes();
    if (_disposed) return;
    _mutes
      ..clear()
      ..addAll(MuteSnapshot.fromEntries(entries));
    _known = true;
    _changed();
    _store();
  }

  void _store() {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    // A cache that was never filled plus one change is not the list of
    // mutes: stored, a push wake would take it for the whole truth.
    if (!_known) return;
    // Best effort: a failed write only leaves an older snapshot.
    unawaited(
      snapshot.save(Map.of(_mutes)).then<void>((_) {}, onError: (Object _) {}),
    );
  }

  /// The stored setting (possibly expired) of [conversationId].
  MuteSetting settingOf(String conversationId) =>
      _mutes[conversationId.toLowerCase()] ?? MuteSetting.off;

  /// The mode in force right now: an expired `until` reads as off, the same
  /// rule the server applies before skipping a push.
  MuteMode modeOf(String conversationId) =>
      settingOf(conversationId).effectiveMode(_clock());

  bool isMuted(String conversationId) => modeOf(conversationId) != MuteMode.off;

  /// Updates the cache from `myMute` of `GET /groups/{id}` (fresher than the
  /// list when a group screen re-reads the group).
  void applyGroupMute(String groupId, MuteSetting setting) {
    _put(groupId, setting);
    _changed();
    _store();
  }

  /// Stores [setting] on the server, then in the cache. Throws on failure
  /// and leaves the cache untouched, so the icon never claims a mute the
  /// server does not know about (pushes would keep coming).
  Future<void> setMute({
    required String conversationId,
    required bool group,
    required MuteSetting setting,
  }) async {
    if (group) {
      await _api.setGroupMute(conversationId, setting);
    } else {
      await _api.setDirectMute(conversationId, setting);
    }
    if (_disposed) return;
    _put(conversationId, setting);
    _changed();
    _store();
  }

  /// Sum of unread messages over conversations that are not muted: the
  /// number for the app's "Chats" badge (spec D6, muted chats do not count).
  ///
  /// WHY "bots only" also drops out: the unread counter is per conversation,
  /// not per sender kind, so it cannot tell a bot message from a human one.
  /// Muting bots is chosen for chats whose traffic is mostly bot chatter;
  /// counting them would bring back exactly the noise the user turned off.
  int unreadTotal(Iterable<Conversation> conversations) => conversations
      .where((c) => !isMuted(c.id))
      .fold(0, (sum, c) => sum + c.unreadCount + c.threadUnreadCount);

  void _put(String conversationId, MuteSetting setting) {
    final key = conversationId.toLowerCase();
    if (setting.mode == MuteMode.off) {
      _mutes.remove(key);
    } else {
      _mutes[key] = setting;
    }
  }

  void _changed() {
    _scheduleExpiry();
    notifyListeners();
  }

  /// One timer for the next `until`: when a mute runs out the icons and the
  /// badge must update without the user touching anything. One timer, not
  /// polling: it is re-armed on every change.
  void _scheduleExpiry() {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final now = _clock();
    DateTime? next;
    for (final s in _mutes.values) {
      final until = s.until;
      if (until == null || !until.isAfter(now)) continue;
      if (next == null || until.isBefore(next)) next = until;
    }
    if (next == null) return;
    _expiryTimer = Timer(next.difference(now), () {
      if (!_disposed) _changed();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _expiryTimer?.cancel();
    super.dispose();
  }
}
