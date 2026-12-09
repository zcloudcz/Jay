// ---------------------------------------------------------------------------
// guards.dart - AGENT_ALLOW, the client-side rate limit and the audit log
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.2.
// ---------------------------------------------------------------------------

import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart' show restrictMode;

import 'methods.dart';

/// `AGENT_ALLOW`: comma-separated method patterns. `*` allows everything,
/// `noun.*` everything under `noun.` (`spaces.*` includes
/// `spaces.members.add`), anything else is an exact method name.
class AllowList {
  AllowList(Iterable<String> patterns)
    : patterns = [
        for (final p in patterns)
          if (p.trim().isNotEmpty) p.trim(),
      ] {
    for (final p in this.patterns) {
      if (!agentMethods.any((m) => _matches(p, m.name))) {
        // A typo would silently allow nothing (or, worse, the operator
        // believes something is allowed); refuse to start instead.
        throw FormatException('AGENT_ALLOW: "$p" matches no method');
      }
    }
  }

  /// Parses the environment value; null or empty = the default.
  factory AllowList.parse(String? value) {
    if (value == null || value.trim().isEmpty) {
      return AllowList(defaultAgentAllow);
    }
    return AllowList(value.split(','));
  }

  final List<String> patterns;

  static bool _matches(String pattern, String method) {
    if (pattern == '*') return true;
    if (pattern.endsWith('.*')) {
      return method.startsWith(pattern.substring(0, pattern.length - 1));
    }
    return pattern == method;
  }

  bool allows(String method) => patterns.any((p) => _matches(p, method));
}

/// 60 mutating and 10 management calls per minute per token (section 2.2),
/// as sliding windows.
class RateLimiter {
  RateLimiter({
    this.mutatingPerMinute = 60,
    this.managementPerMinute = 10,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final int mutatingPerMinute;
  final int managementPerMinute;
  final DateTime Function() _now;
  final _mutating = <String, List<DateTime>>{};
  final _management = <String, List<DateTime>>{};

  static const _window = Duration(minutes: 1);

  /// Records a call of [cls] by the token [key]; false = over the limit
  /// (nothing recorded then).
  bool take(String key, MethodClass cls) {
    if (!cls.mutating) return true;
    final now = _now();
    List<DateTime> fresh(Map<String, List<DateTime>> m) =>
        (m[key] ??= [])..removeWhere((t) => now.difference(t) >= _window);
    final mut = fresh(_mutating);
    final mgmt = fresh(_management);
    if (mut.length >= mutatingPerMinute) return false;
    if (cls == MethodClass.manage && mgmt.length >= managementPerMinute) {
      return false;
    }
    mut.add(now);
    if (cls == MethodClass.manage) mgmt.add(now);
    return true;
  }

  /// Forgets a token (it died).
  void forget(String key) {
    _mutating.remove(key);
    _management.remove(key);
  }
}

/// One audit line (section 2.2): time, token kind, run id, method, target
/// ids, result code. NEVER message text, canvas text, file content or keys:
/// the line is built from ids only, never from the params map.
class AuditEntry {
  const AuditEntry({
    required this.at,
    required this.tokenKind,
    required this.method,
    required this.targets,
    required this.result,
    this.runId,
  });

  final DateTime at;
  final String tokenKind;
  final String? runId;
  final String method;
  final List<String> targets;

  /// `ok` or the Jay error code (`out_of_scope`, `space_full`, ...).
  final String result;

  String toLine() => jsonEncode({
    'at': at.toUtc().toIso8601String(),
    'token': tokenKind,
    'run': ?runId,
    'method': method,
    'targets': targets,
    'result': result,
  });
}

abstract interface class AuditSink {
  Future<void> write(AuditEntry entry);
}

/// `state/agent-audit.log`, mode 600, append only.
class FileAuditLog implements AuditSink {
  FileAuditLog(this.path);

  final String path;
  Future<void> _tail = Future.value();
  bool _created = false;

  @override
  Future<void> write(AuditEntry entry) {
    final next = _tail.then((_) async {
      final file = File(path);
      if (!_created && !await file.exists()) {
        await file.parent.create(recursive: true);
        await file.writeAsString('');
        await restrictMode(path);
      }
      _created = true;
      await file.writeAsString(
        '${entry.toLine()}\n',
        mode: FileMode.append,
        flush: true,
      );
    });
    _tail = next.catchError((Object _) {});
    return next;
  }
}

/// In-memory sink (tests, embedding without a state dir).
class MemoryAuditLog implements AuditSink {
  final entries = <AuditEntry>[];

  @override
  Future<void> write(AuditEntry entry) async => entries.add(entry);
}
