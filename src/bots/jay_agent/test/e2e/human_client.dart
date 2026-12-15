// A plain HUMAN Jay client for the live E2E tests of this folder: a
// registered non-bot device with the calltype_core crypto, REST, hub and
// SpaceService exactly as the app composes them (buildSpaceRuntime in the
// app), without Flutter. State lives in memory: each run is a new identity.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:calltype_bot/calltype_bot.dart' show WebSocketHubTransport;
import 'package:calltype_core/auth/auth_service.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/signer_resolver.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/spaces/space_key_store.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:drift/native.dart';

/// Refuse remote targets before any side effect, even when a caller sets
/// JAY_E2E_API by mistake. Local development uses HTTP on loopback only.
String? checkedLocalApi(String? value) {
  if (value == null) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'http' ||
      !const {'localhost', '127.0.0.1', '::1'}.contains(uri.host) ||
      uri.userInfo.isNotEmpty ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw ArgumentError('JAY_E2E_API must be a loopback HTTP API URL');
  }
  return value;
}

class _MemoryStore extends SecretStore {
  final _values = <String, String>{};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
  @override
  Future<void> delete(String key) async => _values.remove(key);
}

class HumanClient {
  HumanClient._(
    this.id,
    this.handle,
    this.api,
    this.keys,
    this.sessions,
    this.signalR,
    this.db,
  );

  final String id;
  final String handle;
  final ApiClient api;
  final KeyManager keys;
  final SessionManager sessions;
  final SignalRClient signalR;
  final AppDatabase db;

  /// Every decrypted payload, in arrival order.
  final payloads = <Map<String, dynamic>>[];
  StreamSubscription<Map<String, dynamic>>? _sub;
  Future<void> _tail = Future.value();

  /// One registration = one auth call; the hub connection takes a token.
  static Future<HumanClient> register(String baseUrl) async {
    final store = _MemoryStore();
    final db = AppDatabase(NativeDatabase.memory());
    final keys = KeyManager(secureStorage: store);
    final auth = AuthService(secureStorage: store, baseUrl: baseUrl);
    final api = ApiClient(baseUrl: baseUrl, authService: auth);
    final bundle = await keys.getSignedIdentityBundle();
    final result = await api.registerDevice(
      identityKey: bundle['identityKey']!,
      signedPreKey: bundle['signedPreKey']!,
      signingKey: bundle['signingKey'],
      signature: bundle['signature'],
      oneTimePreKeys: [
        for (final preKey in await keys.getOrCreateOneTimePreKeys())
          {'keyId': preKey['keyId'], 'publicKey': preKey['publicKey']},
      ],
    );
    final id = result['deviceId'] as String;
    await store.setDeviceSecret(result['deviceSecret'] as String);
    await store.setDeviceId(id);
    return HumanClient._(
      id,
      result['userHandle'] as String,
      api,
      keys,
      SessionManager(store: DriftProtocolStore(db), keyManager: keys),
      SignalRClient(
        baseUrl: baseUrl,
        deviceId: id,
        authService: auth,
        transportFactory: WebSocketHubTransport.new,
      ),
      db,
    );
  }

  late final DeviceDirectory directory = DeviceDirectory(
    database: db,
    apiClient: api,
    selfDeviceId: id,
    selfSigningKey: () async =>
        (await keys.getSignedIdentityBundle())['signingKey']!,
    selfIdentityKey: keys.getPublicIdentityKey,
  );

  late final SpaceApi spaceApi = DioSpaceApi(api);

  late final SignerResolver _signers = SignerResolver(
    api: spaceApi,
    identities: DriftProtocolStore(db),
    selfDeviceId: id,
    selfSigningKey: () async =>
        (await (await keys.getSigningKeyPair()).extractPublicKey()).bytes,
  );

  /// The app's SpaceService composition (buildSpaceRuntime).
  late final SpaceService spaces = SpaceService(
    api: spaceApi,
    db: db,
    keyStore: DriftSpaceKeyStore(db),
    signers: _signers,
    capabilities: CapabilityDirectory(api: spaceApi),
    sender: HubSpaceControlSender(
      fanout: FanoutSender(
        directory: directory,
        sessions: sessions,
        apiClient: api,
      ),
      hub: signalR,
    ),
    selfDeviceId: id,
    selfIdentityId: () => id,
    signingKey: keys.getSigningKeyPair,
    devicesOf: directory.devicesOf,
  );

  /// The shared canvas read layer (the same one bots and the app use).
  late final CanvasReader canvases = CanvasReader(
    api: spaceApi,
    keys: spaces.keys,
    signers: _signers,
    cache: MemoryCanvasCache(),
  );

  /// Connects to the hub and decrypts + acknowledges everything in order.
  Future<void> connect() async {
    _sub = signalR.onMessage.listen((data) {
      // WHY a chain: decryption advances the ratchet, so messages from one
      // sender must be processed strictly in order.
      _tail = _tail.then((_) => _take(data));
    });
    await signalR.connect();
  }

  Future<void> _take(Map<String, dynamic> data) async {
    final senderId = data['senderId'] as String;
    try {
      final plaintext = await sessions.decryptMessage(
        senderId,
        utf8.decode(base64Decode(data['encryptedBody'] as String)),
      );
      final payload = jsonDecode(plaintext);
      if (payload is Map<String, dynamic>) {
        payloads.add(payload);
        // A `space-key` (a private channel key sent when this member was
        // added) goes to the SpaceService like in the app's control queue.
        // The peers of these tests have one device, so the sender device
        // is the sender identity.
        final body = payload['body'];
        if (payload['type'] == 'space-key' && body is String) {
          await spaces.handleKeyMessage(
            senderIdentityId: senderId.toLowerCase(),
            body: body,
          );
        }
      }
    } finally {
      await signalR.acknowledgeMessage(senderId, data['messageId'] as String);
    }
  }

  /// Sends a text message into the group or channel [groupId] the way the
  /// app does: one envelope per verified device of [memberIds] (identity
  /// ids), through the hub's completeness-checked group fan-out. [extra]
  /// adds payload keys (`mentions`, `mentionTokens`). Returns the message id.
  Future<String> sendToChannel(
    String groupId,
    Iterable<String> memberIds,
    String text, {
    Map<String, Object?> extra = const {},
  }) async {
    final others = [
      for (final m in memberIds)
        if (m.toLowerCase() != id.toLowerCase()) m.toLowerCase(),
    ];
    for (final member in others) {
      await directory.refresh(
        member,
        ensurePinned: (primary) async {
          if (!await sessions.hasSession(primary)) {
            await sessions.initiateSession(
              primary,
              await api.getKeyBundle(primary),
            );
          }
        },
      );
    }
    final random = Random.secure();
    String hex(int n) => [
      for (var i = 0; i < n; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    final messageId =
        '${hex(4)}-${hex(2)}-4${hex(2).substring(1)}-8${hex(2).substring(1)}-${hex(6)}';
    final payload = jsonEncode({
      'v': 1,
      'id': messageId,
      'body': text,
      'type': 'text',
      'groupId': groupId,
      'groupName': null,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      ...extra,
    });
    final envelopes = await FanoutSender(
      directory: directory,
      sessions: sessions,
      apiClient: api,
    ).encrypt(others, payload);
    await signalR.sendGroupFanout(groupId, envelopes, messageId: messageId);
    return messageId;
  }

  Future<void> close() async {
    await _sub?.cancel();
    await signalR.disconnect();
    await db.close();
  }
}

/// Polls [probe] until it returns non-null; fails after [timeout] with the
/// last error. Hub delivery is asynchronous, so tests wait for the effect.
Future<T> eventually<T>(
  Future<T?> Function() probe, {
  Duration timeout = const Duration(seconds: 30),
  String what = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  Object? last;
  while (DateTime.now().isBefore(deadline)) {
    try {
      final v = await probe();
      if (v != null) return v;
    } catch (e) {
      last = e;
    }
    await Future<void>.delayed(
      Duration(milliseconds: 200 + Random().nextInt(200)),
    );
  }
  throw TimeoutException('timed out waiting for $what (last error: $last)');
}
