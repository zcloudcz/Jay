import 'dart:convert';

import 'package:calltype_protocol/messaging/ask.dart';
import 'package:test/test.dart';

const sales = 'b7e20000-0000-4000-8000-000000000001';

String convId(int i) =>
    'b7e20000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}';

void main() {
  const question = 'What did we decide about pricing?';
  final lines = [
    '[#sales 2026-11-28 14:02] Jana: Standard plan stays at 9 EUR.',
    '[#sales 2026-11-28 14:05] Martin: Agreed, no free tier.',
    '[#sales 2026-12-01 09:11] Jana: Annual discount 20 %.',
  ];
  const request = AskRequest(
    question: question,
    query: 'in:#sales after:30d',
    count: 3,
    truncated: false,
    sources: [AskSourceRef(conversationId: sales, title: 'sales', count: 3)],
  );

  test('the spec example: body and object agree', () {
    final body = composeAskBody(question, lines);
    expect(
      body,
      '$question\n---\n[History excerpt: 3 messages]\n${lines.join('\n')}',
    );
    final wire = jsonDecode(jsonEncode(request.toJson()));
    expect(parseAskRequest(wire, body: body), request);
    expect(askQuestionOfBody(body), question);
    expect(
      jsonEncode(request.toJson()),
      '{"v":1,"question":"$question","query":"in:#sales after:30d",'
      '"count":3,"truncated":false,"sources":[{"conversationId":"$sales",'
      '"title":"sales","count":3}]}',
    );
  });

  test('a question without excerpt is the whole body', () {
    final body = composeAskBody(question, const []);
    expect(body, question);
    const bare = AskRequest(question: question, count: 0, truncated: false);
    expect(parseAskRequest(bare.toJson(), body: body), bare);
    expect(
      composeAskBody(question, ['one line']),
      '$question\n---\n[History excerpt: 1 message]\none line',
    );
  });

  test('a body whose question differs makes the key ignored', () {
    expect(
      parseAskRequest(
        request.toJson(),
        body: composeAskBody('Something else?', lines),
      ),
      isNull,
    );
    expect(parseAskRequest(request.toJson(), body: 42), isNull);
    expect(
      parseAskRequest(request.toJson(), body: '$question\n${'x' * 25000}'),
      isNull,
    );
  });

  test('unknown keys ignored; invalid objects null and never throw', () {
    final good = request.toJson();
    expect(parseAskRequest({...good, 'later': true}), request);
    Map<String, dynamic> w(String k, Object? v) => {...good, k: v};
    Map<String, dynamic> src(Map<String, dynamic> s) => w('sources', [s]);
    for (final c in <Object?>[
      null,
      'ask',
      [],
      w('v', 2),
      w('question', ''),
      w('question', '   '),
      w('question', 'x' * (maxAskQuestionLength + 1)),
      w('question', 'a\n---\nb'),
      w('question', 5),
      w('query', 'x' * (maxAskQueryLength + 1)),
      w('query', 3),
      w('count', -1),
      w('count', 51),
      w('count', '3'),
      w('truncated', 'no'),
      w('sources', 'x'),
      w('sources', [
        for (var i = 0; i < 21; i++)
          {'conversationId': convId(i), 'title': 't', 'count': 1},
      ]),
      src({'conversationId': 'x', 'title': 't', 'count': 1}),
      src({'conversationId': sales, 'title': '', 'count': 1}),
      src({'conversationId': sales, 'title': ' t', 'count': 1}),
      src({'conversationId': sales, 'title': 'x' * 41, 'count': 1}),
      src({'conversationId': sales, 'title': 'a\nb', 'count': 1}),
      src({'conversationId': sales, 'title': 't', 'count': 51}),
      w('sources', [
        {'conversationId': sales, 'title': 't', 'count': 1},
        {'conversationId': sales, 'title': 'u', 'count': 1},
      ]),
      w('sources', [
        {'conversationId': convId(1), 'title': 't', 'count': 30},
        {'conversationId': convId(2), 'title': 'u', 'count': 30},
      ]),
      w('pad', 'x' * (maxAskObjectBytes)),
      w('x', Object()),
    ]) {
      expect(() => parseAskRequest(c), returnsNormally, reason: '$c');
      expect(parseAskRequest(c), isNull, reason: '$c');
    }
  });

  test('20 sources with the longest titles fit 8 KiB', () {
    // 40 characters of 4-byte emoji would be 160 bytes but 80 UTF-16
    // units; 40 three-byte characters are the largest title by both rules.
    final title = 'ř' * 20 + '€' * 20;
    expect(title.length, maxAskSourceTitleLength);
    final sources = [
      for (var i = 0; i < maxAskSources; i++)
        AskSourceRef(conversationId: convId(i), title: title, count: 2),
    ];
    final ask = AskRequest(
      question: 'q' * maxAskQuestionLength,
      query: 'x' * maxAskQueryLength,
      count: 40,
      truncated: true,
      sources: sources,
    );
    final json = ask.toJson();
    expect(
      utf8.encode(jsonEncode(json)).length,
      lessThanOrEqualTo(maxAskObjectBytes),
    );
    expect(parseAskRequest(json), ask);
  });

  test('an object above 8 KiB has no wire form (the body still goes)', () {
    final ask = AskRequest(
      // 2000 three-byte characters: 6000 bytes before any source.
      question: '€' * maxAskQuestionLength,
      count: 40,
      truncated: true,
      sources: [
        for (var i = 0; i < maxAskSources; i++)
          AskSourceRef(conversationId: convId(i), title: '€' * 40, count: 2),
      ],
    );
    expect(ask.tryToJson(), isNull);
    expect(ask.toJson, throwsArgumentError);
  });

  test('fitToJson keeps the marker: drops the query, then sources', () {
    final ask = AskRequest(
      question: '\u20ac' * maxAskQuestionLength,
      query: 'filter',
      count: 40,
      truncated: true,
      sources: [
        for (var i = 0; i < maxAskSources; i++)
          AskSourceRef(
            conversationId: convId(i),
            title: '\u20ac' * 40,
            count: 2,
          ),
      ],
    );
    final json = ask.fitToJson()!;
    expect(
      utf8.encode(jsonEncode(json)).length,
      lessThanOrEqualTo(maxAskObjectBytes),
    );
    final parsed = parseAskRequest(json)!;
    expect(parsed.question, ask.question);
    expect(parsed.count, 40);
    expect(parsed.query, '');
    expect(parsed.sources.length, lessThan(maxAskSources));
    expect(parsed.sources, ask.sources.sublist(0, parsed.sources.length));
  });

  test('fitToJson returns the full object when it fits', () {
    final ask = AskRequest(
      question: 'q',
      query: 'f',
      count: 0,
      truncated: false,
    );
    expect(ask.fitToJson(), ask.toJson());
  });

  test('fitToJson gives up only when the bare question is too big', () {
    // Control characters are escaped as six bytes each in JSON.
    final ask = AskRequest(
      question: 'a${'\u0001' * 1999}',
      count: 0,
      truncated: false,
    );
    expect(ask.fitToJson(), isNull);
  });

  test('askSourceTitle cuts to 40 characters and 160 bytes', () {
    expect(askSourceTitle('  sales\nteam\t '), 'sales team');
    expect(askSourceTitle('x' * 50), 'x' * 40);
    // Emoji are two UTF-16 units: 20 of them reach 40 characters.
    final emoji = '\u{1F680}' * 30;
    final cut = askSourceTitle(emoji);
    expect(cut, '\u{1F680}' * 20);
    expect(utf8.encode(cut).length, 80);
    expect(askSourceTitle('\u0001\u0002'), '?');
    expect(askSourceTitle(''), '?');
    for (final t in [cut, askSourceTitle('ř' * 60)]) {
      expect(
        AskSourceRef.fromJson({
          'conversationId': sales,
          'title': t,
          'count': 1,
        }),
        isNotNull,
        reason: t,
      );
    }
  });

  test('composeAskBody refuses what a receiver would not accept', () {
    expect(() => composeAskBody('', lines), throwsArgumentError);
    expect(() => composeAskBody('a\n---\nb', lines), throwsArgumentError);
    expect(() => composeAskBody(question, ['a\nb']), throwsArgumentError);
    expect(
      () => composeAskBody(question, ['x' * (maxAskBodyBytes)]),
      throwsArgumentError,
    );
  });
}
