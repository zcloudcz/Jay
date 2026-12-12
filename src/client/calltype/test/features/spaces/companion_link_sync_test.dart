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

import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/spaces/lost_channels.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import 'space_node.dart';

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';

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
    expect(web.spaces.isCompanion, isTrue);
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
      'and the phone pushes its keys at the link', () async {
    final phone = await node(phoneId);
    await phone.start();
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();

    await link(phone, web);
    await settleAll([phone, web]);

    await expectReady(web, ids);
    // At least one `space-key` per space from the phone (both keys of the
    // second space in one message); the web's own requests, if they raced
    // ahead of the push, are answered on top.
    final pushed = sent(phone, webId);
    expect(pushed, greaterThanOrEqualTo(2));
    // Served once: a later sync of the phone sends nothing again.
    await phone.spaces.sync();
    expect(sent(phone, webId), pushed);
    final marker = await (phone.db.select(
      phone.db.backupState,
    )..where((s) => s.key.equals('$ownKeysServedKeyPrefix$webId'))).get();
    expect(marker, hasLength(1));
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
    expect(sent(web, phoneId), 2, reason: 'one request per space');

    // The owner opens the phone app: it only reads its queue.
    phone.startInbox();
    await settleAll([phone, web]);
    await expectReady(web, ids);
  });

  test('the phone missed the link event (killed right after the scan): its '
      'next sync pushes the keys without any request being answered', () async {
    final phone = await node(phoneId)
      ..linkHook = false;
    await phone.start(withInbox: false);
    await phone.spaces.sync();
    final ids = await phoneSpaces(phone);
    final web = await freshWeb();
    await link(phone, web);
    await settleAll([web]);
    expect(sent(phone, webId), 0);

    // Still no inbox on the phone: the web's requests stay unread.
    await phone.spaces.sync();
    await settleAll([web]);
    await expectReady(web, ids);
    expect(sent(phone, webId), 2);
  });

  test('a companion that is removed and linked again is served again, and a '
      'device outside the own list never gets a key', () async {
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
    // The wipe took the rows and the keys with them.
    expect(await web.db.select(web.db.spaces).get(), isEmpty);
    expect(await web.db.select(web.db.spaceKeys).get(), isEmpty);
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
    expect(sent(phone, webId), greaterThanOrEqualTo(before + 2));
    // Bob is a stranger to both spaces: nothing was ever sent to him.
    expect(sent(phone, bobId), 0);
    expect(sent(web, bobId), 0);
  });
}
