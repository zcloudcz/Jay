import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show GZipEncoder;

import '../../core/app_version.dart';
import '../../core/diag/diag.dart';

/// "Report a bug" (spec 2026-12-21-call-ring-fix-and-bug-report, C3): the
/// logic behind the screen. Builds one file from the device diagnostic log
/// and the user's note and sends it as an ordinary end-to-end encrypted
/// file message to the support bot. No server change: the server sees an
/// encrypted media message like any other.

/// The Jay support bot. A build can point somewhere else with
/// `--dart-define=SUPPORT_HANDLE=CT-....`.
const supportHandle = String.fromEnvironment(
  'SUPPORT_HANDLE',
  defaultValue: 'CT-96NG-BRG4',
);

/// Longest note that is sent; the screen limits its field to this.
const bugReportNoteMax = 4000;

/// A report as the screen shows it before anything is sent. Everything the
/// user is told ("what will be sent") is read from here, and [bytes] is
/// exactly what goes out: the preview and the file cannot differ.
class BugReport {
  const BugReport({
    required this.name,
    required this.bytes,
    required this.json,
    required this.note,
    required this.events,
    required this.logBytes,
    required this.from,
    required this.to,
    required this.appVersion,
    required this.platform,
    required this.osVersion,
    this.deviceModel = '',
  });

  /// `jay-report-<utc>.json.gz`: no name, handle or device id in it.
  final String name;

  /// The gzip file that is sent or shared.
  final Uint8List bytes;

  /// The uncompressed content, for "show what is sent".
  final String json;
  final String note;

  /// Log entries in the report and their size before compression.
  final int events;
  final int logBytes;

  /// Time range of the log entries (null: the log is empty).
  final DateTime? from;
  final DateTime? to;
  final String appVersion;
  final String platform;
  final String osVersion;

  /// Hardware model code (`samsung_SM-G991B`, `iPhone14_5`); empty on web
  /// and where the platform gives none. Never the device's name.
  final String deviceModel;
}

enum BugReportResult {
  /// Handed to the encrypted send pipeline (shown in the support chat; an
  /// offline device sends it when it is back online).
  queued,

  /// A report was sent less than a minute ago.
  tooSoon,

  /// The support handle cannot be resolved to the support bot right now
  /// (offline, unknown handle, not a bot, or this device itself).
  supportUnavailable,

  /// The send failed. The screen offers Share; it is never automatic.
  failed,
}

class BugReportService {
  BugReportService({
    required Future<DiagSnapshot> Function() snapshot,
    required Future<Map<String, dynamic>> Function(String handle) findByHandle,
    required Future<void> Function(String deviceId, String handle)
    openConversation,
    required Future<void> Function(
      String deviceId,
      String name,
      Uint8List bytes,
    )
    sendFile,
    required String selfDeviceId,
    required this.platform,
    required this.osVersion,
    this.deviceModel = '',
    this.handle = supportHandle,
    DateTime Function()? now,
  }) : _snapshot = snapshot,
       _findByHandle = findByHandle,
       _openConversation = openConversation,
       _sendFile = sendFile,
       _selfDeviceId = selfDeviceId,
       _now = now ?? DateTime.now;

  final Future<DiagSnapshot> Function() _snapshot;
  final Future<Map<String, dynamic>> Function(String handle) _findByHandle;
  final Future<void> Function(String deviceId, String handle) _openConversation;
  final Future<void> Function(String deviceId, String name, Uint8List bytes)
  _sendFile;
  final String _selfDeviceId;
  final DateTime Function() _now;

  /// Coarse platform name (`android`, `iOS`, `web`, ...) and the OS version
  /// string. No device name, serial or browser user agent.
  final String platform;
  final String osVersion;

  /// See [BugReport.deviceModel].
  final String deviceModel;
  final String handle;

  static const minInterval = Duration(minutes: 1);
  DateTime? _lastSent;

  BugReport? _frozen;

  /// The log of the report in the making and when it was taken.
  DiagSnapshot? _log;
  DateTime? _taken;

  /// Freezes the log and builds the file. Nothing leaves the device here.
  ///
  /// The log is frozen by the FIRST call and stays until the report was
  /// sent; this service lives as long as one visit of the screen. The
  /// same note gives the SAME report, byte for byte (review 2 of 1.9.0:
  /// preview, Share and Send each built its own file). A changed note
  /// gives a new file around the same log, name and time: a note edited
  /// after the preview took a new snapshot, and events logged meanwhile
  /// left the device without the user having seen the changed size and
  /// range (review 3). What the screen showed about the log stays true
  /// whatever is typed afterwards.
  Future<BugReport> prepare(String note) async {
    final text = note.trim().length > bugReportNoteMax
        ? note.trim().substring(0, bugReportNoteMax)
        : note.trim();
    final frozen = _frozen;
    if (frozen != null && frozen.note == text) return frozen;
    final log = _log ??= await _snapshot();
    final now = _taken ??= _now().toUtc();
    final os = osVersion.length > 120 ? osVersion.substring(0, 120) : osVersion;
    final json = jsonEncode({
      'v': 1,
      'created': now.toIso8601String(),
      'app': {'version': appVersion, 'platform': platform},
      'os': os,
      if (deviceModel.isNotEmpty) 'device': deviceModel,
      'range': {
        'from': log.from?.toIso8601String(),
        'to': log.to?.toIso8601String(),
      },
      // The user's own words: the one free text in a report.
      'text': text,
      'log': [for (final line in log.lines) jsonDecode(line)],
    });
    final stamp = now
        .toIso8601String()
        .substring(0, 19)
        .replaceAll(RegExp('[-:]'), '');
    return _frozen = BugReport(
      name: 'jay-report-${stamp}Z.json.gz',
      bytes: Uint8List.fromList(GZipEncoder().encodeBytes(utf8.encode(json))),
      json: json,
      note: text,
      events: log.lines.length,
      logBytes: log.bytes,
      from: log.from,
      to: log.to,
      appVersion: appVersion,
      platform: platform,
      osVersion: os,
      deviceModel: deviceModel,
    );
  }

  /// Sends [report] to the support bot. Never throws.
  Future<BugReportResult> send(BugReport report) async {
    final last = _lastSent;
    if (last != null && _now().difference(last) < minInterval) {
      return BugReportResult.tooSoon;
    }
    final String deviceId;
    try {
      final found = await _findByHandle(handle);
      final id = found['deviceId'];
      // Fail closed: the report goes to the support BOT with exactly this
      // handle, or nowhere.
      if (id is! String ||
          id.isEmpty ||
          id.toLowerCase() == _selfDeviceId.toLowerCase() ||
          found['isBot'] != true ||
          '${found['userHandle']}'.toUpperCase() != handle.toUpperCase()) {
        return BugReportResult.supportUnavailable;
      }
      deviceId = id;
    } catch (_) {
      return BugReportResult.supportUnavailable;
    }
    try {
      await _openConversation(deviceId, handle);
      await _sendFile(deviceId, report.name, report.bytes);
    } catch (e, stack) {
      Diag.error('bug_report_send_failed', e, stack);
      return BugReportResult.failed;
    }
    _lastSent = _now();
    _frozen = null;
    _log = null;
    _taken = null;
    Diag.log('app', 'bug_report_queued', {'events': report.events});
    return BugReportResult.queued;
  }
}
