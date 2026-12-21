import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'diag.dart';

/// The diagnostic log on disk: a ring of segment files
/// `<writer>-<start ms>.jsonl` in one directory.
///
/// WHY files and not the app database: the Android background isolate and
/// the UI isolate both write, and a failing or locked database is one of
/// the things the log has to record. A writer appends only to its own
/// newest segment, so nothing is shared and nothing is locked.
///
/// Bounds: a segment is closed at [segmentBytes] or when it is
/// [segmentAge] old; a writer's oldest segments go when it is over its
/// budget; a segment goes as soon as its FIRST line is older than
/// [diagRetention].
///
/// WHY by age and by the name, not by the modification time (review 1 of
/// 1.9.0): a quiet session appends a line now and then to the same small
/// segment, which kept its modification time fresh and hours of old lines
/// with it. A segment now holds at most [segmentAge] of lines and its name
/// says when it began, so nothing older than the retention stays on disk;
/// the price is that the oldest [segmentAge] of the window may already be
/// gone.
class FileDiagStore implements DiagStore {
  FileDiagStore(
    this._directory, {
    this.segmentBytes = 128 * 1024,
    this.segmentAge = const Duration(seconds: 30),
    Map<String, int>? budgets,
    this.defaultBudget = 128 * 1024,
  }) : budgets = budgets ?? const {'ui': 1536 * 1024, 'bg': 384 * 1024};

  final Future<Directory> Function() _directory;
  final int segmentBytes;
  final Duration segmentAge;

  /// Bytes per writer; together about 2 MiB.
  final Map<String, int> budgets;
  final int defaultBudget;

  static final _name = RegExp(r'^([A-Za-z0-9_]{1,16})-(\d{1,16})\.jsonl$');

  final _current = <String, File>{};
  final _size = <String, int>{};
  final _started = <String, DateTime>{};

  @override
  Future<void> append(String writer, List<String> lines, DateTime now) async {
    if (lines.isEmpty) return;
    final directory = await _directory();
    await directory.create(recursive: true);
    final text = '${lines.join('\n')}\n';
    var file = _current[writer];
    // A new run starts its own segment: the previous run may have been
    // killed in the middle of a line.
    final started = _started[writer];
    if (file == null ||
        started == null ||
        (_size[writer] ?? 0) + text.length > segmentBytes ||
        now.difference(started) >= segmentAge ||
        now.isBefore(started)) {
      // Named after its first line (written a moment before this call).
      final first = diagLineTime(lines.first);
      final begin = first != null && first.isBefore(now) ? first : now;
      var start = begin.millisecondsSinceEpoch;
      while (File(_path(directory, writer, start)).existsSync()) {
        start++;
      }
      file = File(_path(directory, writer, start));
      _current[writer] = file;
      _size[writer] = 0;
      _started[writer] = now;
      await _prune(directory, writer, now, keep: file.path);
    }
    await file.writeAsString(text, mode: FileMode.append, flush: true);
    _size[writer] = (_size[writer] ?? 0) + text.length;
  }

  String _path(Directory directory, String writer, int start) =>
      '${directory.path}${Platform.pathSeparator}$writer-$start.jsonl';

  Future<void> _prune(
    Directory directory,
    String writer,
    DateTime now, {
    required String keep,
  }) async {
    final own = <(int, File, int)>[];
    await for (final entity in directory.list()) {
      if (entity is! File || entity.path == keep) continue;
      final match = _name.firstMatch(entity.uri.pathSegments.last);
      if (match == null) continue;
      try {
        final start = int.parse(match.group(2)!);
        if (_expired(start, now)) {
          await entity.delete();
        } else if (match.group(1) == writer) {
          own.add((start, entity, (await entity.stat()).size));
        }
      } catch (_) {
        // Another isolate removed it first.
      }
    }
    own.sort((a, b) => b.$1.compareTo(a.$1));
    // The segment about to be written counts with its full size.
    var total = segmentBytes;
    final budget = budgets[writer] ?? defaultBudget;
    for (final (_, file, size) in own) {
      total += size;
      if (total <= budget) continue;
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  /// A segment that began before the window, or in a future the clock has
  /// left since (it was set back): no line of it can be in a report.
  bool _expired(int startMs, DateTime now) {
    final age = now.millisecondsSinceEpoch - startMs;
    return age > diagRetention.inMilliseconds ||
        age < -segmentAge.inMilliseconds;
  }

  @override
  Future<bool> prune(DateTime now) async {
    final directory = await _directory();
    if (!await directory.exists()) return false;
    var left = false;
    await for (final entity in directory.list()) {
      if (entity is! File) continue;
      final match = _name.firstMatch(entity.uri.pathSegments.last);
      if (match == null) continue;
      if (!_expired(int.parse(match.group(2)!), now)) {
        left = true;
        continue;
      }
      try {
        await entity.delete();
      } catch (_) {
        // Another isolate removed it first.
      }
      // The own open segment went: the next line starts a new one.
      _current.removeWhere((writer, file) {
        if (file.path != entity.path) return false;
        _size.remove(writer);
        _started.remove(writer);
        return true;
      });
    }
    return left;
  }

  @override
  Future<List<String>> read() async {
    final directory = await _directory();
    if (!await directory.exists()) return const [];
    final lines = <String>[];
    await for (final entity in directory.list()) {
      if (entity is! File || !_name.hasMatch(entity.uri.pathSegments.last)) {
        continue;
      }
      try {
        lines.addAll(
          (await entity.readAsString()).split('\n').where((l) => l.isNotEmpty),
        );
      } catch (_) {
        // Unreadable or half-written: the other segments still count.
      }
    }
    return lines;
  }

  @override
  Future<void> clear() async {
    _current.clear();
    _size.clear();
    _started.clear();
    final directory = await _directory();
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

/// App-private CACHE storage (not the documents folder a user or a file
/// manager sees). path_provider also works in the firebase_messaging
/// background isolate, which registers the plugins.
///
/// WHY the cache directory and not application support (review 3 of
/// 1.9.0): the log is local only and leaves the device only through
/// "Report a bug". Application support is part of Android's automatic
/// cloud backup and device transfer and of iCloud and computer backups
/// of an iPhone, which would copy the log off the device; the cache
/// directory is in none of them (Android `cacheDir`, iOS and macOS
/// `Library/Caches`). The price: the system may clear a cache when
/// storage runs out, which a log of the last 15 minutes can afford.
DiagStore createDiagStore() => FileDiagStore(diagDirectory);

/// See [createDiagStore]. [cache] is injected by tests.
Future<Directory> diagDirectory({Future<Directory> Function()? cache}) async {
  final base = await (cache ?? getApplicationCacheDirectory)();
  return Directory('${base.path}${Platform.pathSeparator}diag');
}
