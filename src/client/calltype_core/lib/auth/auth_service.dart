import 'dart:async';

import 'package:dio/dio.dart';

import 'package:calltype_protocol/store/secret_store.dart';

/// Obtains and caches the JWT the device uses for every API call and the
/// SignalR connection.
///
/// The credential flow (see AuthEndpoints.cs on the server):
///   1. `POST /devices` returned a one-time `deviceSecret` at registration —
///      it lives in SecureStorage and never leaves the device again except
///      to be exchanged for tokens.
///   2. `POST /auth/token { deviceId, deviceSecret }` → `{ token, expiresAt }`.
///   3. The JWT (24h lifetime) is attached as a Bearer header by the
///      ApiClient interceptor and as `access_token` by the SignalR client.
///
/// Uses its OWN bare Dio instance (no auth interceptor) — the token endpoint
/// must be called without a Bearer header, and routing it through ApiClient
/// would recurse (interceptor asks for a token to fetch a token).
///
/// Returns null instead of throwing when the device has not registered yet —
/// callers (registration itself, health checks) must work unauthenticated.
class AuthService {
  AuthService({
    required SecretStore secureStorage,
    required String baseUrl,
    Dio? dio,
    Duration exchangeTimeout = const Duration(seconds: 15),
    Future<void> Function()? onCredentialsRejected,
  })  : _secureStorage = secureStorage,
        _exchangeTimeout = exchangeTimeout,
        _onCredentialsRejected = onCredentialsRejected,
        _dio = dio ?? Dio(BaseOptions(baseUrl: baseUrl));

  final SecretStore _secureStorage;
  final Dio _dio;

  /// The longest one token exchange may take. WHY a limit: every API call
  /// and every hub connection waits for [getToken], and concurrent callers
  /// JOIN the running exchange ([_inflight]). A request that stalls on a
  /// half-dead network (no answer, no error) would otherwise hold all of
  /// them for ever, also after the network is back: each new caller only
  /// joins the hung one (spec 2026-12-15-send-reliability C2b).
  final Duration _exchangeTimeout;

  /// Called when the server answered the exchange of the STORED device
  /// credentials with 401: this device does not exist there any more (or
  /// its secret is not valid). Not called for anything else (no answer, a
  /// server error, 429), where nothing is known.
  ///
  /// WHY (review 2 of 1.6.0): everything a linked device checks about
  /// itself comes from device lists, and a deleted device gets no list
  /// any more. A companion that was offline while its primary deleted the
  /// whole identity kept the copy of the identity signing key for good:
  /// its stored list still named it, and no removal ever reached it. The
  /// rejected exchange is the one definitive answer such a device still
  /// gets, so the app deletes the copy on it (fail closed: a device the
  /// server rejected by mistake is sent the key again once it is back).
  final Future<void> Function()? _onCredentialsRejected;

  /// Refresh this long before actual expiry so an outgoing request never
  /// carries a token that dies mid-flight.
  static const _expiryMargin = Duration(minutes: 5);

  String? _cachedToken;
  DateTime? _expiresAt;

  /// De-duplicates concurrent refreshes: when several requests hit a missing
  /// or expired token at once, only one token exchange goes to the server.
  Future<String?>? _inflight;

  /// Returns a valid JWT, fetching a fresh one when the cache is empty or
  /// near expiry. Returns null when the device is not registered yet.
  ///
  /// [forceRefresh] bypasses the cache — used by the 401-retry interceptor
  /// when the server rejected a token we believed was still valid (e.g.
  /// clock skew, server-side secret rotation).
  Future<String?> getToken({bool forceRefresh = false}) async {
    if (!forceRefresh &&
        _cachedToken != null &&
        _expiresAt != null &&
        DateTime.now().isBefore(_expiresAt!.subtract(_expiryMargin))) {
      return _cachedToken;
    }

    // Join an in-flight exchange instead of starting a parallel one.
    final pending = _inflight;
    if (pending != null) return pending;

    final future = _fetchBounded();
    _inflight = future;
    try {
      return await future;
    } finally {
      // Only the exchange this call started: a later one may be running
      // by the time a joined caller gets here.
      if (identical(_inflight, future)) _inflight = null;
    }
  }

  /// [_fetchToken] with the [_exchangeTimeout] limit. On the limit the
  /// HTTP request is cancelled (not just abandoned: its late answer must
  /// not write an old token into the cache) and the exchange fails with a
  /// [TimeoutException], like any other network error. The next caller
  /// starts a new exchange.
  Future<String?> _fetchBounded() {
    final cancel = CancelToken();
    final done = Completer<String?>();
    final limit = Timer(_exchangeTimeout, () {
      if (done.isCompleted) return;
      cancel.cancel('token exchange timed out');
      done.completeError(
        TimeoutException('Token exchange timed out', _exchangeTimeout),
        StackTrace.current,
      );
    });
    _fetchToken(cancel).then(
      (token) {
        if (!done.isCompleted) done.complete(token);
      },
      onError: (Object e, StackTrace s) {
        if (!done.isCompleted) done.completeError(e, s);
      },
    );
    return done.future.whenComplete(limit.cancel);
  }

  /// Drops the cached token. Call on logout / device reset.
  void clearToken() {
    _cachedToken = null;
    _expiresAt = null;
  }

  Future<String?> _fetchToken(CancelToken cancel) async {
    final deviceId = await _secureStorage.getDeviceId();
    final deviceSecret = await _secureStorage.getDeviceSecret();

    // Not registered yet — unauthenticated mode (registration + health
    // endpoints work without a token).
    if (deviceId == null || deviceSecret == null) return null;

    final Response<Map<String, dynamic>> response;
    try {
      response = await _dio.post<Map<String, dynamic>>(
        '/auth/token',
        data: {'deviceId': deviceId, 'deviceSecret': deviceSecret},
        cancelToken: cancel,
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        try {
          await _onCredentialsRejected?.call();
        } on Object {
          // The caller still gets the 401; the next exchange tries again.
        }
      }
      rethrow;
    }

    final token = response.data!['token'] as String;
    _cachedToken = token;
    _expiresAt = DateTime.parse(response.data!['expiresAt'] as String);
    return token;
  }
}
