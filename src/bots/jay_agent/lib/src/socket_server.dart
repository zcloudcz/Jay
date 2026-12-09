// ---------------------------------------------------------------------------
// socket_server.dart - NDJSON JSON-RPC over a local socket
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.1 ("Transport", "Protocol").
//
// - Linux / macOS: a Unix domain socket `state/agent.sock`, mode 600. The
//   state folder itself is 700 (epic D layout), so the window between bind
//   and chmod exposes nothing to other users.
// - A second socket inside `work/` for a sandboxed model accepts RUN tokens
//   only ([runTokensOnly]): the operator token never works from the model's
//   side even if it leaked into the sandbox.
// - Windows: a named pipe `\\.\pipe\jay-agent-<slug>` with an ACL for the
//   service user. dart:io cannot serve a named pipe, so the Windows listener
//   (FFI on CreateNamedPipe) ships with the Windows service install in S26;
//   [windowsPipeName] fixes the name now. See the spec note in 2.1.
//
// One JSON object per line. Requests on one connection run concurrently
// and answer in completion order (JSON-RPC ids pair them). One
// `events.subscribe` stream per connection.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart' show restrictMode;

import 'agent_service.dart';
import 'errors.dart';

class AgentSocketServer {
  AgentSocketServer._(
    this._server,
    this.path,
    this.service,
    this.runTokensOnly,
    this.maxLineBytes,
  );

  final ServerSocket _server;
  final String path;
  final AgentService service;
  final bool runTokensOnly;
  final int maxLineBytes;
  final _connections = <_Connection>{};

  /// Binds the Unix socket at [path] (an old socket file is replaced).
  static Future<AgentSocketServer> bind(
    String path,
    AgentService service, {
    bool runTokensOnly = false,
    int? maxLineBytes,
  }) async {
    if (Platform.isWindows) {
      throw UnsupportedError(
        'The agent daemon serves a named pipe on Windows (S26); '
        'Unix sockets are used on Linux and macOS only.',
      );
    }
    final existing = FileSystemEntity.typeSync(path, followLinks: false);
    if (existing == FileSystemEntityType.unixDomainSock) {
      await File(path).delete();
    } else if (existing != FileSystemEntityType.notFound) {
      throw StateError('$path exists and is not a socket');
    }
    final server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
    await restrictMode(path);
    final s = AgentSocketServer._(
      server,
      path,
      service,
      runTokensOnly,
      // base64 of the file limit plus room for the JSON around it.
      maxLineBytes ?? service.config.maxFileBytes * 4 ~/ 3 + 64 * 1024,
    );
    server.listen(s._accept);
    return s;
  }

  void _accept(Socket socket) {
    final c = _Connection(this, socket);
    _connections.add(c);
    c.done.whenComplete(() => _connections.remove(c));
  }

  Future<void> close() async {
    await _server.close();
    for (final c in [..._connections]) {
      await c.close();
    }
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone.
    }
  }
}

class _Connection {
  _Connection(this.server, this.socket) {
    _sub = socket
        .cast<List<int>>()
        .transform(const _LineSplitter())
        .listen(_line, onError: (_) => close(), onDone: close);
  }

  final AgentSocketServer server;
  final Socket socket;
  late final StreamSubscription<String> _sub;
  StreamSubscription<Map<String, Object?>>? _stream;
  final _done = Completer<void>();
  var _closed = false;

  Future<void> get done => _done.future;

  void _send(Map<String, Object?> message) {
    if (_closed) return;
    socket.write('${jsonEncode(message)}\n');
  }

  Future<void> _line(String line) async {
    if (line.length > server.maxLineBytes) {
      _send({
        'jsonrpc': '2.0',
        'id': null,
        'error': AgentException(
          AgentErrorCode.invalidRequest,
          'too_large',
        ).toJson(),
      });
      return;
    }
    if (line.trim().isEmpty) return;
    Object? request;
    try {
      request = jsonDecode(line);
    } on FormatException {
      _send({
        'jsonrpc': '2.0',
        'id': null,
        'error': AgentException(AgentErrorCode.parseError).toJson(),
      });
      return;
    }
    if (request is Map && server.runTokensOnly) {
      final t = server.service.tokens.resolve(request['auth'] as String?);
      if (t != null && t.isOperator) {
        _send({
          'jsonrpc': '2.0',
          'id': request['id'],
          'error': AgentException.unauthorized().toJson(),
        });
        return;
      }
    }
    if (request is Map && request['method'] == 'events.subscribe') {
      _subscribe(request);
      return;
    }
    final response = await server.service.handle(request);
    if (response != null) _send(response);
  }

  void _subscribe(Map request) {
    final id = request['id'];
    final token = server.service.tokens.resolve(request['auth'] as String?);
    if (token == null) {
      _send({
        'jsonrpc': '2.0',
        'id': id,
        'error': AgentException.unauthorized().toJson(),
      });
      return;
    }
    if (_stream != null) {
      _send({
        'jsonrpc': '2.0',
        'id': id,
        'error': AgentException.conflict('stream_open').toJson(),
      });
      return;
    }
    final params = (request['params'] as Map?)?.cast<String, Object?>() ?? {};
    final stream = server.service.subscribe(params, token);
    _send({
      'jsonrpc': '2.0',
      'id': id,
      'result': {'cursor': server.service.events.head},
    });
    _stream = stream.listen(
      (event) => _send({'jsonrpc': '2.0', 'method': 'event', 'params': event}),
      onError: (Object e) {
        final err = e is AgentException
            ? e
            : AgentException(AgentErrorCode.serverError);
        // The final notification of a dead token or a refused stream.
        _send({'jsonrpc': '2.0', 'method': 'error', 'params': err.toJson()});
        _stream?.cancel();
        _stream = null;
      },
      onDone: () => _stream = null,
      cancelOnError: true,
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _stream?.cancel();
    await _sub.cancel();
    try {
      await socket.flush();
    } catch (_) {}
    socket.destroy();
    if (!_done.isCompleted) _done.complete();
  }
}

/// Splits UTF-8 bytes into lines (no line length limit here; the caller
/// checks it per line).
class _LineSplitter extends StreamTransformerBase<List<int>, String> {
  const _LineSplitter();

  @override
  Stream<String> bind(Stream<List<int>> stream) =>
      stream.transform(utf8.decoder).transform(const LineSplitter());
}
