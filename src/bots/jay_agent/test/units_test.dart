// Files (arch-agent-api.md 2.4, AC-G12), the Windows pipe name (2.1), the
// event cursor (3.3) and the history store (section 4, AC-G7).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:jay_agent/jay_agent.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('jay_units'));
  tearDown(() => dir.delete(recursive: true));

  group('safe operator path open', () {
    late String root;
    setUp(() async {
      root = '${dir.path}/root';
      await Directory(root).create();
    });

    Uint8List read(String path, {int max = 100, void Function()? afterOpen}) =>
        readOperatorFile(path, root: root, maxBytes: max, afterOpen: afterOpen);

    String code(Object? e) => (e as AgentException).error;

    test('a regular file below the root is read', () {
      File('$root/a.txt').writeAsStringSync('hello');
      expect(utf8.decode(read('$root/a.txt')), 'hello');
    });

    test('a final symlink is refused, also to a file inside the root', () {
      File('$root/a.txt').writeAsStringSync('hello');
      Link('$root/link').createSync('$root/a.txt');
      expect(
        () => read('$root/link'),
        throwsA(predicate((e) => code(e) == 'symlink_not_allowed')),
      );
    });

    test('a directory, a missing file and a FIFO are refused', () async {
      Directory('$root/d').createSync();
      expect(
        () => read('$root/d'),
        throwsA(predicate((e) => code(e) == 'not_a_regular_file')),
      );
      expect(
        () => read('$root/none'),
        throwsA(predicate((e) => code(e) == 'no_such_file')),
      );
      final r = await Process.run('mkfifo', ['$root/fifo']);
      if (r.exitCode == 0) {
        // O_NONBLOCK: the open does not hang; the type check refuses it.
        expect(() => read('$root/fifo'), throwsA(isA<AgentException>()));
      }
    });

    test('outside the root (through a directory symlink) is refused', () {
      final outside = Directory('${dir.path}/outside')..createSync();
      File('${outside.path}/state.key').writeAsStringSync('KEY');
      Link('$root/via').createSync(outside.path);
      expect(
        () => read('$root/via/state.key'),
        throwsA(predicate((e) => code(e) == 'outside_root')),
      );
    });

    test('an oversize file is refused', () {
      File('$root/big').writeAsBytesSync(List.filled(101, 1));
      expect(
        () => read('$root/big'),
        throwsA(predicate((e) => code(e) == 'file_too_large')),
      );
      expect(read('$root/big', max: 101), hasLength(101));
    });

    test('a path swapped after the open still reads the opened file', () {
      File('$root/a.txt').writeAsStringSync('original');
      File('${dir.path}/secret').writeAsStringSync('SECRET');
      final bytes = read(
        '$root/a.txt',
        afterOpen: () {
          File('$root/a.txt').deleteSync();
          Link('$root/a.txt').createSync('${dir.path}/secret');
        },
      );
      expect(utf8.decode(bytes), 'original');
    });

    test('windows pipe name', () {
      expect(windowsPipeName('My Bot'), r'\\.\pipe\jay-agent-my-bot');
      expect(windowsPipeName(r'..\evil'), r'\\.\pipe\jay-agent-evil');
      expect(() => windowsPipeName('///'), throwsArgumentError);
    });
  });

  group('event cursor', () {
    AgentEvent ev(String c, {DateTime? at}) =>
        AgentEvent(type: 'action', conversation: c, payload: const {}, at: at);

    test('ordered cursors, expiry by count, other daemon run, ack floors', () {
      final log = EventLog(maxEvents: 3);
      final start = log.head;
      for (var i = 0; i < 5; i++) {
        log.add(ev('c$i'));
      }
      expect(
        () => log.start(start, 'run'),
        throwsA(
          predicate(
            (e) =>
                e is AgentException &&
                e.error == 'cursor_expired' &&
                (e.detail as Map)['oldest'] == log.oldest,
          ),
        ),
      );
      final from = log.start(log.oldest, 'run');
      expect(log.after(from).map((e) => e.event.conversation), [
        'c2',
        'c3',
        'c4',
      ]);
      expect(
        () => log.start('other.1', 'run'),
        throwsA(
          predicate(
            (e) => (e as AgentException).code == AgentErrorCode.conflict,
          ),
        ),
      );
      log.ack(log.cursorOf(3), 'operator');
      expect(log.after(log.start(null, 'operator')).length, 2);
      // A run's polls are not affected by the operator's ack.
      expect(log.after(log.start(null, 'run')).length, 3);
    });

    test('events older than 24 hours are dropped', () {
      var now = DateTime.utc(2026, 12, 9);
      final log = EventLog(now: () => now);
      log.add(ev('old', at: now));
      now = now.add(const Duration(hours: 25));
      log.add(ev('new', at: now));
      expect(
        log.after(log.start(null, 'run')).map((e) => e.event.conversation),
        ['new'],
      );
    });
  });

  group('history store', () {
    final key = Uint8List.fromList(List.filled(32, 7));

    HistoryRecord rec(String id, String conv, String text, {DateTime? at}) =>
        HistoryRecord(
          messageId: id,
          conversation: conv,
          senderId: 'alice',
          createdAt: at ?? DateTime.now(),
          kind: 'text',
          text: text,
        );

    test(
      'AC-G7: encrypted at rest, unreadable without the store key',
      () async {
        final h = await HistoryStore.open('${dir.path}/h', key);
        await h.add(rec('m1', 'conv-1', 'PLAINTEXT-MARKER'));
        for (final f in Directory('${dir.path}/h').listSync()) {
          final bytes = File(f.path).readAsBytesSync();
          expect(
            latin1.decode(bytes, allowInvalid: true),
            isNot(contains('PLAINTEXT-MARKER')),
          );
          expect(
            latin1.decode(bytes, allowInvalid: true),
            isNot(contains('conv-1')),
          );
        }
        // File names do not show the conversation.
        expect(
          Directory('${dir.path}/h').listSync().map((f) => f.path).join(),
          isNot(contains('conv-1')),
        );
        expect(
          () => HistoryStore.open(
            '${dir.path}/h',
            Uint8List.fromList(List.filled(32, 8)),
          ),
          throwsA(anything),
        );
        final again = await HistoryStore.open('${dir.path}/h', key);
        expect((await again.get('m1'))?.text, 'PLAINTEXT-MARKER');
      },
    );

    test('the history key is derived, not the store key itself', () {
      final derived = HistoryStore.deriveHistoryKey(key);
      expect(derived, hasLength(32));
      expect(derived, isNot(key));
    });

    test(
      'never stored: form answers, sensitive forms, control, ask, business',
      () async {
        final h = await HistoryStore.open('${dir.path}/h', key);
        expect(
          await h.add(rec('a', 'c', 'x'), messageType: 'form-response'),
          isFalse,
        );
        expect(
          await h.add(
            rec('b', 'c', 'x'),
            messageType: 'form',
            sensitiveForm: true,
          ),
          isFalse,
        );
        expect(
          await h.add(rec('c', 'c', 'x'), messageType: 'reaction'),
          isFalse,
        );
        expect(await h.add(rec('d', 'c', 'x'), ask: true), isFalse);
        expect(await h.add(rec('e', 'c', 'x'), business: true), isFalse);
        expect(await h.add(rec('f', 'c', 'x')), isTrue);
        expect(await h.conversations(), {'c'});
      },
    );

    test('prune by retention, list paging, edits and deletes', () async {
      final now = DateTime.utc(2026, 12, 9);
      final h = await HistoryStore.open(
        '${dir.path}/h',
        key,
        retentionDays: 30,
      );
      await h.add(
        rec('old', 'c', 'old', at: now.subtract(const Duration(days: 90))),
      );
      await h.add(
        rec('mid', 'c', 'mid', at: now.subtract(const Duration(days: 40))),
      );
      for (var i = 0; i < 5; i++) {
        await h.add(
          rec('n$i', 'c', 'new $i', at: now.subtract(Duration(minutes: i))),
        );
      }
      await h.prune(now: now);
      expect(await h.get('old'), isNull);
      expect(await h.get('mid'), isNull);
      final p1 = await h.list('c', limit: 2);
      expect(p1.messages.map((r) => r.messageId), ['n0', 'n1']);
      final p2 = await h.list('c', limit: 2, before: p1.next);
      expect(p2.messages.map((r) => r.messageId), ['n2', 'n3']);
      await h.update('n0', text: 'edited');
      await h.update('n1', deleted: true);
      expect((await h.get('n0'))!.edited, isTrue);
      expect((await h.get('n1'))!.text, isNull);
    });

    test('MessageSource: the core matcher with filters', () async {
      final h = await HistoryStore.open('${dir.path}/h', key);
      final now = DateTime.now();
      await h.add(rec('x1', 'c1', 'release notes', at: now));
      await h.add(
        rec(
          'x2',
          'c2',
          'release party',
          at: now.subtract(const Duration(days: 10)),
        ),
      );
      await h.add(rec('x3', 'c1', 'lunch', at: now));
      await h.update('x1', deleted: true);
      final search = MessageSearch(
        source: h,
        directory: SearchDirectory(
          selfIdentityId: 'bot',
          conversations: const [
            SearchConversation(id: 'c1', isGroup: true, title: 'one'),
            SearchConversation(id: 'c2', isGroup: true, title: 'two'),
          ],
          people: const [],
        ),
      );
      final all = await search.run(SearchQuery.parse('release', now: now));
      expect(all.hits.map((x) => x.messageId), ['x2']);
      final recent = await search.run(
        SearchQuery.parse('release after:7d', now: now),
      );
      expect(recent.hits, isEmpty);
    });
  });
}
