// ---------------------------------------------------------------------------
// errors.dart - JSON-RPC error codes of the agent API
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.1 ("Errors") and 3.2 ("Permission errors").
// One exception type carries the JSON-RPC code and the Jay code
// (`data.error`), so every layer (schema check, run scope, backend, server
// refusal) answers the same shape and the CLI can map codes to exit codes.
// ---------------------------------------------------------------------------

/// JSON-RPC error codes (section 2.1).
abstract final class AgentErrorCode {
  static const parseError = -32700;
  static const invalidRequest = -32600;
  static const methodNotFound = -32601;
  static const unauthorized = -32001;
  static const forbidden = -32002;
  static const rateLimited = -32003;
  static const notFound = -32004;
  static const conflict = -32005;
  static const invalidParams = -32006;
  static const offline = -32007;
  static const serverError = -32008;

  /// The short name used in the audit log and in `data.error` when the
  /// caller gave no more specific Jay code.
  static String nameOf(int code) => switch (code) {
    parseError => 'parse_error',
    invalidRequest => 'invalid_request',
    methodNotFound => 'method_not_found',
    unauthorized => 'unauthorized',
    forbidden => 'forbidden',
    rateLimited => 'rate_limited',
    notFound => 'not_found',
    conflict => 'conflict',
    invalidParams => 'invalid_params',
    offline => 'offline',
    _ => 'server_error',
  };
}

/// Daemon refusal reasons with code -32002 (section 2.1).
abstract final class ForbiddenReason {
  static const methodNotAllowed = 'method_not_allowed';
  static const outOfScope = 'out_of_scope';
  static const notConfirmed = 'not_confirmed';
  static const initiatorNotAllowed = 'initiator_not_allowed';
}

/// A refused or failed call. [error] is `data.error`; [detail] is optional
/// extra data (never message text, canvas text or keys).
class AgentException implements Exception {
  AgentException(this.code, [String? error, this.detail])
    : error = error ?? AgentErrorCode.nameOf(code);

  final int code;
  final String error;
  final Object? detail;

  factory AgentException.unauthorized() =>
      AgentException(AgentErrorCode.unauthorized);

  factory AgentException.forbidden(String reason, [Object? detail]) =>
      AgentException(AgentErrorCode.forbidden, reason, detail);

  factory AgentException.invalidParams(String error, [Object? detail]) =>
      AgentException(AgentErrorCode.invalidParams, error, detail);

  factory AgentException.notFound([String error = 'not_found']) =>
      AgentException(AgentErrorCode.notFound, error);

  factory AgentException.conflict(String error, [Object? detail]) =>
      AgentException(AgentErrorCode.conflict, error, detail);

  /// Maps an HTTP status of a server refusal (section 3.2): 403 -> -32002,
  /// 404 -> -32004, 409 -> -32005, 400 -> -32006, 429 -> -32003, else
  /// -32008. [serverCode] (e.g. `space_full`) goes into `data.error`.
  factory AgentException.fromStatus(int? status, String? serverCode) {
    final code = switch (status) {
      400 => AgentErrorCode.invalidParams,
      403 => AgentErrorCode.forbidden,
      404 => AgentErrorCode.notFound,
      409 => AgentErrorCode.conflict,
      429 => AgentErrorCode.rateLimited,
      _ => AgentErrorCode.serverError,
    };
    final known =
        serverCode != null && RegExp(r'^[a-z0-9_]{1,64}$').hasMatch(serverCode);
    return AgentException(code, known ? serverCode : null);
  }

  /// The JSON-RPC `error` object.
  Map<String, Object?> toJson() => {
    'code': code,
    'message': AgentErrorCode.nameOf(code),
    'data': {'error': error, 'detail': ?detail},
  };

  @override
  String toString() => 'AgentException($code, $error)';
}
