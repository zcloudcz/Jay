// The PRODUCTION transport (signalr_netcore) against a real local socket:
// when the server drops the connection, the library must report the close
// at once and must not reconnect by itself (spec 2026-12-15-send-reliability
// C1). Review finding: signalr_netcore 1.4.4 reconnects with its default
// policy (0, 2, 10, 30 s) unless it is given an empty one, so the app's own
// loop only started after 42 s. A fake transport cannot show that.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype/core/network/signalr_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a connection the server drops is reported closed at once; the '
      'library does not reconnect behind the client\'s back', () async {
    final hub = await _MiniHub.start();
    addTearDown(hub.close);
    final planned = <Duration>[];
    final client = SignalRClient(
      baseUrl: 'http://127.0.0.1:${hub.port}',
      deviceId: 'device',
      // The client's own loop is only observed here, never run.
      timer: (wait, callback) {
        planned.add(wait);
        return Timer(const Duration(days: 365), () {});
      },
    );
    addTearDown(client.dispose);
    final offline = Completer<void>();
    client.addListener(() {
      if (!client.connected && !offline.isCompleted) offline.complete();
    });

    await client.connect();
    expect(client.connected, isTrue);
    expect(hub.negotiations, 1);

    await hub.dropAll();
    // With the library's default policy nothing is reported for 42 s.
    await offline.future.timeout(const Duration(seconds: 5));
    expect(client.connected, isFalse);
    expect(client.reconnectScheduled, isTrue);
    expect(planned.last, const Duration(seconds: 1));
    expect(hub.negotiations, 1, reason: 'no reconnect by the library');
  });
}

/// Just enough of an ASP.NET Core SignalR endpoint: negotiate, WebSocket,
/// JSON handshake.
class _MiniHub {
  _MiniHub(this._server);

  static Future<_MiniHub> start() async {
    final hub = _MiniHub(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    hub._server.listen(hub._handle);
    return hub;
  }

  final HttpServer _server;
  final _sockets = <WebSocket>[];
  int negotiations = 0;

  int get port => _server.port;

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.path.endsWith('/negotiate')) {
      negotiations++;
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'negotiateVersion': 1,
            'connectionId': 'c$negotiations',
            'connectionToken': 't$negotiations',
            'availableTransports': [
              {
                'transport': 'WebSockets',
                'transferFormats': ['Text', 'Binary'],
              },
            ],
          }),
        );
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    _sockets.add(socket);
    socket.listen((data) {
      // The handshake request; every later frame is ignored.
      if (data is String && data.contains('"protocol"')) {
        socket.add('{}\u001e');
      }
    }, onError: (Object _) {});
  }

  Future<void> dropAll() async {
    for (final socket in _sockets) {
      await socket.close(WebSocketStatus.goingAway);
    }
    _sockets.clear();
  }

  Future<void> close() async {
    await dropAll();
    await _server.close(force: true);
  }
}
