import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/profile/profile_distribution.dart';
import 'package:calltype/features/profile/profile_sender.dart';
import 'package:calltype/features/profile/profile_service.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype/features/profile/profile_types.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import '../../helpers/fake_multi_device_server.dart';
import '../spaces/space_node.dart';
import 'profile_runtime_test.dart' show Api, image;

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const peerId = 'b0000000-0000-4000-8000-000000000001';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  test(
    'reset for linking wipes profile records and delivery receipts',
    () async {
      final server = FakeMultiDeviceServer();
      final node = await SpaceNode.create(server, phoneId, deviceService: true);
      addTearDown(() async {
        await node.close();
        await server.close();
      });
      final store = ProfileStore.of(
        node.db,
        secrets: node.device.secureStorage,
      );
      await store.accept(peerId, const ProfileRecord(ProfileGrant(version: 3)));
      await store.write('served:web', {'digest': 'marker'});
      await store.write('pending:$phoneId', {'candidate': 'state'});
      await node.devices!.resetForLinking();
      expect(await store.record(peerId), isNull);
      expect(await store.read('served:web'), isNull);
      expect(await store.read('pending:$phoneId'), isNull);
    },
  );

  test(
    'real late-linked web retains own photo and peer grant with holder quiet',
    () async {
      final server = FakeMultiDeviceServer();
      final phone = await SpaceNode.create(server, phoneId);
      final peer = await SpaceNode.create(server, peerId);
      final web = await SpaceNode.create(server, webId);
      addTearDown(() async {
        await phone.close();
        await peer.close();
        await web.close();
        await server.close();
      });
      final store = ProfileStore.of(
        phone.db,
        secrets: phone.device.secureStorage,
      );
      final peerStore = ProfileStore.of(
        peer.db,
        secrets: peer.device.secureStorage,
      );
      final webStore = ProfileStore.of(
        web.db,
        secrets: web.device.secureStorage,
      );
      final remote = Api();
      final profiles = ProfileService(
        store: store,
        api: remote,
        self: () => phone.directory.selfIdentityId,
      );
      final webProfiles = ProfileService(
        store: webStore,
        api: remote,
        self: () => web.directory.selfIdentityId,
      );
      addTearDown(profiles.dispose);
      addTearDown(webProfiles.dispose);
      // Created before any companion exists.
      await profiles.setPhoto(image());
      await profiles.receive(peerId, const ProfileGrant(version: 11).encode());
      peer.startInbox();
      web.startInbox();
      final caps = CapabilityDirectory(api: server.spaceApiFor(phoneId));
      await server.spaceApiFor(peerId).putCapabilities(peerId, [
        capabilityProfile,
      ]);
      await server.spaceApiFor(webId).putCapabilities(webId, [
        capabilityProfile,
      ]);
      Future<void> pin(SpaceNode node, String id) async {
        if (!await node.device.sessions.hasSession(id)) {
          await node.device.sessions.initiateSession(
            id,
            await server.devices[id]!.keyBundle(),
          );
        }
      }

      final dist = ProfileDistribution(
        profiles: profiles,
        sender: HubProfileControlSender(
          db: phone.db,
          directory: () => phone.directory,
          sessions: phone.device.sessions,
          api: FakeDeviceApi(server),
          hub: phone.hub,
          capabilities: caps,
        ),
        audience: () async => {peerId},
        verifiedDevices: (identity) =>
            MessageProcessingQueue.forDatabase(phone.db).run(() async {
              if (identity == phone.directory.selfIdentityId) {
                return phone.directory.refreshOwnDevices(
                  ensurePinned: (id) => pin(phone, id),
                );
              }
              await phone.directory.refresh(
                identity,
                ensurePinned: (id) => pin(phone, id),
              );
              return phone.directory.devicesOf(identity);
            }),
        capableDevices: (ids) => caps.withCapability(ids, capabilityProfile),
        selfDevice: () => phoneId,
      );
      await dist.sync();
      await peer.settle();
      expect((await peerStore.record(phoneId))!.grant.version, 1);
      expect(await webStore.record(phoneId), isNull);
      // Link AFTER creation, then one holder pass proactively queues everything.
      await server.link(phone.device, [web.device], version: 1);
      await web.directory.refresh(webId, ensurePinned: (id) => pin(web, id));
      await dist.sync();
      await web.settle();
      expect(phone.hub.ownDeviceSends, hasLength(2));
      final sent = phone.hub.directSends.length;
      await phone.close();
      // The holder is now quiet. Both descriptors and the own photo are local.
      remote.objects.clear();
      expect(await webProfiles.photo(phoneId), isNotNull);
      expect((await webStore.record(peerId))!.grant.version, 11);
      expect(phone.hub.directSends.length, sent);
      expect(await web.db.select(web.db.conversations).get(), isEmpty);
      expect(await web.db.select(web.db.messages).get(), isEmpty);
      expect(await web.db.select(web.db.contacts).get(), isEmpty);
      final backup = await webStore.export();
      expect(
        (backup['records'] as List)
            .where((r) => (r as Map)['owner'] == phoneId)
            .single['ciphertext'],
        isNotNull,
      );
    },
  );
}
