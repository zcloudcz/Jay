import 'dart:async';

import 'package:calltype_core/crypto/push_seal.dart';
import 'package:calltype_core/push/gateway_keys.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:calltype_core/network/api_client.dart';

import 'push/push_data_decoder.dart';
import 'push/push_key_store.dart';
import 'push/push_sealing.dart';

export 'push/push_data_decoder.dart' show DecodedPush, PushDataDecoder;
export 'push/push_key_store.dart'
    show PushKeyMirror, PushKeyStore, SecurePushKeyStore;
export 'push/push_sealing.dart' show PushSealing, PushTransport;

/// Whether the server can ring this phone through a push while its hub is
/// parked. WHY the transport and not only [PushStatus.registered]:
/// `register` reports `registered` as soon as the provider gave a token,
/// also when the PUT to the server failed or was skipped (gateway key
/// unknown). Parking the hub then cut the only way an incoming call had.
/// iOS rings through the VoIP token, Android through the alert token.
bool pushCanRing({
  required PushStatus status,
  required PushTransport alert,
  required PushTransport voip,
  required bool ios,
}) =>
    status == PushStatus.registered &&
    (ios ? voip : alert) != PushTransport.none;

/// Observable state of the push subsystem, distinguished per K04 so the UI
/// can tell "the user said no" apart from "this build has no push config"
/// apart from "it's working".
enum PushStatus {
  /// Not registered yet (or unregistered because notifications are off).
  idle,

  /// The platform has no server push channel (Windows/Linux/macOS desktop:
  /// local notifications only, spec section 2).
  unsupported,

  /// The push provider is missing: no google-services.json in the Android
  /// build, no aps-environment entitlement (simulator), Web Push not
  /// configured on the server, or the browser lacks Push.
  notConfigured,

  /// The user denied the notification permission.
  permissionDenied,

  /// Token obtained and registered with the backend.
  registered,
}

/// Thrown by a [PushProvider] that cannot produce a token.
class PushUnavailable implements Exception {
  const PushUnavailable(this.status, [this.detail]);
  final PushStatus status;
  final Object? detail;
  @override
  String toString() => 'PushUnavailable($status, $detail)';
}

/// One server push channel (contract 1.1 `platform`). The data maps carry
/// the contract 1.3 keys `type`, `conversationId`, `v`.
abstract class PushProvider {
  /// `fcm`, `apns` or `webpush`.
  String get platform;

  /// The token for `PUT /devices/{id}/push-token`. Throws [PushUnavailable].
  /// The notification permission is already granted when this is called.
  Future<String> obtainToken();

  /// New tokens the platform issued on its own (FCM rotation, APNs change).
  Stream<String> get tokenRefresh;

  /// A server push the user tapped while the app was running.
  Stream<Map<String, String>> get opened;

  /// The server push whose tap launched the app, once.
  Future<Map<String, String>?> takeInitialOpened();

  /// Pushes delivered while the app is in the foreground (FCM only; the OS
  /// shows APNs / Web Push itself).
  Stream<Map<String, String>> get foreground;

  /// Drops the local token / subscription after the server forgot it.
  Future<void> release();
}

/// The iOS PushKit (VoIP) token behind CallKit ringing (call ringing spec,
/// section 2). A seam over flutter_callkit_incoming, faked in tests.
abstract class VoipTokenSource {
  /// The current token (lowercase hex), null or empty when there is none.
  Future<String?> token();

  /// Tokens issued later; an empty string means the token was invalidated.
  Stream<String> get changes;
}

/// Registers this device's push token with the server and relays what the
/// provider reports. Push is best effort: nothing here may throw into the
/// app, messages always arrive through the store-and-forward queue anyway.
///
/// Private push (arch-private-push.md 6.1): with [sealing] and a gateway
/// key pinned in this build, each registration asks `GET /push/gateway-key`
/// which key is active and seals the token to the PINNED copy of that key.
/// A 404, an unpinned key or a platform the server does not route sealed
/// falls back to the legacy body. The alert token and the iOS VoIP token
/// are independent channels: either can be sealed while the other is
/// legacy, and either can be registered first.
class PushService {
  PushService(
    this._api,
    this._deviceId, {
    required PushProvider provider,
    String? Function()? locale,
    this.onForegroundPush,
    this.onOpened,
    this.onTransportChanged,
    bool ringCalls = false,
    VoipTokenSource? voip,
    PushSealing? sealing,
  }) : _provider = provider,
       _locale = locale ?? (() => null),
       _ringCalls = ringCalls,
       _voip = voip,
       _sealing = sealing,
       decoder = PushDataDecoder(sealing?.keyStore);

  final ApiClient _api;
  final String _deviceId;
  final PushProvider _provider;
  final String? Function() _locale;

  /// Android: the app shows a full-screen incoming call for a data-only ring
  /// push, so the registration declares `ringCalls: true` (spec R2).
  final bool _ringCalls;

  /// iOS: the PushKit token is registered next to the APNs token.
  final VoipTokenSource? _voip;

  final PushSealing? _sealing;

  /// Turns v2 push data (`{"v":"2","d"}`) back into the v1 shape. Every
  /// map handed to [onForegroundPush] and [onOpened] went through it.
  final PushDataDecoder decoder;

  /// A push that arrived while the app runs (e.g. `channel_post` -> sync).
  final void Function(Map<String, String> data)? onForegroundPush;

  /// The user tapped a server push (also the one that launched the app).
  final void Function(Map<String, String> data)? onOpened;

  final _subscriptions = <StreamSubscription<Object?>>[];
  final void Function()? onTransportChanged;
  StreamSubscription<Map<String, String>>? _openedSubscription;
  bool _initialTaken = false;

  /// Listen independently of registration so a launch tap works offline.
  Future<void> startOpening() async {
    if (onOpened == null) return;
    _openedSubscription ??= _provider.opened.listen(
      (data) => _relay(data, onOpened),
    );
    if (_initialTaken) return;
    _initialTaken = true;
    try {
      final initial = await _provider.takeInitialOpened();
      if (initial != null) {
        final data = await decoder.decodeData(initial);
        if (_openedSubscription != null) onOpened?.call(data);
      }
    } catch (_) {}
  }

  PushStatus _status = PushStatus.idle;
  PushStatus get status => _status;

  /// The gateway state of the current registration round.
  _Gateway _gateway = const _Gateway.legacy();

  PushTransport _alertTransport = PushTransport.none;
  PushTransport _voipTransport = PushTransport.none;

  /// How the alert token is registered (settings surface, package S30).
  PushTransport get alertTransport => _alertTransport;

  /// How the iOS VoIP token is registered.
  PushTransport get voipTransport => _voipTransport;

  String get deviceId => _deviceId;
  String get platform => _provider.platform;

  /// Obtains the token and registers it. Safe to call again (every
  /// reconnect does, so a failed PUT is retried, and a token or active key
  /// id that changed meanwhile is sealed again with a fresh ephemeral key):
  /// previous listeners are cancelled first so they never accumulate.
  Future<PushStatus> register() async {
    await startOpening();
    await _cancelSubscriptions();
    _gateway = await _resolveGateway();
    final voip = _voip;
    if (voip != null) {
      // Before the alert token and regardless of its outcome: PushKit has
      // its own token and its own rotation (6.1 step 2).
      try {
        // Nothing yet (PushKit answers asynchronously): the change stream
        // delivers it. Only an explicit invalidation deletes the token.
        final current = await voip.token();
        if (current != null && current.isNotEmpty) await _putVoip(current);
      } catch (_) {}
      _subscriptions.add(voip.changes.listen(_putVoip));
    }
    final String token;
    try {
      token = await _provider.obtainToken();
    } on PushUnavailable catch (e) {
      return _status = e.status;
    } catch (_) {
      return _status = PushStatus.notConfigured;
    }
    await _put(token);
    _subscriptions
      ..add(_provider.tokenRefresh.listen(_put))
      ..add(
        _provider.foreground.listen((data) => _relay(data, onForegroundPush)),
      );
    return _status = PushStatus.registered;
  }

  /// Hands [data] to [callback] in the v1 shape. v1 data goes through
  /// synchronously and unchanged (the legacy path keeps its exact order);
  /// only v2 data waits for the decryption.
  void _relay(
    Map<String, String> data,
    void Function(Map<String, String> data)? callback,
  ) {
    if (callback == null) return;
    if (!PushDataDecoder.isV2(data)) {
      callback(data);
      return;
    }
    unawaited(decoder.decodeData(data).then(callback));
  }

  /// Notifications turned off: the server forgets the token (DELETE), then
  /// the platform subscription is dropped. Best effort, never throws.
  Future<void> unregister() async {
    await _cancelSubscriptions();
    if (_voip != null) {
      try {
        await _api.deleteVoipToken(_deviceId);
        _voipTransport = PushTransport.none;
      } catch (_) {}
    }
    try {
      await _api.deletePushToken(_deviceId);
      _alertTransport = PushTransport.none;
    } catch (_) {
      // Offline: the server keeps the token until the next registration or
      // a provider reports it stale. Turning it on again re-registers.
    }
    try {
      await _provider.release();
    } catch (_) {}
    _status = PushStatus.idle;
  }

  Future<void> dispose() async {
    final opened = _openedSubscription;
    _openedSubscription = null;
    await opened?.cancel();
    await _cancelSubscriptions();
  }

  Future<void> _cancelSubscriptions() async {
    for (final s in _subscriptions) {
      await s.cancel();
    }
    _subscriptions.clear();
  }

  /// Which gateway (if any) the server names. Not asked at all when the
  /// build pins no key: then sealing is impossible anyway.
  Future<_Gateway> _resolveGateway() async {
    final sealing = _sealing;
    if (sealing == null || sealing.pinnedKeys.isEmpty) {
      return const _Gateway.legacy();
    }
    try {
      final offer = await _api.getPushGatewayKey();
      return offer == null ? const _Gateway.legacy() : _Gateway.offered(offer);
    } catch (_) {
      // Network error or 5xx: NOT "no gateway". Registering legacy now
      // would replace a sealed registration with a raw token; skip this
      // round instead, the next reconnect tries again.
      return const _Gateway.unknown();
    }
  }

  /// The sealed registration of [token] for [platform], or null when this
  /// channel registers legacy (no gateway, key not pinned, platform not
  /// offered, no usable push key).
  Future<({String sealed, String keyId, Uint8List pushKey})?> _seal(
    PushSealPlatform platform,
    String token,
  ) async {
    final sealing = _sealing;
    final offer = _gateway.offer;
    if (sealing == null || offer == null) return null;
    final choice = selectPinnedGatewayKey(
      offer,
      sealing.pinnedKeys,
      platform: platform,
    );
    final key = choice.key;
    if (key == null) {
      if (choice.refusal != GatewayKeyRefusal.platformNotOffered) {
        // The server named a key this build does not trust: logged, never
        // used (3.1). No key material in the line.
        debugPrint('Push: gateway key refused (${choice.refusal?.name})');
      }
      return null;
    }
    final pushKey = await loadOrCreatePushKey(sealing.keyStore);
    if (pushKey == null) return null;
    final provider = _provider;
    if (provider is PushKeyMirror) {
      // Before the server can push v2 data: the native handler (or the
      // browser service worker) must be able to decrypt the first one. A
      // failed mirror (e.g. IndexedDB refused the write) must not lead to a
      // sealed registration nobody can decrypt, and falling back to legacy
      // would hand the server a raw token, so the error propagates and the
      // caller skips this round; the next reconnect or refresh tries again.
      await (provider as PushKeyMirror).mirrorPushKey(pushKey);
    }
    try {
      final sealed = await sealToPinnedGateway(
        key: key,
        platform: platform,
        token: token,
        environment: sealing.environment,
        app: sealing.app,
      );
      return (sealed: sealed, keyId: key.keyId, pushKey: pushKey);
    } on PushSealException {
      return null;
    }
  }

  Future<void> _put(String token) async {
    if (_gateway.unknown) return;
    try {
      final platform = sealPlatformOf(_provider.platform);
      final sealed = platform == null ? null : await _seal(platform, token);
      if (sealed != null) {
        await _api.registerSealedPush(
          deviceId: _deviceId,
          providerClass: _provider.platform,
          sealedToken: sealed.sealed,
          keyId: sealed.keyId,
          pushKey: sealed.pushKey,
          locale: _locale(),
          ringCalls: _ringCalls,
        );
        _alertTransport = PushTransport.sealed;
      } else {
        await _api.updatePushToken(
          deviceId: _deviceId,
          token: token,
          platform: _provider.platform,
          locale: _locale(),
          ringCalls: _ringCalls,
        );
        _alertTransport = PushTransport.standard;
      }
      onTransportChanged?.call();
    } catch (_) {
      // Non-fatal: the next reconnect or token refresh registers again.
    }
  }

  /// Contract 1.1: 64..200 hex characters, stored lowercase.
  static final _voipHex = RegExp(r'^[0-9a-f]{64,200}$');

  Future<void> _putVoip(String? token) async {
    final value = token?.trim().toLowerCase() ?? '';
    try {
      if (value.isEmpty) {
        // Invalidated by PushKit: the server must stop ringing a dead token.
        await _api.deleteVoipToken(_deviceId);
        _voipTransport = PushTransport.none;
      } else if (_voipHex.hasMatch(value)) {
        if (_gateway.unknown) return;
        final sealed = await _seal(PushSealPlatform.apnsVoip, value);
        if (sealed != null) {
          await _api.registerSealedVoip(
            deviceId: _deviceId,
            sealedToken: sealed.sealed,
            keyId: sealed.keyId,
            pushKey: sealed.pushKey,
          );
          _voipTransport = PushTransport.sealed;
        } else {
          await _api.updateVoipToken(deviceId: _deviceId, token: value);
          _voipTransport = PushTransport.standard;
        }
      }
      onTransportChanged?.call();
    } catch (_) {
      // Retried on the next reconnect, like the push token.
    }
  }
}

/// The answer of `GET /push/gateway-key` for one registration round.
class _Gateway {
  const _Gateway.legacy() : offer = null, unknown = false;
  const _Gateway.offered(PushGatewayOffer this.offer) : unknown = false;
  const _Gateway.unknown() : offer = null, unknown = true;

  final PushGatewayOffer? offer;

  /// The server could not be asked: register nothing this round.
  final bool unknown;
}

// -- FCM (Android) ------------------------------------------------------------

/// Thin seam around the static `FirebaseMessaging.instance` API so tests can
/// substitute a fake: the real SDK has no constructor to inject and talks to
/// platform channels that don't exist in `flutter test`.
abstract class PushMessagingClient {
  Future<void> initializeFirebase();
  Future<String?> getToken();
  Future<void> deleteToken();
  Stream<String> get onTokenRefresh;
  Stream<RemoteMessage> get onMessage;
  Stream<RemoteMessage> get onMessageOpenedApp;
  Future<RemoteMessage?> getInitialMessage();
}

class FirebasePushMessagingClient implements PushMessagingClient {
  FirebasePushMessagingClient({this.backgroundHandler});

  /// Top-level handler for data messages while the app is in the background
  /// or closed (call ringing spec: the Android ring push). Registered only
  /// once Firebase is configured, so a build without google-services.json
  /// never touches the background isolate.
  final BackgroundMessageHandler? backgroundHandler;

  @override
  Future<void> initializeFirebase() async {
    await Firebase.initializeApp();
    final handler = backgroundHandler;
    if (handler != null) FirebaseMessaging.onBackgroundMessage(handler);
  }

  @override
  Future<String?> getToken() => FirebaseMessaging.instance.getToken();

  @override
  Future<void> deleteToken() => FirebaseMessaging.instance.deleteToken();

  @override
  Stream<String> get onTokenRefresh =>
      FirebaseMessaging.instance.onTokenRefresh;

  @override
  Stream<RemoteMessage> get onMessage => FirebaseMessaging.onMessage;

  @override
  Stream<RemoteMessage> get onMessageOpenedApp =>
      FirebaseMessaging.onMessageOpenedApp;

  @override
  Future<RemoteMessage?> getInitialMessage() =>
      FirebaseMessaging.instance.getInitialMessage();
}

/// FCM on Android, used only when the build carries a Firebase config
/// (google-services.json). Without it `Firebase.initializeApp()` throws and
/// the provider reports [PushStatus.notConfigured].
class FcmPushProvider implements PushProvider {
  FcmPushProvider({
    PushMessagingClient? messaging,
    BackgroundMessageHandler? backgroundHandler,
  }) : _messaging =
           messaging ??
           FirebasePushMessagingClient(backgroundHandler: backgroundHandler);

  final PushMessagingClient _messaging;
  Future<void>? _initializing;

  Future<void> _initialize() =>
      _initializing ??= _messaging.initializeFirebase().onError((error, stack) {
        _initializing = null;
        Error.throwWithStackTrace(error!, stack);
      });

  /// Last foreground messageId handled: FCM may redeliver, and the caller's
  /// reaction (a channels sync) need not run twice.
  String? _lastMessageId;

  @override
  String get platform => 'fcm';

  @override
  Future<String> obtainToken() async {
    try {
      await _initialize();
      final token = await _messaging.getToken();
      if (token == null || token.isEmpty) {
        throw const PushUnavailable(PushStatus.notConfigured, 'no FCM token');
      }
      return token;
    } on PushUnavailable {
      rethrow;
    } catch (e) {
      throw PushUnavailable(PushStatus.notConfigured, e);
    }
  }

  @override
  Stream<String> get tokenRefresh => _messaging.onTokenRefresh;

  @override
  Stream<Map<String, String>> get opened =>
      _messaging.onMessageOpenedApp.map(_data);

  @override
  Future<Map<String, String>?> takeInitialOpened() async {
    await _initialize();
    final message = await _messaging.getInitialMessage();
    return message == null ? null : _data(message);
  }

  @override
  Stream<Map<String, String>> get foreground => _messaging.onMessage
      .where((m) {
        final id = m.messageId;
        if (id != null && id == _lastMessageId) return false;
        _lastMessageId = id;
        return true;
      })
      .map(_data);

  @override
  Future<void> release() async {
    if (_initializing != null) await _messaging.deleteToken();
  }

  static Map<String, String> _data(RemoteMessage m) => {
    for (final e in m.data.entries)
      if (e.value is String) e.key: e.value as String,
  };
}

// -- APNs (iOS) ---------------------------------------------------------------

/// Native APNs token from AppDelegate.swift over a method channel, NOT
/// Firebase (spec section 2, iOS): the server talks to APNs directly.
class ApnsPushProvider implements PushProvider, PushKeyMirror {
  ApnsPushProvider({
    MethodChannel? channel,
    Future<String> Function()? onBackgroundPush,
  }) : _channel = channel ?? const MethodChannel('cz.zcloud.jay/apns'),
       _onBackgroundPush = onBackgroundPush {
    _channel.setMethodCallHandler(_onCall);
  }

  /// Runs the background sync when a `content-available` alert woke the
  /// app (AppDelegate `didReceiveRemoteNotification`, spec
  /// 2026-12-19-background-sync B2). Answers `newData`, `noData` or
  /// `failed` for the native completion handler.
  final Future<String> Function()? _onBackgroundPush;

  final MethodChannel _channel;
  final _tokens = StreamController<String>.broadcast();
  final _opened = StreamController<Map<String, String>>.broadcast();

  @override
  String get platform => 'apns';

  /// Contract 1.1: 64..200 hex characters.
  static final _hex = RegExp(r'^[0-9a-f]{64,200}$');

  @override
  Future<String> obtainToken() async {
    try {
      final token = (await _channel.invokeMethod<String>(
        'register',
      ))?.toLowerCase();
      if (token == null || !_hex.hasMatch(token)) {
        throw const PushUnavailable(PushStatus.notConfigured, 'no APNs token');
      }
      return token;
    } on PushUnavailable {
      rethrow;
    } on PlatformException catch (e) {
      // Simulator or a build without the aps-environment entitlement.
      throw PushUnavailable(PushStatus.notConfigured, e.message);
    } on MissingPluginException catch (e) {
      throw PushUnavailable(PushStatus.notConfigured, e.message);
    }
  }

  Future<Object?> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'onToken':
        final token = call.arguments;
        if (token is String && _hex.hasMatch(token.toLowerCase())) {
          _tokens.add(token.toLowerCase());
        }
      case 'onNotificationTap':
        final data = _stringMap(call.arguments);
        if (data != null) _opened.add(data);
      case 'backgroundPush':
        // The payload is not needed: the sync fetches everything pending,
        // whatever chat the push named.
        try {
          return await _onBackgroundPush?.call() ?? 'noData';
        } on Object {
          return 'failed';
        }
    }
    return null;
  }

  @override
  Stream<String> get tokenRefresh => _tokens.stream;

  @override
  Stream<Map<String, String>> get opened => _opened.stream;

  @override
  Future<Map<String, String>?> takeInitialOpened() async {
    try {
      return _stringMap(
        await _channel.invokeMethod<Object?>('takeLaunchNotification'),
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Stream<Map<String, String>> get foreground => const Stream.empty();

  /// Nothing to drop locally: Apple discourages unregistering, and once the
  /// server has deleted the token nothing is sent to it.
  @override
  Future<void> release() async {}

  /// Copies the push key into the keychain item the PushKit handler reads
  /// without the Flutter engine (AppDelegate.swift `setPushKey`, 6.2).
  /// Throws when the native side could not store it.
  @override
  Future<void> mirrorPushKey(Uint8List key) async {
    await _channel.invokeMethod<void>('setPushKey', base64UrlNoPad(key));
  }

  static Map<String, String>? _stringMap(Object? value) {
    if (value is! Map) return null;
    return {
      for (final e in value.entries)
        if (e.key is String && e.value is String)
          e.key as String: e.value as String,
    };
  }
}
