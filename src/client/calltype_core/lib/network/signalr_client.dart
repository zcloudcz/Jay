import 'dart:async';


import '../auth/auth_service.dart';
import 'hub_transport.dart';

/// Manages the SignalR connection to the CallType backend hub.
///
/// Provides typed methods for every hub operation (send message, typing,
/// call signaling) and exposes incoming events as broadcast streams so
/// multiple listeners (e.g. chat controller + notification service) can
/// subscribe independently.
///
/// Pure Dart on purpose (headless bots reuse it), so it cannot extend
/// Flutter's ChangeNotifier. Connection-state changes are reported through
/// the overridable [notifyListeners] hook instead; the app's subclass mixes
/// in ChangeNotifier there so widgets still rebuild (e.g. "offline" banner).
/// The wire library is injected as a [HubTransportFactory] for the same
/// reason — see hub_transport.dart.
///
/// Connection lifecycle:
///   1. Construct with baseUrl + deviceId
///   2. Call [connect] — builds the hub, registers handlers, starts
///   3. Use [sendMessage] / [sendGroupMessage] / etc.
///   4. Call [disconnect] or let [dispose] handle cleanup
///
/// The hub URL includes the deviceId as a query parameter because the
/// server uses it to track online devices and route messages. See
/// MessengerHub.cs on the server side.
class SignalRClient {
  SignalRClient({
    required String baseUrl,
    required String deviceId,
    required HubTransportFactory transportFactory,
    AuthService? authService,
    bool autoReconnect = false,
    Timer Function(Duration wait, void Function() callback)? timer,
    DateTime Function()? clock,
    Duration probeTimeout = const Duration(seconds: 5),
    Duration connectTimeout = const Duration(seconds: 15),
    Duration invokeTimeout = const Duration(seconds: 60),
  }) : _baseUrl = baseUrl,
       _deviceId = deviceId,
       _transportFactory = transportFactory,
       _authService = authService,
       _autoReconnect = autoReconnect,
       _newTimer = timer ?? Timer.new,
       _clock = clock ?? DateTime.now,
       _probeTimeout = probeTimeout,
       _connectTimeout = connectTimeout,
       _invokeTimeout = invokeTimeout;

  /// Reconnect delays in ms of a transport that reconnects by itself (the
  /// bots' WebSocket transport): 2s, 5s, 10s, then every 20s.
  static const retryDelaysMs = [2000, 5000, 10000, 20000];

  /// Waits before reconnect attempt 1, 2 and every later one of the
  /// client's own reconnect loop (spec 2026-12-15-send-reliability C2).
  /// WHY so short and never giving up: the app used to stop after four
  /// attempts (37 s) and then showed "offline" until the user tapped
  /// Reconnect. A messenger that is open must find its way back alone.
  static const reconnectDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 5),
  ];

  /// Wait after the server refused the connection itself (401/403: a
  /// deleted device, a token that cannot be renewed). Still retried, a
  /// refusal can end (the server restarted with a new key), but one
  /// request every 5 s from a device that will never get in is waste.
  static const refusedDelay = Duration(seconds: 30);

  /// A connection that lived at least this long was a real one: the next
  /// drop starts the delays from the first step again. A connection that
  /// dies sooner (accepted, then closed at once) keeps backing off, so a
  /// broken server is not hit once per second for ever.
  static const stableAfter = Duration(seconds: 10);

  /// Own reconnect loop on (the app) or off (bots: their transport
  /// reconnects by itself, see [retryDelaysMs]).
  final bool _autoReconnect;
  final Timer Function(Duration wait, void Function() callback) _newTimer;
  final DateTime Function() _clock;
  final Duration _probeTimeout;

  /// The longest one connection attempt may take (token exchange,
  /// negotiation, socket, handshake). WHY a limit at all: a token request
  /// or a socket that stalls on a half-dead network never completes and
  /// never fails. Without the limit that one attempt stays "connecting"
  /// for ever: no retry is planned, and app resume or a network change
  /// only join it.
  final Duration _connectTimeout;

  /// The longest one hub call may wait for its answer (spec
  /// 2026-12-15-send-reliability D9). WHY: on a socket that died without
  /// closing (phone slept, network changed) a call gets neither an answer
  /// nor an error until the transport notices, and a transport that never
  /// notices leaves it pending for ever. A send waits for its call inside
  /// the message queue, so that one call would stop every later send and
  /// all incoming decryption. Generous on purpose: a full 1 MiB frame on a
  /// slow uplink is a slow call, not a dead one.
  final Duration _invokeTimeout;

  /// [HubTransport.invoke] with the [_invokeTimeout] limit. A call that
  /// runs into it fails with a [TimeoutException] (transient for the
  /// outbox: the same envelopes go out again, the server's insert is
  /// idempotent) and the connection is probed and replaced if dead.
  Future<void> _call(
    HubTransport connection,
    String method, [
    List<Object> args = const [],
  ]) => connection.invoke(method, args).timeout(
    _invokeTimeout,
    onTimeout: () {
      if (_autoReconnect) unawaited(reconnectNow());
      throw TimeoutException('Hub call $method got no answer', _invokeTimeout);
    },
  );

  /// The server refused the last attempt (401/403): the next one asks for
  /// a NEW token instead of the cached one. The cache only knows the
  /// token's own expiry, not that the server stopped accepting it (a
  /// rotated signing key), and would hand out the refused token again
  /// until then. Cleared by the first connection that works.
  bool _refreshToken = false;

  /// [connect] was asked for and [disconnect] not since: the loop keeps
  /// the connection up only while this holds.
  bool _wanted = false;
  Timer? _retryTimer;
  int _attempt = 0;
  bool _refused = false;
  DateTime? _connectedAt;

  /// When the next automatic attempt is planned (tests, diagnostics).
  bool get reconnectScheduled => _retryTimer != null;

  /// Optional observer of connection events for the app's device
  /// diagnostic log (event code + bools and numbers only, never payloads
  /// or addresses). Null for the bots: nothing is recorded.
  void Function(String event, Map<String, Object?> fields)? onDiag;

  final HubTransportFactory _transportFactory;

  final String _baseUrl;
  String _deviceId;
  bool _disposed = false;
  Future<void>? _connecting;
  Timer? _pendingTimer;

  void setDeviceId(String value) {
    if (connected) throw StateError('Disconnect before changing identity.');
    _deviceId = value;
  }

  /// Hook called whenever [connected] may have changed. No-op here; the
  /// Flutter app overrides it (ChangeNotifier), a bot may ignore it.
  void notifyListeners() {}

  // Late hub callbacks can fire after dispose; listeners must not hear them.
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  final AuthService? _authService;

  /// This device's UUID — exposed so feature controllers (e.g. chat) can
  /// determine message direction without a second SecureStorage read.
  String get deviceId => _deviceId;

  HubTransport? _hubConnection;

  // -- Broadcast streams for incoming events --------------------------------
  // Using broadcast controllers so multiple widgets/controllers can listen
  // independently. Each stream carries a decoded Map from the hub payload.

  final _onMessage = StreamController<Map<String, dynamic>>.broadcast();
  final _onTyping = StreamController<Map<String, dynamic>>.broadcast();
  final _onCallSignal = StreamController<Map<String, dynamic>>.broadcast();
  final _onChannelPost = StreamController<Map<String, dynamic>>.broadcast();
  final _onChannelDeleted = StreamController<Map<String, dynamic>>.broadcast();
  final _onEmergencyDrill = StreamController<Map<String, dynamic>>.broadcast();
  final _onDeviceListChanged =
      StreamController<Map<String, dynamic>>.broadcast();
  final _onGroupChanged = StreamController<Map<String, dynamic>>.broadcast();
  final _onSpaceChanged = StreamController<Map<String, dynamic>>.broadcast();
  final _onLinkOffer = StreamController<Map<String, dynamic>>.broadcast();
  final _onLinkConsent = StreamController<Map<String, dynamic>>.broadcast();
  final _onGroupCall = StreamController<Map<String, dynamic>>.broadcast();
  final _onGroupCallSignal =
      StreamController<Map<String, dynamic>>.broadcast();

  /// Group calls (spec 2026-11-08): `ring`, `joined`, `state` and `ended`
  /// events, discriminated by `type`; unknown types must be ignored.
  Stream<Map<String, dynamic>> get onGroupCall => _onGroupCall.stream;

  /// Group calls: offer/answer/ICE relayed from another participant.
  /// Payload: {groupId, callId, senderId, signalType, payload}
  Stream<Map<String, dynamic>> get onGroupCallSignal =>
      _onGroupCallSignal.stream;

  /// Multi-device: an identity this device belongs to changed its device
  /// list. Payload: `primaryDeviceId`, `version`. A hint to refetch and
  /// VERIFY; the event itself proves nothing.
  Stream<Map<String, dynamic>> get onDeviceListChanged =>
      _onDeviceListChanged.stream;

  /// Multi-device linking: a primary offers to link this device
  /// (`primaryDeviceId`). Only meaningful while the link screen is open.
  /// The hub's "group changed" hint (membership or bot-talk setting).
  /// Payload: `groupId`. Like [onDeviceListChanged] only a hint to re-read
  /// `GET /groups/{id}`; the REST answer is the truth.
  Stream<Map<String, dynamic>> get onGroupChanged => _onGroupChanged.stream;

  /// Spaces (arch-spaces-channels.md 3.3): `{spaceId, reason, scopeId?}`
  /// with reason `state`, `settings`, `canvas`, `key`, `channels`,
  /// `members`, `removed` or `deleted`. A hint only: SpaceService refetches
  /// `GET /spaces` / `GET /spaces/{id}` and never trusts the event itself.
  Stream<Map<String, dynamic>> get onSpaceChanged => _onSpaceChanged.stream;

  Stream<Map<String, dynamic>> get onLinkOffer => _onLinkOffer.stream;

  /// Multi-device linking: the new device's signed consent (`deviceId`,
  /// `consentSig`), delivered to the primary.
  Stream<Map<String, dynamic>> get onLinkConsent => _onLinkConsent.stream;

  /// Fires when a new encrypted message arrives from the server.
  /// Payload: {senderId, encryptedBody, createdAt, groupId?}
  Stream<Map<String, dynamic>> get onMessage => _onMessage.stream;

  /// Fires when a remote peer is typing in a conversation.
  /// Payload: {senderId, conversationId}
  Stream<Map<String, dynamic>> get onTyping => _onTyping.stream;

  /// Fires for WebRTC call signaling events (offer/answer/ICE/hangup).
  /// Payload: {senderId, signalType, payload}
  Stream<Map<String, dynamic>> get onCallSignal => _onCallSignal.stream;

  /// Fires for a new (or deleted — `deleted: true`) public channel post.
  /// Plaintext by design: channels are NOT end-to-end encrypted. The payload
  /// is parsed by `ChannelPostDto.fromJson` (channel_dtos.dart).
  Stream<Map<String, dynamic>> get onChannelPost => _onChannelPost.stream;

  /// Fires when a followed channel was deleted. Payload: {channelId}
  Stream<Map<String, dynamic>> get onChannelDeleted => _onChannelDeleted.stream;

  /// Fires when an org-admin starts an emergency drill (E07) — pushed only to
  /// currently-online members of the organization's emergency group, since
  /// there is no server-originated encrypted group-message path.
  /// Payload: {organizationId, drillId, startedAt}
  Stream<Map<String, dynamic>> get onEmergencyDrill => _onEmergencyDrill.stream;

  /// Whether the hub connection is currently active.
  bool get connected => _hubConnection?.isConnected ?? false;

  /// Establishes the SignalR connection to the backend hub.
  ///
  /// Builds the connection with automatic reconnect (exponential backoff),
  /// registers all server-to-client method handlers, then starts the
  /// connection. Queued messages are delivered by the server automatically
  /// on connect via the ReceiveMessage callback.
  ///
  /// With the reconnect loop on, a failed attempt (it still throws) and
  /// every later drop are retried until [disconnect]: after
  /// [reconnectDelays], for ever.
  Future<void> connect() async {
    if (_disposed) throw StateError('Connection disposed.');
    if (_deviceId.isEmpty) throw StateError('Register this device first.');
    _wanted = true;
    if (connected) return;
    if (_connecting != null) return _connecting;
    _cancelRetry();
    _connecting = _connect();
    onDiag?.call('connect_start', {'attempt': _attempt});
    try {
      await _connecting;
      _refused = false;
      onDiag?.call('connect_ok', {'connected': connected});
    } catch (e) {
      _refused = _connectionRefused(e);
      if (_refused) _refreshToken = true;
      onDiag?.call('connect_failed', {
        'refused': _refused,
        'timeout': e is TimeoutException,
      });
      rethrow;
    } finally {
      _connecting = null;
      if (!connected) _scheduleRetry();
    }
  }

  static final _refusal = RegExp(r'\b(401|403)\b|Unauthorized|Forbidden');

  static bool _connectionRefused(Object error) =>
      _refusal.hasMatch(error.toString());

  /// Plans the next automatic attempt, unless one is planned or running.
  void _scheduleRetry() {
    if (!_autoReconnect || !_wanted || _disposed) return;
    if (_retryTimer != null || _connecting != null || connected) return;
    final wait = _refused
        ? refusedDelay
        : reconnectDelays[_attempt < reconnectDelays.length
              ? _attempt
              : reconnectDelays.length - 1];
    _attempt++;
    onDiag?.call('retry_planned', {
      'attempt': _attempt,
      'ms': wait.inMilliseconds,
    });
    _retryTimer = _newTimer(wait, () {
      _retryTimer = null;
      if (!_wanted || _disposed) return;
      unawaited(connect().catchError((Object _) {}));
    });
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// The transport closed. Only the CURRENT transport counts: a transport
  /// this client stopped itself (a replaced or probed-dead one) reports
  /// its close too, and that must not start a second connection.
  void _closed(HubTransport transport) {
    if (_disposed) return;
    if (!identical(transport, _hubConnection)) return;
    final since = _connectedAt;
    if (since != null && _clock().difference(since) >= stableAfter) {
      _attempt = 0;
    }
    _connectedAt = null;
    onDiag?.call('closed', {'wanted': _wanted});
    _notify();
    _scheduleRetry();
  }

  /// "Try now": the app came back to the foreground, the network changed,
  /// the browser tab became visible, or the user tapped Reconnect (spec
  /// 2026-12-15-send-reliability C3). The delays start again from the
  /// first step and an attempt runs at once.
  ///
  /// WHY the probe when the client believes it is connected: after a
  /// phone slept or changed network the socket is often dead while the
  /// transport still says "connected" until its server timeout (30 s).
  /// One cheap hub call with a short timeout finds that out now; a dead
  /// transport is dropped and replaced. Never throws.
  Future<void> reconnectNow() async {
    if (_disposed || !_wanted) return;
    _attempt = 0;
    _refused = false;
    final probed = _hubConnection;
    if (probed != null && probed.isConnected) {
      if (await _alive(probed)) return;
      onDiag?.call('probe_dead', const {});
      if (_disposed || !_wanted) return;
      // Another caller may have replaced the transport while this probe
      // waited: the healthy new one must not be dropped for the old one.
      if (identical(probed, _hubConnection)) {
        _hubConnection = null;
        _connectedAt = null;
        _pendingTimer?.cancel();
        // Not awaited: closing a dead socket can hang for its own timeout.
        unawaited(probed.stop().catchError((Object _) {}));
        _notify();
      }
    }
    try {
      await connect();
    } catch (_) {
      // The loop goes on (connect planned the next attempt).
    }
  }

  Future<bool> _alive(HubTransport transport) async {
    try {
      // WHY `Ping` and not a real hub call: the probe must cost the server
      // nothing. `RequestPendingMessages` replays the whole pending batch,
      // which on a slow network takes longer than the timeout and made a
      // healthy connection look dead.
      await transport.invoke('Ping').timeout(_probeTimeout);
      return true;
    } on TimeoutException {
      return false;
    } catch (_) {
      // A hub error is an answer: the connection works. A server older
      // than `Ping` answers "Failed to invoke 'Ping'", which proves the
      // same. Anything else shows in the transport's own state.
      return transport.isConnected;
    }
  }

  Future<void> _connect() async {
    // Detached first, so its close callback is not taken for a drop.
    final old = _hubConnection;
    _hubConnection = null;
    // Not awaited: closing a dead socket can hang for its own timeout and
    // would hold up the new connection.
    if (old != null) unawaited(old.stop().catchError((Object _) {}));
    if (_disposed) return;
    // The hub is protected by [Authorize] on the server. WebSockets cannot
    // carry custom HTTP headers, so SignalR passes the JWT as the
    // `access_token` query parameter — the server moves it into the auth
    // pipeline in JwtBearerEvents.OnMessageReceived (see Program.cs).
    // The factory is consulted on every (re)connect, so an expired token
    // is transparently replaced after long offline periods.
    final authService = _authService;
    // Build the hub connection. The deviceId query parameter is kept for
    // server log correlation — the device identity itself is derived from
    // JWT claims on the server (MessengerHub.GetDeviceId).
    // A reconnect may reach an upgraded server: ask again.
    _silentUnsupported = false;
    _ownDeviceRelayUnsupported = false;
    _ownIdentityRelayUnsupported = false;
    _identityRelayUnsupported = false;
    final transport = _transportFactory(
      '$_baseUrl/hub?deviceId=$_deviceId',
      authService == null
          ? null
          : () async =>
                await authService.getToken(forceRefresh: _refreshToken) ?? '',
    );
    _hubConnection = transport;

    // Register handlers for server-to-client methods.
    // Method names must match exactly what the server calls via SendAsync.
    _hubConnection!.on('ReceiveMessage', _handleReceiveMessage);
    _hubConnection!.on('TypingIndicator', _handleTypingIndicator);
    _hubConnection!.on('CallSignal', _handleCallSignal);
    _hubConnection!.on(
      'ReceiveChannelPost',
      (arguments) => _forward(arguments, _onChannelPost),
    );
    _hubConnection!.on(
      'ChannelDeleted',
      (arguments) => _forward(arguments, _onChannelDeleted),
    );
    _hubConnection!.on(
      'EmergencyDrill',
      (arguments) => _forward(arguments, _onEmergencyDrill),
    );
    _hubConnection!.on(
      'DeviceListChanged',
      (arguments) => _forward(arguments, _onDeviceListChanged),
    );
    _hubConnection!.on(
      'GroupChanged',
      (arguments) => _forward(arguments, _onGroupChanged),
    );
    _hubConnection!.on(
      'SpaceChanged',
      (arguments) => _forward(arguments, _onSpaceChanged),
    );
    _hubConnection!.on(
      'LinkOffer',
      (arguments) => _forward(arguments, _onLinkOffer),
    );
    _hubConnection!.on(
      'LinkConsent',
      (arguments) => _forward(arguments, _onLinkConsent),
    );
    _hubConnection!.on(
      'GroupCall',
      (arguments) => _forward(arguments, _onGroupCall),
    );
    _hubConnection!.on(
      'GroupCallSignal',
      (arguments) => _forward(arguments, _onGroupCallSignal),
    );

    // Notify UI when connection state changes (e.g. for offline banner).
    transport.onClose(() => _closed(transport));
    _hubConnection!.onReconnecting(_notify);
    _hubConnection!.onReconnected(() {
      unawaited(requestPendingMessages().catchError((Object _) {}));
      _notify();
    });

    await _startBounded(transport);
    // Disposed, disconnected or replaced while the start was running.
    if (_disposed || !_wanted || !identical(transport, _hubConnection)) {
      if (identical(transport, _hubConnection)) _hubConnection = null;
      unawaited(transport.stop().catchError((Object _) {}));
      return;
    }
    _refreshToken = false;
    _connectedAt = _clock();
    _pendingTimer?.cancel();
    _pendingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (connected) {
        unawaited(requestPendingMessages().catchError((Object _) {}));
      }
    });
    _notify();
  }

  /// Starts [transport], but gives up after [_connectTimeout]: the attempt
  /// then fails with a [TimeoutException] like any other failed attempt
  /// (so [connect] plans the next one), and the stalled transport is
  /// detached and stopped. Should its start complete later after all, it
  /// is no longer the current transport and stays stopped.
  Future<void> _startBounded(HubTransport transport) {
    final done = Completer<void>();
    void giveUp(Object error) {
      if (done.isCompleted) return;
      if (identical(transport, _hubConnection)) _hubConnection = null;
      unawaited(transport.stop().catchError((Object _) {}));
      done.completeError(error);
    }

    final limit = _newTimer(
      _connectTimeout,
      () => giveUp(
        TimeoutException('Connecting to the hub timed out', _connectTimeout),
      ),
    );
    // Dispose must not leave the limit's timer (or a caller of connect)
    // waiting for a start that never ends.
    _abortStart = () => giveUp(StateError('Connection disposed.'));
    transport.start().then(
      (_) {
        if (done.isCompleted) {
          // Too late: the attempt was given up and another one may run.
          unawaited(transport.stop().catchError((Object _) {}));
        } else {
          done.complete();
        }
      },
      onError: (Object e, StackTrace s) {
        if (!done.isCompleted) done.completeError(e, s);
      },
    );
    return done.future.whenComplete(() {
      limit.cancel();
      _abortStart = null;
    });
  }

  void Function()? _abortStart;

  /// Closes the SignalR connection gracefully.
  ///
  /// Also ends the reconnect loop until the next [connect].
  Future<void> disconnect() async {
    onDiag?.call('disconnect', {'connected': connected});
    _wanted = false;
    _cancelRetry();
    _pendingTimer?.cancel();
    await _hubConnection?.stop();
    _notify();
  }

  // -- Client-to-server method invocations ----------------------------------

  /// Sends an encrypted message to a specific device.
  ///
  /// [recipientDeviceId] is the target device's UUID.
  /// [encryptedBodyBase64] is the base64-encoded ciphertext.
  ///
  /// The server routes this to the recipient if online, or queues it
  /// for later delivery if offline. [silent] (reliable sends only, i.e.
  /// with [messageId]) asks the server not to push an offline recipient,
  /// see [_invokeReliable].
  Future<void> sendMessage(
    String recipientDeviceId,
    String encryptedBodyBase64, {
    String? messageId,
    bool silent = false,
  }) async {
    final connection = _requireConnection();
    if (messageId == null) {
      await _call(connection, 'SendMessage', <Object>[
        recipientDeviceId,
        encryptedBodyBase64,
      ]);
      return;
    }
    await _invokeReliable(connection, 'SendReliableMessage', <Object>[
      recipientDeviceId,
      messageId,
      encryptedBodyBase64,
    ], silent: silent);
  }

  /// A reliable silent send to a device of our OWN identity, checked by the
  /// server (hub `SendReliableOwnDeviceMessageSilent`, spaces
  /// arch-spaces-channels.md 5.4): stored and delivered only while sender
  /// and recipient are in one device list at that moment.
  ///
  /// WHY its own method: the sender's device-list check and the send are
  /// two steps, and a revocation can commit between them. Only the server
  /// can order the two, so space keys for own devices go through this
  /// call and nowhere else.
  ///
  /// [identityId] names the identity the envelope's content belongs to
  /// (hub `SendReliableOwnIdentityMessageSilent`, since 1.5.0): the server
  /// then also requires BOTH devices to be in that identity. WHY: two
  /// companions moved together from one identity to another are "one
  /// identity" again, and a send prepared before the move would hand the
  /// old identity's key to a device of the new one (review 13).
  ///
  /// A server without the named method: with [namedOnly] nothing is sent
  /// (the identity signing key exists since 1.5.0 only, so there is no
  /// older behaviour to keep); otherwise the SAME envelope goes through
  /// the unnamed relay, which is what apps before 1.5.0 do for space keys.
  ///
  /// Throws [NotOwnDevice] when the server refused the recipient and
  /// [OwnDeviceRelayUnsupported] on a server without the method. There is
  /// NO fallback to the unchecked relay: nothing is sent, and the caller
  /// leaves the keys to the request path.
  Future<void> sendOwnDeviceMessage(
    String recipientDeviceId,
    String encryptedBodyBase64, {
    required String messageId,
    String? identityId,
    bool namedOnly = false,
  }) async {
    const named = 'SendReliableOwnIdentityMessageSilent';
    const method = 'SendReliableOwnDeviceMessageSilent';
    final connection = _requireConnection();
    if (_ownDeviceRelayUnsupported) throw const OwnDeviceRelayUnsupported();
    if (identityId != null && !_ownIdentityRelayUnsupported) {
      try {
        await _call(connection, named, <Object>[
          identityId,
          recipientDeviceId,
          messageId,
          encryptedBodyBase64,
        ]);
        return;
      } catch (e) {
        if (e.toString().contains('not_own_device')) throw const NotOwnDevice();
        if (!isUnknownHubMethod(e, named)) rethrow;
        _ownIdentityRelayUnsupported = true;
      }
    }
    if (namedOnly && (identityId == null || _ownIdentityRelayUnsupported)) {
      throw const OwnDeviceRelayUnsupported();
    }
    try {
      await _call(connection, method, <Object>[
        recipientDeviceId,
        messageId,
        encryptedBodyBase64,
      ]);
    } catch (e) {
      if (isUnknownHubMethod(e, method)) {
        _ownDeviceRelayUnsupported = true;
        throw const OwnDeviceRelayUnsupported();
      }
      if (e.toString().contains('not_own_device')) throw const NotOwnDevice();
      rethrow;
    }
  }

  bool _ownIdentityRelayUnsupported = false;

  /// Whether this connection's server is known to lack the own-device
  /// relay that names the identity (asked again after a reconnect). Read
  /// BEFORE encrypting, like [ownDeviceRelayUnsupported].
  bool get ownIdentityRelayUnsupported => _ownIdentityRelayUnsupported;

  bool _ownDeviceRelayUnsupported = false;

  /// A reliable silent send to ONE device of ANOTHER identity, checked by
  /// the server (hub `SendReliableIdentityDeviceMessageSilent`, spec
  /// 2026-12-17-any-device-management "Keys for other members"): stored
  /// and delivered only while [recipientDeviceId] is a device of
  /// [recipientIdentityId] in the device lists as they are at that moment.
  ///
  /// WHY its own method: the sender picks a member's devices from its
  /// STORED copy of that member's list, which may still name a device the
  /// member has revoked. Only the server knows the current list and can
  /// order a send against a list write, so a space key for another member
  /// goes through this call. A device then gets the key only when both
  /// agree: this client verified it in a signed list, and the server still
  /// has it in that identity.
  ///
  /// Throws [NotIdentityDevice] when the server refused the recipient and
  /// [IdentityRelayUnsupported] on a server without the method (nothing
  /// was queued in either case). There is NO fallback in here: the caller
  /// decides what an old server may still get.
  Future<void> sendIdentityDeviceMessage(
    String recipientIdentityId,
    String recipientDeviceId,
    String encryptedBodyBase64, {
    required String messageId,
  }) async {
    const method = 'SendReliableIdentityDeviceMessageSilent';
    final connection = _requireConnection();
    if (_identityRelayUnsupported) throw const IdentityRelayUnsupported();
    try {
      await _call(connection, method, <Object>[
        recipientIdentityId,
        recipientDeviceId,
        messageId,
        encryptedBodyBase64,
      ]);
    } catch (e) {
      if (isUnknownHubMethod(e, method)) {
        _identityRelayUnsupported = true;
        throw const IdentityRelayUnsupported();
      }
      if (e.toString().contains('not_identity_device')) {
        throw const NotIdentityDevice();
      }
      rethrow;
    }
  }

  bool _identityRelayUnsupported = false;

  /// Whether this connection's server is known to lack the identity-bound
  /// relay (asked again after a reconnect). Read BEFORE encrypting, for the
  /// same reason as [ownDeviceRelayUnsupported].
  bool get identityRelayUnsupported => _identityRelayUnsupported;

  /// Whether this connection's server is known to lack the checked
  /// own-device relay (asked again after a reconnect). Senders read it
  /// BEFORE they encrypt: every envelope that is encrypted and then not
  /// delivered costs the recipient a skipped ratchet key.
  bool get ownDeviceRelayUnsupported => _ownDeviceRelayUnsupported;

  /// True after this connection's server answered a `...Silent` hub method
  /// as unknown (a server older than spec 2026-11-11-bot-ack-reactions N1):
  /// silent sends then use the plain methods until the next connect.
  bool _silentUnsupported = false;

  /// Whether this connection's server is known to lack the `...Silent` hub
  /// methods. A split thread fan-out (arch-threads.md section 4) then goes
  /// out as ONE normal fan-out: two plain calls would push every device
  /// anyway, and one call keeps the fallback to a single attempt.
  bool get silentUnsupported => _silentUnsupported;

  /// Invokes the reliable hub [method], or its twin [method] + `Silent`
  /// when [silent]: same validation, storage and delivery, but the server never
  /// sends the "New message" push for it (bot acknowledgement reactions).
  ///
  /// WHY a fallback instead of failing: an old server has no `...Silent`
  /// methods and rejects the call while binding it ("Failed to invoke
  /// 'SendReliable...Silent'"), before anything is queued. Sending the same
  /// envelopes with the same message id through the plain method then only
  /// costs the push the old server always sent.
  ///
  /// With [fallback] false the caller handles the old server itself: the
  /// unknown method throws [SilentMethodUnsupported] (nothing was queued)
  /// instead of being repeated loud.
  Future<void> _invokeReliable(
    HubTransport connection,
    String method,
    List<Object> args, {
    required bool silent,
    bool fallback = true,
  }) async {
    if (!silent || (_silentUnsupported && fallback)) {
      await _call(connection, method, args);
      return;
    }
    if (_silentUnsupported) throw const SilentMethodUnsupported();
    try {
      await _call(connection, '${method}Silent', args);
    } catch (e) {
      if (!isUnknownHubMethod(e, '${method}Silent')) rethrow;
      _silentUnsupported = true;
      if (!fallback) throw const SilentMethodUnsupported();
      await _call(connection, method, args);
    }
  }

  /// Whether [error] is the hub's answer to a call of a method it does not
  /// have (or cannot bind): ASP.NET Core SignalR reports that as "Failed to
  /// invoke '[method]' due to an error on the server." An exception thrown
  /// INSIDE a hub method reads "An unexpected error occurred invoking ..."
  /// or carries the HubException text instead, so it never matches.
  static bool isUnknownHubMethod(Object error, String method) =>
      error.toString().contains("Failed to invoke '$method'");

  /// Sends an encrypted group message to multiple devices.
  ///
  /// [groupId] is the group's UUID.
  /// [encryptedPayloads] maps deviceId -> base64 ciphertext for each
  /// group member (each gets a uniquely encrypted copy). Pass the WHOLE
  /// fan-out: in a business group the hub rejects any call that lacks the
  /// auditor's envelope (`audit_recipient_missing`, KB2), and one call is also
  /// one server transaction — every recipient is queued, or none.
  Future<void> sendGroupMessage(
    String groupId,
    Map<String, String> encryptedPayloads, {
    String? messageId,
    bool silent = false,
  }) async {
    final connection = _requireConnection();
    final size = encryptedPayloads.values.fold(0, (n, v) => n + v.length);
    // ponytail: the hub accepts frames up to 1 MiB (Program.cs). A 256 KB
    // attachment for 3+ members does not fit, so that case falls back to one
    // call per recipient — fine in anonymous groups, but a business group
    // then fails with audit_recipient_missing. Upgrade path: attachments as
    // encrypted blobs instead of inline bodies.
    final calls = size <= _maxFanOutChars
        ? [encryptedPayloads]
        : [for (final e in encryptedPayloads.entries) {e.key: e.value}];
    for (final payloads in calls) {
      if (messageId == null) {
        await _call(connection, 'SendGroupMessage', <Object>[groupId, payloads]);
      } else {
        await _invokeReliable(connection, 'SendReliableGroupMessage', <Object>[
          groupId,
          messageId,
          payloads,
        ], silent: silent);
      }
    }
  }

  /// Multi-device direct send: one envelope per device of the peer identity
  /// and of our own identity. [recipientIdentityId] is the peer's PRIMARY id.
  Future<void> sendDirectFanout(
    String recipientIdentityId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) => _fanout(
    'SendReliableDirectFanout',
    recipientIdentityId,
    messageId,
    encryptedPayloads,
    silent: silent,
  );

  /// Multi-device group send (non-business groups only; the hub rejects it
  /// for business groups, which stay on [sendGroupMessage]).
  Future<void> sendGroupFanout(
    String groupId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) => _fanout(
    'SendReliableGroupFanout',
    groupId,
    messageId,
    encryptedPayloads,
    silent: silent,
  );

  /// One LEG of a group fan-out (thread messages, arch-threads.md section
  /// 4): [encryptedPayloads] is a subset of [declared], the full device set
  /// of the message. The hub checks completeness on [declared] and accepts
  /// the payloads of one message spread over several calls (inserts are
  /// idempotent per recipient), so the sender can send the devices of
  /// thread participants loud and everybody else [silent].
  Future<void> sendGroupFanoutPart(
    String groupId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    required Iterable<String> declared,
    bool silent = false,
    bool fallbackToLoud = true,
  }) => _fanout(
    'SendReliableGroupFanout',
    groupId,
    messageId,
    encryptedPayloads,
    silent: silent,
    declared: declared.toList(),
    fallback: fallbackToLoud,
  );

  Future<void> _fanout(
    String method,
    String target,
    String messageId,
    Map<String, String> encryptedPayloads, {
    required bool silent,
    List<String>? declared,
    bool fallback = true,
  }) async {
    final connection = _requireConnection();
    // Every call declares the FULL device set: the hub checks completeness
    // on it, so a send that has to be split (attachment copies do not fit
    // one 1 MiB frame) still cannot silently skip a device.
    final all = declared ?? encryptedPayloads.keys.toList();
    final size = encryptedPayloads.values.fold(0, (n, v) => n + v.length);
    final calls = size <= _maxFanOutChars
        ? [encryptedPayloads]
        : [for (final e in encryptedPayloads.entries) {e.key: e.value}];
    for (final payloads in calls) {
      await _invokeReliable(connection, method, <Object>[
        target,
        messageId,
        all,
        payloads,
      ], silent: silent, fallback: fallback);
    }
  }

  /// The device ids the hub demanded in a `device_list_stale:<ids>` error,
  /// or null when [error] is something else.
  static Set<String>? staleRequired(Object error) {
    final match = RegExp(
      r'device_list_stale:([0-9a-fA-F,\-]*)',
    ).firstMatch(error.toString());
    if (match == null) return null;
    // Lowercased: the directory and the envelope keys are lowercase, and
    // reconcile compares them as plain strings.
    return match
        .group(1)!
        .split(',')
        .where((id) => id.isNotEmpty)
        .map((id) => id.toLowerCase())
        .toSet();
  }

  /// Linking, primary side: ask the scanned device to consent.
  Future<void> sendLinkOffer(String targetDeviceId) =>
      _call(_requireConnection(), 'LinkOffer', <Object>[targetDeviceId]);

  /// Linking, new-device side: answer with the signed consent.
  Future<void> sendLinkConsent(String primaryDeviceId, String consentSig) =>
      _call(_requireConnection(), 'LinkConsent', <Object>[
        primaryDeviceId,
        consentSig,
      ]);

  /// Headroom under the hub's 1 MiB frame limit for JSON framing and ids.
  static const _maxFanOutChars = 900 * 1024;

  Future<void> acknowledgeMessage(String senderId, String messageId) async {
    await _call(_requireConnection(), 'AcknowledgeMessage',
      <Object>[senderId, messageId],
    );
  }

  Future<void> requestPendingMessages() async {
    await _call(_requireConnection(), 'RequestPendingMessages');
  }

  /// Asks the hub to deliver the pending calls kept for this device while it
  /// was offline (offer + buffered ICE as ordinary `CallSignal`s, then a
  /// `cancelled` signal for each call the caller gave up on). The server also
  /// does this on connect; this is for listeners that subscribed late, such
  /// as an app woken by a ring push (call ringing spec, section 1.2).
  /// Idempotent: every pending call is delivered once.
  Future<void> requestPendingCalls() =>
      _call(_requireConnection(), 'RequestPendingCalls');

  /// Declines a ringing call before its offer was delivered (lock screen /
  /// full-screen notification). The server drops the pending call and tells
  /// the caller with a `hangup` whose payload is `declined`. A no-op on the
  /// server when nothing is pending for [callId].
  Future<void> declinePendingCall(String callId) =>
      _call(_requireConnection(), 'DeclinePendingCall', <Object>[callId]);

  /// Subscribes this connection to the SignalR groups of every channel the
  /// device follows or administers. Group membership belongs to the
  /// connection, so it must be re-invoked after each (re)connect and after
  /// following a new channel.
  Future<void> joinChannels() => _call(_requireConnection(), 'JoinChannels');

  /// Stops live delivery for one channel after unfollowing it.
  Future<void> leaveChannel(String channelId) =>
      _call(_requireConnection(), 'LeaveChannel', <Object>[channelId]);

  HubTransport _requireConnection() {
    if (!connected) throw StateError('Offline. Reconnect and retry.');
    return _hubConnection!;
  }

  /// Sends a typing indicator to a conversation's participants.
  ///
  /// Fire-and-forget — typing indicators are ephemeral and not persisted.
  /// The server broadcasts to all other connected clients.
  Future<void> sendTypingIndicator(String conversationId) async {
    await _call(_requireConnection(), 'TypingIndicator',
      <Object>[conversationId],
    );
  }

  /// Sends a WebRTC signaling message for voice/video calls.
  ///
  /// [targetDeviceId] is the call partner's device UUID.
  /// [signalType] is one of: 'offer', 'answer', 'ice-candidate', 'hangup'.
  /// The server may also send 'unavailable', 'ringing' and 'cancelled'.
  /// [payload] is the SDP or ICE candidate JSON string.
  /// [businessGroupId], when set, marks this as a call inside a business
  /// conversation (H1): the hub then requires both devices to be members of
  /// that group and, on the offer, the organization's auditor to be alive.
  /// A business call goes out as a SEPARATE hub method, `BusinessCallSignal`
  /// — a C# optional parameter on `CallSignal` is not honored by SignalR's
  /// argument binder, so every pre-existing 3-argument caller (this method,
  /// unchanged, for an anonymous call) must keep sending exactly 3 arguments.
  Future<void> sendCallSignal(
    String targetDeviceId,
    String signalType,
    String payload, {
    String? businessGroupId,
  }) async {
    if (businessGroupId == null) {
      await _call(_requireConnection(), 'CallSignal',
        <Object>[targetDeviceId, signalType, payload],
      );
    } else {
      await _call(_requireConnection(), 'BusinessCallSignal',
        <Object>[targetDeviceId, signalType, payload, businessGroupId],
      );
    }
  }

  // -- Group calls (spec 2026-11-08) ----------------------------------------
  // Separate hub methods from CallSignal on purpose: the 1:1 wire shape (and
  // every deployed client) stays exactly as it was. Results arrive as
  // [onGroupCall] events, because [HubTransport.invoke] returns nothing.

  /// Starts a call in [groupId], or joins the running one.
  Future<void> startGroupCall(String groupId, {required bool video}) =>
      _call(_requireConnection(), 'StartGroupCall', <Object>[groupId, video]);

  /// Joins (or, after a reconnect, rejoins) a running call.
  Future<void> joinGroupCall(String groupId, String callId) =>
      _call(_requireConnection(), 'JoinGroupCall', <Object>[groupId, callId]);

  Future<void> leaveGroupCall(String groupId, String callId) =>
      _call(_requireConnection(), 'LeaveGroupCall', <Object>[groupId, callId]);

  /// Offer/answer/ICE to one other participant of the same call.
  Future<void> sendGroupCallSignal(
    String groupId,
    String callId,
    String targetDeviceId,
    String signalType,
    String payload,
  ) => _call(_requireConnection(), 'GroupCallSignal', <Object>[
    groupId,
    callId,
    targetDeviceId,
    signalType,
    payload,
  ]);

  /// Asks for a `state` event per call running in one of this device's groups.
  Future<void> requestGroupCalls() =>
      _call(_requireConnection(), 'RequestGroupCalls');

  // -- Server-to-client handlers --------------------------------------------

  /// Handles incoming messages from the server.
  ///
  /// The server sends a list of arguments. For ReceiveMessage, the first
  /// (and only) argument is an object with senderId, encryptedBody, createdAt,
  /// and optionally groupId.
  void _handleReceiveMessage(List<Object?>? arguments) {
    if (_disposed) return;
    if (arguments == null || arguments.isEmpty) return;

    final data = _parseArgument(arguments[0]);
    if (data != null) {
      _onMessage.add(data);
    }
  }

  void _handleTypingIndicator(List<Object?>? arguments) {
    if (_disposed) return;
    if (arguments == null || arguments.isEmpty) return;

    final data = _parseArgument(arguments[0]);
    if (data != null) {
      _onTyping.add(data);
    }
  }

  void _handleCallSignal(List<Object?>? arguments) {
    if (_disposed) return;
    if (arguments == null || arguments.isEmpty) return;

    final data = _parseArgument(arguments[0]);
    if (data != null) {
      _onCallSignal.add(data);
    }
  }

  void _forward(
    List<Object?>? arguments,
    StreamController<Map<String, dynamic>> target,
  ) {
    if (_disposed || arguments == null || arguments.isEmpty) return;
    final data = _parseArgument(arguments[0]);
    if (data != null) target.add(data);
  }

  /// Safely casts a hub callback argument to a typed map.
  ///
  /// SignalR payloads arrive as dynamic objects — this normalizes them
  /// into `Map<String, dynamic>` for downstream consumers.
  Map<String, dynamic>? _parseArgument(Object? arg) {
    if (arg is Map) {
      return arg.cast<String, dynamic>();
    }
    return null;
  }

  /// Tears down the connection and streams. Named `close` (with [dispose]
  /// delegating to it) because the app's subclass mixes in ChangeNotifier,
  /// whose own `dispose` shadows this class's — it calls [close] explicitly.
  void close() {
    if (_disposed) return;
    _disposed = true;
    _cancelRetry();
    _pendingTimer?.cancel();
    _abortStart?.call();
    _hubConnection?.stop();
    _onMessage.close();
    _onTyping.close();
    _onCallSignal.close();
    _onChannelPost.close();
    _onChannelDeleted.close();
    _onEmergencyDrill.close();
    _onDeviceListChanged.close();
    _onGroupChanged.close();
    _onSpaceChanged.close();
    _onLinkOffer.close();
    _onLinkConsent.close();
    _onGroupCall.close();
    _onGroupCallSignal.close();
  }

  void dispose() => close();
}

/// A silent hub call made with `fallbackToLoud: false` reached a server
/// without the `...Silent` methods. Nothing was queued by that call.
class SilentMethodUnsupported implements Exception {
  const SilentMethodUnsupported();

  @override
  String toString() => 'SilentMethodUnsupported';
}

/// The server refused an own-device send ([SignalRClient.sendOwnDeviceMessage]):
/// the recipient is not (or no longer) a device of the sender's identity.
/// Nothing was queued.
class NotOwnDevice implements Exception {
  const NotOwnDevice();

  @override
  String toString() => 'NotOwnDevice';
}

/// The server refused an identity-bound send
/// ([SignalRClient.sendIdentityDeviceMessage]): the recipient is not (or no
/// longer) a device of the named identity. Nothing was queued.
class NotIdentityDevice implements Exception {
  const NotIdentityDevice();

  @override
  String toString() => 'NotIdentityDevice';
}

/// The server predates the identity-bound relay. Nothing was queued.
class IdentityRelayUnsupported implements Exception {
  const IdentityRelayUnsupported();

  @override
  String toString() => 'IdentityRelayUnsupported';
}

/// The server predates the checked own-device relay. Nothing was queued.
class OwnDeviceRelayUnsupported implements Exception {
  const OwnDeviceRelayUnsupported();

  @override
  String toString() => 'OwnDeviceRelayUnsupported';
}
