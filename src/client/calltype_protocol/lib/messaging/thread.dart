/// The additive `thread` key of group messages
/// (docs/superpowers/specs/2026-12-09-spaces/arch-threads.md section 1).
///
/// A thread is a side conversation that starts from one message of a group;
/// its id is the id of that root message. Thread replies and thread events
/// travel as ordinary `type: text` (or `type: file`) messages with a readable
/// body, so an app that does not know threads shows them as replies and
/// short text lines. The `thread` key adds the structure.
///
/// WHY parsing never throws and an invalid object means "no thread": the key
/// is written by ANOTHER member. A broken `thread` object must never drop the
/// message; the receiver stores it as a main-timeline message instead.
/// [ThreadRef.toJson] DOES throw for a value a receiver would ignore, so a
/// sender bug shows up at the sender.
library;

import 'dart:convert';

/// Payload key of the thread object.
const threadKey = 'thread';

/// Version of the thread object. Another value: the key is ignored.
const threadRefVersion = 1;

/// Longest thread title in characters, after trimming.
const maxThreadTitleLength = 80;

/// Longest root message id.
const maxThreadRootLength = 64;

/// Largest compact JSON of the whole `thread` object, in UTF-8 bytes.
const maxThreadObjectBytes = 512;

/// Highest `seq` of a thread event (a Lamport counter per thread). One below
/// the largest signed 32-bit value, so `seq + 1` of the sender rule still
/// fits a 32-bit column.
const maxThreadSeq = 2147483646;

/// `seq` of every `start` event.
const threadStartSeq = 1;

/// Local `messages.type` of a stored thread event (a system line inside the
/// thread: no unread, no notification, not a reply source, not searchable).
const threadEventMessageType = 'thread-event';

enum ThreadEvent {
  start,
  rename,
  archive,
  unarchive;

  /// Whether the event carries a title (`start`, `rename`).
  bool get hasTitle => this == start || this == rename;

  static ThreadEvent? fromWire(Object? value) {
    for (final e in values) {
      if (e.name == value) return e;
    }
    return null;
  }
}

/// The parsed `thread` object.
class ThreadRef {
  const ThreadRef({required this.root, this.event, this.title, this.seq});

  /// Id of the root message (1..64 characters, same conversation).
  final String root;

  /// Null for a plain thread reply.
  final ThreadEvent? event;

  /// Trimmed title, only for [ThreadEvent.start] and [ThreadEvent.rename].
  final String? title;

  /// Lamport counter of an event (1 for `start`); null without [event].
  final int? seq;

  bool get isEvent => event != null;

  /// The compact wire object. Throws [ArgumentError] for a value a receiver
  /// would ignore or read differently (bad root, missing or stray title or
  /// `seq`, `start` with a `seq` other than 1, an object above 512 bytes).
  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'v': threadRefVersion,
      'root': root,
      if (event != null) 'event': event!.name,
      if (title != null) 'title': title,
      if (seq != null) 'seq': seq,
    };
    final parsed = parseThreadRef(json);
    if (parsed != this) {
      throw ArgumentError.value(toString(), 'thread', 'not a valid thread ref');
    }
    return json;
  }

  @override
  bool operator ==(Object other) =>
      other is ThreadRef &&
      other.root == root &&
      other.event == event &&
      other.title == title &&
      other.seq == seq;

  @override
  int get hashCode => Object.hash(root, event, title, seq);

  @override
  String toString() =>
      'ThreadRef($root${event == null ? '' : ', ${event!.name}'}'
      '${title == null ? '' : ', "$title"'}${seq == null ? '' : ', seq $seq'})';
}

bool _validRoot(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.length <= maxThreadRootLength &&
    value.trim() == value;

/// Parses the value of the `thread` key; null = no thread (the message is a
/// main-timeline message). Never throws.
///
/// Rules (arch-threads.md section 1): `v` must be 1; `root` 1..64
/// characters; an unknown `event` makes the whole key ignored; `title` is
/// required for `start` and `rename` (1..80 characters after trim) and
/// ignored on any other message; `seq` is required with an event (integer
/// 1..2147483646, exactly 1 for `start`) and ignored on a plain reply; the
/// whole object is at most 512 bytes of compact JSON. Unknown keys are
/// ignored.
ThreadRef? parseThreadRef(Object? raw) {
  if (raw is! Map) return null;
  if (raw['v'] != threadRefVersion) return null;
  try {
    // The received object, unknown keys included, is what the sender spent
    // bytes on; the bound protects every receiver from a huge key.
    if (utf8.encode(jsonEncode(raw)).length > maxThreadObjectBytes) {
      return null;
    }
  } on JsonUnsupportedObjectError {
    return null;
  }
  final root = raw['root'];
  if (!_validRoot(root)) return null;

  final rawEvent = raw['event'];
  if (rawEvent == null) {
    // A plain reply: a stray `title` or `seq` is ignored (the reply still
    // belongs to the thread), so `toJson` never writes them.
    return ThreadRef(root: root as String);
  }
  final event = ThreadEvent.fromWire(rawEvent);
  if (event == null) return null;

  final seq = raw['seq'];
  if (seq is! int || seq < 1 || seq > maxThreadSeq) return null;
  if (event == ThreadEvent.start && seq != threadStartSeq) return null;

  String? title;
  if (event.hasTitle) {
    final rawTitle = raw['title'];
    if (rawTitle is! String) return null;
    final trimmed = rawTitle.trim();
    if (trimmed.isEmpty || trimmed.length > maxThreadTitleLength) return null;
    title = trimmed;
  }
  return ThreadRef(root: root as String, event: event, title: title, seq: seq);
}

/// The readable body of a thread event, in the sender's language (`cs`
/// Czech, anything else English). Old apps show exactly this text.
String threadEventFallback(
  ThreadEvent event,
  String? title, {
  required String language,
}) {
  final cs = language.toLowerCase().startsWith('cs');
  final t = (title ?? '').trim();
  return switch (event) {
    ThreadEvent.start => cs ? 'Vlákno: $t' : 'Thread: $t',
    ThreadEvent.rename => cs ? 'Vlákno přejmenováno: $t' : 'Thread renamed: $t',
    ThreadEvent.archive => cs ? 'Vlákno archivováno' : 'Thread archived',
    ThreadEvent.unarchive => cs ? 'Vlákno obnoveno' : 'Thread reopened',
  };
}
