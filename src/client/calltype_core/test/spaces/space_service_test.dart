// SpaceService flows against the in-memory server (package S08):
// arch-spaces-channels.md sections 5.4, 6, 7 and AC-A2, A5, A6, A7, A15,
// A16, A20, plus the Buzz regression "invited member ends up with no
// channels".

import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/lost_channels.dart';
import 'package:calltype_core/spaces/space_control_sender.dart'
    show newSpaceUuid;
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/spaces/space_key_store.dart';
import 'package:calltype_protocol/crypto/device_list.dart';
import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:calltype_protocol/messaging/space_invite.dart';
import 'package:calltype_protocol/messaging/space_key.dart';
import 'package:calltype_protocol/messaging/space_state.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:drift/drift.dart'
    show StringExpressionOperators, Value, driftRuntimeOptions;
import 'package:test/test.dart';

import 'support/fake_space_server.dart';
import 'support/space_harness.dart';

/// Requests one device may spend on removing a member of a 100 member
/// space with 11 channels: the removal, the whole key rotation and the
/// refresh after it. Half of the server's budget ([apiRequestsPerMinute]),
/// so the app's other traffic in the same minute still fits. Raise it only
/// together with a look at where the requests go.
const rotationRequestBudget = 50;

void main() {
  late FakeSpaceServer server;
  late Net net;
  final clients = <TestClient>[];

  Future<TestClient> client({
    String? primary,
    bool capable = true,
    bool bot = false,
  }) async {
    final c = await TestClient.create(
      server,
      net,
      primary: primary,
      capable: capable,
      bot: bot,
    );
    clients.add(c);
    return c;
  }

  // Every client owns its own in-memory database on purpose.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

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

  Future<String> createSpace(TestClient owner, {String name = 'Jay dev'}) =>
      owner.svc.create(name: name, defaultChannelName: 'general');

  /// Every blob of the space as the server stores it.
  Iterable<MapEntry<String, FakeBlob>> blobsOf(String spaceId) =>
      server.spaces[spaceId]!.blobs.entries;

  Future<bool> opensWith(
    String spaceId,
    String slot,
    FakeBlob blob,
    List<int> spaceKey,
    int epoch,
  ) async {
    final scopeId = slot.split('/')[0];
    final kind = slot.split('/')[1];
    final scopeKey = scopeId == spaceId
        ? spaceKey
        : await deriveOpenChannelKey(spaceKey: spaceKey, groupId: scopeId);
    final aad = SpaceBlobAad(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: kind,
      keyKind: blob.keyKind,
      keyEpoch: epoch,
      version: blob.version,
    );
    final r = await openSpaceBlobChecked(
      scopeKey: scopeKey,
      aad: aad,
      ciphertext: blob.ciphertext,
      signingKeyOf: (_) async => null,
    );
    // Any result past the AEAD (here: unknownAuthor, since no signer is
    // given) proves the key opened it.
    return r.error != SpaceBlobError.decrypt;
  }

  group('create and add', () {
    test('create stores the name, the default channel and a current key, '
        'and sends the key only to capable own devices (AC-A7)', () async {
      final owner = await client();
      final companion = await client(primary: owner.id);
      final oldCompanion = await client(primary: owner.id, capable: false);
      final spaceId = await createSpace(owner);

      expect((await owner.svc.spaceState(spaceId))!.name, 'Jay dev');
      final channels = await owner.svc.channels(spaceId);
      expect(channels.single.name, 'general');
      expect(await owner.svc.keyState(spaceId), SpaceKeyState.ready);
      expect(
        await owner.svc.keys.pending(spaceId, 1),
        isNull,
        reason: 'the pending key was promoted',
      );
      expect(net.to(companion.id).single.type, spaceKeyType);
      expect(net.to(oldCompanion.id), isEmpty);
      expect(server.spaces[spaceId]!.blobs.keys, hasLength(2));

      // The capable companion verifies the key against the server listing.
      final outcome = (await companion.deliver()).single;
      expect(outcome.promoted, 1);
      expect(await companion.svc.keyState(spaceId), SpaceKeyState.ready);
      expect((await companion.svc.spaceState(spaceId))!.name, 'Jay dev');
    });

    test(
      'add member sends the space key, the member reads every name',
      () async {
        final owner = await client();
        final bob = await client();
        final oldBob = await client(primary: bob.id, capable: false);
        final spaceId = await createSpace(owner);
        await owner.svc.addMember(spaceId, bob.id);

        expect(net.to(oldBob.id), isEmpty, reason: 'AC-A7');
        expect((await bob.deliver()).single.promoted, 1);
        expect((await bob.svc.spaceState(spaceId))!.name, 'Jay dev');
        expect((await bob.svc.channels(spaceId)).single.name, 'general');
      },
    );

    test('a crash after POST /spaces resumes from the outbox with the same '
        'ids and key (space_exists = success)', () async {
      final owner = await client();
      var crash = true;
      owner.build(
        onStep: (s) {
          if (s == 'create:b' && crash) {
            crash = false;
            throw StateError('killed');
          }
        },
      );
      await expectLater(createSpace(owner), throwsStateError);
      final spaceId = server.spaces.keys.single;
      expect(await owner.svc.keyState(spaceId), SpaceKeyState.removed);

      owner.build();
      await owner.svc.resumeOutbox();
      expect(await owner.svc.keyState(spaceId), SpaceKeyState.ready);
      expect((await owner.svc.spaceState(spaceId))!.name, 'Jay dev');
      expect(server.spaces, hasLength(1));
    });
  });

  group('join by link', () {
    test('Buzz regression / AC-A2: an empty identity store joins with every '
        'peer offline and gets channels with real names', () async {
      final owner = await client();
      final bob = await client();
      final spaceId = await createSpace(owner);
      // A member creates a channel; a later joiner must see its name.
      await owner.svc.addMember(spaceId, bob.id);
      await bob.deliver();
      await bob.svc.createChannel(spaceId, name: 'bob-room');
      final link = await owner.svc.createInvite(spaceId);
      net.queue.clear(); // nobody delivers anything from here on

      final joiner = await client();
      final preview = await joiner.svc.previewInvite(link.toUri());
      expect(preview.state!.name, 'Jay dev');
      expect(preview.memberCount, 2);
      final result = await joiner.svc.joinByLink(link.toUri());

      expect(result.keyState, SpaceKeyState.ready);
      expect(result.state!.name, 'Jay dev');
      expect(
        {for (final c in result.channels) c.name},
        {'general', 'bob-room'},
      );
    });

    test('an invite created on a linked device carries the IDENTITY key: an '
        'independent joiner verifies the primary-signed space key', () async {
      final owner = await client();
      final laptop = await client(primary: owner.id);
      final spaceId = await createSpace(owner);
      expect((await laptop.deliver()).single.promoted, 1);
      await laptop.svc.refresh(spaceId);

      final link = await laptop.svc.createInvite(spaceId);
      net.queue.clear(); // nobody delivers anything from here on

      // Before the fix the grant paired the laptop's own key with the
      // owner's id, and the joiner answered key_unverified.
      final joiner = await client();
      final preview = await joiner.svc.previewInvite(link.toUri());
      expect(preview.state!.name, 'Jay dev');
      final result = await joiner.svc.joinByLink(link.toUri());
      expect(result.keyState, SpaceKeyState.ready);
      expect(result.channels.single.name, 'general');
    });

    // Review 12: invite secrets are derived from the identity key, so they
    // are not local to the device that made the link.
    test('an invite made on the phone survives a rotation by the linked '
        'desktop while the phone is away, and the desktop shows the same '
        'link', () async {
      final phone = await client();
      final desktop = await client(primary: phone.id);
      final carol = await client();
      final spaceId = await createSpace(phone);
      final link = await phone.svc.createInvite(spaceId);
      expect(isDerivedInviteId(link.inviteId), isTrue);
      await phone.svc.addMember(spaceId, carol.id);
      desktop.identitySeed = await phone.device.keys.exportSigningSeed();
      await desktop.deliver();
      await desktop.svc.refresh(spaceId);
      // The phone is away from here on: nothing calls its service.

      await desktop.svc.removeMember(spaceId, carol.id); // rotation
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(s.invites[link.inviteId]!.keyEpoch, 2);
      expect(
        (await desktop.svc.inviteLink(
          link.inviteId,
          createdBy: phone.id,
        ))!.toUri(),
        link.toUri(),
      );
      net.queue.clear();

      final joiner = await client();
      final result = await joiner.svc.joinByLink(link.toUri());
      expect(result.keyState, SpaceKeyState.ready);
    });

    test('another member rotates: the desktop re-wraps the phone\'s invite '
        'at its next refresh, once per epoch, and never touches an invite '
        'with a random secret', () async {
      final phone = await client();
      final desktop = await client(primary: phone.id);
      final admin = await client();
      final carol = await client();
      final spaceId = await createSpace(phone);
      final derived = await phone.svc.createInvite(spaceId);
      // An invite from an app before 1.5.0: version 4 id, random secret.
      final random = SpaceInviteLink.generate();
      final k = (await phone.svc.keys.current(spaceId))!;
      await server
          .api(phone.id)
          .createInvite(
            spaceId,
            inviteId: random.inviteId,
            authTokenHash: inviteAuthTokenHash(
              await deriveInviteAuthToken(random.secret),
            ),
            wrappedKey:
                server.spaces[spaceId]!.invites[derived.inviteId]!.wrapped,
            keyEpoch: k.epoch,
          );
      final untouched = server.spaces[spaceId]!.invites[random.inviteId]!;
      final wrappedBefore = untouched.wrapped;
      for (final m in [admin, carol]) {
        await phone.svc.addMember(spaceId, m.id);
      }
      server.spaces[spaceId]!.members[admin.id] = 'admin';
      await deliverAll([admin, desktop]);
      await admin.svc.refresh(spaceId);
      await admin.svc.removeMember(spaceId, carol.id); // rotation by admin
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(s.invites[derived.inviteId]!.keyEpoch, 1);

      // Without the identity key the desktop can do nothing yet.
      await deliverAll([desktop]);
      await desktop.svc.refresh(spaceId);
      expect(s.invites[derived.inviteId]!.keyEpoch, 1);
      expect(
        await desktop.svc.inviteLink(derived.inviteId, createdBy: phone.id),
        isNull,
      );

      desktop.identitySeed = await phone.device.keys.exportSigningSeed();
      await desktop.svc.refresh(spaceId);
      expect(s.invites[derived.inviteId]!.keyEpoch, 2);
      expect(untouched.keyEpoch, 1);
      expect(untouched.wrapped, wrappedBefore);
      expect(
        await desktop.svc.inviteLink(random.inviteId, createdBy: phone.id),
        isNull,
      );
      // Somebody else's invite id is never derived from our key.
      expect(
        await desktop.svc.inviteLink(derived.inviteId, createdBy: admin.id),
        isNull,
      );

      // The epoch is settled: later refreshes do not list invites again.
      server.requestLog.clear();
      await desktop.svc.refresh(spaceId);
      expect(
        server.requestLog.where((r) => r.method == 'listInvites'),
        isEmpty,
      );

      net.queue.clear();
      final joiner = await client();
      final result = await joiner.svc.joinByLink(derived.toUri());
      expect(result.keyState, SpaceKeyState.ready);
    });

    test('AC-A15: join works after a rotation and after the state author '
        'left', () async {
      final owner = await client();
      final admin = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      final link = await owner.svc.createInvite(spaceId);
      for (final m in [admin, carol]) {
        await owner.svc.addMember(spaceId, m.id);
      }
      await owner.svc.removeMember(spaceId, carol.id); // rotation
      expect(server.spaces[spaceId]!.keyEpoch, 2);

      // The admin writes the state, then leaves while the owner is away
      // (no rotation yet): the state stays signed by the departed admin.
      server.spaces[spaceId]!.members[admin.id] = 'admin';
      await deliverAll([admin]);
      await admin.svc.refresh(spaceId);
      await admin.svc.setState(
        spaceId,
        (s) => SpaceState(
          name: s.name,
          description: 'written by the admin',
          order: s.order,
        ),
      );
      await admin.svc.leave(spaceId);
      net.queue.clear();

      final joiner = await client();
      final result = await joiner.svc.joinByLink(link.toUri());
      expect(result.state!.description, 'written by the admin');
      expect(result.channels.single.name, 'general');
      expect(await joiner.svc.keyState(spaceId), SpaceKeyState.ready);
    });

    test(
      'a wrong secret and a stale invite are refused before joining',
      () async {
        final owner = await client();
        final spaceId = await createSpace(owner);
        final link = await owner.svc.createInvite(spaceId);
        final joiner = await client();
        final forged = link.toUri().replaceRange(
          link.toUri().length - 4,
          null,
          'AAAA',
        );
        await expectLater(
          joiner.svc.joinByLink(forged),
          throwsA(isA<SpaceServiceException>()),
        );
        expect(server.spaces[spaceId]!.members, hasLength(1));
      },
    );
  });

  group('rotation', () {
    Future<(TestClient, TestClient, TestClient, String)> threeMembers() async {
      final owner = await client();
      final bob = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await owner.svc.addMember(spaceId, carol.id);
      await deliverAll([bob, carol]);
      return (owner, bob, carol, spaceId);
    }

    test('AC-A6: after a removal every blob moves to the new epoch and the '
        'removed device cannot open any of them', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final carolOld = (await carol.svc.keys.current(spaceId))!.key;
      await owner.svc.removeMember(spaceId, carol.id);

      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(s.rekeyPending, isFalse);
      for (final e in blobsOf(spaceId)) {
        expect(e.value.keyEpoch, 2, reason: e.key);
        expect(await opensWith(spaceId, e.key, e.value, carolOld, 2), isFalse);
      }
      expect(carol.queuedKeys(), isEmpty, reason: 'the new key skips carol');

      await bob.deliver();
      expect(await bob.svc.keyState(spaceId), SpaceKeyState.ready);
      final bobKey = (await bob.svc.keys.current(spaceId))!;
      expect(bobKey.epoch, 2);
      for (final e in blobsOf(spaceId)) {
        expect(await opensWith(spaceId, e.key, e.value, bobKey.key, 2), isTrue);
      }
    });

    for (final step in [
      'rotate:a',
      'rotate:b',
      'rotate:c',
      'rotate:stage',
      'rotate:d',
      'rotate:e',
      'rotate:f',
    ]) {
      test(
        'AC-A16: a rotator killed at $step resumes to a full commit',
        () async {
          final (owner, bob, carol, spaceId) = await threeMembers();
          var crash = true;
          owner.build(
            onStep: (s) {
              if (s == step && crash) {
                crash = false;
                throw StateError('killed at $s');
              }
            },
          );
          await expectLater(
            owner.svc.removeMember(spaceId, carol.id),
            throwsStateError,
          );
          final s = server.spaces[spaceId]!;
          if (s.rekeyPending) {
            // Never cleared while a blob is under the old epoch.
            expect(
              blobsOf(spaceId).every((e) => e.value.keyEpoch == 1),
              isTrue,
            );
          }

          owner.build();
          await owner.svc.resumeOutbox();
          await owner.svc.refresh(spaceId);
          expect(s.keyEpoch, 2);
          expect(s.rekeyPending, isFalse);
          expect(blobsOf(spaceId).every((e) => e.value.keyEpoch == 2), isTrue);
          final current = (await owner.svc.keys.current(spaceId))!;
          expect(current.epoch, 2);
          expect(current.commitment, s.keys['$spaceId/2']!.commitment);

          await bob.deliver();
          expect(await bob.svc.keyState(spaceId), SpaceKeyState.ready);
          expect((await bob.svc.spaceState(spaceId))!.name, 'Jay dev');
        },
      );
    }

    test('an open channel sealed before a rotation is resealed with the '
        'new space key, never stored under the old epoch', () async {
      final (owner, _, carol, spaceId) = await threeMembers();
      var crash = true;
      owner.build(
        onStep: (s) {
          if (s == 'channel:a' && crash) {
            crash = false;
            throw StateError('killed');
          }
        },
      );
      await expectLater(
        owner.svc.createChannel(spaceId, name: 'late', description: 'kept'),
        throwsStateError,
      );
      owner.build();
      await owner.svc.removeMember(spaceId, carol.id);
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);

      await owner.svc.resumeOutbox();
      final groupId = s.channels.keys.firstWhere(
        (id) => id != s.defaultChannelId,
      );
      final blob = s.blobs['$groupId/state']!;
      expect(blob.keyEpoch, 2);
      final k2 = (await owner.svc.keys.current(spaceId))!;
      expect(k2.epoch, 2);
      expect(
        await opensWith(spaceId, '$groupId/state', blob, k2.key, 2),
        isTrue,
      );
      final c = (await owner.svc.channels(
        spaceId,
      )).firstWhere((c) => c.groupId == groupId);
      expect(c.name, 'late');
    });

    test('a crash after K\' went out, then a removal of a recipient before '
        'recovery: K\' is discarded, never committed', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final dave = await client();
      await owner.svc.addMember(spaceId, dave.id);
      await dave.deliver();
      var crash = true;
      owner.build(
        onStep: (s) {
          if (s == 'rotate:c' && crash) {
            crash = false;
            throw StateError('killed after the send');
          }
        },
      );
      await expectLater(
        owner.svc.removeMember(spaceId, carol.id),
        throwsStateError,
      );
      final daveGot = dave.queuedKeys();
      expect(daveGot, hasLength(1), reason: 'dave holds the first K\'');
      // Dave is removed while the rotator is down.
      server.removeIdentity(server.spaces[spaceId]!, dave.id);

      owner.build();
      await owner.svc.resumeOutbox();
      await owner.svc.refresh(spaceId);
      final s = server.spaces[spaceId]!;
      expect(s.rekeyPending, isFalse);
      expect(
        s.keys['$spaceId/${s.keyEpoch}']!.commitment,
        isNot(daveGot.single.commitment),
      );
      await bob.deliver();
      expect(await bob.svc.keyState(spaceId), SpaceKeyState.ready);
    });

    test('a channel that turns private between A17 begin and the blob '
        'fetch of a space rotation: its slot is dropped and no private '
        'content is submitted under the new space key', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      // Bob's channel: bob converts it, the owner (rotator) is a member
      // and will hold its private key.
      final groupId = await bob.svc.createChannel(spaceId, name: 'ops');
      await deliverAll([owner, bob, carol]);
      await owner.svc.refresh(spaceId);

      // Begin lists the channel as an open slot; K' reaches every space
      // member; the rotator dies before it fetched a single blob.
      var crash = true;
      final steps = <String>[];
      owner.build(
        onStep: (s) {
          steps.add(s);
          if (s == 'rotate:c' && crash) {
            crash = false;
            throw StateError('killed after the send');
          }
        },
      );
      await expectLater(
        owner.svc.removeMember(spaceId, carol.id),
        throwsStateError,
      );
      final s = server.spaces[spaceId]!;
      expect(
        s.rekeys.values.single.scopeId,
        spaceId,
        reason: 'the space rekey is running',
      );
      expect(bob.queuedKeys(), hasLength(1), reason: 'bob holds K\'');

      // The conversion commits while the rotator is down, and the private
      // key reaches the rotator before it resumes.
      await bob.svc.refresh(spaceId);
      expect(
        await bob.svc.setVisibility(spaceId, groupId, 'private'),
        RotationResult.committed,
      );
      final private = s.blobs['$groupId/state']!;
      expect(private.keyKind, SpaceKeyKind.private);
      await owner.deliver();
      expect(
        await owner.svc.keys.slotKey(
          spaceId: spaceId,
          scopeId: groupId,
          keyKind: SpaceKeyKind.private,
          keyEpoch: private.keyEpoch,
        ),
        isNotNull,
        reason: 'the rotator could open the private blob',
      );

      // (The key message may already have resumed the rotation.)
      await owner.svc.resumeOutbox();
      await owner.svc.refresh(spaceId);

      // Bob's own conversion staged the channel (under its private key);
      // the rotator must not have submitted anything for it.
      expect(
        server.stageSubmissions
            .where((x) => x.device == owner.id && x.scopeId == groupId)
            .length,
        0,
        reason: 'nothing of the private channel left the rotator',
      );
      expect(
        server.stageSubmissions.where((x) => x.device == owner.id),
        isNotEmpty,
        reason: 'the other slots were staged',
      );
      expect(steps, contains('rotate:slot-dropped'));
      expect(s.keyEpoch, 2);
      expect(s.rekeyPending, isFalse);
      // The private blob is the one the conversion wrote.
      final after = s.blobs['$groupId/state']!;
      expect(after.keyKind, SpaceKeyKind.private);
      expect(after.version, private.version);
      // Every other slot moved to the new space epoch.
      for (final e in blobsOf(spaceId)) {
        if (e.key.startsWith('$groupId/')) continue;
        expect(e.value.keyEpoch, 2, reason: e.key);
      }
      await bob.deliver();
      await bob.svc.refresh(spaceId);
      expect(
        (await bob.svc.channels(
          spaceId,
        )).firstWhere((x) => x.groupId == groupId).name,
        'ops',
      );
    });

    test(
      'a device that does not hold the current key yet does not begin '
      'a pending rotation; it rotates once the key arrived (review 2)',
      () async {
        final (owner, bob, carol, spaceId) = await threeMembers();
        // Linked after the space existed, not served yet.
        final laptop = await client(primary: owner.id);
        final s = server.spaces[spaceId]!;
        server.removeIdentity(s, carol.id);
        net.queue.clear();
        final begun = <String>[];
        server.beforeCall = (device, method) {
          if (method == 'beginRekey') begun.add(device);
        };

        await laptop.svc.refresh(spaceId);
        expect(begun, isEmpty, reason: 'it could not re-seal the blobs');
        expect(s.rekeys, isEmpty);
        expect(s.rekeyPending, isTrue);
        expect(bob.queuedKeys(), isEmpty, reason: 'no pending key went out');
        expect(
          await laptop.svc.rotateKey(spaceId, onlyIfPending: true),
          RotationResult.missingKey,
        );
        // Asked for by the user it is an error, still nothing is begun.
        await expectLater(
          laptop.svc.rotateKey(spaceId),
          throwsA(
            isA<SpaceServiceException>().having(
              (e) => e.code,
              'code',
              'missing_key',
            ),
          ),
        );
        expect(begun, isEmpty);

        // The phone answers the laptop's request; the refresh after the key
        // arrived takes the rotation up.
        await owner.deliver();
        await laptop.deliver();
        expect(begun, [laptop.id]);
        expect(s.keyEpoch, 2);
        expect(s.rekeyPending, isFalse);
        await bob.deliver();
        expect((await bob.svc.keys.current(spaceId))!.epoch, 2);
        await owner.deliver();
        expect((await owner.svc.keys.current(spaceId))!.epoch, 2);
      },
    );

    // Review 3 of 1.5.0. The sender picks a member's devices from its
    // STORED list; the hub's identity-bound relay (the test net plays it
    // against the fake server's lists) refuses a device that is no longer
    // in that member's list. No path may get around it.

    /// Bob's web device was revoked on the server; [owner]'s stored list
    /// still names it.
    void revokeBehindTheBack(TestClient owner, TestClient of, TestClient web) {
      owner.storedDevices[of.id] = [of.id, web.id];
      server.devices[web.id]!.identity = web.id;
    }

    test('the replacement key never reaches a device a member revoked since '
        'the stored list: first distribution', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final bobWeb = await client(primary: bob.id);
      await deliverAll([bob, carol]);
      revokeBehindTheBack(owner, bob, bobWeb);
      net.queue.clear();

      await owner.svc.removeMember(spaceId, carol.id);
      expect(server.spaces[spaceId]!.keyEpoch, 2);
      expect(bobWeb.queuedKeys(), isEmpty, reason: 'revoked');
      expect(net.refused.map((m) => m.to), [bobWeb.id]);
      expect(bob.queuedKeys().single.epoch, 2);
      // No list lookup is involved any more (the API budget, finding 3).
      expect(server.acceptedBy(owner.id), isNot(contains('deviceList')));
    });

    test('the replacement key never reaches a revoked device: a member '
        'added during the rotation', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final dave = await client();
      final daveWeb = await client(primary: dave.id);
      // The owner knows Dave from elsewhere, with a list that is behind.
      revokeBehindTheBack(owner, dave, daveWeb);
      final s = server.spaces[spaceId]!;
      var added = false;
      owner.build(
        onStep: (step) {
          if (step == 'rotate:d' && !added) {
            added = true;
            server.addHuman(s, dave.id, 'member');
          }
        },
      );
      net.queue.clear();

      await owner.svc.removeMember(spaceId, carol.id);
      expect(s.keyEpoch, 2);
      expect(s.rekeyPending, isFalse);
      expect(dave.queuedKeys().single.epoch, 2);
      expect(daveWeb.queuedKeys(), isEmpty, reason: 'revoked');
      expect(net.refused.map((m) => m.to), [daveWeb.id]);
      expect(bob.queuedKeys().single.epoch, 2, reason: 'sent once');
    });

    test('the replacement key never reaches a revoked device: recovery '
        'after a crash behind the commit', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final bobWeb = await client(primary: bob.id);
      await deliverAll([bob, carol]);
      var crash = true;
      owner.build(
        onStep: (s) {
          if (s == 'rotate:e' && crash) {
            crash = false;
            throw StateError('killed after the commit');
          }
        },
      );
      await expectLater(
        owner.svc.removeMember(spaceId, carol.id),
        throwsStateError,
      );
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2, reason: 'committed on the server');
      // While the rotator is down Bob revokes his web device.
      revokeBehindTheBack(owner, bob, bobWeb);
      net.queue.clear();
      // An outbox entry written without delivery progress (an older build,
      // or a send that never completed): the recovery sends the key again.
      final db = owner.device.db;
      final row = await db.select(db.spaceOutbox).getSingle();
      final payload = jsonDecode(row.payload) as Map<String, dynamic>
        ..remove('delivered');
      await db
          .update(db.spaceOutbox)
          .write(SpaceOutboxCompanion(payload: Value(jsonEncode(payload))));

      owner.build();
      await owner.svc.resumeOutbox();
      expect(await db.select(db.spaceOutbox).get(), isEmpty);
      expect((await owner.svc.keys.current(spaceId))!.epoch, 2);
      expect(bob.queuedKeys().single.epoch, 2, reason: 'sent again');
      expect(bobWeb.queuedKeys(), isEmpty, reason: 'revoked');
      expect(net.refused.map((m) => m.to), [bobWeb.id]);
      expect(carol.queuedKeys(), isEmpty, reason: 'removed');
    });

    test('recovery after a crash behind the commit sends nothing twice, and '
        'a resend that fails is not forgotten', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      await deliverAll([bob, carol]);
      var crash = true;
      owner.build(
        onStep: (s) {
          if (s == 'rotate:e' && crash) {
            crash = false;
            throw StateError('killed after the commit');
          }
        },
      );
      await expectLater(
        owner.svc.removeMember(spaceId, carol.id),
        throwsStateError,
      );
      expect(bob.queuedKeys().single.epoch, 2);
      final db = owner.device.db;
      // Bob's delivery is not recorded, and the first resend fails.
      final row = await db.select(db.spaceOutbox).getSingle();
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      expect(payload['delivered'], containsAll([owner.id, bob.id]));
      payload['delivered'] = [owner.id];
      await db
          .update(db.spaceOutbox)
          .write(SpaceOutboxCompanion(payload: Value(jsonEncode(payload))));
      net.queue.clear();
      net.reject = (m) => m.to == bob.id;
      owner.build();
      await expectLater(owner.svc.resumeOutbox(), throwsStateError);
      // The key is promoted by now; the entry must survive, or Bob would
      // never be sent the key.
      expect((await owner.svc.keys.current(spaceId))!.epoch, 2);
      expect(await db.select(db.spaceOutbox).get(), hasLength(1));

      net.reject = null;
      owner.build();
      await owner.svc.resumeOutbox();
      expect(await db.select(db.spaceOutbox).get(), isEmpty);
      expect(bob.queuedKeys().single.epoch, 2);
      // Everybody is recorded now: another pass has nothing to send.
      net.queue.clear();
      await owner.svc.resumeOutbox();
      expect(net.queue, isEmpty);
    });

    test('a key for a new member and a key-request answer are refused for a '
        'revoked device too (the same gate for every sender)', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final bobWeb = await client(primary: bob.id);
      final dave = await client();
      final daveWeb = await client(primary: dave.id);
      await deliverAll([bob, carol]);
      String request() => SpaceKeyRequestPayload(
        spaceId: spaceId,
        want: [SpaceKeyWant(scopeId: spaceId, epoch: 1)],
      ).encode();
      // While linked, Bob's web device is answered.
      net.queue.clear();
      expect(
        await owner.svc.handleKeyRequest(
          senderDeviceId: bobWeb.id,
          senderIdentityId: bob.id,
          body: request(),
        ),
        1,
      );
      expect(bobWeb.queuedKeys().single.epoch, 1);

      // Revoked, but still attributed to Bob on the owner's device.
      revokeBehindTheBack(owner, bob, bobWeb);
      net.queue.clear();
      expect(
        await owner.svc.handleKeyRequest(
          senderDeviceId: bobWeb.id,
          senderIdentityId: bob.id,
          body: request(),
        ),
        0,
      );
      expect(net.queue, isEmpty);

      revokeBehindTheBack(owner, dave, daveWeb);
      await owner.svc.addMember(spaceId, dave.id);
      expect(dave.queuedKeys().single.epoch, 1);
      expect(daveWeb.queuedKeys(), isEmpty);
      expect(net.refused.map((m) => m.to), [bobWeb.id, daveWeb.id]);
    });

    test('review 10: a key request of an OWN device the server refuses '
        '(removed since, or no checked relay) is answered with nothing '
        'instead of an error that would hold the control queue', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final ownerWeb = await client(primary: owner.id);
      await deliverAll([bob, carol]);
      Future<int> ask() => owner.svc.handleKeyRequest(
        senderDeviceId: ownerWeb.id,
        senderIdentityId: owner.id,
        body: SpaceKeyRequestPayload(
          spaceId: spaceId,
          want: [SpaceKeyWant(scopeId: spaceId, epoch: 1)],
        ).encode(),
      );
      // While listed, the own device is answered.
      net.queue.clear();
      expect(await ask(), 1);
      expect(ownerWeb.queuedKeys().single.epoch, 1);

      // An old server: no checked relay, and no unchecked fallback.
      net.queue.clear();
      net.ownRelay = false;
      expect(await ask(), 0);
      net.ownRelay = true;

      // Removed from the list after it asked; our attribution is behind.
      server.devices[ownerWeb.id]!.identity = ownerWeb.id;
      expect(await ask(), 0);
      expect(net.queue, isEmpty);
    });

    test('a server without the identity-bound relay: a member gets the key '
        'on the primary only, its companion from its own identity', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final bobWeb = await client(primary: bob.id);
      await deliverAll([bob, carol]);
      server.identityRelay = false;
      net.queue.clear();

      await owner.svc.removeMember(spaceId, carol.id);
      expect(server.spaces[spaceId]!.keyEpoch, 2);
      expect(bob.queuedKeys().single.epoch, 2);
      expect(bobWeb.queuedKeys(), isEmpty, reason: 'nobody can check it');
      await bob.deliver();
      await bob.svc.shareKeysWithOwnDevices();
      expect(bobWeb.queuedKeys().map((k) => k.epoch), contains(2));
    });

    // Finding 3: the API budget is 100 requests per minute per device.

    /// A space with [members] identities ([owner] and devices that exist
    /// only on the server) and [channels] open channels besides the default.
    Future<(TestClient, String, List<String>)> bigSpace(
      int members,
      int channels,
    ) async {
      final owner = await client();
      final spaceId = await createSpace(owner);
      for (var i = 0; i < channels; i++) {
        await owner.svc.createChannel(spaceId, name: 'c$i');
      }
      final s = server.spaces[spaceId]!;
      final ids = <String>[];
      for (var i = 1; i < members; i++) {
        final id = newSpaceUuid();
        server.devices[id] = FakeDevice(
          id: id,
          identity: id,
          bundle: server.devices[owner.id]!.bundle,
        )..capabilities = const [capabilitySpaces];
        server.addHuman(s, id, 'member');
        ids.add(id);
      }
      await owner.svc.refresh(spaceId);
      return (owner, spaceId, ids);
    }

    test('a 100 member space with 10 channels rotates inside one request '
        'window of the default API budget', () async {
      final (owner, spaceId, ids) = await bigSpace(100, 10);
      // Cold caches, like after an app start.
      owner.build();
      final t = DateTime.utc(2026, 12, 17, 12, 0, 5);
      server.clock = () => t;
      server.rateLimit = apiRequestsPerMinute;
      server.requestLog.clear();
      net.queue.clear();

      await owner.svc.removeMember(spaceId, ids.removeLast());
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(s.rekeyPending, isFalse);
      expect(server.requestLog.where((r) => r.refused), isEmpty);
      final used = server.acceptedBy(owner.id);
      // Removal, rotation and the refresh behind it. The budget leaves
      // room for the app's other traffic in the same window.
      expect(
        used.length,
        lessThanOrEqualTo(rotationRequestBudget),
        reason: used.join(' '),
      );
      expect(used, isNot(contains('deviceList')));
      expect(used.where((m) => m == 'queryCapabilities'), hasLength(1));
      for (final id in ids) {
        expect(net.to(id).where((m) => m.type == spaceKeyType), hasLength(1));
      }
    });

    test('a device that lacks the key of a 100 member space asks for it '
        'with one capability query', () async {
      final (_, spaceId, _) = await bigSpace(99, 0);
      final late = await client();
      server.addHuman(server.spaces[spaceId]!, late.id, 'member');
      server.rateLimit = apiRequestsPerMinute;
      server.requestLog.clear();
      net.queue.clear();

      await late.svc.refresh(spaceId);
      expect(await late.svc.keyState(spaceId), SpaceKeyState.listed);
      expect(server.requestLog.where((r) => r.refused), isEmpty);
      final used = server.acceptedBy(late.id);
      expect(used.where((m) => m == 'queryCapabilities'), hasLength(1));
      expect(used.length, lessThan(10), reason: used.join(' '));
      expect(
        net.queue.where((m) => m.type == spaceKeyRequestType),
        hasLength(5),
        reason: 'the next 5 capable devices are asked',
      );
    });

    test('a rotation the server interrupts with 429 goes on by itself in '
        'the next window and repeats nothing', () async {
      final (owner, spaceId, ids) = await bigSpace(30, 10);
      var t = DateTime.utc(2026, 12, 17, 12, 0, 5);
      server.clock = () => t;
      server.rateLimit = apiRequestsPerMinute;
      // The window runs out in the middle of the staging step.
      var stages = 0;
      server.beforeCall = (device, method) {
        if (device == owner.id && method == 'stageRekeyBlob' && ++stages == 4) {
          server.spend(owner.id, apiRequestsPerMinute);
        }
      };
      owner.build(rateLimitRetryAfter: const Duration(milliseconds: 500));
      net.queue.clear();
      server.requestLog.clear();
      await expectLater(
        owner.svc.removeMember(spaceId, ids.removeLast()),
        throwsA(
          isA<SpaceApiException>().having((e) => e.status, 'status', 429),
        ),
      );
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 1);
      expect(s.rekeyPending, isTrue);
      final staged = server
          .acceptedBy(owner.id)
          .where((m) => m == 'stageRekeyBlob')
          .length;
      expect(staged, 3);
      int keysSent() => net.queue.where((m) => m.type == spaceKeyType).length;
      final sent = keysSent();
      expect(sent, ids.length);

      // The next window. Nothing calls the service: it resumes by itself.
      t = t.add(const Duration(seconds: 61));
      server.beforeCall = null;
      server.requestLog.clear();
      final db = owner.device.db;
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (s.rekeyPending ||
          (await db.select(db.spaceOutbox).get()).isNotEmpty) {
        expect(DateTime.now().isBefore(deadline), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(s.keyEpoch, 2);
      expect(server.requestLog.where((r) => r.refused), isEmpty);
      expect(keysSent(), sent, reason: 'no key is sent twice');
      final stagedTimes = <String, int>{};
      for (final x in server.stageSubmissions) {
        final slot = '${x.scopeId}/${x.kind}';
        stagedTimes[slot] = (stagedTimes[slot] ?? 0) + 1;
      }
      expect(stagedTimes.values.toSet(), {
        1,
      }, reason: 'no slot is staged twice');
      // The resume starts where the window ended: no second begin, no
      // capability query, and only the slots that were still missing.
      final resumed = server.acceptedBy(owner.id);
      expect(resumed, isNot(contains('beginRekey')));
      expect(resumed, isNot(contains('queryCapabilities')));
      expect(
        resumed.where((m) => m == 'stageRekeyBlob').length,
        stagedTimes.length - staged,
      );
    });

    test('a 429 abandons neither a rotation at begin nor a create', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      await deliverAll([bob, carol]);
      var t = DateTime.utc(2026, 12, 17, 12, 0, 5);
      server.clock = () => t;
      server.rateLimit = apiRequestsPerMinute;
      server.beforeCall = (device, method) {
        if (device == owner.id && method == 'beginRekey') {
          server.spend(owner.id, apiRequestsPerMinute);
        }
      };
      final tooMany = throwsA(
        isA<SpaceApiException>().having((e) => e.status, 'status', 429),
      );
      await expectLater(owner.svc.removeMember(spaceId, carol.id), tooMany);
      final db = owner.device.db;
      expect((await db.select(db.spaceOutbox).getSingle()).kind, 'rotate');
      expect(await owner.svc.keys.pending(spaceId, 2), isNotNull);

      server.beforeCall = null;
      t = t.add(const Duration(seconds: 61));
      await owner.svc.resumeOutbox();
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(s.rekeyPending, isFalse);

      server.spend(owner.id, apiRequestsPerMinute);
      await expectLater(createSpace(owner, name: 'second'), tooMany);
      expect(server.spaces, hasLength(1));
      expect((await db.select(db.spaceOutbox).getSingle()).kind, 'create');
      t = t.add(const Duration(seconds: 61));
      await owner.svc.resumeOutbox();
      expect(server.spaces, hasLength(2));
      expect(await db.select(db.spaceOutbox).get(), isEmpty);
    });

    /// Waits until [done], moving the limiter's clock to the next window
    /// each time it has refused a request (so the service's own resume
    /// timer finds a fresh window). Nothing here calls the service.
    Future<List<String>> untilDone(
      Future<bool> Function() done,
      DateTime Function() now,
      void Function(DateTime) setNow,
    ) async {
      final refused = <String>[];
      var seen = 0;
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!await done()) {
        expect(DateTime.now().isBefore(deadline), isTrue, reason: '$refused');
        final log = server.requestLog;
        final fresh = [
          for (final r in log.skip(seen))
            if (r.refused) r.method,
        ];
        seen = log.length;
        if (fresh.isNotEmpty) {
          refused.addAll(fresh);
          setNow(now().add(const Duration(seconds: 61)));
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return refused;
    }

    test('a linked device without any session rotates a 100 member space: '
        'the key-bundle requests of the encryption run into 429 and the '
        'rotation still finishes by itself (review 5)', () async {
      final (owner, spaceId, ids) = await bigSpace(100, 10);
      final laptop = await client(primary: owner.id);
      await owner.svc.shareKeysWithOwnDevices();
      await laptop.deliver();
      await laptop.svc.refresh(spaceId);
      var t = DateTime.utc(2026, 12, 17, 12, 0, 5);
      server.clock = () => t;
      server.rateLimit = apiRequestsPerMinute;
      // From here on a first message to a device costs a key bundle, and
      // a refused one is a DioException like in the app.
      net.sessionBundles = true;
      laptop.build(rateLimitRetryAfter: const Duration(milliseconds: 500));
      net.queue.clear();
      server.requestLog.clear();

      await expectLater(
        laptop.svc.removeMember(spaceId, ids.removeLast()),
        throwsA(
          isA<DioException>().having(
            (e) => e.response?.statusCode,
            'status',
            429,
          ),
        ),
      );
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 1);
      expect(s.rekeyPending, isTrue);
      final sentInFirstWindow = net.queue
          .where((m) => m.type == spaceKeyType)
          .length;
      expect(sentInFirstWindow, greaterThan(0));
      expect(sentInFirstWindow, lessThan(ids.length));

      final db = laptop.device.db;
      final refused = await untilDone(
        () async =>
            !s.rekeyPending && (await db.select(db.spaceOutbox).get()).isEmpty,
        () => t,
        (next) => t = next,
      );
      expect(refused, contains('keyBundle'));
      expect(s.keyEpoch, 2);
      expect(server.keys(s, spaceId, 2)!.signer, laptop.id);
      // Every member and the own primary got the key exactly once, each
      // for one key bundle: a resume repeats neither.
      for (final id in [...ids, owner.id]) {
        expect(
          net.to(id).where((m) => m.type == spaceKeyType),
          hasLength(1),
          reason: id,
        );
      }
      final used = server.acceptedBy(laptop.id);
      expect(used.where((m) => m == 'keyBundle'), hasLength(ids.length + 1));
      expect(used.where((m) => m == 'beginRekey'), hasLength(1));
      final stagedTimes = <String, int>{};
      for (final x in server.stageSubmissions) {
        final slot = '${x.scopeId}/${x.kind}';
        stagedTimes[slot] = (stagedTimes[slot] ?? 0) + 1;
      }
      expect(stagedTimes.values.toSet(), {1}, reason: 'no slot staged twice');
    });

    test('a create and a channel create the server refuses with 429 are '
        'sent again by the service itself in the next window', () async {
      final owner = await client();
      var t = DateTime.utc(2026, 12, 17, 12, 0, 5);
      server.clock = () => t;
      server.rateLimit = apiRequestsPerMinute;
      owner.build(rateLimitRetryAfter: const Duration(milliseconds: 500));
      final db = owner.device.db;
      final tooMany = throwsA(
        isA<SpaceApiException>().having((e) => e.status, 'status', 429),
      );
      Future<bool> outboxEmpty() async =>
          (await db.select(db.spaceOutbox).get()).isEmpty;

      server.spend(owner.id, apiRequestsPerMinute);
      await expectLater(createSpace(owner), tooMany);
      expect(server.spaces, isEmpty);
      expect((await db.select(db.spaceOutbox).getSingle()).kind, 'create');
      // No resumeOutbox() from the test: the service comes back itself.
      await untilDone(outboxEmpty, () => t, (next) => t = next);
      final spaceId = server.spaces.keys.single;
      expect(await owner.svc.keyState(spaceId), SpaceKeyState.ready);

      server.spend(owner.id, apiRequestsPerMinute);
      await expectLater(
        owner.svc.createChannel(spaceId, name: 'later'),
        tooMany,
      );
      expect(server.spaces[spaceId]!.channels, hasLength(1));
      expect(
        (await db.select(db.spaceOutbox).getSingle()).kind,
        'channel-create',
      );
      await untilDone(outboxEmpty, () => t, (next) => t = next);
      expect(server.spaces[spaceId]!.channels, hasLength(2));
    });

    test('what a linked device signed is replaced after the device is gone: '
        'the flagged rotation of a remaining device lets a new member '
        'verify the space again (review 5)', () async {
      final owner = await client();
      final laptop = await client(primary: owner.id);
      final bob = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      await laptop.deliver();
      await laptop.svc.refresh(spaceId);
      for (final m in [bob, carol]) {
        await owner.svc.addMember(spaceId, m.id);
      }
      await deliverAll([bob, carol]);
      // The owner's signed device list names the laptop: how every reader
      // resolves the laptop's signing key.
      final laptopSigning = await laptop.device.keys.getSigningKeyPair();
      final signed = await signDeviceList(
        primarySigningKey: await owner.device.keys.getSigningKeyPair(),
        list: DeviceList(
          primaryDeviceId: owner.id,
          version: 1,
          devices: [
            DeviceListEntry(
              deviceId: laptop.id,
              identityKey: await laptop.device.keys.getPublicIdentityKey(),
              signingKey: base64Encode(
                (await laptopSigning.extractPublicKey()).bytes,
              ),
              consentSig: await signDeviceLinkConsent(
                companionSigningKey: laptopSigning,
                primaryDeviceId: owner.id,
                companionDeviceId: laptop.id,
              ),
            ),
          ],
        ),
      );
      server.deviceLists[laptop.id] = {
        'primaryDeviceId': owner.id,
        'payload': signed.payload,
        'signature': signed.signature,
      };

      // The laptop removes carol and rotates: the current key commitment
      // and every re-sealed blob are signed by the laptop's own key.
      await laptop.svc.removeMember(spaceId, carol.id);
      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(server.keys(s, spaceId, 2)!.signer, laptop.id);
      await deliverAll([owner, bob]);
      await owner.svc.refresh(spaceId);
      expect(await owner.svc.keyState(spaceId), SpaceKeyState.ready);
      final link = await owner.svc.createInvite(spaceId);

      // The laptop is deleted: no list names it, no key bundle is left.
      server.devices.remove(laptop.id);
      server.deviceLists.remove(laptop.id);
      net.queue.clear();
      // Without the server rule the space stays signed by a device nobody
      // new can resolve: the join fails for as long as the epoch lives.
      final early = await client();
      await expectLater(
        early.svc.joinByLink(link.toUri()),
        throwsA(
          isA<SpaceServiceException>().having(
            (e) => e.code,
            'code',
            'key_unverified',
          ),
        ),
      );

      // The server flags the scopes the device signed. The owner's app,
      // restarted (no cached companion key), rotates by itself at its next
      // refresh and re-seals the laptop's blobs under its own signature.
      server.flagLostSigner(laptop.id);
      expect(s.rekeyPending, isTrue);
      owner.build();
      await owner.svc.refresh(spaceId);
      expect(s.rekeyPending, isFalse);
      expect(s.keyEpoch, 3);
      expect(server.keys(s, spaceId, 3)!.signer, owner.id);
      expect(s.blobs.values.map((b) => b.updatedBy).toSet(), {owner.id});

      final fresh = await owner.svc.createInvite(spaceId);
      net.queue.clear(); // nobody delivers anything from here on
      final joiner = await client();
      final result = await joiner.svc.joinByLink(fresh.toUri());
      expect(result.keyState, SpaceKeyState.ready);
      expect(result.state!.name, 'Jay dev');
      expect(result.channels.single.name, 'general');
    });

    test('AC-A16: a removal during the rotation forces a new key', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final dave = await client();
      await owner.svc.addMember(spaceId, dave.id);
      await dave.deliver();
      var removed = false;
      owner.build(
        onStep: (s) {
          if (s == 'rotate:c' && !removed) {
            removed = true;
            server.removeIdentity(server.spaces[spaceId]!, dave.id);
          }
        },
      );
      await owner.svc.removeMember(spaceId, carol.id);

      final s = server.spaces[spaceId]!;
      expect(s.keyEpoch, 2);
      expect(s.rekeyPending, isFalse);
      final daveGot = dave.queuedKeys();
      expect(daveGot, hasLength(1), reason: 'dave got the first K only');
      expect(
        daveGot.single.commitment,
        isNot(s.keys['$spaceId/2']!.commitment),
      );
      for (final e in blobsOf(spaceId)) {
        expect(
          await opensWith(spaceId, e.key, e.value, daveGot.single.key, 2),
          isFalse,
        );
      }
      await bob.deliver();
      expect((await bob.svc.keys.current(spaceId))!.epoch, 2);
    });

    test('a member added during the rotation is recorded before K\' is sent '
        'to them: a crash, their removal and an expired rekey still discard '
        'K\'', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final eve = await client();
      final s = server.spaces[spaceId]!;
      var added = false;
      var crash = true;
      owner.build(
        onStep: (step) {
          if (step == 'rotate:d' && !added) {
            // Somebody else adds eve after the keys went out.
            added = true;
            server.addHuman(s, eve.id, 'member');
          }
          if (step == 'rotate:e-added' && crash) {
            crash = false;
            throw StateError('killed after K\' reached eve');
          }
        },
      );
      await expectLater(
        owner.svc.removeMember(spaceId, carol.id),
        throwsStateError,
      );
      final eveGot = eve.queuedKeys();
      expect(eveGot, hasLength(1), reason: 'eve holds K\'');
      // While the rotator is down eve is removed and the staged rekey
      // expires, taking its removal flag with it.
      server.removeIdentity(s, eve.id);
      s.rekeys.clear();

      owner.build();
      await owner.svc.resumeOutbox();
      await owner.svc.refresh(spaceId);
      expect(s.rekeyPending, isFalse);
      expect(
        s.keys['$spaceId/${s.keyEpoch}']!.commitment,
        isNot(eveGot.single.commitment),
      );
      await bob.deliver();
      expect(await bob.svc.keyState(spaceId), SpaceKeyState.ready);
    });

    test('a channel edit and a canvas seal take the key kind from the '
        'server, not from a stale local visibility', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(spaceId, name: 'ops');
      await deliverAll([bob]);
      await bob.svc.refresh(spaceId);
      expect(
        await owner.svc.setVisibility(spaceId, groupId, 'private'),
        RotationResult.committed,
      );
      // Bob gets the key but his channel row still says "open".
      await bob.deliver();
      await bob.svc.refresh(spaceId);
      await (bob.device.db.update(
        bob.device.db.conversations,
      )..where((c) => c.id.equals(groupId))).write(
        const ConversationsCompanion(channelVisibility: Value('open')),
      );

      final sealed = await bob.svc.sealScopeBlob(
        spaceId: spaceId,
        scopeId: groupId,
        kind: SpaceBlobKind.canvas,
        version: 1,
        content: CanvasContent(text: 'x', editedAt: 1, editor: bob.id).toJson(),
      );
      expect(sealed.keyKind, SpaceKeyKind.private);

      // The server refuses a ciphertext sealed under another kind of key,
      // also when the epoch number happens to match.
      final c = server.spaces[spaceId]!.channels[groupId]!;
      await expectLater(
        server
            .api(owner.id)
            .putBlob(
              spaceId,
              groupId,
              SpaceBlobKind.state,
              baseVersion:
                  server.spaces[spaceId]!.blobs['$groupId/state']!.version,
              keyEpoch: c.keyEpoch,
              keyKind: SpaceKeyKind.open,
              ciphertext: Uint8List(40),
            ),
        throwsA(
          isA<SpaceApiException>().having(
            (e) => e.code,
            'code',
            'stale_key_epoch',
          ),
        ),
      );

      // The owner (a manager in the channel) edits with a stale row too.
      await (owner.device.db.update(
        owner.device.db.conversations,
      )..where((c) => c.id.equals(groupId))).write(
        const ConversationsCompanion(channelVisibility: Value('open')),
      );
      await owner.svc.setChannelState(
        spaceId,
        groupId,
        (s) => ChannelState(name: 'ops-2', description: s.description),
      );
      expect(server.spaces[spaceId]!.blobs['$groupId/state']!.keyKind, 'p');
      await bob.svc.refresh(spaceId);
      expect(
        (await bob.svc.channels(
          spaceId,
        )).firstWhere((x) => x.groupId == groupId).name,
        'ops-2',
        reason: 'a channel member can read the edit',
      );
    });

    test('a conversion between the space read and the blob read of a '
        'channel edit: the pair is read again and nothing is sealed under '
        'the open key', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(spaceId, name: 'ops');
      await deliverAll([bob]);
      await bob.svc.refresh(spaceId);
      expect(
        await owner.svc.setVisibility(spaceId, groupId, 'private'),
        RotationResult.committed,
      );
      await bob.deliver();
      await bob.svc.refresh(spaceId);
      final c = server.spaces[spaceId]!.channels[groupId]!;
      expect(server.spaces[spaceId]!.blobs['$groupId/state']!.keyKind, 'p');

      // The owner's first space read still shows the channel as it was
      // BEFORE the conversion; the blob read that follows already returns
      // the private blob (the private key is promoted locally).
      var spaceReads = 0;
      var puts = 0;
      void hooks({required bool forever}) {
        spaceReads = 0;
        puts = 0;
        server.beforeCall = (device, method) {
          if (device != owner.id) return;
          if (method == 'getSpace') {
            spaceReads++;
            c.visibility = forever || spaceReads == 1 ? 'open' : 'private';
          } else if (method == 'getBlob') {
            c.visibility = 'private';
          } else if (method == 'putBlob') {
            puts++;
          }
        };
      }

      hooks(forever: false);
      await owner.svc.setChannelState(
        spaceId,
        groupId,
        (s) => ChannelState(name: 'ops-2', description: s.description),
      );
      server.beforeCall = null;
      expect(spaceReads, 2, reason: 'the disagreeing pair was read again');
      expect(puts, 1, reason: 'no ciphertext under the open key left');
      expect(server.spaces[spaceId]!.blobs['$groupId/state']!.keyKind, 'p');
      await bob.svc.refresh(spaceId);
      expect(
        (await bob.svc.channels(
          spaceId,
        )).firstWhere((x) => x.groupId == groupId).name,
        'ops-2',
      );

      // A pair that never agrees: a conflict, and nothing is sent at all.
      hooks(forever: true);
      await expectLater(
        owner.svc.setChannelState(
          spaceId,
          groupId,
          (s) => ChannelState(name: 'ops-3', description: s.description),
        ),
        throwsA(
          isA<SpaceServiceException>().having(
            (e) => e.code,
            'code',
            'conflict',
          ),
        ),
      );
      server.beforeCall = null;
      c.visibility = 'private';
      expect(puts, 0);
    });

    test('a key request names a private channel only to its members', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id],
      );
      // Bob never got the channel key.
      net.queue.clear();
      expect(await bob.svc.requestMissingKeys(spaceId), 1);
      List<String> wanted(String device) => [
        for (final m in net.to(device))
          if (m.type == spaceKeyRequestType)
            ...SpaceKeyRequestPayload.decode(
              m.body,
            )!.want.map((w) => w.scopeId),
      ];
      expect(wanted(owner.id), [groupId]);
      expect(wanted(carol.id), isEmpty, reason: 'carol is not in the channel');
      expect(
        net.queue.every(
          (m) => m.to == carol.id ? !m.body.contains(groupId) : true,
        ),
        isTrue,
      );
    });

    test('AC-A17 client side: writes and invites wait while the key is '
        'pending; the stored state stays', () async {
      final (owner, _, carol, spaceId) = await threeMembers();
      owner.build(autoRotate: false);
      await owner.svc.removeMember(spaceId, carol.id);
      expect(server.spaces[spaceId]!.rekeyPending, isTrue);
      await expectLater(
        owner.svc.setState(
          spaceId,
          (s) => SpaceState(name: 'Renamed', order: s.order),
        ),
        throwsA(
          isA<SpaceServiceException>().having(
            (e) => e.code,
            'code',
            'rekey_pending',
          ),
        ),
      );
      await expectLater(
        owner.svc.createInvite(spaceId),
        throwsA(isA<SpaceServiceException>()),
      );
      expect((await owner.svc.spaceState(spaceId))!.name, 'Jay dev');
    });

    test('a private key that arrives before the open-to-private commit is '
        'staged and promoted after it, not dropped', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(spaceId, name: 'ops');
      await deliverAll([bob]);
      var crash = true;
      owner.build(
        onStep: (s) {
          if (s == 'rotate:c' && crash) {
            crash = false;
            throw StateError('killed after the send');
          }
        },
      );
      await expectLater(
        owner.svc.setVisibility(spaceId, groupId, 'private'),
        throwsStateError,
      );
      // The channel is still open on the server when bob gets the key.
      expect(server.spaces[spaceId]!.channels[groupId]!.visibility, 'open');
      final early = await bob.deliver();
      expect(early.single.staged, 1);

      owner.build();
      await owner.svc.resumeOutbox();
      expect(server.spaces[spaceId]!.channels[groupId]!.visibility, 'private');
      // The resent copy is lost; the staged one must be enough.
      net.queue.removeWhere((m) => m.to == bob.id);
      await bob.svc.refresh(spaceId);
      final c = server.spaces[spaceId]!.channels[groupId]!;
      final k = await bob.svc.keys.current(groupId);
      expect(k?.epoch, c.keyEpoch);
      expect(
        (await bob.svc.channels(
          spaceId,
        )).firstWhere((x) => x.groupId == groupId).name,
        'ops',
      );
    });

    test('renaming a channel keeps its description', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        description: 'quarterly numbers',
      );
      final next = await owner.svc.setChannelState(
        spaceId,
        groupId,
        (c) => ChannelState(name: 'board-2', description: c.description),
      );
      expect(next.description, 'quarterly numbers');
      await bob.deliver();
      await bob.svc.refresh(spaceId);
      final renamed = await owner.svc.setChannelState(
        spaceId,
        groupId,
        (c) => ChannelState(name: 'board-3', description: c.description),
      );
      expect(renamed.name, 'board-3');
      expect(renamed.description, 'quarterly numbers');
    });

    test('losing a private channel marks it lost (not just archived); '
        'regaining it clears the mark', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id],
      );
      await deliverAll([bob]);
      await bob.svc.refresh(spaceId);
      Future<bool> lost() async =>
          await (bob.device.db.select(bob.device.db.backupState)
                ..where((r) => r.key.equals('$lostChannelKeyPrefix$groupId')))
              .getSingleOrNull() !=
          null;
      expect(await lost(), isFalse);
      final c = server.spaces[spaceId]!.channels[groupId]!;
      c.members.remove(bob.id);
      await bob.svc.refresh(spaceId);
      expect(await lost(), isTrue);
      c.members.add(bob.id);
      await bob.svc.refresh(spaceId);
      expect(await lost(), isFalse);
    });

    test('a private channel rotates after a member leaves it, and '
        'visibility changes keep epochs growing', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id, carol.id],
      );
      await owner.svc.settled();
      await deliverAll([bob, carol]);
      expect(
        (await bob.svc.channels(spaceId)).map((c) => c.name),
        contains('board'),
      );
      await owner.svc.removeMember(spaceId, carol.id);
      final c = server.spaces[spaceId]!.channels[groupId]!;
      expect(c.keyEpoch, 2);
      expect(c.rekeyPending, isFalse);
      expect(server.spaces[spaceId]!.blobs['$groupId/state']!.keyEpoch, 2);

      expect(
        await owner.svc.setVisibility(spaceId, groupId, 'open'),
        RotationResult.committed,
      );
      expect(c.visibility, 'open');
      expect(
        await owner.svc.setVisibility(spaceId, groupId, 'private'),
        RotationResult.committed,
      );
      expect(c.keyEpoch, 3);
      await deliverAll([bob]);
      await bob.svc.refresh(spaceId);
      expect(
        (await bob.svc.channels(
          spaceId,
        )).firstWhere((x) => x.groupId == groupId).name,
        'board',
      );
    });
  });

  // Spec 2026-12-15-mentions-and-channel-members section 5 (owner report
  // "members cannot be added to a channel"): PUT/DELETE /groups/{id}/members
  // on a channel, from the app's SpaceService.
  group('channel members', () {
    Future<(TestClient, TestClient, TestClient, String)> threeMembers() async {
      final owner = await client();
      final bob = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await owner.svc.addMember(spaceId, carol.id);
      await deliverAll([bob, carol]);
      return (owner, bob, carol, spaceId);
    }

    test('a manager adds a space member to a private channel: the member '
        'gets the channel key and reads the channel at once', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final groupId = await bob.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
      );
      await deliverAll([owner, bob, carol]);
      await carol.svc.refresh(spaceId);
      expect(
        (await carol.svc.channels(spaceId)).map((c) => c.groupId),
        isNot(contains(groupId)),
      );

      // Bob created it: a plain member, but the channel's manager.
      await bob.svc.addChannelMember(spaceId, groupId, carol.id.toUpperCase());
      expect(server.spaces[spaceId]!.channels[groupId]!.members, {
        bob.id,
        carol.id,
      });
      await deliverAll([carol]);
      await carol.svc.refresh(spaceId);
      expect(
        (await carol.svc.channels(
          spaceId,
        )).firstWhere((c) => c.groupId == groupId).name,
        'board',
      );
      expect(await carol.svc.keys.current(groupId), isNotNull);
    });

    // Review 2: the answer to the add is late, and in between another
    // manager removed the member again. The key must not follow it.
    for (final rotationPending in [true, false]) {
      test(
        'a member removed again before the add returned gets no key '
        '(${rotationPending ? 'rotation pending' : 'rotated elsewhere'})',
        () async {
          final (owner, bob, carol, spaceId) = await threeMembers();
          final groupId = await bob.svc.createChannel(
            spaceId,
            name: 'board',
            visibility: 'private',
          );
          await deliverAll([owner, bob, carol]);
          net.queue.clear();
          var added = false;
          server.beforeCall = (device, method) {
            if (device != bob.id) return;
            if (method == 'addChannelMember') {
              added = true;
            } else if (added) {
              // The first request after the add: by now carol is out again.
              added = false;
              final channel = server.spaces[spaceId]!.channels[groupId]!;
              channel.members.remove(carol.id);
              channel.rekeyPending = rotationPending;
            }
          };
          await bob.svc.addChannelMember(spaceId, groupId, carol.id);
          server.beforeCall = null;
          expect(net.to(carol.id), isEmpty);
          await deliverAll([carol]);
          expect(await carol.svc.keys.current(groupId), isNull);
        },
      );
    }

    // Review 6: the same late answer for a SPACE admission. The key that
    // is current when the add returns may already be the replacement.
    test('a space member removed again before the add returned gets no '
        'space key', () async {
      final (owner, _, _, spaceId) = await threeMembers();
      final dave = await client();
      net.queue.clear();
      var added = false;
      server.beforeCall = (device, method) {
        if (device != owner.id) return;
        if (method == 'addMember') {
          added = true;
        } else if (added) {
          // The first request after the add: another admin removed dave.
          added = false;
          server.spaces[spaceId]!.members.remove(dave.id);
        }
      };
      await owner.svc.addMember(spaceId, dave.id);
      server.beforeCall = null;
      expect(net.to(dave.id), isEmpty);

      // Still listed: the key of the listed epoch is sent.
      await owner.svc.addMember(spaceId, dave.id);
      expect(net.to(dave.id).map((m) => m.type), [spaceKeyType]);
    });

    // Review 6: the key of a new private channel is promoted before it is
    // distributed, so a retry finds no pending key any more.
    // S2 (1.9.0, "creating a channel takes long"): the creator waited for
    // the create, a full refetch of the space, the member list and one
    // key message per member device, in line. Guard: ONE request.
    test('creating a channel waits for one request; the refetch and the '
        'key distribution run behind it', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      net.queue.clear();
      List<String> requests() => server.acceptedBy(owner.id);

      server.requestLog.clear();
      final open = await owner.svc.createChannel(spaceId, name: 'ops');
      expect(requests(), ['createChannel'], reason: 'open channel');
      var row = await (owner.device.db.select(
        owner.device.db.conversations,
      )..where((c) => c.id.equals(open))).getSingle();
      expect(row.title, 'ops', reason: 'listed with its name at once');
      expect(row.spaceId, spaceId);
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        isEmpty,
        reason: 'nothing of an open channel is left to deliver',
      );
      await owner.svc.settled();

      server.requestLog.clear();
      final board = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id, carol.id],
      );
      expect(requests(), ['createChannel'], reason: 'private channel');
      row = await (owner.device.db.select(
        owner.device.db.conversations,
      )..where((c) => c.id.equals(board))).getSingle();
      expect(row.title, 'board');
      expect(
        await owner.svc.keys.current(board),
        isNotNull,
        reason: 'the creator can write at once',
      );
      expect(net.to(bob.id), isEmpty, reason: 'keys go out behind the create');
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        hasLength(1),
        reason: 'durable until the keys left',
      );

      await owner.svc.settled();
      expect(requests(), containsAll(['getSpace', 'channelMembers']));
      expect(net.to(bob.id), hasLength(1));
      expect(net.to(carol.id), hasLength(1));
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        isEmpty,
      );
      await deliverAll([bob, carol]);
      expect(await bob.svc.keys.current(board), isNotNull);
    });

    test('a channel created by a run that died before the distribution is '
        'not created twice on the resume', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      net.queue.clear();
      server.beforeCall = (device, method) {
        if (device == owner.id && method == 'getSpace') {
          throw SpaceApiException(0, 'offline');
        }
      };
      final board = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id],
      );
      await owner.svc.settled();
      server.beforeCall = null;
      expect(net.to(bob.id), isEmpty);

      server.requestLog.clear();
      await owner.svc.resumeOutbox();
      expect(
        server.acceptedBy(owner.id),
        isNot(contains('createChannel')),
        reason: 'the entry remembers that the server has the channel',
      );
      expect(net.to(bob.id), hasLength(1));
      expect(server.spaces[spaceId]!.channels.keys, contains(board));
    });

    test('a private channel whose first key distribution was interrupted '
        'finishes it on the retry: people and bots get the key once, a '
        'member removed meanwhile gets none', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final bot = await client(bot: true);
      final dave = await client();
      await owner.svc.addMember(spaceId, bot.id);
      await owner.svc.addMember(spaceId, dave.id);
      await deliverAll([bot, dave]);
      net.queue.clear();

      // The connection is lost after bob was served.
      var down = false;
      net.reject = (m) {
        if (m.type != spaceKeyType) return false;
        if (m.to == carol.id) down = true;
        return down;
      };
      late String groupId;
      server.afterCall = (device, method) {
        if (method == 'createChannel') {
          groupId = server.spaces[spaceId]!.channels.keys.last;
        }
      };
      // The create itself succeeds (1.9.0, S2): the distribution runs
      // behind it and its failure stays in the outbox.
      await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id, carol.id, dave.id],
        botIds: [bot.id],
      );
      await owner.svc.settled();
      server.afterCall = null;
      final channel = server.spaces[spaceId]!.channels[groupId]!;
      expect(channel.members, {owner.id, bob.id, carol.id, dave.id, bot.id});
      expect(await owner.svc.keys.pending(groupId, 1), isNull);
      expect(await owner.svc.keys.current(groupId), isNotNull);
      expect(net.to(bob.id), hasLength(1));
      expect(net.to(carol.id), isEmpty);
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        hasLength(1),
        reason: 'the create is not done before the key left',
      );

      // Dave leaves the channel before the retry (no rotation yet).
      channel.members.remove(dave.id);
      net.reject = null;
      await owner.svc.resumeOutbox();
      expect(net.to(bob.id), hasLength(1), reason: 'not sent twice');
      expect(net.to(carol.id), hasLength(1));
      expect(net.to(bot.id), hasLength(1), reason: 'bots hold the channel too');
      expect(net.to(dave.id), isEmpty);
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        isEmpty,
      );
      await deliverAll([carol, bot]);
      expect(await carol.svc.keys.current(groupId), isNotNull);
      expect(await bot.svc.keys.current(groupId), isNotNull);
    });

    // Review 3 of 1.9.0: the retry of the distribution listed the channel
    // again with what the create had said.
    test('a private channel renamed while its first key distribution waits '
        'keeps the new name when the retry fails again', () async {
      final (owner, bob, _, spaceId) = await threeMembers();
      net.queue.clear();
      net.reject = (m) => m.type == spaceKeyType;
      late String groupId;
      server.afterCall = (device, method) {
        if (method == 'createChannel') {
          groupId = server.spaces[spaceId]!.channels.keys.last;
        }
      };
      await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id],
      );
      await owner.svc.settled();
      server.afterCall = null;
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        hasLength(1),
      );
      await owner.svc.setChannelState(
        spaceId,
        groupId,
        (c) => ChannelState(name: 'board-2', description: c.description),
      );
      Future<Conversation> row() => (owner.device.db.select(
        owner.device.db.conversations,
      )..where((c) => c.id.equals(groupId))).getSingle();
      final renamed = await row();
      expect(renamed.title, 'board-2');

      // The retry cannot reach the server at all.
      server.beforeCall = (device, method) {
        if (device == owner.id) throw const SpaceApiException(0, 'offline');
      };
      try {
        await owner.svc.resumeOutbox();
      } on SpaceApiException {
        // Stays in the outbox.
      }
      server.beforeCall = null;
      final after = await row();
      expect(after.title, 'board-2');
      expect(after.channelStateVersion, renamed.channelStateVersion);
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        hasLength(1),
      );
    });

    // Review 7: only a definitive refusal means "left the channel".
    test('a private channel whose roster cannot be read after the create '
        '(503, connection lost) keeps its outbox entry: the retry sends '
        'the first key to the picked members and bots', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final bot = await client(bot: true);
      await owner.svc.addMember(spaceId, bot.id);
      await deliverAll([bot]);
      net.queue.clear();

      for (final failure in const [
        SpaceApiException(503, 'http_503'),
        SpaceApiException(0, 'offline'),
      ]) {
        late String groupId;
        server.afterCall = (device, method) {
          if (method == 'createChannel') {
            groupId = server.spaces[spaceId]!.channels.keys.last;
          }
        };
        server.beforeCall = (device, method) {
          if (device == owner.id && method == 'channelMembers') throw failure;
        };
        await owner.svc.createChannel(
          spaceId,
          name: 'board ${failure.status}',
          visibility: 'private',
          memberIds: [bob.id, carol.id],
          botIds: [bot.id],
        );
        await owner.svc.settled();
        server.afterCall = null;
        expect(net.to(bob.id), isEmpty);
        expect(
          await owner.device.db.select(owner.device.db.spaceOutbox).get(),
          hasLength(1),
          reason: 'a transient failure is not a lost membership',
        );

        server.beforeCall = null;
        await owner.svc.resumeOutbox();
        for (final c in [bob, carol, bot]) {
          expect(net.to(c.id), hasLength(1));
        }
        expect(
          await owner.device.db.select(owner.device.db.spaceOutbox).get(),
          isEmpty,
        );
        await deliverAll([bob, carol, bot]);
        expect(await bob.svc.keys.current(groupId), isNotNull);
        expect(await bot.svc.keys.current(groupId), isNotNull);
        net.queue.clear();
      }
    });

    test('a bot is added to an open channel and removed again without a '
        'key message or a rotation', () async {
      final owner = await client();
      final bot = await client(bot: true);
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bot.id);
      await deliverAll([bot]);
      final groupId = await owner.svc.createChannel(spaceId, name: 'ops');
      final channel = server.spaces[spaceId]!.channels[groupId]!;
      expect(channel.members, {owner.id}, reason: 'bots are added per channel');

      net.queue.clear();
      await owner.svc.addChannelMember(spaceId, groupId, bot.id);
      expect(channel.members, {owner.id, bot.id});
      expect(
        net.queue,
        isEmpty,
        reason: 'the open key derives from the space key',
      );
      await bot.svc.refresh(spaceId);
      expect(
        (await bot.svc.channels(
          spaceId,
        )).firstWhere((c) => c.groupId == groupId).name,
        'ops',
      );

      await owner.svc.removeChannelMember(spaceId, groupId, bot.id);
      expect(channel.members, {owner.id});
      expect(channel.rekeyPending, isFalse);
      expect(server.spaces[spaceId]!.rekeyPending, isFalse);
    });

    test('the server rules reach the caller as codes', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final stranger = await client();
      final open = await owner.svc.createChannel(spaceId, name: 'ops');
      final priv = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
      );
      Future<void> refused(Future<void> action, String code, int status) =>
          expectLater(
            action,
            throwsA(
              isA<SpaceApiException>()
                  .having((e) => e.code, 'code', code)
                  .having((e) => e.status, 'status', status),
            ),
          );
      // People of an open channel are members by derivation.
      await refused(
        owner.svc.addChannelMember(spaceId, open, bob.id),
        'open_channel',
        409,
      );
      await refused(
        owner.svc.addChannelMember(spaceId, priv, stranger.id),
        'not_a_space_member',
        409,
      );
      await owner.svc.addChannelMember(spaceId, priv, bob.id);
      await refused(
        owner.svc.addChannelMember(spaceId, priv, bob.id),
        'already_member',
        409,
      );
      // Bob is in the channel but neither its creator nor an admin.
      await refused(
        bob.svc.addChannelMember(spaceId, priv, carol.id),
        'http_403',
        403,
      );
      // A companion has exactly its identity's rights: Bob's laptop is
      // refused like Bob (the refusal is the role, not the device).
      final laptop = await client(primary: bob.id);
      await refused(
        laptop.svc.addChannelMember(spaceId, priv, carol.id),
        'http_403',
        403,
      );
    });

    test('removing a person from a private channel rotates its key', () async {
      final (owner, bob, carol, spaceId) = await threeMembers();
      final groupId = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
        memberIds: [bob.id, carol.id],
      );
      await deliverAll([bob, carol]);
      await owner.svc.removeChannelMember(spaceId, groupId, carol.id);
      final channel = server.spaces[spaceId]!.channels[groupId]!;
      expect(channel.members, {owner.id, bob.id});
      expect(channel.keyEpoch, 2, reason: 'the refresh ran the rotation');
      expect(channel.rekeyPending, isFalse);
      expect(server.spaces[spaceId]!.members.keys, contains(carol.id));
      await deliverAll([bob]);
      await bob.svc.refresh(spaceId);
      expect((await bob.svc.keys.current(groupId))!.epoch, 2);
    });
  });

  group('key messages (AC-A20)', () {
    test('a device linked after the space existed is served at the next '
        'refreshAll, once; a device without spaces1 stays unserved until it '
        'publishes; staged keys are never pushed', () async {
      final owner = await client();
      final spaceId = await createSpace(owner);
      final board = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
      );
      // A forged key for a future epoch sits staged on the owner.
      final forged = newSpaceKey();
      await owner.svc.keys.stage(
        StoredSpaceKey(
          scopeId: spaceId,
          epoch: 2,
          key: Uint8List.fromList(forged),
          commitment: Uint8List.fromList(
            computeSpaceKeyCommitment(
              scopeKey: forged,
              spaceId: spaceId,
              scopeId: spaceId,
              epoch: 2,
            ),
          ),
          status: SpaceKeyStatus.staged,
          receivedAt: DateTime.now().toUtc(),
        ),
      );
      net.queue.clear();

      // Linked later; the old web build has not published spaces1 yet.
      final web = await client(primary: owner.id, capable: false);
      final other = await client();
      await owner.svc.refreshAll();
      expect(net.queue, isEmpty, reason: 'not capable: nothing is sent');

      server.devices[web.id]!.capabilities = const [capabilitySpaces];
      await owner.svc.refreshAll();
      expect(net.to(other.id), isEmpty);
      final entries = web.queuedKeys();
      expect(
        {for (final e in entries) (e.scopeId, e.epoch)},
        {(spaceId, 1), (board, 1)},
        reason: 'current keys only, the staged epoch 2 stays home',
      );
      final outcomes = await web.deliver();
      expect(outcomes.single.promoted, 2);
      expect(await web.svc.keyState(spaceId), SpaceKeyState.ready);
      expect((await web.svc.spaceState(spaceId))!.name, 'Jay dev');
      expect(
        (await web.svc.channels(
          spaceId,
        )).firstWhere((c) => c.groupId == board).name,
        'board',
      );

      // Served: nothing more on later passes, also from a restarted app.
      net.queue.clear();
      await owner.svc.refreshAll();
      owner.build();
      await owner.svc.refreshAll();
      expect(net.queue, isEmpty);
      // The explicit push at a link (device-list change) sends again.
      expect(await owner.svc.shareKeysWithOwnDevices(force: true), 1);
    });

    // Review 1 of 1.6.0: a linked device about to delete itself.
    test('hand-over before a deletion sends every key again although the '
        'devices are recorded as served, and answers false while a '
        'creation is still in the outbox', () async {
      final phone = await client();
      final web = await client(primary: phone.id);
      final spaceId = await createSpace(web);
      await web.svc.shareKeysWithOwnDevices();
      expect(phone.queuedKeys().map((e) => (e.scopeId, e.epoch)), [
        (spaceId, 1),
      ]);
      // The phone stayed away longer than the server keeps a message.
      net.queue.clear();
      expect(await web.svc.shareKeysWithOwnDevices(), 0, reason: 'served');

      expect(await web.svc.handOverKeysBeforeDeletion(), isTrue);
      expect(phone.queuedKeys().map((e) => (e.scopeId, e.epoch)), [
        (spaceId, 1),
      ]);

      // A second space whose creation lost its answer: the key is only in
      // the outbox. Offline it cannot be finished: not handed over.
      var crash = true;
      web.build(
        onStep: (s) {
          if (s == 'create:b' && crash) {
            crash = false;
            throw StateError('killed');
          }
        },
      );
      await expectLater(createSpace(web), throwsStateError);
      final second = server.spaces.keys.firstWhere((id) => id != spaceId);
      web.build();
      server.offline.add(web.id);
      net.queue.clear();
      expect(await web.svc.handOverKeysBeforeDeletion(), isFalse);
      expect(net.queue, isEmpty, reason: 'nothing is claimed half way');

      // Online again: the creation is finished first, then both keys go.
      server.offline.clear();
      expect(await web.svc.handOverKeysBeforeDeletion(), isTrue);
      expect(
        {for (final e in phone.queuedKeys()) (e.scopeId, e.epoch)},
        {(spaceId, 1), (second, 1)},
      );
    });

    // Review 3 of 1.6.0.
    test('hand-over before a deletion sends a private channel key this '
        'device holds without the key of its space', () async {
      final phone = await client();
      final web = await client(primary: phone.id);
      final spaceId = await createSpace(web);
      final board = await web.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
      );
      await web.svc.settled();
      // As on a linked device that still waits for the space key.
      await web.keyStore.removeScope(spaceId);
      net.queue.clear();

      expect(await web.svc.handOverKeysBeforeDeletion(), isTrue);
      expect(phone.queuedKeys().map((e) => (e.scopeId, e.epoch)), [(board, 1)]);
    });

    test('hand-over before a deletion is not complete when this device left '
        'the identity during the pass: the pass ends normally, the answer '
        'is false', () async {
      final phone = await client();
      final web = await client(primary: phone.id);
      await createSpace(web);
      net.queue.clear();
      // The phone unlinked the web exactly when the key leaves: the
      // refresh and the checks before the send still saw one identity.
      net.reject = (m) {
        if (m.to == phone.id) web.identityOverride = web.id;
        return false;
      };
      expect(await web.svc.handOverKeysBeforeDeletion(), isFalse);
      net.reject = null;
    });

    test('own devices get keys only after a successful fresh refresh of '
        'the verified list: a failed refresh sends nothing and the next '
        'sync retries; a revoked device still in the stored snapshot gets '
        'none; a revocation stored during the pass stops the sends', () async {
      final owner = await client();
      final first = await createSpace(owner);
      await createSpace(owner, name: 'Family');
      final web = await client(primary: owner.id);
      net.queue.clear();

      // The refresh fails (offline, 5xx, a list that does not verify).
      owner.ownListRefreshError = StateError('offline');
      await owner.svc.refreshAll();
      expect(net.to(web.id), isEmpty);
      await expectLater(owner.svc.shareKeysWithOwnDevices(), throwsStateError);
      expect(net.to(web.id), isEmpty);
      expect(
        await (owner.device.db.select(
          owner.device.db.backupState,
        )..where((s) => s.key.like('$ownKeysServedKeyPrefix%'))).get(),
        isEmpty,
      );

      // The primary revoked the web; this device's snapshot still has it.
      owner.ownListRefreshError = null;
      owner.storedOwnDevices = [owner.id, web.id];
      server.devices[web.id]!.identity = web.id;
      await owner.svc.refreshAll();
      expect(await owner.svc.shareKeysWithOwnDevices(force: true), 0);
      expect(net.to(web.id), isEmpty);

      // Linked again; the revocation is stored while the pass runs, after
      // the first message: the second space's key is never sent.
      server.devices[web.id]!.identity = owner.id;
      net.reject = (m) {
        if (m.to == web.id) owner.storedOwnDevices = [owner.id];
        return false;
      };
      await owner.svc.refreshAll();
      expect(web.queuedKeys(), hasLength(1));
      expect(
        await (owner.device.db.select(
          owner.device.db.backupState,
        )..where((s) => s.key.like('$ownKeysServedKeyPrefix%'))).get(),
        isEmpty,
        reason: 'what a revoked device was sent is forgotten',
      );
      net.reject = null;
      expect(first, isNotEmpty);
    });

    test('served keys are tracked per device, scope and epoch: a key that '
        'is verified only later, a new epoch and the rest of a partial '
        'send go out at the next sync, nothing twice', () async {
      final owner = await client();
      final bob = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await owner.svc.addMember(spaceId, carol.id);
      // Bob's key message is lost; his web is linked while he has no key.
      net.queue.clear();
      final bobWeb = await client(primary: bob.id);
      await bob.svc.refreshAll();
      expect(bobWeb.queuedKeys(), isEmpty, reason: 'bob holds no key yet');

      // The key arrives (bob asked the owner) and is verified.
      await deliverAll([owner, bob]);
      expect(await bob.svc.keyState(spaceId), SpaceKeyState.ready);
      net.queue.removeWhere((m) => m.to == bobWeb.id);
      await bob.svc.refreshAll();
      expect(
        {for (final e in bobWeb.queuedKeys()) (e.scopeId, e.epoch)},
        {(spaceId, 1)},
        reason: 'the earlier empty pass did not mark the web served',
      );
      net.queue.clear();
      await bob.svc.refreshAll();
      expect(net.to(bobWeb.id), isEmpty, reason: 'sent once');

      // Rotation: bob gets epoch 2 and passes it on at his next sync.
      await owner.svc.removeMember(spaceId, carol.id);
      await deliverAll([owner, bob]);
      net.queue.clear();
      await bob.svc.refreshAll();
      expect(
        {for (final e in bobWeb.queuedKeys()) (e.scopeId, e.epoch)},
        {(spaceId, 2)},
      );

      // Partial send: two spaces, the second message is lost.
      final ownerWeb = await client(primary: owner.id);
      // The create itself runs the tracked pass (review 8): its failure
      // does not fail the create, and it is reported for a retry.
      net.queue.clear();
      var seen = 0;
      var unserved = 0;
      owner.svc.onOwnDevicesUnserved = () => unserved++;
      net.reject = (m) => m.to == ownerWeb.id && ++seen == 2;
      final second = await createSpace(owner, name: 'Family');
      expect(unserved, 1);
      final got = {for (final e in ownerWeb.queuedKeys()) e.scopeId};
      expect(got, hasLength(1));
      net.reject = null;
      net.queue.clear();
      await owner.svc.refreshAll();
      expect(
        {for (final e in ownerWeb.queuedKeys()) e.scopeId},
        {spaceId, second}.difference(got),
        reason: 'only the key that was not accepted is sent again',
      );
      net.queue.clear();
      await owner.svc.refreshAll();
      expect(net.to(ownerWeb.id), isEmpty);
    });

    // Review 15 of 1.5.0: the pass awaits the network between collecting
    // the keys and sending them.
    test('review 15: sender and recipient move to another identity while a '
        'pass waits for the capability lookup: no key of the previous '
        'identity leaves', () async {
      final owner = await client();
      final spaceId = await createSpace(owner);
      final web = await client(primary: owner.id);
      await owner.svc.refreshAll();
      await web.deliver();
      expect(await web.svc.keyState(spaceId), SpaceKeyState.ready);
      final tablet = await client(primary: owner.id);
      final other = await client();
      net.queue.clear();

      server.beforeCall = (device, method) {
        if (device != web.id || method != 'queryCapabilities') return;
        // Both now belong to another identity, on the server and in what
        // the web believes; the named relay would accept the pair.
        server.devices[web.id]!.identity = other.id;
        server.devices[tablet.id]!.identity = other.id;
        web.identityOverride = other.id;
        web.storedDevices[other.id] = [other.id, web.id, tablet.id];
      };
      expect(await web.svc.shareKeysWithOwnDevices(), 0);
      expect(net.queue, isEmpty);
      server.beforeCall = null;
    });

    test('review 15: a member added by the id of its LINKED device gets the '
        'key (space and private channel); a server that does not name the '
        'identity sends nothing for the channel', () async {
      final owner = await client();
      final bob = await client();
      final bobWeb = await client(primary: bob.id);
      final spaceId = await createSpace(owner);
      net.queue.clear();
      await owner.svc.addMember(spaceId, bobWeb.id.toUpperCase());
      expect(server.spaces[spaceId]!.members.keys, contains(bob.id));
      expect(bob.queuedKeys().map((e) => e.scopeId), [spaceId]);
      expect(bobWeb.queuedKeys().map((e) => e.scopeId), [spaceId]);

      final priv = await owner.svc.createChannel(
        spaceId,
        name: 'board',
        visibility: 'private',
      );
      final old = await owner.svc.createChannel(
        spaceId,
        name: 'old',
        visibility: 'private',
      );
      net.queue.clear();
      await owner.svc.addChannelMember(spaceId, priv, bobWeb.id);
      expect(bob.queuedKeys().map((e) => e.scopeId), [priv]);
      expect(bobWeb.queuedKeys().map((e) => e.scopeId), [priv]);

      net.queue.clear();
      server.oldChannelAddAnswer = true;
      await owner.svc.addChannelMember(spaceId, old, bobWeb.id);
      expect(server.spaces[spaceId]!.channels[old]!.members, contains(bob.id));
      expect(bob.queuedKeys(), isEmpty);
    });

    test('the server refuses an own device revoked after the local checks '
        '(checked relay): nothing arrives, its bookkeeping is dropped, the '
        'pass and a create do not fail, other own devices are still '
        'served', () async {
      final owner = await client();
      await createSpace(owner);
      final web = await client(primary: owner.id);
      final tablet = await client(primary: owner.id);
      net.queue.clear();
      Future<List<BackupStateData>> markers() => (owner.device.db.select(
        owner.device.db.backupState,
      )..where((s) => s.key.like('$ownKeysServedKeyPrefix%'))).get();

      // Another device of the identity revokes the web
      // exactly when the message leaves: the refresh and the in-queue
      // check both still saw it, only the server knows.
      net.reject = (m) {
        if (m.to == web.id) {
          server.devices[web.id]!.identity = web.id;
          owner.storedOwnDevices = [owner.id, web.id, tablet.id];
        }
        return false;
      };
      await owner.svc.refreshAll();
      expect(net.to(web.id), isEmpty);
      expect(tablet.queuedKeys(), hasLength(1));
      expect((await markers()).map((m) => m.key), [
        '$ownKeysServedKeyPrefix${tablet.id}',
      ]);

      // A create while the stored list is still behind: the revoked device
      // gets nothing and the operation completes.
      net.queue.clear();
      final second = await createSpace(owner, name: 'Family');
      expect(await owner.svc.keyState(second), SpaceKeyState.ready);
      expect(net.to(web.id), isEmpty);
      expect(tablet.queuedKeys().map((e) => e.scopeId), contains(second));
      net.reject = null;
    });

    test('a forced push forgets what the devices were sent BEFORE it '
        'sends: after a forced pass that fails (the send, or the list '
        'refresh) the next normal sync sends the unsent keys', () async {
      final owner = await client();
      final first = await createSpace(owner);
      final second = await createSpace(owner, name: 'Family');
      final web = await client(primary: owner.id);
      net.queue.clear();
      await owner.svc.refreshAll();
      expect(web.queuedKeys(), hasLength(2));
      net.queue.clear();
      await owner.svc.refreshAll();
      expect(net.queue, isEmpty, reason: 'served');

      // The web was wiped and linked again under the same id; the forced
      // push gets one message through, then the connection drops.
      var seen = 0;
      net.reject = (m) => m.to == web.id && ++seen == 2;
      await expectLater(
        owner.svc.shareKeysWithOwnDevices(force: true),
        throwsStateError,
      );
      final got = {for (final e in web.queuedKeys()) e.scopeId};
      expect(got, hasLength(1));
      net.reject = null;
      net.queue.clear();
      await owner.svc.refreshAll();
      expect(
        {for (final e in web.queuedKeys()) e.scopeId},
        {first, second}.difference(got),
        reason: 'the old entries of the earlier link must not hide it',
      );

      // The same when the forced pass fails before any send.
      net.queue.clear();
      owner.ownListRefreshError = StateError('offline');
      await expectLater(
        owner.svc.shareKeysWithOwnDevices(force: true),
        throwsStateError,
      );
      expect(net.queue, isEmpty);
      owner.ownListRefreshError = null;
      await owner.svc.refreshAll();
      expect({for (final e in web.queuedKeys()) e.scopeId}, {first, second});
    });

    test('refreshAll drops a GET /spaces snapshot answered for the '
        'identity this device was before a link: nothing is marked '
        'removed, no key is deleted, the pass reports it', () async {
      final owner = await client();
      final spaceId = await createSpace(owner);
      final web = await client(primary: owner.id);
      await owner.svc.refreshAll();
      await web.svc.refreshAll();
      await deliverAll([owner, web]);
      expect(await web.svc.keyState(spaceId), SpaceKeyState.ready);

      // A pass that started while the web was still standalone: the server
      // answers the list for that identity (empty); the link lands while
      // the answer is on its way.
      server.devices[web.id]!.identity = web.id;
      web.identityOverride = web.id;
      server.afterCall = (device, method) {
        if (device == web.id && method == 'listSpaces') {
          server.devices[web.id]!.identity = owner.id;
          web.identityOverride = null;
        }
      };
      await expectLater(
        web.svc.refreshAll(),
        throwsA(isA<SpaceSnapshotStale>()),
      );
      server.afterCall = null;
      expect((await web.svc.localSpace(spaceId))!.deleted, isFalse);
      expect(await web.svc.keyState(spaceId), SpaceKeyState.ready);
      expect((await web.svc.spaceState(spaceId))!.name, 'Jay dev');

      // The sync that follows the link runs as the new identity.
      await web.svc.refreshAll();
      expect(await web.svc.keyState(spaceId), SpaceKeyState.ready);
    });

    test('requestMissingKeys starts over after every candidate was asked: '
        'own devices and members are asked again at the next refresh '
        '(they were never asked again before)', () async {
      final owner = await client();
      final bob = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      // Bob's key message is lost; his phone and the owner are away.
      net.queue.clear();
      final bobWeb = await client(primary: bob.id);

      expect(await bobWeb.svc.requestMissingKeys(spaceId), 2);
      expect(net.to(bob.id), hasLength(1));
      expect(net.to(owner.id), hasLength(1));
      // Nobody answered. A later event asks the same devices again.
      net.queue.clear();
      expect(await bobWeb.svc.requestMissingKeys(spaceId), 2);
      expect(net.to(bob.id), hasLength(1));
      expect(net.to(owner.id), hasLength(1));

      await deliverAll([owner, bobWeb]);
      expect(await bobWeb.svc.keyState(spaceId), SpaceKeyState.ready);
    });

    test('a forged key for an unlisted epoch stays staged and never becomes '
        'current; the real rotation wins', () async {
      final owner = await client();
      final bob = await client();
      final alice = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await owner.svc.addMember(spaceId, alice.id);
      await deliverAll([bob, alice]);

      final forgedKey = newSpaceKey();
      final forged = SpaceKeyPayload(
        spaceId: spaceId,
        keys: [
          SpaceKeyEntry(
            scopeId: spaceId,
            epoch: 2,
            key: forgedKey,
            commitment: computeSpaceKeyCommitment(
              scopeKey: forgedKey,
              spaceId: spaceId,
              scopeId: spaceId,
              epoch: 2,
            ),
          ),
        ],
      ).encode();
      final staged = await alice.svc.handleKeyMessage(
        senderIdentityId: bob.id,
        body: forged,
      );
      expect(staged.staged, 1);
      expect(await alice.svc.keys.verified(spaceId, 2), isNull);
      expect((await alice.svc.keys.current(spaceId))!.epoch, 1);

      // A wrong key for the LISTED epoch is dropped outright.
      final wrong = newSpaceKey();
      final forgedListed = SpaceKeyPayload(
        spaceId: spaceId,
        keys: [
          SpaceKeyEntry(
            scopeId: spaceId,
            epoch: 1,
            key: wrong,
            commitment: computeSpaceKeyCommitment(
              scopeKey: wrong,
              spaceId: spaceId,
              scopeId: spaceId,
              epoch: 1,
            ),
          ),
        ],
      ).encode();
      expect(
        (await alice.svc.handleKeyMessage(
          senderIdentityId: bob.id,
          body: forgedListed,
        )).dropped,
        1,
      );

      // The staged forgery never answers a request.
      final asker = await client(primary: alice.id);
      final sent = await alice.svc.handleKeyRequest(
        senderDeviceId: asker.id,
        senderIdentityId: alice.id,
        body: SpaceKeyRequestPayload(
          spaceId: spaceId,
          want: [SpaceKeyWant(scopeId: spaceId, epoch: 2)],
        ).encode(),
      );
      expect(sent, 0);

      // The real rotation: alice promotes the real key, the forgery goes.
      await owner.svc.rotateKey(spaceId);
      await alice.deliver();
      final current = (await alice.svc.keys.current(spaceId))!;
      expect(current.epoch, 2);
      expect(current.key, isNot(forgedKey));
      final rows = await alice.keyStore.keysOf(spaceId);
      expect(rows.where((r) => r.status == SpaceKeyStatus.staged), isEmpty);
    });

    // 1.6.0, V2c: a linked device created the space while the others were
    // off and was unlinked before they came back. Its queued key is the
    // only copy; who the sender is TODAY must not decide.
    test('a key of the listed epoch proves itself: it is promoted from a '
        'sender that is no member (any more); nothing else is taken from '
        'such a sender', () async {
      final owner = await client();
      final alice = await client();
      final outsider = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, alice.id);
      // Alice never got the owner's message.
      net.queue.clear();
      expect(await alice.svc.keys.verified(spaceId, 1), isNull);
      final real = (await owner.svc.keys.current(spaceId))!;

      String body(int epoch, List<int> key, {List<int>? commitment}) =>
          SpaceKeyPayload(
            spaceId: spaceId,
            keys: [
              SpaceKeyEntry(
                scopeId: spaceId,
                epoch: epoch,
                key: Uint8List.fromList(key),
                commitment:
                    (commitment == null
                        ? null
                        : Uint8List.fromList(commitment)) ??
                    computeSpaceKeyCommitment(
                      scopeKey: key,
                      spaceId: spaceId,
                      scopeId: spaceId,
                      epoch: epoch,
                    ),
              ),
            ],
          ).encode();

      // A wrong key for the listed epoch: dropped, from anybody.
      final wrong = newSpaceKey();
      expect(
        (await alice.svc.handleKeyMessage(
          senderIdentityId: outsider.id,
          body: body(1, wrong),
        )).dropped,
        1,
      );
      // A future epoch is NOT self-proving: never staged from a non-member.
      final future = await alice.svc.handleKeyMessage(
        senderIdentityId: outsider.id,
        body: body(2, newSpaceKey()),
      );
      expect(future.staged, 0);
      expect(future.dropped, 1);
      expect(await alice.keyStore.keysOf(spaceId), isEmpty);

      // The real key of the listed epoch: promoted, whoever carried it.
      final outcome = await alice.svc.handleKeyMessage(
        senderIdentityId: outsider.id,
        body: body(1, real.key, commitment: real.commitment),
      );
      expect(outcome.promoted, 1);
      expect(await alice.svc.keys.verified(spaceId, 1), isNotNull);
      expect(await alice.svc.keyState(spaceId), SpaceKeyState.ready);
    });

    test(
      'a private channel key from a sender that is no member: promoted '
      'for a member of the channel, dropped for a device that is not',
      () async {
        final owner = await client();
        final alice = await client();
        final carol = await client();
        final outsider = await client();
        final spaceId = await createSpace(owner);
        await owner.svc.addMember(spaceId, alice.id);
        await owner.svc.addMember(spaceId, carol.id);
        await deliverAll([alice, carol]);
        final groupId = await owner.svc.createChannel(
          spaceId,
          name: 'ops',
          visibility: 'private',
          memberIds: [alice.id],
        );
        net.queue.clear();
        final real = (await owner.svc.keys.current(groupId))!;
        final message = SpaceKeyPayload(
          spaceId: spaceId,
          keys: [
            SpaceKeyEntry(
              scopeId: groupId,
              epoch: real.epoch,
              key: real.key,
              commitment: real.commitment,
            ),
          ],
        ).encode();

        expect(
          (await carol.svc.handleKeyMessage(
            senderIdentityId: outsider.id,
            body: message,
          )).dropped,
          1,
        );
        expect(await carol.svc.keys.verified(groupId, real.epoch), isNull);
        expect(
          (await alice.svc.handleKeyMessage(
            senderIdentityId: outsider.id,
            body: message,
          )).promoted,
          1,
        );
        expect(await alice.svc.keys.verified(groupId, real.epoch), isNotNull);
      },
    );

    test('an own-device copy that arrives after the identity was removed is '
        'dropped', () async {
      final owner = await client();
      final spaceId = await createSpace(owner);
      final link = await owner.svc.createInvite(spaceId);
      final alice = await client();
      final aliceTablet = await client(primary: alice.id);
      await alice.svc.joinByLink(link.toUri());
      expect(net.to(aliceTablet.id), hasLength(1));

      owner.build(autoRotate: false);
      await owner.svc.removeMember(spaceId, alice.id);
      final outcome = (await aliceTablet.deliver()).single;
      expect(outcome.promoted + outcome.staged, 0);
      expect(await aliceTablet.keyStore.keysOf(spaceId), isEmpty);
    });

    test('a member without the key asks; a member and an own device answer; '
        'strangers and floods get nothing', () async {
      final owner = await client();
      final carol = await client();
      final bob = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, carol.id);
      await carol.deliver();
      await owner.svc.addMember(spaceId, bob.id);
      net.queue.clear(); // bob's key message is lost

      // The refresh sees the missing key and asks: owner first, then carol.
      await bob.svc.refresh(spaceId);
      expect(await bob.svc.keyState(spaceId), SpaceKeyState.listed);
      expect([for (final m in net.queue) m.to], [owner.id, carol.id]);
      // The owner is offline; carol answers.
      await carol.deliver();
      await bob.deliver();
      expect(await bob.svc.keyState(spaceId), SpaceKeyState.ready);
      expect((await bob.svc.channels(spaceId)).single.name, 'general');

      // An own device answers too.
      final bobLaptop = await client(primary: bob.id);
      net.queue.clear();
      await bobLaptop.svc.refresh(spaceId);
      expect(net.queue.first.to, bob.id, reason: 'own device asked first');
      net.queue.removeWhere((m) => m.to != bob.id);
      await bob.deliver();
      await bobLaptop.deliver();
      expect(await bobLaptop.svc.keyState(spaceId), SpaceKeyState.ready);

      // A stranger gets nothing; a flood is cut at 10 per hour.
      final stranger = await client();
      final body = SpaceKeyRequestPayload(
        spaceId: spaceId,
        want: [SpaceKeyWant(scopeId: spaceId, epoch: 1)],
      ).encode();
      expect(
        await carol.svc.handleKeyRequest(
          senderDeviceId: stranger.id,
          senderIdentityId: stranger.id,
          body: body,
        ),
        0,
      );
      var answered = 0;
      for (var i = 0; i < 12; i++) {
        answered += await carol.svc.handleKeyRequest(
          senderDeviceId: owner.id,
          senderIdentityId: owner.id,
          body: body,
        );
      }
      expect(answered, 10);
    });

    test('a key-request answer is the key of the roster that was checked: '
        'an epoch or commitment the fetched space does not list is never '
        'sent, whatever the local store holds by then (review 8)', () async {
      final owner = await client();
      final bob = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await bob.deliver();
      Future<int> ask(int epoch) => owner.svc.handleKeyRequest(
        senderDeviceId: bob.id,
        senderIdentityId: bob.id,
        body: SpaceKeyRequestPayload(
          spaceId: spaceId,
          want: [SpaceKeyWant(scopeId: spaceId, epoch: epoch)],
        ).encode(),
      );
      expect(await ask(1), 1, reason: 'the listed key, to a listed member');

      // The race, in the order it loses: the roster the handler fetches
      // still lists bob and epoch 1, while the local store already holds
      // the replacement key as current (the rotation that locks bob out
      // was promoted between the GET and the lookup).
      final current = (await owner.svc.keys.current(spaceId))!;
      await owner.svc.keys.store.put(
        StoredSpaceKey(
          scopeId: spaceId,
          epoch: 2,
          key: Uint8List.fromList(List.filled(32, 7)),
          commitment: Uint8List.fromList(List.filled(32, 9)),
          status: SpaceKeyStatus.current,
          receivedAt: DateTime.now(),
        ),
      );
      net.queue.clear();
      expect(await ask(2), 0);
      expect(net.to(bob.id), isEmpty);

      // A second row of the listed epoch with another commitment than
      // the server lists: only the listed key is sent.
      await owner.svc.keys.store.put(
        StoredSpaceKey(
          scopeId: spaceId,
          epoch: 1,
          key: Uint8List.fromList(List.filled(32, 7)),
          commitment: Uint8List.fromList(List.filled(32, 9)),
          status: SpaceKeyStatus.current,
          receivedAt: DateTime.now(),
        ),
      );
      expect(await ask(1), 1);
      expect(
        [for (final e in bob.queuedKeys()) e.commitment],
        [current.commitment],
      );
    });

    test('a rotation ends with the tracked pass for own devices: a device '
        'the distribution skipped is reported for a retry and served by '
        'it, a device that got the key gets it once (review 8)', () async {
      final owner = await client();
      final bob = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await owner.svc.addMember(spaceId, carol.id);
      final pad = await client(primary: owner.id);
      // Linked a moment ago: registered, capability not published yet.
      final web = await client(primary: owner.id, capable: false);
      await owner.svc.refreshAll();
      expect(owner.svc.ownShareIncomplete, isTrue, reason: 'web unserved');
      expect(pad.queuedKeys().map((e) => e.epoch), [1]);

      net.queue.clear();
      var unserved = 0;
      owner.svc.onOwnDevicesUnserved = () => unserved++;
      await owner.svc.removeMember(spaceId, carol.id);
      expect(server.spaces[spaceId]!.keyEpoch, 2);
      expect(
        [for (final e in pad.queuedKeys()) (e.scopeId, e.epoch)],
        [(spaceId, 2)],
        reason: 'sent by the distribution, not again by the pass',
      );
      expect(web.queuedKeys(), isEmpty);
      expect(unserved, 1, reason: 'the retry owner is told');

      // The web publishes; the retry is an ordinary pass.
      server.devices[web.id]!.capabilities = const [capabilitySpaces];
      net.queue.clear();
      await owner.svc.shareKeysWithOwnDevices();
      expect(owner.svc.ownShareIncomplete, isFalse);
      expect({
        for (final e in web.queuedKeys()) (e.scopeId, e.epoch),
      }, contains((spaceId, 2)));
      expect(net.to(pad.id), isEmpty);
    });

    test('a rotation whose last refetch fails after the commit still runs '
        'the tracked pass: the outbox entry is gone, so nothing else would '
        'retry the own device that was skipped (review 9)', () async {
      final owner = await client();
      final bob = await client();
      final carol = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await owner.svc.addMember(spaceId, carol.id);
      final web = await client(primary: owner.id, capable: false);
      await owner.svc.refreshAll();

      // The connection drops between the commit and the refetch.
      owner.build(
        onStep: (s) {
          if (s == 'rotate:f') server.offline.add(owner.id);
        },
      );
      var unserved = 0;
      owner.svc.onOwnDevicesUnserved = () => unserved++;
      await expectLater(
        owner.svc.removeMember(spaceId, carol.id),
        throwsA(isA<SpaceApiException>()),
      );
      expect(server.spaces[spaceId]!.keyEpoch, 2, reason: 'committed');
      expect(
        await owner.device.db.select(owner.device.db.spaceOutbox).get(),
        isEmpty,
      );
      expect(unserved, 1, reason: 'the retry owner is told');

      // Back online, the web has published: the retry serves it.
      server.offline.clear();
      server.devices[web.id]!.capabilities = const [capabilitySpaces];
      net.queue.clear();
      await owner.svc.shareKeysWithOwnDevices();
      expect({
        for (final e in web.queuedKeys()) (e.scopeId, e.epoch),
      }, contains((spaceId, 2)));
    });
  });

  group('blobs (AC-A5)', () {
    Future<(TestClient, TestClient, String)> twoMembers() async {
      final owner = await client();
      final bob = await client();
      final spaceId = await createSpace(owner);
      await owner.svc.addMember(spaceId, bob.id);
      await bob.deliver();
      return (owner, bob, spaceId);
    }

    Future<void> expectRefused(
      TestClient bob,
      String spaceId,
      void Function(FakeBlob blob) tamper,
      SpaceBlobError error,
    ) async {
      final original = server.spaces[spaceId]!.blobs['$spaceId/state']!;
      final copy = FakeBlob(
        original.version + 1,
        original.keyKind,
        original.keyEpoch,
        original.updatedBy,
        original.authorRole,
        Uint8List.fromList(original.ciphertext),
      );
      tamper(copy);
      server.spaces[spaceId]!.blobs['$spaceId/state'] = copy;
      await bob.svc.refresh(spaceId);
      expect(bob.svc.blobErrors['$spaceId/state'], error);
      expect((await bob.svc.spaceState(spaceId))!.name, 'Jay dev');
      server.spaces[spaceId]!.blobs['$spaceId/state'] = original;
    }

    test('changed byte, wrong slot, wrong key kind, bad signature and a '
        'role that may not write are refused; the old state stays', () async {
      final (owner, bob, spaceId) = await twoMembers();
      final channelId = server.spaces[spaceId]!.defaultChannelId;
      await expectRefused(
        bob,
        spaceId,
        (b) => b.ciphertext[40] ^= 1,
        SpaceBlobError.decrypt,
      );
      await expectRefused(
        bob,
        spaceId,
        (b) => b.ciphertext =
            server.spaces[spaceId]!.blobs['$channelId/state']!.ciphertext,
        SpaceBlobError.decrypt,
      );
      await expectRefused(
        bob,
        spaceId,
        (b) => b.keyKind = SpaceKeyKind.open,
        SpaceBlobError.badSlot,
      );
      // A correctly sealed blob with a role that may not write the state.
      final key = (await owner.svc.keys.current(spaceId))!;
      final reseal = await sealSpaceBlob(
        scopeKey: key.key,
        aad: SpaceBlobAad(
          spaceId: spaceId,
          scopeId: spaceId,
          kind: 'state',
          keyKind: 's',
          keyEpoch: 1,
          version: 2,
        ),
        content: const SpaceState(name: 'Hijacked').toJson(),
        authorDeviceId: owner.id,
        signingKey: await owner.device.keys.getSigningKeyPair(),
      );
      await expectRefused(bob, spaceId, (b) {
        b
          ..ciphertext = reseal
          ..authorRole = 'member';
      }, SpaceBlobError.roleNotAllowed);
      // Signed by a key that is not the author's.
      final forger = await client();
      final forged = await sealSpaceBlob(
        scopeKey: key.key,
        aad: SpaceBlobAad(
          spaceId: spaceId,
          scopeId: spaceId,
          kind: 'state',
          keyKind: 's',
          keyEpoch: 1,
          version: 2,
        ),
        content: const SpaceState(name: 'Hijacked').toJson(),
        authorDeviceId: owner.id,
        signingKey: await forger.device.keys.getSigningKeyPair(),
      );
      await expectRefused(
        bob,
        spaceId,
        (b) => b.ciphertext = forged,
        SpaceBlobError.badSignature,
      );
    });

    test('a replayed lower version is refused (rollback)', () async {
      final (owner, bob, spaceId) = await twoMembers();
      final v1 = server.spaces[spaceId]!.blobs['$spaceId/state']!;
      await owner.svc.setState(
        spaceId,
        (s) => SpaceState(name: 'Renamed', order: s.order),
      );
      await bob.svc.refresh(spaceId);
      expect((await bob.svc.spaceState(spaceId))!.name, 'Renamed');
      final outcome = await bob.svc.opener.open(
        spaceId: spaceId,
        scopeId: spaceId,
        kind: 'state',
        blob: v1.dto(),
        settings: (await bob.server.api(bob.id).getSpace(spaceId)).settings,
        storedVersion: 2,
      );
      expect(outcome.error, SpaceBlobError.rollback);
    });

    test('two admins editing at once: version_conflict is retried with the '
        'edit re-applied to the newer state', () async {
      final (owner, bob, spaceId) = await twoMembers();
      server.spaces[spaceId]!.members[bob.id] = 'admin';
      await bob.svc.refresh(spaceId);
      await owner.svc.setState(
        spaceId,
        (s) => SpaceState(name: 'Owner name', order: s.order),
      );
      // Bob still holds version 1.
      final result = await bob.svc.setState(
        spaceId,
        (s) => SpaceState(
          name: s.name,
          description: 'Bob description',
          order: s.order,
        ),
      );
      expect(result.name, 'Owner name');
      expect(result.description, 'Bob description');
      expect(server.spaces[spaceId]!.blobs['$spaceId/state']!.version, 3);
    });
  });

  test('refreshAll marks a space this identity left as removed and keeps '
      'the channel read only', () async {
    final owner = await client();
    final bob = await client();
    final spaceId = await createSpace(owner);
    await owner.svc.addMember(spaceId, bob.id);
    await bob.deliver();
    owner.build(autoRotate: false);
    await owner.svc.removeMember(spaceId, bob.id);
    await bob.svc.refreshAll();
    expect(await bob.svc.keyState(spaceId), SpaceKeyState.removed);
    expect(await bob.keyStore.keysOf(spaceId), isEmpty);
    final channel = (await bob.svc.channels(spaceId)).single;
    expect(channel.name, 'general');
    expect(channel.archived, isTrue);
  });

  test('refreshAll goes on after one space fails: later spaces are '
      'reconciled and the outbox resumes', () async {
    final owner = await client();
    final bob = await client();
    final first = await createSpace(owner, name: 'First');
    final second = await createSpace(owner, name: 'Second');
    for (final id in [first, second]) {
      await owner.svc.addMember(id, bob.id);
    }
    await deliverAll([bob]);
    await bob.svc.refreshAll();
    final late = await owner.svc.createChannel(second, name: 'late');

    // The detail fetch of ONE space fails (whichever is listed first).
    var detailFetches = 0;
    server.beforeCall = (device, method) {
      if (device != bob.id || method != 'getSpace') return;
      detailFetches++;
      if (detailFetches == 1) throw const SpaceApiException(500, 'boom');
    };
    await expectLater(bob.svc.refreshAll(), throwsA(isA<SpaceApiException>()));
    server.beforeCall = null;
    expect(detailFetches, greaterThan(1), reason: 'the pass went on');
    // The other space was reconciled in the same pass. The failing one is
    // the first listed; `late` shows when `second` was not that one.
    final listedFirst = (await server.api(bob.id).listSpaces()).first.spaceId;
    if (listedFirst != second) {
      expect(
        (await bob.svc.channels(second)).map((c) => c.groupId),
        contains(late),
      );
    } else {
      expect((await bob.svc.channels(first)), isNotEmpty);
    }
  });

  test('the outbox payload never carries a key', () async {
    final owner = await client();
    final bob = await client();
    final spaceId = await createSpace(owner);
    await owner.svc.addMember(spaceId, bob.id);
    owner.build(
      onStep: (s) {
        if (s == 'rotate:c') throw StateError('stop');
      },
    );
    await expectLater(
      owner.svc.removeMember(spaceId, bob.id),
      throwsStateError,
    );
    final pending = (await owner.keyStore.keysOf(
      spaceId,
    )).firstWhere((k) => k.status == SpaceKeyStatus.pending);
    final rows = await owner.device.db
        .select(owner.device.db.spaceOutbox)
        .get();
    expect(rows.single.payload, isNot(contains(base64Encode(pending.key))));
    expect(jsonDecode(rows.single.payload), containsPair('epoch', 2));
  });
}
