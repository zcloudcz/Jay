// Spaces app flows over FakeMultiDeviceServer (package S09): real
// databases, ratchets, inboxes, key-message queues and SpaceControllers;
// only the hub and the HTTP API are in memory.
//
// arch-spaces-channels.md sections 6 and 8, AC-A2, AC-A9 (flow), and the
// Buzz regressions "invited member ends up with no channels" and "bots not
// visible to all members" (README.md, regression table).

import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_error.dart';
import 'package:calltype/features/spaces/space_models.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';
import 'space_node.dart';

const ownerId = 'a0000000-0000-4000-8000-000000000001';
const ownerWebId = 'a0000000-0000-4000-8000-000000000002';
const ownerOldWebId = 'a0000000-0000-4000-8000-000000000003';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const carolId = 'c0000000-0000-4000-8000-000000000001';
const botId = 'd0000000-0000-4000-8000-000000000001';

/// A server that predates spaces: every spaces route answers 404.
class _OldServerApi extends FakeSpaceApi {
  _OldServerApi(super.server, super.device);

  @override
  Future<List<SpaceSummary>> listSpaces() async =>
      throw const SpaceApiException(404, '');

  @override
  Future<void> putCapabilities(String deviceId, List<String> c) async =>
      throw const SpaceApiException(404, '');
}

void main() {
  late FakeMultiDeviceServer server;
  final nodes = <SpaceNode>[];

  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<SpaceNode> node(String id, {String? primary, String? handle}) async {
    final n = await SpaceNode.create(
      server,
      id,
      primary: primary,
      handle: handle ?? 'CT-${id.substring(0, 4).toUpperCase()}-0000',
    );
    nodes.add(n);
    return n;
  }

  /// [phone] signs a list with [companions]; every device verifies it.
  Future<void> link(SpaceNode phone, List<SpaceNode> companions) async {
    await server.link(phone.device, [
      for (final c in companions) c.device,
    ], version: 1);
    await phone.directory.refresh(phone.id, ensurePinned: (_) async {});
    for (final c in companions) {
      await c.directory.refresh(
        phone.id,
        ensurePinned: server.pinFor(c.device),
      );
    }
  }

  Future<void> addBot() async {
    final bot = await TestDevice.create(botId);
    server.add(bot);
    await server.registerSpaceDevice(bot, isBot: true, handle: 'CT-B0T0-0001');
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

  test('create: the owner sees the space and its default channel, the '
      'capable companion gets the key over the inbox and shows the names, '
      'the old companion gets no key message, and the companion manages '
      'like the phone: a space it creates shows on the phone with its name '
      '(AC-A7 at app level, any-device-management C1)', () async {
    final owner = await node(ownerId);
    final web = await node(ownerWebId, primary: ownerId);
    final oldWeb = await node(ownerOldWebId, primary: ownerId);
    await link(owner, [web, oldWeb]);
    await owner.start();
    await web.start();
    // The new companion publishes `spaces1`; the old one never does.
    await web.spaces.sync();

    final spaceId = await owner.spaces.createSpace(
      name: 'Jay dev',
      emoji: '🚀',
      defaultChannelName: 'general',
    );
    final item = owner.spaces.spaces.single;
    expect(item.spaceId, spaceId);
    expect(item.name, 'Jay dev');
    expect(item.emoji, '🚀');
    expect(item.role, 'owner');
    expect(item.keyState, SpaceKeyState.ready);
    final detail = (await owner.spaces.loadDetail(spaceId))!;
    expect(detail.channels.single.name, 'general');
    expect(detail.channels.single.isDefault, isTrue);
    expect(detail.people.single.identityId, ownerId);
    expect(detail.people.single.isSelf, isTrue);
    expect(detail.canManage, isTrue);
    expect(detail.capacity.members, 1);
    expect(detail.capacity.membersLeft, 99);

    // Exactly one key message, to the capable companion (5.4, AC-A7).
    final keySends = [for (final s in owner.hub.directSends) s.$1];
    expect(keySends, [ownerWebId]);

    await web.settle();
    await web.spaces.sync();
    final onWeb = web.spaces.spaces.single;
    expect(onWeb.name, 'Jay dev');
    expect(onWeb.keyState, SpaceKeyState.ready);
    expect(web.spaces.service!.isCompanion, isTrue);
    final webDetail = (await web.spaces.loadDetail(spaceId))!;
    expect(webDetail.channels.single.name, 'general');
    // By identity: the owner's companion is the owner.
    expect(webDetail.canManage, isTrue);
    expect(webDetail.canInvite, isTrue);
    expect(webDetail.canCreateChannel, isTrue);
    // No row, no unread, a control marker only.
    expect(await web.db.select(web.db.messages).get(), isEmpty);
    expect(
      (await web.conversation(webDetail.channels.single.groupId))!.unreadCount,
      0,
    );
    // A space created on the companion belongs to the identity: the phone
    // gets its key from the web over the own-device relay and shows it.
    final webSpace = await web.spaces.createSpace(
      name: 'From web',
      defaultChannelName: 'lobby',
    );
    expect(server.spaceServer.spaces[webSpace]!.members, {ownerId: 'owner'});
    await owner.settle();
    await owner.spaces.sync();
    // WHY a wait: the phone of this test publishes `spaces1` only in the
    // sync above, so the web could not push at the create; the phone asks
    // and the web's answer is a message of its own. It used to land
    // inside the sync only because that sync happened to send something
    // itself (a key the web already had, which is no longer sent twice).
    await until(
      () => owner.spaces.spaces.any(
        (s) => s.spaceId == webSpace && s.keyState == SpaceKeyState.ready,
      ),
    );
    final onPhone = owner.spaces.spaces.singleWhere(
      (s) => s.spaceId == webSpace,
    );
    expect(onPhone.name, 'From web');
    expect(onPhone.role, 'owner');
    expect(onPhone.keyState, SpaceKeyState.ready);
    expect(
      (await owner.spaces.loadDetail(webSpace))!.channels.single.name,
      'lobby',
    );
    // The channel is not a Home conversation.
    final channel = (await owner.conversation(detail.channels.single.groupId))!;
    expect(SpaceController.isHomeConversation(channel), isFalse);
  });

  test('join by link with every other member offline and an empty identity '
      'store lists every channel with its real name (AC-A2, Buzz: invited '
      'member has channels); invites carry hasSecret and usable', () async {
    final owner = await node(ownerId);
    await owner.start();
    final spaceId = await owner.spaces.createSpace(
      name: 'Release',
      description: 'Ship it',
      defaultChannelName: 'general',
    );
    await owner.spaces.createChannel(spaceId, name: 'random');
    final link = await owner.spaces.createInvite(spaceId);
    final invites = await owner.spaces.invites(spaceId);
    expect(invites.single.hasSecret, isTrue);
    expect(invites.single.link, link);
    expect(invites.single.usable, isTrue);
    expect(invites.single.canShare, isTrue);
    expect(
      server.spaceServer.spaces[spaceId]!.invites.values.single.maxUses,
      25,
      reason: 'ui.md default',
    );
    // The owner goes away; nothing of it runs from here on.

    final carol = await node(carolId);
    await carol.start();
    expect(await carol.db.select(carol.db.contacts).get(), isEmpty);
    final preview = await carol.spaces.previewInvite(link);
    expect(preview.name, 'Release');
    expect(preview.description, 'Ship it');
    expect(preview.memberCount, 1);
    expect(preview.inviterId, ownerId);
    expect(preview.inviterName, isNull, reason: 'not a contact');
    expect(preview.alreadyMember, isFalse);

    final joined = await carol.spaces.joinByLink(link);
    expect(joined.channels, isNotEmpty);
    expect({for (final c in joined.channels) c.name}, {'general', 'random'});
    final item = carol.spaces.spaces.single;
    expect(item.name, 'Release');
    expect(item.role, 'member');
    final detail = (await carol.spaces.loadDetail(spaceId))!;
    expect([for (final c in detail.channels) c.name], ['general', 'random']);
    expect(detail.channels.every((c) => c.isMember), isTrue);
    expect(detail.joinedAt, isNotNull, reason: 'late-joiner boundary');
    expect(detail.canManage, isFalse);
    expect(detail.canCreateChannel, isTrue, reason: 'default setting');
    expect(detail.canInvite, isFalse);
    expect((await carol.spaces.previewInvite(link)).alreadyMember, isTrue);

    // A malformed link is its own error, unlike an unusable invite.
    await expectLater(
      carol.spaces.previewInvite('https://example.com/nope'),
      throwsA(
        isA<SpaceFailure>().having(
          (f) => f.error,
          'error',
          SpaceError.invalidLink,
        ),
      ),
    );
    await owner.spaces.revokeInvite(spaceId, invites.single.inviteId);
    final revoked = (await owner.spaces.invites(spaceId)).single;
    expect(revoked.revoked, isTrue);
    expect(revoked.hasSecret, isFalse, reason: 'the secret is forgotten');
    expect(revoked.canShare, isFalse);
    final dave = await node('e0000000-0000-4000-8000-000000000001');
    await dave.start();
    await expectLater(
      dave.spaces.joinByLink(link),
      throwsA(
        isA<SpaceFailure>().having(
          (f) => f.error,
          'error',
          SpaceError.inviteUnusable,
        ),
      ),
    );
  });

  test('three members and a companion see the same roster with the bot '
      '(AC-A9 flow, Buzz: bots visible to all members); the companion can '
      'copy an invite link made on the phone', () async {
    final owner = await node(ownerId);
    final web = await node(ownerWebId, primary: ownerId);
    final bob = await node(bobId);
    final carol = await node(carolId);
    await link(owner, [web]);
    await addBot();
    for (final n in [owner, web, bob, carol]) {
      await n.start();
    }
    final spaceId = await owner.spaces.createSpace(
      name: 'Team',
      defaultChannelName: 'general',
    );
    final link1 = await owner.spaces.createInvite(spaceId);
    await bob.spaces.joinByLink(link1);
    await owner.spaces.addMember(spaceId, botId);
    // Carol joins after the bot was added (a late joiner).
    await carol.spaces.joinByLink(link1);

    Future<(Set<String>, Set<String>)> roster(SpaceNode n) async {
      await n.spaces.sync();
      final d = (await n.spaces.loadDetail(spaceId))!;
      return (
        {for (final p in d.people) p.identityId},
        {for (final b in d.bots) b.identityId},
      );
    }

    for (final n in [owner, web, bob, carol]) {
      final (people, bots) = await roster(n);
      expect(people, {ownerId, bobId, carolId}, reason: n.id);
      expect(bots, {botId}, reason: n.id);
    }
    final bots = (await carol.spaces.loadDetail(spaceId))!.bots;
    expect(bots.single.isBot, isTrue);
    expect(bots.single.userHandle, 'CT-B0T0-0001');

    // Names (any-device-management C3): my own name for the contact, else
    // the profile name, else the handle; bots follow the same rule. The
    // bug report: bots listed as bare CT-XXXX-XXXX codes.
    expect(bots.single.displayName, isNull, reason: 'no profile name yet');
    server.spaceServer.devices[botId]!.displayName = 'Hermes';
    server.spaceServer.devices[carolId]!.displayName = '   ';
    await carol.spaces.sync();
    final forCarol = (await carol.spaces.loadDetail(spaceId))!;
    expect(forCarol.bots.single.displayName, 'Hermes');
    expect(forCarol.bots.single.profileName, isNull);
    for (final (id, handle, name) in [
      (botId, 'CT-B0T0-0001', 'My helper'),
      (bobId, 'CT-B000-0000', 'Bobby'),
    ]) {
      await owner.db
          .into(owner.db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: id,
              userHandle: handle,
              displayName: Value(name),
              identityKey: Uint8List(0),
              addedAt: DateTime.utc(2026, 12, 17),
            ),
          );
    }
    await owner.spaces.sync();
    final forOwner = (await owner.spaces.loadDetail(spaceId))!;
    expect(forOwner.bots.single.displayName, 'My helper');
    expect(forOwner.bots.single.profileName, 'Hermes');
    final people = {for (final p in forOwner.people) p.identityId: p};
    expect(people[bobId]!.displayName, 'Bobby');
    expect(people[bobId]!.profileName, isNull);
    // A blank profile name is no name: the handle is shown.
    expect(people[carolId]!.displayName, isNull);
    expect(people[carolId]!.userHandle, isNotEmpty);
    // Sorted by what is shown: Bobby before Carol's handle (both members).
    expect(forOwner.people.map((p) => p.identityId).toList(), [
      ownerId,
      bobId,
      carolId,
    ]);

    // S3 (1.9.0): the names were a snapshot of the load. A nickname that
    // arrives later (contact sync on a companion) or changes (a rename on
    // the phone) now shows in the open space without any reload by the
    // screen: no sync(), no loadDetail() below.
    String? shownFor(String id) => owner.spaces
        .detail(spaceId)!
        .people
        .firstWhere((p) => p.identityId == id)
        .displayName;
    Future<void> shows(String id, String? name) async {
      final limit = DateTime.now().add(const Duration(seconds: 5));
      while (shownFor(id) != name && DateTime.now().isBefore(limit)) {
        await pumpEventQueue();
      }
      expect(shownFor(id), name);
    }

    await (owner.db.update(owner.db.contacts)
          ..where((c) => c.deviceId.equals(bobId)))
        .write(const ContactsCompanion(displayName: Value('Robert')));
    await shows(bobId, 'Robert');
    await owner.db
        .into(owner.db.contacts)
        .insert(
          ContactsCompanion.insert(
            deviceId: carolId,
            userHandle: 'CT-CAR0-0000',
            displayName: const Value('Caroline'),
            identityKey: Uint8List(0),
            addedAt: DateTime.utc(2026, 12, 21),
          ),
        );
    await shows(carolId, 'Caroline');
    // The nickname removed again: back to the handle.
    await (owner.db.delete(
      owner.db.contacts,
    )..where((c) => c.deviceId.equals(carolId))).go();
    await shows(carolId, null);

    final onWeb = (await web.spaces.invites(spaceId)).single;
    // Created on the phone. With the identity key on the web (C2) the
    // link secret follows from it (review 12 of 1.5.0); as 1.5.0 ships
    // (C2 off) the web lists the invite without its link.
    if (web.identityKeyCopy) {
      expect(onWeb.hasSecret, isTrue);
      expect(onWeb.link, link1);
      expect(onWeb.canShare, isTrue);
    } else {
      expect(onWeb.hasSecret, isFalse);
      expect(onWeb.link, isNull);
      expect(onWeb.canShare, isFalse);
    }
  });

  test('removal and rotation: the removed member keeps read-only history '
      'without keys, the remaining member gets the new key through the '
      'inbox, and the owner\'s invite is re-wrapped (not stale)', () async {
    final owner = await node(ownerId);
    final bob = await node(bobId);
    final carol = await node(carolId);
    for (final n in [owner, bob, carol]) {
      await n.start();
    }
    final spaceId = await owner.spaces.createSpace(
      name: 'Board',
      defaultChannelName: 'general',
    );
    final invite = await owner.spaces.createInvite(spaceId);
    await bob.spaces.joinByLink(invite);
    await carol.spaces.joinByLink(invite);
    // Both publish `spaces1`, so the rotator can send them the new key.
    await bob.spaces.sync();
    await carol.spaces.sync();
    final channelId = (await bob.spaces.loadDetail(
      spaceId,
    ))!.channels.single.groupId;

    await owner.spaces.removeMember(spaceId, bobId);
    final epoch = server.spaceServer.spaces[spaceId]!.keyEpoch;
    expect(epoch, 2, reason: 'the owner rotated at once');
    expect(server.spaceServer.spaces[spaceId]!.rekeyPending, isFalse);

    await settleAll([carol, bob]);
    await carol.spaces.sync();
    expect(carol.spaces.spaces.single.keyState, SpaceKeyState.ready);
    expect(
      (await carol.spaces.loadDetail(spaceId))!.channels.single.name,
      'general',
    );
    expect(
      await (carol.db.select(
        carol.db.spaceKeys,
      )..where((k) => k.epoch.equals(2) & k.status.equals('current'))).get(),
      hasLength(1),
    );

    await bob.spaces.sync();
    expect(bob.spaces.lastSyncError, isNull);
    expect(bob.spaces.spaces, isEmpty);
    expect(bob.spaces.removedSpaces.single.spaceId, spaceId);
    final kept = (await bob.conversation(channelId))!;
    expect(kept.channelArchived, isTrue, reason: 'read only');
    expect(kept.title, 'general', reason: 'history and title stay');
    expect(await bob.db.select(bob.db.spaceKeys).get(), isEmpty);
    expect(
      [for (final s in owner.hub.directSends) s.$1],
      isNot(contains(bobId)),
      reason: 'the removed member never got the new key',
    );
    expect([for (final s in owner.hub.directSends) s.$1], contains(carolId));

    final invites = await owner.spaces.invites(spaceId);
    expect(invites.single.stale, isFalse);
    expect(invites.single.usable, isTrue);
  });

  test(
    'a rotation started on a linked device hands the new key to the '
    'devices a member has NOW: a web session the member revoked, still '
    'in the rotator\'s stored list, gets nothing (review 3 of 1.5.0)',
    () async {
      const bobWebId = 'b0000000-0000-4000-8000-000000000002';
      final owner = await node(ownerId);
      final ownerWeb = await node(ownerWebId, primary: ownerId);
      final bob = await node(bobId);
      final bobWeb = await node(bobWebId, primary: bobId);
      final carol = await node(carolId);
      final all = [owner, ownerWeb, bob, bobWeb, carol];
      for (final n in all) {
        await n.start();
      }
      await link(owner, [ownerWeb]);
      await link(bob, [bobWeb]);
      // Everybody publishes `spaces1` before anybody looks: a sender caches
      // a device's capabilities for 10 minutes.
      for (final n in all) {
        await n.spaces.sync();
      }
      final spaceId = await owner.spaces.createSpace(
        name: 'Board',
        defaultChannelName: 'general',
      );
      final invite = await owner.spaces.createInvite(spaceId);
      await bob.spaces.joinByLink(invite);
      await carol.spaces.joinByLink(invite);
      await settleAll(all);
      for (final n in all) {
        await n.spaces.sync();
      }
      await settleAll(all);
      expect(ownerWeb.spaces.spaces.single.keyState, SpaceKeyState.ready);
      // The rotator verified Bob's list while the web session was in it ...
      await ownerWeb.directory.refresh(
        bobId,
        ensurePinned: server.pinFor(ownerWeb.device),
      );
      expect(await ownerWeb.directory.devicesOf(bobId), [bobId, bobWebId]);
      // ... and Bob revokes it without the rotator hearing about it.
      await server.link(bob.device, [], version: 2);

      await ownerWeb.spaces.removeMember(spaceId, carolId);
      final s = server.spaceServer.spaces[spaceId]!;
      expect(s.keyEpoch, 2, reason: 'the companion rotated at once');
      expect(s.rekeyPending, isFalse);
      expect(
        await ownerWeb.directory.devicesOf(bobId),
        [bobId, bobWebId],
        reason: 'the stored list is still the old one',
      );

      final bound = ownerWeb.hub.identityBoundSends;
      expect(
        bound.where((b) => b.recipient == bobId && !b.refused),
        hasLength(1),
      );
      expect(
        bound.where((b) => b.recipient == bobWebId).single.refused,
        isTrue,
      );
      expect(bound.map((b) => b.recipient), isNot(contains(carolId)));
      expect(
        [for (final m in ownerWeb.hub.directSends) m.$1],
        isNot(contains(bobWebId)),
        reason: 'nothing for the revoked device reached the relay queue',
      );

      // Bob reads on; the owner's phone got the key from its own web device.
      await settleAll([bob, owner]);
      await bob.spaces.sync();
      await owner.spaces.sync();
      for (final n in [bob, owner]) {
        expect(n.spaces.spaces.single.keyState, SpaceKeyState.ready);
        expect(
          await (n.db.select(n.db.spaceKeys)
                ..where((k) => k.epoch.equals(2) & k.status.equals('current')))
              .get(),
          hasLength(1),
        );
      }
    },
  );

  test('a channel message reaches every member through the channel '
      'membership and lands in the channel conversation', () async {
    final owner = await node(ownerId);
    final bob = await node(bobId);
    for (final n in [owner, bob]) {
      await n.start();
    }
    final spaceId = await owner.spaces.createSpace(
      name: 'Chat',
      defaultChannelName: 'general',
    );
    await bob.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
    final channelId = (await owner.spaces.loadDetail(
      spaceId,
    ))!.channels.single.groupId;

    final chat = owner.chat(channelId);
    await chat.sendMessage('hello channel');
    await bob.settle();
    final rows = await bob.db.select(bob.db.messages).get();
    expect(rows.single.body, 'hello channel');
    expect(rows.single.conversationId, channelId);
    final conv = (await bob.conversation(channelId))!;
    expect(conv.spaceId, spaceId);
    expect(conv.unreadCount, 1);
    await bob.spaces.load();
    expect(bob.spaces.spaces.single.unread, 1);
    chat.dispose();
  });

  // Spec 2026-12-15-mentions-and-channel-members section 5 (owner report:
  // "members cannot be added to a channel", "bots do not answer in a
  // channel"): the app's actions over the real send pipeline.
  test('channel members: a bot of the space gets channel messages only after '
      'it is added to the channel; a manager adds a person and a bot to a '
      'private channel and the person reads it at once; a companion '
      'of the owner manages the roster too', () async {
    final owner = await node(ownerId);
    final web = await node(ownerWebId, primary: ownerId);
    final bob = await node(bobId);
    final bot = await node(botId, handle: 'CT-B0T0-0001');
    await link(owner, [web]);
    await server.registerSpaceDevice(
      bot.device,
      isBot: true,
      handle: 'CT-B0T0-0001',
    );
    for (final n in [owner, web, bob, bot]) {
      await n.start();
    }
    await bot.spaces.sync();
    final spaceId = await owner.spaces.createSpace(
      name: 'Team',
      defaultChannelName: 'general',
    );
    await bob.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
    // Every start publishes the capabilities; key messages go only to
    // devices that did.
    await bob.spaces.sync();
    await owner.spaces.addMember(spaceId, botId);
    await settleAll(nodes);
    final detail = (await owner.spaces.loadDetail(spaceId))!;
    final generalId = detail.channels.single.groupId;

    // The bot is in the space and in no channel: the message never leaves
    // for it, whatever the channel's "reply without mention" says.
    final general = owner.chat(generalId);
    addTearDown(general.dispose);
    await general.sendMessage('anybody there');
    await settleAll(nodes);
    expect(await bot.db.select(bot.db.messages).get(), isEmpty);
    expect(
      (await bob.db.select(bob.db.messages).get()).single.body,
      'anybody there',
    );

    final before = (await owner.spaces.channelRoster(spaceId, generalId))!;
    expect(before.membersKnown, isTrue);
    expect(before.members.map((m) => m.identityId).toSet(), {ownerId, bobId});
    expect(before.addableBots.single.identityId, botId);
    expect(before.addablePeople, isEmpty);
    expect(
      before.canRemove(before.members.firstWhere((m) => !m.isSelf)),
      isFalse,
    );
    await owner.spaces.addChannelMember(spaceId, generalId, botId);
    await bot.spaces.sync();

    await general.sendMessage('hello bot, no mention');
    await settleAll(nodes);
    final atBot = await bot.db.select(bot.db.messages).get();
    expect(atBot.single.body, 'hello bot, no mention');
    expect(atBot.single.conversationId, generalId);

    // A person cannot be added to an open channel: it is in it already.
    await expectLater(
      owner.spaces.addChannelMember(spaceId, generalId, bobId),
      throwsA(
        isA<SpaceFailure>().having(
          (f) => f.error,
          'error',
          SpaceError.openChannel,
        ),
      ),
    );

    // A private channel: people and bots are picked later, one by one.
    final boardId = await owner.spaces.createChannel(
      spaceId,
      name: 'board',
      visibility: 'private',
    );
    await owner.spaces.loadDetail(spaceId);
    final board = (await owner.spaces.channelRoster(spaceId, boardId))!;
    expect(board.addablePeople.single.identityId, bobId);
    expect(board.addableBots.single.identityId, botId);
    await owner.spaces.addChannelMember(spaceId, boardId, bobId);
    await owner.spaces.addChannelMember(spaceId, boardId, botId);
    await settleAll(nodes);
    await bob.spaces.sync();
    final atBob = (await bob.spaces.loadDetail(spaceId))!;
    expect(
      atBob.channels.firstWhere((c) => c.groupId == boardId).name,
      'board',
      reason: 'the channel key arrived with the add',
    );
    final chat = owner.chat(boardId);
    addTearDown(chat.dispose);
    await chat.sendMessage('private hello');
    await settleAll(nodes);
    expect(
      (await bob.db.select(bob.db.messages).get()).map((m) => m.body),
      contains('private hello'),
    );
    expect(
      (await bot.db.select(bot.db.messages).get()).map((m) => m.body),
      contains('private hello'),
    );

    final full = (await owner.spaces.channelRoster(spaceId, boardId))!;
    expect(full.members.map((m) => m.identityId).toSet(), {
      ownerId,
      bobId,
      botId,
    });
    expect(full.addablePeople, isEmpty);
    expect(
      full.members.where(full.canRemove).map((m) => m.identityId).toSet(),
      {bobId, botId},
    );
    // Bob is a member, not a manager.
    await bob.spaces.loadDetail(spaceId);
    expect(
      (await bob.spaces.channelRoster(spaceId, boardId))!.canManage,
      isFalse,
    );

    // The owner's companion manages the roster like the phone (by identity).
    await web.spaces.sync();
    await web.spaces.loadDetail(spaceId);
    final onWeb = (await web.spaces.channelRoster(spaceId, boardId))!;
    expect(onWeb.canManage, isTrue);

    await web.spaces.removeChannelMember(spaceId, boardId, botId);
    expect(server.groupMembers(boardId), isNot(contains(botId)));
    await web.spaces.addChannelMember(spaceId, boardId, botId);
    expect(server.groupMembers(boardId), contains(botId));

    await owner.spaces.loadDetail(spaceId);
    await owner.spaces.removeChannelMember(spaceId, boardId, botId);
    expect(server.groupMembers(boardId), isNot(contains(botId)));
    // Review 2: the roster follows the removal without a manual refresh
    // (the listing loaded before it still named the bot), and the bot can
    // be added again.
    final after = (await owner.spaces.channelRoster(spaceId, boardId))!;
    expect(after.channel.botDeviceIds, isNot(contains(botId)));
    expect(after.members.map((m) => m.identityId), isNot(contains(botId)));
    expect(after.addableBots.single.identityId, botId);
    await owner.spaces.addChannelMember(spaceId, boardId, botId);
    expect(server.groupMembers(boardId), contains(botId));
    // A listing that is behind never overrides the member list read live.
    final stale = SpaceChannelRoster.of(
      owner.spaces.detail(spaceId)!,
      owner.spaces
          .detail(spaceId)!
          .channels
          .firstWhere((c) => c.groupId == boardId),
      {ownerId, bobId},
    );
    expect(stale.channel.botDeviceIds, contains(botId));
    expect(stale.members.map((m) => m.identityId).toSet(), {ownerId, bobId});
    expect(stale.addableBots.single.identityId, botId);
  });

  test('SpaceChanged from the hub refreshes an online member; a new app on '
      'an old server hides spaces', () async {
    server.spaceEvents = true;
    final owner = await node(ownerId);
    final bob = await node(bobId);
    await owner.start();
    await bob.start(listenToEvents: true);
    final spaceId = await owner.spaces.createSpace(
      name: 'Live',
      defaultChannelName: 'general',
    );
    await bob.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
    await owner.spaces.createChannel(spaceId, name: 'news');
    await until(() async {
      final rows = await (bob.db.select(
        bob.db.conversations,
      )..where((c) => c.spaceId.equals(spaceId))).get();
      return rows.any((c) => c.title == 'news');
    });

    final old = await node(carolId);
    old.apiOverride = () => _OldServerApi(server.spaceServer, carolId);
    await old.start();
    await old.spaces.sync();
    expect(old.spaces.supported, isFalse);
    expect(old.spaces.spaces, isEmpty);
  });

  test('mixed devices: a member without `spaces1` (installed 1.0.0) gets no '
      'key message and nothing lands in its database; the app republishes '
      'its full capability list at every sync', () async {
    final owner = await node(ownerId);
    final bob = await node(bobId);
    await owner.start();
    await bob.start();
    // Bob never publishes `spaces1` (an installed 1.0.0 app).
    final spaceId = await owner.spaces.createSpace(
      name: 'Mixed',
      defaultChannelName: 'general',
    );
    await owner.spaces.addMember(spaceId, bobId);
    expect(owner.hub.directSends, isEmpty, reason: 'nobody capable');
    expect(await owner.spaces.service!.keys.current(spaceId), isNotNull);
    // Capabilities are published in full at every sync.
    await owner.spaces.sync();
    // Every capability the app supports (spaces1, delegation1, runs1),
    // whatever order the server keeps.
    expect(
      server.spaceServer.devices[ownerId]!.capabilities,
      unorderedEquals(appCapabilities),
    );
    await bob.settle();
    expect(await bob.db.select(bob.db.backupState).get(), isEmpty);
  });

  test('the space list keeps the user\'s own order: new spaces follow the '
      'moved ones, and the order is local (sortOrder)', () async {
    final owner = await node(ownerId);
    await owner.start();
    final a = await owner.spaces.createSpace(
      name: 'A',
      defaultChannelName: 'g',
    );
    final b = await owner.spaces.createSpace(
      name: 'B',
      defaultChannelName: 'g',
    );
    final c = await owner.spaces.createSpace(
      name: 'C',
      defaultChannelName: 'g',
    );
    List<String> order() => [for (final s in owner.spaces.spaces) s.spaceId];
    expect(order(), [a, b, c], reason: 'oldest membership first');
    await owner.spaces.moveSpace(c, 0);
    expect(order(), [c, a, b]);
    final d = await owner.spaces.createSpace(
      name: 'D',
      defaultChannelName: 'g',
    );
    expect(order(), [c, a, b, d], reason: 'a new space appears at the end');
    await owner.spaces.moveSpace(d, 1);
    expect(order(), [c, d, a, b]);
    final rows = await owner.db.select(owner.db.spaces).get();
    expect({for (final r in rows) r.id: r.sortOrder}, {c: 1, d: 2, a: 3, b: 4});
  });

  // S2b (1.9.0) and review 2: "the new channel is not visible until a
  // reload", and the fix for it must not bring back a channel this
  // identity was removed from. Real controllers and databases; no
  // loadDetail() after the screens were opened once.
  test('a created channel is in the open space at once on the creator and '
      'live on another member; a private channel a member was removed from '
      'stays out of its list', () async {
    server.spaceEvents = true;
    final owner = await node(ownerId);
    final bob = await node(bobId);
    await owner.start(listenToEvents: true);
    await bob.start(listenToEvents: true);
    final spaceId = await owner.spaces.createSpace(
      name: 'Studio',
      defaultChannelName: 'general',
    );
    await bob.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
    // Every start publishes the capabilities; key messages go only to
    // devices that did.
    await bob.spaces.sync();
    await settleAll([owner, bob]);
    // Both have the space open.
    await owner.spaces.loadDetail(spaceId);
    await bob.spaces.loadDetail(spaceId);

    Map<String, SpaceChannelRow> shown(SpaceNode n) => {
      for (final c in n.spaces.detail(spaceId)!.channels) c.groupId: c,
    };
    Future<void> eventually(bool Function() done, String what) async {
      final limit = DateTime.now().add(const Duration(seconds: 5));
      while (!done() && DateTime.now().isBefore(limit)) {
        await settleAll([owner, bob]);
      }
      expect(done(), isTrue, reason: what);
    }

    final ops = await owner.spaces.createChannel(spaceId, name: 'ops');
    // The creator: as soon as the create returned.
    expect(shown(owner)[ops]?.name, 'ops');
    expect(shown(owner)[ops]?.isMember, isTrue);
    // Another member with the space open: live, named.
    await eventually(() => shown(bob)[ops]?.name == 'ops', 'bob sees ops');

    final board = await owner.spaces.createChannel(
      spaceId,
      name: 'board',
      visibility: 'private',
      memberIds: [bobId],
    );
    expect(shown(owner)[board]?.name, 'board');
    // The key of a private channel travels as a message behind the
    // create; bob's next sync opens the name with it.
    await owner.spaces.service!.settled();
    await settleAll([owner, bob]);
    await bob.spaces.sync();
    await eventually(() => shown(bob)[board]?.name == 'board', 'bob in board');
    expect(shown(bob)[board]?.isMember, isTrue);

    await owner.spaces.removeChannelMember(spaceId, board, bobId);
    await eventually(
      () => !shown(bob).containsKey(board),
      'the removed channel leaves bob\'s list',
    );
    // Its history stays on the device (read only), and it stays out of
    // the list on every later rebuild, cached or fresh.
    expect(
      await (bob.db.select(
        bob.db.conversations,
      )..where((c) => c.id.equals(board))).getSingleOrNull(),
      isNotNull,
    );
    await bob.spaces.loadDetail(spaceId, refresh: false);
    expect(shown(bob).containsKey(board), isFalse);
    await bob.spaces.loadDetail(spaceId);
    expect(shown(bob).containsKey(board), isFalse);
    expect(shown(bob)[ops]?.name, 'ops');
    expect(shown(owner)[board]?.name, 'board');
  });
}
