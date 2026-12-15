import 'package:calltype_protocol/messaging/mentions.dart';
import 'package:test/test.dart';

const pepa = 'a0000000-0000-4000-8000-000000000001';
const ops = 'b0000000-0000-4000-8000-000000000002';
const hermes = 'c0000000-0000-4000-8000-000000000003';

void main() {
  group('parseMentionTokens', () {
    test('keeps valid tokens of mentioned identities', () {
      expect(
        parseMentionTokens(
          [
            {'id': pepa.toUpperCase(), 'token': 'Pepa'},
            {'id': ops, 'token': 'Hermes Ops'},
          ],
          mentions: [pepa, ops],
        ),
        [
          const MentionToken(id: pepa, token: 'Pepa'),
          const MentionToken(id: ops, token: 'Hermes Ops'),
        ],
      );
    });

    test('drops what a receiver must not trust, never throws', () {
      expect(parseMentionTokens('x', mentions: [pepa]), isEmpty);
      expect(parseMentionTokens(null, mentions: [pepa]), isEmpty);
      expect(
        parseMentionTokens(
          [
            'x',
            {'id': 7, 'token': 'a'},
            {'id': pepa},
            {'id': pepa, 'token': ''},
            {'id': pepa, 'token': ' padded '},
            {'id': pepa, 'token': 'two\nlines'},
            {'id': pepa, 'token': 'x' * (maxMentionToken + 1)},
            // Not in `mentions`: old clients and bots would not see it.
            {'id': ops, 'token': 'Ops'},
            {'id': pepa, 'token': 'Pepa'},
            {'id': pepa, 'token': 'pepa'},
          ],
          mentions: [pepa],
        ),
        [const MentionToken(id: pepa, token: 'Pepa')],
      );
    });

    test('stops at the mention limit', () {
      final raw = [
        for (var i = 0; i < 80; i++) {'id': pepa, 'token': 'n$i'},
      ];
      expect(parseMentionTokens(raw, mentions: [pepa]), hasLength(50));
    });

    test('encode leaves invalid tokens out', () {
      expect(
        encodeMentionTokens(const [
          MentionToken(id: pepa, token: 'Pepa'),
          MentionToken(id: ops, token: ''),
        ]),
        [
          {'id': pepa, 'token': 'Pepa'},
        ],
      );
    });
  });

  group('locateMentions', () {
    test('finds the sender token of every mentioned identity', () {
      const text = 'Ahoj @Pepa a @Hermes Ops, mrkni na to. @pepa?';
      final spans = locateMentions(
        text,
        mentions: [pepa, ops],
        tokens: const [
          MentionToken(id: pepa, token: 'Pepa'),
          MentionToken(id: ops, token: 'Hermes Ops'),
        ],
      );
      expect(
        [for (final s in spans) text.substring(s.start, s.end)],
        ['@Pepa', '@Hermes Ops', '@pepa'],
      );
      expect([for (final s in spans) s.id], [pepa, ops, pepa]);
    });

    test('the longest name wins and a word boundary is required', () {
      final spans = locateMentions(
        '@Hermes Ops @HermesBackup @Hermes-2 @Hermes!',
        mentions: [hermes, ops],
        tokens: const [
          MentionToken(id: hermes, token: 'Hermes'),
          MentionToken(id: ops, token: 'Hermes Ops'),
        ],
      );
      expect(spans, [
        const MentionSpan(start: 0, end: 11, id: ops),
        const MentionSpan(start: 36, end: 43, id: hermes),
      ]);
    });

    test('an e-mail address and a doubled @ are not mentions', () {
      expect(
        locateMentions(
          'mail pepa@Pepa.cz @@Pepa (@Pepa)',
          mentions: [pepa],
          tokens: const [MentionToken(id: pepa, token: 'Pepa')],
        ),
        [const MentionSpan(start: 26, end: 31, id: pepa)],
      );
    });

    test('one token for two identities marks nothing', () {
      expect(
        locateMentions(
          'hi @Pepa',
          mentions: [pepa, ops],
          tokens: const [
            MentionToken(id: pepa, token: 'Pepa'),
            MentionToken(id: ops, token: 'pepa'),
          ],
        ),
        isEmpty,
      );
    });

    test('an identity without a token is found by its public names', () {
      // An app before 1.4.0 or a bot: ids only, the text holds the profile
      // name or the handle.
      final spans = locateMentions(
        '@CT-AAAA-BBBB and @Hermes',
        mentions: [pepa, hermes],
        namesOf: (id) => id == pepa ? ['Josef', 'CT-AAAA-BBBB'] : ['Hermes'],
      );
      expect([for (final s in spans) s.id], [pepa, hermes]);
    });

    test('public names are not used for an identity that has a token', () {
      expect(
        locateMentions(
          '@Josef @Pepa',
          mentions: [pepa],
          tokens: const [MentionToken(id: pepa, token: 'Pepa')],
          namesOf: (_) => ['Josef'],
        ),
        [const MentionSpan(start: 7, end: 12, id: pepa)],
      );
    });

    test(
      'nothing without mentions, offsets survive emoji and case folding',
      () {
        expect(locateMentions('@Pepa', mentions: const []), isEmpty);
        const text = '😀 İ @Pepa';
        final span = locateMentions(
          text,
          mentions: [pepa],
          tokens: const [MentionToken(id: pepa, token: 'PEPA')],
        ).single;
        expect(text.substring(span.start, span.end), '@Pepa');
      },
    );
  });

  group('resolveTextMentions', () {
    const targets = [
      MentionTarget(id: pepa, names: ['Josef Novák', 'CT-AAAA-BBBB']),
      MentionTarget(id: ops, names: ['Hermes Ops', 'CT-R3B6-MMM3']),
      MentionTarget(id: hermes, names: ['Hermes', 'CT-96NG-BRG4']),
    ];

    test('exact names and handles, case-insensitive, as written', () {
      final tokens = resolveTextMentions(
        '@hermes ops deploy it, cc @Josef Novák and @CT-96NG-BRG4.',
        targets,
      );
      expect(tokens, [
        const MentionToken(id: ops, token: 'hermes ops'),
        const MentionToken(id: pepa, token: 'Josef Novák'),
        const MentionToken(id: hermes, token: 'CT-96NG-BRG4'),
      ]);
      expect(mentionIdsOf(tokens), [ops, pepa, hermes]);
    });

    test('an unknown or partial name resolves to nobody', () {
      expect(resolveTextMentions('@Josef and @Herm and a@Hermes', targets), [
        // `@Josef` alone is not the exact profile name.
      ]);
    });

    test('a name two members share resolves to nobody', () {
      expect(
        resolveTextMentions('@Alex hi @Bob', const [
          MentionTarget(id: pepa, names: ['Alex']),
          MentionTarget(id: ops, names: ['alex']),
          MentionTarget(id: hermes, names: ['Bob']),
        ]),
        [const MentionToken(id: hermes, token: 'Bob')],
      );
    });
  });

  test('replaceMentions rewrites the spans and keeps the rest', () {
    const text = 'hi @Pepa and @Ops!';
    final spans = locateMentions(
      text,
      mentions: [pepa, ops],
      tokens: const [
        MentionToken(id: pepa, token: 'Pepa'),
        MentionToken(id: ops, token: 'Ops'),
      ],
    );
    expect(
      replaceMentions(
        text,
        spans,
        (id) => id == pepa ? '@Josef (CT-AAAA-BBBB)' : null,
      ),
      'hi @Josef (CT-AAAA-BBBB) and @Ops!',
    );
  });
}
