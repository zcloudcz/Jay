// ---------------------------------------------------------------------------
// thread_log.dart - the clock-free thread registers (arch-threads.md section
// 2), as a pure function of the thread events a device has seen
// ---------------------------------------------------------------------------
// WHY a log and not only the three register columns: the authority of
// `rename` and `archive` depends on who the thread CREATOR is, and the
// creator is the winner of the start register, which can change when a
// `start` with a smaller message id arrives late. A device that applied a
// rename of the old creator in place could then never converge with a device
// that saw the winning start first. Keeping every valid event (also the
// refused ones) and recomputing the registers from the whole set makes the
// result depend only on the SET of events, never on their arrival order
// (AC-B4). The Threads row is the materialized view of this computation.
//
// Authority that cannot be recomputed later (a group admin role at the time
// the event arrived) is recorded per event (`admin`), which is exactly the
// documented residual of section 2 (an event around a demotion may differ
// between devices until the next valid event).
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'package:calltype_core/messaging/thread.dart';

/// BackupState key prefix of the per-thread state:
/// `threadstate:<conversationId>:<rootId>` = [ThreadLog] JSON.
const threadStatePrefix = 'threadstate:';

String threadStateKey(String conversationId, String rootId) =>
    '$threadStatePrefix$conversationId:$rootId';

/// At most this many events are kept per thread. Beyond it the oldest event
/// that is not currently effective in a register is dropped (a member who
/// floods renames cannot grow local state without bound).
const maxThreadLogEvents = 100;

/// At most this many mentioned identities are remembered per thread (for
/// the sender's loud set, section 4).
const maxThreadMentioned = 256;

/// One valid thread event as received (or sent) by this device.
class ThreadEventRecord {
  const ThreadEventRecord({
    required this.id,
    required this.senderId,
    required this.event,
    required this.seq,
    required this.createdAt,
    required this.body,
    this.title,
    this.admin = false,
  });

  /// Message id of the event.
  final String id;

  /// Authenticated sender IDENTITY.
  final String senderId;
  final ThreadEvent event;
  final String? title;
  final int seq;

  /// Whether the sender was a group admin when this device received it.
  final bool admin;

  /// The sender's `createdAt` in ms (display only, never an order key).
  final int createdAt;

  /// The readable fallback body (the system line's text).
  final String body;

  String get _lowerId => id.toLowerCase();

  Map<String, Object?> toJson() => {
    'id': id,
    'by': senderId,
    'ev': event.name,
    'title': ?title,
    'seq': seq,
    if (admin) 'admin': true,
    'at': createdAt,
    'body': body,
  };

  /// Null for anything that is not a valid record (stored state from an
  /// older or corrupt build is skipped, never fatal).
  static ThreadEventRecord? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final by = raw['by'];
    final event = ThreadEvent.fromWire(raw['ev']);
    final seq = raw['seq'];
    final at = raw['at'];
    final body = raw['body'];
    final title = raw['title'];
    if (id is! String ||
        id.isEmpty ||
        by is! String ||
        by.isEmpty ||
        event == null ||
        seq is! int ||
        seq < 1 ||
        seq > maxThreadSeq ||
        at is! int ||
        body is! String) {
      return null;
    }
    if (event.hasTitle && (title is! String || title.isEmpty)) return null;
    return ThreadEventRecord(
      id: id,
      senderId: by.toLowerCase(),
      event: event,
      title: event.hasTitle ? title as String : null,
      seq: seq,
      admin: raw['admin'] == true,
      createdAt: at,
      body: body,
    );
  }
}

/// Everything about one thread that is not a column of the Threads row:
/// the events and the identities mentioned in thread messages.
class ThreadLog {
  ThreadLog({List<ThreadEventRecord>? events, Set<String>? mentioned})
    : events = events ?? [],
      mentioned = mentioned ?? {};

  final List<ThreadEventRecord> events;
  final Set<String> mentioned;

  bool has(String eventId) =>
      events.any((e) => e._lowerId == eventId.toLowerCase());

  Map<String, Object?> toJsonMap() => {
    'events': [for (final e in events) e.toJson()],
    'mentioned': mentioned.toList(),
  };

  String encode() => jsonEncode(toJsonMap());

  static ThreadLog decode(String? raw) {
    if (raw == null) return ThreadLog();
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return ThreadLog();
      return fromJson(json);
    } on FormatException {
      return ThreadLog();
    }
  }

  static ThreadLog fromJson(Map<dynamic, dynamic> json) {
    final events = <ThreadEventRecord>[];
    final rawEvents = json['events'];
    if (rawEvents is List) {
      for (final raw in rawEvents) {
        final e = ThreadEventRecord.tryParse(raw);
        if (e != null && !events.any((x) => x._lowerId == e._lowerId)) {
          events.add(e);
        }
      }
    }
    final rawMentioned = json['mentioned'];
    return ThreadLog(
      events: events,
      mentioned: {
        if (rawMentioned is List)
          for (final m in rawMentioned)
            if (m is String && m.isNotEmpty) m.toLowerCase(),
      },
    );
  }

  /// Adds [record] unless an event with that id is known. Returns false for
  /// a duplicate (replay is idempotent by message id).
  bool add(ThreadEventRecord record) {
    if (has(record.id)) return false;
    events.add(record);
    _bound();
    return true;
  }

  /// Union of two logs (backup import, history transfer).
  void merge(ThreadLog other) {
    for (final e in other.events) {
      if (!has(e.id)) events.add(e);
    }
    mentioned.addAll(other.mentioned);
    _bound();
  }

  void addMentioned(Iterable<String> identities) {
    for (final m in identities) {
      if (mentioned.length >= maxThreadMentioned) break;
      mentioned.add(m.toLowerCase());
    }
  }

  void _bound() {
    while (events.length > maxThreadLogEvents) {
      final effective = computeThreadRegisters(this).effectiveIds;
      final victim = events.indexWhere((e) => !effective.contains(e._lowerId));
      events.removeAt(victim < 0 ? 0 : victim);
    }
  }
}

/// The result of [computeThreadRegisters].
class ThreadRegisters {
  const ThreadRegisters({
    required this.creator,
    required this.startEventId,
    required this.startTitle,
    required this.title,
    required this.titleSeq,
    required this.titleEventId,
    required this.archived,
    required this.archiveSeq,
    required this.archiveEventId,
    required this.lineIds,
  });

  /// Sender of the winning `start`; null = implicit thread.
  final String? creator;
  final String? startEventId;
  final String? startTitle;

  /// Applied `rename` (null when none).
  final String? title;
  final int titleSeq;
  final String titleEventId;
  final bool archived;
  final int archiveSeq;
  final String archiveEventId;

  /// Event ids that keep a system line: the winning start and every
  /// authorized rename, archive and unarchive.
  final Set<String> lineIds;

  /// Ids (lower case) a register currently depends on.
  Set<String> get effectiveIds => {
    ?startEventId?.toLowerCase(),
    if (titleEventId.isNotEmpty) titleEventId.toLowerCase(),
    if (archiveEventId.isNotEmpty) archiveEventId.toLowerCase(),
  };

  /// The `seq` a new event of this device carries: 1 + the greatest `seq`
  /// applied in either register (section 2, sender side).
  int get nextSeq {
    final top = titleSeq > archiveSeq ? titleSeq : archiveSeq;
    final next = (top < threadStartSeq ? threadStartSeq : top) + 1;
    return next > maxThreadSeq ? maxThreadSeq : next;
  }
}

/// `(seq, messageId)` order of the title and archive registers; ids compare
/// as lower-case strings.
int compareThreadKeys(int seqA, String idA, int seqB, String idB) {
  if (seqA != seqB) return seqA.compareTo(seqB);
  return idA.toLowerCase().compareTo(idB.toLowerCase());
}

/// Who may rename / archive: the creator or a group admin (as recorded when
/// the event arrived). `unarchive` is open to every member: a receiver
/// cannot verify that the member's reply follows it (section 2 lets any
/// member reopen by replying), so it accepts it from anyone; reopening is
/// what any member could do anyway.
bool threadEventAuthorized(ThreadEventRecord e, String? creator) {
  switch (e.event) {
    case ThreadEvent.start:
    case ThreadEvent.unarchive:
      return true;
    case ThreadEvent.rename:
    case ThreadEvent.archive:
      return e.admin || (creator != null && e.senderId == creator);
  }
}

/// The three registers of section 2 from the events in [log]. Pure and
/// order-free: any permutation of the same events gives the same result.
ThreadRegisters computeThreadRegisters(ThreadLog log) {
  ThreadEventRecord? start;
  for (final e in log.events) {
    if (e.event != ThreadEvent.start) continue;
    if (start == null || e._lowerId.compareTo(start._lowerId) < 0) start = e;
  }
  final creator = start?.senderId;
  ThreadEventRecord? rename;
  ThreadEventRecord? archive;
  final lines = <String>{?start?.id};
  for (final e in log.events) {
    if (e.event == ThreadEvent.start) continue;
    if (!threadEventAuthorized(e, creator)) continue;
    lines.add(e.id);
    if (e.event == ThreadEvent.rename) {
      if (rename == null ||
          compareThreadKeys(e.seq, e.id, rename.seq, rename.id) > 0) {
        rename = e;
      }
    } else {
      if (archive == null ||
          compareThreadKeys(e.seq, e.id, archive.seq, archive.id) > 0) {
        archive = e;
      }
    }
  }
  return ThreadRegisters(
    creator: creator,
    startEventId: start?.id,
    startTitle: start?.title,
    title: rename?.title,
    titleSeq: rename?.seq ?? 0,
    titleEventId: rename?.id ?? '',
    archived: archive?.event == ThreadEvent.archive,
    archiveSeq: archive?.seq ?? 0,
    archiveEventId: archive?.id ?? '',
    lineIds: lines,
  );
}
