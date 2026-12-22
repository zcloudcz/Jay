// CanvasReader (the shared read layer, arch-canvas-search-ask.md 1.1/1.3)
// and SignerResolver (arch-spaces-channels.md 5.2) verify paths.

import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/signer_resolver.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_key_store.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_protocol/crypto/device_list.dart';
import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:test/test.dart';

import 'support/fake_space_server.dart';
import 'support/space_harness.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late FakeSpaceServer server;
  late Net net;
  final clients = <TestClient>[];

  Future<TestClient> client({String? primary}) async {
    final c = await TestClient.create(server, net, primary: primary);
    clients.add(c);
    return c;
  }

  setUp(() {
    server = FakeSpaceServer();
    net = Net();
  });

  tearDown(() async {
    for (final c in clients) {
      c.svc.dispose();
      await c.close();
    }
    clients.clear();
  });

  CanvasReader reader(
    TestClient c, {
    CanvasCache? cache,
    void Function(String)? onMissingKey,
  }) => CanvasReader(
    api: server.api(c.id),
    keys: c.svc.keys,
    signers: SignerResolver(
      api: server.api(c.id),
      identities: DriftProtocolStore(c.device.db),
      selfDeviceId: c.id,
      selfSigningKey: () async =>
          (await (await c.device.keys.getSigningKeyPair()).extractPublicKey())
              .bytes,
    ),
    cache: cache ?? DriftCanvasCache(c.device.db),
    onMissingKey: onMissingKey,
  );

  /// Publishes a canvas the way the editor (S19) will: seal, PUT.
  Future<void> publish(
    TestClient author,
    String spaceId,
    String scopeId,
    String text, {
    String keyKind = SpaceKeyKind.space,
    TestClient? signer,
  }) async {
    final api = server.api(author.id);
    final current = await api.getBlob(spaceId, scopeId, 'canvas');
    final epoch = keyKind == SpaceKeyKind.private
        ? (await author.svc.keys.current(scopeId))!.epoch
        : (await author.svc.keys.current(spaceId))!.epoch;
    final scopeKey = await author.svc.keys.slotKey(
      spaceId: spaceId,
      scopeId: scopeId,
      keyKind: keyKind,
      keyEpoch: epoch,
    );
    final version = (current?.version ?? 0) + 1;
    final ct = await sealSpaceBlob(
      scopeKey: scopeKey!,
      aad: SpaceBlobAad(
        spaceId: spaceId,
        scopeId: scopeId,
        kind: 'canvas',
        keyKind: keyKind,
        keyEpoch: epoch,
        version: version,
      ),
      content: CanvasContent(
        text: text,
        editedAt: 1765270800000,
        editor: author.identity,
      ).toJson(),
      authorDeviceId: author.id,
      signingKey: await (signer ?? author).device.keys.getSigningKeyPair(),
    );
    await api.putBlob(
      spaceId,
      scopeId,
      'canvas',
      baseVersion: current?.version ?? 0,
      keyEpoch: epoch,
      ciphertext: ct,
    );
  }

  Future<(TestClient, TestClient, String)> space() async {
    final owner = await client();
    final bob = await client();
    final spaceId = await owner.svc.create(
      name: 'Jay dev',
      defaultChannelName: 'general',
    );
    await owner.svc.addMember(spaceId, bob.id);
    await bob.deliver();
    return (owner, bob, spaceId);
  }

  group('CanvasReader', () {
    test(
      'absent, fresh, then unchanged by version without a request',
      () async {
        final (owner, bob, spaceId) = await space();
        final r = reader(bob);
        expect(
          (await r.refresh(spaceId, spaceId)).status,
          CanvasReadStatus.absent,
        );
        await publish(owner, spaceId, spaceId, '# Goal\nShip 1.1');
        final fresh = await r.refresh(spaceId, spaceId);
        expect(fresh.status, CanvasReadStatus.fresh);
        expect(fresh.canvas!.text, '# Goal\nShip 1.1');
        expect(fresh.canvas!.authorDeviceId, owner.id);

        var blobFetches = 0;
        server.beforeCall = (_, m) => m == 'getBlob' ? blobFetches++ : null;
        final again = await r.refresh(spaceId, spaceId);
        expect(again.status, CanvasReadStatus.unchanged);
        expect(again.canvas!.version, 1);
        expect(blobFetches, 0);
      },
    );

    test(
      'a replayed older canvas is refused and the cached one stays',
      () async {
        final (owner, bob, spaceId) = await space();
        await publish(owner, spaceId, spaceId, 'v1');
        final v1 = server.spaces[spaceId]!.blobs['$spaceId/canvas']!;
        await publish(owner, spaceId, spaceId, 'v2');
        final r = reader(bob);
        expect((await r.refresh(spaceId, spaceId)).canvas!.text, 'v2');
        server.spaces[spaceId]!.blobs['$spaceId/canvas'] = v1;
        final result = await r.read(
          spaceId: spaceId,
          scopeId: spaceId,
          settings: const SpaceSettings(),
        );
        expect(result.status, CanvasReadStatus.refused);
        expect(result.error, SpaceBlobError.rollback);
        expect(result.canvas!.text, 'v2');
      },
    );

    test('a bad signature and a role that may not write are refused; '
        'canvasEdit=members accepts the member', () async {
      final (owner, bob, spaceId) = await space();
      final forger = await client();
      await publish(owner, spaceId, spaceId, 'forged', signer: forger);
      final r = reader(bob);
      final forged = await r.refresh(spaceId, spaceId);
      expect(forged.status, CanvasReadStatus.refused);
      expect(forged.error, SpaceBlobError.badSignature);
      expect(forged.canvas, isNull);

      // Correctly signed, but the server recorded a plain member.
      server.spaces[spaceId]!.blobs.remove('$spaceId/canvas');
      await publish(owner, spaceId, spaceId, 'by a member');
      server.spaces[spaceId]!.blobs['$spaceId/canvas']!.authorRole = 'member';
      final refused = await r.refresh(spaceId, spaceId);
      expect(refused.error, SpaceBlobError.roleNotAllowed);
      server.spaces[spaceId]!.canvasEdit = 'members';
      final accepted = await r.refresh(spaceId, spaceId);
      expect(accepted.status, CanvasReadStatus.fresh);
      expect(accepted.canvas!.text, 'by a member');
    });

    test('AC-F4: under canvasEdit=admins a channel manager is an admin of '
        'its channel: its re-seal and its edit of the channel canvas are '
        'accepted, the space canvas is not', () async {
      final (owner, bob, spaceId) = await space();
      final groupId = await bob.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [owner.id],
      );
      // The creator holds the channel key as soon as the create returns;
      // the picked members' copies go out behind it (one-request create,
      // 1.9.0), so the test waits for that tail before the member reads.
      expect(await bob.svc.keys.current(groupId), isNotNull);
      await bob.svc.settled();
      await owner.deliver();
      await publish(
        owner,
        spaceId,
        groupId,
        'channel goal',
        keyKind: SpaceKeyKind.private,
      );
      final r = reader(owner);
      expect((await r.refresh(spaceId, groupId)).canvas!.text, 'channel goal');

      // Bob (plain member, channel manager) rotates: canvas re-sealed,
      // recorded as `manager`, under epoch 2.
      expect(
        await bob.svc.rotateKey(spaceId, scopeId: groupId),
        RotationResult.committed,
      );
      expect(
        server.spaces[spaceId]!.blobs['$groupId/canvas']!.authorRole,
        'manager',
      );
      await owner.deliver();
      final resealed = await r.refresh(spaceId, groupId);
      expect(resealed.status, CanvasReadStatus.fresh);
      expect(resealed.canvas!.keyEpoch, 2);
      expect(resealed.canvas!.text, 'channel goal');

      // The same manager EDITING at the same epoch: its own right now, no
      // longer an exception for re-seals only.
      final blob = server.spaces[spaceId]!.blobs['$groupId/canvas']!;
      final key = (await bob.svc.keys.current(groupId))!;
      blob
        ..ciphertext = await sealSpaceBlob(
          scopeKey: key.key,
          aad: SpaceBlobAad(
            spaceId: spaceId,
            scopeId: groupId,
            kind: 'canvas',
            keyKind: 'p',
            keyEpoch: 2,
            version: blob.version + 1,
          ),
          content: CanvasContent(
            text: 'manager edit',
            editedAt: 1,
            editor: bob.id,
          ).toJson(),
          authorDeviceId: bob.id,
          signingKey: await bob.device.keys.getSigningKeyPair(),
        )
        ..version = blob.version + 1;
      final edit = await r.refresh(spaceId, groupId);
      expect(edit.status, CanvasReadStatus.fresh);
      expect(edit.canvas!.text, 'manager edit');

      // A plain member of the channel is still refused.
      blob.authorRole = 'member';
      blob.version++;
      blob.ciphertext = await sealSpaceBlob(
        scopeKey: key.key,
        aad: SpaceBlobAad(
          spaceId: spaceId,
          scopeId: groupId,
          kind: 'canvas',
          keyKind: 'p',
          keyEpoch: 2,
          version: blob.version,
        ),
        content: CanvasContent(
          text: 'member edit',
          editedAt: 2,
          editor: bob.id,
        ).toJson(),
        authorDeviceId: bob.id,
        signingKey: await bob.device.keys.getSigningKeyPair(),
      );
      final byMember = await r.refresh(spaceId, groupId);
      expect(byMember.error, SpaceBlobError.roleNotAllowed);
      expect(byMember.canvas!.text, 'manager edit');

      // The SPACE canvas has no manager: that role is refused there.
      await publish(owner, spaceId, spaceId, 'space notes');
      expect((await r.refresh(spaceId, spaceId)).canvas!.text, 'space notes');
      await publish(owner, spaceId, spaceId, 'not by an admin');
      server.spaces[spaceId]!.blobs['$spaceId/canvas']!.authorRole = 'manager';
      final spaceCanvas = await r.refresh(spaceId, spaceId);
      expect(spaceCanvas.error, SpaceBlobError.roleNotAllowed);
      expect(spaceCanvas.canvas!.text, 'space notes');
    });

    test('a missing key reports missingKey and asks for it', () async {
      final (owner, _, spaceId) = await space();
      await publish(owner, spaceId, spaceId, 'secret notes');
      final late = await client();
      await owner.svc.addMember(spaceId, late.id);
      net.queue.clear();
      final asked = <String>[];
      final result = await reader(
        late,
        cache: MemoryCanvasCache(),
        onMissingKey: asked.add,
      ).refresh(spaceId, spaceId);
      expect(result.status, CanvasReadStatus.missingKey);
      expect(asked, [spaceId]);
    });

    test(
      'the drift cache keeps the newest 10 versions and the draft',
      () async {
        final c = await client();
        final cache = DriftCanvasCache(c.device.db);
        const spaceId = '00000000-0000-4000-8000-000000000001';
        await c.device.db
            .into(c.device.db.canvases)
            .insert(
              CanvasesCompanion.insert(
                scopeId: spaceId,
                spaceId: spaceId,
                draftText: const Value('my draft'),
              ),
            );
        for (var v = 1; v <= 12; v++) {
          await cache.put(
            CanvasSnapshot(
              spaceId: spaceId,
              scopeId: spaceId,
              version: v,
              keyEpoch: 1,
              content: CanvasContent(text: 'v$v', editedAt: v, editor: spaceId),
              authorDeviceId: spaceId,
            ),
          );
        }
        expect((await cache.get(spaceId))!.text, 'v12');
        final versions = await c.device.db
            .select(c.device.db.canvasVersions)
            .get();
        expect(versions.map((v) => v.version).toSet(), {
          for (var v = 3; v <= 12; v++) v,
        });
        final row = await c.device.db.select(c.device.db.canvases).getSingle();
        expect(row.draftText, 'my draft');
        await cache.remove(spaceId);
        expect(await cache.get(spaceId), isNull);
      },
    );
  });

  group('SignerResolver', () {
    SignerResolver resolver(TestClient c) => SignerResolver(
      api: server.api(c.id),
      identities: DriftProtocolStore(c.device.db),
      selfDeviceId: c.id,
      selfSigningKey: () async => const [],
    );

    test('trust on first use pins the bundle; a later swapped bundle is '
        'ignored', () async {
      final me = await client();
      final peer = await client();
      final r = resolver(me);
      final first = await r.resolve(peer.id);
      expect(first.signingKey, hasLength(32));
      expect(
        await DriftProtocolStore(me.device.db).pinnedIdentity(peer.id),
        isNotNull,
      );

      final other = await client();
      server.devices[peer.id]!.bundle = server.devices[other.id]!.bundle;
      // The pin answers; the server cannot swap the key afterwards.
      final swapped = await resolver(me).resolve(peer.id);
      expect(swapped.signingKey, first.signingKey);
    });

    test('the grant key wins and conflicts with a different pin', () async {
      final me = await client();
      final peer = await client();
      final r = resolver(me);
      final grantKey = Uint8List(32)..[0] = 7;
      r.pinGrant(peer.id, grantKey);
      expect((await r.resolve(peer.id)).signingKey, grantKey);
      // Once a real pin exists, a different grant key is refused.
      await DriftProtocolStore(me.device.db).pinIdentity(
        peer.id,
        '${base64Encode(Uint8List(32))}|${base64Encode(Uint8List(32))}',
      );
      expect((await r.resolve(peer.id)).error, SpaceBlobError.signerMismatch);
    });

    test('a deleted device is an unknown author; a broken bundle is a '
        'mismatch', () async {
      final me = await client();
      final gone = await client();
      final broken = await client();
      server.devices[gone.id]!.bundle = null;
      expect(
        (await resolver(me).resolve(gone.id)).error,
        SpaceBlobError.unknownAuthor,
      );
      server.devices[broken.id]!.bundle = {
        ...server.devices[broken.id]!.bundle!,
        'signature': base64Encode(Uint8List(64)),
      };
      expect(
        (await resolver(me).resolve(broken.id)).error,
        SpaceBlobError.signerMismatch,
      );
    });

    test('a companion author is resolved through the primary\'s signed '
        'device list', () async {
      final me = await client();
      final primary = await client();
      final companion = await client(primary: primary.id);
      final companionSigning = await companion.device.keys.getSigningKeyPair();
      final companionPub = base64Encode(
        (await companionSigning.extractPublicKey()).bytes,
      );
      final signed = await signDeviceList(
        primarySigningKey: await primary.device.keys.getSigningKeyPair(),
        list: DeviceList(
          primaryDeviceId: primary.id,
          version: 1,
          devices: [
            DeviceListEntry(
              deviceId: companion.id,
              identityKey: await companion.device.keys.getPublicIdentityKey(),
              signingKey: companionPub,
              consentSig: await signDeviceLinkConsent(
                companionSigningKey: companionSigning,
                primaryDeviceId: primary.id,
                companionDeviceId: companion.id,
              ),
            ),
          ],
        ),
      );
      server.deviceLists[companion.id] = {
        'primaryDeviceId': primary.id,
        'payload': signed.payload,
        'signature': signed.signature,
      };
      final found = await resolver(me).resolve(companion.id);
      expect(base64Encode(found.signingKey!), companionPub);

      // A list signed by somebody else is refused.
      final stranger = await client();
      final bad = await signDeviceList(
        primarySigningKey: await stranger.device.keys.getSigningKeyPair(),
        list: DeviceList(primaryDeviceId: primary.id, version: 1, devices: []),
      );
      final other = await client(primary: primary.id);
      server.deviceLists[other.id] = {
        'primaryDeviceId': primary.id,
        'payload': bad.payload,
        'signature': bad.signature,
      };
      expect(
        (await resolver(me).resolve(other.id)).error,
        SpaceBlobError.signerMismatch,
      );
    });
  });

  test(
    'the key ring derives open channel keys and never uses staged keys',
    () async {
      final ring = SpaceKeyRing(MemorySpaceKeyStore());
      const spaceId = '00000000-0000-4000-8000-000000000001';
      const groupId = '00000000-0000-4000-8000-000000000002';
      final key = newSpaceKey();
      final row = StoredSpaceKey(
        scopeId: spaceId,
        epoch: 1,
        key: key,
        commitment: computeSpaceKeyCommitment(
          scopeKey: key,
          spaceId: spaceId,
          scopeId: spaceId,
          epoch: 1,
        ),
        status: SpaceKeyStatus.staged,
        receivedAt: DateTime.now().toUtc(),
      );
      await ring.stage(row);
      expect(
        await ring.slotKey(
          spaceId: spaceId,
          scopeId: spaceId,
          keyKind: 's',
          keyEpoch: 1,
        ),
        isNull,
      );
      await ring.promote(row);
      expect(
        await ring.slotKey(
          spaceId: spaceId,
          scopeId: groupId,
          keyKind: 'o',
          keyEpoch: 1,
        ),
        await deriveOpenChannelKey(spaceKey: key, groupId: groupId),
      );
      // At most 4 staged keys per scope.
      for (var e = 2; e <= 7; e++) {
        final k = newSpaceKey();
        await ring.stage(
          StoredSpaceKey(
            scopeId: spaceId,
            epoch: e,
            key: k,
            commitment: Uint8List(32)..[0] = e,
            status: SpaceKeyStatus.staged,
            receivedAt: DateTime.utc(2026, 12, 9, 10, e),
          ),
        );
      }
      final staged = (await ring.store.keysOf(spaceId))
          .where((k) => k.status == SpaceKeyStatus.staged)
          .map((k) => k.epoch)
          .toSet();
      expect(staged, {4, 5, 6, 7});
    },
  );
}
