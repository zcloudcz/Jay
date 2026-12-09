// The search grammar (arch-canvas-search-ask.md 2.1): a table of inputs and
// the parsed query, every filter, quoting, repeats, unknown filters, bad
// values and the `ask:` forms.

import 'package:calltype_core/search/search_query.dart';
import 'package:test/test.dart';

void main() {
  // A Wednesday afternoon, local time.
  final now = DateTime(2026, 12, 9, 15, 30);
  SearchQuery p(String s) => SearchQuery.parse(s, now: now);

  test('words and phrases', () {
    final q = p('deploy  "release notes" Friday');
    expect(q.words, ['deploy', 'Friday']);
    expect(q.phrases, ['release notes']);
    expect(q.hasFilters, isFalse);
    expect(q.question, 'deploy "release notes" Friday');
    expect(p('').isEmpty, isTrue);
    expect(p('   ').isEmpty, isTrue);
    expect(p('"unclosed phrase').phrases, ['unclosed phrase']);
  });

  test('from: every form, repeatable', () {
    final q = p('from:me from:@Jana from:ct-ab12-cd34 from:"Jana Nová" x');
    expect(q.from, const [
      SenderRef(SenderRefKind.me),
      SenderRef(SenderRefKind.name, 'Jana'),
      SenderRef(SenderRefKind.handle, 'CT-AB12-CD34'),
      SenderRef(SenderRefKind.name, 'Jana Nová'),
    ]);
    expect(q.words, ['x']);
    expect(q.question, 'x');
    expect(
      q.filterText,
      'from:me from:@Jana from:ct-ab12-cd34 from:"Jana Nová"',
    );
  });

  test('in: every form', () {
    final q = p(
      'in:#sales in:@Bob in:"Team chat" in:space:"Studio X" in:thread '
      'in:home in:plain',
    );
    expect(q.inScopes, const [
      ScopeRef(ScopeRefKind.channel, 'sales'),
      ScopeRef(ScopeRefKind.person, 'Bob'),
      ScopeRef(ScopeRefKind.title, 'Team chat'),
      ScopeRef(ScopeRefKind.space, 'Studio X'),
      ScopeRef(ScopeRefKind.thread),
      ScopeRef(ScopeRefKind.home),
      ScopeRef(ScopeRefKind.title, 'plain'),
    ]);
    expect(q.problems, isEmpty);
    expect(p('in:space:').problems.single.kind, SearchProblemKind.badScope);
    expect(p('in:#').problems.single.kind, SearchProblemKind.badScope);
  });

  test(
    'dates: local day boundaries, today, yesterday, Nd, tightest repeat',
    () {
      expect(p('before:2026-11-28').before, DateTime(2026, 11, 28));
      expect(p('after:2026-11-28').after, DateTime(2026, 11, 28));
      expect(p('before:today').before, DateTime(2026, 12, 9));
      expect(p('after:yesterday').after, DateTime(2026, 12, 8));
      expect(p('after:7d').after, now.subtract(const Duration(days: 7)));
      expect(p('after:30d').after, now.subtract(const Duration(days: 30)));
      expect(
        p('before:2026-12-01 before:2026-11-01').before,
        DateTime(2026, 11, 1),
      );
      expect(p('after:2026-11-01 after:2026-12-01').after, DateTime(2026, 12));
      expect(p('before:2026-12-01').before!.isUtc, isFalse);
    },
  );

  test('bad dates are blocking problems', () {
    for (final s in [
      'before:2026-13-01',
      'before:2026-02-30',
      'before:7d',
      'after:soon',
      'after:99999d',
      'before:26-1-1',
    ]) {
      final q = p(s);
      expect(q.problems.single.kind, SearchProblemKind.badDate, reason: s);
      expect(q.blocked, isTrue, reason: s);
    }
  });

  test('has: every value, AND, unknown value is a problem', () {
    final q = p(
      'has:link has:image has:video has:audio has:file has:media has:poll '
      'has:form has:thread has:mention has:button',
    );
    expect(q.has, HasFilter.values.toSet());
    final bad = p('has:gif');
    expect(
      bad.problems.single,
      const SearchProblem(SearchProblemKind.unknownHas, 'has:gif'),
    );
    expect(bad.blocked, isTrue);
  });

  test('filter names are case-insensitive; unknown name: is a word; empty '
      'value is a non-blocking problem', () {
    final q = p('FROM:me Has:LINK to:bob http://x.cz');
    expect(q.from.single.kind, SenderRefKind.me);
    expect(q.has, {HasFilter.link});
    expect(q.words, ['to:bob', 'http://x.cz']);
    final typing = p('budget from:');
    expect(typing.problems.single.kind, SearchProblemKind.emptyValue);
    expect(typing.blocked, isFalse);
    expect(typing.words, ['budget']);
  });

  test('ask: forms', () {
    final a = p('ask:@Builder what did we decide in:#sales after:30d');
    expect(a.isAsk, isTrue);
    expect(a.askBot, 'Builder');
    expect(a.question, 'what did we decide');
    expect(a.filterText, 'in:#sales after:30d');
    expect(a.inScopes.single, const ScopeRef(ScopeRefKind.channel, 'sales'));

    final d = p('ask: pricing?');
    expect(d.isAsk, isTrue);
    expect(d.askBot, isNull);
    expect(d.question, 'pricing?');

    final q = p('ask:@"Build bot" status');
    expect(q.askBot, 'Build bot');
    expect(q.question, 'status');

    expect(p('ASK:@ x').askBot, isNull);
    expect(p('"ask:" x').isAsk, isFalse, reason: 'quoted is a phrase');
    expect(p('tell ask:me').isAsk, isFalse, reason: 'only leading');
  });

  test('SearchScope equality', () {
    expect(
      const SearchScope(conversationId: 'c', threadRootId: 'r'),
      const SearchScope(conversationId: 'c', threadRootId: 'r'),
    );
  });
}
