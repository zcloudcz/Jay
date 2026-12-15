// The client's own reconnect loop (spec 2026-12-15-send-reliability, C1-C4;
// bug report 2026-12-15: "the app sometimes shows offline and I have to
// reconnect by hand").
//
// A scripted transport and hand-fired timers: no real time passes.

import 'dart:async';

import 'package:calltype_core/network/hub_transport.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:test/test.dart';

void main() {
  late _Net net;
  late SignalRClient client;

  setUp(() {
    net = _Net();
    client = net.client();
  });

  tearDown(() => client.dispose());

  test('a lost connection is retried after 1 s, 2 s, then every 5 s, for '
      'ever, and comes back without anybody asking', () async {
    await client.connect();
    net.now = net.now.add(const Duration(minutes: 1));
    net.up = false;
    net.transports.last.drop();
    expect(client.connected, isFalse);

    final waits = <Duration>[];
    for (var i = 0; i < 12; i++) {
      waits.add(net.timers.single.wait);
      await net.fire();
    }
    expect(waits.take(4), const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 5),
    ]);
    expect(waits.skip(2).toSet(), {const Duration(seconds: 5)});
    expect(client.connected, isFalse);

    net.up = true;
    await net.fire();
    expect(client.connected, isTrue);
    expect(net.timers, isEmpty, reason: 'nothing left to retry');
  });

  test('the first connect of an app started offline is retried too', () async {
    net.up = false;
    await expectLater(client.connect(), throwsA(anything));
    expect(net.timers.single.wait, const Duration(seconds: 1));

    net.up = true;
    await net.fire();
    expect(client.connected, isTrue);
  });

  test('the delays start again after a connection that lasted; a connection '
      'that is closed right after it opened keeps backing off', () async {
    await client.connect();
    // Dies at once, three times: 1 s, 2 s, 5 s (not 1 s each time).
    final waits = <Duration>[];
    for (var i = 0; i < 3; i++) {
      net.transports.last.drop();
      waits.add(net.timers.single.wait);
      await net.fire();
      expect(client.connected, isTrue);
    }
    expect(waits, const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 5),
    ]);

    // This one lived: the next drop starts at 1 s again.
    net.now = net.now.add(SignalRClient.stableAfter);
    net.transports.last.drop();
    expect(net.timers.single.wait, const Duration(seconds: 1));
  });

  test('reconnectNow while waiting connects at once and drops the planned '
      'attempt', () async {
    await client.connect();
    net.up = false;
    net.transports.last.drop();
    await net.fire();
    await net.fire();
    expect(net.timers.single.wait, const Duration(seconds: 5));

    net.up = true;
    await client.reconnectNow();
    expect(client.connected, isTrue);
    expect(net.timers, isEmpty);
    expect(client.reconnectScheduled, isFalse);
  });

  test('reconnectNow on a connection that answers does nothing but one '
      'probe', () async {
    await client.connect();
    await client.reconnectNow();
    expect(net.transports, hasLength(1));
    expect(net.transports.single.invocations, ['RequestPendingMessages']);
  });

  test('reconnectNow on a dead socket that still says "connected" (a phone '
      'back from sleep) replaces it', () async {
    await client.connect();
    final dead = net.transports.single..hang = true;
    var notified = 0;
    net.onNotify = () => notified++;

    final done = client.reconnectNow();
    await net.fireProbeTimeout();
    await done;

    expect(net.transports, hasLength(2));
    expect(dead.stopped, isTrue);
    expect(client.connected, isTrue);
    expect(notified, greaterThanOrEqualTo(2), reason: 'offline, then online');
    // The dead transport's late close must not start a third connection.
    dead.drop();
    expect(net.timers, isEmpty);
    expect(net.transports, hasLength(2));
  });

  test('a hub error on the probe is an answer: the connection stays', () async {
    await client.connect();
    net.transports.single.error = 'HubException: Invalid device identity';
    await client.reconnectNow();
    expect(net.transports, hasLength(1));
    expect(client.connected, isTrue);
  });

  test('disconnect ends the loop; reconnectNow does not bring back a '
      'connection nobody wants', () async {
    await client.connect();
    await client.disconnect();
    expect(net.timers, isEmpty);
    await client.reconnectNow();
    expect(client.connected, isFalse);
    expect(net.transports, hasLength(1));

    // Disconnected while an attempt was planned.
    await client.connect();
    net.up = false;
    net.transports.last.drop();
    expect(net.timers, hasLength(1));
    await client.disconnect();
    expect(net.timers, isEmpty);
  });

  test(
    'a connection the server refuses (401) is retried, but slowly',
    () async {
      net.up = false;
      net.startError = 'Unauthorized (401)';
      await expectLater(client.connect(), throwsA(anything));
      expect(net.timers.single.wait, SignalRClient.refusedDelay);
      await net.fire();
      expect(net.timers.single.wait, SignalRClient.refusedDelay);

      // The server lets the device in again.
      net.up = true;
      await net.fire();
      expect(client.connected, isTrue);
    },
  );

  test('two drops reported for one loss plan one attempt', () async {
    await client.connect();
    net.up = false;
    final transport = net.transports.last;
    transport.drop();
    transport.drop();
    expect(net.timers, hasLength(1));
  });

  test('without autoReconnect (bots: their transport reconnects itself) '
      'nothing is planned', () async {
    final plain = net.client(autoReconnect: false);
    addTearDown(plain.dispose);
    await plain.connect();
    net.up = false;
    net.transports.last.drop();
    expect(net.timers, isEmpty);
  });

  test('dispose cancels a planned attempt', () async {
    await client.connect();
    net.up = false;
    net.transports.last.drop();
    client.dispose();
    expect(net.timers, isEmpty);
  });
}

class _Net {
  /// Whether the server can be reached.
  bool up = true;
  String startError = 'SocketException: no route';
  DateTime now = DateTime.utc(2026, 12, 15, 12);
  final transports = <_Transport>[];
  final timers = <_Timer>[];
  void Function()? onNotify;

  SignalRClient client({bool autoReconnect = true}) => _Client(
    this,
    autoReconnect: autoReconnect,
    transportFactory: (_, _) {
      final t = _Transport(this);
      transports.add(t);
      return t;
    },
  );

  /// Fires the one planned reconnect attempt and lets it finish.
  Future<void> fire() async {
    final timer = timers.single;
    timers.remove(timer);
    timer.callback();
    await pumpEventQueue();
  }

  /// The probe uses a real `Future.timeout`; it is set to 1 ms in [client].
  Future<void> fireProbeTimeout() =>
      Future<void>.delayed(const Duration(milliseconds: 20));
}

class _Client extends SignalRClient {
  _Client(
    this.net, {
    required super.transportFactory,
    required super.autoReconnect,
  }) : super(
         baseUrl: 'http://localhost',
         deviceId: 'device',
         clock: () => net.now,
         probeTimeout: const Duration(milliseconds: 1),
         timer: (wait, callback) {
           final timer = _Timer(net, wait, callback);
           net.timers.add(timer);
           return timer;
         },
       );

  final _Net net;

  @override
  void notifyListeners() => net.onNotify?.call();
}

class _Timer implements Timer {
  _Timer(this.net, this.wait, this.callback);
  final _Net net;
  final Duration wait;
  final void Function() callback;

  @override
  void cancel() => net.timers.remove(this);

  @override
  bool get isActive => net.timers.contains(this);

  @override
  int get tick => 0;
}

class _Transport implements HubTransport {
  _Transport(this.net);
  final _Net net;
  final invocations = <String>[];
  void Function()? _close;
  bool stopped = false;

  /// Invocations never complete (a dead socket nobody noticed).
  bool hang = false;
  String? error;

  @override
  bool isConnected = false;

  /// The connection is lost: the transport closes and says so.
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
  Future<void> start() async {
    if (!net.up) throw Exception(net.startError);
    isConnected = true;
  }

  @override
  Future<void> stop() async {
    stopped = true;
    final was = isConnected;
    isConnected = false;
    if (was) _close?.call();
  }

  @override
  Future<void> invoke(String method, [List<Object> args = const []]) {
    invocations.add(method);
    if (hang) return Completer<void>().future;
    final e = error;
    if (e != null) return Future.error(Exception(e));
    return Future.value();
  }
}
