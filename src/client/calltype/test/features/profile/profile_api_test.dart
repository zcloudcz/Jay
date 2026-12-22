import 'dart:typed_data';
import 'package:calltype/features/profile/profile_api.dart';
import 'package:calltype/features/profile/profile_types.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

const avatarId = 'a0000000-0000-4000-8000-000000000001';

class Adapter implements HttpClientAdapter {
  Adapter(this.respond);
  final Future<ResponseBody> Function(RequestOptions, Stream<Uint8List>?)
  respond;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => respond(options, requestStream);
  @override
  void close({bool force = false}) {}
}

HttpProfileApi client(Adapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
    ..httpClientAdapter = adapter;
  return HttpProfileApi(ApiClient(baseUrl: 'http://unused', dio: dio));
}

void main() {
  test(
    'HTTP publication preserves immutable id, safe revision and raw ciphertext',
    () async {
      final blob = Uint8List.fromList(List.generate(30, (i) => i));
      final api = client(
        Adapter((options, stream) async {
          expect(options.method, 'PUT');
          expect(options.path, '/profile/avatar');
          expect(options.queryParameters, {
            'id': avatarId,
            'version': 9007199254740991,
          });
          expect(options.contentType, 'application/octet-stream');
          expect(options.headers[Headers.contentLengthHeader], blob.length);
          expect(await stream!.expand((chunk) => chunk).toList(), blob);
          return ResponseBody.fromString('', 200);
        }),
      );
      await api.put(
        ProfileRecord(
          ProfileGrant(
            version: 9007199254740991,
            avatarId: avatarId,
            key: Uint8List(32),
            size: blob.length,
            digest: Uint8List(32),
          ),
          ciphertext: blob,
        ),
      );
    },
  );

  test('metadata rejects noncanonical ids and unsafe revisions', () async {
    var body = '{"version":0,"id":null}';
    final api = client(
      Adapter(
        (_, _) async => ResponseBody.fromString(
          body,
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        ),
      ),
    );
    expect((await api.head()).version, 0);
    body = '{"version":9007199254740992,"id":null}';
    await expectLater(api.head(), throwsFormatException);
    body = '{"version":1,"id":"not-a-uuid"}';
    await expectLater(api.head(), throwsFormatException);
  });

  test('CAS refusals are typed and removal never sends image bytes', () async {
    final api = client(
      Adapter((options, stream) async {
        expect(options.method, 'DELETE');
        expect(options.queryParameters, {'version': 7});
        expect(stream, isNull);
        return ResponseBody.fromString('', 409);
      }),
    );
    await expectLater(api.remove(7), throwsA(isA<ProfileConflict>()));
  });

  test('stream download rejects oversize and cancels the HTTP body', () async {
    var read = 0;
    var cancelled = false;
    Stream<Uint8List> body() async* {
      try {
        read++;
        yield Uint8List(ProfileCipher.maxCipherBytes);
        for (var i = 0; i < 1000; i++) {
          read++;
          yield Uint8List(1);
        }
      } finally {
        cancelled = true;
      }
    }

    final api = client(
      Adapter((options, _) async {
        expect(options.path, '/avatars/$avatarId');
        return ResponseBody(body(), 200);
      }),
    );
    await expectLater(api.fetch(avatarId), throwsFormatException);
    // Dio can prefetch a chunk, but cancellation must not drain the body.
    expect(read, lessThan(10));
    expect(cancelled, isTrue);
  });
}
