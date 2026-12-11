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
import 'dart:typed_data' show BytesBuilder;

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
        .transform(_LineSplitter(server.maxLineBytes))
        .listen(
          (frame) => unawaited(_frame(frame)),
          onError: (_) => close(),
          onDone: close,
        );
  }

  final AgentSocketServer server;
  final Socket socket;
  late final StreamSubscription<_Frame> _sub;
  StreamSubscription<Map<String, Object?>>? _stream;
  final _done = Completer<void>();
  var _closed = false;

  Future<void> get done => _done.future;

  void _send(Map<String, Object?> message) {
    if (_closed) return;
    try {
      socket.write('${jsonEncode(message)}\n');
    } catch (_) {
      // The peer went away mid-answer; the connection closes on its own.
    }
  }

  void _error(Object? id, AgentException e) =>
      _send({'jsonrpc': '2.0', 'id': id, 'error': e.toJson()});

  /// One frame, with every failure answered on the connection: this runs
  /// unawaited per request, so an exception escaping here would be an
  /// uncaught async error in the daemon, not an answer.
  Future<void> _frame(_Frame frame) async {
    Object? id;
    try {
      if (frame.tooLarge) {
        _error(
          null,
          AgentException(AgentErrorCode.invalidRequest, 'too_large'),
        );
        return;
      }
      final line = frame.line!;
      if (line.trim().isEmpty) return;
      Object? request;
      try {
        request = jsonDecode(line);
      } on FormatException {
        _error(null, AgentException(AgentErrorCode.parseError));
        return;
      }
      if (request is Map) id = request['id'];
      if (request is Map && server.runTokensOnly) {
        final auth = request['auth'];
        final t = auth is String ? server.service.tokens.resolve(auth) : null;
        if (t != null && t.isOperator) {
          _error(id, AgentException.unauthorized());
          return;
        }
      }
      if (request is Map && request['method'] == 'events.subscribe') {
        _subscribe(request);
        return;
      }
      final response = await server.service.handle(request);
      if (response != null) _send(response);
    } catch (_) {
      _error(id, AgentException(AgentErrorCode.serverError));
    }
  }

  void _subscribe(Map request) {
    final id = request['id'];
    final auth = request['auth'];
    final params = request['params'] ?? const <String, Object?>{};
    // The envelope is checked before any cast (a wrong type is a bad
    // request, not a crash).
    if (request['jsonrpc'] != '2.0' ||
        (auth != null && auth is! String) ||
        params is! Map) {
      _error(id, AgentException(AgentErrorCode.invalidRequest));
      return;
    }
    final token = server.service.tokens.resolve(auth as String?);
    if (token == null) {
      _error(id, AgentException.unauthorized());
      return;
    }
    if (_stream != null) {
      _error(id, AgentException.conflict('stream_open'));
      return;
    }
    final stream = server.service.subscribe(
      params.cast<String, Object?>(),
      token,
    );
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

/// One line of the stream, or the marker of a line over the limit.
class _Frame {
  const _Frame.line(String this.line) : tooLarge = false;
  const _Frame.tooLarge() : line = null, tooLarge = true;

  final String? line;
  final bool tooLarge;
}

/// Splits bytes into UTF-8 lines of at most [maxBytes]. The limit is
/// enforced on the BYTES as they arrive: a peer that never sends a newline
/// cannot make the daemon buffer more than [maxBytes]. An oversized line is
/// dropped up to its newline and reported once as [_Frame.tooLarge]; the
/// connection stays usable for the next line.
class _LineSplitter extends StreamTransformerBase<List<int>, _Frame> {
  const _LineSplitter(this.maxBytes);

  final int maxBytes;

  @override
  Stream<_Frame> bind(Stream<List<int>> stream) {
    final buffer = BytesBuilder(copy: false);
    var skipping = false;
    return stream.transform(
      StreamTransformer<List<int>, _Frame>.fromHandlers(
        handleData: (chunk, sink) {
          var start = 0;
          while (start < chunk.length) {
            final nl = chunk.indexOf(10, start);
            final end = nl < 0 ? chunk.length : nl;
            if (!skipping) {
              if (buffer.length + (end - start) > maxBytes) {
                buffer.clear();
                skipping = true;
                sink.add(const _Frame.tooLarge());
              } else {
                buffer.add(chunk.sublist(start, end));
              }
            }
            if (nl < 0) break;
            if (!skipping) {
              final bytes = buffer.takeBytes();
              try {
                sink.add(_Frame.line(utf8.decode(bytes)));
              } on FormatException {
                // Not UTF-8: answered like any other unparsable line.
                sink.add(const _Frame.line('\u0000'));
              }
            }
            skipping = false;
            start = nl + 1;
          }
        },
        handleDone: (sink) {
          // A last request without its newline still counts.
          if (!skipping && buffer.isNotEmpty) {
            try {
              sink.add(_Frame.line(utf8.decode(buffer.takeBytes())));
            } on FormatException {
              sink.add(const _Frame.line('\u0000'));
            }
          }
          sink.close();
        },
      ),
    );
  }
}
