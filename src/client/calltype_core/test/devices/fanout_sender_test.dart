import 'dart:convert';

import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_protocol/messaging/bot_delegation.dart'
    show botDelegationRequestType, botDelegationType;
import 'package:calltype_protocol/messaging/identity_key.dart'
    show identityKeyRequestType, identityKeyType;
import 'package:calltype_protocol/messaging/space_key.dart'
    show spaceKeyRequestType, spaceKeyType;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:test/test.dart';

import 'package:calltype_core/network/hub_transport.dart';

import '../helpers/test_device.dart';

const me = '10000000-0000-4000-8000-000000000001';
const mySibling = '10000000-0000-4000-8000-000000000004';
const bob = '20000000-0000-4000-8000-000000000002';
const bobWeb = '20000000-0000-4000-8000-000000000003';
const carol = '30000000-0000-4000-8000-000000000005';
const rogue = '90000000-0000-4000-8000-000000000009';

/// Plays the server: serves signed lists and key bundles. A bundle can be
/// swapped to simulate a hostile server.
class ServerApi extends ApiClient {
  ServerApi(this.peers) : super(baseUrl: 'http://unused');
  final Map<String, TestDevice> peers;
  final served = <String, Map<String, dynamic>>{};

  /// deviceId -> peer whose bundle is served instead of its own.
  final bundleFrom = <String, String>{};

  @override
  Future<Map<String, dynamic>?> getDeviceList(String deviceId) async {
    onGetDeviceList?.call(deviceId);
    if (failFor.contains(deviceId)) throw StateError('network down');
    // Like the real endpoint: any device id of a list answers with that list.
    return served[deviceId] ??
        served.values.cast<Map<String, dynamic>?>().firstWhere(
          (l) => parseDeviceListPayload(
            l!['payload'] as String,
          ).devices.any((d) => d.deviceId == deviceId),
          orElse: () => null,
        );
  }

  /// Device ids whose list fetch fails with a non-list error.
  final failFor = <String>{};

  /// Lets a test count list fetches.
  void Function(String)? onGetDeviceList;

  /// Device ids whose key bundle answers 404 (deleted on the server).
  final gone = <String>{};

  @override
  Future<Map<String, dynamic>> getKeyBundle(String deviceId) async {
    if (gone.contains(deviceId)) {
      final request = RequestOptions(path: '/devices/$deviceId/key-bundle');
      throw DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 404),
      );
    }
    return peers[bundleFrom[deviceId] ?? deviceId]!.keyBundle();
  }
}

void main() {
  late TestDevice self;
  late Map<String, TestDevice> peers;
  late ServerApi api;
  late DeviceDirectory directory;
  late FanoutSender sender;

  /// Serves [owner]'s list with [companions]. [signer] defaults to the owner.
  Future<void> serveList(
    String owner,
    int version,
    List<String> companions, {
    String? signer,
  }) async {
    final all = {...peers, me: self};
    final signed = await signDeviceList(
      primarySigningKey: await all[signer ?? owner]!.keys.getSigningKeyPair(),
      list: DeviceList(
        primaryDeviceId: owner,
        version: version,
        devices: [
          for (final id in companions)
            DeviceListEntry(
              deviceId: id,
              identityKey: await all[id]!.keys.getPublicIdentityKey(),
              signingKey:
                  (await all[id]!.keys.getSignedIdentityBundle())['signingKey']!,
              consentSig: await signDeviceLinkConsent(
                companionSigningKey: await all[id]!.keys.getSigningKeyPair(),
                primaryDeviceId: owner,
                companionDeviceId: id,
              ),
            ),
        ],
      ),
    );
    api.served[owner] = {
      'primaryDeviceId': owner,
      'version': version,
      'payload': signed.payload,
      'signature': signed.signature,
    };
  }

  Future<void> serveBobList(int version, List<String> companions) =>
      serveList(bob, version, companions);

  Future<String?> pinOf(String id) async => (await (self.db.select(
    self.db.backupState,
  )..where((r) => r.key.equals('peer_identity:$id'))).getSingleOrNull())?.value;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    self = await TestDevice.create(me);
    peers = {
      for (final id in [bob, bobWeb, carol, rogue, mySibling])
        id: await TestDevice.create(id),
    };
    api = ServerApi(peers);
    directory = DeviceDirectory(
      database: self.db,
      apiClient: api,
      selfDeviceId: me,
      selfSigningKey: () async =>
          (await self.keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: self.keys.getPublicIdentityKey,
    );
    await directory.load();
    sender = FanoutSender(
      directory: directory,
      sessions: self.sessions,
      apiClient: api,
    );
  });

  tearDown(() async {
    await self.close();
    for (final peer in peers.values) {
      await peer.close();
    }
  });

  final payload = jsonEncode({'v': 1, 'id': 'm', 'body': 'hi', 'groupId': null});

  Future<String> open(String device, Map<String, String> envelopes) async =>
      peers[device]!.sessions.decryptMessage(
        me,
        utf8.decode(base64Decode(envelopes[device]!)),
      );

  /// What the app does on a first send to a multi-device identity: encrypt to
  /// the stored state, then the hub answers device_list_stale with [required].
  Future<Map<String, String>> sendThenReconcile(
    List<String> identities,
    Set<String> required,
  ) async {
    final first = await sender.encrypt(identities, payload);
    return sender.reconcile(
      envelopes: first,
      required: required,
      identityIds: identities,
      payload: payload,
    );
  }

  test('encrypt alone makes no network fetch and covers known devices',
      () async {
    var listFetches = 0;
    api.onGetDeviceList = (_) => listFetches++;
    await serveBobList(1, [bobWeb]);
    await serveList(carol, 1, [], signer: rogue); // would not verify
    final envelopes = await sender.encrypt([bob, carol], payload);
    // Nothing fetched yet, so only the primaries are known.
    expect(envelopes.keys, unorderedEquals([bob, carol]));
    expect(listFetches, 0);
  });

  test('first send to a multi-device identity: stale then reconcile adds it',
      () async {
    await serveBobList(1, [bobWeb]);
    final envelopes = await sendThenReconcile([bob], {bob, bobWeb});
    expect(envelopes.keys, unorderedEquals([bob, bobWeb]));
    for (final id in [bob, bobWeb]) {
      expect(jsonDecode(await open(id, envelopes))['body'], 'hi');
    }
    // Afterwards encrypt covers both without any fetch.
    final next = await sender.encrypt([bob], payload);
    expect(next.keys, unorderedEquals([bob, bobWeb]));
  });

  test('a listed companion with a deleted key bundle is skipped, not fatal',
      () async {
    await serveBobList(1, [bobWeb]);
    // Learn the verified list while the bundle still exists, then delete it.
    await sender.encrypt([bob], payload); // pins bob
    await directory.refresh(bob, ensurePinned: (_) async {});
    api.gone.add(bobWeb);
    final missing = <String>[];
    final skipping = FanoutSender(
      directory: directory,
      sessions: self.sessions,
      apiClient: api,
      onMissingDevice: missing.add,
    );
    final envelopes = await skipping.encrypt([bob], payload);
    expect(envelopes.keys, [bob]);
    expect(missing, [bobWeb]);

    // Reconcile: the hub insists on bobWeb, which we cannot reach.
    await expectLater(
      skipping.reconcile(
        envelopes: envelopes,
        required: {bob, bobWeb},
        identityIds: [bob],
        payload: payload,
      ),
      throwsA(
        isA<DeviceListException>().having(
          (e) => e.toString(),
          'message',
          contains('server_requires_unverified_device'),
        ),
      ),
    );
  });

  test('a key for an own device whose bundle is gone is NOT reported as '
      'sent (the caller would mark the device served)', () async {
    await serveList(me, 1, [mySibling]);
    await directory.refreshOwnDevices(ensurePinned: (_) async {});
    api.gone.add(mySibling);
    final control = HubSpaceControlSender(
      fanout: sender,
      // Never reached: nothing was encrypted, so nothing may be relayed.
      hub: SignalRClient(
        baseUrl: 'http://unused',
        deviceId: me,
        transportFactory: (_, _) => throw StateError('hub used'),
      ),
    );
    for (final type in [
      spaceKeyType,
      identityKeyType,
      identityKeyRequestType,
    ]) {
      await expectLater(
        control.send(
          deviceId: mySibling,
          toIdentity: me,
          type: type,
          body: '{}',
        ),
        throwsA(
          isA<SpaceControlUndelivered>().having(
            (e) => e.deviceId,
            'deviceId',
            mySibling,
          ),
        ),
      );
    }
  });

  test('the identity key and the request for it have no path to another '
      'identity at all', () async {
    final control = HubSpaceControlSender(
      fanout: sender,
      hub: SignalRClient(
        baseUrl: 'http://unused',
        deviceId: me,
        transportFactory: (_, _) => throw StateError('hub used'),
      ),
    );
    for (final type in [identityKeyType, identityKeyRequestType]) {
      await expectLater(
        control.send(deviceId: bob, toIdentity: bob, type: type, body: '{}'),
        throwsArgumentError,
      );
    }
  });

  // Review 2 of 1.6.0: a silent return looked like a send, so the caller
  // never re-read the bot's list and kept waiting for that device.
  test('a delegation list or request for a bot device whose bundle is gone '
      'is reported as undelivered; other types keep skipping it', () async {
    await serveBobList(1, [bobWeb]);
    await sender.encrypt([bob], payload); // pins bob
    await directory.refresh(bob, ensurePinned: (_) async {});
    api.gone.add(bobWeb);
    final control = HubSpaceControlSender(
      fanout: sender,
      // Never reached: nothing was encrypted, so nothing may be relayed.
      hub: SignalRClient(
        baseUrl: 'http://unused',
        deviceId: me,
        transportFactory: (_, _) => throw StateError('hub used'),
      ),
    );
    for (final type in [botDelegationType, botDelegationRequestType]) {
      await expectLater(
        control.send(
          deviceId: bobWeb,
          toIdentity: bob,
          type: type,
          body: '{}',
        ),
        throwsA(
          isA<SpaceControlUndelivered>().having(
            (e) => e.deviceId,
            'deviceId',
            bobWeb,
          ),
        ),
        reason: type,
      );
    }
    await control.send(
      deviceId: bobWeb,
      toIdentity: bob,
      type: spaceKeyType,
      body: '{}',
    );
  });

  // Spec 2026-12-17-any-device-management "Keys for other members": the
  // sender is the one place every key send passes, so the choice of relay
  // is made (and tested) here.
  group('a space key for another member', () {
    late _Hub transport;
    late HubSpaceControlSender control;
    const boundMethod = 'SendReliableIdentityDeviceMessageSilent';
    const plain = 'SendReliableMessageSilent';

    setUp(() async {
      await serveBobList(1, [bobWeb]);
      await directory.refresh(
        bob,
        ensurePinned: (id) async =>
            self.sessions.initiateSession(id, await api.getKeyBundle(id)),
      );
      final hub = SignalRClient(
        baseUrl: 'http://unused',
        deviceId: me,
        transportFactory: (_, _) => transport = _Hub(),
      );
      addTearDown(hub.dispose);
      await hub.connect();
      control = HubSpaceControlSender(fanout: sender, hub: hub);
    });

    Future<void> sendKey(String device) => control.send(
      deviceId: device,
      toIdentity: bob,
      type: spaceKeyType,
      body: '{}',
    );

    test('goes through the identity-bound relay, for the primary and for a '
        'companion, and a refusal sends nothing else', () async {
      await sendKey(bob);
      await sendKey(bobWeb);
      expect(
        [for (final i in transport.invocations) i.take(3).toList()],
        [
          [boundMethod, bob, bob],
          [boundMethod, bob, bobWeb],
        ],
      );
      // What the companion got opens with its own session.
      final envelope = transport.invocations.last[4] as String;
      expect(
        jsonDecode(await open(bobWeb, {bobWeb: envelope}))['type'],
        spaceKeyType,
      );

      // Bob revoked the web device; our stored list still has it.
      transport.errors[boundMethod] = 'HubException: not_identity_device';
      transport.invocations.clear();
      await expectLater(sendKey(bobWeb), throwsA(isA<NotIdentityDevice>()));
      expect(transport.invocations.map((i) => i.first), [boundMethod]);
    });

    test('on a server without that relay only the primary gets the key; '
        'nothing is encrypted for a companion once that is known', () async {
      transport.unknown.add(boundMethod);
      // First contact: the companion's envelope is refused, nothing else
      // is tried for it.
      await expectLater(
        sendKey(bobWeb),
        throwsA(isA<IdentityRelayUnsupported>()),
      );
      expect(transport.invocations.map((i) => i.first), [boundMethod]);

      transport.invocations.clear();
      await sendKey(bob);
      expect(transport.invocations.map((i) => i.first), [plain]);
      expect(transport.invocations.single[1], bob);

      // Known now: refused before the ratchet moves.
      transport.invocations.clear();
      api.gone.add(bobWeb);
      await expectLater(
        sendKey(bobWeb),
        throwsA(isA<IdentityRelayUnsupported>()),
      );
      expect(transport.invocations, isEmpty);
    });

    // 1.6.0 (V1b): the rule has no list of types any more. Unknown
    // future types are covered by the made-up one.
    const otherTypes = [
      botDelegationType,
      botDelegationRequestType,
      spaceKeyRequestType,
      'bot-run-query',
      'some-future-type',
    ];

    test('EVERY type for another identity goes through the identity-bound '
        'relay; a device that left that identity gets nothing', () async {
      for (final type in [spaceKeyType, ...otherTypes]) {
        transport.errors.remove(boundMethod);
        transport.invocations.clear();
        for (final device in [bob, bobWeb]) {
          await control.send(
            deviceId: device,
            toIdentity: bob,
            type: type,
            body: '{}',
          );
        }
        expect(
          [for (final i in transport.invocations) i.take(3).toList()],
          [
            [boundMethod, bob, bob],
            [boundMethod, bob, bobWeb],
          ],
          reason: type,
        );
        // The bot (or member) removed that device; our stored list still
        // names it. Refused, and nothing is tried on another relay.
        transport.errors[boundMethod] = 'HubException: not_identity_device';
        transport.invocations.clear();
        await expectLater(
          control.send(
            deviceId: bobWeb,
            toIdentity: bob,
            type: type,
            body: '{}',
          ),
          throwsA(isA<NotIdentityDevice>()),
          reason: type,
        );
        expect(transport.invocations.map((i) => i.first), [
          boundMethod,
        ], reason: type);
      }
    });

    test(
      'a server without that relay: a companion gets nothing of any '
      'type, the primary gets everything but a signed delegation list',
      () async {
        transport.unknown.add(boundMethod);
        for (final type in otherTypes) {
          transport.invocations.clear();
          await expectLater(
            control.send(
              deviceId: bobWeb,
              toIdentity: bob,
              type: type,
              body: '{}',
            ),
            throwsA(isA<IdentityRelayUnsupported>()),
            reason: type,
          );
          expect(
            transport.invocations.where((i) => i.first != boundMethod),
            isEmpty,
            reason: type,
          );
          transport.invocations.clear();
          final toPrimary = control.send(
            deviceId: bob,
            toIdentity: bob,
            type: type,
            body: '{}',
          );
          if (type == botDelegationType) {
            // A grant or a revocation has no unchecked path at all.
            await expectLater(
              toPrimary,
              throwsA(isA<IdentityRelayUnsupported>()),
            );
            expect(transport.invocations, isEmpty);
          } else {
            await toPrimary;
            expect(transport.invocations.map((i) => i.first), [
              plain,
            ], reason: type);
            expect(transport.invocations.single[1], bob);
          }
        }
      },
    );

    test('the plain relay is never handed a device that is not the '
        'identity itself, whatever is sent to whom', () async {
      await serveList(me, 1, [mySibling]);
      await directory.refreshOwnDevices(ensurePinned: (_) async {});
      for (final unsupported in [false, true]) {
        if (unsupported) transport.unknown.add(boundMethod);
        for (final type in [spaceKeyType, ...otherTypes]) {
          for (final (identity, device) in [
            (bob, bob),
            (bob, bobWeb),
            (me, mySibling),
          ]) {
            try {
              await control.send(
                deviceId: device,
                toIdentity: identity,
                type: type,
                body: '{}',
              );
            } on Object {
              // Refusals are fine; what was invoked is what counts.
            }
          }
        }
      }
      final plainTargets = {
        for (final i in transport.invocations)
          if (i.first == plain) i[1] as String,
      };
      // Another identity: its primary only. Our own sibling: only the
      // request, which carries no secret (see the sender).
      expect(plainTargets.difference({bob, mySibling}), isEmpty);
      expect([
        for (final i in transport.invocations)
          if (i.first == plain && i[1] == mySibling) i,
      ], isNotEmpty);
    });
  });

  test('a 404 for a primary still fails the send', () async {
    api.gone.add(bob);
    await expectLater(sender.encrypt([bob], payload), throwsA(isA<DioException>()));
  });

  test('a group send covers the devices of every identity', () async {
    await serveBobList(1, [bobWeb]);
    final envelopes = await sendThenReconcile([bob, carol], {
      bob,
      bobWeb,
      carol,
    });
    expect(envelopes.keys, unorderedEquals([bob, bobWeb, carol]));
  });

  test('our own other device gets a decryptable copy', () async {
    await serveList(me, 1, [mySibling]);
    // Our own list is loaded by the app (not by encrypt).
    await directory.refresh(me, ensurePinned: (_) async {});
    final envelopes = await sender.encrypt([bob], payload);
    expect(envelopes.keys, unorderedEquals([bob, mySibling]));
    expect(jsonDecode(await open(mySibling, envelopes))['body'], 'hi');
  });

  test('stale: a drop-only answer still refreshes, so the removal sticks',
      () async {
    await serveBobList(1, [bobWeb]);
    final first = await sendThenReconcile([bob], {bob, bobWeb});
    await serveBobList(2, []); // Bob revoked bobWeb
    await sender.reconcile(
      envelopes: first,
      required: {bob},
      identityIds: [bob],
      payload: payload,
    );
    expect((await sender.encrypt([bob], payload)).keys, [bob]);
    expect(await directory.devicesOf(bob), [bob]);
  });

  test('stale: one bad list does not block a missing device of another identity',
      () async {
    await serveBobList(1, []);
    await serveList(carol, 1, [], signer: rogue); // badly signed
    final first = await sender.encrypt([bob, carol], payload);
    await serveBobList(2, [bobWeb]);
    final fixed = await sender.reconcile(
      envelopes: first,
      required: {bob, bobWeb, carol},
      identityIds: [bob, carol],
      payload: payload,
    );
    expect(fixed.keys, unorderedEquals([bob, bobWeb, carol]));
  });

  test('a swapped companion bundle is refused without pinning, then recovers',
      () async {
    await serveBobList(1, [bobWeb]);
    final first = await sender.encrypt([bob], payload);
    api.bundleFrom[bobWeb] = rogue;
    await expectLater(
      sender.reconcile(
        envelopes: first,
        required: {bob, bobWeb},
        identityIds: [bob],
        payload: payload,
      ),
      throwsA(
        isA<DeviceListException>().having(
          (e) => e.reason,
          'reason',
          'listed_keys_mismatch',
        ),
      ),
    );
    expect(await self.sessions.hasSession(bobWeb), isFalse);
    expect(await pinOf(bobWeb), isNull);

    api.bundleFrom.clear(); // server honest again
    final fixed = await sender.reconcile(
      envelopes: first,
      required: {bob, bobWeb},
      identityIds: [bob],
      payload: payload,
    );
    expect(fixed.keys, unorderedEquals([bob, bobWeb]));
    expect(fixed[bob], first[bob]);
  });

  test('stale: a device the server no longer has is dropped, others resent as is',
      () async {
    await serveBobList(1, [bobWeb]);
    final first = await sendThenReconcile([bob], {bob, bobWeb});
    final fixed = await sender.reconcile(
      envelopes: first,
      required: {bob},
      identityIds: [bob],
      payload: payload,
    );
    expect(fixed.keys, [bob]);
    // Byte-identical: re-encrypting would advance the ratchet a second time.
    expect(fixed[bob], first[bob]);
  });

  test('stale: a newly listed device gets an envelope after the list verifies',
      () async {
    await serveBobList(1, []);
    final first = await sender.encrypt([bob], payload);
    expect(first.keys, [bob]);
    await serveBobList(2, [bobWeb]);
    final fixed = await sender.reconcile(
      envelopes: first,
      required: {bob, bobWeb},
      identityIds: [bob],
      payload: payload,
    );
    expect(fixed.keys, unorderedEquals([bob, bobWeb]));
    expect(fixed[bob], first[bob]);
  });

  test('stale: a device the server demands but nobody signed is refused',
      () async {
    await serveBobList(1, []);
    final first = await sender.encrypt([bob], payload);
    expect(
      sender.reconcile(
        envelopes: first,
        required: {bob, rogue},
        identityIds: [bob],
        payload: payload,
      ),
      throwsA(isA<DeviceListException>()),
    );
  });

  test('stale: our own sending device is never a target', () async {
    await serveBobList(1, []);
    final first = await sender.encrypt([bob], payload);
    expect(
      sender.reconcile(
        envelopes: first,
        required: {bob, me},
        identityIds: [bob],
        payload: payload,
      ),
      throwsA(
        isA<DeviceListException>().having(
          (e) => e.reason,
          'reason',
          'server_requires_unverified_device',
        ),
      ),
    );
  });

  test('stale: a verified device of an identity outside the send is refused',
      () async {
    await serveBobList(1, [bobWeb]);
    final first = await sendThenReconcile([bob, carol], {bob, bobWeb, carol});
    expect(
      sender.reconcile(
        envelopes: {carol: first[carol]!},
        required: {carol, bobWeb},
        identityIds: [carol],
        payload: payload,
      ),
      throwsA(
        isA<DeviceListException>().having(
          (e) => e.reason,
          'reason',
          'server_requires_unverified_device',
        ),
      ),
    );
  });

  test('stale: a failing refresh for another identity does not block Bob',
      () async {
    await serveBobList(1, []);
    final first = await sender.encrypt([bob, carol], payload);
    await serveBobList(2, [bobWeb]);
    // The hub dropped rogue's envelope; refreshing its owner hits a network error.
    api.failFor.add(rogue);
    final fixed = await sender.reconcile(
      envelopes: {...first, rogue: 'x'},
      required: {bob, bobWeb, carol},
      identityIds: [bob, carol],
      payload: payload,
    );
    expect(fixed.keys, unorderedEquals([bob, bobWeb, carol]));
  });

  test('stale: only the identity that differs is fetched', () async {
    await serveBobList(1, []);
    final first = await sender.encrypt([bob, carol, rogue], payload);
    await serveBobList(2, [bobWeb]);
    final fetched = <String>[];
    api.onGetDeviceList = fetched.add;
    await sender.reconcile(
      envelopes: first,
      required: {bob, bobWeb, carol, rogue},
      identityIds: [bob, carol, rogue],
      payload: payload,
    );
    // One fetch (by bobWeb's id, answered with Bob's list); none for Carol/rogue.
    expect(fetched, [bobWeb]);
  });

  test('stale: a kept device removed by the refreshed list gets no copy',
      () async {
    await serveBobList(1, [bobWeb, rogue]);
    final first = await sendThenReconcile([bob], {bob, bobWeb, rogue});
    await serveBobList(2, []); // Bob revoked both
    // The hub dropped rogue only; bobWeb is kept but the refresh removes it.
    final fixed = await sender.reconcile(
      envelopes: first,
      required: {bob, bobWeb},
      identityIds: [bob],
      payload: payload,
    );
    expect(fixed.keys, [bob]);
  });
}

/// The hub as the sender sees it: records calls, can refuse one inside the
/// hub or not know a method at all (an older server).
class _Hub implements HubTransport {
  final invocations = <List<Object>>[];
  final errors = <String, String>{};
  final unknown = <String>{};

  @override
  bool isConnected = false;

  @override
  void on(String method, void Function(List<Object?>? arguments) handler) {}

  @override
  void onClose(void Function() callback) {}

  @override
  void onReconnecting(void Function() callback) {}

  @override
  void onReconnected(void Function() callback) {}

  @override
  Future<void> start() async => isConnected = true;

  @override
  Future<void> stop() async => isConnected = false;

  @override
  Future<void> invoke(String method, [List<Object> args = const []]) async {
    invocations.add([method, ...args]);
    final error = errors[method];
    if (error != null) throw Exception(error);
    if (unknown.contains(method)) {
      throw Exception(
        "Failed to invoke '$method' due to an error on the server.",
      );
    }
  }
}
