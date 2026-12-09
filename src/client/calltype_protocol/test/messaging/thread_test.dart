import 'dart:convert';

import 'package:calltype_protocol/messaging/thread.dart';
import 'package:test/test.dart';

void main() {
  const root = '3f0c0000-0000-4000-8000-000000000001';

  Map<String, dynamic> obj(Map<String, dynamic> extra) => {
    'v': 1,
    'root': root,
    ...extra,
  };

  group('parseThreadRef', () {
    test('plain reply', () {
      expect(parseThreadRef(obj({})), const ThreadRef(root: root));
    });

    test('every event with its rules', () {
      expect(
        parseThreadRef(
          obj({'event': 'start', 'title': ' Release 1.1 ', 'seq': 1}),
        ),
        const ThreadRef(
          root: root,
          event: ThreadEvent.start,
          title: 'Release 1.1',
          seq: 1,
        ),
      );
      expect(
        parseThreadRef(obj({'event': 'rename', 'title': 'Plan', 'seq': 7})),
        const ThreadRef(
          root: root,
          event: ThreadEvent.rename,
          title: 'Plan',
          seq: 7,
        ),
      );
      for (final e in [ThreadEvent.archive, ThreadEvent.unarchive]) {
        expect(
          parseThreadRef(obj({'event': e.name, 'seq': maxThreadSeq})),
          ThreadRef(root: root, event: e, seq: maxThreadSeq),
        );
      }
    });

    test('a stray title or seq on a plain reply is ignored, not fatal', () {
      expect(
        parseThreadRef(obj({'title': 'x', 'seq': 3})),
        const ThreadRef(root: root),
      );
    });

    test('a title on archive and unarchive is ignored', () {
      expect(
        parseThreadRef(obj({'event': 'archive', 'title': 'x', 'seq': 2})),
        const ThreadRef(root: root, event: ThreadEvent.archive, seq: 2),
      );
    });

    test('unknown keys are ignored', () {
      expect(
        parseThreadRef(
          obj({
            'future': {'a': 1},
          }),
        ),
        const ThreadRef(root: root),
      );
    });

    test('invalid objects are null and never throw', () {
      final cases = <Object?>[
        null,
        'thread',
        42,
        [root],
        {'root': root},
        {'v': 2, 'root': root},
        {'v': '1', 'root': root},
        {'v': 1},
        {'v': 1, 'root': ''},
        {'v': 1, 'root': ' $root'},
        {'v': 1, 'root': 'x' * 65},
        {'v': 1, 'root': 7},
        obj({'event': 'pin', 'seq': 1}),
        obj({'event': 1, 'seq': 1}),
        obj({'event': 'start', 'seq': 1}),
        obj({'event': 'start', 'title': '   ', 'seq': 1}),
        obj({'event': 'start', 'title': 'x' * 81, 'seq': 1}),
        obj({'event': 'start', 'title': 5, 'seq': 1}),
        obj({'event': 'rename', 'seq': 2}),
        obj({'event': 'start', 'title': 'a'}),
        obj({'event': 'start', 'title': 'a', 'seq': 2}),
        obj({'event': 'archive'}),
        obj({'event': 'archive', 'seq': 0}),
        obj({'event': 'archive', 'seq': -1}),
        obj({'event': 'archive', 'seq': maxThreadSeq + 1}),
        obj({'event': 'archive', 'seq': 1.5}),
        obj({'event': 'archive', 'seq': '2'}),
        obj({'pad': 'x' * 500}),
        // Not JSON-encodable: still no throw.
        obj({'x': Object()}),
      ];
      for (final c in cases) {
        expect(() => parseThreadRef(c), returnsNormally, reason: '$c');
        expect(parseThreadRef(c), isNull, reason: '$c');
      }
    });

    test('512 bytes is the object bound, measured in UTF-8', () {
      final base = utf8.encode(jsonEncode(obj({'pad': ''}))).length;
      final atLimit = obj({'pad': 'x' * (maxThreadObjectBytes - base)});
      expect(utf8.encode(jsonEncode(atLimit)).length, maxThreadObjectBytes);
      expect(parseThreadRef(atLimit), isNotNull);
      // Two-byte characters push a short string over the byte bound.
      final multi = obj({'pad': 'ř' * (maxThreadObjectBytes - base)});
      expect(parseThreadRef(multi), isNull);
    });

    test('an 80 character title of non-ASCII text fits', () {
      final title = 'Vlákno č. ${'ž' * 70}';
      expect(title.length, maxThreadTitleLength);
      final ref = parseThreadRef(
        obj({'event': 'start', 'title': title, 'seq': 1}),
      );
      expect(ref?.title, title);
    });
  });

  group('ThreadRef.toJson', () {
    test('round trips every valid shape', () {
      for (final ref in const [
        ThreadRef(root: root),
        ThreadRef(root: root, event: ThreadEvent.start, title: 'T', seq: 1),
        ThreadRef(root: root, event: ThreadEvent.rename, title: 'U', seq: 4),
        ThreadRef(root: root, event: ThreadEvent.archive, seq: 5),
        ThreadRef(root: root, event: ThreadEvent.unarchive, seq: 6),
      ]) {
        final wire = jsonDecode(jsonEncode(ref.toJson()));
        expect(parseThreadRef(wire), ref);
      }
    });

    test('writes compact keys in a fixed order', () {
      expect(
        jsonEncode(
          const ThreadRef(
            root: root,
            event: ThreadEvent.start,
            title: 'Release 1.1',
            seq: 1,
          ).toJson(),
        ),
        '{"v":1,"root":"$root","event":"start","title":"Release 1.1","seq":1}',
      );
    });

    test('throws for what a receiver would ignore or read differently', () {
      for (final bad in const [
        ThreadRef(root: ''),
        ThreadRef(root: root, title: 'x'),
        ThreadRef(root: root, seq: 1),
        ThreadRef(root: root, event: ThreadEvent.start, seq: 1),
        ThreadRef(root: root, event: ThreadEvent.start, title: 'x', seq: 2),
        ThreadRef(root: root, event: ThreadEvent.start, title: ' x', seq: 1),
        ThreadRef(root: root, event: ThreadEvent.archive),
        ThreadRef(root: root, event: ThreadEvent.archive, title: 'x', seq: 3),
      ]) {
        expect(bad.toJson, throwsArgumentError, reason: '$bad');
      }
    });
  });

  test('fallback bodies in Czech and English', () {
    expect(
      threadEventFallback(ThreadEvent.start, 'Release 1.1', language: 'cs'),
      'Vlákno: Release 1.1',
    );
    expect(
      threadEventFallback(ThreadEvent.start, 'Release 1.1', language: 'en'),
      'Thread: Release 1.1',
    );
    expect(
      threadEventFallback(ThreadEvent.rename, 'Plan', language: 'cs-CZ'),
      'Vlákno přejmenováno: Plan',
    );
    expect(
      threadEventFallback(ThreadEvent.rename, 'Plan', language: 'de'),
      'Thread renamed: Plan',
    );
    expect(
      threadEventFallback(ThreadEvent.archive, null, language: 'cs'),
      'Vlákno archivováno',
    );
    expect(
      threadEventFallback(ThreadEvent.archive, null, language: 'en'),
      'Thread archived',
    );
    expect(
      threadEventFallback(ThreadEvent.unarchive, null, language: 'cs'),
      'Vlákno obnoveno',
    );
    expect(
      threadEventFallback(ThreadEvent.unarchive, null, language: 'en'),
      'Thread reopened',
    );
  });
}
