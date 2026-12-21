import 'dart:async';
import 'dart:convert';

/// Device diagnostic log (spec 2026-12-21-call-ring-fix-and-bug-report, C2):
/// a rolling local record of the last [diagRetention] of calls, pushes, hub
/// connections and errors, so a field bug ("rings 3 s, then ends") can be
/// read from the phone it happened on. It leaves the device only inside a
/// bug report the user sends (C3).
///
/// WHY the API takes no free text: the log must never hold message text,
/// names, keys, tokens, SDP or addresses. Instead of scrubbing strings
/// afterwards, a value can only be a bool, a number or a short CODE
/// ([diagCode]); everything else is replaced or dropped before it is
/// written, and checked once more when a report is built.

/// How long an entry is kept.
const diagRetention = Duration(minutes: 15);

/// Where the lines live: files on io, localStorage on web, memory in tests.
/// A writer (`ui`, `bg` = Android background isolate) only ever appends to
/// its own files, so two isolates need no lock.
abstract class DiagStore {
  /// Appends [lines] (one JSON object each, no line break) of [writer].
  Future<void> append(String writer, List<String> lines, DateTime now);

  /// Every stored line of every writer, in no particular order.
  Future<List<String>> read();

  /// Removes what is older than [diagRetention] at [now], whether or not
  /// anything is being written. True while lines are still stored (the
  /// log then asks again later).
  Future<bool> prune(DateTime now);

  Future<void> clear();
}

class MemoryDiagStore implements DiagStore {
  final lines = <String>[];

  @override
  Future<void> append(String writer, List<String> lines, DateTime now) async =>
      this.lines.addAll(lines);

  @override
  Future<List<String>> read() async => List.of(lines);

  @override
  Future<bool> prune(DateTime now) async {
    final oldest = now.toUtc().subtract(diagRetention);
    lines.removeWhere((line) {
      final at = diagLineTime(line);
      return at == null || at.isBefore(oldest);
    });
    return lines.isNotEmpty;
  }

  @override
  Future<void> clear() async => lines.clear();
}

/// Call signal types the hub relays. WHY a list: the type and the hangup
/// payload come from the OTHER side of a call. A code-shaped check alone
/// lets a peer write any short word (a name, a file name) into this log
/// and from there into a bug report; only these words are ever stored.
const diagSignalTypes = {
  'offer',
  'answer',
  'ice-candidate',
  'hangup',
  'ringing',
  'cancelled',
  'unavailable',
};

/// What a `hangup` may say.
const diagHangupReasons = {'declined', 'busy'};

/// Push types of the notifications contract.
const diagPushTypes = {
  'message',
  'group_message',
  'incoming_call',
  'channel_post',
  'call_cancelled',
};

/// Error codes an exception text may contribute to the log: the hub's
/// `HubException` codes and the app's own call errors. Any other text of
/// an exception is dropped, however code-like it looks.
const diagErrorCodes = {
  'auditor_unavailable',
  'audit_recipient_missing',
  'business_conversation_required',
  'channel_archived',
  'device_list_stale',
  'fanout_too_many_devices',
  'fanout_unsupported_in_business_group',
  'group_call_bot',
  'group_call_business_unsupported',
  'group_call_elsewhere',
  'group_call_full',
  'group_call_not_found',
  'invalid_group_call_signal',
  'link_target_offline',
  'not_a_business_member',
  'not_a_group_member',
  'not_identity_device',
  'not_in_group_call',
  'not_own_device',
  'recipient_is_not_primary',
  'busy_in_group_call',
  'media_expired',
  'media_not_found',
  'media_quota_exceeded',
  'media_rate_limited',
  'media_too_large',
};

final _codeWord = RegExp(r'[a-z]+(?:_[a-z0-9]+)+');

/// The known error code named in [text], or null.
String? diagErrorCode(String text) {
  for (final match in _codeWord.allMatches(text)) {
    final word = match.group(0)!;
    if (diagErrorCodes.contains(word)) return word;
  }
  return null;
}

final _uuid = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final _handle = RegExp(r'^CT-([A-Z0-9]{4})-[A-Z0-9]{4}$', caseSensitive: false);
// What [Diag.id] and [Diag.call] produce (4 or 8 characters).
final _shortId = RegExp(r'^[0-9a-z]{4}([0-9a-z]{4})?$');
final _code = RegExp(r'^[A-Za-z][A-Za-z0-9]*([_.:-][A-Za-z0-9]+)*$');
final _longRun = RegExp(r'[A-Za-z0-9]{33,}');
final _hexColons = RegExp(r'^[0-9a-fA-F]*(:[0-9a-fA-F]*){2,}$');
final _frame = RegExp(
  r'^#\d+\s+(.+?)\s+\(((?:package|dart):[A-Za-z0-9_./-]{1,120}?)(?::(\d+))?(?::\d+)?\)$',
);
final _storedFrame = RegExp(
  r'^[A-Za-z0-9_.<>$]{1,80}@(package|dart):[A-Za-z0-9_./-]{1,120}(:\d+)?$',
);

/// [value] as something that may be written: a short code as it is, a full
/// UUID or user handle cut to 4 characters, anything else `invalid`.
String diagCode(String value) {
  if (_uuid.hasMatch(value)) return value.substring(0, 4).toLowerCase();
  final handle = _handle.firstMatch(value);
  if (handle != null) return handle.group(1)!.toLowerCase();
  if (_shortId.hasMatch(value)) return value;
  if (value.length <= 48 &&
      _code.hasMatch(value) &&
      !_longRun.hasMatch(value) &&
      !_hexColons.hasMatch(value)) {
    return value;
  }
  return 'invalid';
}

Object? _value(Object? value) => switch (value) {
  null => null,
  bool() || int() => value,
  double() => value.isFinite ? value : null,
  Duration() => value.inMilliseconds,
  Enum() => diagCode(value.name),
  String() => diagCode(value),
  _ => 'invalid',
};

/// What a bug report shows and sends.
class DiagSnapshot {
  const DiagSnapshot(this.lines, {this.from, this.to});

  /// Validated JSON lines, oldest first.
  final List<String> lines;
  final DateTime? from;
  final DateTime? to;

  int get bytes => lines.fold(0, (sum, line) => sum + line.length + 1);
}

class DiagLog {
  DiagLog({
    required String writer,
    required this.store,
    DateTime Function()? now,
    this.flushDelay = const Duration(milliseconds: 500),
    this.pruneEvery = const Duration(minutes: 1),
  }) : writer = diagCode(writer),
       _now = now ?? DateTime.now;

  final String writer;
  final DiagStore store;
  final DateTime Function() _now;
  final Duration flushDelay;

  /// How often stored lines past [diagRetention] are removed while any
  /// are stored. WHY a clock of its own: a quiet session writes nothing
  /// for hours, and removal that only ran on a write kept the old lines
  /// on disk all that time.
  final Duration pruneEvery;
  Timer? _pruneTimer;

  final _pending = <String>[];
  Future<void> _writing = Future.value();
  Timer? _timer;
  int _sequence = 0;
  int _lost = 0;

  /// Categories written at once: a crash or a killed background isolate
  /// right after a call event must not take the event with it.
  static const _urgent = {'call', 'ring', 'err'};

  void add(
    String category,
    String event,
    Map<String, Object?> fields, {
    List<String>? frames,
  }) {
    try {
      final data = <String, Object?>{};
      for (final entry in fields.entries.take(16)) {
        final value = _value(entry.value);
        if (value != null) data[diagCode(entry.key)] = value;
      }
      if (_lost > 0) {
        data['lost'] = _lost;
        _lost = 0;
      }
      final category_ = diagCode(category);
      _pending.add(
        jsonEncode({
          't': _now().toUtc().toIso8601String(),
          'i': writer,
          'n': ++_sequence,
          'c': category_,
          'e': diagCode(event),
          if (data.isNotEmpty) 'd': data,
          if (frames != null && frames.isNotEmpty) 'st': frames,
        }),
      );
      if (_pending.length > 500) {
        // The store is not taking lines: memory stays bounded.
        _lost += _pending.length - 500;
        _pending.removeRange(0, _pending.length - 500);
      }
      if (_urgent.contains(category_)) {
        _timer?.cancel();
        _timer = null;
        unawaited(flush());
      } else {
        _timer ??= Timer(flushDelay, () {
          _timer = null;
          unawaited(flush());
        });
      }
    } catch (_) {
      // The log never breaks what it observes.
      _lost++;
    }
  }

  /// An error with its stack. WHY no message: exception texts quote what
  /// failed to parse or send (a FormatException carries its input, a
  /// StateError may be one word of it), so only the type, a KNOWN error
  /// code the text names ([diagErrorCodes], such as `not_own_device`) and
  /// the code locations are kept.
  void addError(String where, Object error, [StackTrace? stack]) {
    var text = '';
    try {
      text = error.toString();
    } catch (_) {}
    final message = diagErrorCode(text);
    add('err', where, {
      'type': error.runtimeType.toString().replaceAll(
        RegExp('[^A-Za-z0-9_]'),
        '_',
      ),
      'msg': ?message,
    }, frames: stack == null ? null : diagFrames(stack));
  }

  /// Writes what is buffered. Never throws.
  Future<void> flush() {
    if (_pending.isEmpty) return _writing;
    final lines = List.of(_pending);
    _pending.clear();
    return _writing = _writing.then((_) async {
      try {
        await store.append(writer, lines, _now());
      } catch (_) {
        _lost += lines.length;
      }
      _pruneLater();
    });
  }

  void _pruneLater() {
    _pruneTimer ??= Timer(pruneEvery, () async {
      _pruneTimer = null;
      var more = false;
      try {
        more = await store.prune(_now());
      } catch (_) {}
      // Stops by itself once nothing is stored: no timer in an idle app.
      if (more || _pending.isNotEmpty) _pruneLater();
    });
  }

  /// Stops the timers (tests, a log that is replaced).
  void close() {
    _timer?.cancel();
    _timer = null;
    _pruneTimer?.cancel();
    _pruneTimer = null;
  }

  /// The log as a report may send it: only lines of the last
  /// [diagRetention] that pass the format check again, oldest first.
  Future<DiagSnapshot> snapshot() async {
    await flush();
    List<String> raw;
    try {
      await store.prune(_now());
      raw = await store.read();
    } catch (_) {
      raw = const [];
    }
    final now = _now().toUtc();
    final oldest = now.subtract(diagRetention);
    final kept = <(DateTime, String)>[];
    for (final line in raw) {
      final at = diagLineTime(line);
      // A line "from the future" (the clock was set back) has no place in
      // a window that ends now.
      if (at == null || at.isBefore(oldest) || at.isAfter(now)) continue;
      kept.add((at, line));
    }
    kept.sort((a, b) => a.$1.compareTo(b.$1));
    return DiagSnapshot(
      [for (final entry in kept) entry.$2],
      from: kept.isEmpty ? null : kept.first.$1,
      to: kept.isEmpty ? null : kept.last.$1,
    );
  }
}

/// Code locations of [stack]: `member@package:path.dart:line`, at most 20.
/// Lines in any other shape (web, obfuscated builds) are left out.
List<String> diagFrames(StackTrace stack) {
  final frames = <String>[];
  for (final line in stack.toString().split('\n')) {
    final match = _frame.firstMatch(line.trim());
    if (match == null) continue;
    var member = match.group(1)!.replaceAll(RegExp(r'[^A-Za-z0-9_.<>$]'), '_');
    if (member.length > 80) member = member.substring(0, 80);
    final lineNo = match.group(3);
    frames.add('$member@${match.group(2)}${lineNo == null ? '' : ':$lineNo'}');
    if (frames.length == 20) break;
  }
  return frames;
}

/// The time of a stored [line], or null when the line is not exactly what
/// [DiagLog.add] writes (a damaged file, a line cut by a kill): such a line
/// is never shown or sent.
DateTime? diagLineTime(String line) {
  if (line.length > 4000) return null;
  try {
    final decoded = jsonDecode(line);
    if (decoded is! Map<String, dynamic>) return null;
    const known = {'t', 'i', 'n', 'c', 'e', 'd', 'st'};
    if (decoded.keys.any((k) => !known.contains(k))) return null;
    final time = decoded['t'];
    if (time is! String || decoded['n'] is! int) return null;
    for (final key in const ['i', 'c', 'e']) {
      final value = decoded[key];
      if (value is! String || diagCode(value) != value) return null;
    }
    final data = decoded['d'];
    if (data != null) {
      if (data is! Map<String, dynamic>) return null;
      for (final entry in data.entries) {
        if (diagCode(entry.key) != entry.key) return null;
        final value = entry.value;
        if (value is bool || value is num) continue;
        if (value is! String || diagCode(value) != value) return null;
        // Values that come from a peer or an exception: the lists again,
        // so a line written by an older build is not sent either.
        if (entry.key == 'reason' &&
            value != 'other' &&
            !diagHangupReasons.contains(value)) {
          return null;
        }
        if (entry.key == 'msg' && !diagErrorCodes.contains(value)) {
          return null;
        }
      }
    }
    final frames = decoded['st'];
    if (frames != null) {
      if (frames is! List || frames.length > 20) return null;
      for (final frame in frames) {
        if (frame is! String || !_storedFrame.hasMatch(frame)) return null;
      }
    }
    return DateTime.parse(time).toUtc();
  } catch (_) {
    return null;
  }
}

/// The app's log. Static so every layer (and the background isolate) can
/// write without being handed an object; a no-op until [open] ran.
abstract final class Diag {
  static DiagLog? _log;

  static DiagLog? get current => _log;

  static void open(DiagLog? log) => _log = log;

  static void log(
    String category,
    String event, [
    Map<String, Object?> fields = const {},
  ]) => _log?.add(category, event, fields);

  static void error(String where, Object error, [StackTrace? stack]) =>
      _log?.addError(where, error, stack);

  static Future<void> flush() => _log?.flush() ?? Future.value();

  /// [value] when it is one of the [known] words, else `other`: for text
  /// that arrives from outside (a peer's signal, a push, a platform).
  static String oneOf(Object? value, Set<String> known) =>
      value is String && known.contains(value) ? value : 'other';

  /// First 4 characters of a device, group or conversation id (a full
  /// UUID) or of a user handle; `invalid` for anything else.
  ///
  /// WHY the whole value is checked before it is cut: ids arrive from
  /// outside (a peer's signal, a push). "First characters of whatever
  /// came" would put the start of a name or a file name into the log
  /// (review 2 of 1.9.0).
  static String? id(String? value) {
    if (value == null || value.isEmpty) return null;
    if (_uuid.hasMatch(value) || _handle.hasMatch(value)) {
      return diagCode(value);
    }
    return 'invalid';
  }

  /// First 8 characters of a call id: enough to match the same call in the
  /// logs of both phones, too little to be the id. Only of a full UUID
  /// (every Jay client creates call ids as UUIDs); the server also relays
  /// other text of up to 64 characters as a call id, which is `invalid`
  /// here, see [id].
  static String? call(String? value) {
    if (value == null || value.isEmpty) return null;
    if (!_uuid.hasMatch(value)) return 'invalid';
    return value.substring(0, 8).toLowerCase();
  }
}
