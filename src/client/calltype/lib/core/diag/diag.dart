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
  Future<void> clear() async => lines.clear();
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
  }) : writer = diagCode(writer),
       _now = now ?? DateTime.now;

  final String writer;
  final DiagStore store;
  final DateTime Function() _now;
  final Duration flushDelay;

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
  /// failed to parse or send (a FormatException carries its input), so
  /// only the type, a message that is itself a short code (hub error
  /// codes such as `not_own_device`) and the code locations are kept.
  void addError(String where, Object error, [StackTrace? stack]) {
    var text = '';
    try {
      text = error.toString();
    } catch (_) {}
    for (final prefix in const ['Bad state: ', 'Exception: ']) {
      if (text.startsWith(prefix)) text = text.substring(prefix.length);
    }
    final message = diagCode(text.trim());
    add('err', where, {
      'type': error.runtimeType.toString().replaceAll(
        RegExp('[^A-Za-z0-9_]'),
        '_',
      ),
      if (message != 'invalid') 'msg': message,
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
    });
  }

  /// The log as a report may send it: only lines of the last
  /// [diagRetention] that pass the format check again, oldest first.
  Future<DiagSnapshot> snapshot() async {
    await flush();
    List<String> raw;
    try {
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

  /// First 4 characters of a device, group or conversation id (or handle).
  static String? id(String? value) {
    if (value == null || value.isEmpty) return null;
    final code = diagCode(value);
    if (code != 'invalid' &&
        (_uuid.hasMatch(value) || _handle.hasMatch(value))) {
      return code;
    }
    final short = value.length <= 4 ? value : value.substring(0, 4);
    return diagCode(short.toLowerCase());
  }

  /// First 8 characters of a call id: enough to match the same call in the
  /// logs of both phones, too little to be the id.
  static String? call(String? value) {
    if (value == null || value.length < 8) return null;
    return diagCode(value.substring(0, 8).toLowerCase());
  }
}
