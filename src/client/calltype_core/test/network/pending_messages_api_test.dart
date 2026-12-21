import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/network/api_client.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Records every request and answers with [status] / [body]. The shapes
/// asserted below are the contract of
/// docs/superpowers/specs/2026-12-19-background-sync.md, section 2.
class _Adapter implements HttpClientAdapter {
  _Adapter({this.status = 200, this.body});
  final int status;
  final Object? body;
  final requests = <({String method, Uri uri, Object? data})>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add((
      method: options.method,
      uri: options.uri,
      data: options.data,
    ));
    return ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

(ApiClient, _Adapter) _client({int status = 200, Object? body}) {
  final adapter = _Adapter(status: status, body: body);
  final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
    ..httpClientAdapter = adapter;
  return (ApiClient(baseUrl: 'https://api.test', dio: dio), adapter);
}

void main() {
  test('getPendingMessages sends cursor and limit and keeps the hub field '
      'names', () async {
    final (api, adapter) = _client(
      body: {
        'messages': [
          {
            'cursor': '41',
            'messageId': 'm1',
            'senderId': 's1',
            'senderPrimaryId': 'p1',
            'encryptedBody': 'AQID',
            'createdAt': '2026-12-19T10:00:00Z',
            'groupId': null,
          },
        ],
        'more': true,
      },
    );

    final first = await api.getPendingMessages();
    final next = await api.getPendingMessages(after: '41', limit: 10);

    expect(adapter.requests[0].method, 'GET');
    expect(adapter.requests[0].uri.path, '/messages/pending');
    expect(adapter.requests[0].uri.queryParameters, {'limit': '50'});
    expect(adapter.requests[1].uri.queryParameters, {
      'after': '41',
      'limit': '10',
    });
    expect(first.more, isTrue);
    expect(first.messages.single, {
      'cursor': '41',
      'messageId': 'm1',
      'senderId': 's1',
      'senderPrimaryId': 'p1',
      'encryptedBody': 'AQID',
      'createdAt': '2026-12-19T10:00:00Z',
      'groupId': null,
    });
    expect(next.messages, hasLength(1));
  });

  test('an old server answers 404, which the caller reads as "no '
      'background sync"', () async {
    final (api, _) = _client(status: 404);
    await expectLater(
      api.getPendingMessages(),
      throwsA(
        isA<DioException>().having(
          (e) => e.response?.statusCode,
          'status',
          404,
        ),
      ),
    );
  });

  test('acknowledgeMessages posts the sender and message ids', () async {
    final (api, adapter) = _client(status: 204);

    await api.acknowledgeMessages([
      (senderId: 's1', messageId: 'm1'),
      (senderId: 's2', messageId: 'm2'),
    ]);

    final request = adapter.requests.single;
    expect(request.method, 'POST');
    expect(request.uri.path, '/messages/ack');
    expect(request.data, {
      'items': [
        {'senderId': 's1', 'messageId': 'm1'},
        {'senderId': 's2', 'messageId': 'm2'},
      ],
    });
  });

  test('declinePendingCall posts to the call id, escaped', () async {
    final (api, adapter) = _client(status: 204);
    await api.declinePendingCall('5b6c7d8e-1f2a-4b3c-9d4e-0a1b2c3d4e5f');
    await api.declinePendingCall('a/b c');
    expect(adapter.requests.map((r) => '${r.method} ${r.uri.path}'), [
      'POST /calls/pending/5b6c7d8e-1f2a-4b3c-9d4e-0a1b2c3d4e5f/decline',
      'POST /calls/pending/a%2Fb%20c/decline',
    ]);
  });
}
