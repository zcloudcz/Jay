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
/// Bounds: a segment is closed at [segmentBytes]; a writer's oldest
/// segments go when it is over its budget; any segment not written for
/// [diagRetention] goes (every line in it is older than that).
class FileDiagStore implements DiagStore {
  FileDiagStore(
    this._directory, {
    this.segmentBytes = 128 * 1024,
    Map<String, int>? budgets,
    this.defaultBudget = 128 * 1024,
  }) : budgets = budgets ?? const {'ui': 1536 * 1024, 'bg': 384 * 1024};

  final Future<Directory> Function() _directory;
  final int segmentBytes;

  /// Bytes per writer; together about 2 MiB.
  final Map<String, int> budgets;
  final int defaultBudget;

  static final _name = RegExp(r'^([A-Za-z0-9_]{1,16})-(\d{1,16})\.jsonl$');

  final _current = <String, File>{};
  final _size = <String, int>{};

  @override
  Future<void> append(String writer, List<String> lines, DateTime now) async {
    if (lines.isEmpty) return;
    final directory = await _directory();
    await directory.create(recursive: true);
    final text = '${lines.join('\n')}\n';
    var file = _current[writer];
    // A new run starts its own segment: the previous run may have been
    // killed in the middle of a line.
    if (file == null || (_size[writer] ?? 0) + text.length > segmentBytes) {
      var start = now.millisecondsSinceEpoch;
      while (File(_path(directory, writer, start)).existsSync()) {
        start++;
      }
      file = File(_path(directory, writer, start));
      _current[writer] = file;
      _size[writer] = 0;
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
        final stat = await entity.stat();
        if (now.difference(stat.modified) > diagRetention) {
          await entity.delete();
        } else if (match.group(1) == writer) {
          own.add((int.parse(match.group(2)!), entity, stat.size));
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
    final directory = await _directory();
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

/// App-private storage (not the documents folder a user or a file manager
/// sees). path_provider also works in the firebase_messaging background
/// isolate, which registers the plugins.
DiagStore createDiagStore() => FileDiagStore(() async {
  final base = await getApplicationSupportDirectory();
  return Directory('${base.path}${Platform.pathSeparator}diag');
});
