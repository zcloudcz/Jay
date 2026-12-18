// ---------------------------------------------------------------------------
// identity_key_sync.dart - the identity signing key on every own device
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-17-any-device-management.md C2
// (owner decision "option B"), arch-delegation.md 2.6.
//
// STATUS: OFF in 1.5.0. Owner decision 2026-12-18: 1.5.0 ships without C2,
// it moves to 1.6.0. Everything below is kept and tested, behind the one
// switch [identityKeyCopyEnabled]. While it is off no device sends the
// seed, no device stores or uses a copy, and a copy left by a pre-release
// build is deleted at start ([purgeIdentityKeyCopy]). The text below
// describes the feature as it works with the switch on.
//
// The IDENTITY signing key is the primary's Ed25519 key: bots pin it as the
// owner key and verify every delegation list against it. Until 1.5.0 only
// the primary could therefore issue or revoke a delegation. Now every
// verified device of the identity holds a copy:
//
//   holder (primary, or a companion that already has the copy)
//     -> `identity-key` over the hub's checked own-device relay
//     -> companion: stores the seed only when its public key equals the
//        signing key it PINNED for its primary at linking.
//
// Same trust rules as space keys for own devices (arch-spaces-channels.md
// 5.4, SpaceService.shareKeysWithOwnDevices): only devices of the own device
// list as a refresh that succeeded in this pass returned it, the stored list
// is read once more inside the send queue, the hub relay refuses a device
// that is no longer in the list at delivery, a served marker per device in
// backup_state, and only devices that published `idkey1` (an older app
// would leave the message queued for 30 days).
//
// SECURITY CONSEQUENCE (stated in the spec, do not soften): the key is no
// longer bound to one phone. Whoever controls ANY linked device, for
// example a stolen web session, can issue delegations as the identity; and
// removing a device from the list does not take back a key it already
// copied. The device's own key keeps signing device lists, so a companion
// still cannot add devices through the normal flow, but it holds the bytes
// that could.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:calltype_protocol/crypto/key_manager.dart';
import 'package:calltype_protocol/crypto/space_crypto.dart'
    show constantTimeEquals;
import 'package:calltype_protocol/messaging/identity_key.dart';
import 'package:calltype_protocol/store/protocol_store.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';

import '../network/signalr_client.dart'
    show NotOwnDevice, OwnDeviceRelayUnsupported;
import '../spaces/capabilities.dart';
import '../spaces/space_control_sender.dart';
import '../storage/database.dart';

/// The ONE switch of C2 (the identity signing key copied to linked
/// devices). ON since 1.6.0: every verified linked device is handed the
/// key and issues and revokes bot delegations like the primary
/// (arch-delegation.md 3.1). Off (1.5.0): only the primary holds and uses
/// it; companions show the list read only.
///
/// WHY a constant and not a setting: the copy changes who can sign for the
/// identity. That must be decided by a release, never by stored state a
/// server or a restored backup could influence. Tests of the off mode
/// pass `copyEnabled: false`.
///
/// It switches: `idkey1` in the app's capability list, the push to own
/// devices, the receiving side and the link and removal warnings in the
/// UI.
const identityKeyCopyEnabled = true;

/// Off mode only (a no-op since 1.6.0 switched C2 on; the app calls
/// [IdentitySigningKey.reconcile] instead).
/// Removes what a build with C2 left on this device, when C2 is off: the
/// copied seed in the secret store and the served markers. Idempotent;
/// the app calls it at every start before anything reads the key.
///
/// WHY the markers go too: they say "this device was sent the key" for 30
/// days. The devices they name delete their copy in this same step, so a
/// marker that survived until C2 is switched on would make the holder
/// skip a device that has nothing.
Future<void> purgeIdentityKeyCopy({
  required KeyManager keys,
  required AppDatabase db,
  bool copyEnabled = identityKeyCopyEnabled,
}) async {
  if (copyEnabled) return;
  await keys.clearSyncedIdentitySigningSeed();
  await (db.delete(
    db.backupState,
  )..where((r) => r.key.like('$identityKeyServedPrefix%'))).go();
}

/// The server rejected this device's stored credentials (AuthService
/// `onCredentialsRejected`): the device was deleted there, for example by
/// a primary that deleted the whole identity while this companion was
/// offline. Deletes the copy of the identity key and its transit key.
///
/// WHY not only [IdentitySigningKey.reconcile] (review 2 of 1.6.0): that
/// check reads the STORED device list, and a deleted device is never sent
/// a newer one. Its list names it for ever.
///
/// WHY twice: the token exchange can be awaited by work that runs INSIDE
/// the message queue, so waiting for the queue here could wait for
/// itself. The copy is deleted at once, and once more in [inQueue] (the
/// queue received keys are accepted in), after whatever acceptance was
/// running (it may have stored the seed after the first delete).
Future<void> clearIdentityKeyCopyOnRejection({
  required KeyManager keys,
  required Future<void> Function(Future<void> Function() action) inQueue,
}) async {
  await keys.clearSyncedIdentitySigningSeed();
  unawaited(
    inQueue(
      keys.clearSyncedIdentitySigningSeed,
    ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
  );
}

/// `backup_state` key prefix: `<prefix><deviceId>` = the base64 public key
/// of the identity key that device was sent, `|`, and when it was sent (ms
/// since epoch). Not exported by backups (a restored device serves from
/// scratch), deleted with the device list.
const identityKeyServedPrefix = 'identity-key-served:';

/// How long a served marker counts. It records that the HUB accepted the
/// message, not that the device stored the seed: a device that stays away
/// longer than the server keeps a queued message (30 days) never gets that
/// copy, and a marker that never expired made every later pass skip it for
/// good. After this time the device is sent the key again; a device that
/// already holds it stores the same seed once more (idempotent). No
/// receipt message is needed for that, so an older holder and a newer
/// recipient (or the reverse) cannot disagree about a protocol.
const identityKeyServedTtl = Duration(days: 30);

/// `backup_state` key: when this companion last asked its own devices for
/// the identity key (ms since epoch), see
/// [IdentityKeySync.requestFromOwnDevices].
const identityKeyRequestedKey = 'identity-key-requested';

/// A companion without the key asks at most this often. A request waits in
/// the server's queue for a holder that is away, so asking at every
/// reconnect would only pile them up there.
const identityKeyRequestEvery = Duration(hours: 1);

/// A holder does not send the key again on a request while its served
/// marker for that device is younger than this: the copy is very likely
/// still on its way (a device asks at the end of the sync of its link,
/// when the holder's push has just left).
const identityKeyRequestGrace = Duration(minutes: 10);

/// The identity signing key as THIS device holds it.
class IdentitySigningKey {
  IdentitySigningKey({
    required KeyManager keys,
    required IdentityStore identities,
    required String selfDeviceId,
    required String Function() selfIdentityId,
    this.copyEnabled = identityKeyCopyEnabled,
  }) : _keys = keys,
       _identities = identities,
       _self = selfDeviceId.toLowerCase(),
       _selfIdentity = selfIdentityId;

  final KeyManager _keys;
  final IdentityStore _identities;
  final String _self;
  final String Function() _selfIdentity;

  /// Whether companions hold a copy ([identityKeyCopyEnabled]). Only tests
  /// of the kept C2 code pass true.
  final bool copyEnabled;

  bool get isPrimary => _selfIdentity().toLowerCase() == _self;

  /// The PUBLIC identity signing key: the own key on the primary, the key
  /// pinned for the primary at linking on a companion (null when no pin).
  Future<List<int>?> publicKey() async {
    if (isPrimary) {
      return (await (await _keys.getSigningKeyPair()).extractPublicKey()).bytes;
    }
    final pin = await _identities.pinnedIdentity(_selfIdentity().toLowerCase());
    final parts = pin?.split('|');
    if (parts == null || parts.length != 2) return null;
    try {
      final key = base64Decode(parts[1]);
      return key.length == 32 ? key : null;
    } on FormatException {
      return null;
    }
  }

  /// The key pair that signs for the identity, or null when this device
  /// cannot (a companion that was not sent the key yet).
  ///
  /// WHY the copy is compared with the pin on every use: the copy sits in
  /// the secret store and survives things the database does not (a wipe
  /// that crashed, a link to another primary). A copy that is not the key
  /// of the CURRENT identity must never sign; it is deleted on sight.
  Future<SimpleKeyPair?> keyPair() async {
    if (isPrimary) return _keys.getSigningKeyPair();
    // C2 off: a companion never signs for the identity, also not with a
    // copy a pre-release build stored (the app deletes that at start).
    if (!copyEnabled) return null;
    final copy = await _keys.getSyncedIdentitySigningKeyPair();
    if (copy == null) return null;
    final expected = await publicKey();
    // Without a pin nothing can be said: do not sign, keep the copy.
    if (expected == null) return null;
    if (!constantTimeEquals((await copy.extractPublicKey()).bytes, expected)) {
      await _keys.clearSyncedIdentitySigningSeed();
      return null;
    }
    return copy;
  }

  Future<bool> get canSign async => await keyPair() != null;

  /// The invariant of the copy, CHECKED instead of trusted (1.6.0): a copy
  /// exists only on a current companion, and only as the key pinned for
  /// its primary. Deletes it in every other case and answers whether a
  /// copy is (still) there. Idempotent, needs no marker and no event.
  ///
  /// WHY: before, the copy was deleted by the wipe that ran when a removal
  /// was noticed, with a marker for a crash in between. Every path that
  /// skipped that event kept the copy: an account deletion that died
  /// between the database wipe and the secret store (no marker survives
  /// the wipe), a reinstall on iOS (the Keychain outlives the app), a
  /// restored or reset database. The device then became a primary, the
  /// "deleted on sight" check in [keyPair] is never reached on a primary,
  /// and the key of the former identity stayed for good. The app calls
  /// this at every start right after the stored lists are loaded, before
  /// any wipe, and whenever its own list changed.
  ///
  /// A companion WITHOUT a pin keeps the copy (nothing can be said yet,
  /// and it cannot sign: [keyPair]).
  Future<bool> reconcile() async {
    if (isPrimary || !copyEnabled) {
      await _keys.clearSyncedIdentitySigningSeed();
      return false;
    }
    final copy = await _keys.getSyncedIdentitySigningKeyPair();
    if (copy == null) return false;
    final expected = await publicKey();
    if (expected == null) return true;
    if (!constantTimeEquals((await copy.extractPublicKey()).bytes, expected)) {
      await _keys.clearSyncedIdentitySigningSeed();
      return false;
    }
    return true;
  }

  /// [keyPair] for a signature that LEAVES the device in the identity's
  /// name (a bot delegation list), failing closed.
  ///
  /// [verifiedOwnDevices] must re-read the own device list from the server
  /// and throw when it cannot be confirmed (offline, unverifiable, the
  /// server has no list): DeviceDirectory.refreshOwnDevices.
  ///
  /// WHY (1.6.0): [keyPair] decides from the STORED list. A companion that
  /// was removed while it was offline, or whose removal it has not applied
  /// yet, still is "a companion with the pinned key" there and signed a
  /// delegation as the owner. Here a companion signs only after a refresh
  /// that SUCCEEDED in this call still lists it; the refresh applies a
  /// removal (the app then wipes), and a copy that no longer belongs is
  /// deleted on the spot. Costs one request per signature, which already
  /// needs the network to reach the bot. The primary signs as before: it
  /// is the identity.
  ///
  /// Throws [IdentityNotConfirmed] when the list could not be confirmed
  /// (nothing was decided, the copy stays). Null: this device cannot sign.
  Future<SimpleKeyPair?> keyPairForSigning({
    required Future<List<String>> Function() verifiedOwnDevices,
  }) async {
    if (isPrimary) return _keys.getSigningKeyPair();
    if (!copyEnabled) return null;
    final List<String> devices;
    try {
      devices = await verifiedOwnDevices();
    } on Object {
      throw const IdentityNotConfirmed();
    }
    // Read after the refresh: it may have made us a standalone device.
    if (isPrimary || !devices.any((d) => d.toLowerCase() == _self)) {
      await _keys.clearSyncedIdentitySigningSeed();
      return null;
    }
    return keyPair();
  }

  /// Stores [seed] as the identity key of this companion when it is the
  /// pinned key. Null = cannot tell yet (no pin), false = refused.
  Future<bool?> accept(List<int> seed) async {
    if (!copyEnabled || isPrimary || seed.length != 32) return false;
    // WHY the derivation comes first and the identity is read after it
    // (review 1 of 1.6.0): deriving the key pair is the slow step. With
    // the pin checked before it, an unlink could clear the copy while it
    // ran, and the seed was then written back for an identity this device
    // had just left. Now who we are and which key is pinned are read
    // after it, right before the write. The caller additionally runs this
    // in the queue the wipes run in ([IdentityKeySync] `exclusive`), so no
    // wipe can start between the check and the write.
    final pair = await Ed25519().newKeyPairFromSeed(seed);
    final public = (await pair.extractPublicKey()).bytes;
    final identity = _selfIdentity().toLowerCase();
    final expected = await publicKey();
    if (isPrimary || _selfIdentity().toLowerCase() != identity) return false;
    if (expected == null) return null;
    if (!constantTimeEquals(public, expected)) return false;
    await _keys.storeSyncedIdentitySigningSeed(seed);
    return true;
  }

  /// The seed of the identity key as this device holds it, or null: what
  /// a holder hands to its own devices, and what invite secrets are
  /// derived from (SpaceService). With C2 off only the primary has one and
  /// it never leaves the device: [IdentityKeySync] sends nothing.
  Future<List<int>?> seedToShare() async {
    if (isPrimary) return _keys.exportSigningSeed();
    return (await keyPair())?.extractPrivateKeyBytes();
  }
}

/// The own device list could not be confirmed with the server right now,
/// so a companion does not sign for the identity
/// ([IdentitySigningKey.keyPairForSigning]).
class IdentityNotConfirmed implements Exception {
  const IdentityNotConfirmed();

  @override
  String toString() => 'IdentityNotConfirmed';
}

enum IdentityKeyOutcome {
  /// Stored: this device signs for the identity from now on.
  stored,

  /// Not for this device, not from our identity, malformed, or not the
  /// pinned key. Acknowledged and dropped.
  dropped,
}

class IdentityKeySync {
  IdentityKeySync({
    required AppDatabase db,
    required IdentitySigningKey key,
    required SpaceControlSender sender,
    required CapabilityDirectory capabilities,
    required String selfDeviceId,
    required String Function() selfIdentityId,
    required Future<List<String>> Function() verifiedOwnDevices,
    required Future<List<String>> Function(String identityId) devicesOf,
    bool Function(String identityId)? linkExpectedFrom,
    Future<T> Function<T>(Future<T> Function() action)? exclusive,
    DateTime Function()? now,
  }) : _db = db,
       _exclusive = exclusive,
       _linkExpectedFrom = linkExpectedFrom,
       _now = now ?? DateTime.now,
       _key = key,
       _sender = sender,
       _caps = capabilities,
       _self = selfDeviceId.toLowerCase(),
       _selfIdentity = selfIdentityId,
       _verifiedOwnDevices = verifiedOwnDevices,
       _devicesOf = devicesOf;

  final AppDatabase _db;
  final IdentitySigningKey _key;
  final SpaceControlSender _sender;
  final CapabilityDirectory _caps;
  final String _self;
  final String Function() _selfIdentity;
  final Future<List<String>> Function() _verifiedOwnDevices;
  final Future<List<String>> Function(String identityId) _devicesOf;
  final DateTime Function() _now;

  /// Whether this device consented to be linked to the given identity and
  /// still waits for the list that makes it a companion (see
  /// [handleMessage]). Null: never.
  final bool Function(String identityId)? _linkExpectedFrom;

  /// Runs an action in the queue in which this device's membership
  /// changes and wipes run (the app: MessageProcessingQueue, where a
  /// removal deletes the copy and the rows). A received key is accepted
  /// only inside it, see [handleMessage]. Null (tests of this class
  /// alone): run directly.
  final Future<T> Function<T>(Future<T> Function() action)? _exclusive;

  final _changes = StreamController<void>.broadcast();

  /// Fires when this device received the key (it can sign now).
  Stream<void> get changes => _changes.stream;

  IdentitySigningKey get key => _key;

  void dispose() => unawaited(_changes.close());

  String get _identity => _selfIdentity().toLowerCase();

  /// Sends the key to every own device that was not sent it yet. Called
  /// when the own device list gained a device ([force]: forget what an
  /// earlier link of the same device id was sent), after a link completed
  /// and at every sync, so a device linked while this one was away is
  /// served at the next start. Returns the number of devices served.
  ///
  /// Every HOLDER serves, not only the primary: a phone in the background
  /// answers nothing, and a desktop linked then would wait for it.
  ///
  /// Throws when the own list could not be confirmed (nothing is sent).
  Future<int> shareWithOwnDevices({bool force = false}) {
    // C2 off: the seed stays on the primary. Checked before anything is
    // read or queued, so no later step can send it.
    if (!_key.copyEnabled) {
      _incomplete = false;
      return Future.value(0);
    }
    // One pass at a time: a link event and a sync may both start one.
    final run = _tail.then((_) => _share(force));
    _tail = run.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return run;
  }

  Future<void> _tail = Future.value();

  /// Whether the last pass left an own device without the key for a
  /// reason that can pass by itself: its key bundle was not there, or it
  /// has not published the capability yet (a device linked a moment ago
  /// registers first and publishes at its first connect).
  ///
  /// WHY a flag next to the count: such a pass ends without an error, so
  /// the caller's retry (which ran only on exceptions) never fired, and
  /// with both devices staying connected the new desktop could not sign
  /// delegations until some later reconnect. The caller retries a bounded
  /// number of times; a device on an older app (never the capability)
  /// costs those few passes and is then left to the next connect.
  bool get incomplete => _incomplete;
  bool _incomplete = false;

  Set<String> _others(List<String> devices, String identity) => {
    for (final d in devices)
      // The primary is where the key comes from; it never needs a copy.
      if (d.toLowerCase() != _self && d.toLowerCase() != identity)
        d.toLowerCase(),
  };

  /// Whether a stored marker says "this device was sent THIS key recently
  /// enough" (see [identityKeyServedTtl]). A value without a time is not
  /// trusted: the device is served again and gets a dated marker.
  bool _markerHolds(String value, String fingerprint) {
    final cut = value.lastIndexOf('|');
    if (cut < 0 || value.substring(0, cut) != fingerprint) return false;
    final sentAt = int.tryParse(value.substring(cut + 1));
    if (sentAt == null) return false;
    final age = _now().millisecondsSinceEpoch - sentAt;
    // A clock set back must not keep a marker alive for ever.
    return age >= 0 && age < identityKeyServedTtl.inMilliseconds;
  }

  Future<void> _dropMarker(String device) => (_db.delete(
    _db.backupState,
  )..where((r) => r.key.equals('$identityKeyServedPrefix$device'))).go();

  Future<int> _share(bool force) async {
    _incomplete = false;
    if (force) {
      // Before anything that can fail (the list refresh below, a send),
      // like SpaceService.shareKeysWithOwnDevices: what an earlier link of
      // a device id was sent says nothing about the device as it is now
      // (wiped and linked again). Cleared only after the refresh, a failed
      // refresh left the old marker, and every later ordinary pass skipped
      // that device for good. Markers are written again per accepted
      // message, so whatever this pass does not deliver the next one sends.
      await (_db.delete(
        _db.backupState,
      )..where((r) => r.key.like('$identityKeyServedPrefix%'))).go();
    }
    // Cheap exit before any network call: a companion without the copy has
    // nothing to hand on. The value is NOT used below.
    if (await _key.seedToShare() == null) return 0;
    // Throws when the list could not be confirmed: send nothing.
    final devices = await _verifiedOwnDevices();
    // WHY the seed is read only AFTER the refresh and bound to one identity
    // snapshot: the refresh can change who we are (a standalone device
    // that was just linked becomes a companion). A seed read before it
    // would be this device's OWN private key, sent to the devices of the
    // new identity. Refresh result and [identity] are read with no await
    // in between, so they describe the same directory state.
    final identity = _identity;
    final seed = await _key.seedToShare();
    final public = await _key.publicKey();
    if (seed == null || public == null) return 0;
    final derived = await (await Ed25519().newKeyPairFromSeed(
      seed,
    )).extractPublicKey();
    // The identity moved while the key was read, or seed and public key
    // were read on two sides of such a move: nothing leaves, the next pass
    // starts from the new state.
    if (_identity != identity || !constantTimeEquals(derived.bytes, public)) {
      return 0;
    }
    final own = _others(devices, identity);
    final fingerprint = base64Encode(public);
    final served = <String>{};
    final markers = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.like('$identityKeyServedPrefix%'))).get();
    for (final m in markers) {
      final device = m.key.substring(identityKeyServedPrefix.length);
      if (!own.contains(device)) {
        // No longer ours: a device linked again later starts unserved.
        await _dropMarker(device);
      } else if (_markerHolds(m.value, fingerprint)) {
        served.add(device);
      }
    }
    final missing = own.difference(served);
    if (missing.isEmpty) return 0;
    // The 10 minute capability cache may predate the device's first
    // publish (it registers, then publishes at its first connect).
    for (final d in missing) {
      _caps.invalidate(d);
    }
    final targets = await _caps.withCapability(missing, capabilityIdentityKey);
    if (targets.length < missing.length) _incomplete = true;
    final body = IdentityKeyPayload(identityId: identity, seed: seed).encode();
    var sent = 0;
    for (final device in targets) {
      // Also the identity: the seed belongs to [identity] only. Inside the
      // send queue (where list refreshes run) it cannot change after this.
      Future<bool> stillOwn() async =>
          _identity == identity &&
          _others(await _devicesOf(identity), identity).contains(device) &&
          _identity == identity;
      bool accepted;
      try {
        final sender = _sender;
        if (sender is GuardedSpaceControlSender) {
          // Checked INSIDE the send queue: a revocation stored during the
          // pass stops the send (see GuardedSpaceControlSender).
          accepted = await sender.sendIf(
            deviceId: device,
            toIdentity: identity,
            type: identityKeyType,
            body: body,
            allowed: stillOwn,
          );
        } else {
          accepted = await stillOwn();
          if (accepted) {
            await sender.send(
              deviceId: device,
              toIdentity: identity,
              type: identityKeyType,
              body: body,
            );
          }
        }
      } on NotOwnDevice {
        // The server's list is ahead of ours: revoked after our checks.
        accepted = false;
      } on SpaceControlUndelivered {
        // Its key bundle is gone, nothing was sent: no marker, so the next
        // pass tries again when the bundle is back.
        accepted = false;
        _incomplete = true;
      } on OwnDeviceRelayUnsupported {
        // An old server has no checked relay, and the plain relay would
        // deliver to a device revoked a moment ago: the key stays here.
        return sent;
      }
      if (!accepted) {
        await _dropMarker(device);
        continue;
      }
      // Written per accepted message: a throw at a later device (offline)
      // keeps what arrived and leaves the rest for the next pass.
      await _db
          .into(_db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: '$identityKeyServedPrefix$device',
              value: '$fingerprint|${_now().millisecondsSinceEpoch}',
            ),
          );
      sent++;
    }
    return sent;
  }

  /// A companion that holds no copy asks its own devices for the key
  /// (`identity-key-request`). Returns the number of devices asked.
  ///
  /// WHY (review 4 of 1.6.0): the key used to travel only by the holders'
  /// push, and a holder gives up after a few passes when a device has not
  /// published `idkey1`. A phone that got 1.6.0 first and a desktop that
  /// was updated a day later then stayed connected for good with the
  /// desktop unable to grant or revoke a delegation: publishing the
  /// capability tells nobody. Polling for it from every holder would cost
  /// every identity with one old device a request per interval for ever.
  /// So the device that lacks the key says so, once it can receive it.
  ///
  /// The request carries nothing a holder trusts: it starts the holder's
  /// ordinary pass ([shareWithOwnDevices]), which checks the list, the
  /// capability and the relay as always. Sent through the same named
  /// own-device relay as the key, to every other device of the identity
  /// that published `idkey1` (the primary included; an app that knows the
  /// key knows the request, an older one would reject the type).
  ///
  /// Call it after this device published its capabilities. Throws when the
  /// own list could not be confirmed or the hub is away (nothing recorded,
  /// the next sync asks again).
  Future<int> requestFromOwnDevices() async {
    if (!_key.copyEnabled || _key.isPrimary) return 0;
    if (await _key.keyPair() != null) return 0;
    final asked = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.equals(identityKeyRequestedKey))).getSingleOrNull();
    final askedAt = int.tryParse(asked?.value ?? '');
    final nowMs = _now().millisecondsSinceEpoch;
    if (askedAt != null &&
        nowMs >= askedAt &&
        nowMs - askedAt < identityKeyRequestEvery.inMilliseconds) {
      return 0;
    }
    final devices = await _verifiedOwnDevices();
    // Read after the refresh: it may have made us a standalone device.
    final identity = _identity;
    if (_key.isPrimary || !devices.any((d) => d.toLowerCase() == _self)) {
      return 0;
    }
    final others = {
      for (final d in devices)
        if (d.toLowerCase() != _self) d.toLowerCase(),
      identity,
    };
    // A holder that was updated a moment ago may still be cached without
    // the capability.
    for (final d in others) {
      _caps.invalidate(d);
    }
    final targets = await _caps.withCapability(others, capabilityIdentityKey);
    final body = IdentityKeyRequest(identity).encode();
    var sent = 0;
    for (final device in targets) {
      try {
        await _sender.send(
          deviceId: device,
          toIdentity: identity,
          type: identityKeyRequestType,
          body: body,
        );
      } on NotOwnDevice {
        // Not ours any more by the server's list: it holds no key for us.
        continue;
      } on SpaceControlUndelivered {
        // No key bundle: nothing was sent to it.
        continue;
      } on OwnDeviceRelayUnsupported {
        // An old server: no checked relay, so no request either.
        break;
      }
      sent++;
      if (sent == 1) {
        // After the first accepted message: a throw at a later device
        // must not make the next sync ask the first one again.
        await _db
            .into(_db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(
                key: identityKeyRequestedKey,
                value: '$nowMs',
              ),
            );
      }
    }
    return sent;
  }

  /// A received `identity-key-request`. [senderDeviceId] and
  /// [senderIdentityId] are the AUTHENTICATED sender from the inbox.
  /// True: the caller runs [shareWithOwnDevices] (outside the queue this
  /// was called in), with a fresh retry count.
  ///
  /// Only a holder answers, only to its own identity. The served marker of
  /// the asking device is forgotten, unless it is younger than
  /// [identityKeyRequestGrace]: the device says it has no copy, and the
  /// marker only says the hub once accepted one (an app restart while the
  /// key waited for its link loses it). Forgetting decides nothing: the
  /// pass sends only to a device of the list it verified itself.
  Future<bool> handleRequest({
    required String senderDeviceId,
    required String senderIdentityId,
    required String body,
  }) async {
    if (!_key.copyEnabled) return false;
    final identity = _identity;
    final device = senderDeviceId.toLowerCase();
    if (senderIdentityId.toLowerCase() != identity || device == _self) {
      return false;
    }
    if (IdentityKeyRequest.decode(body)?.identityId != identity) return false;
    // The primary is the origin of the key and never lacks it.
    if (device == identity) return false;
    if (await _key.seedToShare() == null) return false;
    final marker =
        await (_db.select(_db.backupState)
              ..where((r) => r.key.equals('$identityKeyServedPrefix$device')))
            .getSingleOrNull();
    if (marker != null) {
      final cut = marker.value.lastIndexOf('|');
      final sentAt = cut < 0
          ? null
          : int.tryParse(marker.value.substring(cut + 1));
      final age = sentAt == null
          ? null
          : _now().millisecondsSinceEpoch - sentAt;
      if (age != null &&
          age >= 0 &&
          age < identityKeyRequestGrace.inMilliseconds) {
        return false;
      }
      await _dropMarker(device);
    }
    return true;
  }

  /// A received `identity-key`. [senderIdentityId] is the AUTHENTICATED
  /// sender identity from the inbox, never a body field.
  ///
  /// WHY no fresh device-list check here although the sender does one: the
  /// seed proves itself. It is stored only when its public key equals the
  /// key pinned for our primary, and only somebody who already holds the
  /// identity key can produce that seed.
  ///
  /// WHY the sender does not have to be in our identity NOW (review 15 of
  /// 1.5.0): the message can wait in the server's queue. When the
  /// companion that sent it was removed before this device came back, the
  /// inbox resolved the sender to "another identity" and the key was
  /// dropped, while every other holder had recorded this device as served
  /// for 30 days ([identityKeyServedTtl]): it could not sign until then.
  /// Nothing is trusted from the sender, so who it is now does not matter:
  /// the payload must name our identity and the seed must be the pinned
  /// key. A removed device that still holds the key can only hand us the
  /// key we are entitled to (it cannot make us accept another one).
  ///
  /// Throws [StateError] when the pin is not there yet (the message is
  /// kept and handled at the next drain), and while the link to the
  /// sender's identity is still being applied here.
  ///
  /// WHY the second case (review 13): the primary sends the key right
  /// after its list write, and the message can be decrypted here before
  /// this device has fetched and verified that list. It is then still a
  /// standalone device and the sender "another identity". Dropping the
  /// message was final: the sender has recorded it as served and there is
  /// no request for this key. Kept, it is judged again by the rules above
  /// once the link is applied; when the link is given up or times out the
  /// next drain drops it. Nothing is stored or trusted earlier than
  /// before: the pin check still decides.
  Future<IdentityKeyOutcome> handleMessage({
    required String senderIdentityId,
    required String body,
  }) async {
    // C2 off: a key some pre-release build still sent is acknowledged and
    // dropped, never kept for later.
    if (!_key.copyEnabled) return IdentityKeyOutcome.dropped;
    // WHY inside the queue of the wipes (review 1 of 1.6.0): this runs
    // after the inbox transaction, on its own. A removal applied while
    // the checks below were suspended cleared the copy, and the seed was
    // stored after it, on a device that is no companion any more. In the
    // queue the wipe either ran before (the device is then no companion
    // and the key is refused) or runs after (and deletes what was stored).
    final exclusive = _exclusive;
    final outcome = exclusive == null
        ? await _handle(senderIdentityId, body)
        : await exclusive(() => _handle(senderIdentityId, body));
    if (outcome == IdentityKeyOutcome.stored && !_changes.isClosed) {
      _changes.add(null);
    }
    return outcome;
  }

  Future<IdentityKeyOutcome> _handle(
    String senderIdentityId,
    String body,
  ) async {
    final sender = senderIdentityId.toLowerCase();
    if (sender != _identity && (_linkExpectedFrom?.call(sender) ?? false)) {
      throw StateError('link_pending');
    }
    if (_key.isPrimary) return IdentityKeyOutcome.dropped;
    final payload = IdentityKeyPayload.decode(body);
    if (payload == null || payload.identityId != _identity) {
      return IdentityKeyOutcome.dropped;
    }
    final accepted = await _key.accept(payload.seed);
    if (accepted == null) throw StateError('identity_not_pinned');
    if (!accepted) return IdentityKeyOutcome.dropped;
    return IdentityKeyOutcome.stored;
  }
}
