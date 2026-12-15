// The APP's SignalRClient keeps its connection up by itself (spec
// 2026-12-15-send-reliability C2): the reconnect loop of the core client
// is switched on here, and widgets hear every change. The loop itself is
// tested in calltype_core (test/network/signalr_reconnect_test.dart).

import 'dart:async';

import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype_core/network/hub_transport.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a dropped connection comes back without a user action and the '
      'offline banner hears both changes', () async {
    final transports = <_Transport>[];
    final timers = <(Duration, void Function())>[];
    final client = SignalRClient(
      baseUrl: 'http://localhost',
      deviceId: 'device',
      transportFactory: (_, _) {
        final t = _Transport();
        transports.add(t);
        return t;
      },
      timer: (wait, callback) {
        timers.add((wait, callback));
        return Timer(const Duration(days: 365), () {});
      },
    );
    addTearDown(client.dispose);
    final states = <bool>[];
    client.addListener(() => states.add(client.connected));

    await client.connect();
    transports.single.drop();
    expect(client.connected, isFalse);
    // (The first entry is the connect attempt's own time limit.)
    expect(timers.last.$1, const Duration(seconds: 1));

    timers.last.$2();
    await pumpEventQueue();
    expect(client.connected, isTrue);
    expect(transports, hasLength(2));
    expect(states, [true, false, true]);
  });
}

class _Transport implements HubTransport {
  void Function()? _close;

  @override
  bool isConnected = false;

  void drop() {
    isConnected = false;
    _close?.call();
  }

  @override
  void on(String method, void Function(List<Object?>? arguments) handler) {}

  @override
  void onClose(void Function() callback) => _close = callback;

  @override
  void onReconnecting(void Function() callback) {}

  @override
  void onReconnected(void Function() callback) {}

  @override
  Future<void> start() async => isConnected = true;

  @override
  Future<void> stop() async => isConnected = false;

  @override
  Future<void> invoke(String method, [List<Object> args = const []]) async {}
}
