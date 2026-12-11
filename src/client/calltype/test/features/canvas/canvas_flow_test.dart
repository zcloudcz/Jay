// Canvas flows over FakeMultiDeviceServer (package S19): real databases,
// keys, SpaceControllers and the CanvasService the app builds in
// buildSpaceRuntime; only the hub and the HTTP API are in memory.
//
// arch-canvas-search-ask.md 1.2 and the "App and core flow" tests: two
// members edit different parts at once, overlapping edits conflict, a
// member without edit right is refused by the server and by receivers, a
// companion publishes, a late joiner by link reads the canvas with nobody
// online, a publish during rekey_pending keeps the draft, a removed member
// cannot read the canvas after the rotation. AC-F2, AC-F3, AC-F4, AC-F11.

import 'package:calltype/features/canvas/canvas_controller.dart';
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../spaces/space_node.dart';

const ownerId = 'a0000000-0000-4000-8000-000000000001';
const ownerWebId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const carolId = 'c0000000-0000-4000-8000-000000000001';

void main() {
  late FakeMultiDeviceServer server;
  final nodes = <SpaceNode>[];

  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<SpaceNode> node(String id, {String? primary}) async {
    final n = await SpaceNode.create(
      server,
      id,
      primary: primary,
      handle: 'CT-${id.substring(0, 4).toUpperCase()}-0000',
    );
    nodes.add(n);
    return n;
  }

  setUp(() => server = FakeMultiDeviceServer());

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

  /// Re-reads the space (and with it the settings) on [n].
  Future<void> settings(SpaceNode n, String spaceId) async {
    await n.spaces.service!.refresh(spaceId);
  }

  /// Owner and Bob in one space; [members] lets members edit canvases.
  Future<(SpaceNode, SpaceNode, String)> space({bool members = true}) async {
    final owner = await node(ownerId);
    final bob = await node(bobId);
    await owner.start();
    await bob.start();
    final spaceId = await owner.spaces.createSpace(
      name: 'Studio',
      defaultChannelName: 'general',
    );
    await bob.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
    if (members) server.spaceServer.spaces[spaceId]!.canvasEdit = 'members';
    // Both publish `spaces1`, so key messages reach them.
    await owner.spaces.sync();
    await bob.spaces.sync();
    await settings(owner, spaceId);
    await settings(bob, spaceId);
    return (owner, bob, spaceId);
  }

  CanvasService canvas(SpaceNode n) => n.spaces.canvas!;

  test('AC-F2 and AC-F3: different lines merge, overlapping lines conflict '
      'with both texts and nothing overwritten', () async {
    final (owner, bob, spaceId) = await space();
    final a = CanvasController(
      service: canvas(owner),
      spaceId: spaceId,
      scopeId: spaceId,
    );
    final b = CanvasController(
      service: canvas(bob),
      spaceId: spaceId,
      scopeId: spaceId,
    );
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    await a.open();
    await b.open();
    expect(a.view!.state, CanvasState.absent);
    expect(a.view!.canEdit, isTrue);
    expect(b.view!.canEdit, isTrue);

    await a.saveDraft('# Goal\nShip 1.1\n\n# Rules\nBe nice');
    expect(await a.publish(summary: 'Start'), CanvasSaveResult.saved);
    await b.refresh();
    expect(b.view!.text, '# Goal\nShip 1.1\n\n# Rules\nBe nice');

    await a.saveDraft('# Goal\nShip 1.2\n\n# Rules\nBe nice');
    await b.saveDraft('# Goal\nShip 1.1\n\n# Rules\nBe very nice');
    expect(await a.publish(), CanvasSaveResult.saved);
    expect(await b.publish(), CanvasSaveResult.mergedAndSaved);
    await a.refresh();
    expect(a.view!.text, '# Goal\nShip 1.2\n\n# Rules\nBe very nice');
    expect(a.versions.first.version, 3);

    await a.saveDraft('# Goal\nShip 2.0 (owner)\n\n# Rules\nBe very nice');
    await b.saveDraft('# Goal\nShip 2.0 (bob)\n\n# Rules\nBe very nice');
    expect(await a.publish(), CanvasSaveResult.saved);
    expect(await b.publish(), CanvasSaveResult.conflict);
    expect(b.view!.state, CanvasState.conflict);
    expect(b.view!.conflict!.ours, contains('(bob)'));
    expect(b.view!.conflict!.theirs, contains('(owner)'));
    await a.refresh();
    expect(a.view!.text, contains('(owner)'), reason: 'nothing overwritten');
    expect(
      await b.resolveConflict(
        '# Goal\nShip 2.0\n\n# Rules\nBe very nice',
        summary: 'Reconciled release wording',
      ),
      CanvasSaveResult.saved,
    );
    await a.refresh();
    expect(a.view!.text, '# Goal\nShip 2.0\n\n# Rules\nBe very nice');
    expect(a.versions.first.summary, 'Reconciled release wording');
  });

  test('AC-F4: a member under canvasEdit=admins is refused by the server, and '
      'a forged member canvas by every receiver', () async {
    final (owner, bob, spaceId) = await space(members: false);
    final b = canvas(bob);
    expect((await b.view(spaceId)).canEdit, isFalse);
    await b.saveDraft(spaceId, 'members rule now');
    expect(await b.publish(spaceId), CanvasSaveResult.notAllowed);
    expect((await b.view(spaceId)).draft, 'members rule now');

    // A server that wrongly lets the member write: the receiver refuses.
    server.spaceServer.spaces[spaceId]!.canvasEdit = 'members';
    await settings(bob, spaceId);
    expect(await b.publish(spaceId), CanvasSaveResult.saved);
    server.spaceServer.spaces[spaceId]!.canvasEdit = 'admins';
    final a = canvas(owner);
    expect(await a.refresh(spaceId, spaceId), CanvasReadStatus.refused);
    expect((await a.view(spaceId)).text, isEmpty);
    expect((await a.view(spaceId)).state, CanvasState.stale);
  });

  test('AC-F4: canvasEdit=admins includes the channel manager: a member who '
      'manages a channel edits its canvas and every receiver accepts it; the '
      'space canvas stays admin only', () async {
    final (owner, bob, spaceId) = await space(members: false);
    // Bob (a plain member) creates a channel and so manages it.
    final groupId = await bob.spaces.service!.createChannel(
      spaceId,
      name: 'board',
    );
    await settings(owner, spaceId);
    await settings(bob, spaceId);
    final b = canvas(bob);
    expect((await b.view(groupId)).canEdit, isTrue);
    expect((await b.view(spaceId)).canEdit, isFalse);
    await b.saveDraft(groupId, 'board rules');
    expect(await b.publish(groupId), CanvasSaveResult.saved);
    expect(
      server.spaceServer.spaces[spaceId]!.blobs['$groupId/canvas']!.authorRole,
      'manager',
    );
    final a = canvas(owner);
    expect(await a.refresh(spaceId, groupId), CanvasReadStatus.fresh);
    expect((await a.view(groupId)).text, 'board rules');
    expect((await a.view(groupId)).state, isNot(CanvasState.stale));
  });

  test('a companion publishes a canvas; other members verify it through the '
      'signed device list', () async {
    final (owner, bob, spaceId) = await space(members: false);
    final web = await node(ownerWebId, primary: ownerId);
    await server.link(owner.device, [web.device], version: 1);
    server.spaceServer.deviceLists[ownerWebId] = server.lists[ownerId]!;
    await owner.directory.refresh(ownerId, ensurePinned: (_) async {});
    await web.directory.refresh(
      ownerId,
      ensurePinned: server.pinFor(web.device),
    );
    await web.start();
    await web.spaces.sync();
    // The key reaches the companion over its inbox (rotation-free path:
    // the owner answers the companion's key request).
    await owner.spaces.sync();
    await settleAll([owner, web]);
    await web.spaces.sync();
    await settleAll([owner, web]);
    await web.spaces.sync();

    final c = canvas(web);
    expect((await c.view(spaceId)).canEdit, isTrue, reason: "owner's role");
    await c.saveDraft(spaceId, 'from the web');
    expect(await c.publish(spaceId), CanvasSaveResult.saved);
    final blob = server.spaceServer.spaces[spaceId]!.blobs['$spaceId/canvas']!;
    expect(blob.updatedBy, ownerWebId);
    expect(blob.authorRole, 'owner');

    expect(await canvas(bob).refresh(spaceId, spaceId), CanvasReadStatus.fresh);
    final seen = await canvas(bob).view(spaceId);
    expect(seen.text, 'from the web');
    expect(seen.editor, ownerId);
  });

  test('AC-F11: a member who joins by link while everybody is offline reads '
      'the space and channel canvas', () async {
    final owner = await node(ownerId);
    await owner.start();
    final spaceId = await owner.spaces.createSpace(
      name: 'Release',
      defaultChannelName: 'general',
    );
    final channelId = server.spaceServer.spaces[spaceId]!.defaultChannelId;
    final a = canvas(owner);
    await a.saveDraft(spaceId, '# Space goal');
    expect(await a.publish(spaceId), CanvasSaveResult.saved);
    await a.saveDraft(channelId, '# Channel notes');
    expect(await a.publish(channelId), CanvasSaveResult.saved);
    final link = await owner.spaces.createInvite(spaceId);
    // The owner goes away; nothing of it runs from here on.

    final carol = await node(carolId);
    await carol.start();
    await carol.spaces.joinByLink(link);
    final c = canvas(carol);
    expect(await c.refresh(spaceId, spaceId), CanvasReadStatus.fresh);
    expect((await c.view(spaceId)).text, '# Space goal');
    expect(await c.refresh(spaceId, channelId), CanvasReadStatus.fresh);
    expect((await c.view(channelId)).text, '# Channel notes');
    expect((await c.view(channelId)).canEdit, isFalse, reason: 'admins');
  });

  test('a publish during rekey_pending keeps the draft; a removed member '
      'cannot read the canvas after the rotation', () async {
    final (owner, bob, spaceId) = await space();
    final carol = await node(carolId);
    await carol.start();
    await carol.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
    await carol.spaces.sync();
    await bob.spaces.sync();

    final a = canvas(owner);
    await a.saveDraft(spaceId, 'v1');
    await a.publish(spaceId);
    final b = canvas(bob);
    await b.refresh(spaceId, spaceId);
    expect((await b.view(spaceId)).text, 'v1');

    // A rotation is owed: publishing waits, the draft stays.
    server.spaceServer.spaces[spaceId]!.rekeyPending = true;
    final c = canvas(carol);
    await c.refresh(spaceId, spaceId);
    await c.saveDraft(spaceId, 'v1 carol');
    expect(await c.publish(spaceId), CanvasSaveResult.rekeyPending);
    final pending = await c.view(spaceId);
    expect(pending.rekeyPending, isTrue);
    expect(pending.draft, 'v1 carol');
    server.spaceServer.spaces[spaceId]!.rekeyPending = false;

    // Removing Bob rotates the key and re-seals every blob of the scope.
    final epochBefore = server.spaceServer.spaces[spaceId]!.keyEpoch;
    await owner.spaces.removeMember(spaceId, bobId);
    final s = server.spaceServer.spaces[spaceId]!;
    expect(s.keyEpoch, epochBefore + 1);
    expect(s.blobs['$spaceId/canvas']!.keyEpoch, s.keyEpoch);
    expect(await b.refresh(spaceId, spaceId), CanvasReadStatus.refused);
    final gone = await b.view(spaceId);
    expect(gone.text, isEmpty, reason: 'cached text cleared');
    expect(gone.canEdit, isFalse);

    // Carol gets the new key and publishes her kept draft on top of the
    // re-sealed canvas (a newer version with the same text: merged).
    await settleAll([owner, carol]);
    await carol.spaces.sync();
    expect(await c.publish(spaceId), CanvasSaveResult.mergedAndSaved);
    expect((await a.refresh(spaceId, spaceId)), CanvasReadStatus.fresh);
    expect((await a.view(spaceId)).text, 'v1 carol');
  });
}
