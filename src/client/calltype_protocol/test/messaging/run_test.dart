import 'dart:convert';

import 'package:calltype_protocol/messaging/run_options.dart';
import 'package:calltype_protocol/messaging/run_state.dart';
import 'package:test/test.dart';

const bot = '77f00000-0000-4000-8000-000000000001';
const groupId = '91aa0000-0000-4000-8000-000000000002';
const person = '8a1d0000-0000-4000-8000-000000000003';

void main() {
  group('parseRunRequest', () {
    test('full object', () {
      expect(
        parseRunRequest({
          'v': 1,
          'bot': bot,
          'model': 'opus',
          'effort': 'high',
          'mode': 'steer',
          'runId': 'r8fk2m1q',
        }),
        const RunRequest(
          bot: bot,
          model: 'opus',
          effort: 'high',
          mode: RunMode.steer,
          runId: 'r8fk2m1q',
        ),
      );
    });

    test('only the bot; defaults; unknown keys ignored', () {
      final r = parseRunRequest({'v': 1, 'bot': bot, 'later': 1})!;
      expect(r, const RunRequest(bot: bot));
      expect(r.effectiveMode, RunMode.steer);
      expect(r.hasChoice, isFalse);
    });

    test('every mode', () {
      for (final m in RunMode.values) {
        expect(parseRunRequest({'v': 1, 'bot': bot, 'mode': m.name})?.mode, m);
      }
    });

    test('model ids with the full alphabet', () {
      for (final id in ['a', 'gpt-5:mini', 'claude_opus.4', 'X' * 64]) {
        expect(
          parseRunRequest({'v': 1, 'bot': bot, 'model': id})?.model,
          id,
          reason: id,
        );
      }
    });

    test('invalid objects are ignored and never throw', () {
      Map<String, dynamic> o(Map<String, dynamic> e) => {
        'v': 1,
        'bot': bot,
        ...e,
      };
      for (final c in <Object?>[
        null,
        'run',
        [bot],
        {'bot': bot},
        {'v': 2, 'bot': bot},
        {'v': 1},
        {'v': 1, 'bot': bot.toUpperCase()},
        {'v': 1, 'bot': 'CT-AB12-CD34'},
        o({'model': ''}),
        o({'model': 'has space'}),
        o({'model': 'x' * 65}),
        o({'model': 5}),
        o({'effort': 'High'}),
        o({'effort': 'x' * 17}),
        o({'mode': 'later'}),
        o({'mode': 1}),
        o({'runId': 'short'}),
        o({'runId': 'UPPERCASE1'}),
        o({'runId': 'a' * 17}),
        o({'runId': 'r8fk-2m1q'}),
        o({'pad': 'x' * 500}),
        o({'x': Object()}),
      ]) {
        expect(() => parseRunRequest(c), returnsNormally, reason: '$c');
        expect(parseRunRequest(c), isNull, reason: '$c');
      }
    });

    test('512 bytes is the bound', () {
      final base = utf8
          .encode(jsonEncode({'v': 1, 'bot': bot, 'p': ''}))
          .length;
      expect(
        parseRunRequest({'v': 1, 'bot': bot, 'p': 'x' * (512 - base)}),
        isNotNull,
      );
      expect(
        parseRunRequest({'v': 1, 'bot': bot, 'p': 'x' * (513 - base)}),
        isNull,
      );
    });

    test('toJson round trip and refusal', () {
      const ok = RunRequest(
        bot: bot,
        model: 'sonnet',
        mode: RunMode.interrupt,
        runId: 'abcd1234',
      );
      expect(
        jsonEncode(ok.toJson()),
        '{"v":1,"bot":"$bot","model":"sonnet","mode":"interrupt",'
        '"runId":"abcd1234"}',
      );
      expect(parseRunRequest(jsonDecode(jsonEncode(ok.toJson()))), ok);
      for (final bad in const [
        RunRequest(bot: 'nope'),
        RunRequest(bot: bot, model: 'a b'),
        RunRequest(bot: bot, effort: 'LOW'),
        RunRequest(bot: bot, runId: 'x'),
      ]) {
        expect(bad.toJson, throwsArgumentError, reason: '$bad');
      }
    });
  });

  group('BotRunState', () {
    BotRunState sample({BotRunInfo? run, List<BotRunResult>? results}) =>
        BotRunState(
          bot: bot,
          conversation: groupId,
          seq: 12,
          at: 1765270805000,
          queued: 2,
          run:
              run ??
              const BotRunInfo(
                id: 'r8fk2m1q',
                phase: BotRunPhase.running,
                initiator: person,
                startedAt: 1765270790000,
                steer: SteerSupport.native,
              ),
          results:
              results ??
              const [
                BotRunResult(
                  messageId: '5e1f0000-0000-4000-8000-000000000004',
                  outcome: BotMessageOutcome.queued,
                  position: 2,
                ),
              ],
          you: const BotRunRights(
            chat: true,
            steer: false,
            stop: false,
            model: true,
            models: ['sonnet'],
          ),
        );

    test('encodes the spec example shape and decodes it', () {
      final body = sample().encode();
      final json = jsonDecode(body) as Map;
      expect(json.keys.toList(), [
        'v',
        'bot',
        'conversation',
        'threadRoot',
        'seq',
        'at',
        'run',
        'queued',
        'results',
        'you',
      ]);
      expect(json['run'], {
        'id': 'r8fk2m1q',
        'state': 'running',
        'initiator': person,
        'startedAt': 1765270790000,
        'steer': 'native',
        'outcome': null,
        'sideEffects': null,
      });
      final s = BotRunState.decode(body)!;
      expect(s.run!.phase, BotRunPhase.running);
      expect(s.results.single.position, 2);
      expect(s.you.models, ['sonnet']);
      expect(s.conversationKey, groupId);
    });

    test('ended run needs outcome and side effects', () {
      const ended = BotRunInfo(
        id: 'r8fk2m1q',
        phase: BotRunPhase.ended,
        initiator: person,
        startedAt: 1,
        steer: SteerSupport.queue,
        outcome: BotRunOutcome.stopFailed,
        sideEffects: BotRunSideEffects.unknown,
      );
      final s = BotRunState.decode(sample(run: ended).encode())!;
      expect(s.run!.outcome, BotRunOutcome.stopFailed);
      expect(s.run!.sideEffects, BotRunSideEffects.unknown);
      expect(
        (jsonDecode(sample(run: ended).encode()) as Map)['run']['outcome'],
        'stop_failed',
      );

      final json = jsonDecode(sample(run: ended).encode()) as Map;
      (json['run'] as Map)['outcome'] = null;
      expect(BotRunState.decode(jsonEncode(json)), isNull);
    });

    test('idle state (run null) with a thread key', () {
      final idle = BotRunState(
        bot: bot,
        conversation: groupId,
        threadRoot: 'root-1',
        seq: 1,
        at: 0,
        queued: 0,
        you: const BotRunRights(
          chat: true,
          steer: true,
          stop: true,
          model: false,
        ),
      );
      final s = BotRunState.decode(idle.encode())!;
      expect(s.run, isNull);
      expect(s.you.models, isNull);
      expect(s.conversationKey, '$groupId#root-1');
    });

    test('result entries with an unknown outcome are skipped', () {
      final json = jsonDecode(sample().encode()) as Map;
      (json['results'] as List).add({
        'messageId': 'm2',
        'outcome': 'teleported',
        'reason': null,
        'position': null,
      });
      (json['results'] as List).add({
        'messageId': 'm3',
        'outcome': 'refused',
        'reason': 'some_future_reason',
        'position': null,
      });
      (json['results'] as List).add({
        'messageId': 'm4',
        'outcome': 'dropped',
        'reason': 'Not A Code',
      });
      final s = BotRunState.decode(jsonEncode(json))!;
      expect(s.results.map((r) => r.messageId), [
        '5e1f0000-0000-4000-8000-000000000004',
        'm3',
        'm4',
      ]);
      expect(s.results[1].reason, 'some_future_reason');
      expect(s.results[2].reason, isNull);
    });

    test('every known reason survives a round trip', () {
      final results = [
        for (final r in BotRunReason.all)
          BotRunResult(
            messageId: 'm-$r',
            outcome: BotMessageOutcome.refused,
            reason: r,
          ),
      ];
      final s = BotRunState.decode(sample(results: results).encode())!;
      expect(s.results.map((r) => r.reason).toSet(), BotRunReason.all);
    });

    test('invalid states are null and never throw', () {
      final good = jsonDecode(sample().encode()) as Map<String, dynamic>;
      Map<String, dynamic> with_(String key, Object? value) => {
        ...good,
        key: value,
      };
      Map<String, dynamic> withRun(String key, Object? value) => {
        ...good,
        'run': {...good['run'] as Map, key: value},
      };
      final cases = <Object?>[
        null,
        42,
        'not json',
        '[]',
        jsonEncode(with_('v', 2)),
        jsonEncode(with_('bot', 'x')),
        jsonEncode(with_('conversation', 'x')),
        jsonEncode(with_('threadRoot', '')),
        jsonEncode(with_('seq', 0)),
        jsonEncode(with_('at', -1)),
        jsonEncode(with_('queued', -1)),
        jsonEncode(with_('queued', maxBotRunQueue + 1)),
        jsonEncode(with_('you', null)),
        jsonEncode(with_('you', {'chat': true})),
        jsonEncode(
          with_('you', {
            'chat': true,
            'steer': true,
            'stop': true,
            'model': true,
            'models': ['bad id'],
          }),
        ),
        jsonEncode(with_('results', 'x')),
        jsonEncode(
          with_('results', [
            for (var i = 0; i < 11; i++)
              {'messageId': 'm$i', 'outcome': 'done'},
          ]),
        ),
        jsonEncode(withRun('state', 'paused')),
        jsonEncode(withRun('steer', 'telepathy')),
        jsonEncode(withRun('id', 'X')),
        jsonEncode(withRun('initiator', 'x')),
        jsonEncode(with_('pad', 'x' * 4096)),
      ];
      for (final c in cases) {
        expect(() => BotRunState.decode(c), returnsNormally, reason: '$c');
        expect(BotRunState.decode(c), isNull, reason: '$c');
      }
    });

    test('a queued result without a position is skipped', () {
      final json = jsonDecode(sample().encode()) as Map;
      (json['results'] as List).first['position'] = null;
      expect(BotRunState.decode(jsonEncode(json))!.results, isEmpty);
    });

    test('ten results of the largest kind fit 4 KiB', () {
      final results = [
        for (var i = 0; i < maxBotRunResults; i++)
          BotRunResult(
            messageId: 'm' * 63 + '$i',
            outcome: BotMessageOutcome.queued,
            reason: BotRunReason.leftConversation,
            position: maxBotRunQueue,
          ),
      ];
      final state = BotRunState(
        bot: bot,
        conversation: groupId,
        threadRoot: 'r' * 64,
        seq: 9007199254740991,
        at: 9007199254740991,
        queued: maxBotRunQueue,
        run: const BotRunInfo(
          id: 'abcdefghabcdefgh',
          phase: BotRunPhase.ended,
          initiator: person,
          startedAt: 9007199254740991,
          steer: SteerSupport.restart,
          outcome: BotRunOutcome.stopFailed,
          sideEffects: BotRunSideEffects.unknown,
        ),
        results: results,
        you: BotRunRights(
          chat: true,
          steer: true,
          stop: true,
          model: true,
          models: [for (var i = 0; i < 20; i++) '${'x' * 40}$i'],
        ),
      );
      final body = state.encode();
      expect(utf8.encode(body).length, lessThanOrEqualTo(maxBotRunStateBytes));
      expect(BotRunState.decode(body)!.results, hasLength(10));
    });

    test('encode refuses what a receiver would drop', () {
      expect(
        () => sample(
          results: [
            for (var i = 0; i < 11; i++)
              BotRunResult(messageId: 'm$i', outcome: BotMessageOutcome.done),
          ],
        ).encode(),
        throwsArgumentError,
      );
      expect(
        () => sample(
          results: const [
            BotRunResult(messageId: 'm', outcome: BotMessageOutcome.queued),
          ],
        ).encode(),
        throwsArgumentError,
      );
    });
  });

  group('BotRunQuery', () {
    test('round trip', () {
      const q = BotRunQuery(conversation: groupId, threadRoot: 'root');
      expect(
        q.encode(),
        '{"v":1,"conversation":"$groupId","threadRoot":"root"}',
      );
      expect(BotRunQuery.decode(q.encode()), q);
      const main = BotRunQuery(conversation: groupId);
      expect(BotRunQuery.decode(main.encode()), main);
    });

    test('invalid queries are null and never throw', () {
      for (final c in <Object?>[
        null,
        '',
        '{}',
        jsonEncode({'v': 2, 'conversation': groupId}),
        jsonEncode({'v': 1, 'conversation': 'x'}),
        jsonEncode({'v': 1, 'conversation': groupId, 'threadRoot': 5}),
        jsonEncode({'v': 1, 'conversation': groupId, 'p': 'x' * 600}),
      ]) {
        expect(BotRunQuery.decode(c), isNull, reason: '$c');
      }
      expect(
        () => const BotRunQuery(conversation: 'x').encode(),
        throwsArgumentError,
      );
    });
  });
}
