// The API boundary of a run's mutation (arch-steering-model.md 3.6): tells
// RunHandle.mutating how far every changing HTTP request of the call got.

import 'package:dio/dio.dart';

import 'run_control.dart';

/// Reports every changing API request made inside a [RunHandle.mutating]
/// call to its [MutationFlight]: submitted when it leaves, then accepted
/// (2xx: committed), refused (known to have had no effect) or left open
/// (uncertain).
///
/// WHY at the HTTP client and not in each bot method: the agent API reaches
/// the server through dozens of methods (groups, members, topics, spaces,
/// channels, canvases, media), and one call often makes several requests.
/// A boundary reported per method is forgotten by the next method added;
/// the client sees every request. Outside a mutation nothing is recorded.
///
/// What counts as "no effect":
/// - an answer below 500 other than 408: the server decided and refused;
/// - a connection that was never established (connect timeout).
/// Everything else (5xx, a timeout or a dropped connection after the
/// request left, a cancel) is uncertain: the server may have committed.
abstract final class MutationBoundary {
  static const _extraKey = 'jay_mutation_step';

  /// Call AFTER every other interceptor of [dio] is installed.
  ///
  /// WHY two interceptors at the two ends of the chain: the request side
  /// must be LAST, so a request another interceptor stops (no token) is
  /// never counted as submitted; the outcome side must be FIRST, because
  /// an earlier error interceptor may end the chain (the 401 replay
  /// resolves it, the step-up check rejects it) and the answer of the
  /// original request would never be seen.
  static void attach(Dio dio) {
    dio.interceptors
      ..insert(0, _Outcome())
      ..add(_Submit());
  }

  static bool _changes(RequestOptions o) =>
      !const {'GET', 'HEAD', 'OPTIONS'}.contains(o.method.toUpperCase());

  static ({MutationFlight flight, Object key})? _step(RequestOptions o) {
    final step = o.extra[_extraKey];
    return step is ({MutationFlight flight, Object key}) ? step : null;
  }
}

class _Submit extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (MutationBoundary._changes(options)) {
      // A replay of the same request (the 401 retry reuses its options) is
      // the same step: one key, so its final answer settles it.
      final previous = MutationBoundary._step(options);
      final flight = previous?.flight ?? MutationFlight.current;
      if (flight != null) {
        final key = previous?.key ?? Object();
        options.extra[MutationBoundary._extraKey] = (flight: flight, key: key);
        flight.submitted(key);
      }
    }
    handler.next(options);
  }
}

class _Outcome extends Interceptor {
  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    final step = MutationBoundary._step(response.requestOptions);
    final status = response.statusCode ?? 0;
    if (step != null) {
      // A caller may widen validateStatus: only 2xx is a commit.
      if (status >= 200 && status < 300) {
        step.flight.accepted(step.key);
      } else if (status < 500 && status != 408) {
        step.flight.refused(step.key);
      }
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final step = MutationBoundary._step(err.requestOptions);
    if (step != null) {
      final status = err.response?.statusCode;
      final noEffect = status != null
          ? status < 500 && status != 408
          : err.type == DioExceptionType.connectionTimeout;
      if (noEffect) step.flight.refused(step.key);
    }
    handler.next(err);
  }
}
