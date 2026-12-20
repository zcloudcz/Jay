import 'dart:convert';

import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:test/test.dart';

import '../helpers/test_device.dart';

const me = '10000000-0000-4000-8000-000000000001';
const bob = '20000000-0000-4000-8000-000000000002';
const bobWeb = '20000000-0000-4000-8000-000000000003';
const rogue = '90000000-0000-4000-8000-000000000009';
const mallory = '80000000-0000-4000-8000-000000000008';
const carol = '30000000-0000-4000-8000-000000000004';

class ListApi extends ApiClient {
  ListApi() : super(baseUrl: 'http://unused');
  final served = <String, Map<String, dynamic>>{};

  /// `?own=true`: the list a device signed itself. [oldServer] ignores the
  /// parameter, like a server before 1.5.0.
  final ownServed = <String, Map<String, dynamic>>{};
  bool oldServer = false;
  @override
  Future<Map<String, dynamic>?> getDeviceList(String deviceId) async =>
      served[deviceId];
  @override
  Future<Map<String, dynamic>?> getOwnSignedDeviceList(String deviceId) async =>
      oldServer ? served[deviceId] : ownServed[deviceId];
}

void main() {
  late TestDevice self;
  late TestDevice bobPhone;
  late TestDevice bobCompanion;
  late ListApi api;
  late DeviceDirectory directory;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    self = await TestDevice.create(me);
    bobPhone = await TestDevice.create(bob);
    bobCompanion = await TestDevice.create(bobWeb);
    api = ListApi();
    directory = DeviceDirectory(
      database: self.db,
      apiClient: api,
      selfDeviceId: me,
      selfSigningKey: () async =>
          (await self.keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: self.keys.getPublicIdentityKey,
    );
    await directory.load();
  });

  tearDown(() async {
    await self.close();
    await bobPhone.close();
    await bobCompanion.close();
  });

  /// Bob's list as the server would serve it, signed by [signer].
  Future<Map<String, dynamic>> bobList(
    int version,
    List<TestDevice> companions, {
    TestDevice? signer,
  }) async {
    final signed = await signDeviceList(
      primarySigningKey: await (signer ?? bobPhone).keys.getSigningKeyPair(),
      list: DeviceList(
        primaryDeviceId: bob,
        version: version,
        devices: [
          for (final c in companions)
            DeviceListEntry(
              deviceId: c.id,
              identityKey: await c.keys.getPublicIdentityKey(),
              signingKey: (await c.keys.getSignedIdentityBundle())['signingKey']!,
              consentSig: await signDeviceLinkConsent(
                companionSigningKey: await c.keys.getSigningKeyPair(),
                primaryDeviceId: bob,
                companionDeviceId: c.id,
              ),
            ),
        ],
      ),
    );
    return {
      'primaryDeviceId': bob,
      'version': version,
      'payload': signed.payload,
      'signature': signed.signature,
    };
  }

  /// A list signed by [signer] for [primaryId], naming [entries] (device id
  /// and the device whose keys and consent go into the entry).
  Future<Map<String, dynamic>> listBy(
    TestDevice signer,
    String primaryId,
    int version,
    List<(String, TestDevice)> entries,
  ) async {
    final signed = await signDeviceList(
      primarySigningKey: await signer.keys.getSigningKeyPair(),
      list: DeviceList(
        primaryDeviceId: primaryId,
        version: version,
        devices: [
          for (final (id, k) in entries)
            DeviceListEntry(
              deviceId: id,
              identityKey: await k.keys.getPublicIdentityKey(),
              signingKey: (await k.keys.getSignedIdentityBundle())['signingKey']!,
              consentSig: await signDeviceLinkConsent(
                companionSigningKey: await k.keys.getSigningKeyPair(),
                primaryDeviceId: primaryId,
                companionDeviceId: id,
              ),
            ),
        ],
      ),
    );
    return {
      'primaryDeviceId': primaryId,
      'version': version,
      'payload': signed.payload,
      'signature': signed.signature,
    };
  }

  /// Pins [peer] (a device the test controls) the way a first message would.
  Future<void> Function(String) pinOf(TestDevice peer) =>
      (id) async => self.sessions.initiateSession(id, await peer.keyBundle());

  Matcher refusedWith(String reason) => throwsA(
    isA<DeviceListException>().having((e) => e.reason, 'reason', reason),
  );

  /// What a real client does before it can verify Bob's list: start a session
  /// with Bob's primary, which pins his identity and signing key.
  Future<void> pinBob(String primary) async {
    if (!await self.sessions.hasSession(primary)) {
      await self.sessions.initiateSession(primary, await bobPhone.keyBundle());
    }
  }

  test('a verified list maps companions to the identity', () async {
    api.served[bob] = await bobList(1, [bobCompanion]);
    final change = await directory.refresh(bob, ensurePinned: pinBob);
    expect(change!.added, {bobWeb});
    expect(await directory.identityOf(bobWeb), bob);
    expect(await directory.devicesOf(bob), [bob, bobWeb]);
    expect(await directory.fanoutTargets([bob]), unorderedEquals([bob, bobWeb]));
  });

  test('a device the server injects without a valid signature is ignored', () async {
    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    // The "server" now serves a list signed by somebody else that adds a device.
    final attacker = await TestDevice.create(rogue);
    addTearDown(attacker.close);
    api.served[bob] = await bobList(2, [bobCompanion, attacker], signer: attacker);
    await expectLater(
      directory.refresh(bob, ensurePinned: pinBob),
      throwsA(isA<DeviceListException>()),
    );
    expect(await directory.devicesOf(bob), [bob, bobWeb]);
  });

  test('a replayed older list cannot bring a removed device back', () async {
    final v1 = await bobList(1, [bobCompanion]);
    api.served[bob] = v1;
    await directory.refresh(bob, ensurePinned: pinBob);
    api.served[bob] = await bobList(2, []);
    final change = await directory.refresh(bob, ensurePinned: pinBob);
    expect(change!.removed, {bobWeb});
    api.served[bob] = v1;
    await expectLater(
      directory.refresh(bob, ensurePinned: pinBob),
      throwsA(isA<DeviceListException>()),
    );
    expect(await directory.devicesOf(bob), [bob]);
  });

  test('no list, or the same list again, changes nothing', () async {
    expect(await directory.refresh(bob, ensurePinned: pinBob), isNull);
    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    expect(await directory.refresh(bob, ensurePinned: pinBob), isNull);
    // "The list is gone" from the server must not erase what was verified.
    api.served.remove(bob);
    expect(await directory.refresh(bob, ensurePinned: pinBob), isNull);
    expect(await directory.devicesOf(bob), [bob, bobWeb]);
  });

  test('inbound routing: peer companion, own device, unrelated device', () async {
    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);

    final fromBobWeb = await directory.routeInbound(senderDeviceId: bobWeb);
    expect(fromBobWeb.conversationId, bob);
    expect(fromBobWeb.senderIdentityId, bob);
    expect(fromBobWeb.own, isFalse);

    final stranger = await directory.routeInbound(senderDeviceId: rogue);
    expect(stranger.conversationId, rogue);

    final group = await directory.routeInbound(senderDeviceId: bobWeb, groupId: 'g1');
    expect(group.conversationId, 'g1');
    expect(group.senderIdentityId, bob);
  });

  test('a copy from our own device goes to the conversation named in `to`', () async {
    // This device becomes a companion of `bob`'s identity for the test:
    // simplest way to have a sibling without a third key set.
    await self.db.into(self.db.knownDeviceListMembers).insert(
      KnownDeviceListMembersCompanion.insert(deviceId: me, primaryDeviceId: bob),
    );
    await directory.load();
    expect(directory.selfIdentityId, bob);
    expect(directory.isCompanion, isTrue);

    final copy = await directory.routeInbound(senderDeviceId: bob, to: 'carol');
    expect(copy.own, isTrue);
    expect(copy.conversationId, 'carol');
    expect(
      directory.routeInbound(senderDeviceId: bob),
      throwsA(isA<DeviceListException>()),
    );
  });

  test('a companion whose pinned keys differ from the signed entry is refused', () async {
    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    // Nothing pinned: fail closed. Consent only proves the key written in the
    // entry agreed; the pinned keys are what tie the entry to the real device.
    await expectLater(
      directory.assertListedKeys(bobWeb),
      throwsA(isA<DeviceListException>()),
    );
    await self.db.into(self.db.backupState).insert(
      BackupStateCompanion.insert(key: 'peer_identity:$bobWeb', value: 'x|y'),
    );
    expect(
      directory.assertListedKeys(bobWeb),
      throwsA(isA<DeviceListException>()),
    );
  });

  group('hostile lists', () {
    late TestDevice mal;
    setUp(() async => mal = await TestDevice.create(mallory));
    tearDown(() => mal.close());

    test('a list naming us with keys that are not ours is refused', () async {
      api.served[bob] = await listBy(mal, mallory, 1, [(me, mal)]);
      await expectLater(
        directory.refresh(bob, ensurePinned: pinOf(mal)),
        refusedWith('self_not_consented'),
      );
      expect(directory.selfIdentityId, me);
      expect(await directory.fanoutTargets([carol]), [carol]);
    });

    test('a validly signed list that does not concern the asked device', () async {
      api.served[bob] = await listBy(mal, mallory, 1, [(carol, bobCompanion)]);
      await expectLater(
        directory.refresh(bob, ensurePinned: pinOf(mal)),
        refusedWith('unrelated_list'),
      );
      expect(await directory.devicesOf(mallory), [mallory]);
    });

    test('a list cannot claim a device whose keys we already pinned', () async {
      // Bob wrote first: his real keys are pinned, no list or contact exists.
      await pinBob(bob);
      api.served[bob] = await listBy(mal, mallory, 1, [(bob, mal)]);
      await expectLater(
        directory.refresh(bob, ensurePinned: pinOf(mal)),
        refusedWith('listed_keys_mismatch'),
      );
      expect(await directory.identityOf(bob), bob);
      expect(await directory.devicesOf(mallory), [mallory]);

      // The refusal wrote nothing, so Bob's real list still goes through.
      api.served[bob] = await bobList(1, [bobCompanion]);
      await directory.refresh(bob, ensurePinned: pinBob);
      expect(await directory.identityOf(bobWeb), bob);
    });

    test('another identity cannot take over a device already mapped', () async {
      api.served[bob] = await bobList(1, [bobCompanion]);
      await directory.refresh(bob, ensurePinned: pinBob);
      // refresh(bobWeb) is resolved to bob's identity, so the hostile list is
      // what the server serves for bob.
      api.served[bob] = await listBy(mal, mallory, 1, [(bobWeb, bobCompanion)]);
      await expectLater(
        directory.refresh(bobWeb, ensurePinned: pinOf(mal)),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(await directory.identityOf(bobWeb), bob);
      expect(await directory.devicesOf(mallory), [mallory]);
    });

    test('a known primary or contact cannot be listed as a companion', () async {
      api.served[bob] = await bobList(1, [bobCompanion]);
      await directory.refresh(bob, ensurePinned: pinBob);
      api.served[bob] = await listBy(mal, mallory, 1, [(bob, bobPhone)]);
      await expectLater(
        directory.refresh(bob, ensurePinned: pinOf(mal)),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(await directory.identityOf(bob), bob);

      // A contact without a stored list is a known primary too.
      await self.db.into(self.db.contacts).insert(
        ContactsCompanion.insert(
          deviceId: carol,
          userHandle: 'CT-AAAA-BBBB',
          identityKey: Uint8List(32),
          addedAt: DateTime.now(),
        ),
      );
      api.served[carol] = await listBy(mal, mallory, 1, [(carol, bobCompanion)]);
      await expectLater(
        directory.refresh(carol, ensurePinned: pinOf(mal)),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(await directory.identityOf(carol), carol);
    });

    test('review 10: a contact we pinned moves to the identity it consented '
        'to', () async {
      final carolDevice = await TestDevice.create(carol);
      addTearDown(carolDevice.close);
      await self.db.into(self.db.contacts).insert(
        ContactsCompanion.insert(
          deviceId: carol,
          userHandle: 'CT-AAAA-BBBB',
          identityKey: base64Decode(
            await carolDevice.keys.getPublicIdentityKey(),
          ),
          addedAt: DateTime.now(),
        ),
      );
      // Carol was used on her own, then linked to Bob. The server answers
      // "the list of carol" with Bob's list.
      api.served[carol] = await listBy(bobPhone, bob, 1, [(carol, carolDevice)]);

      // Pinned by a session (a group message to her): the entry carries
      // exactly those keys and her consent to Bob.
      await self.sessions.initiateSession(carol, await carolDevice.keyBundle());
      final change = await directory.refresh(carol, ensurePinned: pinBob);
      expect(change!.identityId, bob);
      expect(change.added, {carol});
      expect(await directory.identityOf(carol), bob);
      expect((await directory.devicesOf(bob)).toSet(), {bob, carol});
    });

    // Review 14 of 1.5.0: a device is emptied before it is linked, its
    // sessions are gone, ours are not.
    group('review 14: sessions with a device that moved', () {
      late TestDevice carolDevice;

      Future<void> talk(TestDevice a, TestDevice b) async {
        await a.sessions.initiateSession(b.id, await b.keyBundle());
        expect(
          await b.sessions.decryptMessage(
            a.id,
            await a.sessions.encryptMessage(b.id, 'hello'),
          ),
          'hello',
        );
        expect(
          await a.sessions.decryptMessage(
            b.id,
            await b.sessions.encryptMessage(a.id, 'hi'),
          ),
          'hi',
        );
      }

      Future<void> send(TestDevice from, TestDevice to, String text) async {
        if (!await from.sessions.hasSession(to.id)) {
          await from.sessions.initiateSession(to.id, await to.keyBundle());
        }
        expect(
          await to.sessions.decryptMessage(
            from.id,
            await from.sessions.encryptMessage(to.id, text),
          ),
          text,
        );
      }

      Future<void> empty(TestDevice device) =>
          device.db.delete(device.db.signalSessions).go();

      setUp(() async {
        carolDevice = await TestDevice.create(carol);
        addTearDown(carolDevice.close);
        await self.db.into(self.db.contacts).insert(
          ContactsCompanion.insert(
            deviceId: carol,
            userHandle: 'CT-AAAA-BBBB',
            identityKey: base64Decode(
              await carolDevice.keys.getPublicIdentityKey(),
            ),
            addedAt: DateTime.now(),
          ),
        );
        await talk(self, carolDevice);
      });

      test('a contact linked to another identity: the old session is not '
          'used again, a new handshake reaches the emptied device', () async {
        await empty(carolDevice);
        api.served[carol] = await listBy(bobPhone, bob, 1, [
          (carol, carolDevice),
        ]);
        await directory.refresh(carol, ensurePinned: pinBob);
        expect(await directory.identityOf(carol), bob);
        expect(await self.sessions.hasSession(carol), isFalse);
        await send(self, carolDevice, 'key');
        await send(carolDevice, self, 'thanks');
        await send(self, carolDevice, 'again');
      });

      test('the emptied device wrote first, before we read the list: its '
          'new session survives and both directions keep working', () async {
        await empty(carolDevice);
        await send(carolDevice, self, 'first');
        api.served[carol] = await listBy(bobPhone, bob, 1, [
          (carol, carolDevice),
        ]);
        await directory.refresh(carol, ensurePinned: pinBob);
        await send(carolDevice, self, 'second');
        await send(self, carolDevice, 'key');
        await send(carolDevice, self, 'third');
        await send(self, carolDevice, 'again');
      });

      test('a device that kept its sessions (linked again without being '
          'emptied) is reached too', () async {
        api.served[carol] = await listBy(bobPhone, bob, 1, [
          (carol, carolDevice),
        ]);
        await directory.refresh(carol, ensurePinned: pinBob);
        await send(self, carolDevice, 'key');
        await send(carolDevice, self, 'on the old or the new one');
        await send(self, carolDevice, 'again');
      });

      test('a device that enters OUR identity, contact or not', () async {
        await self.db.delete(self.db.contacts).go();
        await empty(carolDevice);
        api.served[me] = await listBy(self, me, 1, [(carol, carolDevice)]);
        await directory.refresh(me, ensurePinned: (_) async {});
        expect(await self.sessions.hasSession(carol), isFalse);
        await send(self, carolDevice, 'identity key');
      });

      // Review 16 of 1.5.0: a session needs no contact row. Nothing tells
      // this one from the session of a former group peer, so it is renewed
      // too (one handshake) and both directions keep working.
      test('a companion whose list is stored only after its first message '
          'is reached on a new session', () async {
        await send(bobCompanion, self, 'first');
        await send(self, bobCompanion, 'reply');
        api.served[bobWeb] = await bobList(1, [bobCompanion]);
        await directory.refresh(bobWeb, ensurePinned: pinBob);
        expect(await directory.identityOf(bobWeb), bob);
        await send(bobCompanion, self, 'second');
        await send(self, bobCompanion, 'reply');
        await send(bobCompanion, self, 'third');
      });

      test('review 16: a former group peer (no contact row, no stored list) '
          'stops using the session with a device that was emptied and '
          'linked', () async {
        await self.db.delete(self.db.contacts).go();
        await empty(carolDevice);
        api.served[carol] = await listBy(bobPhone, bob, 1, [
          (carol, carolDevice),
        ]);
        await directory.refresh(carol, ensurePinned: pinBob);
        expect(await directory.identityOf(carol), bob);
        expect(await self.sessions.hasSession(carol), isFalse);
        // What the group fan-out does next: a handshake, and the emptied
        // device reads the copy.
        await send(self, carolDevice, 'group copy');
        await send(carolDevice, self, 'answer');
        await send(self, carolDevice, 'again');
      });
    });

    // Review 14 of 1.5.0 (P2): a primary we know WITH companions removed
    // them and was linked; the ordinary request now answers with the new
    // identity's list.
    test('review 14: a former primary moves once the final empty list it '
        'signed is fetched and verified; anything else leaves it', () async {
      final carolDevice = await TestDevice.create(carol);
      final carolWeb = await TestDevice.create(rogue);
      addTearDown(carolDevice.close);
      addTearDown(carolWeb.close);
      await self.sessions.initiateSession(carol, await carolDevice.keyBundle());
      api.served[carol] = await listBy(carolDevice, carol, 1, [
        (rogue, carolWeb),
      ]);
      await directory.refresh(carol, ensurePinned: (_) async {});
      expect(await directory.identityOf(rogue), carol);

      api.served[carol] = await listBy(bobPhone, bob, 1, [(carol, carolDevice)]);
      Future<void> refused() async {
        await expectLater(
          directory.refresh(carol, ensurePinned: pinBob),
          refusedWith('device_claimed_by_other_identity'),
        );
        expect(await directory.identityOf(carol), carol);
        expect(await directory.identityOf(rogue), carol);
      }

      // Nothing served; a server before 1.5.0 (answers with Bob's list).
      await refused();
      api.oldServer = true;
      await refused();
      api.oldServer = false;
      // Still with a companion; not signed by Carol; not newer.
      api.ownServed[carol] = await listBy(carolDevice, carol, 2, [
        (rogue, carolWeb),
      ]);
      await refused();
      api.ownServed[carol] = await listBy(mal, carol, 2, []);
      await refused();
      api.ownServed[carol] = await listBy(carolDevice, carol, 1, []);
      await refused();

      final changes = <DeviceListChange>[];
      final sub = directory.changes.listen(changes.add);
      addTearDown(sub.cancel);
      api.ownServed[carol] = await listBy(carolDevice, carol, 2, []);
      final change = await directory.refresh(carol, ensurePinned: pinBob);
      expect(change!.identityId, bob);
      expect(await directory.identityOf(carol), bob);
      expect(await directory.identityOf(rogue), rogue);
      await pumpEventQueue();
      expect(changes.first.identityId, carol);
      expect(changes.first.removed, {rogue});
    });

    // Review 16 of 1.5.0 (P1): we hold Bob's old list with his web device;
    // Bob removed it and it was linked to US. Nobody refreshed Bob's list.
    test('review 16: a device still attributed to another identity moves '
        'once that identity\'s current list is read without it; the '
        'refusal stays while it cannot be', () async {
      api.served[bob] = await bobList(1, [bobCompanion]);
      await directory.refresh(bob, ensurePinned: pinBob);
      expect(await directory.identityOf(bobWeb), bob);
      await self.sessions.initiateSession(
        bobWeb,
        await bobCompanion.keyBundle(),
      );

      api.served[me] = await listBy(self, me, 1, [(bobWeb, bobCompanion)]);
      Future<void> refused() async {
        await expectLater(
          directory.refresh(me, ensurePinned: pinBob),
          refusedWith('device_claimed_by_other_identity'),
        );
        expect(await directory.identityOf(bobWeb), bob);
        expect(await directory.devicesOf(me), [me]);
      }

      // Bob's list still names it; a newer one too; one he did not sign.
      await refused();
      api.served[bob] = await bobList(2, [bobCompanion]);
      await refused();
      api.served[bob] = await bobList(3, [], signer: mal);
      await refused();
      api.served.remove(bob);
      await refused();

      final changes = <DeviceListChange>[];
      final sub = directory.changes.listen(changes.add);
      addTearDown(sub.cancel);
      api.served[bob] = await bobList(3, []);
      final change = await directory.refresh(me, ensurePinned: pinBob);
      expect(change!.identityId, me);
      expect(change.added, {bobWeb});
      expect(await directory.identityOf(bobWeb), me);
      expect(await directory.devicesOf(bob), [bob]);
      // The session from its time with Bob is not the one the identity
      // signing key and the space keys leave on.
      expect(await self.sessions.hasSession(bobWeb), isFalse);
      await pumpEventQueue();
      expect(changes.first.identityId, bob);
      expect(changes.first.removed, {bobWeb});
    });

    // Review 15 of 1.5.0 (P1): THIS device is the companion that missed
    // its removal, and its former primary has joined another identity.
    test('review 15: a companion removed while offline, whose primary then '
        'joined another identity, still applies its removal', () async {
      final carolDevice = await TestDevice.create(carol);
      addTearDown(carolDevice.close);
      Future<void> pin(String id) async {
        if (id == bob) return pinBob(id);
        if (!await self.sessions.hasSession(id)) {
          await self.sessions.initiateSession(id, await carolDevice.keyBundle());
        }
      }

      api.served[me] = await bobList(1, [self]);
      await directory.refresh(me, ensurePinned: pin);
      expect(directory.selfIdentityId, bob);

      // Bob removed us (version 2, empty) and was linked to Carol. The
      // server answers "the list of Bob" with Carol's list from now on.
      final carolList = await listBy(carolDevice, carol, 1, [(bob, bobPhone)]);
      api.served.remove(me);
      api.served[bob] = carolList;
      api.served[carol] = carolList;

      Future<void> stillLinked(Future<Object?> refresh, String reason) async {
        await expectLater(refresh, refusedWith(reason));
        expect(directory.selfIdentityId, bob);
      }

      // Nothing served; a server before 1.5.0; a list Bob did not sign; a
      // list that is not newer: we stay a companion, as before.
      await stillLinked(
        directory.refresh(me, ensurePinned: pin),
        'unrelated_list',
      );
      api.oldServer = true;
      await stillLinked(
        directory.refresh(me, ensurePinned: pin),
        'unrelated_list',
      );
      api.oldServer = false;
      api.ownServed[bob] = await listBy(mal, bob, 2, []);
      await stillLinked(
        directory.refresh(me, ensurePinned: pin),
        'unrelated_list',
      );
      api.ownServed[bob] = await bobList(1, [self]);
      await stillLinked(
        directory.refreshOwnDevices(ensurePinned: pin),
        'unrelated_list',
      );
      // The other way in: Carol's list is refreshed for its own sake.
      await stillLinked(
        directory.refresh(carol, ensurePinned: pin),
        'device_claimed_by_other_identity',
      );

      final changes = <DeviceListChange>[];
      final sub = directory.changes.listen(changes.add);
      addTearDown(sub.cancel);
      api.ownServed[bob] = await bobList(2, []);
      final change = await directory.refresh(me, ensurePinned: pin);
      // What DeviceService wipes on.
      expect(change!.identityId, bob);
      expect(change.removed, {me});
      expect(directory.isCompanion, isFalse);
      await pumpEventQueue();
      expect(changes.single.removed, {me});
      // Bob himself moves by the ordinary rule afterwards.
      await directory.refresh(bob, ensurePinned: pin);
      expect(await directory.identityOf(bob), carol);
    });

    test('review 15: the same removal is applied when the new identity\'s '
        'list is what gets refreshed', () async {
      final carolDevice = await TestDevice.create(carol);
      addTearDown(carolDevice.close);
      Future<void> pin(String id) async {
        if (id == bob) return pinBob(id);
        if (!await self.sessions.hasSession(id)) {
          await self.sessions.initiateSession(id, await carolDevice.keyBundle());
        }
      }

      api.served[me] = await bobList(1, [self]);
      await directory.refresh(me, ensurePinned: pin);
      api.served.remove(me);
      api.served[carol] = await listBy(carolDevice, carol, 1, [
        (bob, bobPhone),
      ]);
      api.ownServed[bob] = await bobList(2, []);
      final changes = <DeviceListChange>[];
      final sub = directory.changes.listen(changes.add);
      addTearDown(sub.cancel);
      await directory.refresh(carol, ensurePinned: pin);
      expect(directory.isCompanion, isFalse);
      expect(await directory.identityOf(bob), carol);
      await pumpEventQueue();
      expect(changes.first.identityId, bob);
      expect(changes.first.removed, {me});
    });

    // Review 11 of 1.5.0: a saved contact has no pin until the first
    // handshake. The refresh takes it through the session start.
    test('review 11: a saved, never messaged contact is pinned by the '
        'refresh and moves; it stays where it is when the session cannot '
        'start or the served keys are not the listed ones', () async {
      final carolDevice = await TestDevice.create(carol);
      addTearDown(carolDevice.close);
      await self.db.into(self.db.contacts).insert(
        ContactsCompanion.insert(
          deviceId: carol,
          userHandle: 'CT-AAAA-BBBB',
          // What adding a contact stores before the first handshake.
          identityKey: Uint8List(0),
          addedAt: DateTime.now(),
        ),
      );
      api.served[carol] = await listBy(bobPhone, bob, 1, [(carol, carolDevice)]);
      final asked = <String>[];
      Future<void> Function(String) pins(TestDevice carolKeys, {bool fail = false}) =>
          (id) async {
            asked.add(id);
            if (id == bob) return pinBob(id);
            if (fail) throw StateError('no key bundle');
            await self.sessions.initiateSession(id, await carolKeys.keyBundle());
          };

      // The session cannot start (no bundle, offline): refused, as before.
      await expectLater(
        directory.refresh(carol, ensurePinned: pins(carolDevice, fail: true)),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(asked, contains(carol));
      expect(await directory.identityOf(carol), carol);

      // The normal session start pins her real keys: the entry matches.
      final change = await directory.refresh(
        carol,
        ensurePinned: pins(carolDevice),
      );
      expect(change!.identityId, bob);
      expect(await directory.identityOf(carol), bob);
      expect((await directory.devicesOf(bob)).toSet(), {bob, carol});
    });

    test('review 11: a never messaged contact whose served keys are not the '
        'listed ones is not moved', () async {
      await self.db.into(self.db.contacts).insert(
        ContactsCompanion.insert(
          deviceId: carol,
          userHandle: 'CT-AAAA-BBBB',
          identityKey: Uint8List(0),
          addedAt: DateTime.now(),
        ),
      );
      // Mallory lists carol's id with keys of her own; the server serves
      // carol's real bundle (here: bobCompanion's keys stand for them).
      await pinOf(mal)(mallory);
      api.served[carol] = await listBy(mal, mallory, 1, [(carol, mal)]);
      await expectLater(
        directory.refresh(
          carol,
          ensurePinned: (id) async {
            if (id == carol) {
              await self.sessions.initiateSession(
                id,
                await bobCompanion.keyBundle(),
              );
            }
          },
        ),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(await directory.identityOf(carol), carol);
    });

    test('review 10: a pinned contact is not moved by a list that names it '
        'with other keys, nor while it has companions of its own', () async {
      // Bob is pinned and a contact; Mallory lists his id with her keys.
      await pinBob(bob);
      await self.db.into(self.db.contacts).insert(
        ContactsCompanion.insert(
          deviceId: bob,
          userHandle: 'CT-AAAA-CCCC',
          identityKey: Uint8List(32),
          addedAt: DateTime.now(),
        ),
      );
      api.served[bob] = await listBy(mal, mallory, 1, [(bob, mal)]);
      await expectLater(
        directory.refresh(bob, ensurePinned: pinOf(mal)),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(await directory.identityOf(bob), bob);

      // With his real keys and consent, but his own stored list still
      // has a companion: refused, the companion would be left behind.
      api.served[bob] = await bobList(1, [bobCompanion]);
      await directory.refresh(bob, ensurePinned: pinBob);
      api.served[bob] = await listBy(mal, mallory, 1, [(bob, bobPhone)]);
      await expectLater(
        directory.refresh(bob, ensurePinned: pinOf(mal)),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(await directory.identityOf(bob), bob);
      expect(await directory.identityOf(bobWeb), bob);
    });
  });

  test('Bob legitimately links this device: accepted', () async {
    api.served[me] = await listBy(bobPhone, bob, 1, [(me, self)]);
    final change = await directory.refresh(me, ensurePinned: pinBob);
    expect(change!.added, {me});
    expect(directory.selfIdentityId, bob);
    expect(directory.isCompanion, isTrue);
  });

  // 1.6.0, V2a: a device that once had companions keeps its own (now
  // empty) signed list as the rollback floor. That list made the claim
  // check ask for a pinned session of the device with ITSELF.
  group('a former primary becomes a companion', () {
    Future<void> hadCompanion({required bool removed}) async {
      api.served[me] = await listBy(self, me, 1, [(bobWeb, bobCompanion)]);
      await directory.refresh(me, ensurePinned: (_) async {});
      if (removed) {
        api.served[me] = await listBy(self, me, 2, []);
        await directory.refresh(me, ensurePinned: (_) async {});
      }
      expect(await directory.devicesOf(me), removed ? [me] : [me, bobWeb]);
    }

    test('with its stored own list empty: the list of the identity it '
        'consented to is applied, and it survives a reload', () async {
      await hadCompanion(removed: true);
      api.served[me] = await listBy(bobPhone, bob, 1, [(me, self)]);
      final change = await directory.refresh(me, ensurePinned: pinBob);
      expect(change!.added, {me});
      expect(directory.selfIdentityId, bob);
      expect(directory.isCompanion, isTrue);
      await directory.load();
      expect(directory.isCompanion, isTrue);
      expect(await directory.identityOf(me), bob);
    });

    test('still refused while its own list has a companion', () async {
      await hadCompanion(removed: false);
      api.served[me] = await listBy(bobPhone, bob, 1, [(me, self)]);
      await expectLater(
        directory.refresh(me, ensurePinned: pinBob),
        refusedWith('device_claimed_by_other_identity'),
      );
      expect(directory.isCompanion, isFalse);
    });

    test('still refused with keys that are not its own', () async {
      await hadCompanion(removed: true);
      api.served[me] = await listBy(bobPhone, bob, 1, [(me, bobCompanion)]);
      await expectLater(
        directory.refresh(me, ensurePinned: pinBob),
        refusedWith('self_not_consented'),
      );
      expect(directory.isCompanion, isFalse);
    });
  });

  test('concurrent refreshes end on the highest version', () async {
    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    final v2 = await bobList(2, [bobCompanion]);
    final v3 = await bobList(3, []);
    api.served[bob] = v2;
    final first = directory.refresh(bob, ensurePinned: pinBob);
    api.served[bob] = v3;
    final second = directory.refresh(bob, ensurePinned: pinBob);
    await Future.wait([first, second]);
    final stored = await self.db.select(self.db.knownDeviceLists).getSingle();
    expect(stored.version, 3);
    expect(await directory.devicesOf(bob), [bob]);
  });

  test('refreshing a removed companion by its own id detects the removal', () async {
    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    // The server finds bobWeb in no list any more: 404 for its own id.
    api.served[bob] = await bobList(2, []);
    api.served.remove(bobWeb);
    await directory.refresh(bobWeb, ensurePinned: pinBob);
    expect(await directory.identityOf(bobWeb), bobWeb);
    expect(await directory.devicesOf(bob), [bob]);
  });

  test('a removed companion refreshing itself stops being a companion', () async {
    api.served[me] = await listBy(bobPhone, bob, 1, [(me, self)]);
    await directory.refresh(me, ensurePinned: pinBob);
    expect(directory.isCompanion, isTrue);
    api.served.remove(me);
    api.served[bob] = await bobList(2, []);
    await directory.refresh(me, ensurePinned: pinBob);
    expect(directory.selfIdentityId, me);
    expect(directory.isCompanion, isFalse);
  });

  test('refreshOwnDevices answers only after a refresh that succeeded: the '
      'new list, a removal, and no answer when the list cannot be '
      'confirmed', () async {
    // A single device: nothing stored, nothing served.
    expect(await directory.refreshOwnDevices(ensurePinned: pinBob), [me]);

    // Our own list with a companion the stored snapshot does not have yet.
    api.served[me] = await listBy(self, me, 1, [(bobWeb, bobCompanion)]);
    expect(await directory.refreshOwnDevices(ensurePinned: pinBob), [
      me,
      bobWeb,
    ]);
    // Unchanged on the server: confirmed.
    expect(await directory.refreshOwnDevices(ensurePinned: pinBob), [
      me,
      bobWeb,
    ]);

    // The server shows no list any more: the stored one is unconfirmed.
    api.served.remove(me);
    await expectLater(
      directory.refreshOwnDevices(ensurePinned: pinBob),
      refusedWith('list_missing'),
    );
    // A list that does not verify (signed by somebody else).
    api.served[me] = await listBy(bobPhone, me, 2, []);
    await expectLater(
      directory.refreshOwnDevices(ensurePinned: pinBob),
      throwsA(isA<DeviceListException>()),
    );
    expect(await directory.devicesOf(me), [me, bobWeb]);

    // The companion was revoked: it is gone from the answer.
    api.served[me] = await listBy(self, me, 2, []);
    expect(await directory.refreshOwnDevices(ensurePinned: pinBob), [me]);
  });

  test('refreshOwnDevices on a companion follows its primary, and a '
      'removed companion is alone again', () async {
    api.served[me] = await listBy(bobPhone, bob, 1, [(me, self)]);
    expect(await directory.refreshOwnDevices(ensurePinned: pinBob), [bob, me]);
    api.served[bob] = await bobList(2, []);
    api.served.remove(me);
    expect(await directory.refreshOwnDevices(ensurePinned: pinBob), [me]);
    expect(directory.isCompanion, isFalse);
  });

  test('an upper-case selfDeviceId still works', () async {
    final upper = DeviceDirectory(
      database: self.db,
      apiClient: api,
      selfDeviceId: me.toUpperCase(),
      selfSigningKey: () async =>
          (await self.keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: self.keys.getPublicIdentityKey,
    );
    await upper.load();
    expect(upper.selfDeviceId, me);
    expect(upper.selfIdentityId, me);
    api.served[bob] = await listBy(bobPhone, bob, 1, [(me, self)]);
    await upper.refresh(bob.toUpperCase(), ensurePinned: pinBob);
    expect(upper.selfIdentityId, bob);
  });

  test('assertListedKeys on an unknown listed device is a clean refusal', () async {
    await self.db.into(self.db.knownDeviceListMembers).insert(
      KnownDeviceListMembersCompanion.insert(deviceId: bobWeb, primaryDeviceId: bob),
    );
    await self.db.into(self.db.backupState).insert(
      BackupStateCompanion.insert(key: 'peer_identity:$bobWeb', value: 'x|y'),
    );
    await expectLater(
      directory.assertListedKeys(bobWeb),
      refusedWith('listed_device_unknown'),
    );
  });

  test('every stored change is also published on the changes stream', () async {
    final seen = <DeviceListChange>[];
    final subscription = directory.changes.listen(seen.add);
    addTearDown(subscription.cancel);

    api.served[bob] = await bobList(1, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    // The same list again stores nothing and publishes nothing.
    await directory.refresh(bob, ensurePinned: pinBob);
    api.served[bob] = await bobList(2, []);
    await directory.refresh(bob, ensurePinned: pinBob);
    await Future<void>.delayed(Duration.zero);

    expect(seen, hasLength(2));
    expect(seen[0].identityId, bob);
    expect(seen[0].added, {bobWeb});
    expect(seen[0].removed, isEmpty);
    // Nothing was stored for Bob before: a first fetch, not a change.
    expect(seen[0].firstList, isTrue);
    expect(seen[1].added, isEmpty);
    expect(seen[1].removed, {bobWeb});
    expect(seen[1].firstList, isFalse);
  });

  // Review 4 of 1.8.0: a push wake without the app stored the list with
  // nobody listening, and the app never announced the new device.
  test('journalChanges: a stored change is also written to backup_state, '
      'in order, and reads back', () async {
    final headless = DeviceDirectory(
      database: self.db,
      apiClient: api,
      selfDeviceId: me,
      selfSigningKey: () async =>
          (await self.keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: self.keys.getPublicIdentityKey,
      journalChanges: true,
    );
    await headless.load();
    Future<List<BackupStateData>> journal() =>
        (self.db.select(self.db.backupState)
              ..where((s) => s.key.like('$deviceChangeJournalPrefix%'))
              ..orderBy([(s) => OrderingTerm.asc(s.key)]))
            .get();

    api.served[bob] = await bobList(1, [bobCompanion]);
    await headless.refresh(bob, ensurePinned: pinBob);
    // The same list again stores nothing, so journals nothing.
    await headless.refresh(bob, ensurePinned: pinBob);
    api.served[bob] = await bobList(2, []);
    await headless.refresh(bob, ensurePinned: pinBob);

    final changes = [
      for (final row in await journal())
        DeviceListChange.fromJson(
          jsonDecode(row.value) as Map<String, dynamic>,
        ),
    ];
    expect(changes, hasLength(2));
    expect(changes[0].identityId, bob);
    expect(changes[0].added, {bobWeb});
    expect(changes[0].firstList, isTrue);
    expect(changes[0].at, isNotNull);
    expect(changes[1].removed, {bobWeb});
    expect(changes[1].firstList, isFalse);

    // The app's directory (a listener is there) writes nothing.
    api.served[bob] = await bobList(3, [bobCompanion]);
    await directory.refresh(bob, ensurePinned: pinBob);
    expect(await journal(), hasLength(2));
  });
}
