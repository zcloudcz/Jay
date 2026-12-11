// CanvasService (the canvas editor, arch-canvas-search-ask.md 1.2): draft,
// publish, three-way merge, byte limits, refusals. AC-F2, AC-F3, AC-F4
// (receiver part), AC-F12.

import 'dart:convert';

import 'package:calltype_core/spaces/lost_channels.dart';
import 'package:calltype_core/spaces/canvas_merge.dart';
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/signer_resolver.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:test/test.dart';

import 'support/fake_space_server.dart';
import 'support/space_harness.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('mergeCanvasText', () {
    const base = 'a\nb\nc\nd\ne';
    test('clean: edits on different lines both survive', () {
      final r = mergeCanvasText(base, 'A\nb\nc\nd\ne', 'a\nb\nc\nd\nE');
      expect(r.conflict, isFalse);
      expect(r.text, 'A\nb\nc\nd\nE');
    });
    test('clean: insertions at different places and one side unchanged', () {
      expect(
        mergeCanvasText(base, 'x\na\nb\nc\nd\ne', 'a\nb\nc\nd\ne\ny').text,
        'x\na\nb\nc\nd\ne\ny',
      );
      expect(mergeCanvasText(base, base, 'z').text, 'z');
      expect(mergeCanvasText(base, 'same', 'same').text, 'same');
    });
    test('overlapping and adjacent edits are conflicts', () {
      expect(
        mergeCanvasText(base, 'a\nB1\nc\nd\ne', 'a\nB2\nc\nd\ne').conflict,
        isTrue,
      );
      expect(
        mergeCanvasText(base, 'a\nB\nc\nd\ne', 'a\nb\nC\nd\ne').conflict,
        isTrue,
      );
      expect(
        mergeCanvasText(base, 'a\nb\nc\nd\ne\nX', 'a\nb\nc\nd\ne\nY').conflict,
        isTrue,
      );
    });
    test('deletion on one side, edit elsewhere on the other', () {
      expect(
        mergeCanvasText(base, 'a\nc\nd\ne', 'a\nb\nc\nd\nE').text,
        'a\nc\nd\nE',
      );
    });
  });

  late FakeSpaceServer server;
  late Net net;
  final clients = <TestClient>[];
  final services = <CanvasService>[];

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
    for (final s in services) {
      s.dispose();
    }
    services.clear();
    for (final c in clients) {
      c.svc.dispose();
      await c.close();
    }
    clients.clear();
  });

  CanvasService editor(TestClient c) {
    final api = server.api(c.id);
    final s = CanvasService(
      db: c.device.db,
      spaces: c.svc,
      api: api,
      reader: CanvasReader(
        api: api,
        keys: c.svc.keys,
        signers: SignerResolver(
          api: api,
          identities: DriftProtocolStore(c.device.db),
          selfDeviceId: c.id,
          selfSigningKey: () async =>
              (await (await c.device.keys.getSigningKeyPair())
                      .extractPublicKey())
                  .bytes,
        ),
        cache: DriftCanvasCache(c.device.db),
      ),
    );
    services.add(s);
    return s;
  }

  /// Owner and Bob in one space, both with local rows; [members] lets
  /// members edit canvases.
  Future<(TestClient, TestClient, String)> space({bool members = true}) async {
    final owner = await client();
    final bob = await client();
    final spaceId = await owner.svc.create(
      name: 'Jay dev',
      defaultChannelName: 'general',
    );
    await owner.svc.addMember(spaceId, bob.id);
    await bob.deliver();
    if (members) server.spaces[spaceId]!.canvasEdit = 'members';
    await owner.svc.refresh(spaceId);
    await bob.svc.refresh(spaceId);
    return (owner, bob, spaceId);
  }

  test('draft then publish; the other member reads it; states', () async {
    final (owner, bob, spaceId) = await space();
    final ed = editor(owner);
    expect((await ed.view(spaceId)).state, CanvasState.absent);
    expect((await ed.view(spaceId)).canEdit, isTrue);
    await ed.saveDraft(spaceId, '# Goal\nShip 1.1');
    final editing = await ed.view(spaceId);
    expect(editing.state, CanvasState.editing);
    expect(editing.draft, '# Goal\nShip 1.1');
    expect(editing.encodedBytes, greaterThan(0));
    expect(await ed.publish(spaceId, summary: 'Goal'), CanvasSaveResult.saved);
    final synced = await ed.view(spaceId);
    expect(synced.state, CanvasState.synced);
    expect(synced.version, 1);
    expect(synced.editor, owner.identity);
    expect(synced.summary, 'Goal');
    expect(synced.draft, isNull);

    final bobEd = editor(bob);
    expect(await bobEd.refresh(spaceId, spaceId), CanvasReadStatus.fresh);
    expect((await bobEd.view(spaceId)).text, '# Goal\nShip 1.1');
    expect((await bobEd.versions(spaceId)).single.version, 1);
  });

  test('watch emits the draft and the published state', () async {
    final (owner, _, spaceId) = await space();
    final ed = editor(owner);
    final seen = <CanvasState>[];
    final sub = ed.watch(spaceId).listen((v) => seen.add(v.state));
    await ed.saveDraft(spaceId, 'x');
    await ed.publish(spaceId);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();
    expect(seen, contains(CanvasState.editing));
    expect(seen.last, CanvasState.synced);
  });

  test('AC-F2: two members edit different lines at once, both edits survive '
      '(mergedAndSaved)', () async {
    final (owner, bob, spaceId) = await space();
    final a = editor(owner);
    final b = editor(bob);
    await a.saveDraft(spaceId, 'goal\nrules\nnotes');
    expect(await a.publish(spaceId), CanvasSaveResult.saved);
    await b.refresh(spaceId, spaceId);

    await a.saveDraft(spaceId, 'GOAL\nrules\nnotes');
    await b.saveDraft(spaceId, 'goal\nrules\nNOTES');
    expect(await a.publish(spaceId), CanvasSaveResult.saved);
    expect(await b.publish(spaceId), CanvasSaveResult.mergedAndSaved);
    expect((await b.view(spaceId)).text, 'GOAL\nrules\nNOTES');
    expect((await b.view(spaceId)).version, 3);

    await a.refresh(spaceId, spaceId);
    expect((await a.view(spaceId)).text, 'GOAL\nrules\nNOTES');
  });

  test('AC-F3: overlapping edits return conflict with both texts, keep the '
      'draft and overwrite nothing; resolving publishes', () async {
    final (owner, bob, spaceId) = await space();
    final a = editor(owner);
    final b = editor(bob);
    await a.saveDraft(spaceId, 'goal\nrules');
    await a.publish(spaceId);
    await b.refresh(spaceId, spaceId);
    await a.saveDraft(spaceId, 'goal\nrules by owner');
    await b.saveDraft(spaceId, 'goal\nrules by bob');
    expect(await a.publish(spaceId), CanvasSaveResult.saved);
    expect(await b.publish(spaceId), CanvasSaveResult.conflict);

    final view = await b.view(spaceId);
    expect(view.state, CanvasState.conflict);
    expect(view.conflict!.ours, 'goal\nrules by bob');
    expect(view.conflict!.theirs, 'goal\nrules by owner');
    expect(view.conflict!.base, 'goal\nrules');
    expect(view.draft, 'goal\nrules by bob');
    expect(server.spaces[spaceId]!.blobs['$spaceId/canvas']!.version, 2);
    await a.refresh(spaceId, spaceId);
    expect((await a.view(spaceId)).text, 'goal\nrules by owner');

    await b.resolveConflict(spaceId, 'goal\nrules by both');
    expect(await b.publish(spaceId), CanvasSaveResult.saved);
    expect((await b.view(spaceId)).text, 'goal\nrules by both');
  });

  test('a base older than the kept versions is always a conflict', () async {
    final (owner, bob, spaceId) = await space();
    final a = editor(owner);
    final b = editor(bob);
    await a.saveDraft(spaceId, 'one\ntwo\nthree');
    await a.publish(spaceId);
    await b.refresh(spaceId, spaceId);
    await b.saveDraft(spaceId, 'one\ntwo\nTHREE');
    await a.saveDraft(spaceId, 'ONE\ntwo\nthree');
    await a.publish(spaceId);
    await bob.device.db.delete(bob.device.db.canvasVersions).go();
    expect(await b.publish(spaceId), CanvasSaveResult.conflict);
    expect((await b.view(spaceId)).conflict!.base, isNull);
  });

  test('AC-F12: byte limits are checked before sealing (tooLong, no '
      'request); the largest ASCII text is accepted', () async {
    final (owner, _, spaceId) = await space();
    final ed = editor(owner);
    var putCalls = 0;
    server.beforeCall = (_, m) => m == 'putBlob' ? putCalls++ : null;

    await ed.saveDraft(spaceId, 'a' * (maxCanvasTextBytes + 1));
    expect(await ed.publish(spaceId), CanvasSaveResult.tooLong);
    // Within 192 KiB of text, but quotes double in the JSON: over 240 KiB.
    await ed.saveDraft(spaceId, '"' * 130000);
    final quoted = await ed.view(spaceId);
    expect(quoted.tooLong, isTrue);
    expect(quoted.encodedBytes, greaterThan(maxCanvasContentBytes));
    expect(await ed.publish(spaceId), CanvasSaveResult.tooLong);
    // Four-byte characters count as four bytes.
    await ed.saveDraft(spaceId, '😀' * (maxCanvasTextBytes ~/ 4 + 1));
    expect(await ed.publish(spaceId), CanvasSaveResult.tooLong);
    await ed.saveDraft(spaceId, 'ok');
    expect(
      await ed.publish(spaceId, summary: 'x' * (maxCanvasSummaryLength + 1)),
      CanvasSaveResult.tooLong,
    );
    expect(putCalls, 0);
    expect((await ed.view(spaceId)).draft, 'ok', reason: 'draft kept');

    await ed.saveDraft(spaceId, 'a' * maxCanvasTextBytes);
    expect(await ed.publish(spaceId), CanvasSaveResult.saved);
    expect(putCalls, 1);
  });

  test('AC-F4: canvasEdit=admins includes the channel manager for the '
      'canvas of its channel: locally, on the server and for receivers; '
      'not another member, not the space canvas', () async {
    final (owner, bob, spaceId) = await space(members: false);
    final carol = await client();
    await owner.svc.addMember(spaceId, carol.id);
    await carol.deliver();
    // Bob (a plain space member) creates a channel: he is its manager.
    final groupId = await bob.svc.createChannel(spaceId, name: 'board');
    for (final c in [owner, bob, carol]) {
      await c.svc.refresh(spaceId);
    }
    final b = editor(bob);
    expect((await b.view(groupId)).canEdit, isTrue);
    expect((await b.view(spaceId)).canEdit, isFalse, reason: 'space canvas');
    await b.saveDraft(groupId, 'board rules');
    expect(await b.publish(groupId), CanvasSaveResult.saved);
    expect(
      server.spaces[spaceId]!.blobs['$groupId/canvas']!.authorRole,
      'manager',
    );
    await b.saveDraft(spaceId, 'not mine');
    expect(await b.publish(spaceId), CanvasSaveResult.notAllowed);
    expect(server.spaces[spaceId]!.blobs['$spaceId/canvas'], isNull);

    // Every receiver accepts the manager's canvas under `admins`.
    final a = editor(owner);
    expect(await a.refresh(spaceId, groupId), CanvasReadStatus.fresh);
    expect((await a.view(groupId)).text, 'board rules');

    // Carol is in the channel (open) but manages nothing.
    final c = editor(carol);
    expect(await c.refresh(spaceId, groupId), CanvasReadStatus.fresh);
    expect((await c.view(groupId)).canEdit, isFalse);
    await c.saveDraft(groupId, 'mine');
    expect(await c.publish(groupId), CanvasSaveResult.notAllowed);
    // Also with a stale local marker: the server refuses her write.
    await carol.device.db
        .into(carol.device.db.backupState)
        .insert(
          BackupStateCompanion.insert(
            key: '$channelManagerKeyPrefix$groupId',
            value: '1',
          ),
        );
    expect((await c.view(groupId)).canEdit, isTrue);
    expect(await c.publish(groupId), CanvasSaveResult.notAllowed);
    expect((await a.view(groupId)).text, 'board rules');
    // The next refresh of the space takes the stale marker away.
    await carol.svc.refresh(spaceId);
    expect((await c.view(groupId)).canEdit, isFalse);
  });

  test('AC-F4: a member under canvasEdit=admins is refused locally, by the '
      'server (403) and a forged member blob by the receiver', () async {
    final (owner, bob, spaceId) = await space(members: false);
    final b = editor(bob);
    expect((await b.view(spaceId)).canEdit, isFalse);
    await b.saveDraft(spaceId, 'mine');
    expect(await b.publish(spaceId), CanvasSaveResult.notAllowed);

    // Stale local settings say `members`; the server still refuses.
    final row = await bob.svc.localSpace(spaceId);
    await (bob.device.db.update(
      bob.device.db.spaces,
    )..where((s) => s.id.equals(spaceId))).write(
      SpacesCompanion(
        settingsJson: Value(
          jsonEncode(
            SpaceSettings.fromJson(
              jsonDecode(row!.settingsJson!),
            ).toJsonWith(canvasEdit: 'members'),
          ),
        ),
      ),
    );
    expect((await b.view(spaceId)).canEdit, isTrue);
    expect(await b.publish(spaceId), CanvasSaveResult.notAllowed);
    expect((await b.view(spaceId)).draft, 'mine');
    expect(server.spaces[spaceId]!.blobs['$spaceId/canvas'], isNull);

    // The server lets it through (a forged role), the receiver refuses it.
    server.spaces[spaceId]!.canvasEdit = 'members';
    expect(await b.publish(spaceId), CanvasSaveResult.saved);
    server.spaces[spaceId]!.canvasEdit = 'admins';
    final a = editor(owner);
    await owner.svc.refresh(spaceId);
    expect(await a.refresh(spaceId, spaceId), CanvasReadStatus.refused);
    final seen = await a.view(spaceId);
    expect(seen.text, '');
    expect(seen.state, CanvasState.stale);
  });

  test(
    'publish during rekey_pending keeps the draft; offline keeps it too',
    () async {
      final (owner, _, spaceId) = await space();
      final ed = editor(owner);
      await ed.saveDraft(spaceId, 'waiting');
      server.spaces[spaceId]!.rekeyPending = true;
      expect(await ed.publish(spaceId), CanvasSaveResult.rekeyPending);
      final v = await ed.view(spaceId);
      expect(v.rekeyPending, isTrue);
      expect(v.draft, 'waiting');
      server.spaces[spaceId]!.rekeyPending = false;
      server.offline.add(owner.id);
      expect(await ed.publish(spaceId), CanvasSaveResult.offline);
      server.offline.remove(owner.id);
      expect(await ed.publish(spaceId), CanvasSaveResult.saved);
      expect((await ed.view(spaceId)).rekeyPending, isFalse);
    },
  );

  test(
    'restore a local version publishes it as a new version; clear',
    () async {
      final (owner, _, spaceId) = await space();
      final ed = editor(owner);
      await ed.saveDraft(spaceId, 'v1');
      await ed.publish(spaceId);
      await ed.saveDraft(spaceId, 'v2');
      await ed.publish(spaceId);
      expect(await ed.restoreVersion(spaceId, 1), CanvasSaveResult.saved);
      final v = await ed.view(spaceId);
      expect(v.text, 'v1');
      expect(v.version, 3);
      expect((await ed.versions(spaceId)).map((e) => e.version).toList(), [
        3,
        2,
        1,
      ]);
      expect(await ed.clear(spaceId), CanvasSaveResult.saved);
      expect((await ed.view(spaceId)).text, '');
    },
  );

  test('a channel canvas: member of the channel may edit, the key is the '
      'open channel key', () async {
    final (owner, bob, spaceId) = await space();
    final channelId = server.spaces[spaceId]!.defaultChannelId;
    final a = editor(owner);
    final b = editor(bob);
    await a.saveDraft(channelId, '# Channel');
    expect(await a.publish(channelId), CanvasSaveResult.saved);
    expect(await b.refresh(spaceId, channelId), CanvasReadStatus.fresh);
    expect((await b.view(channelId)).text, '# Channel');
    expect((await b.view(channelId)).spaceId, spaceId);
  });

  test('access lost clears text, draft and versions', () async {
    final (owner, bob, spaceId) = await space();
    final a = editor(owner);
    final b = editor(bob);
    await a.saveDraft(spaceId, 'secret plan');
    await a.publish(spaceId);
    await b.refresh(spaceId, spaceId);
    await b.saveDraft(spaceId, 'draft');
    await owner.svc.removeMember(spaceId, bob.id);
    await b.refresh(spaceId, spaceId);
    final v = await b.view(spaceId);
    expect(v.text, '');
    expect(v.draft, isNull);
    expect(await b.versions(spaceId), isEmpty);
  });
}

extension on SpaceSettings {
  Map<String, dynamic> toJsonWith({required String canvasEdit}) =>
      toJson()..['canvasEdit'] = canvasEdit;
}
