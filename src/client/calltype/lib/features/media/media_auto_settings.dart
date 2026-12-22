import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

const mediaAutoPrefix = 'media_autodl:';
const mediaAutoGlobalKey = '${mediaAutoPrefix}global';
const mediaAutoConversationPrefix = '${mediaAutoPrefix}c:';
const mediaAutoBackupKey = 'mediaAutoDownload';

enum MediaAutoOverride { auto, manual }

/// Per-device preferences. Zero bytes disables a kind, even with an auto
/// conversation override: that override only relaxes the stranger rule.
@immutable
class MediaAutoSettings {
  const MediaAutoSettings({
    this.image = 10 * 1024 * 1024,
    this.voice = 2 * 1024 * 1024,
    this.video = 0,
    this.audio = 0,
    this.file = 0,
    this.strangers = false,
  });

  final int image, voice, video, audio, file;
  final bool strangers;

  int limit(MediaKind kind) => switch (kind) {
    MediaKind.image => image,
    MediaKind.voice => voice,
    MediaKind.video => video,
    MediaKind.audio => audio,
    MediaKind.file => file,
  };

  MediaAutoSettings copyWith({int? image, int? voice, bool? strangers}) =>
      MediaAutoSettings(
        image: image ?? this.image,
        voice: voice ?? this.voice,
        video: video,
        audio: audio,
        file: file,
        strangers: strangers ?? this.strangers,
      );

  String encode() => jsonEncode({
    'v': 1,
    'image': image,
    'voice': voice,
    'video': video,
    'audio': audio,
    'file': file,
    'strangers': strangers,
  });

  static MediaAutoSettings? tryDecode(String value) {
    try {
      final data = jsonDecode(value);
      if (data is! Map || data['v'] != 1 || data['strangers'] is! bool) {
        return null;
      }
      for (final kind in MediaKind.values) {
        final bytes = data[kind.name];
        if (bytes is! int || bytes < 0 || bytes > mediaMaxBytes) return null;
      }
      return MediaAutoSettings(
        image: data['image'] as int,
        voice: data['voice'] as int,
        video: data['video'] as int,
        audio: data['audio'] as int,
        file: data['file'] as int,
        strangers: data['strangers'] as bool,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Shared validation for storage and archives; never import arbitrary
/// backup_state keys from an archive.
bool validMediaAutoRow(String key, String value) => key == mediaAutoGlobalKey
    ? MediaAutoSettings.tryDecode(value) != null
    : key.startsWith(mediaAutoConversationPrefix) &&
          key.length > mediaAutoConversationPrefix.length &&
          key.length <= mediaAutoConversationPrefix.length + 256 &&
          (value == 'auto' || value == 'manual');

Future<List<Map<String, String>>> mediaAutoBackupSection(
  AppDatabase db,
) async => [
  for (final row in await (db.select(
    db.backupState,
  )..where((s) => s.key.like('$mediaAutoPrefix%'))).get())
    if (validMediaAutoRow(row.key, row.value))
      {'key': row.key, 'value': row.value},
];

List<BackupStateCompanion> parseMediaAutoBackup(Object? input) => [
  if (input is List)
    for (final row in input)
      if (row is Map && row['key'] is String && row['value'] is String)
        if (validMediaAutoRow(row['key'] as String, row['value'] as String))
          BackupStateCompanion.insert(
            key: row['key'] as String,
            value: row['value'] as String,
          ),
];

/// Watches only preferences, not messages: importing history must not
/// launch downloads. Call load before starting the foreground runtime.
class MediaAutoSettingsStore extends ChangeNotifier {
  MediaAutoSettingsStore(this.db);
  final AppDatabase db;
  MediaAutoSettings global = const MediaAutoSettings();
  final _overrides = <String, MediaAutoOverride>{};
  StreamSubscription<List<BackupStateData>>? _subscription;
  bool _disposed = false;

  MediaAutoOverride? overrideFor(String conversationId) =>
      _overrides[conversationId];

  Future<void> load() async => _replace(await _query().get());
  void start() => _subscription ??= _query().watch().listen(_replace);

  SimpleSelectStatement<$BackupStateTable, BackupStateData> _query() =>
      db.select(db.backupState)..where((s) => s.key.like('$mediaAutoPrefix%'));

  void _replace(List<BackupStateData> rows) {
    global = const MediaAutoSettings();
    _overrides.clear();
    for (final row in rows) {
      if (!validMediaAutoRow(row.key, row.value)) continue;
      if (row.key == mediaAutoGlobalKey) {
        global = MediaAutoSettings.tryDecode(row.value)!;
      } else {
        _overrides[row.key.substring(
          mediaAutoConversationPrefix.length,
        )] = row.value == 'auto'
            ? MediaAutoOverride.auto
            : MediaAutoOverride.manual;
      }
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> setGlobal(MediaAutoSettings settings) async {
    if (MediaAutoSettings.tryDecode(settings.encode()) == null) {
      throw ArgumentError('Invalid media settings');
    }
    await db
        .into(db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: mediaAutoGlobalKey,
            value: settings.encode(),
          ),
        );
    await load();
  }

  /// Null means inherit. The conversation id is its identity id for a DM,
  /// its group/channel id for a group, and never a thread root id.
  Future<void> setOverride(
    String conversationId,
    MediaAutoOverride? value,
  ) async {
    final key = '$mediaAutoConversationPrefix$conversationId';
    if (!validMediaAutoRow(key, value?.name ?? 'manual')) {
      throw ArgumentError('Invalid conversation id');
    }
    if (value == null) {
      await (db.delete(db.backupState)..where((s) => s.key.equals(key))).go();
    } else {
      await db
          .into(db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(key: key, value: value.name),
          );
    }
    await load();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_subscription?.cancel());
    super.dispose();
  }
}
