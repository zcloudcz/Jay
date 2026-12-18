// Test clients for the SpaceService flows: one real device (keys, drift
// database, sessions-free) per client, the in-memory server, and a message
// net that delivers `space-key` / `space-key-request` only when a test says
// so (so "every peer offline" is the default).

import 'dart:convert';

import 'package:calltype_core/network/signalr_client.dart'
    show
        IdentityRelayUnsupported,
        NotIdentityDevice,
        NotOwnDevice,
        OwnDeviceRelayUnsupported;
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/signer_resolver.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/spaces/space_key_store.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_core/spaces/space_api.dart' show SpaceApiException;
import 'package:calltype_protocol/messaging/space_key.dart';
import 'package:dio/dio.dart';

import '../../helpers/test_device.dart';
import 'fake_space_server.dart';

class NetMessage {
  NetMessage(this.from, this.to, this.type, this.body);
  final String from;
  final String to;
  final String type;
  final String body;
}

class Net {
  final queue = <NetMessage>[];

  /// Key messages the identity-bound relay refused (nothing was stored).
  final refused = <NetMessage>[];

  /// True = the send of this message fails like a lost connection.
  bool Function(NetMessage message)? reject;

  /// True = sends behave like the production sender's ENCRYPTION step
  /// (FanoutSender): the first message to a device this one has no
  /// session with costs one key-bundle request of the sender's API budget,
  /// and a refusal surfaces as the app's ApiClient reports it, a raw
  /// [DioException] with status 429, not a `SpaceApiException`. Off by
  /// default: most tests are not about the budget.
  bool sessionBundles = false;

  /// False = a server without the checked own-device relay.
  bool ownRelay = true;

  /// Devices each sender has a session with (kept across a rebuilt
  /// service: sessions live in the database).
  final sessions = <String, Set<String>>{};

  List<NetMessage> to(String device) => [
    for (final m in queue)
      if (m.to == device) m,
  ];
}

class _NetSender implements SpaceControlSender {
  _NetSender(this.net, this.from, this.server);
  final Net net;
  final String from;
  final FakeSpaceServer server;

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) async {
    final message = NetMessage(from, deviceId, type, body);
    if (net.reject?.call(message) ?? false) {
      throw StateError('send refused by the test');
    }
    if (net.sessionBundles &&
        !net.sessions.putIfAbsent(from, () => {}).contains(deviceId)) {
      try {
        await server.api(from).keyBundle(deviceId);
      } on SpaceApiException catch (e) {
        final request = RequestOptions(path: '/devices/$deviceId/key-bundle');
        throw DioException(
          requestOptions: request,
          response: Response<void>(
            requestOptions: request,
            statusCode: e.status,
          ),
          type: DioExceptionType.badResponse,
        );
      }
      net.sessions[from]!.add(deviceId);
    }
    // The hub's checked own-device relay (HubSpaceControlSender picks it
    // for a `space-key` to the sender's own identity): refused unless the
    // SERVER has both devices in one identity at this moment.
    final self = server.identityOf(from);
    if (type == spaceKeyType && toIdentity.toLowerCase() == self) {
      if (!net.ownRelay) throw const OwnDeviceRelayUnsupported();
      if (server.identityOf(deviceId) != self) throw const NotOwnDevice();
    }
    // The hub's identity-bound relay (HubSpaceControlSender picks it for a
    // `space-key` to ANOTHER identity): refused unless the SERVER has the
    // device in that identity at this moment. An old server has no such
    // relay: then only the primary is sent the key (plain relay).
    if (type == spaceKeyType && toIdentity.toLowerCase() != self) {
      if (!server.identityRelay) {
        if (deviceId != toIdentity.toLowerCase()) {
          throw const IdentityRelayUnsupported();
        }
      } else if (server.devices[deviceId] == null ||
          server.identityOf(deviceId) != toIdentity.toLowerCase()) {
        net.refused.add(message);
        throw const NotIdentityDevice();
      }
    }
    net.queue.add(message);
  }
}

class TestClient {
  TestClient._(this.server, this.net, this.device, this.identity);

  final FakeSpaceServer server;
  final Net net;
  final TestDevice device;
  final String identity;
  late SpaceService svc;
  SpaceService? _built;
  late final keyStore = DriftSpaceKeyStore(device.db);

  /// The STORED own device list (what `devicesOf` answers), when it must
  /// differ from the server's: a snapshot that missed a link or a removal.
  List<String>? storedOwnDevices;

  /// What this device believes its identity is, when that must differ
  /// from [identity] for a while (a link the device has not learned yet).
  String? identityOverride;

  /// The identity signing seed a COMPANION holds (the copy its primary
  /// sent, C2); null = not received yet. A primary always has its own.
  List<int>? identitySeed;

  /// Makes the refresh of the own verified device list fail.
  Object? ownListRefreshError;

  /// STORED device lists of OTHER identities that are behind the server's
  /// (a device revoked since). Nothing refreshes them: key sends are
  /// checked by the server's relay, not by a list lookup.
  final storedDevices = <String, List<String>>{};

  String get id => device.id;

  static Future<TestClient> create(
    FakeSpaceServer server,
    Net net, {
    String? primary,
    bool bot = false,
    bool capable = true,
    String handle = 'CT-TEST-0000',
  }) async {
    final id = newSpaceUuid();
    final device = await TestDevice.create(id);
    final c = TestClient._(server, net, device, primary ?? id);
    server.devices[id] = FakeDevice(
      id: id,
      identity: c.identity,
      bundle: await device.keyBundle(includeOneTime: false),
      isBot: bot,
      handle: handle,
    )..capabilities = capable ? const [capabilitySpaces] : const [];
    c.svc = c.build();
    return c;
  }

  /// A new service over the SAME database and key store: what the app
  /// builds after a crash or a restart.
  SpaceService build({
    void Function(String step)? onStep,
    bool autoRotate = true,
    DateTime Function()? now,
    Duration rateLimitRetryAfter = const Duration(seconds: 61),
  }) {
    final api = server.api(id);
    // The service this one replaces is gone (a crash, a restart): its
    // timers must not fire into the new one's database.
    _built?.dispose();
    return _built = svc = SpaceService(
      api: api,
      db: device.db,
      keyStore: keyStore,
      signers: SignerResolver(
        api: api,
        identities: DriftProtocolStore(device.db),
        selfDeviceId: id,
        selfSigningKey: () async =>
            (await (await device.keys.getSigningKeyPair()).extractPublicKey())
                .bytes,
      ),
      capabilities: CapabilityDirectory(api: api),
      sender: _NetSender(net, id, server),
      selfDeviceId: id,
      selfIdentityId: () => identityOverride ?? identity,
      signingKey: device.keys.getSigningKeyPair,
      devicesOf: (identity) async => identity == this.identity
          ? storedOwnDevices ?? server.devicesOf(identity)
          : storedDevices[identity] ?? server.devicesOf(identity),
      // A successful refresh stores what the server has.
      verifiedOwnDevices: () async {
        final error = ownListRefreshError;
        if (error != null) throw error;
        storedOwnDevices = null;
        return server.devicesOf(identity);
      },
      identitySeed: () async =>
          identity == id ? device.keys.exportSigningSeed() : identitySeed,
      now: now,
      rateLimitRetryAfter: rateLimitRetryAfter,
      autoRotate: autoRotate,
      onStep: onStep,
    );
  }

  /// Processes every queued message for this device. Returns the outcomes
  /// of the `space-key` messages.
  Future<List<KeyMessageOutcome>> deliver() async {
    final outcomes = <KeyMessageOutcome>[];
    final mine = net.to(id);
    net.queue.removeWhere((m) => m.to == id);
    for (final m in mine) {
      final sender = server.identityOf(m.from);
      if (m.type == spaceKeyType) {
        outcomes.add(
          await svc.handleKeyMessage(senderIdentityId: sender, body: m.body),
        );
      } else if (m.type == spaceKeyRequestType) {
        await svc.handleKeyRequest(
          senderDeviceId: m.from,
          senderIdentityId: sender,
          body: m.body,
        );
      }
    }
    return outcomes;
  }

  /// Key entries of the queued `space-key` messages for this device.
  List<SpaceKeyEntry> queuedKeys() => [
    for (final m in net.to(id))
      if (m.type == spaceKeyType) ...SpaceKeyPayload.decode(m.body)!.keys,
  ];

  Future<void> close() => device.close();
}

/// Delivers queued messages until the net is quiet.
Future<void> deliverAll(List<TestClient> clients) async {
  for (
    var i = 0;
    i < 10 && clients.any((c) => c.net.to(c.id).isNotEmpty);
    i++
  ) {
    for (final c in clients) {
      await c.deliver();
    }
  }
}

String b64(List<int> v) => base64Encode(v);
