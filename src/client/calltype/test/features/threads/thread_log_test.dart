// The clock-free thread registers (arch-threads.md section 2, AC-B4): the
// result depends only on the SET of events, never on their arrival order.
import 'package:calltype/features/threads/thread_log.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:flutter_test/flutter_test.dart';

ThreadEventRecord ev(
  String id,
  String by,
  ThreadEvent event, {
  int seq = 1,
  String? title,
  bool admin = false,
}) => ThreadEventRecord(
  id: id,
  senderId: by,
  event: event,
  seq: seq,
  title: title,
  admin: admin,
  createdAt: 1000,
  body: 'x',
);

Iterable<List<T>> permutations<T>(List<T> items) sync* {
  if (items.length <= 1) {
    yield List.of(items);
    return;
  }
  for (var i = 0; i < items.length; i++) {
    final rest = [...items]..removeAt(i);
    for (final p in permutations(rest)) {
      yield [items[i], ...p];
    }
  }
}

String snapshot(ThreadRegisters r) =>
    '${r.creator}|${r.startEventId}|${r.title ?? r.startTitle}|'
    '${r.titleSeq}/${r.titleEventId}|${r.archived}/${r.archiveSeq}/'
    '${r.archiveEventId}|${(r.lineIds.toList()..sort()).join(',')}';

void main() {
  test('competing starts: the smallest message id wins, title and creator '
      'follow it, only the winner keeps a line', () {
    final log = ThreadLog()
      ..add(ev('b-start', 'alice', ThreadEvent.start, title: 'Alice'))
      ..add(ev('A-start', 'dave', ThreadEvent.start, title: 'Dave'));
    final r = computeThreadRegisters(log);
    // Ids compare as lower-case strings: 'a-start' < 'b-start'.
    expect(r.creator, 'dave');
    expect(r.startTitle, 'Dave');
    expect(r.lineIds, {'A-start'});
  });

  test('rename by the creator or an admin applies, by a plain member not', () {
    final base = [
      ev('s', 'alice', ThreadEvent.start, title: 'T'),
      ev('r-member', 'bob', ThreadEvent.rename, seq: 5, title: 'Bob'),
    ];
    var r = computeThreadRegisters(ThreadLog(events: [...base]));
    expect(r.title, isNull, reason: 'plain member refused');
    expect(r.lineIds, isNot(contains('r-member')));
    r = computeThreadRegisters(
      ThreadLog(
        events: [
          ...base,
          ev('r-creator', 'alice', ThreadEvent.rename, seq: 2, title: 'A2'),
        ],
      ),
    );
    expect(r.title, 'A2');
    expect(r.titleSeq, 2);
    r = computeThreadRegisters(
      ThreadLog(
        events: [
          ...base,
          ev(
            'r-admin',
            'carol',
            ThreadEvent.rename,
            seq: 3,
            title: 'C',
            admin: true,
          ),
        ],
      ),
    );
    expect(r.title, 'C');
  });

  test('archive needs creator or admin; unarchive is open to members', () {
    final r = computeThreadRegisters(
      ThreadLog(
        events: [
          ev('s', 'alice', ThreadEvent.start, title: 'T'),
          ev('a-bob', 'bob', ThreadEvent.archive, seq: 2),
          ev('a-alice', 'alice', ThreadEvent.archive, seq: 2),
          ev('u-bob', 'bob', ThreadEvent.unarchive, seq: 3),
        ],
      ),
    );
    expect(r.archived, isFalse);
    expect(r.archiveEventId, 'u-bob');
    expect(r.lineIds, {'s', 'a-alice', 'u-bob'});
  });

  test('equal seq: the greater message id wins', () {
    final r = computeThreadRegisters(
      ThreadLog(
        events: [
          ev('s', 'alice', ThreadEvent.start, title: 'T'),
          ev('a', 'alice', ThreadEvent.archive, seq: 2),
          ev('b', 'bob', ThreadEvent.unarchive, seq: 2),
        ],
      ),
    );
    expect(r.archived, isFalse);
  });

  test('AC-B4: every permutation of two starts, renames, archive and '
      'unarchive converges, including authority that moves with the start '
      'winner', () {
    final events = [
      ev('s2', 'alice', ThreadEvent.start, title: 'Alice'),
      ev('s1', 'dave', ThreadEvent.start, title: 'Dave'),
      // Alice renames while she believes she is the creator: refused once
      // Dave's smaller start is known, on every device.
      ev('r1', 'alice', ThreadEvent.rename, seq: 2, title: 'By Alice'),
      ev(
        'r2',
        'carol',
        ThreadEvent.rename,
        seq: 2,
        title: 'By Carol',
        admin: true,
      ),
      ev('a1', 'dave', ThreadEvent.archive, seq: 3),
      ev('u1', 'bob', ThreadEvent.unarchive, seq: 3),
    ];
    final results = <String>{};
    for (final order in permutations(events)) {
      final log = ThreadLog();
      for (final e in order) {
        log.add(e);
        // Replay is idempotent at any point.
        log.add(e);
      }
      results.add(snapshot(computeThreadRegisters(log)));
    }
    expect(results, hasLength(1));
    final r = computeThreadRegisters(ThreadLog(events: events));
    expect(r.creator, 'dave');
    expect(r.title, 'By Carol');
    // (3, 'u1') > (3, 'a1'): reopened.
    expect(r.archived, isFalse);
    expect(r.lineIds, {'s1', 'r2', 'a1', 'u1'});
  });

  test('nextSeq is 1 + the greatest applied seq', () {
    final log = ThreadLog(
      events: [
        ev('s', 'alice', ThreadEvent.start, title: 'T'),
        ev('a', 'alice', ThreadEvent.archive, seq: 7),
        ev('r', 'alice', ThreadEvent.rename, seq: 3, title: 'R'),
      ],
    );
    expect(computeThreadRegisters(log).nextSeq, 8);
    expect(computeThreadRegisters(ThreadLog()).nextSeq, 2);
  });

  test('the log round-trips and skips corrupt entries; the bound keeps the '
      'effective events', () {
    final log = ThreadLog(
      events: [ev('s', 'alice', ThreadEvent.start, title: 'T')],
      mentioned: {'bob'},
    );
    final back = ThreadLog.decode(log.encode());
    expect(back.events.single.title, 'T');
    expect(back.mentioned, {'bob'});
    expect(
      ThreadLog.decode('{"events":[{"id":1}],"mentioned":[2]}').events,
      isEmpty,
    );
    expect(ThreadLog.decode('nonsense').events, isEmpty);

    final big = ThreadLog()
      ..add(ev('s', 'alice', ThreadEvent.start, title: 'T'));
    for (var i = 0; i < maxThreadLogEvents + 20; i++) {
      big.add(ev('r$i', 'bob', ThreadEvent.rename, seq: 2, title: 'spam $i'));
    }
    expect(big.events.length, maxThreadLogEvents);
    expect(big.has('s'), isTrue, reason: 'the start winner is effective');
  });
}
