// ---------------------------------------------------------------------------
// client.dart - the thin client of the agent daemon (jay CLI, jay mcp)
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.1, 5, 6.
//
// The client holds NO key: it knows where the daemon listens and one bearer
// token. It never opens the bot store, the store key or any other state file
// (AC-G3); the only file it may read is the operator token file, and only
// when the operator points it at a state folder.
//
// Transports:
// - a Unix socket (`state/agent.sock`, or the bridge's run-token socket in
//   the model's work folder), NDJSON JSON-RPC;
// - HTTP `POST <url>` (hermes_bridge's loopback `/rpc`, run tokens only),
//   one JSON-RPC object per request; no streaming there.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'errors.dart';

/// A JSON-RPC error answered by the daemon (or `offline` when it cannot be
/// reached).
class AgentRpcError implements Exception {
  AgentRpcError(this.code, this.error, [this.detail]);

  factory AgentRpcError.fromJson(Object? json) {
    if (json is! Map) return AgentRpcError(AgentErrorCode.serverError, 'bad');
    final data = json['data'];
    final code = json['code'] is int
        ? json['code'] as int
        : AgentErrorCode.serverError;
    return AgentRpcError(
      code,
      data is Map && data['error'] is String
          ? data['error'] as String
          : AgentErrorCode.nameOf(code),
      data is Map ? data['detail'] : null,
    );
  }

  factory AgentRpcError.offline([Object? detail]) =>
      AgentRpcError(AgentErrorCode.offline, 'offline', detail);

  final int code;
  final String error;
  final Object? detail;

  Map<String, Object?> toJson() => {
    'code': code,
    'error': error,
    'detail': ?detail,
  };

  @override
  String toString() =>
      'AgentRpcError($code, $error${detail == null ? '' : ', $detail'})';
}

/// Where the daemon listens and with which token.
class AgentEndpoint {
  const AgentEndpoint({this.socketPath, this.url, required this.token});

  final String? socketPath;
  final Uri? url;
  final String token;

  /// Finds the endpoint (section 5): `--state DIR` (socket + operator token
  /// file in it), then `JAY_AGENT_SOCKET` or `JAY_AGENT_URL` with
  /// `JAY_AGENT_TOKEN` (or `JAY_AGENT_TOKEN_FILE`), then `JAY_STATE_DIR`,
  /// then the default state folder. Throws [AgentRpcError] `unauthorized`
  /// when no token can be found and `offline` when there is no endpoint.
  static AgentEndpoint resolve({
    String? stateDir,
    required Map<String, String> env,
  }) {
    String? opt(String n) {
      final v = env[n]?.trim() ?? '';
      return v.isEmpty ? null : v;
    }

    AgentEndpoint fromState(String dir) {
      final tokenFile = File('$dir${Platform.pathSeparator}agent.token');
      String token;
      try {
        token = tokenFile.readAsStringSync().trim();
      } on FileSystemException {
        throw AgentRpcError(
          AgentErrorCode.unauthorized,
          'unauthorized',
          'no operator token in $dir (start the daemon: jay run)',
        );
      }
      return AgentEndpoint(
        socketPath: '$dir${Platform.pathSeparator}agent.sock',
        token: token,
      );
    }

    if (stateDir != null) return fromState(stateDir);
    final socket = opt('JAY_AGENT_SOCKET');
    final url = opt('JAY_AGENT_URL');
    if (socket != null || url != null) {
      var token = opt('JAY_AGENT_TOKEN');
      final file = opt('JAY_AGENT_TOKEN_FILE');
      if (token == null && file != null) {
        try {
          token = File(file).readAsStringSync().trim();
        } on FileSystemException {
          token = null;
        }
      }
      if (token == null || token.isEmpty) {
        throw AgentRpcError(
          AgentErrorCode.unauthorized,
          'unauthorized',
          'JAY_AGENT_TOKEN is not set',
        );
      }
      return AgentEndpoint(
        socketPath: socket,
        url: url == null ? null : Uri.parse(url),
        token: token,
      );
    }
    return fromState(opt('JAY_STATE_DIR') ?? defaultStateDir(env));
  }
}

/// `~/.jay-agent/state` (Windows: `%USERPROFILE%\.jay-agent\state`).
String defaultStateDir(Map<String, String> env) {
  final home = env['HOME'] ?? env['USERPROFILE'] ?? Directory.current.path;
  final s = Platform.pathSeparator;
  return '$home$s.jay-agent${s}state';
}

/// One JSON-RPC client for one token.
class AgentClient {
  AgentClient(this.endpoint, {this.timeout = const Duration(seconds: 60)});

  final AgentEndpoint endpoint;
  final Duration timeout;

  _SocketConnection? _connection;
  HttpClient? _http;
  var _nextId = 1;

  /// Calls [method]; returns the result or throws [AgentRpcError].
  Future<Object?> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final request = {
      'jsonrpc': '2.0',
      'id': _nextId++,
      'method': method,
      'params': params,
      'auth': endpoint.token,
    };
    final response = endpoint.socketPath != null
        ? await _viaSocket(request)
        : await _viaHttp(request);
    if (response.containsKey('error')) {
      throw AgentRpcError.fromJson(response['error']);
    }
    return response['result'];
  }

  Future<Map<String, Object?>> _viaSocket(Map<String, Object?> request) async {
    var c = _connection;
    if (c == null || c.closed) {
      c = _connection = await _SocketConnection.open(endpoint.socketPath!);
    }
    return c
        .request(request)
        .timeout(
          // A poll may wait up to 30 s in the daemon.
          timeout,
          onTimeout: () => throw AgentRpcError.offline('timeout'),
        );
  }

  Future<Map<String, Object?>> _viaHttp(Map<String, Object?> request) async {
    final url = endpoint.url;
    if (url == null) throw AgentRpcError.offline('no endpoint');
    final http = _http ??= HttpClient();
    try {
      final req = await http.postUrl(url).timeout(timeout);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(request)));
      final res = await req.close().timeout(timeout);
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode == 401) {
        return {
          'error': {
            'code': AgentErrorCode.unauthorized,
            'data': {'error': 'unauthorized'},
          },
        };
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map) throw AgentRpcError.offline('bad response');
      return decoded.cast<String, Object?>();
    } on SocketException catch (e) {
      throw AgentRpcError.offline(e.message);
    } on TimeoutException {
      throw AgentRpcError.offline('timeout');
    } on FormatException {
      throw AgentRpcError.offline('bad response');
    }
  }

  /// `events.subscribe` on its own connection (socket only): yields every
  /// event; ends when the daemon ends the stream (the token died) or the
  /// connection closes.
  Stream<Map<String, Object?>> subscribe([
    Map<String, Object?> params = const {},
  ]) async* {
    final path = endpoint.socketPath;
    if (path == null) {
      throw AgentRpcError(
        AgentErrorCode.invalidRequest,
        'stream_needs_socket',
        'events --follow needs the daemon socket',
      );
    }
    final Socket socket;
    try {
      socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
    } on SocketException catch (e) {
      throw AgentRpcError.offline(e.message);
    }
    try {
      socket.write(
        '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'events.subscribe', 'params': params, 'auth': endpoint.token})}\n',
      );
      final lines = socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      await for (final line in lines) {
        final Object? msg;
        try {
          msg = jsonDecode(line);
        } on FormatException {
          continue;
        }
        if (msg is! Map) continue;
        if (msg['error'] != null) throw AgentRpcError.fromJson(msg['error']);
        if (msg['method'] == 'event' && msg['params'] is Map) {
          yield (msg['params'] as Map).cast<String, Object?>();
        }
      }
    } finally {
      socket.destroy();
    }
  }

  Future<void> close() async {
    _connection?.close();
    _connection = null;
    _http?.close(force: true);
    _http = null;
  }
}

/// One persistent NDJSON connection; responses are paired by id.
class _SocketConnection {
  _SocketConnection(this._socket) {
    _sub = _socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _onLine,
          onDone: _onDone,
          onError: (Object _) => _onDone(),
          cancelOnError: true,
        );
  }

  static Future<_SocketConnection> open(String path) async {
    try {
      return _SocketConnection(
        await Socket.connect(
          InternetAddress(path, type: InternetAddressType.unix),
          0,
        ),
      );
    } on SocketException catch (e) {
      throw AgentRpcError.offline(e.message);
    } on ArgumentError catch (e) {
      // Unix sockets are not available on this platform (Windows dart:io).
      throw AgentRpcError.offline('${e.message}');
    }
  }

  final Socket _socket;
  late final StreamSubscription<String> _sub;
  final _pending = HashMap<Object, Completer<Map<String, Object?>>>();
  bool closed = false;

  Future<Map<String, Object?>> request(Map<String, Object?> request) {
    final done = Completer<Map<String, Object?>>();
    _pending[request['id']!] = done;
    try {
      _socket.write('${jsonEncode(request)}\n');
    } catch (e) {
      _pending.remove(request['id']);
      return Future.error(AgentRpcError.offline('$e'));
    }
    return done.future;
  }

  void _onLine(String line) {
    final Object? msg;
    try {
      msg = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (msg is! Map) return;
    final done = _pending.remove(msg['id']);
    done?.complete(msg.cast<String, Object?>());
  }

  void _onDone() {
    closed = true;
    for (final done in _pending.values) {
      if (!done.isCompleted) {
        done.completeError(AgentRpcError.offline('connection closed'));
      }
    }
    _pending.clear();
  }

  void close() {
    closed = true;
    unawaited(_sub.cancel());
    _socket.destroy();
    _onDone();
  }
}
