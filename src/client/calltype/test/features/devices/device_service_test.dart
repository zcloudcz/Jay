import 'dart:convert';

import 'package:calltype_core/storage/database.dart';
import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const bobWebId = 'b0000000-0000-4000-8000-000000000002';

void main() {
  late FakeMultiDeviceServer server;
  late TestDevice phone;
  late TestDevice web;
  late TestDevice bob;
  late TestDevice bobWeb;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    server = FakeMultiDeviceServer();
    phone = await TestDevice.create(phoneId);
    web = await TestDevice.create(webId);
    bob = await TestDevice.create(bobId);
    bobWeb = await TestDevice.create(bobWebId);
    for (final d in [phone, web, bob, bobWeb]) {
      server.add(d);
    }
  });

  tearDown(() async {
    await server.close();
    for (final d in [phone, web, bob, bobWeb]) {
      await d.close();
    }
  });

  /// The web device after the phone linked it and the hint arrived.
  Future<DeviceService> linkedWeb() async {
    await server.link(phone, [web], version: 1);
    final service = await server.deviceServiceFor(web);
    service.expectLink(phoneId);
    await service.checkOwnList(phoneId);
    return service;
  }

  Future<void> addChat(TestDevice device, String peer) async {
    await device.db
        .into(device.db.conversations)
        .insert(ConversationsCompanion.insert(id: peer, type: 'direct'));
    await device.db
        .into(device.db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'hello-$peer',
            conversationId: peer,
            senderId: peer,
            body: const Value('hello'),
            createdAt: DateTime.now(),
          ),
        );
  }

  Future<List<Message>> deviceLines(TestDevice device) => (device.db.select(
    device.db.messages,
  )..where((m) => m.type.equals('device-change'))).get();

  test(
    'a verified list makes this device a companion of the primary',
    () async {
      final service = await linkedWeb();
      expect(service.isCompanion, isTrue);
      expect(service.directory.selfIdentityId, phoneId);
      expect(service.status, CompanionStatus.ok);
    },
  );

  test(
    'a verified removal wipes the companion, which is a plain device again',
    () async {
      final service = await linkedWeb();
      await addChat(web, bobId);
      // An unsent text with a picked mention: both name a chat and a
      // person of the identity this device leaves.
      for (final key in ['draft:$bobId', 'draftpicks:$bobId']) {
        await web.db
            .into(web.db.backupState)
            .insert(BackupStateCompanion.insert(key: key, value: 'x'));
      }
      await server.link(phone, [], version: 2);
      await service.checkOwnList();
      await until(() => service.status == CompanionStatus.removed);
      expect(
        await (web.db.select(
          web.db.backupState,
        )..where((s) => s.key.like('draft%'))).get(),
        isEmpty,
      );
      expect(await web.db.select(web.db.messages).get(), isEmpty);
      expect(await web.db.select(web.db.conversations).get(), isEmpty);
      expect(service.isCompanion, isFalse);
      expect(service.directory.selfIdentityId, webId);
    },
  );

  test(
    'a list that does not verify, or no list at all, deletes nothing',
    () async {
      final service = await linkedWeb();
      await addChat(web, bobId);
      // The server serves a "removal" that the phone did not sign.
      server.lists[phoneId] = await server.signedList(bob, phoneId, 2, []);
      await service.checkOwnList();
      expect(service.status, CompanionStatus.cannotVerify);
      // The server pretends the list is gone.
      server.lists.remove(phoneId);
      server.members.remove(webId);
      await service.checkOwnList();
      expect(service.status, CompanionStatus.cannotVerify);
      expect(await web.db.select(web.db.messages).get(), hasLength(1));
      expect(service.isCompanion, isTrue);
    },
  );

  test(
    'a contact who links a device gets a line in the chat, even on the first list; our own list does not',
    () async {
      final service = await server.deviceServiceFor(phone);
      await addChat(phone, bobId);
      // First list ever stored for Bob, already with a companion: the first
      // new reader of an existing conversation is never silent.
      await server.link(bob, [bobWeb], version: 1);
      await service.directory.refresh(
        bobId,
        ensurePinned: server.pinFor(phone),
      );
      await until(() async => (await deviceLines(phone)).length == 1);
      expect((await deviceLines(phone)).single.body, 'added');
      // Bob removes and re-adds the device: two verified versions apart, so
      // each change is a line.
      await server.link(bob, [], version: 2);
      await service.directory.refresh(
        bobId,
        ensurePinned: server.pinFor(phone),
      );
      await until(() async => (await deviceLines(phone)).length == 2);
      expect((await deviceLines(phone)).last.body, 'removed');
      await server.link(bob, [bobWeb], version: 3);
      await service.directory.refresh(
        bobWebId,
        ensurePinned: server.pinFor(phone),
      );
      await until(() async => (await deviceLines(phone)).length == 3);
      final line = (await deviceLines(
        phone,
      )).firstWhere((m) => m.body == 'added');
      expect(line.conversationId, bobId);
      expect(line.senderId, bobId);

      await server.link(phone, [web], version: 1);
      await service.checkOwnList(phoneId);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await deviceLines(phone), hasLength(3));
    },
  );

  // Review 4 of 1.8.0: a push wake without the app stored Bob's new list
  // (DeviceDirectory.journalChanges); the app then saw nothing change.
  test('a contact\'s new device stored by a headless run gets its line '
      'at the next start, once, dated when the list was stored', () async {
    await addChat(phone, bobId);
    await server.link(bob, [bobWeb], version: 1);
    final headless = DeviceDirectory(
      database: phone.db,
      apiClient: FakeDeviceApi(server),
      selfDeviceId: phoneId,
      selfSigningKey: () async =>
          (await phone.keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: phone.keys.getPublicIdentityKey,
      journalChanges: true,
    );
    await headless.load();
    await headless.refresh(bobId, ensurePinned: server.pinFor(phone));
    expect(await deviceLines(phone), isEmpty, reason: 'nobody listened');
    // As if the wake had been yesterday.
    final stored = DateTime.now().subtract(const Duration(days: 1));
    final row = await (phone.db.select(
      phone.db.backupState,
    )..where((s) => s.key.like('$deviceChangeJournalPrefix%'))).getSingle();
    await (phone.db.update(
      phone.db.backupState,
    )..where((s) => s.key.equals(row.key))).write(
      BackupStateCompanion(
        value: Value(
          jsonEncode({
            ...jsonDecode(row.value) as Map<String, dynamic>,
            'at': stored.millisecondsSinceEpoch,
          }),
        ),
      ),
    );

    // The app starts: the stored list is unchanged for its directory.
    final service = await server.deviceServiceFor(phone);
    await service.replayDeviceChanges();

    final line = (await deviceLines(phone)).single;
    expect(line.body, 'added');
    expect(line.conversationId, bobId);
    expect(
      line.createdAt.difference(stored).abs(),
      lessThan(const Duration(seconds: 2)),
      reason: 'before the messages that followed, not "now"',
    );
    // Applied once: the journal is empty, a second replay adds nothing.
    await service.replayDeviceChanges();
    expect(await deviceLines(phone), hasLength(1));
    expect(
      await (phone.db.select(
        phone.db.backupState,
      )..where((s) => s.key.like('$deviceChangeJournalPrefix%'))).get(),
      isEmpty,
    );
  });

  test('removing a companion signs the next version and stores it', () async {
    await server.link(phone, [web], version: 1);
    final service = await server.deviceServiceFor(phone);
    await service.checkOwnList(phoneId);
    expect((await service.companions()).map((d) => d.deviceId), [webId]);

    await service.removeCompanions({webId});

    expect(server.lists[phoneId]!['version'], 2);
    expect(await service.companions(), isEmpty);
    expect(await service.directory.devicesOf(phoneId), [phoneId]);
  });

  test(
    'a version conflict reloads the newer list and signs on top of it',
    () async {
      await server.link(phone, [web], version: 1);
      final service = await server.deviceServiceFor(phone);
      await service.checkOwnList(phoneId);
      // An edit whose result this device never stored is already at version 3.
      await server.link(phone, [web], version: 3);

      await service.removeCompanions({webId});

      expect(server.lists[phoneId]!['version'], 4);
      expect(await service.companions(), isEmpty);
    },
  );

  group('vanished companions', () {
    Future<DeviceService> phoneWithWeb() async {
      await server.link(phone, [web], version: 1);
      final service = await server.deviceServiceFor(phone);
      await service.checkOwnList(phoneId);
      return service;
    }

    test('are recorded, persisted and ignored when not ours', () async {
      final service = await phoneWithWeb();
      await service.reportVanishedCompanions({bobId, webId});
      expect(service.vanishedCompanions, {webId});
      // Nothing was re-signed on the server's word alone.
      expect(server.lists[phoneId]!['version'], 1);

      final reopened = DeviceService(
        database: phone.db,
        apiClient: FakeDeviceApi(server),
        keyManager: phone.keys,
        sessionManager: phone.sessions,
        signalRClient: server.hubs[phoneId]!,
      );
      await reopened.open(phoneId);
      expect(reopened.vanishedCompanions, {webId});
      reopened.dispose();
    });

    test('confirming signs the list without them', () async {
      final service = await phoneWithWeb();
      await service.reportVanishedCompanions({webId});
      await service.confirmRemoveVanished();
      expect(server.lists[phoneId]!['version'], 2);
      expect(await service.companions(), isEmpty);
      expect(service.vanishedCompanions, isEmpty);
    });

    test('dismissing keeps the list and clears the prompt', () async {
      final service = await phoneWithWeb();
      await service.reportVanishedCompanions({webId});
      await service.dismissVanished();
      expect(service.vanishedCompanions, isEmpty);
      expect(server.lists[phoneId]!['version'], 1);
      expect((await service.companions()).map((d) => d.deviceId), [webId]);
    });

    test('dismissing with ids keeps the other rows pending', () async {
      final extra = await TestDevice.create(
        'a0000000-0000-4000-8000-000000000003',
      );
      addTearDown(extra.close);
      server.add(extra);
      await server.link(phone, [web, extra], version: 1);
      final service = await server.deviceServiceFor(phone);
      await service.checkOwnList(phoneId);
      await service.reportVanishedCompanions([webId, extra.id]);

      await service.dismissVanished(ids: [webId]);

      expect(service.vanishedCompanions, {extra.id});
    });

    test('a normal removal clears the pending entry', () async {
      final service = await phoneWithWeb();
      await service.reportVanishedCompanions({webId});
      await service.removeCompanions({webId});
      await until(() => service.vanishedCompanions.isEmpty);
    });
  });

  test('a list-changed hint for a foreign identity is ignored', () async {
    await server.deviceServiceFor(phone);
    await server.link(bob, [bobWeb], version: 1);
    server.hubs[phoneId]!.listChanged.add({
      'primaryDeviceId': bobId,
      'version': 1,
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.deviceListRequests, isEmpty);
  });

  test(
    'after a wipe an old list cannot re-link the device or wipe it again',
    () async {
      final service = await linkedWeb();
      final v1 = Map<String, dynamic>.of(server.lists[phoneId]!);
      await server.link(phone, [], version: 2);
      final v2 = Map<String, dynamic>.of(server.lists[phoneId]!);
      await service.checkOwnList();
      await until(() => service.status == CompanionStatus.removed);
      // Data the user creates after the wipe.
      await addChat(web, bobId);

      // A hostile server replays the old list that still contains this device.
      server.lists[phoneId] = v1;
      server.members[webId] = phoneId;
      await service.checkOwnList(phoneId);
      expect(service.isCompanion, isFalse);
      expect(service.directory.selfIdentityId, webId);

      // ... and then the removal again: nothing new, so no second wipe.
      server.lists[phoneId] = v2;
      server.members.remove(webId);
      await service.checkOwnList(phoneId);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await web.db.select(web.db.messages).get(), hasLength(1));
    },
  );

  test('a wipe that never ran is completed when the service opens', () async {
    // State after a crash: the removal (v2) is stored, the marker is still
    // there, the chats were not deleted.
    final removal = await server.signedList(phone, phoneId, 2, []);
    await web.db
        .into(web.db.knownDeviceLists)
        .insert(
          KnownDeviceListsCompanion.insert(
            primaryDeviceId: phoneId,
            version: 2,
            payload: removal['payload'] as String,
            signature: removal['signature'] as String,
          ),
        );
    await web.db
        .into(web.db.backupState)
        .insert(
          BackupStateCompanion.insert(key: companionOfKey, value: phoneId),
        );
    await addChat(web, bobId);

    await server.deviceServiceFor(web);

    expect(await web.db.select(web.db.messages).get(), isEmpty);
    expect(await web.db.select(web.db.backupState).get(), isEmpty);
  });

  test('review 10: a wipe whose key deletion fails still finishes and keeps '
      'a marker; the next start deletes the copy of the former identity\'s '
      'signing key and nothing else', () async {
    final storage = _FailingDeleteStorage();
    final tab = await TestDevice.createWithSecureStorage(
      'a0000000-0000-4000-8000-000000000003',
      storage,
    );
    server.add(tab);
    addTearDown(tab.close);
    await server.link(phone, [tab], version: 1);
    final service = await server.deviceServiceFor(tab);
    service.expectLink(phoneId);
    await service.checkOwnList(phoneId);
    expect(service.isCompanion, isTrue);
    // The identity signing key the phone handed over (C2).
    await tab.keys.storeSyncedIdentitySigningSeed(List.filled(32, 7));
    await addChat(tab, bobId);
    Future<List<BackupStateData>> marker() => (tab.db.select(
      tab.db.backupState,
    )..where((s) => s.key.equals(identitySeedClearPendingKey))).get();

    storage.failDeletes = true;
    await server.link(phone, [], version: 2);
    await service.checkOwnList();
    await until(() => service.status == CompanionStatus.removed);
    expect(await tab.db.select(tab.db.messages).get(), isEmpty);
    expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNotNull);
    expect(await marker(), hasLength(1), reason: 'the deletion is still owed');

    // The user goes on with the now standalone device; the app restarts.
    await addChat(tab, bobId);
    storage.failDeletes = false;
    await server.deviceServiceFor(tab);
    expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNull);
    expect(await marker(), isEmpty);
    expect(
      await tab.db.select(tab.db.messages).get(),
      hasLength(1),
      reason: 'only the key is deleted, the wipe does not run again',
    );
  });

  // 1.6.0, V1a: seed first. The copy of the identity key is deleted
  // before any companion state, so a crash in between leaves a device
  // that still knows it must wipe and no longer holds the key.
  group('the identity key copy goes first', () {
    const tabId = 'a0000000-0000-4000-8000-000000000004';
    late _OrderStorage storage;
    late TestDevice tab;
    late List<int> chatsWhenTheSeedWent;

    setUp(() async {
      storage = _OrderStorage();
      tab = await TestDevice.createWithSecureStorage(tabId, storage);
      server.add(tab);
      addTearDown(tab.close);
      chatsWhenTheSeedWent = [];
      storage.onSeedDelete = () async => chatsWhenTheSeedWent.add(
        (await tab.db.select(tab.db.messages).get()).length,
      );
    });

    test('a removal: the seed is gone while the chats are still there, '
        'and no marker is needed', () async {
      await server.link(phone, [tab], version: 1);
      final service = await server.deviceServiceFor(tab);
      service.expectLink(phoneId);
      await service.checkOwnList(phoneId);
      expect(service.isCompanion, isTrue);
      await tab.keys.storeSyncedIdentitySigningSeed(
        await phone.keys.exportSigningSeed(),
      );
      await addChat(tab, bobId);
      chatsWhenTheSeedWent.clear();

      await server.link(phone, [], version: 2);
      await service.checkOwnList();
      await until(() => service.status == CompanionStatus.removed);

      expect(chatsWhenTheSeedWent.first, 1);
      expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNull);
      expect(await tab.db.select(tab.db.messages).get(), isEmpty);
      expect(
        await (tab.db.select(
          tab.db.backupState,
        )..where((s) => s.key.equals(identitySeedClearPendingKey))).get(),
        isEmpty,
      );
    });

    // Review 3 of 1.6.0: removed while offline, then the primary was
    // deleted. No list ever shows the removal and the device's own
    // credentials stay valid.
    test('the primary is gone from the server (no list for it, none for '
        'this device): the copy is deleted, the chats stay; a list that '
        'does not verify keeps it', () async {
      final service = await linkedWeb();
      await addChat(web, bobId);
      await web.keys.storeSyncedIdentitySigningSeed(
        await phone.keys.exportSigningSeed(),
      );
      // A forged "removal" is no answer about the identity.
      server.lists[phoneId] = await server.signedList(bob, phoneId, 2, []);
      await service.checkOwnList();
      expect(service.status, CompanionStatus.cannotVerify);
      expect(await web.keys.getSyncedIdentitySigningKeyPair(), isNotNull);

      server.lists.remove(phoneId);
      await service.checkOwnList();
      expect(service.status, CompanionStatus.cannotVerify);
      expect(await web.keys.getSyncedIdentitySigningKeyPair(), isNull);
      expect(await web.db.select(web.db.conversations).get(), hasLength(1));
      expect(service.isCompanion, isTrue, reason: 'no destructive wipe');
    });

    // Review 4 of 1.6.0: a device that was a primary before it was linked
    // keeps the empty list it signed then, and the server answers the
    // lookup for it with THAT list once it is in no other.
    test('the primary is gone and the server answers with the list this '
        'device once signed for itself: the copy is deleted all the same, '
        'the chats stay', () async {
      final service = await linkedWeb();
      await addChat(web, bobId);
      await web.keys.storeSyncedIdentitySigningSeed(
        await phone.keys.exportSigningSeed(),
      );
      server.lists[webId] = await server.signedList(web, webId, 1, []);
      // Still listed by the phone: the old own list changes nothing.
      await service.checkOwnList();
      expect(service.status, CompanionStatus.ok);
      expect(await web.keys.getSyncedIdentitySigningKeyPair(), isNotNull);

      // Removed while offline, then the phone deleted itself.
      server.members.remove(webId);
      server.lists.remove(phoneId);
      await service.checkOwnList();
      expect(service.status, CompanionStatus.cannotVerify);
      expect(await web.keys.getSyncedIdentitySigningKeyPair(), isNull);
      expect(await web.db.select(web.db.conversations).get(), hasLength(1));
      expect(service.isCompanion, isTrue, reason: 'no destructive wipe');
    });

    test('"disconnect and link": a stray copy goes before the reset '
        'deletes anything', () async {
      final service = await server.deviceServiceFor(tab);
      await tab.keys.storeSyncedIdentitySigningSeed(List.filled(32, 7));
      await addChat(tab, bobId);
      chatsWhenTheSeedWent.clear();

      await service.resetForLinking();

      expect(chatsWhenTheSeedWent.first, 1);
      expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNull);
      expect(await tab.db.select(tab.db.messages).get(), isEmpty);
    });

    test('at start: a copy that no marker remembers is deleted on a device '
        'that is no companion (account deletion that died half way, a '
        'reinstall that kept the secret store); a companion keeps the key '
        'of its identity', () async {
      await tab.keys.storeSyncedIdentitySigningSeed(
        await phone.keys.exportSigningSeed(),
      );
      await addChat(tab, bobId);
      expect(await tab.db.select(tab.db.backupState).get(), isEmpty);
      var service = await server.deviceServiceFor(tab);
      expect(service.isCompanion, isFalse);
      expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNull);
      // Only the copy: nothing else was touched.
      expect(await tab.db.select(tab.db.messages).get(), hasLength(1));

      await server.link(phone, [tab], version: 1);
      service.expectLink(phoneId);
      await service.checkOwnList(phoneId);
      expect(service.isCompanion, isTrue);
      await tab.keys.storeSyncedIdentitySigningSeed(
        await phone.keys.exportSigningSeed(),
      );
      // The app restarts.
      service = await server.deviceServiceFor(tab);
      expect(service.isCompanion, isTrue);
      expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNotNull);
      // A copy that is not the pinned key of its primary does not survive
      // a start either.
      await tab.keys.storeSyncedIdentitySigningSeed(List.filled(32, 7));
      await server.deviceServiceFor(tab);
      expect(await tab.keys.getSyncedIdentitySigningKeyPair(), isNull);
    });

    test('a removal and the changes after it are applied one at a time, '
        'in order', () async {
      await server.link(phone, [tab], version: 1);
      final service = await server.deviceServiceFor(tab);
      service.expectLink(phoneId);
      await service.checkOwnList(phoneId);
      await addChat(tab, bobId);
      final statuses = <CompanionStatus>[];
      service.addListener(() => statuses.add(service.status));

      // Removed, then linked again right away (version 3): the test does
      // not wait for the wipe between the two list reads.
      await server.link(phone, [], version: 2);
      await service.checkOwnList();
      service.expectLink(phoneId);
      await server.link(phone, [tab], version: 3);
      await service.checkOwnList(phoneId);
      await until(() => service.isCompanion);
      await until(() => service.status == CompanionStatus.ok);

      // The wipe ran to its end (status removed) before the link was
      // handled, never the other way round.
      expect(statuses.contains(CompanionStatus.removed), isTrue);
      expect(statuses.last, CompanionStatus.ok);
      expect(await tab.db.select(tab.db.messages).get(), isEmpty);
    });
  });

  test('a device waiting to be linked finds the link without a hint', () async {
    await server.link(phone, [web], version: 1);
    final service = await server.deviceServiceFor(web);
    service.expectLink(phoneId);
    await service.checkOwnList();
    expect(service.isCompanion, isTrue);
  });

  test(
    'the primary signs only entries whose consent verifies, and the server needs the LinkConsent',
    () async {
      final service = await server.deviceServiceFor(phone);
      Future<DeviceListEntry> entryFor(
        TestDevice d,
        String consentPrimary,
      ) async => DeviceListEntry(
        deviceId: d.id,
        identityKey: await d.keys.getPublicIdentityKey(),
        signingKey: (await d.keys.getSignedIdentityBundle())['signingKey']!,
        consentSig: await signDeviceLinkConsent(
          companionSigningKey: await d.keys.getSigningKeyPair(),
          primaryDeviceId: consentPrimary,
          companionDeviceId: d.id,
        ),
      );

      // Consent given for somebody else's list: refused before any PUT.
      await expectLater(
        service.addCompanion(await entryFor(web, bobId)),
        throwsA(isA<DeviceListException>()),
      );
      expect(server.lists, isEmpty);

      // Valid consent, but the device never said LinkConsent to the server.
      final entry = await entryFor(web, phoneId);
      await expectLater(
        service.addCompanion(entry),
        throwsA(isA<DioException>()),
      );
      expect(server.lists, isEmpty);

      server.recordConsent(webId, phoneId);
      await service.addCompanion(entry);
      expect((await service.companions()).map((d) => d.deviceId), [webId]);
    },
  );
}

/// A secret store whose deletions can be made to fail (a locked keychain).
/// Calls [onSeedDelete] right before the identity key copy is deleted, so
/// a test can look at the database at that moment.
class _OrderStorage extends InMemorySecureStorage {
  Future<void> Function()? onSeedDelete;

  @override
  Future<void> delete(String key) async {
    if (key == 'ct_identity_signing_seed') await onSeedDelete?.call();
    await super.delete(key);
  }
}

class _FailingDeleteStorage extends InMemorySecureStorage {
  bool failDeletes = false;

  @override
  Future<void> delete(String key) async {
    if (failDeletes) throw StateError('secret store unavailable');
    await super.delete(key);
  }
}
