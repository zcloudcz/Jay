// Spaces on a companion that is linked AFTER the spaces existed (bug report
// 2026-12-12: "I linked the web app, but the spaces I have on my phone did
// not sync").
//
// Real DeviceServices on both sides, so the link runs like in the app: the
// web consents, the phone signs the list, the hub sends the hint, the web
// verifies the list and becomes a companion. Nothing reconnects and no test
// calls sync() after the link: whatever the web shows, it shows on its own.
//
// arch-spaces-channels.md 5.4 ("Who sends", own devices) and section 6
// flow 7 ("after linking").
//
// Since 1.6.0 the identity signing key is copied to linked devices (C2,
// identityKeyCopyEnabled is on), so every test runs with it as the app
// ships; the group at the end keeps the off mode of 1.5.0 covered
// (SpaceNode.disableIdentityKeyCopy).

import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/spaces/space_control_queue.dart';
import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/identity_key_sync.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/spaces/lost_channels.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import 'space_node.dart';

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const tabletId = 'a0000000-0000-4000-8000-000000000003';
const bobId = 'b0000000-0000-4000-8000-000000000001';

/// `GET /spaces` whose answer can be held back: computed when the request
/// arrives (the server's view at that moment), delivered when [gate]
/// completes. Only the next call is held.
class _GatedListApi extends FakeSpaceApi {
  _GatedListApi(super.server, super.device);

  Completer<void>? gate;
  int held = 0;
  int lists = 0;

  @override
  Future<List<SpaceSummary>> listSpaces() async {
    lists++;
    final answer = await super.listSpaces();
    final wait = gate;
    if (wait != null) {
      gate = null;
      held++;
      await wait.future;
    }
    return answer;
  }
}

void main() {
  late FakeMultiDeviceServer server;
  final nodes = <SpaceNode>[];

  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<SpaceNode> node(String id) async {
    final n = await SpaceNode.create(
      server,
      id,
      handle: 'CT-${id.substring(0, 4).toUpperCase()}-0000',
      deviceService: true,
    );
    nodes.add(n);
    return n;
  }

  /// Settings > Linked devices: the web consented, the phone signs the list
  /// with it. Returns once the web knows it is a companion.
  Future<void> link(SpaceNode phone, SpaceNode web) async {
    web.devices!.expectLink(phone.id);
    server.recordConsent(web.id, phone.id);
    await phone.devices!.addCompanion(
      DeviceListEntry(
        deviceId: web.id,
        identityKey: await web.device.keys.getPublicIdentityKey(),
        signingKey: (await web.device.keys
            .getSignedIdentityBundle())['signingKey']!,
        consentSig: await signDeviceLinkConsent(
          companionSigningKey: await web.device.keys.getSigningKeyPair(),
          primaryDeviceId: phone.id,
          companionDeviceId: web.id,
        ),
      ),
    );
    await until(() => web.devices!.isCompanion);
  }

  /// The phone has two spaces; the second one has a private channel.
  Future<(String, String, String)> phoneSpaces(SpaceNode phone) async {
    final first = await phone.spaces.createSpace(
      name: 'Jay dev',
      defaultChannelName: 'general',
    );
    final second = await phone.spaces.createSpace(
      name: 'Family',
      defaultChannelName: 'home',
    );
    final board = await phone.spaces.createChannel(
      second,
      name: 'board',
      visibility: 'private',
    );
    // The create returns when the channel exists (1.9.0, S2); the tests
    // below count key messages, so the distribution behind it ends first.
    await phone.spaces.service!.settled();
    return (first, second, board);
  }

  /// A web app opened for linking: registered, connected, synced once as
  /// the standalone identity it still is (publishes `spaces1`).
  Future<SpaceNode> freshWeb() async {
    final web = await node(webId);
    await web.start();
    await web.spaces.sync();
    expect(web.spaces.spaces, isEmpty);
    return web;
  }

  /// Single-device hub sends of [from] to [to]. These nodes run nothing
  /// else that sends one, so they are exactly the space key messages:
  /// `space-key` from a key holder, `space-key-request` from the asker.
  int sent(SpaceNode from, String to) =>
      from.hub.directSends.where((s) => s.$1 == to).length;

  Future<void> expectReady(
    SpaceNode web,
    (String, String, String) ids, {
    String? reason,
  }) async {
    final (first, second, board) = ids;
    await until(
      () =>
          web.spaces.spaces.length == 2 &&
          web.spaces.spaces.every((s) => s.keyState == SpaceKeyState.ready),
    );
    expect(
      {for (final s in web.spaces.spaces) s.spaceId: s.name},
      {first: 'Jay dev', second: 'Family'},
      reason: reason,
    );
    final titles = {
      for (final c in await web.db.select(web.db.conversations).get())
        c.id: c.title,
    };
    expect(titles.values.toSet(), {'general', 'home', 'board'});
    expect(titles[board], 'board', reason: 'the private channel key came too');
    expect(web.spaces.service!.isCompanion, isTrue);
  }

  setUp(() {
    server = FakeMultiDeviceServer();
  });

  tearDown(() async {
    final all = [...nodes];
    nodes.clear();
    for (final n in all) {
      await n.close();
    }
    await server.close();
    for (final n in all) {
      await n.device.close();
    }
  });

  test('a web app linked after the spaces existed lists them and decrypts '
      'their names at once: the web refetches when it becomes a companion '
      'and the phone pushes its keys at the link; the phone never reads a '
      'key request', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    // No inbox: the web's key requests stay queued on the server, unread.
    // The web can become ready ONLY through the push of the link event
    // (companionsAdded); with request answers allowed, this test passed
    // without that push.
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();

    await link(phone, web);
    await settleAll([phone, web]);

    await expectReady(web, ids);
    expect(phone.inbox, isNull);
    expect(
      await (phone.db.select(
        phone.db.backupState,
      )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get(),
      isEmpty,
      reason: 'no request was read, so none was answered',
    );
    // Exactly one `space-key` per space from the phone (both keys of the
    // second space in one message) and one `identity-key` (spec
    // 2026-12-17-any-device-management C2), all through the relay the
    // server checks.
    final pushed = sent(phone, webId);
    expect(pushed, 3);
    expect(phone.hub.ownDeviceSends.map((s) => s.$1), [webId, webId, webId]);
    // The web holds the identity signing key now: the phone's own key.
    final copy = await web.device.keys.getSyncedIdentitySigningKeyPair();
    expect(
      (await copy!.extractPublicKey()).bytes,
      (await (await phone.device.keys.getSigningKeyPair()).extractPublicKey())
          .bytes,
    );
    // Served once: a later sync of the phone sends nothing again.
    await phone.spaces.sync();
    expect(sent(phone, webId), pushed);
    final marker = await (phone.db.select(
      phone.db.backupState,
    )..where((s) => s.key.equals('$ownKeysServedKeyPrefix$webId'))).get();
    expect(marker, hasLength(1));
  });

  // Review 13 of 1.5.0: the phone sends the identity key right after its
  // list write. A web that has a session with the phone (it was its
  // companion before) decrypts that message without looking at any list,
  // possibly before it has fetched and verified the one that links it
  // again. It was dropped as "another identity" then, for good: the phone
  // had recorded the web as served.
  test('the identity key reaches a web linked AGAIN before the web applied '
      'its link: it waits in the control queue and is stored once the link '
      'is applied, without a second send', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    await phone.start();
    await phone.spaces.sync();
    final web = await freshWeb();
    await link(phone, web);
    await settleAll([phone, web]);
    await phone.devices!.removeCompanions({webId});
    await until(() => !web.devices!.isCompanion);
    await settleAll([phone, web]);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
    final before = sent(phone, webId);

    // The hint is slower than the message that follows the list write.
    server.holdListHints(webId);
    web.devices!.expectLink(phoneId);
    server.recordConsent(webId, phoneId);
    await phone.devices!.addCompanion(
      DeviceListEntry(
        deviceId: webId,
        identityKey: await web.device.keys.getPublicIdentityKey(),
        signingKey: (await web.device.keys
            .getSignedIdentityBundle())['signingKey']!,
        consentSig: await signDeviceLinkConsent(
          companionSigningKey: await web.device.keys.getSigningKeyPair(),
          primaryDeviceId: phoneId,
          companionDeviceId: webId,
        ),
      ),
    );
    Future<int> queued() async => (await (web.db.select(
      web.db.backupState,
    )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get()).length;
    await until(() async {
      await settleAll([phone, web]);
      return await queued() > 0;
    });
    await settleAll([phone, web]);
    final pushed = sent(phone, webId);
    expect(pushed, before + 1);
    expect(web.devices!.isCompanion, isFalse);
    expect(await queued(), 1, reason: 'kept, not dropped');
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    server.releaseListHints(webId);
    await until(() => web.devices!.isCompanion);
    await until(() async {
      await settleAll([phone, web]);
      return await web.device.keys.getSyncedIdentitySigningKeyPair() != null;
    });
    final copy = await web.device.keys.getSyncedIdentitySigningKeyPair();
    expect(
      (await copy!.extractPublicKey()).bytes,
      (await (await phone.device.keys.getSigningKeyPair()).extractPublicKey())
          .bytes,
    );
    expect(await queued(), 0);
    expect(sent(phone, webId), pushed, reason: 'no second send was needed');
  });

  // Review 12 of 1.5.0: the secret of an invite follows from the identity
  // key, so it is not local to the device that made the link.
  test('an invite made on the phone, THEN a web app linked, phone quiet: '
      'the web shows the same link, and a rotation on the web keeps the '
      'invite usable', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final invite = await phone.spaces.createInvite(ids.$1);
    final web = await freshWeb();

    await link(phone, web);
    await settleAll([phone, web]);
    await expectReady(web, ids);
    // From here on nothing calls the phone.

    final onWeb = (await web.spaces.invites(ids.$1)).single;
    expect(onWeb.hasSecret, isTrue);
    expect(onWeb.link, invite);
    expect(
      await web.db.select(web.db.spaceInvitesLocal).get(),
      isEmpty,
      reason: 'nothing was synced or stored for it',
    );

    await web.spaces.service!.rotateKey(ids.$1);
    final space = server.spaceServer.spaces[ids.$1]!;
    expect(space.keyEpoch, 2);
    final after = (await web.spaces.invites(ids.$1)).single;
    expect(after.stale, isFalse);
    expect(after.usable, isTrue);
    expect(after.link, invite);
    // The link still opens: its grant carries the new key.
    final preview = await web.spaces.service!.previewInvite(invite);
    expect(preview.state!.name, 'Jay dev');
  });

  test('a sync that started before the link (GET /spaces answered for the '
      'standalone identity, empty) and finishes after the link and the '
      'push were applied does not wipe them: syncs run one at a time and '
      'the link is followed by a fresh one', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await node(webId);
    final api = _GatedListApi(server.spaceServer, webId);
    web.apiOverride = () => api;
    await web.start();
    await web.spaces.sync();
    expect(web.spaces.spaces, isEmpty);

    // The connect sync of the standalone web: its list is answered (empty)
    // and held back on the wire.
    final gate = Completer<void>();
    api.gate = gate;
    final early = web.spaces.sync();
    await until(() => api.held == 1);
    final listsBefore = api.lists;

    await link(phone, web);
    // The phone's push arrives and is applied while the old answer waits.
    await until(() async {
      await web.settle();
      return (await web.db.select(web.db.spaceKeys).get()).length == 3;
    });
    // A second sync asked for meanwhile joins the running one.
    final joined = web.spaces.sync();
    expect(api.lists, listsBefore, reason: 'no second pass next to it');

    gate.complete();
    await early;
    await joined;
    await settleAll([phone, web]);
    expect(api.lists, greaterThan(listsBefore), reason: 'a fresh pass ran');
    expect(await web.db.select(web.db.spaceKeys).get(), hasLength(3));
    await expectReady(web, ids);
    expect(web.spaces.removedSpaces, isEmpty);
    expect(phone.inbox, isNull, reason: 'the phone answered no request');
    // Two `space-key` and the one `identity-key`.
    expect(sent(phone, webId), 3, reason: 'pushed once, nothing re-sent');
  });

  test('the phone runs a build without the push and is away at the link '
      '(the reported case): the web still lists the spaces with '
      'placeholder names and asks; the names appear when the phone comes '
      'back and reads the request', () async {
    final phone = await node(phoneId)
      ..linkHook = false;
    // No inbox: the phone app is in the background, its hub messages wait.
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();

    await link(phone, web);
    await settleAll([web]);

    // Listed without a key: shown with the placeholder, never hidden.
    await until(() => web.spaces.spaces.length == 2);
    expect(web.spaces.spaces.map((s) => s.keyState).toSet(), {
      SpaceKeyState.listed,
    });
    expect(web.spaces.spaces.map((s) => s.name).toSet(), {null});
    expect(sent(phone, webId), 0);
    expect(
      sent(web, phoneId),
      3,
      reason: 'one request per space, and one for the identity key (1.6.0)',
    );

    // The owner opens the phone app: it only reads its queue.
    phone.startInbox();
    await settleAll([phone, web]);
    await expectReady(web, ids);
  });

  test('the phone was killed right after the scan, before it stored the '
      'new device list: reopened from the database with the pre-link list, '
      'its reconnect (list refresh and space sync started together, like '
      'main.dart) pushes the keys; no request is ever read', () async {
    final old = await node(phoneId)
      // The process died before the link event was handled.
      ..linkHook = false;
    await old.start(withInbox: false);
    await old.spaces.sync();
    final ids = await phoneSpaces(old);
    // An earlier companion, so a device list exists before the link. It is
    // never started: no `spaces1`, no inbox.
    final tablet = await node(tabletId);
    await link(old, tablet);
    final db = old.db;
    final lists = await db.select(db.knownDeviceLists).get();
    final members = await db.select(db.knownDeviceListMembers).get();

    final web = await freshWeb();
    await link(old, web);
    await settleAll([web]);
    expect(sent(old, webId), 0);

    // What the killed app left behind: the server has the list with the
    // web, the phone's database still the one before it.
    await db.delete(db.knownDeviceLists).go();
    await db.delete(db.knownDeviceListMembers).go();
    await db.batch((b) {
      b.insertAll(db.knownDeviceLists, lists);
      b.insertAll(db.knownDeviceListMembers, members);
    });
    final phone = await old.reopen();
    nodes
      ..remove(old)
      ..add(phone);
    expect(await phone.directory.devicesOf(phoneId), [phoneId, tabletId]);

    // The connect transition of main.dart: both start, neither is awaited.
    await phone.start(withInbox: false);
    unawaited(phone.devices!.checkOwnList());
    unawaited(phone.spaces.sync());

    await settleAll([web]);
    await expectReady(web, ids);
    expect(sent(phone, webId), greaterThanOrEqualTo(2));
    expect(sent(phone, tabletId), 0, reason: 'never published spaces1');
    // The web's requests are still queued on the server, unread.
    expect(phone.inbox, isNull);
    expect(sent(web, phoneId), greaterThanOrEqualTo(2));
    expect(
      await (phone.db.select(
        phone.db.backupState,
      )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get(),
      isEmpty,
    );
    // Served per scope and epoch; a later sync sends nothing again.
    final (first, second, board) = ids;
    final marker = await (phone.db.select(
      phone.db.backupState,
    )..where((s) => s.key.equals('$ownKeysServedKeyPrefix$webId'))).getSingle();
    expect(jsonDecode(marker.value), {first: 1, second: 1, board: 1});
    final pushed = sent(phone, webId);
    await phone.spaces.sync();
    expect(sent(phone, webId), pushed);
  });

  test('a key holder whose stored device list missed a revocation sends '
      'the revoked device nothing, and nothing at all while the list '
      'cannot be refreshed', () async {
    final phone = await node(phoneId);
    await phone.start();
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();
    await link(phone, web);
    await settleAll([phone, web]);
    await expectReady(web, ids);
    final tablet = await node(tabletId);
    await tablet.start();
    await tablet.spaces.sync();
    await link(phone, tablet);
    await settleAll([phone, web, tablet]);
    await until(
      () async =>
          (await web.directory.devicesOf(phoneId)).contains(tabletId) &&
          tablet.spaces.spaces.length == 2,
    );
    final db = web.db;
    final lists = await db.select(db.knownDeviceLists).get();
    final members = await db.select(db.knownDeviceListMembers).get();

    // The phone revokes the tablet; the web was offline and missed it.
    await phone.devices!.removeCompanions({tabletId});
    await until(() => !tablet.devices!.isCompanion);
    await settleAll([phone, web, tablet]);
    await db.delete(db.knownDeviceLists).go();
    await db.delete(db.knownDeviceListMembers).go();
    await db.batch((b) {
      b.insertAll(db.knownDeviceLists, lists);
      b.insertAll(db.knownDeviceListMembers, members);
    });
    expect(await web.directory.devicesOf(phoneId), contains(tabletId));
    final service = web.spaces.service!;
    final before = sent(web, tabletId);

    // The refresh fails: not even the still listed phone gets anything.
    final toPhone = sent(web, phoneId);
    FakeDeviceApi.duringDeviceList = () async => throw StateError('offline');
    addTearDown(() => FakeDeviceApi.duringDeviceList = null);
    await expectLater(
      service.shareKeysWithOwnDevices(force: true),
      throwsStateError,
    );
    await web.spaces.sync();
    expect(sent(web, tabletId), before);
    expect(sent(web, phoneId), toPhone);

    // The refresh works: the revocation is learned first, the tablet is
    // skipped, the phone (still ours) is served.
    FakeDeviceApi.duringDeviceList = null;
    await service.shareKeysWithOwnDevices(force: true);
    expect(sent(web, tabletId), before);
    expect(sent(web, phoneId), greaterThan(toPhone));
    expect(await web.directory.devicesOf(phoneId), isNot(contains(tabletId)));
  });

  test('a tablet linked while the phone does nothing after the scan (the '
      'app went to the background) is served by the WEB: space keys and '
      'the identity signing key, so it reads the spaces and can sign as '
      'the identity (any-device-management C1, C2)', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    // The phone reacts to no link event: what it would push at a link
    // never leaves it. It only signs the device lists.
    phone.linkHook = false;
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();
    await link(phone, web);
    // The phone is opened once: its sync serves the web.
    await phone.spaces.sync();
    await settleAll([phone, web]);
    await expectReady(web, ids);
    await until(
      () async =>
          await web.device.keys.getSyncedIdentitySigningKeyPair() != null,
    );
    await web.spaces.sync();
    final phoneSends = phone.hub.directSends.length;

    final tablet = await node(tabletId);
    await tablet.start();
    await tablet.spaces.sync();
    await link(phone, tablet);
    await settleAll([phone, web, tablet]);

    await expectReady(tablet, ids);
    await until(
      () async =>
          await tablet.device.keys.getSyncedIdentitySigningKeyPair() != null,
    );
    final copy = await tablet.device.keys.getSyncedIdentitySigningKeyPair();
    expect(
      (await copy!.extractPublicKey()).bytes,
      (await (await phone.device.keys.getSigningKeyPair()).extractPublicKey())
          .bytes,
    );
    expect(
      phone.hub.directSends.length,
      phoneSends,
      reason: 'the phone sent nothing after the tablet was linked',
    );
    // At least two `space-key` and one `identity-key` (the web may also
    // answer the tablet's own key requests), every one of them through
    // the relay the server checks.
    expect(sent(web, tabletId), greaterThanOrEqualTo(3));
    expect(
      web.hub.ownDeviceSends.where((s) => s.$1 == tabletId),
      hasLength(sent(web, tabletId)),
    );
  });

  test('review 6: the key push at a link fails (hub away, budget used up) '
      'while both devices stay connected: the phone tries again by itself, '
      'no reconnect, no second link, and the web can sign', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    phone.ownDeviceRetryAfter = const Duration(milliseconds: 500);
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    await phoneSpaces(phone);
    final web = await freshWeb();

    phone.hub.failDirectSends = true;
    await link(phone, web);
    await settleAll([phone, web]);
    expect(sent(phone, webId), 0);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    // Nothing else happens: no sync, no reconnect, no link event.
    phone.hub.failDirectSends = false;
    await until(
      () async =>
          await web.device.keys.getSyncedIdentitySigningKeyPair() != null,
    );
    expect(
      (await (await web.device.keys.getSyncedIdentitySigningKeyPair())!
              .extractPublicKey())
          .bytes,
      (await (await phone.device.keys.getSigningKeyPair()).extractPublicKey())
          .bytes,
    );
  });

  test('review 7: the web publishes its identity key capability only after '
      'the link (its publish failed): the push ends without an error, and '
      'the phone still tries again by itself', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    phone.ownDeviceRetryAfter = const Duration(milliseconds: 500);
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    await phoneSpaces(phone);
    final web = await freshWeb();

    // The server does not list `idkey1` for the web, and the web's next
    // publish does not get through.
    final listed = server.spaceServer.devices[webId]!;
    final published = listed.capabilities;
    listed.capabilities = [
      for (final c in published)
        if (c != capabilityIdentityKey) c,
    ];
    server.spaceServer.beforeCall = (device, method) {
      if (device == webId && method == 'putCapabilities') {
        throw const SpaceApiException(503, 'http_503');
      }
    };
    await link(phone, web);
    await settleAll([phone, web]);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    // The capability appears; nothing else happens (no sync, no link).
    server.spaceServer.beforeCall = null;
    listed.capabilities = published;
    await until(
      () async =>
          await web.device.keys.getSyncedIdentitySigningKeyPair() != null,
    );
  });

  test('review 10: the web\'s publication of its capabilities at the link '
      'meets a busy server; it publishes again by itself, with no '
      'reconnect, and the phone\'s retry then hands it the identity '
      'key', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    phone.ownDeviceRetryAfter = const Duration(milliseconds: 500);
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    await phoneSpaces(phone);
    final web = await node(webId);
    web.ownDeviceRetryAfter = const Duration(milliseconds: 500);
    await web.start();
    await web.spaces.sync();

    // The server lost `idkey1` of the web, and the publication of the
    // sync that follows the link is answered 503, once.
    final listed = server.spaceServer.devices[webId]!;
    listed.capabilities = [
      for (final c in listed.capabilities)
        if (c != capabilityIdentityKey) c,
    ];
    var refused = 0;
    server.spaceServer.beforeCall = (device, method) {
      if (device == webId && method == 'putCapabilities' && refused == 0) {
        refused++;
        throw const SpaceApiException(503, 'http_503');
      }
    };
    await link(phone, web);

    // Nothing else happens: no sync, no reconnect, no second link.
    await until(() => listed.capabilities.contains(capabilityIdentityKey));
    expect(refused, 1);
    await until(
      () async =>
          await web.device.keys.getSyncedIdentitySigningKeyPair() != null,
    );
  });

  // Review 4 of 1.6.0. The phone's pushes are bounded; here it never
  // tries by itself at all (an hour between retries), which is where a
  // phone that used up its retries stands.
  test('staggered update: the web gets the app with the identity key after '
      'the phone stopped trying. Both stay connected, no link, no sync of '
      'the phone: the web asks and the phone hands it the key', () async {
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    phone.ownDeviceRetryAfter = const Duration(hours: 1);
    await phone.start();
    await phone.spaces.sync();
    await phoneSpaces(phone);
    final web = await freshWeb();

    // The web runs an app before 1.6.0: whatever it publishes, the server
    // never lists `idkey1` for it.
    final listed = server.spaceServer.devices[webId]!;
    void withoutIdentityKey() => listed.capabilities = [
      for (final c in listed.capabilities)
        if (c != capabilityIdentityKey) c,
    ];
    withoutIdentityKey();
    server.spaceServer.afterCall = (device, method) {
      if (device == webId && method == 'putCapabilities') withoutIdentityKey();
    };
    await link(phone, web);
    await settleAll([phone, web]);
    await settleAll([phone, web]);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    // The web is updated and started; an app before 1.6.0 never asked.
    server.spaceServer.afterCall = null;
    await (web.db.delete(
      web.db.backupState,
    )..where((s) => s.key.equals(identityKeyRequestedKey))).go();
    await web.spaces.sync();
    await until(
      () async =>
          await web.device.keys.getSyncedIdentitySigningKeyPair() != null,
    );
    expect(
      (await (await web.device.keys.getSyncedIdentitySigningKeyPair())!
              .extractPublicKey())
          .bytes,
      (await (await phone.device.keys.getSigningKeyPair()).extractPublicKey())
          .bytes,
    );
  });

  test('review 8: a link the phone only sees at its next sync (it was away) '
      'and a space key push that ends unserved there (the web has not '
      'published spaces1 yet): the phone tries again by itself', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId)
      ..linkHook = false;
    phone.ownDeviceRetryAfter = const Duration(milliseconds: 500);
    // No inbox: the web's key requests stay unread, so only the push of
    // the phone can bring the keys.
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();

    final listed = server.spaceServer.devices[webId]!;
    final published = listed.capabilities;
    listed.capabilities = [
      for (final c in published)
        if (c != capabilitySpaces) c,
    ];
    server.spaceServer.beforeCall = (device, method) {
      if (device == webId && method == 'putCapabilities') {
        throw const SpaceApiException(503, 'http_503');
      }
    };
    await link(phone, web);
    await settleAll([web]);
    // The reconnect sync: the pass inside it serves nobody, without an
    // error. The identity key push of the same sync succeeds, so nothing
    // but the space key pass itself can ask for the retry.
    await phone.spaces.sync();
    expect(sent(phone, webId), 1, reason: 'the identity key only');
    expect(
      await web.device.keys.getSyncedIdentitySigningKeyPair(),
      isNull,
      reason: 'not read yet',
    );

    // The capability appears; no sync, no reconnect, no link event.
    server.spaceServer.beforeCall = null;
    listed.capabilities = published;
    await until(() => sent(phone, webId) > 1);
    await settleAll([web]);
    await expectReady(web, ids);
  });

  test('review 10: a key request of an own device the server no longer '
      'lists, or on a server without the checked relay, is dropped from '
      'the control queue and the rows behind it are handled', () async {
    final phone = await node(phoneId);
    await phone.start();
    await phone.spaces.sync();
    final (first, _, _) = await phoneSpaces(phone);
    // A device that was ours when it asked (the row says so) and is not
    // in our list now.
    await node(webId);
    final request = SpaceKeyRequestPayload(
      spaceId: first,
      want: [SpaceKeyWant(scopeId: first, epoch: 1)],
    ).encode();
    Future<void> enqueue(String id) => phone.controls.enqueue(
      messageId: id,
      type: spaceKeyRequestType,
      body: request,
      senderDeviceId: webId,
      senderIdentityId: phoneId,
    );
    Future<List<String>> queued() async => [
      for (final r in await (phone.db.select(
        phone.db.backupState,
      )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get())
        r.key,
    ];

    await enqueue('removed-1');
    await enqueue('removed-2');
    expect(await queued(), hasLength(2));
    await phone.controls.drain();
    expect(await queued(), isEmpty, reason: 'not_own_device is final');

    phone.hub.noOwnDeviceRelay = true;
    await enqueue('old-server-1');
    await enqueue('old-server-2');
    await phone.controls.drain();
    expect(await queued(), isEmpty, reason: 'no relay, no fallback: final');
    expect(sent(phone, webId), 0);
  });

  test('a companion that is removed and linked again is served again, and a '
      'device outside the own list never gets a key', () async {
    // Asserts the identity key copy too (C2, off in 1.5.0).
    SpaceNode.enableIdentityKeyCopy();
    final phone = await node(phoneId);
    await phone.start();
    await phone.spaces.sync();
    final bob = await node(bobId);
    await bob.start();
    await bob.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();
    await link(phone, web);
    await settleAll([phone, web]);
    await expectReady(web, ids);

    await phone.devices!.removeCompanions({webId});
    await until(() => !web.devices!.isCompanion);
    await settleAll([phone, web]);
    // The wipe took the rows and the keys with them, and the identity
    // signing key the web was handed.
    expect(await web.db.select(web.db.spaces).get(), isEmpty);
    expect(await web.db.select(web.db.spaceKeys).get(), isEmpty);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
    await phone.spaces.sync();
    final before = sent(phone, webId);
    expect(
      await (phone.db.select(
        phone.db.backupState,
      )..where((s) => s.key.like('$ownKeysServedKeyPrefix%'))).get(),
      isEmpty,
      reason: 'the marker of a device that left the list is dropped',
    );

    await link(phone, web);
    await settleAll([phone, web]);
    await expectReady(web, ids);
    expect(sent(phone, webId), greaterThanOrEqualTo(before + 3));
    expect(
      await web.device.keys.getSyncedIdentitySigningKeyPair(),
      isNotNull,
      reason: 'linked again: handed the identity key again',
    );
    // Bob is a stranger to both spaces: nothing was ever sent to him.
    expect(sent(phone, bobId), 0);
    expect(sent(web, bobId), 0);
  });

  // 1.6.0, V2c: the linked device that created the space is no device of
  // the identity any more when the phone finally reads its message. That
  // message is the only copy of the key.
  test('a space created on the web while the phone was not reading, THEN '
      'the web removed: the phone still gets the space, its name and its '
      'key from the queued message', () async {
    final phone = await node(phoneId);
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final web = await freshWeb();
    await link(phone, web);
    await settleAll([phone, web]);

    final spaceId = await web.spaces.createSpace(
      name: 'Made on the web',
      defaultChannelName: 'general',
    );
    await settleAll([phone, web]);
    // The key waits in the phone's queue; nothing here holds it yet.
    expect(await phone.db.select(phone.db.spaceKeys).get(), isEmpty);

    await phone.devices!.removeCompanions({webId});
    await until(() => !web.devices!.isCompanion);
    await settleAll([phone, web]);
    expect(await web.db.select(web.db.spaceKeys).get(), isEmpty);

    // The phone reads its messages now.
    phone.startInbox();
    await phone.spaces.sync();
    await until(
      () => phone.spaces.spaces.any(
        (s) => s.spaceId == spaceId && s.keyState == SpaceKeyState.ready,
      ),
    );
    expect(
      phone.spaces.spaces.singleWhere((s) => s.spaceId == spaceId).name,
      'Made on the web',
    );
  });

  group('the off mode, as 1.5.0 shipped (C2 off)', () {
    setUp(SpaceNode.disableIdentityKeyCopy);

    test('a web app linked after the spaces existed gets the space keys '
        'and nothing else: no identity key is sent, the web holds no copy '
        'and does not announce that it takes one', () async {
      final phone = await node(phoneId);
      // No inbox: only the push of the link event can bring the keys.
      await phone.start(withInbox: false);
      await phone.spaces.sync();
      final ids = await phoneSpaces(phone);
      final web = await freshWeb();

      await link(phone, web);
      await settleAll([phone, web]);

      await expectReady(web, ids);
      // One `space-key` per space, no `identity-key`.
      expect(sent(phone, webId), 2);
      expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
      for (final id in [phoneId, webId]) {
        expect(
          server.spaceServer.devices[id]!.capabilities,
          isNot(contains(capabilityIdentityKey)),
        );
      }
      expect(
        await (phone.db.select(
          phone.db.backupState,
        )..where((s) => s.key.like('identity-key-served:%'))).get(),
        isEmpty,
      );
      // Later syncs of either device send nothing more.
      await phone.spaces.sync();
      await web.spaces.sync();
      await settleAll([phone, web]);
      expect(sent(phone, webId), 2);
      expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
    });

    test('a web that a pre-release build handed the identity key: the copy '
        'is not used for invites, and the web still manages the space '
        '(C1): its own invite works', () async {
      final phone = await node(phoneId);
      await phone.start(withInbox: false);
      await phone.spaces.sync();
      final ids = await phoneSpaces(phone);
      final invite = await phone.spaces.createInvite(ids.$1);
      final web = await freshWeb();
      await link(phone, web);
      await settleAll([phone, web]);
      await expectReady(web, ids);
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );

      // The phone's invite: listed, but its link is not rebuilt here.
      final onWeb = (await web.spaces.invites(ids.$1)).single;
      expect(onWeb.hasSecret, isFalse);
      expect(onWeb.link, isNull);

      // The web makes its own (random secret, stored on the web).
      final own = await web.spaces.createInvite(ids.$1);
      expect(own, isNot(invite));
      expect(await web.db.select(web.db.spaceInvitesLocal).get(), hasLength(1));
      final preview = await web.spaces.service!.previewInvite(own);
      expect(preview.state!.name, 'Jay dev');
    });
  });
}
