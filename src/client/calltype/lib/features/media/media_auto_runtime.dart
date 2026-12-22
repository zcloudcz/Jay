import 'dart:async';

import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show Listenable;
import 'package:flutter/widgets.dart' show AppLifecycleState;

import 'media_auto_download.dart';
import 'media_service.dart';

/// Application lifetime wiring. This service is constructed ONLY in main,
/// never by a background sync isolate. It deliberately does not watch messages:
/// backup/history inserts are not live deliveries and cannot trigger a bulk run.
class MediaAutoDownloadRuntime {
  MediaAutoDownloadRuntime({
    required this.db,
    required this.media,
    required this.settings,
    required this.selfIdentity,
    this.identityChanges,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now {
    downloader = MediaAutoDownloader(media: media, now: this.now);
  }

  final AppDatabase db;
  final MediaService media;
  final MediaAutoSettingsStore settings;
  final String? Function() selfIdentity;
  final Listenable? identityChanges;
  final DateTime Function() now;
  late final MediaAutoDownloader downloader;
  static const policy = MediaAutoDownloadPolicy();
  bool _disposed = false;
  Future<void>? _scan;

  AppLifecycleState _lifecycle = AppLifecycleState.detached;
  bool _wiping = false;
  String? _identity;

  void start() {
    _identity = selfIdentity();
    settings.addListener(downloader.recheck);
    identityChanges?.addListener(_onIdentityChanged);
  }

  void _onIdentityChanged() {
    final identity = selfIdentity();
    final opened = identity != null && identity != _identity;
    _identity = identity;
    if (!opened || _disposed) return;
    // Account deletion reuses this runtime. Opening the replacement identity
    // must restore the real lifecycle without waiting for a background trip.
    _wiping = false;
    onLifecycle(_lifecycle);
  }

  void onLifecycle(AppLifecycleState state) {
    _lifecycle = state;
    if (_wiping || _disposed) return;
    downloader.setForeground(state == AppLifecycleState.resumed);
    if (state == AppLifecycleState.resumed) onConnected();
  }

  /// Safe callback for the committed inbox hook. No failure may change the
  /// acknowledgement of the already persisted message.
  void onMediaStored(Message row) {
    if (_disposed || !downloader.foreground || row.type != 'media') return;
    unawaited(scanMessages([row]).catchError((Object _) {}));
  }

  /// Called by ChatScreen after its current (timeline/thread) scope loads.
  /// Threads inherit the conversation id already carried by each message.
  Future<void> scanMessages(Iterable<Message> messages) async {
    for (final row in messages) {
      if (_disposed || !downloader.foreground) return;
      if (row.type != 'media' ||
          row.deleted ||
          row.createdAt.isBefore(now().subtract(const Duration(hours: 72)))) {
        continue;
      }
      final info = MediaInfo.tryDecode(row.body);
      if (info == null) continue;
      final context = await _context(row);
      if (context == null || _disposed || !downloader.foreground) continue;
      bool allowed() => _decision(row, info, context) == MediaAutoDecision.auto;
      if (!allowed()) continue;
      downloader.enqueue(
        info,
        priority: row.createdAt,
        allowed: allowed,
        // A queued row can be deleted or its sender removed from contacts
        // while another request owns the slots. Re-read before EVERY attempt.
        validate: () async {
          final current = await (db.select(
            db.messages,
          )..where((m) => m.id.equals(row.id))).getSingleOrNull();
          if (current == null || current.deleted) return false;
          final currentContext = await _context(current);
          return currentContext != null &&
              _decision(current, info, currentContext) ==
                  MediaAutoDecision.auto;
        },
      );
    }
  }

  MediaAutoDecision _decision(
    Message row,
    MediaInfo info,
    MediaConversationKind kind,
  ) => policy.decide(
    info,
    conversation: kind,
    now: now(),
    settings: settings.global,
    override: settings.overrideFor(row.conversationId),
    ownMessage: row.senderId == selfIdentity(),
    deleted: row.deleted,
    web: media.isWeb,
    budgetAvailable: media.canScheduleAutoDownload(info),
  );

  /// For a bubble's waiting/manual label without starting a request. Supply
  /// the same contact/group/channel classification as its ChatScreen.
  MediaAutoDecision decisionFor(
    Message row,
    MediaInfo info,
    MediaConversationKind kind,
  ) =>
      row.createdAt.isBefore(now().subtract(const Duration(hours: 72))) ||
          downloader.cancelledForSession(info.id) ||
          downloader.stoppedForSession(info.id)
      ? MediaAutoDecision.manual
      : _decision(row, info, kind);

  Future<MediaConversationKind?> _context(Message row) async {
    final conversation = await (db.select(
      db.conversations,
    )..where((c) => c.id.equals(row.conversationId))).getSingleOrNull();
    if (conversation == null) return null;
    if (conversation.type == 'group') {
      return conversation.spaceId == null
          ? MediaConversationKind.group
          : MediaConversationKind.spaceChannel;
    }
    final contact = await (db.select(
      db.contacts,
    )..where((c) => c.deviceId.equals(row.conversationId))).getSingleOrNull();
    return contact == null
        ? MediaConversationKind.directStranger
        : MediaConversationKind.directContact;
  }

  /// At most one bounded reconnect/resume scan at a time; no message table
  /// subscription, no unbounded restore pass. Newest rows get queue priority.
  void onConnected() => unawaited(scanRecent().catchError((Object _) {}));

  Future<void> scanRecent() {
    if (_disposed || !downloader.foreground) return Future<void>.value();
    return _scan ??= _scanRecent()
        .catchError((Object _) {})
        .whenComplete(() => _scan = null);
  }

  Future<void> _scanRecent() async {
    final rows =
        await (db.select(db.messages)
              ..where(
                (m) =>
                    m.type.equals('media') &
                    m.deleted.equals(false) &
                    m.createdAt.isBiggerOrEqualValue(
                      now().subtract(const Duration(hours: 72)),
                    ),
              )
              ..orderBy([(m) => OrderingTerm.desc(m.createdAt)]))
            .get();
    // Limit eligible queue entries, not SQL rows: already-local recent media
    // must not hide an older, still-live attachment behind a LIMIT clause.
    await scanMessages(rows);
  }

  Future<void> quiesceForWipe() async {
    _wiping = true;
    await downloader.clear();
    await _scan;
  }

  Future<void> dispose() async {
    _disposed = true;
    settings.removeListener(downloader.recheck);
    identityChanges?.removeListener(_onIdentityChanged);
    await downloader.clear();
    await _scan;
    downloader.dispose();
  }
}
