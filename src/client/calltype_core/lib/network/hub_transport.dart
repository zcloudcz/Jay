/// The handful of SignalR hub-connection operations [SignalRClient] needs.
///
/// WHY this seam exists: the app's SignalR library (`signalr_netcore`)
/// declares a dependency on the Flutter SDK, so the pure-Dart core cannot
/// import it. Everything protocol-relevant (hub method names, argument
/// order, pending-message polling, event streams) stays in [SignalRClient];
/// only the wire library is plugged in. The app adapts `signalr_netcore`
/// (see the app's core/network/signalr_client.dart); a headless bot adapts
/// any pure-Dart SignalR client the same way.
abstract class HubTransport {
  /// True only while the connection is fully established (not while
  /// connecting or reconnecting) — sends are rejected otherwise.
  bool get isConnected;

  /// Registers a handler for a server-to-client hub method.
  void on(String method, void Function(List<Object?>? arguments) handler);

  void onClose(void Function() callback);
  void onReconnecting(void Function() callback);
  void onReconnected(void Function() callback);

  Future<void> start();
  Future<void> stop();

  Future<void> invoke(String method, [List<Object> args = const []]);
}

/// Builds a [HubTransport] for [url]. Called on every (re)connect attempt.
///
/// [accessTokenFactory] must be consulted by the transport on each
/// (re)connect so an expired JWT is replaced after long offline periods;
/// null means an unauthenticated connection (tests only).
///
/// A transport either reconnects by itself using
/// [SignalRClient.retryDelaysMs] (the bots' WebSocket transport), or it
/// reports every loss through [HubTransport.onClose] and leaves the
/// reconnecting to a client built with `autoReconnect: true` (the app).
typedef HubTransportFactory =
    HubTransport Function(
      String url,
      Future<String> Function()? accessTokenFactory,
    );
