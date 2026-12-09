import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

/// Pure parts of the S17 runtime: run budgets, the thread key bound, canvas
/// truncation and `ask` parsing (arch-threads.md 7, arch-canvas-search-ask
/// 1.3 and 3.3).
void main() {
  group('RunBudget', () {
    test('caps a group at its budget, other groups keep running', () async {
      final budget = RunBudget(maxRuns: 4, maxRunsPerGroup: 2);
      final a1 = await budget.acquire('g1');
      final a2 = await budget.acquire('g1');
      var third = false;
      final a3 = budget.acquire('g1').then((s) {
        third = true;
        return s;
      });
      // Another group is not blocked by the waiting g1 turn.
      final b1 = await budget.acquire('G2');
      expect(budget.runningIn('g2'), 1);
      await Future<void>.delayed(Duration.zero);
      expect(third, isFalse);
      expect(budget.waiting, 1);
      a1.release();
      final s3 = await a3;
      expect(third, isTrue);
      expect(budget.runningIn('g1'), 2);
      for (final s in [a2, s3, b1]) {
        s.release();
      }
      expect(budget.running, 0);
    });

    test('the global cap covers 1:1 and every group', () async {
      final budget = RunBudget(maxRuns: 2, maxRunsPerGroup: 2);
      final a = await budget.acquire(null);
      final b = await budget.acquire('g');
      var granted = false;
      final c = budget.acquire('h').then((s) {
        granted = true;
        return s;
      });
      await Future<void>.delayed(Duration.zero);
      expect(granted, isFalse);
      b.release();
      (await c).release();
      a.release();
      // A double release changes nothing.
      a.release();
      expect(budget.running, 0);
    });

    test('positiveSetting falls back on missing or bad values', () {
      expect(positiveSetting('X', 4, env: {}), 4);
      expect(positiveSetting('X', 4, env: {'X': '0'}), 4);
      expect(positiveSetting('X', 4, env: {'X': 'two'}), 4);
      expect(positiveSetting('X', 4, env: {'X': ' 7 '}), 7);
    });
  });

  group('ThreadKeyBook', () {
    test('drops the least recently used idle key', () {
      final book = ThreadKeyBook(maxPerGroup: 2);
      expect(book.use('g', 'A', now: 1).created, isTrue);
      book.use('g', 'B', now: 2);
      // A is used again, so B is now the oldest.
      expect(book.use('g', 'a', now: 3).created, isFalse);
      final r = book.use('g', 'C', now: 4);
      expect(r.evicted, ['b']);
      expect(book.roots('g'), ['a', 'c']);
    });

    test('never drops a busy key; the bound is exceeded meanwhile', () {
      final book = ThreadKeyBook(maxPerGroup: 1);
      book.use('g', 'a', now: 1);
      final r = book.use('g', 'b', now: 2, isBusy: (root) => root == 'a');
      expect(r.evicted, isEmpty);
      expect(book.roots('g'), ['a', 'b']);
      expect(book.use('g', 'c', now: 3).evicted, ['a', 'b']);
    });

    test('load keeps the newest entries in use order', () {
      final book = ThreadKeyBook(maxPerGroup: 2)
        ..load('g', [('c', 30), ('a', 10), ('b', 20)]);
      expect(book.isLoaded('G'), isTrue);
      expect(book.entries('g'), [('b', 20), ('c', 30)]);
    });
  });

  group('truncateCanvasText', () {
    test('keeps a short canvas', () {
      expect(truncateCanvasText('# Goal', 10), (
        text: '# Goal',
        truncated: false,
      ));
    });

    test('cuts at a line end and marks it', () {
      final cut = truncateCanvasText('line one\nline two\nline three', 20);
      expect(cut.truncated, isTrue);
      expect(cut.text, 'line one\nline two\n$canvasTruncatedMarker');
    });

    test('cuts a single long line without splitting an emoji', () {
      final cut = truncateCanvasText('ab😀cd', 3);
      expect(cut.text, 'ab\n$canvasTruncatedMarker');
    });
  });

  group('BotAsk', () {
    const body =
        'What about pricing?\n---\n[History excerpt: 1 message]\n'
        '[#sales 2026-11-28 14:02] Jana: 9 EUR.';
    final raw = {
      'v': 1,
      'question': 'What about pricing?',
      'query': 'in:#sales',
      'count': 1,
      'truncated': false,
      'sources': [
        {
          'conversationId': 'b7e20000-0000-4000-8000-000000000001',
          'title': 'sales',
          'count': 1,
        },
      ],
    };

    test('parses the structure and the excerpt', () {
      final ask = BotAsk.parse(raw, body)!;
      expect(ask.question, 'What about pricing?');
      expect(ask.query, 'in:#sales');
      expect(ask.sources.single.title, 'sales');
      expect(ask.excerpt, startsWith('[History excerpt: 1 message]'));
    });

    test('a question that differs from the body is ignored', () {
      expect(BotAsk.parse({...raw, 'question': 'Other?'}, body), isNull);
      expect(BotAsk.parse('nope', body), isNull);
    });
  });
}
