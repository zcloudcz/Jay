import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'attachment.dart';

/// Intake of Jay bug reports for a SUPPORT bot (app spec
/// 2026-12-21-call-ring-fix-and-bug-report, C3).
///
/// WHY it exists: a bridge answers only its owners; everybody else is
/// dropped before a byte is decrypted. The app's "Report a bug" sends its
/// file to the support bot from ANY user, so their reports vanished
/// behind a silent ack. With an intake the runtime decrypts a refused
/// sender's 1:1 message, and keeps it only when it is exactly a report
/// file; the file is written to [directory] and nothing else happens.
///
/// What a stranger can NOT do through it: start a turn, reach the agent
/// or a tool, get any answer, store a file that is not a report (name,
/// size, gzip and JSON shape are checked), store it under a name of
/// their choosing, or fill the disk (per-sender and total limits, oldest
/// files removed).
class BugReportIntake {
  BugReportIntake({
    required this.directory,
    this.maxBytes = 4 * 1024 * 1024,
    this.maxUnpackedBytes = 32 * 1024 * 1024,
    this.reportsPerSenderPerHour = 6,
    this.messagesPerSenderPerHour = 40,
    this.reportsPerHour = 120,
    this.maxFiles = 500,
    this.maxSenders = 10000,
    this.onReceived,
    DateTime Function()? now,
    void Function(String)? log,
  }) : _now = now ?? DateTime.now,
       _log = log ?? ((_) {});

  /// Where reports are stored (created on first use, owner-only).
  final String directory;

  /// Largest report file (the app's log is capped near 2 MiB before gzip).
  final int maxBytes;

  /// Largest content after gunzip: a small file must not unpack into
  /// gigabytes.
  final int maxUnpackedBytes;
  final int reportsPerSenderPerHour;

  /// Messages of one refused sender that are decrypted per hour to look
  /// for a report (the report itself, the first messages of a new chat).
  final int messagesPerSenderPerHour;
  final int reportsPerHour;
  final int maxFiles;

  /// Refused senders remembered within one hour (the rate limit table).
  final int maxSenders;

  /// Called after a report was stored, with the sender identity cut to 4
  /// characters (the same cut the report itself uses).
  final void Function(File file, String sender)? onReceived;
  final DateTime Function() _now;
  final void Function(String) _log;

  /// The app's `jay-report-<utc>.json.gz` (bug_report.dart).
  static final reportName = RegExp(r'^jay-report-\d{8}T\d{6}Z\.json\.gz$');

  final _looked = <String, List<DateTime>>{};
  final _stored = <String, List<DateTime>>{};
  int _sequence = 0;

  int _recent(Map<String, List<DateTime>> log, String key) {
    final since = _now().subtract(const Duration(hours: 1));
    final times = log[key];
    if (times == null) return 0;
    times.removeWhere((t) => t.isBefore(since));
    if (times.isEmpty) log.remove(key);
    return times.length;
  }

  /// Before decryption: may one more message of the refused sender
  /// [identity] be decrypted to see whether it is a report? Counts it.
  bool admit(String identity) {
    identity = identity.toLowerCase();
    if (_recent(_looked, identity) >= messagesPerSenderPerHour) return false;
    // Bound the table itself: identities are free to make.
    if (_looked.length >= maxSenders && !_looked.containsKey(identity)) {
      // Entries are otherwise removed only when their own sender comes
      // back, so identities that wrote once stayed for good and a
      // long-running bot ended up refusing every NEW sender (review 3 of
      // 1.9.0). Everything older than the hour goes first; the cap then
      // only holds against that many senders within one hour.
      for (final key in _looked.keys.toList()) {
        _recent(_looked, key);
      }
      if (_looked.length >= maxSenders) return false;
    }
    (_looked[identity] ??= []).add(_now());
    return true;
  }

  /// A report by its outside: the app's file name, a plain file, a size
  /// inside the limit.
  bool isReport(BotAttachment attachment) =>
      reportName.hasMatch(attachment.name) &&
      attachment.size > 0 &&
      attachment.size <= maxBytes;

  /// Downloads, checks and stores the report of [identity]. Null when it
  /// was refused (limits, not a report inside). Never throws.
  Future<File?> receive(String identity, BotAttachment attachment) async {
    identity = identity.toLowerCase();
    final sender = identity.length <= 4 ? identity : identity.substring(0, 4);
    if (!isReport(attachment)) return null;
    var all = 0;
    for (final key in _stored.keys.toList()) {
      all += _recent(_stored, key);
    }
    if (_recent(_stored, identity) >= reportsPerSenderPerHour ||
        all >= reportsPerHour) {
      _log('Bug report from $sender refused: too many in the last hour.');
      return null;
    }
    // Counted before the download: a failing one is not free to repeat.
    (_stored[identity] ??= []).add(_now());
    File? part;
    try {
      final dir = Directory(directory);
      await dir.create(recursive: true);
      if (!Platform.isWindows) {
        await Process.run('chmod', ['700', dir.path]);
      }
      final stamp = _now()
          .toUtc()
          .toIso8601String()
          .substring(0, 19)
          .replaceAll(RegExp('[-:]'), '');
      final safeSender = sender.replaceAll(RegExp('[^a-z0-9]'), '_');
      final name = '${stamp}Z-$safeSender-${++_sequence}.json.gz';
      part = await attachment.saveTo(
        '${dir.path}${Platform.pathSeparator}.$name.check',
        maxBytes: maxBytes,
      );
      if (!await _isReportFile(part)) {
        _log('Bug report from $sender refused: not a Jay report file.');
        await part.delete();
        return null;
      }
      if (!Platform.isWindows) {
        await Process.run('chmod', ['600', part.path]);
      }
      final file = await part.rename(
        '${dir.path}${Platform.pathSeparator}$name',
      );
      part = null;
      await _prune(dir);
      _log('Bug report from $sender stored: ${file.path}');
      try {
        onReceived?.call(file, sender);
      } catch (_) {}
      return file;
    } catch (e) {
      _log('Bug report from $sender failed: ${e.runtimeType}');
      try {
        if (part != null && await part.exists()) await part.delete();
      } catch (_) {}
      return null;
    }
  }

  /// gzip of one JSON object in the app's report shape. Only the shape:
  /// the content is the sender's and is treated as untrusted text by
  /// whoever reads the file.
  Future<bool> _isReportFile(File file) async {
    try {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.openRead().transform(gzip.decoder)) {
        bytes.add(chunk);
        if (bytes.length > maxUnpackedBytes) return false;
      }
      final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
      return decoded is Map &&
          decoded['v'] == 1 &&
          decoded['app'] is Map &&
          decoded['log'] is List &&
          decoded['text'] is String;
    } catch (_) {
      return false;
    }
  }

  static final _storedName = RegExp(
    r'^\d{8}T\d{6}Z-[a-z0-9_]{1,4}-\d+\.json\.gz$',
  );

  /// The stored reports, oldest first.
  Future<List<File>> list() async {
    final dir = Directory(directory);
    if (!await dir.exists()) return const [];
    final files = <File>[
      await for (final entity in dir.list())
        if (entity is File &&
            _storedName.hasMatch(entity.uri.pathSegments.last))
          entity,
    ];
    files.sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  Future<void> _prune(Directory dir) async {
    final files = await list();
    for (var i = 0; i < files.length - maxFiles; i++) {
      try {
        await files[i].delete();
      } catch (_) {}
    }
  }
}
