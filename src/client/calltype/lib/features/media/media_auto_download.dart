import 'dart:async';

import 'package:calltype_core/media/media_info.dart';
import 'package:flutter/foundation.dart';

import 'media_auto_settings.dart';
import 'media_service.dart';

export 'media_auto_settings.dart';

enum MediaAutoDecision { auto, manual }

enum MediaConversationKind {
  directContact,
  directStranger,
  group,
  spaceChannel,
}

/// Pure policy, shared by the inbox, chat scan and the waiting bubble.
class MediaAutoDownloadPolicy {
  const MediaAutoDownloadPolicy();

  MediaAutoDecision decide(
    MediaInfo info, {
    required MediaConversationKind conversation,
    required DateTime now,
    MediaAutoSettings settings = const MediaAutoSettings(),
    MediaAutoOverride? override,
    bool ownMessage = false,
    bool deleted = false,
    bool web = false,
    bool budgetAvailable = true,
  }) {
    if (deleted ||
        info.isDraft ||
        info.isExpired(now) ||
        info.size < 0 ||
        info.size > (web ? mediaMaxBytesWeb : mediaMaxBytes) ||
        !budgetAvailable ||
        override == MediaAutoOverride.manual) {
      return MediaAutoDecision.manual;
    }
    if (conversation == MediaConversationKind.directStranger &&
        !ownMessage &&
        !settings.strangers &&
        override != MediaAutoOverride.auto) {
      return MediaAutoDecision.manual;
    }
    if (info.kind == MediaKind.image &&
        !const {
          'image/jpeg',
          'image/png',
          'image/webp',
          'image/gif',
        }.contains(info.mime.toLowerCase())) {
      return MediaAutoDecision.manual;
    }
    final limit = settings.limit(info.kind);
    return limit > 0 && info.size <= limit
        ? MediaAutoDecision.auto
        : MediaAutoDecision.manual;
  }
}

class _QueuedMedia {
  _QueuedMedia(
    this.info,
    this.priority,
    this.allowed,
    this.sequence,
    this.validate, {
    this.gallery = false,
  });
  final MediaInfo info;
  final DateTime priority;
  final bool Function() allowed;
  final int sequence;
  final Future<bool> Function()? validate;
  final bool gallery;
  bool withdrawn = false;
  int failures = 0;
  DateTime? due;
  bool interrupted = false;
}

/// Foreground-only scheduler. Manual calls still use MediaService.download
/// directly; that service shares the in-flight Future across both paths.
/// Timers and the clock are fake_async compatible, with no polling loop.
class MediaAutoDownloader extends ChangeNotifier {
  MediaAutoDownloader({
    required this.media,
    DateTime Function()? now,
    bool foreground = false,
  }) : _now = now ?? DateTime.now,
       _foreground = foreground;

  static const maxConcurrent = 2;
  static const maxQueued = 50;
  static const retryDelays = [
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 10),
  ];
  final MediaService media;
  final DateTime Function() _now;
  final _pending = <String, _QueuedMedia>{};
  final _running = <String, _QueuedMedia>{};
  final _stopped = <String>{};
  final _cancelled = <String>{};
  Timer? _timer;
  bool _foreground;
  bool _disposed = false;
  int _sequence = 0;
  int _generation = 0;

  int get queuedCount => _pending.length;
  int get activeCount => _running.length;
  bool get foreground => _foreground;
  bool isWaiting(String id) => _pending.containsKey(id);
  bool cancelledForSession(String id) => _cancelled.contains(id);
  bool stoppedForSession(String id) => _stopped.contains(id);

  void enqueue(
    MediaInfo info, {
    DateTime? priority,
    bool Function()? allowed,
    Future<bool> Function()? validate,
  }) {
    final id = info.id;
    if (_disposed ||
        info.isDraft ||
        _cancelled.contains(id) ||
        _stopped.contains(id) ||
        _pending.containsKey(id) ||
        _running.containsKey(id)) {
      return;
    }
    final phase = media.downloadOf(id)?.phase;
    if (phase == MediaPhase.damaged || phase == MediaPhase.expired) return;
    final eligible = allowed ?? () => true;
    if (!eligible() || info.isExpired(_now()) || media.isLocal(info) == true) {
      return;
    }
    _pending[id] = _QueuedMedia(
      info,
      priority ?? _now(),
      eligible,
      _sequence++,
      validate,
    );
    _trim();
    _pump();
  }

  /// An image dwell is explicit browsing intent, even for a Manual chat or
  /// previously evicted file. Leaving withdraws pending work and retries, but
  /// a transfer already started may finish under the normal foreground limit.
  VoidCallback? enqueueGallery(MediaInfo info) {
    final id = info.id;
    if (_disposed ||
        info.kind != MediaKind.image ||
        info.isDraft ||
        info.size < 0 ||
        info.size > media.maxBytes ||
        info.isExpired(_now()) ||
        _cancelled.contains(id) ||
        _stopped.contains(id) ||
        _pending.containsKey(id) ||
        _running.containsKey(id) ||
        media.downloadOf(id) != null ||
        media.isLocal(info) != false ||
        !media.canAutoDownload(info)) {
      return null;
    }
    final item = _QueuedMedia(
      info,
      _now(),
      () => true,
      _sequence++,
      null,
      gallery: true,
    );
    _pending[id] = item;
    _trim();
    _pump();
    return () {
      item.withdrawn = true;
      if (identical(_pending[id], item)) {
        _pending.remove(id);
        // Route disposal may happen during a widget tree update.
        scheduleMicrotask(_pump);
      }
    };
  }

  int _newestFirst(_QueuedMedia a, _QueuedMedia b) {
    final byTime = b.priority.compareTo(a.priority);
    return byTime != 0 ? byTime : b.sequence.compareTo(a.sequence);
  }

  void _trim() {
    final sorted = _pending.values.toList()..sort(_newestFirst);
    for (final item in sorted.skip(maxQueued)) {
      _pending.remove(item.info.id);
    }
  }

  /// Cancel means manual for this media id for the remainder of this session.
  void cancel(String id) {
    _cancelled.add(id);
    _pending.remove(id);
    if (_running.containsKey(id)) {
      media.cancelAutomaticDownload(id, owner: this);
    }
    _pump();
  }

  void setForeground(bool foreground) {
    if (_disposed || _foreground == foreground) return;
    _foreground = foreground;
    if (!foreground) {
      _timer?.cancel();
      for (final item in _running.values) {
        item.interrupted = true;
        media.cancelAutomaticDownload(item.info.id, owner: this);
      }
    }
    _pump();
  }

  /// Reevaluate choices at run time, including queued items whose chat was
  /// switched to Manual while another transfer was using a slot.
  void recheck() {
    for (final item in _running.values.toList()) {
      if (!item.allowed()) {
        media.cancelAutomaticDownload(item.info.id, owner: this);
      }
    }
    _pump();
  }

  bool _terminal(String id) {
    final phase = media.downloadOf(id)?.phase;
    return phase == MediaPhase.damaged || phase == MediaPhase.expired;
  }

  void _pump() {
    _timer?.cancel();
    if (_disposed) return;
    _pending.removeWhere(
      (_, e) =>
          !e.allowed() ||
          e.info.isExpired(_now()) ||
          _cancelled.contains(e.info.id) ||
          _terminal(e.info.id) ||
          media.isLocal(e.info) == true,
    );
    if (_foreground) {
      final ready =
          _pending.values
              .where((e) => e.due == null || !e.due!.isAfter(_now()))
              .toList()
            ..sort(_newestFirst);
      for (final item in ready) {
        if (_running.length >= maxConcurrent) break;
        _pending.remove(item.info.id);
        _running[item.info.id] = item;
        unawaited(_attempt(item));
      }
      DateTime? earliest;
      for (final item in _pending.values) {
        final due = item.due;
        if (due != null &&
            due.isAfter(_now()) &&
            (earliest == null || due.isBefore(earliest))) {
          earliest = due;
        }
      }
      if (earliest != null) _timer = Timer(earliest.difference(_now()), _pump);
    }
    notifyListeners();
  }

  Future<void> _attempt(_QueuedMedia item) async {
    final id = item.info.id;
    var attempted = false;
    var owned = true;
    var valid = true;
    final generation = _generation;
    try {
      if (await item.validate?.call() == false) {
        valid = false;
        return;
      }
      if (generation != _generation ||
          !_foreground ||
          _disposed ||
          _cancelled.contains(id) ||
          !item.allowed()) {
        item.interrupted = !_foreground;
        return;
      }
      // A manual retry can finish while asynchronous preflight is running.
      // Its terminal result must win over the older scheduled retry.
      if (item.withdrawn || item.info.isExpired(_now()) || _terminal(id)) {
        return;
      }
      if (item.gallery
          ? !media.canAutoDownload(item.info)
          : !media.canScheduleAutoDownload(item.info)) {
        return;
      }
      attempted = true;
      owned = await media.downloadAutomatically(item.info, owner: this);
    } catch (_) {
      // MediaService reports transfer failures through downloadOf. A failing
      // injected storage seam must still release the scheduler slot.
    } finally {
      _running.remove(id);
      if (valid &&
          !item.withdrawn &&
          owned &&
          generation == _generation &&
          !_disposed &&
          !_cancelled.contains(id) &&
          item.allowed()) {
        final phase = media.downloadOf(id)?.phase;
        if (_terminal(id)) {
          _stopped.add(id);
        } else if (item.interrupted) {
          item.interrupted = false;
          _pending[id] = item;
        } else if (phase == MediaPhase.failed &&
            item.failures < retryDelays.length) {
          item.due = _now().add(retryDelays[item.failures++]);
          _pending[id] = item;
        } else if (attempted && phase != null) {
          // Exhausted failures cannot be reset by a reconnect scan. Retry is
          // now an explicit user action; damaged/expired never auto retry.
          _stopped.add(id);
        }
        _trim();
      }
      _pump();
    }
  }

  /// Stop before wiping local identity data; no queued media may reappear
  /// after deleteAllLocal. This is separate from a temporary lifecycle pause.
  Future<void> clear() async {
    _generation++;
    setForeground(false);
    _pending.clear();
    _cancelled.addAll(_running.keys);
    await Future.wait([
      for (final item in _running.values.toList())
        media.waitForDownload(item.info.id),
    ]);
    _stopped.clear();
    _cancelled.clear();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    for (final id in _running.keys) {
      media.cancelAutomaticDownload(id, owner: this);
    }
    _pending.clear();
    super.dispose();
  }
}
