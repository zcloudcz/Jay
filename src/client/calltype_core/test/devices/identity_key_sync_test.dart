// The identity signing key on every own device (spec
// 2026-12-17-any-device-management C2): who is sent the key, when nothing
// is sent, and what a companion accepts.
//
// C2 is OFF in 1.5.0 (identityKeyCopyEnabled, owner decision 2026-12-18).
// The tests of the kept code switch it on per key (`copyEnabled: true`);
// the group at the end pins what the shipped default does.

import 'dart:convert';

import 'package:calltype_core/devices/identity_key_sync.dart';
import 'package:calltype_core/network/signalr_client.dart'
    show NotOwnDevice, OwnDeviceRelayUnsupported;
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_protocol/messaging/identity_key.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show StringExpressionOperators;
import 'package:test/test.dart';

import '../helpers/test_device.dart';
import '../spaces/support/fake_space_server.dart';

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';
const desktopId = 'a0000000-0000-4000-8000-000000000003';
const oldWebId = 'a0000000-0000-4000-8000-000000000004';
const strangerId = 'b0000000-0000-4000-8000-000000000001';

class _Sent {
  _Sent(this.from, this.to, this.toIdentity, this.type, this.body);
  final String from;
  final String to;
  final String toIdentity;
  final String type;
  final String body;
}

class _Sender implements SpaceControlSender {
  _Sender(this.from, this.log);
  final String from;
  final List<_Sent> log;
  Object? error;

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) async {
    if (error != null) throw error!;
    log.add(_Sent(from, deviceId, toIdentity, type, body));
  }
}

class _Node {
  _Node(this.device, this.identity, this.sync, this.sender);
  final TestDevice device;
  final String identity;
  final IdentityKeySync sync;
  final _Sender sender;
  String get id => device.id;
}

void main() {
  late FakeSpaceServer server;
  late List<_Sent> log;

  /// The verified own list as a fresh refresh returns it, and the stored
  /// snapshot; tests change them separately.
  late List<String> verified;
  late List<String> stored;
  Object? refreshError;
  late DateTime clock;

  setUp(() {
    server = FakeSpaceServer();
    log = [];
    verified = [phoneId, webId, desktopId, oldWebId];
    stored = [phoneId, webId, desktopId, oldWebId];
    refreshError = null;
    clock = DateTime.utc(2026, 12, 17, 12);
  });

  Future<_Node> node(
    String id, {
    String identity = phoneId,
    bool capable = true,
    TestDevice? primary,
    bool Function(String identityId)? linkExpectedFrom,
    bool? copyEnabled = true,
    String Function()? identityNow,
    Future<T> Function<T>(Future<T> Function() action)? exclusive,
  }) async {
    final device = await TestDevice.create(id);
    server.devices[id] = FakeDevice(
      id: id,
      identity: identity,
      bundle: await device.keyBundle(includeOneTime: false),
    )..capabilities = capable ? const [capabilityIdentityKey] : const [];
    if (primary != null) {
      // What linking leaves on a companion: the primary's pinned identity.
      final bundle = await primary.keys.getSignedIdentityBundle();
      await DriftProtocolStore(device.db).pinIdentity(
        primary.id,
        '${bundle['identityKey']}|${bundle['signingKey']}',
      );
    }
    final sender = _Sender(id, log);
    IdentitySigningKey key() {
      final identities = DriftProtocolStore(device.db);
      // Null: the constructor default, which is what the app uses.
      return copyEnabled == null
          ? IdentitySigningKey(
              keys: device.keys,
              identities: identities,
              selfDeviceId: id,
              selfIdentityId: () => identity,
            )
          : IdentitySigningKey(
              keys: device.keys,
              identities: identities,
              selfDeviceId: id,
              selfIdentityId: identityNow ?? () => identity,
              copyEnabled: copyEnabled,
            );
    }

    final sync = IdentityKeySync(
      db: device.db,
      key: key(),
      sender: sender,
      capabilities: CapabilityDirectory(api: server.api(id)),
      selfDeviceId: id,
      selfIdentityId: identityNow ?? () => identity,
      exclusive: exclusive,
      verifiedOwnDevices: () async {
        if (refreshError != null) throw refreshError!;
        return verified;
      },
      devicesOf: (_) async => stored,
      linkExpectedFrom: linkExpectedFrom,
      now: () => clock,
    );
    addTearDown(device.close);
    return _Node(device, identity, sync, sender);
  }

  // Review 13 of 1.5.0: the key can be decrypted before this device has
  // applied the list that links it.
  test('a key from the identity this device consented to join is KEPT '
      '(throws) while the link is not applied yet; given up, it is dropped; '
      'a stranger is dropped either way', () async {
    final phone = await node(phoneId);
    var pending = true;
    // Still standalone: its identity is itself.
    final web = await node(
      webId,
      identity: webId,
      linkExpectedFrom: (id) => pending && id == phoneId,
    );
    final good = IdentityKeyPayload(
      identityId: phoneId,
      seed: await phone.device.keys.exportSigningSeed(),
    ).encode();

    await expectLater(
      web.sync.handleMessage(
        senderIdentityId: phoneId.toUpperCase(),
        body: good,
      ),
      throwsStateError,
    );
    expect(
      await web.sync.handleMessage(senderIdentityId: strangerId, body: good),
      IdentityKeyOutcome.dropped,
    );
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    pending = false;
    expect(
      await web.sync.handleMessage(senderIdentityId: phoneId, body: good),
      IdentityKeyOutcome.dropped,
    );
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
  });

  // Review 15 of 1.5.0: the key waited in the server's queue while the
  // companion that sent it was removed. The inbox then resolves the sender
  // to its own id, "another identity".
  test('the pinned key is stored although its sender is no longer in our '
      'identity when it arrives; a wrong key from it is dropped', () async {
    final phone = await node(phoneId);
    final web = await node(webId, primary: phone.device);
    expect(
      await web.sync.handleMessage(
        senderIdentityId: strangerId,
        body: IdentityKeyPayload(
          identityId: phoneId,
          seed: List<int>.filled(32, 7),
        ).encode(),
      ),
      IdentityKeyOutcome.dropped,
    );
    expect(await web.sync.key.canSign, isFalse);
    expect(
      await web.sync.handleMessage(
        senderIdentityId: strangerId,
        body: IdentityKeyPayload(
          identityId: phoneId,
          seed: await phone.device.keys.exportSigningSeed(),
        ).encode(),
      ),
      IdentityKeyOutcome.stored,
    );
    expect(await web.sync.key.canSign, isTrue);
  });

  Future<List<String>> markers(_Node n) async => [
    for (final r in await (n.device.db.select(n.device.db.backupState)).get())
      if (r.key.startsWith(identityKeyServedPrefix))
        r.key.substring(identityKeyServedPrefix.length),
  ]..sort();

  Future<List<int>> publicOf(SimpleKeyPair pair) async =>
      (await pair.extractPublicKey()).bytes;

  test('the primary sends the key once to every capable own device, never '
      'to an old app, and again only when forced', () async {
    final phone = await node(phoneId);
    await node(webId, primary: phone.device);
    await node(desktopId, primary: phone.device);
    await node(oldWebId, capable: false, primary: phone.device);

    expect(await phone.sync.shareWithOwnDevices(), 2);
    expect(log.map((s) => s.to).toSet(), {webId, desktopId});
    expect(log.every((s) => s.type == identityKeyType), isTrue);
    expect(log.every((s) => s.toIdentity == phoneId), isTrue);
    expect(await markers(phone), [webId, desktopId]);
    final payload = IdentityKeyPayload.decode(log.first.body)!;
    expect(payload.identityId, phoneId);
    expect(payload.seed, await phone.device.keys.exportSigningSeed());

    // Served devices are skipped; the old app is asked again each pass
    // (it may have been updated) but gets nothing while it lacks `idkey1`.
    expect(await phone.sync.shareWithOwnDevices(), 0);
    expect(log, hasLength(2));
    // A device wiped and linked again under the same id: forced.
    expect(await phone.sync.shareWithOwnDevices(force: true), 2);
    expect(log, hasLength(4));
  });

  // Review 4 of 1.6.0: a holder's pushes are bounded, and a device that
  // publishes `idkey1` later (its app was updated after the phone's)
  // notifies nobody by that.
  test('a companion without the key asks every capable own device, the '
      'primary included, at most once an hour, and not at all once it '
      'holds the key', () async {
    final phone = await node(phoneId);
    final web = await node(webId, primary: phone.device);
    await node(desktopId, primary: phone.device);
    await node(oldWebId, capable: false, primary: phone.device);

    expect(await phone.sync.requestFromOwnDevices(), 0, reason: 'the origin');
    expect(await web.sync.requestFromOwnDevices(), 2);
    expect(log.map((s) => s.to).toSet(), {phoneId, desktopId});
    expect(log.every((s) => s.type == identityKeyRequestType), isTrue);
    expect(log.every((s) => s.toIdentity == phoneId), isTrue);
    expect(IdentityKeyRequest.decode(log.first.body)?.identityId, phoneId);

    expect(await web.sync.requestFromOwnDevices(), 0);
    clock = clock.add(identityKeyRequestEvery);
    expect(await web.sync.requestFromOwnDevices(), 2);
    expect(log, hasLength(4));

    // With the key: nobody is asked, however long ago the last request.
    await web.device.keys.storeSyncedIdentitySigningSeed(
      await phone.device.keys.exportSigningSeed(),
    );
    clock = clock.add(identityKeyRequestEvery);
    expect(await web.sync.requestFromOwnDevices(), 0);
    expect(log, hasLength(4));
  });

  test('a request that reached nobody is not recorded, and one whose list '
      'could not be confirmed throws: the next sync asks again', () async {
    final phone = await node(phoneId);
    final web = await node(webId, primary: phone.device);
    // The phone still runs an app without the key.
    server.devices[phoneId]!.capabilities = const [];
    verified = stored = [phoneId, webId];
    expect(await web.sync.requestFromOwnDevices(), 0);
    refreshError = StateError('offline');
    await expectLater(web.sync.requestFromOwnDevices(), throwsStateError);
    refreshError = null;
    // A device the fresh list no longer names asks nobody.
    server.devices[phoneId]!.capabilities = const [capabilityIdentityKey];
    verified = [phoneId];
    expect(await web.sync.requestFromOwnDevices(), 0);
    verified = [phoneId, webId];
    expect(await web.sync.requestFromOwnDevices(), 1);
    expect(log.single.to, phoneId);
  });

  test('a holder answers a request of its own identity with an ordinary '
      'pass: a marker older than the grace is forgotten, a fresh one '
      'holds, and nobody else can ask', () async {
    final phone = await node(phoneId);
    final web = await node(webId, primary: phone.device);
    await node(strangerId, identity: strangerId);
    verified = stored = [phoneId, webId];
    final body = IdentityKeyRequest(phoneId).encode();
    Future<bool> ask(
      _Node holder, {
      String from = webId,
      String identity = phoneId,
      String? text,
    }) => holder.sync.handleRequest(
      senderDeviceId: from,
      senderIdentityId: identity,
      body: text ?? body,
    );

    // Never served (the pushes gave up while the web had no `idkey1`).
    expect(await ask(phone), isTrue);
    expect(await phone.sync.shareWithOwnDevices(), 1);
    // The copy is on its way: a request right after it sends nothing.
    expect(await ask(phone), isFalse);
    expect(await phone.sync.shareWithOwnDevices(), 0);
    // Later the device still says it has none (the copy was lost).
    clock = clock.add(identityKeyRequestGrace);
    expect(await ask(phone), isTrue);
    expect(await markers(phone), isEmpty);
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(log.where((s) => s.type == identityKeyType), hasLength(2));

    clock = clock.add(identityKeyRequestGrace);
    // Another identity, a body for another identity, garbage, itself.
    expect(await ask(phone, from: strangerId, identity: strangerId), isFalse);
    expect(
      await ask(phone, text: IdentityKeyRequest(strangerId).encode()),
      isFalse,
    );
    expect(await ask(phone, text: 'x'), isFalse);
    expect(await ask(phone, from: phoneId), isFalse);
    expect(await markers(phone), [webId], reason: 'nothing was forgotten');
    // A device without the key has nothing to answer with.
    expect(await ask(web, from: desktopId), isFalse);
  });

  test('a served marker expires with the server queue: a device that was '
      'away longer than a queued copy lives is sent the key again', () async {
    final phone = await node(phoneId);
    await node(webId, primary: phone.device);
    verified = stored = [phoneId, webId];

    expect(await phone.sync.shareWithOwnDevices(), 1);
    // The hub accepted it, the web never collected it. Inside the queue
    // TTL the copy may still be waiting: nothing is sent twice.
    clock = clock.add(identityKeyServedTtl - const Duration(minutes: 1));
    expect(await phone.sync.shareWithOwnDevices(), 0);
    // Past it the server has dropped the copy; the next ordinary pass
    // (no force, no new link) serves the device again.
    clock = clock.add(const Duration(minutes: 2));
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(log.map((s) => s.to), [webId, webId]);
    expect(await phone.sync.shareWithOwnDevices(), 0);

    // A marker without a time (written before markers were dated) and a
    // marker from the future (clock set back) are not trusted either.
    final db = phone.device.db;
    for (final value in [
      (await (db.select(db.backupState)
                ..where((r) => r.key.equals('$identityKeyServedPrefix$webId')))
              .getSingle())
          .value
          .split('|')
          .first,
      '${base64Encode(await publicOf(await phone.device.keys.getSigningKeyPair()))}'
          '|${clock.add(const Duration(days: 1)).millisecondsSinceEpoch}',
    ]) {
      await db
          .into(db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: '$identityKeyServedPrefix$webId',
              value: value,
            ),
          );
      expect(await phone.sync.shareWithOwnDevices(), 1);
    }
  });

  test('a companion stores the key only when it is the pinned key of its '
      'primary, then signs as the identity and serves the next device '
      'itself (never the primary)', () async {
    final phone = await node(phoneId);
    final web = await node(webId, primary: phone.device);
    await node(desktopId, primary: phone.device);
    verified = stored = [phoneId, webId, desktopId];
    final phoneKey = await publicOf(
      await phone.device.keys.getSigningKeyPair(),
    );

    // Nothing yet: the web cannot sign and has nothing to hand on.
    expect(await web.sync.key.canSign, isFalse);
    expect(await web.sync.shareWithOwnDevices(), 0);
    expect(await web.sync.key.publicKey(), phoneKey, reason: 'the pin');

    final events = <void>[];
    web.sync.changes.listen(events.add);
    final good = IdentityKeyPayload(
      identityId: phoneId,
      seed: await phone.device.keys.exportSigningSeed(),
    ).encode();

    // Not for our identity; not the pinned key (whoever sends it);
    // garbage: all acknowledged and dropped.
    expect(
      await web.sync.handleMessage(
        senderIdentityId: strangerId,
        body: IdentityKeyPayload(
          identityId: phoneId,
          seed: List<int>.filled(32, 9),
        ).encode(),
      ),
      IdentityKeyOutcome.dropped,
    );
    expect(
      await web.sync.handleMessage(
        senderIdentityId: phoneId,
        body: IdentityKeyPayload(
          identityId: strangerId,
          seed: await phone.device.keys.exportSigningSeed(),
        ).encode(),
      ),
      IdentityKeyOutcome.dropped,
    );
    expect(
      await web.sync.handleMessage(
        senderIdentityId: phoneId,
        body: IdentityKeyPayload(
          identityId: phoneId,
          seed: List<int>.filled(32, 7),
        ).encode(),
      ),
      IdentityKeyOutcome.dropped,
    );
    expect(
      await web.sync.handleMessage(senderIdentityId: phoneId, body: '{}'),
      IdentityKeyOutcome.dropped,
    );
    expect(await web.sync.key.canSign, isFalse);
    expect(events, isEmpty);

    expect(
      await web.sync.handleMessage(senderIdentityId: phoneId, body: good),
      IdentityKeyOutcome.stored,
    );
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(1));
    final pair = (await web.sync.key.keyPair())!;
    expect(await publicOf(pair), phoneKey);
    // What a bot does with a delegation: verify against the owner key.
    final signature = await Ed25519().sign(utf8.encode('grant'), keyPair: pair);
    expect(
      await Ed25519().verify(
        utf8.encode('grant'),
        signature: Signature(
          signature.bytes,
          publicKey: SimplePublicKey(phoneKey, type: KeyPairType.ed25519),
        ),
      ),
      isTrue,
    );

    // The web is a holder now: it serves the desktop, not the phone.
    log.clear();
    expect(await web.sync.shareWithOwnDevices(), 1);
    expect(log.single.to, desktopId);
    expect(log.single.from, webId);

    // The primary never takes a key from anybody.
    expect(
      await phone.sync.handleMessage(senderIdentityId: phoneId, body: good),
      IdentityKeyOutcome.dropped,
    );
    expect(await phone.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
  });

  // Review 1 of 1.6.0: acceptance ran next to the wipe, not in its queue.
  test('a key that arrives while this device is being unlinked is not '
      'stored after the wipe: acceptance waits in the queue of the wipe '
      'and reads the identity again', () async {
    final phone = await node(phoneId);
    var identity = phoneId;
    var tail = Future<void>.value();
    Future<T> queue<T>(Future<T> Function() action) {
      final run = tail.then((_) => action());
      tail = run.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      return run;
    }

    final web = await node(
      webId,
      primary: phone.device,
      identityNow: () => identity,
      exclusive: queue,
    );
    final body = IdentityKeyPayload(
      identityId: phoneId,
      seed: await phone.device.keys.exportSigningSeed(),
    ).encode();

    // The wipe is already running when the key is handled.
    final wipe = queue(() async {
      await web.device.keys.clearSyncedIdentitySigningSeed();
      await Future<void>.delayed(Duration.zero);
      identity = webId;
    });
    final handled = web.sync.handleMessage(
      senderIdentityId: phoneId,
      body: body,
    );
    await wipe;
    expect(await handled, IdentityKeyOutcome.dropped);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    // Still linked: the same message is stored, inside the queue.
    identity = phoneId;
    expect(
      await web.sync.handleMessage(senderIdentityId: phoneId, body: body),
      IdentityKeyOutcome.stored,
    );
  });

  test('without a pin the message is kept for later (it throws), and a '
      'copy that is not the key of the current identity never signs and is '
      'deleted', () async {
    final phone = await node(phoneId);
    final other = await node(strangerId, identity: strangerId);
    final web = await node(webId); // no pin yet
    final good = IdentityKeyPayload(
      identityId: phoneId,
      seed: await phone.device.keys.exportSigningSeed(),
    ).encode();
    await expectLater(
      web.sync.handleMessage(senderIdentityId: phoneId, body: good),
      throwsStateError,
    );
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

    // A copy left from an earlier link to ANOTHER primary (a wipe that
    // crashed before the secret store was cleared).
    await web.device.keys.storeSyncedIdentitySigningSeed(
      await other.device.keys.exportSigningSeed(),
    );
    expect(await web.sync.key.keyPair(), isNull, reason: 'no pin: no verdict');
    expect(
      await web.device.keys.getSyncedIdentitySigningKeyPair(),
      isNotNull,
      reason: 'kept while nothing can be said',
    );
    final bundle = await phone.device.keys.getSignedIdentityBundle();
    await DriftProtocolStore(
      web.device.db,
    ).pinIdentity(phoneId, '${bundle['identityKey']}|${bundle['signingKey']}');
    expect(await web.sync.key.keyPair(), isNull);
    expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
    expect(await web.sync.shareWithOwnDevices(), 0);
  });

  test('a revoked device gets nothing: not when the fresh list lacks it, '
      'not when only the stored list lost it, not when the hub refuses, and '
      'nothing at all while the list cannot be confirmed', () async {
    final phone = await node(phoneId);
    await node(webId, primary: phone.device);
    await node(desktopId, primary: phone.device);

    // The refresh failed (offline, a list that does not verify).
    refreshError = StateError('offline');
    await expectLater(phone.sync.shareWithOwnDevices(), throwsStateError);
    expect(log, isEmpty);
    refreshError = null;

    // The fresh list lacks the desktop: only the web is served.
    verified = [phoneId, webId];
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(log.single.to, webId);
    expect(await markers(phone), [webId]);

    // The web was revoked while the pass was queued: the fresh list of
    // this pass still names it, the stored list (re-read inside the send
    // queue) no longer does.
    log.clear();
    verified = [phoneId, webId, desktopId];
    stored = [phoneId, desktopId];
    expect(await phone.sync.shareWithOwnDevices(force: true), 1);
    expect(log.single.to, desktopId);
    expect(await markers(phone), [desktopId]);

    // The server's list is ahead of both (NotOwnDevice from the relay):
    // not counted, no marker, so a later re-link starts from scratch.
    log.clear();
    stored = verified;
    phone.sender.error = const NotOwnDevice();
    expect(await phone.sync.shareWithOwnDevices(force: true), 0);
    expect(await markers(phone), isEmpty);

    // A device that left the list loses its marker.
    phone.sender.error = null;
    expect(await phone.sync.shareWithOwnDevices(), 2);
    verified = [phoneId, webId];
    expect(await phone.sync.shareWithOwnDevices(), 0);
    expect(await markers(phone), [webId]);

    // An old server has no checked relay: the key is not sent any other way.
    phone.sender.error = const OwnDeviceRelayUnsupported();
    expect(await phone.sync.shareWithOwnDevices(force: true), 0);
    expect(await markers(phone), isEmpty);
  });

  test('a forced pass forgets the earlier markers before the list refresh: '
      'when that refresh fails, a device that was wiped and linked again '
      'is not left marked served (review 2)', () async {
    final phone = await node(phoneId);
    await node(webId, primary: phone.device);
    verified = [phoneId, webId];
    stored = [phoneId, webId];
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(await markers(phone), [webId]);

    refreshError = StateError('offline');
    await expectLater(
      phone.sync.shareWithOwnDevices(force: true),
      throwsStateError,
    );
    expect(await markers(phone), isEmpty);

    // The next ORDINARY pass serves it again.
    refreshError = null;
    log.clear();
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(log.single.to, webId);
    expect(await markers(phone), [webId]);
  });

  test('a device whose key bundle is gone is not marked served: the next '
      'pass sends the key again', () async {
    final phone = await node(phoneId);
    await node(webId, primary: phone.device);
    verified = stored = [phoneId, webId];

    phone.sender.error = const SpaceControlUndelivered(webId);
    expect(await phone.sync.shareWithOwnDevices(), 0);
    expect(await markers(phone), isEmpty);
    // Review 7: the pass ended without an error, so it has to SAY that a
    // device is still waiting, or the caller's retry never runs.
    expect(phone.sync.incomplete, isTrue);

    phone.sender.error = null;
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(await markers(phone), [webId]);
    expect(phone.sync.incomplete, isFalse);
  });

  test('review 7: a device that has not published the capability yet '
      '(linked a moment ago) leaves the pass incomplete; once it '
      'published, the next pass serves it', () async {
    final phone = await node(phoneId);
    await node(webId, capable: false, primary: phone.device);
    verified = stored = [phoneId, webId];

    expect(await phone.sync.shareWithOwnDevices(), 0);
    expect(log, isEmpty);
    expect(phone.sync.incomplete, isTrue);

    server.devices[webId]!.capabilities = const [capabilityIdentityKey];
    expect(await phone.sync.shareWithOwnDevices(), 1);
    expect(log.single.to, webId);
    expect(phone.sync.incomplete, isFalse);
    // Nothing left to do: complete, and stays so.
    expect(await phone.sync.shareWithOwnDevices(), 0);
    expect(phone.sync.incomplete, isFalse);
  });

  test('a device that becomes a companion during the pass never sends its '
      'OWN private key to the new identity\'s devices', () async {
    // The tablet starts standalone (its own identity, its own key).
    const tabletId = 'c0000000-0000-4000-8000-000000000001';
    final phone = await node(phoneId);
    await node(webId, primary: phone.device);
    final tablet = await TestDevice.create(tabletId);
    addTearDown(tablet.close);
    server.devices[tabletId] = FakeDevice(
      id: tabletId,
      identity: phoneId,
      bundle: await tablet.keyBundle(includeOneTime: false),
    )..capabilities = const [capabilityIdentityKey];
    var identity = tabletId;
    void Function()? onRefresh;
    void Function()? onStoredRead;
    final sender = _Sender(tabletId, log);
    final sync = IdentityKeySync(
      db: tablet.db,
      key: IdentitySigningKey(
        keys: tablet.keys,
        identities: DriftProtocolStore(tablet.db),
        selfDeviceId: tabletId,
        selfIdentityId: () => identity,
        copyEnabled: true,
      ),
      sender: sender,
      capabilities: CapabilityDirectory(api: server.api(tabletId)),
      selfDeviceId: tabletId,
      selfIdentityId: () => identity,
      verifiedOwnDevices: () async {
        onRefresh?.call();
        return identity == tabletId
            ? [tabletId, webId]
            : [phoneId, tabletId, webId];
      },
      devicesOf: (_) async {
        onStoredRead?.call();
        return [phoneId, tabletId, webId];
      },
    );

    // The refresh of this very pass learns the link: afterwards the tablet
    // is a companion of the phone without the identity key.
    onRefresh = () => identity = phoneId;
    expect(await sync.shareWithOwnDevices(), 0);
    expect(log, isEmpty);

    // The link lands later, between the checks and the send: the check
    // inside the send queue sees another identity and stops.
    identity = tabletId;
    onRefresh = null;
    onStoredRead = () => identity = phoneId;
    expect(await sync.shareWithOwnDevices(), 0);
    expect(log, isEmpty);
  });

  group('C2 off, the mode of 1.5.0 (kept code)', () {
    test('the switch is on since 1.6.0', () {
      expect(identityKeyCopyEnabled, isTrue);
    });

    test('the primary sends its seed to nobody, forced or not, and writes '
        'no served marker', () async {
      final phone = await node(phoneId, copyEnabled: false);
      await node(webId, primary: phone.device, copyEnabled: false);
      await node(desktopId, primary: phone.device, copyEnabled: false);

      expect(await phone.sync.shareWithOwnDevices(), 0);
      expect(await phone.sync.shareWithOwnDevices(force: true), 0);
      expect(log, isEmpty);
      expect(phone.sync.incomplete, isFalse);
      final markers = await (phone.device.db.select(
        phone.device.db.backupState,
      )..where((r) => r.key.like('$identityKeyServedPrefix%'))).get();
      expect(markers, isEmpty);
      // The primary itself keeps signing for the identity.
      expect(await phone.sync.key.canSign, isTrue);
    });

    test('a companion drops the pinned key a pre-release build sends it, '
        'also while a link is pending, and cannot sign', () async {
      final phone = await node(phoneId);
      final web = await node(
        webId,
        primary: phone.device,
        copyEnabled: false,
        linkExpectedFrom: (_) => true,
      );
      final body = IdentityKeyPayload(
        identityId: phoneId,
        seed: await phone.device.keys.exportSigningSeed(),
      ).encode();

      expect(
        await web.sync.handleMessage(senderIdentityId: phoneId, body: body),
        IdentityKeyOutcome.dropped,
      );
      // Dropped at once, not kept for a pending link.
      expect(
        await web.sync.handleMessage(senderIdentityId: strangerId, body: body),
        IdentityKeyOutcome.dropped,
      );
      expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
      expect(await web.sync.key.canSign, isFalse);
      expect(await web.sync.key.seedToShare(), isNull);
    });

    test('a copy a pre-release build stored never signs and is not handed '
        'on; the purge at start deletes it and the served markers, and '
        'can run again', () async {
      final phone = await node(phoneId, copyEnabled: false);
      final web = await node(webId, primary: phone.device, copyEnabled: false);
      await node(desktopId, primary: phone.device, copyEnabled: false);
      // What a 1.5.0 pre-release build left: the right key, on the web.
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );
      await phone.device.db
          .into(phone.device.db.backupState)
          .insert(
            BackupStateCompanion.insert(
              key: '$identityKeyServedPrefix$webId',
              value: 'x|${clock.millisecondsSinceEpoch}',
            ),
          );
      await phone.device.db
          .into(phone.device.db.backupState)
          .insert(BackupStateCompanion.insert(key: 'other:key', value: 'kept'));

      // Before the purge already: no signature, nothing to share.
      expect(await web.sync.key.keyPair(), isNull);
      expect(await web.sync.key.canSign, isFalse);
      expect(await web.sync.shareWithOwnDevices(), 0);
      expect(log, isEmpty);

      for (var i = 0; i < 2; i++) {
        await purgeIdentityKeyCopy(
          keys: web.device.keys,
          db: web.device.db,
          copyEnabled: false,
        );
        await purgeIdentityKeyCopy(
          keys: phone.device.keys,
          db: phone.device.db,
          copyEnabled: false,
        );
      }
      expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
      final left = await phone.device.db
          .select(phone.device.db.backupState)
          .get();
      expect(left.map((r) => r.key), ['other:key']);
      // The primary's own key is untouched.
      expect(await phone.sync.key.canSign, isTrue);
    });

    test('with the switch on the purge leaves the copy alone', () async {
      final phone = await node(phoneId);
      final web = await node(webId, primary: phone.device);
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );
      await purgeIdentityKeyCopy(
        keys: web.device.keys,
        db: web.device.db,
        copyEnabled: true,
      );
      expect(
        await web.device.keys.getSyncedIdentitySigningKeyPair(),
        isNotNull,
      );
      expect(await web.sync.key.canSign, isTrue);
    });
  });

  // 1.6.0, V1a: the copy is governed by a rule that is checked, not by
  // the wipe having run.
  group('reconcile: a copy only on a current companion, only the pinned '
      'key', () {
    test('a primary (or a device that became standalone) with a stray '
        'copy: deleted, its own key untouched', () async {
      final phone = await node(phoneId);
      final other = await TestDevice.create(strangerId);
      addTearDown(other.close);
      await phone.device.keys.storeSyncedIdentitySigningSeed(
        await other.keys.exportSigningSeed(),
      );
      expect(await phone.sync.key.reconcile(), isFalse);
      expect(await phone.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
      expect(await phone.sync.key.canSign, isTrue);
      // Idempotent.
      expect(await phone.sync.key.reconcile(), isFalse);
    });

    test('a companion: the pinned key is kept, the key of another identity '
        'is deleted, without a pin the copy waits and does not sign', () async {
      final phone = await node(phoneId);
      final web = await node(webId, primary: phone.device);
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );
      expect(await web.sync.key.reconcile(), isTrue);
      expect(await web.sync.key.canSign, isTrue);

      final other = await TestDevice.create(strangerId);
      addTearDown(other.close);
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await other.keys.exportSigningSeed(),
      );
      expect(await web.sync.key.reconcile(), isFalse);
      expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);

      // No pin (the link is not fully applied yet).
      final desktop = await node(desktopId);
      final unpinned = IdentitySigningKey(
        keys: desktop.device.keys,
        identities: DriftProtocolStore(desktop.device.db),
        selfDeviceId: desktopId,
        selfIdentityId: () => phoneId,
      );
      await desktop.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );
      expect(await unpinned.reconcile(), isTrue);
      expect(await unpinned.canSign, isFalse);
    });

    test('off mode: every copy goes', () async {
      final phone = await node(phoneId);
      final web = await node(webId, primary: phone.device, copyEnabled: false);
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );
      expect(await web.sync.key.reconcile(), isFalse);
      expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
    });
  });

  group('keyPairForSigning fails closed on a companion', () {
    late _Node phone;
    late _Node web;

    setUp(() async {
      phone = await node(phoneId);
      web = await node(webId, primary: phone.device);
      await web.device.keys.storeSyncedIdentitySigningSeed(
        await phone.device.keys.exportSigningSeed(),
      );
    });

    test(
      'a refresh that lists the device: signs with the identity key',
      () async {
        final pair = await web.sync.key.keyPairForSigning(
          verifiedOwnDevices: () async => [phoneId, webId.toUpperCase()],
        );
        expect(
          (await pair!.extractPublicKey()).bytes,
          (await (await phone.device.keys.getSigningKeyPair())
                  .extractPublicKey())
              .bytes,
        );
      },
    );

    test('the list cannot be confirmed (offline, no list on the server): '
        'no signature, the copy stays for later', () async {
      await expectLater(
        web.sync.key.keyPairForSigning(
          verifiedOwnDevices: () async => throw StateError('offline'),
        ),
        throwsA(isA<IdentityNotConfirmed>()),
      );
      expect(
        await web.device.keys.getSyncedIdentitySigningKeyPair(),
        isNotNull,
      );
    });

    test(
      'removed while offline (the stored state still says companion): '
      'the fresh list lacks it, nothing is signed and the copy is deleted',
      () async {
        // The stored view alone would still sign.
        expect(await web.sync.key.canSign, isTrue);
        expect(
          await web.sync.key.keyPairForSigning(
            verifiedOwnDevices: () async => [phoneId, desktopId],
          ),
          isNull,
        );
        expect(await web.device.keys.getSyncedIdentitySigningKeyPair(), isNull);
        expect(await web.sync.key.canSign, isFalse);
      },
    );

    test('the primary signs without asking anybody', () async {
      expect(
        await phone.sync.key.keyPairForSigning(
          verifiedOwnDevices: () async => throw StateError('not asked'),
        ),
        isNotNull,
      );
    });
  });
}
