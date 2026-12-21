import 'package:web/web.dart' as web;

import 'diag.dart';

/// The diagnostic log in a browser: no file system, so the lines of the tab
/// live in memory and are mirrored into localStorage (survives a reload).
/// One key per writer, capped at [maxBytes]; the oldest lines go first.
class WebDiagStore implements DiagStore {
  WebDiagStore({this.maxBytes = 512 * 1024});

  final int maxBytes;
  static const _prefix = 'jay.diag.';
  final _lines = <String, List<String>>{};

  List<String> _load(String writer) => _lines.putIfAbsent(writer, () {
    try {
      final stored = web.window.localStorage.getItem('$_prefix$writer');
      if (stored == null) return [];
      return stored.split('\n').where((l) => l.isNotEmpty).toList();
    } catch (_) {
      return [];
    }
  });

  @override
  Future<void> append(String writer, List<String> lines, DateTime now) async {
    _load(writer).addAll(lines);
    _trim(writer, now);
  }

  /// Drops expired lines of [writer] and what is over the budget, then
  /// mirrors the rest. True while lines are left.
  bool _trim(String writer, DateTime now) {
    final all = _load(writer);
    final oldest = now.toUtc().subtract(diagRetention);
    all.removeWhere((line) {
      final at = diagLineTime(line);
      return at == null || at.isBefore(oldest);
    });
    var size = all.fold(0, (sum, line) => sum + line.length + 1);
    while (size > maxBytes && all.isNotEmpty) {
      size -= all.removeAt(0).length + 1;
    }
    try {
      if (all.isEmpty) {
        web.window.localStorage.removeItem('$_prefix$writer');
      } else {
        web.window.localStorage.setItem('$_prefix$writer', all.join('\n'));
      }
    } catch (_) {
      // Private mode or a full quota: the lines stay in memory.
    }
    return all.isNotEmpty;
  }

  @override
  Future<bool> prune(DateTime now) async {
    _load('ui');
    var left = false;
    for (final writer in _lines.keys.toList()) {
      if (_trim(writer, now)) left = true;
    }
    return left;
  }

  @override
  Future<List<String>> read() async => List.of(_load('ui'));

  @override
  Future<void> clear() async {
    _lines.clear();
    try {
      web.window.localStorage.removeItem('${_prefix}ui');
    } catch (_) {}
  }
}

DiagStore createDiagStore() => WebDiagStore();
