import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:calltype_core/auth/auth_service.dart';
import 'package:calltype_core/devices/identity_key_sync.dart'
    show clearIdentityKeyCopyOnRejection;
import 'package:calltype_protocol/crypto/key_manager.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/secret_store.dart';

/// Tests for [AuthService] and the ApiClient auth interceptor.
///
/// HTTP is faked at the Dio adapter level (no real network), and
/// SecureStorage is replaced with an in-memory fake — platform channels
/// are never touched. This lets us verify the full token lifecycle:
/// fetch, cache, forced refresh, Bearer attachment, and the 401 retry.
void main() {
  group('AuthService', () {
    test('returns null when device is not registered', () async {
      final storage = _InMemorySecureStorage(); // no deviceId / secret
      final adapter = _FakeAdapter((_) => _tokenResponse());
      final service = AuthService(
        secureStorage: storage,
        baseUrl: 'https://api.test',
        dio: _dioWith(adapter),
      );

      final token = await service.getToken();

      expect(token, isNull);
      // No registration = no credentials = the token endpoint must not
      // even be called.
      expect(adapter.requestCount, 0);
    });

    test('exchanges device secret for a token and caches it', () async {
      final storage = _registeredStorage();
      final adapter = _FakeAdapter((options) {
        // Verify the exchange carries the stored credentials.
        expect(options.path, '/auth/token');
        final body = options.data as Map<String, dynamic>;
        expect(body['deviceId'], 'device-123');
        expect(body['deviceSecret'], 'secret-abc');
        return _tokenResponse(token: 'jwt-1');
      });
      final service = AuthService(
        secureStorage: storage,
        baseUrl: 'https://api.test',
        dio: _dioWith(adapter),
      );

      final token1 = await service.getToken();
      final token2 = await service.getToken();

      expect(token1, 'jwt-1');
      expect(token2, 'jwt-1');
      // Second call must come from the cache — the token is valid for
      // 24 hours and the auth endpoint is rate-limited to 10 req/min.
      expect(adapter.requestCount, 1);
    });

    // Spec 2026-12-19-background-sync: every push wake without the app
    // builds a new AuthService; the server allows 10 exchanges a minute.
    group('a persisted token (background sync)', () {
      AuthService build(_InMemorySecureStorage storage, _FakeAdapter adapter) =>
          AuthService(
            secureStorage: storage,
            baseUrl: 'https://api.test',
            dio: _dioWith(adapter),
            persistToken: true,
          );

      test('a burst of eleven wakes spends one exchange', () async {
        final storage = _registeredStorage();
        final adapter = _FakeAdapter((_) => _tokenResponse(token: 'jwt-1'));
        for (var wake = 0; wake < 11; wake++) {
          expect(await build(storage, adapter).getToken(), 'jwt-1');
        }
        // The production "auth" policy is 10 per minute and address.
        expect(adapter.requestCount, 1);
      });

      test('an instance without the option neither reads nor writes it',
          () async {
        final storage = _registeredStorage();
        final adapter = _FakeAdapter((_) => _tokenResponse(token: 'jwt-1'));
        await build(storage, adapter).getToken();
        final plain = AuthService(
          secureStorage: storage,
          baseUrl: 'https://api.test',
          dio: _dioWith(adapter),
        );
        await plain.getToken();
        expect(adapter.requestCount, 2);
      });

      test('another device, an expired or a broken entry mean an exchange',
          () async {
        for (final entry in [
          jsonEncode({
            'deviceId': 'someone-else',
            'token': 'old',
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 5))
                .toIso8601String(),
          }),
          jsonEncode({
            'deviceId': 'device-123',
            'token': 'old',
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 2))
                .toIso8601String(),
          }),
          'not json',
        ]) {
          final storage = _registeredStorage()
            ..values[AuthService.tokenCacheKey] = entry;
          final adapter = _FakeAdapter((_) => _tokenResponse(token: 'new'));
          expect(await build(storage, adapter).getToken(), 'new');
          expect(adapter.requestCount, 1);
        }
      });

      test('a forced refresh replaces the stored token, clearToken drops it',
          () async {
        final storage = _registeredStorage();
        var n = 0;
        final adapter = _FakeAdapter((_) => _tokenResponse(token: 'jwt-${++n}'));
        final first = build(storage, adapter);
        expect(await first.getToken(), 'jwt-1');
        // The server rejected the token (401 retry of the API client).
        expect(await first.getToken(forceRefresh: true), 'jwt-2');
        expect(await build(storage, adapter).getToken(), 'jwt-2');
        first.clearToken();
        await Future<void>.delayed(Duration.zero);
        expect(storage.values.containsKey(AuthService.tokenCacheKey), isFalse);
      });
    });

    // Review 2 of 1.6.0: a companion that was offline while its primary
    // deleted the whole identity is never sent a list that removes it.
    // The rejected exchange of its stored credentials is the only answer
    // it gets, and the copy of the identity signing key must go on it.
    group('a device the server deleted while it was offline', () {
      Future<(KeyManager, String, AuthService)> companion(int status) async {
        final storage = _registeredStorage();
        final keys = KeyManager(secureStorage: storage);
        await keys.storeSyncedIdentitySigningSeed(List.filled(32, 7));
        final waiting = await keys.sealIdentityKeyInTransit('{"seed":1}');
        final queued = <Future<void> Function()>[];
        final service = AuthService(
          secureStorage: storage,
          baseUrl: 'https://api.test',
          dio: _dioWith(
            _FakeAdapter(
              (_) => _jsonResponse({
                'error': 'Invalid credentials.',
              }, statusCode: status),
            ),
          ),
          onCredentialsRejected: () => clearIdentityKeyCopyOnRejection(
            keys: keys,
            // A queue that is busy (it may be the caller of this very
            // exchange): the copy must be gone without waiting for it.
            inQueue: (action) async => queued.add(action),
          ),
        );
        return (keys, waiting, service);
      }

      test('401 for the stored credentials deletes the identity key copy '
          'and the key that seals a waiting one', () async {
        final (keys, waiting, service) = await companion(401);
        await expectLater(service.getToken(), throwsA(isA<DioException>()));
        expect(await keys.getSyncedIdentitySigningKeyPair(), isNull);
        expect(await keys.openIdentityKeyInTransit(waiting), isNull);
      });

      test('an answer that says nothing about the device keeps it', () async {
        for (final status in [429, 500, 503]) {
          final (keys, waiting, service) = await companion(status);
          await expectLater(service.getToken(), throwsA(isA<DioException>()));
          expect(
            await keys.getSyncedIdentitySigningKeyPair(),
            isNotNull,
            reason: '$status',
          );
          expect(
            await keys.openIdentityKeyInTransit(waiting),
            isNotNull,
            reason: '$status',
          );
        }
      });

      test('a hook that fails still reports the rejection', () async {
        final service = AuthService(
          secureStorage: _registeredStorage(),
          baseUrl: 'https://api.test',
          dio: _dioWith(
            _FakeAdapter((_) => _jsonResponse({}, statusCode: 401)),
          ),
          onCredentialsRejected: () async => throw StateError('secret store'),
        );
        await expectLater(service.getToken(), throwsA(isA<DioException>()));
      });
    });

    test('concurrent callers share one in-flight token exchange', () async {
      final storage = _registeredStorage();
      final adapter = _FakeAdapter((_) => _tokenResponse());
      final service = AuthService(
        secureStorage: storage,
        baseUrl: 'https://api.test',
        dio: _dioWith(adapter),
      );

      // Fire several requests before the first completes — they must all
      // join the same exchange instead of hammering the rate-limited endpoint.
      final tokens = await Future.wait([
        service.getToken(),
        service.getToken(),
        service.getToken(),
      ]);

      expect(tokens, everyElement(isNotNull));
      expect(adapter.requestCount, 1);
    });

    test('forceRefresh bypasses the cache', () async {
      final storage = _registeredStorage();
      var counter = 0;
      final adapter = _FakeAdapter((_) => _tokenResponse(token: 'jwt-${++counter}'));
      final service = AuthService(
        secureStorage: storage,
        baseUrl: 'https://api.test',
        dio: _dioWith(adapter),
      );

      final first = await service.getToken();
      final refreshed = await service.getToken(forceRefresh: true);

      expect(first, 'jwt-1');
      expect(refreshed, 'jwt-2');
      expect(adapter.requestCount, 2);
    });

    test('clearToken drops the cache', () async {
      final storage = _registeredStorage();
      final adapter = _FakeAdapter((_) => _tokenResponse());
      final service = AuthService(
        secureStorage: storage,
        baseUrl: 'https://api.test',
        dio: _dioWith(adapter),
      );

      await service.getToken();
      service.clearToken();
      await service.getToken();

      expect(adapter.requestCount, 2);
    });

    // Spec 2026-12-15-send-reliability C2b (review 2): one hung exchange
    // must not hold every later caller.
    test('a token exchange that never answers is given up after the limit; '
        'joined callers fail with it and the next call starts a NEW '
        'exchange that works', () async {
      var stalled = true;
      final adapter = _FakeAdapter(
        (_) => stalled ? Completer<ResponseBody>().future : _tokenResponse(),
      );
      final service = AuthService(
        secureStorage: _registeredStorage(),
        baseUrl: 'https://api.test',
        dio: _dioWith(adapter),
        exchangeTimeout: const Duration(milliseconds: 30),
      );

      final first = service.getToken();
      final joined = service.getToken();
      await expectLater(first, throwsA(isA<TimeoutException>()));
      await expectLater(joined, throwsA(isA<TimeoutException>()));
      expect(adapter.requestCount, 1);

      // The network is back: nothing of the hung exchange is left.
      stalled = false;
      expect(await service.getToken(), 'jwt-test');
      expect(adapter.requestCount, 2);
    });
  });

  group('ApiClient auth interceptor', () {
    // Review 2: Dio does not await an async request interceptor, so a
    // throwing token exchange used to leave the request pending for ever.
    test('a failed token exchange (app started offline) FAILS the request '
        'instead of leaving it pending, and the same client works once the '
        'network is back', () async {
      var online = false;
      final authAdapter = _FakeAdapter((options) {
        if (!online) {
          throw DioException.connectionError(
            requestOptions: options,
            reason: 'no route to host',
          );
        }
        return _tokenResponse(token: 'jwt-online');
      });
      final apiAdapter = _FakeAdapter(
        (_) => _jsonResponse({'deviceId': 'peer', 'identityKey': 'ik'}),
      );
      final client = ApiClient(
        baseUrl: 'https://api.test',
        authService: AuthService(
          secureStorage: _registeredStorage(),
          baseUrl: 'https://api.test',
          dio: _dioWith(authAdapter),
        ),
        dio: _dioWith(apiAdapter),
      );

      await expectLater(
        // Without the fix this never completes: the limit is the failure.
        client.getKeyBundle('peer').timeout(const Duration(seconds: 5)),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.connectionError,
          ),
        ),
      );
      expect(apiAdapter.requestCount, 0);

      online = true;
      await client.getKeyBundle('peer');
      expect(apiAdapter.requestCount, 1);
    });

    test('a token exchange that never answers fails the request as a '
        'timeout', () async {
      final client = ApiClient(
        baseUrl: 'https://api.test',
        authService: AuthService(
          secureStorage: _registeredStorage(),
          baseUrl: 'https://api.test',
          dio: _dioWith(_FakeAdapter((_) => Completer<ResponseBody>().future)),
          exchangeTimeout: const Duration(milliseconds: 30),
        ),
        dio: _dioWith(_FakeAdapter((_) => _jsonResponse(const {}))),
      );
      await expectLater(
        client.getKeyBundle('peer').timeout(const Duration(seconds: 5)),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.connectionTimeout,
          ),
        ),
      );
    });
    test('attaches Bearer header to API requests', () async {
      final authService = _authServiceReturning('jwt-xyz');

      String? capturedAuth;
      final apiAdapter = _FakeAdapter((options) {
        capturedAuth = options.headers['Authorization'] as String?;
        return _jsonResponse({'deviceId': 'peer', 'identityKey': 'ik'});
      });
      final client = ApiClient(
        baseUrl: 'https://api.test',
        authService: authService,
        dio: _dioWith(apiAdapter),
      );

      await client.getKeyBundle('peer');

      expect(capturedAuth, 'Bearer jwt-xyz');
    });

    test('sends request without header when device not registered', () async {
      final authService = AuthService(
        secureStorage: _InMemorySecureStorage(),
        baseUrl: 'https://api.test',
        dio: _dioWith(_FakeAdapter((_) => _tokenResponse())),
      );

      Map<String, dynamic>? capturedHeaders;
      final apiAdapter = _FakeAdapter((options) {
        capturedHeaders = options.headers;
        return _jsonResponse({
          'deviceId': 'd',
          'userHandle': 'CT-AAAA-BBBB',
          'deviceSecret': 's',
        });
      });
      final client = ApiClient(
        baseUrl: 'https://api.test',
        authService: authService,
        dio: _dioWith(apiAdapter),
      );

      // Registration is the one call that legitimately runs unauthenticated.
      await client.registerDevice(
        identityKey: 'ik',
        signedPreKey: 'spk',
        oneTimePreKeys: const [],
      );

      expect(capturedHeaders?['Authorization'], isNull);
    });

    test('retries once with a fresh token after 401', () async {
      var tokenCounter = 0;
      final authService = AuthService(
        secureStorage: _registeredStorage(),
        baseUrl: 'https://api.test',
        dio: _dioWith(
          _FakeAdapter((_) => _tokenResponse(token: 'jwt-${++tokenCounter}')),
        ),
      );

      final seenAuthHeaders = <String?>[];
      final apiAdapter = _FakeAdapter((options) {
        seenAuthHeaders.add(options.headers['Authorization'] as String?);
        // First attempt is rejected (e.g. server restarted with a new
        // signing key); the replay with a fresh token succeeds.
        if (seenAuthHeaders.length == 1) {
          return _jsonResponse({'error': 'expired'}, statusCode: 401);
        }
        return _jsonResponse({'deviceId': 'peer', 'identityKey': 'ik'});
      });
      final client = ApiClient(
        baseUrl: 'https://api.test',
        authService: authService,
        dio: _dioWith(apiAdapter),
      );

      final bundle = await client.getKeyBundle('peer');

      expect(bundle['identityKey'], 'ik');
      expect(seenAuthHeaders, ['Bearer jwt-1', 'Bearer jwt-2']);
    });

    test('does not retry twice — genuine 401 surfaces to the caller', () async {
      final authService = _authServiceReturning('jwt-bad');

      var attempts = 0;
      final apiAdapter = _FakeAdapter((_) {
        attempts++;
        return _jsonResponse({'error': 'nope'}, statusCode: 401);
      });
      final client = ApiClient(
        baseUrl: 'https://api.test',
        authService: authService,
        dio: _dioWith(apiAdapter),
      );

      await expectLater(
        client.getKeyBundle('peer'),
        throwsA(isA<DioException>()),
      );
      // Original attempt + exactly one replay. A loop here would hammer
      // the server with invalid credentials.
      expect(attempts, 2);
    });
  });
}

// -- Test helpers -------------------------------------------------------------

/// AuthService whose token endpoint always returns [token].
AuthService _authServiceReturning(String token) => AuthService(
      secureStorage: _registeredStorage(),
      baseUrl: 'https://api.test',
      dio: _dioWith(_FakeAdapter((_) => _tokenResponse(token: token))),
    );

_InMemorySecureStorage _registeredStorage() => _InMemorySecureStorage()
  ..values['ct_device_id'] = 'device-123'
  ..values['ct_device_secret'] = 'secret-abc';

Dio _dioWith(_FakeAdapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'https://api.test'));
  dio.httpClientAdapter = adapter;
  return dio;
}

ResponseBody _tokenResponse({String token = 'jwt-test'}) => _jsonResponse({
      'token': token,
      'expiresAt':
          DateTime.now().toUtc().add(const Duration(hours: 24)).toIso8601String(),
    });

ResponseBody _jsonResponse(Map<String, dynamic> body, {int statusCode = 200}) =>
    ResponseBody.fromString(
      jsonEncode(body),
      statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

/// In-memory SecureStorage — overrides every method that would otherwise
/// hit platform channels (unavailable in unit tests).
class _InMemorySecureStorage extends SecretStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<String?> getDeviceId() async => values['ct_device_id'];

  @override
  Future<void> setDeviceId(String id) async => values['ct_device_id'] = id;

  @override
  Future<String?> getDeviceSecret() async => values['ct_device_secret'];

  @override
  Future<void> setDeviceSecret(String secret) async =>
      values['ct_device_secret'] = secret;
}

/// Programmable Dio adapter counting requests — the unit-test equivalent
/// of a fake HTTP server.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);

  final FutureOr<ResponseBody> Function(RequestOptions options) handler;
  int requestCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestCount++;
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}
