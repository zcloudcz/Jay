import 'dart:convert';
import 'package:calltype/features/profile/profile_audience.dart';
import 'package:calltype/features/profile/profile_api.dart';
import 'package:calltype/features/profile/profile_distribution.dart';
import 'package:calltype/features/profile/profile_sender.dart';
import 'package:calltype/features/profile/profile_service.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype/features/profile/profile_types.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import '../../helpers/fake_multi_device_server.dart';
import '../spaces/space_node.dart';
import 'profile_runtime_test.dart' show Api, Secrets, image;

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const botId = 'c0000000-0000-4000-8000-000000000001';

class Sender implements ProfileControlSender {
  final calls =
      <({String identity, String device, String type, String body})>[];
  bool fail = false;
  final failingDevices = <String>{};
  @override
  Future<void> send({
    required String identity,
    required String device,
    required String type,
    required String body,
  }) async {
    if (fail || failingDevices.contains(device)) throw StateError('offline');
    calls.add((identity: identity, device: device, type: type, body: body));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  test(
    'audience unions memberships, overlapping contact survives, bots and blocks win',
    () {
      expect(
        profileAudience(
          contacts: [bobId, botId],
          groupMembers: [bobId, phoneId],
          spaceMembers: [webId],
          blocked: {webId},
          bots: {botId},
          self: phoneId,
        ),
        {bobId},
      );
      expect(
        profileAudience(
          contacts: [],
          groupMembers: [bobId],
          spaceMembers: [],
          blocked: {},
          bots: {},
          self: phoneId,
        ),
        {bobId},
      );
    },
  );

  test(
    'persistent per-device grants retry and late companions get own plus peer descriptors',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final store = ProfileStore(db, Secrets());
      final api = Api();
      final profiles = ProfileService(
        store: store,
        api: api,
        self: () => phoneId,
      );
      addTearDown(profiles.dispose);
      await profiles.setPhoto(image());
      await profiles.receive(bobId, const ProfileGrant(version: 4).encode());
      final sender = Sender();
      var companions = <String>[];
      var caps = <String>{bobId};
      ProfileDistribution create() => ProfileDistribution(
        profiles: profiles,
        sender: sender,
        audience: () async => {bobId},
        verifiedDevices: (identity) async =>
            identity == phoneId ? [phoneId, ...companions] : [identity],
        capableDevices: (ids) async => ids.where(caps.contains).toList(),
        selfDevice: () => phoneId,
      );
      final dist = create();
      sender.fail = true;
      await expectLater(dist.sync(), throwsStateError);
      sender.fail = false;
      await dist.sync();
      expect(sender.calls.where((c) => c.type == profileType), hasLength(1));
      // X was created on the phone, THEN a new web linked. The phone pushes
      // snapshots without any request from the companion or peer being online.
      companions = [webId];
      final beforeReady = create();
      await beforeReady.sync();
      expect(beforeReady.needsOwnCapabilityRetry, isTrue);
      caps = {bobId, webId};
      await create().sync();
      final own = sender.calls.where((c) => c.type == profileSyncType).toList();
      expect(own, hasLength(2));
      expect(
        own.every((c) => c.device == webId && c.identity == phoneId),
        isTrue,
      );
      final targetDb = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(targetDb.close);
      final target = ProfileService(
        store: ProfileStore(targetDb, Secrets()),
        api: api,
        self: () => phoneId,
      );
      addTearDown(target.dispose);
      for (final c in own) {
        await target.receiveCompanionSnapshot(c.body);
      }
      expect(await target.photo(phoneId), isNotNull);
      expect((await target.store.record(bobId))!.grant.version, 4);
      await create().sync();
      expect(sender.calls, hasLength(3));
      // Updating a peer grants it to the already-linked companion again.
      await profiles.receive(bobId, const ProfileGrant(version: 5).encode());
      await create().sync();
      expect(sender.calls, hasLength(4));
      expect(jsonDecode(sender.calls.last.body)['records'][0]['owner'], bobId);
    },
  );

  test(
    'expired and legacy receipts recover silently lost grants after restart',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final store = ProfileStore(db, Secrets());
      final profiles = ProfileService(
        store: store,
        api: Api(),
        self: () => phoneId,
      );
      addTearDown(profiles.dispose);
      await profiles.setPhoto(image());
      final sender = Sender();
      var now = DateTime.utc(2026);
      var people = {bobId};
      ProfileDistribution restart() => ProfileDistribution(
        profiles: profiles,
        sender: sender,
        audience: () async => people,
        selfDevice: () => phoneId,
        now: () => now,
        verifiedDevices: (id) async => id == phoneId ? [phoneId, webId] : [id],
        capableDevices: (ids) async => ids.toList(),
      );
      await restart().sync();
      expect(sender.calls, hasLength(2));
      await restart().sync();
      expect(sender.calls, hasLength(2));
      now = now.add(ProfileDistribution.receiptLifetime);
      await restart().sync();
      expect(
        sender.calls,
        hasLength(4),
        reason: 'both peer and own relay receipts expire',
      );
      final marker = 'served:$phoneId:$bobId:$bobId:$phoneId';
      final receipt = (await store.read(marker))!;
      receipt.remove('sentAt');
      await store.write(marker, receipt);
      await restart().sync();
      expect(
        sender.calls,
        hasLength(5),
        reason: 'legacy receipts are not permanent',
      );
      people = {};
      now = now.add(ProfileDistribution.receiptLifetime);
      await restart().sync();
      expect(
        sender.calls.where((c) => c.device == bobId),
        hasLength(3),
        reason: 'expiry never bypasses the live audience',
      );
    },
  );

  test(
    'loss of effective audience rotates once, shared membership avoids rotation',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final profiles = ProfileService(
        store: ProfileStore(db, Secrets()),
        api: Api(),
        self: () => phoneId,
      );
      addTearDown(profiles.dispose);
      await profiles.setPhoto(image());
      var people = {bobId, webId};
      final sender = Sender();
      final dist = ProfileDistribution(
        profiles: profiles,
        sender: sender,
        audience: () async => people,
        verifiedDevices: (id) async => [id],
        capableDevices: (ids) async => ids.toList(),
        selfDevice: () => phoneId,
      );
      await dist.sync();
      final key = (await profiles.own())!.grant.key;
      // Contact deletion with remaining group membership leaves the union same.
      await dist.sync();
      expect((await profiles.own())!.grant.version, 1);
      people = {bobId};
      sender.fail = true;
      await expectLater(dist.sync(), throwsStateError);
      expect((await profiles.own())!.grant.version, 2);
      sender.fail = false;
      await dist.sync();
      expect((await profiles.own())!.grant.version, 2);
      expect((await profiles.own())!.grant.key, isNot(orderedEquals(key!)));
      expect(sender.calls.where((c) => c.device == webId), hasLength(1));
      await dist.sync();
      expect((await profiles.own())!.grant.version, 2);
    },
  );

  test(
    'restored older photo is not distributed after server removal',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final api = Api();
      final profiles = ProfileService(
        store: ProfileStore(db, Secrets()),
        api: api,
        self: () => phoneId,
      );
      addTearDown(profiles.dispose);
      await profiles.setPhoto(image());
      await api.remove(5);
      final sender = Sender();
      final dist = ProfileDistribution(
        profiles: profiles,
        sender: sender,
        audience: () async => {bobId},
        verifiedDevices: (id) async => [id],
        capableDevices: (ids) async => ids.toList(),
        selfDevice: () => phoneId,
      );
      await dist.sync();
      expect((await profiles.own())!.grant.removed, isTrue);
      expect(ProfileGrant.decode(sender.calls.single.body)!.version, 5);
    },
  );

  test(
    '100 peers batch capabilities and resume after rate limiting and restart',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final api = Api();
      final profiles = ProfileService(
        store: ProfileStore(db, Secrets()),
        api: api,
        self: () => phoneId,
      );
      addTearDown(profiles.dispose);
      await profiles.setPhoto(image());
      final people = {
        for (var i = 1; i <= 100; i++)
          'b0000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
      };
      final sender = Sender();
      final resolved = <String>[];
      final batches = <List<String>>[];
      var limited = false;
      ProfileDistribution create() => ProfileDistribution(
        profiles: profiles,
        sender: sender,
        audience: () async => people,
        selfDevice: () => phoneId,
        verifiedDevices: (id) async {
          if (id == phoneId) return [phoneId, webId];
          if (limited) throw StateError('429');
          resolved.add(id);
          return [id];
        },
        capableDevices: (ids) async {
          batches.add(ids.toList());
          return ids.toList();
        },
      );
      await create().sync();
      expect(sender.calls.where((c) => c.type == profileType), hasLength(8));
      expect(batches.last, hasLength(8));
      limited = true;
      await profiles.receive(botId, const ProfileGrant(version: 2).encode());
      await expectLater(create().sync(), throwsStateError);
      // Peer API failure cannot stop a late own descriptor sync.
      expect(
        sender.calls.any(
          (c) => c.type == profileSyncType && c.body.contains(botId),
        ),
        isTrue,
      );
      limited = false;
      for (var pass = 0; pass < 12; pass++) {
        final dist = create();
        await dist.sync();
        expect(dist.needsAudienceRetry, pass != 11);
      }
      expect(resolved.length, 100);
      expect(resolved.toSet().length, 100, reason: 'No scan restart after 429');
      expect(sender.calls.where((c) => c.type == profileType), hasLength(100));
    },
  );

  for (final discoveryFailure in [true, false]) {
    test(
      'failed peers do not starve the queue, discovery=$discoveryFailure',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final profiles = ProfileService(
          store: ProfileStore(db, Secrets()),
          api: Api(),
          self: () => phoneId,
        );
        addTearDown(profiles.dispose);
        await profiles.setPhoto(image());
        final people = [
          for (var i = 1; i <= 12; i++)
            'b0000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
        ];
        final failed = people.take(8).toSet();
        final sender = Sender();
        if (!discoveryFailure) sender.failingDevices.addAll(failed);
        ProfileDistribution restart() => ProfileDistribution(
          profiles: profiles,
          sender: sender,
          audience: () async => people.toSet(),
          selfDevice: () => phoneId,
          verifiedDevices: (id) async {
            if (discoveryFailure && failed.contains(id)) {
              throw StateError('unverifiable');
            }
            return [id];
          },
          capableDevices: (ids) async => ids.toList(),
        );
        await expectLater(restart().sync(), throwsStateError);
        await expectLater(restart().sync(), throwsStateError);
        expect(
          sender.calls.map((c) => c.device).toSet(),
          people.skip(8).toSet(),
        );
        failed.clear();
        sender.failingDevices.clear();
        final last = restart();
        await last.sync();
        expect(last.needsAudienceRetry, isFalse);
        expect(sender.calls.map((c) => c.device).toSet(), people.toSet());
        expect(
          sender.calls,
          hasLength(12),
          reason: 'successful receipts survive retry',
        );
      },
    );
  }

  test(
    'missing peer capabilities retry after restart without starving others',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final profiles = ProfileService(
        store: ProfileStore(db, Secrets()),
        api: Api(),
        self: () => phoneId,
      );
      addTearDown(profiles.dispose);
      await profiles.setPhoto(image());
      final sender = Sender();
      var upgraded = false;
      ProfileDistribution restart() => ProfileDistribution(
        profiles: profiles,
        sender: sender,
        audience: () async => {bobId, botId},
        selfDevice: () => phoneId,
        // One identity already has a capable device and a late-upgrading one.
        verifiedDevices: (id) async => id == bobId ? [bobId, webId] : [id],
        capableDevices: (ids) async =>
            ids.where((id) => upgraded || id != webId).toList(),
      );
      final first = restart();
      await first.sync();
      expect(first.needsAudienceRetry, isTrue);
      expect(sender.calls.map((c) => c.device), [bobId, botId]);
      final retry = restart();
      await retry.sync();
      expect(retry.needsAudienceRetry, isTrue);
      expect(sender.calls, hasLength(2));
      upgraded = true;
      final ready = restart();
      await ready.sync();
      expect(ready.needsAudienceRetry, isFalse);
      expect(sender.calls.map((c) => c.device), [bobId, botId, webId]);
    },
  );

  for (final discoveryFailure in [true, false]) {
    test(
      'own failures do not starve peers, discovery=$discoveryFailure',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final profiles = ProfileService(
          store: ProfileStore(db, Secrets()),
          api: Api(),
          self: () => phoneId,
        );
        addTearDown(profiles.dispose);
        await profiles.setPhoto(image());
        final sender = Sender();
        if (!discoveryFailure) sender.failingDevices.add(webId);
        var failing = discoveryFailure;
        final dist = ProfileDistribution(
          profiles: profiles,
          sender: sender,
          audience: () async => {botId},
          selfDevice: () => phoneId,
          verifiedDevices: (id) async {
            if (id == phoneId) {
              if (failing) throw StateError('unverifiable own list');
              return [phoneId, webId, bobId];
            }
            return [id];
          },
          capableDevices: (ids) async => ids.toList(),
        );
        await expectLater(dist.sync(), throwsStateError);
        expect(
          sender.calls.where((c) => c.type == profileType).single.device,
          botId,
        );
        if (!discoveryFailure) {
          expect(
            sender.calls.where((c) => c.type == profileSyncType).single.device,
            bobId,
          );
        }
        failing = false;
        sender.failingDevices.clear();
        await dist.sync();
        expect(
          sender.calls,
          hasLength(3),
          reason: 'successful own and peer receipts are retained',
        );
      },
    );
  }

  test('own companions sync even when live audience loading fails', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final profiles = ProfileService(
      store: ProfileStore(db, Secrets()),
      api: Api(),
      self: () => phoneId,
    );
    addTearDown(profiles.dispose);
    await profiles.setPhoto(image());
    final sender = Sender();
    final dist = ProfileDistribution(
      profiles: profiles,
      sender: sender,
      audience: () async => throw StateError('roster 429'),
      verifiedDevices: (id) async => [phoneId, webId],
      capableDevices: (ids) async => ids.toList(),
      selfDevice: () => phoneId,
    );
    await expectLater(dist.sync(), throwsStateError);
    expect(sender.calls.single.type, profileSyncType);
    expect(sender.calls.single.device, webId);
  });

  for (final replacement in [null, bobId]) {
    test(
      'automatic rotation never overwrites companion update $replacement',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final api = Api();
        final profiles = ProfileService(
          store: ProfileStore(db, Secrets()),
          api: api,
          self: () => phoneId,
        );
        addTearDown(profiles.dispose);
        await profiles.setPhoto(image());
        var change = false;
        final dist = ProfileDistribution(
          profiles: profiles,
          sender: Sender(),
          audience: () async {
            if (change) api.current = ProfileHead(2, replacement);
            return change ? {bobId} : {bobId, webId};
          },
          verifiedDevices: (id) async => [id],
          capableDevices: (ids) async => ids.toList(),
          selfDevice: () => phoneId,
        );
        await dist.sync();
        change = true;
        await expectLater(dist.sync(), throwsA(isA<ProfileConflict>()));
        expect(api.current.version, 2);
        expect(api.current.id, replacement);
        expect(api.uploads, 1);
        expect(await profiles.hasPending(), isFalse);
      },
    );
  }

  test(
    'real checked E2E sender gates capability and never uses a fallback relay',
    () async {
      final server = FakeMultiDeviceServer();
      final phone = await SpaceNode.create(server, phoneId);
      final web = await SpaceNode.create(server, webId);
      final bob = await SpaceNode.create(server, bobId);
      addTearDown(() async {
        await phone.close();
        await web.close();
        await bob.close();
        await server.close();
      });
      ProfileStore.of(phone.db, secrets: phone.device.secureStorage);
      final bobStore = ProfileStore.of(
        bob.db,
        secrets: bob.device.secureStorage,
      );
      final webStore = ProfileStore.of(
        web.db,
        secrets: web.device.secureStorage,
      );
      await server.link(phone.device, [web.device], version: 1);
      Future<void> pin(SpaceNode node, String id) async {
        if (!await node.device.sessions.hasSession(id)) {
          await node.device.sessions.initiateSession(
            id,
            await server.devices[id]!.keyBundle(),
          );
        }
      }

      await phone.directory.refreshOwnDevices(
        ensurePinned: (id) => pin(phone, id),
      );
      await web.directory.refresh(webId, ensurePinned: (id) => pin(web, id));
      final caps = CapabilityDirectory(api: server.spaceApiFor(phoneId));
      final sender = HubProfileControlSender(
        db: phone.db,
        directory: () => phone.directory,
        sessions: phone.device.sessions,
        api: FakeDeviceApi(server),
        hub: phone.hub,
        capabilities: caps,
      );
      await expectLater(
        sender.send(
          identity: bobId,
          device: bobId,
          type: profileType,
          body: const ProfileGrant(version: 2).encode(),
        ),
        throwsStateError,
      );
      expect(phone.hub.directSends, isEmpty);
      await server.spaceApiFor(bobId).putCapabilities(bobId, [
        capabilityProfile,
      ]);
      await server.spaceApiFor(webId).putCapabilities(webId, [
        capabilityProfile,
      ]);
      caps.invalidate();
      bob.startInbox();
      web.startInbox();
      await sender.send(
        identity: bobId,
        device: bobId,
        type: profileType,
        body: const ProfileGrant(version: 2).encode(),
      );
      await bob.settle();
      expect((await bobStore.record(phoneId))!.grant.version, 2);
      expect(phone.hub.identityBoundSends, hasLength(1));
      expect(await bob.db.select(bob.db.conversations).get(), isEmpty);
      final before = phone.hub.directSends.length;
      phone.hub.noIdentityRelay = true;
      await expectLater(
        sender.send(
          identity: bobId,
          device: bobId,
          type: profileType,
          body: const ProfileGrant(version: 3).encode(),
        ),
        throwsA(isA<IdentityRelayUnsupported>()),
      );
      expect(phone.hub.directSends.length, before);
      phone.hub.noOwnDeviceRelay = true;
      final snapshot = jsonEncode({
        'v': 1,
        'records': [
          {'owner': bobId, 'grant': const ProfileGrant(version: 9).toJson()},
        ],
      });
      await expectLater(
        sender.send(
          identity: phoneId,
          device: webId,
          type: profileSyncType,
          body: snapshot,
        ),
        throwsA(isA<OwnDeviceRelayUnsupported>()),
      );
      expect(phone.hub.directSends.length, before);
      phone.hub.noOwnDeviceRelay = false;
      await sender.send(
        identity: phoneId,
        device: webId,
        type: profileSyncType,
        body: snapshot,
      );
      await web.settle();
      expect((await webStore.record(bobId))!.grant.version, 9);
      expect(phone.hub.ownDeviceSends, hasLength(1));
      expect(await web.db.select(web.db.messages).get(), isEmpty);
    },
  );
}
