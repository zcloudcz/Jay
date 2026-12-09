// An in-process MCP client for tests: drives a real McpServer (the code
// behind `jay mcp`) over line-delimited JSON, exactly as on stdio.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jay_agent/jay_agent.dart';

class McpTestClient {
  McpTestClient._(AgentEndpoint endpoint, Duration refresh) {
    server = McpServer(
      client: AgentClient(endpoint),
      input: _in.stream,
      output: IOSink(_out),
      refresh: refresh,
    );
    _served = server.serve();
    _out.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine);
  }

  /// Starts the server and completes the MCP handshake.
  static Future<McpTestClient> start(
    AgentEndpoint endpoint, {
    String revision = mcpPinnedRevision,
    Duration refresh = Duration.zero,
  }) async {
    final c = McpTestClient._(endpoint, refresh);
    c.initializeResult = await c.request('initialize', {
      'protocolVersion': revision,
      'capabilities': {},
      'clientInfo': {'name': 'test', 'version': '1'},
    });
    c.notify('notifications/initialized');
    return c;
  }

  late final McpServer server;
  late final Future<void> _served;
  final _in = StreamController<List<int>>();
  final _out = StreamController<List<int>>();
  final _pending = <int, Completer<Map<String, Object?>>>{};
  var _id = 0;
  late Map<String, Object?> initializeResult;

  /// Notifications the server sent (`notifications/tools/list_changed`).
  final notifications = <String>[];
  final _notified = StreamController<String>.broadcast();
  Stream<String> get notified => _notified.stream;

  void _onLine(String line) {
    final msg = (jsonDecode(line) as Map).cast<String, Object?>();
    final id = msg['id'];
    if (id is int && _pending.containsKey(id)) {
      _pending.remove(id)!.complete(msg);
    } else if (msg['method'] is String) {
      notifications.add(msg['method'] as String);
      _notified.add(msg['method'] as String);
    }
  }

  void sendLine(String line) => _in.add(utf8.encode('$line\n'));

  /// The whole response (`result` or `error`).
  Future<Map<String, Object?>> raw(String method, [Object? params]) {
    final id = ++_id;
    final done = Completer<Map<String, Object?>>();
    _pending[id] = done;
    sendLine(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': ?params,
      }),
    );
    return done.future.timeout(const Duration(seconds: 40));
  }

  /// The result; throws on an error response.
  Future<Map<String, Object?>> request(String method, [Object? params]) async {
    final r = await raw(method, params);
    if (r['error'] != null) throw StateError('$method: ${r['error']}');
    return (r['result'] as Map).cast<String, Object?>();
  }

  void notify(String method) =>
      sendLine(jsonEncode({'jsonrpc': '2.0', 'method': method}));

  Future<List<String>> toolNames() async {
    final r = await request('tools/list');
    return [for (final t in r['tools'] as List) (t as Map)['name'] as String];
  }

  Future<Map<String, Object?>> callTool(
    String name, [
    Map<String, Object?> args = const {},
  ]) => request('tools/call', {'name': name, 'arguments': args});

  /// A tool call answered in the shape of a direct JSON-RPC response, so
  /// the scope tests compare both transports with the same expectations.
  Future<Map<String, Object?>> callAsRpc(
    String name,
    Map<String, Object?> args,
  ) async {
    final r = await callTool(name, args);
    final text = ((r['content'] as List).single as Map)['text'] as String;
    final body = jsonDecode(text);
    if (r['isError'] == true) {
      final e = (body as Map).cast<String, Object?>();
      return {
        'jsonrpc': '2.0',
        'id': 1,
        'error': {
          'code': e['code'],
          'message': AgentErrorCode.nameOf(e['code'] as int),
          'data': {'error': e['error'], 'detail': ?e['detail']},
        },
      };
    }
    return {'jsonrpc': '2.0', 'id': 1, 'result': body};
  }

  Future<void> close() async {
    await _in.close();
    await _served;
    await _notified.close();
  }
}
