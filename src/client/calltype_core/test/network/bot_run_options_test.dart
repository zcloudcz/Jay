import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Records the request and answers with [body].
class _Adapter implements HttpClientAdapter {
  _Adapter(this.body);
  final Object body;
  final requests = <({String method, String path, Object? data})>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add((
      method: options.method,
      path: options.path,
      data: options.data,
    ));
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

(ApiClient, _Adapter) _client(Object body) {
  final adapter = _Adapter(body);
  final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
    ..httpClientAdapter = adapter;
  return (ApiClient(baseUrl: 'https://api.test', dio: dio), adapter);
}

const _full = {
  'models': [
    {'id': 'sonnet', 'label': 'Sonnet (fast)'},
    {'id': 'opus', 'label': 'Opus (thorough)'},
  ],
  'efforts': ['low', 'medium', 'high'],
  'defaultModel': 'sonnet',
  'defaultEffort': 'low',
  'steer': 'native',
  'stop': true,
  'data': {'processing': 'remote', 'retention': 'session'},
};

const _fullOptions = BotRunOptions(
  models: [
    BotRunModel(id: 'sonnet', label: 'Sonnet (fast)'),
    BotRunModel(id: 'opus', label: 'Opus (thorough)'),
  ],
  efforts: ['low', 'medium', 'high'],
  defaultModel: 'sonnet',
  defaultEffort: 'low',
  steer: SteerSupport.native,
  stop: true,
  data: BotRunDataNote(
    processing: BotDataProcessing.remote,
    retention: BotDataRetention.session,
  ),
);

void main() {
  group('BotRunOptions', () {
    test('round trips the wire shape of arch-steering-model 2.2', () {
      expect(BotRunOptions.fromJson(_full), _fullOptions);
      expect(_fullOptions.toJson(), _full);
      expect(_fullOptions.isValid, isTrue);
    });

    test('fromJson skips bad rows and drops unlisted defaults', () {
      final parsed = BotRunOptions.fromJson({
        'models': [
          {'id': 'ok', 'label': 'OK'},
          {'id': 'has space', 'label': 'x'},
          {'id': 'ok', 'label': 'duplicate'},
          {'label': 'no id'},
          'junk',
        ],
        'efforts': ['low', 'High', 3, 'low'],
        'defaultModel': 'missing',
        'defaultEffort': 'high',
        'steer': 'teleport',
        'stop': 'yes',
        'data': {'processing': 'cloud', 'retention': 'none'},
      })!;
      expect(parsed.models, const [BotRunModel(id: 'ok', label: 'OK')]);
      expect(parsed.efforts, ['low']);
      expect(parsed.defaultModel, isNull);
      expect(parsed.defaultEffort, isNull);
      // Unknown steer level from a newer bot: the conservative promise.
      expect(parsed.steer, SteerSupport.queue);
      expect(parsed.stop, isFalse);
      expect(parsed.data, isNull);
    });

    test('fromJson of a non-object is null', () {
      expect(BotRunOptions.fromJson(null), isNull);
      expect(BotRunOptions.fromJson('x'), isNull);
      expect(BotRunOptions.fromJson(const []), isNull);
    });

    test('isValid mirrors the server rules', () {
      BotRunOptions models(int n, {String label = 'L'}) => BotRunOptions(
        models: [
          for (var i = 0; i < n; i++) BotRunModel(id: 'm$i', label: label),
        ],
      );
      expect(models(20).isValid, isTrue);
      expect(models(21).isValid, isFalse);
      expect(models(1, label: 'l' * 40).isValid, isTrue);
      expect(models(1, label: 'l' * 41).isValid, isFalse);
      expect(models(1, label: '  ').isValid, isFalse);
      expect(
        const BotRunOptions(
          models: [
            BotRunModel(id: 'a', label: 'A'),
            BotRunModel(id: 'a', label: 'B'),
          ],
        ).isValid,
        isFalse,
      );
      expect(
        const BotRunOptions(efforts: ['a', 'b', 'c', 'd', 'e', 'f']).isValid,
        isTrue,
      );
      expect(
        const BotRunOptions(
          efforts: ['a', 'b', 'c', 'd', 'e', 'f', 'g'],
        ).isValid,
        isFalse,
      );
      expect(const BotRunOptions(efforts: ['a', 'a']).isValid, isFalse);
      expect(const BotRunOptions(efforts: ['High']).isValid, isFalse);
      expect(const BotRunOptions(defaultModel: 'x').isValid, isFalse);
      expect(const BotRunOptions(defaultEffort: 'x').isValid, isFalse);
    });
  });

  group('ApiClient', () {
    test('getBotMenu reads commands and run in one request', () async {
      final (api, adapter) = _client({
        'commands': [
          {'command': 'help', 'description': 'Help'},
        ],
        'run': _full,
      });
      final menu = await api.getBotMenu('bot-1');
      expect(menu.commands, const [
        BotCommand(command: 'help', description: 'Help'),
      ]);
      expect(menu.run, _fullOptions);
      expect(adapter.requests.single.path, '/devices/bot-1/bot-commands');
    });

    test('getBotMenu: run null and an old server without run', () async {
      final (api, _) = _client({'commands': [], 'run': null});
      expect((await api.getBotMenu('bot-1')).run, isNull);
      final (old, _) = _client({'commands': []});
      expect((await old.getBotMenu('bot-1')).run, isNull);
      // Existing callers keep the plain list.
      expect(await old.getBotCommands('bot-1'), isEmpty);
    });

    test('setBotRunOptions PUTs the object and returns it as stored', () async {
      final (api, adapter) = _client(_full);
      expect(await api.setBotRunOptions('bot-1', _fullOptions), _fullOptions);
      final r = adapter.requests.single;
      expect((r.method, r.path), ('PUT', '/devices/bot-1/bot-run-options'));
      expect(r.data, _full);
    });

    test('setBotRunOptions(null) clears with an empty object', () async {
      final (api, adapter) = _client({'models': [], 'efforts': []});
      expect(await api.setBotRunOptions('bot-1', null), isNull);
      expect(adapter.requests.single.data, <String, dynamic>{});
    });

    test('setBotPolicy sends the spaces extension only when set', () async {
      final (api, adapter) = _client({'mode': 'owners', 'owners': []});
      await api.setBotPolicy(
        'bot-1',
        mode: 'owners',
        ownerIds: ['c3d4'],
        spaceIds: ['s1'],
        directSpaceIds: ['s2'],
        groupIds: ['g1'],
      );
      expect(adapter.requests.single.data, {
        'mode': 'owners',
        'owners': <String>[],
        'ownerIds': ['c3d4'],
        'spaceIds': ['s1'],
        'directSpaceIds': ['s2'],
        'groupIds': ['g1'],
      });
    });
  });
}
