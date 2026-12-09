// ---------------------------------------------------------------------------
// tokens.dart - operator and run tokens, RunScope, revocation
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.1 ("Auth") and 2.3.
//
// - Operator token: 32 random bytes in `state/agent.token` (mode 600), for
//   the person who runs the host; not bound to a run.
// - Run token: 32 random bytes minted by a bridge for ONE run. It carries a
//   [RunScope] and dies when the run ends, when the daemon restarts (tokens
//   live in memory only) and at once when the initiator's authorization
//   changes ([TokenRegistry.reauthorize]).
//
// Tokens are kept by their SHA-256, so a heap dump or a log line with a key
// never holds a usable token, and lookups compare digests, not secrets.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:calltype_bot/calltype_bot.dart' show RunHandle, restrictMode;
import 'package:crypto/crypto.dart' show sha256;

/// The authority a run token carries (section 2.3).
class RunScope {
  RunScope({
    required this.runId,
    required String initiatorId,
    required String conversationKey,
    required this.agent,
    this.untrustedContext = false,
  }) : initiatorId = initiatorId.toLowerCase(),
       conversationKey = conversationKey.toLowerCase();

  final String runId;
  final String initiatorId;

  /// `<conversationId>` or `<conversationId>#<rootId>`.
  final String conversationKey;

  /// The initiator holds scope `agent` NOW (may drop during the run).
  final bool agent;

  /// The turn holds member-written or user-supplied context (epic F 1.3).
  final bool untrustedContext;

  /// The conversation of the run (group id, or the peer identity of a 1:1).
  String get conversationId => conversationKey.split('#').first;

  /// The thread of the run, or null.
  String? get threadRoot {
    final i = conversationKey.indexOf('#');
    return i < 0 ? null : conversationKey.substring(i + 1);
  }

  RunScope withAgent(bool value) => RunScope(
    runId: runId,
    initiatorId: initiatorId,
    conversationKey: conversationKey,
    agent: value,
    untrustedContext: untrustedContext,
  );
}

enum TokenKind { operator, run }

/// A resolved token.
class AgentToken {
  AgentToken._(this.kind, this.digest, {this.scope, this.handle});

  final TokenKind kind;

  /// SHA-256 hex of the token (the key of rate limits, never the token).
  final String digest;

  /// The run scope (run tokens only). Replaced when `agent` drops.
  RunScope? scope;

  /// The run whose mutating calls this token makes (side effects, stop).
  final RunHandle? handle;

  bool get isOperator => kind == TokenKind.operator;
  String? get runId => scope?.runId;
}

/// What [TokenRegistry.reauthorize] decides for one run token.
enum RunAuthorization {
  /// Unchanged.
  keep,

  /// The initiator lost `agent`: the scope drops to the left column.
  dropAgent,

  /// The initiator lost `chat` or left the conversation: revoked.
  revoke,
}

class TokenRegistry {
  TokenRegistry({Random? random}) : _random = random ?? Random.secure();

  final Random _random;
  String? _operatorDigest;
  final _runs = <String, AgentToken>{};
  final _revoked = StreamController<String>.broadcast();

  /// Digests of tokens that just died (polls and streams end).
  Stream<String> get revoked => _revoked.stream;

  static String digestOf(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  String _newToken() => base64Url
      .encode(List<int>.generate(32, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  /// Reads `state/agent.token`, creating it (mode 600) when missing, and
  /// returns the token for the caller that needs to show it (the CLI reads
  /// the file itself).
  Future<String> loadOperatorToken(String path) async {
    final file = File(path);
    String token;
    if (await file.exists()) {
      token = (await file.readAsString()).trim();
      if (token.length < 32) {
        throw StateError('$path does not hold a valid agent token.');
      }
    } else {
      token = _newToken();
      await file.parent.create(recursive: true);
      // Written with mode 600 BEFORE the token goes in, so it is never
      // readable by others, not even for a moment.
      await file.writeAsString('');
      await restrictMode(file.path);
      await file.writeAsString('$token\n', flush: true);
    }
    _operatorDigest = digestOf(token);
    return token;
  }

  /// Sets the operator token directly (tests, embedding bridges).
  void setOperatorToken(String token) => _operatorDigest = digestOf(token);

  /// Mints a run token for [scope]. When [handle] is given the token dies
  /// when that run ends.
  String mint(RunScope scope, {RunHandle? handle}) {
    final token = _newToken();
    final digest = digestOf(token);
    _runs[digest] = AgentToken._(
      TokenKind.run,
      digest,
      scope: scope,
      handle: handle,
    );
    handle?.ended.then((_) => revokeRun(scope.runId));
    return token;
  }

  /// The token for [token], or null (unknown, revoked, missing).
  AgentToken? resolve(String? token) {
    if (token == null || token.isEmpty) return null;
    final digest = digestOf(token);
    if (_operatorDigest != null && digest == _operatorDigest) {
      return AgentToken._(TokenKind.operator, digest);
    }
    return _runs[digest];
  }

  /// Whether the token with [digest] still works.
  bool alive(String digest) =>
      digest == _operatorDigest || _runs.containsKey(digest);

  /// Revokes every token of [runId] (run ended, stopped, failed).
  void revokeRun(String runId) {
    final dead = [
      for (final t in _runs.values)
        if (t.scope?.runId == runId) t.digest,
    ];
    for (final d in dead) {
      _runs.remove(d);
      _revoked.add(d);
    }
  }

  /// Revokes every run token (daemon or bridge restart).
  void revokeAllRuns() {
    final dead = [..._runs.keys];
    _runs.clear();
    dead.forEach(_revoked.add);
  }

  /// Re-checks every run token with [check] (a new delegation list, a
  /// membership change). Tokens whose check fails are revoked.
  Future<void> reauthorize(
    Future<RunAuthorization> Function(RunScope scope) check,
  ) async {
    for (final t in [..._runs.values]) {
      final scope = t.scope!;
      RunAuthorization decision;
      try {
        decision = await check(scope);
      } catch (_) {
        // A failed lookup = refused (section 2.3).
        decision = RunAuthorization.revoke;
      }
      switch (decision) {
        case RunAuthorization.keep:
          break;
        case RunAuthorization.dropAgent:
          t.scope = scope.withAgent(false);
        case RunAuthorization.revoke:
          if (_runs.remove(t.digest) != null) _revoked.add(t.digest);
      }
    }
  }

  /// Run tokens alive now.
  Iterable<AgentToken> get runTokens => _runs.values;

  Future<void> close() => _revoked.close();
}
