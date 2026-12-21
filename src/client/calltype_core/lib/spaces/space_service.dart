// ---------------------------------------------------------------------------
// space_service.dart - every state change of spaces goes through here
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md sections 4 (services), 5.4 (key
// messages), 6 (flows) and 7 (failure modes). Shared by the app (S09) and
// the bots (S17): pure Dart, no widgets, no strings.
//
// The rules that matter most, and why:
// - A key is used only when it is `current`, i.e. its commitment and the
//   signer's signature match what the server lists (verifySpaceKey). A key
//   message for an epoch the server does not list is only `staged`; a forged
//   key can therefore never seal, answer a request or be forwarded.
// - Create, channel create and rotation are written to the SpaceOutbox
//   BEFORE their request, with the generated key kept as `pending` in the
//   key store. A crash at any step resumes with the same ids and key, so a
//   space never exists without its name and a rotation never half commits.
// - Every key message is checked against a FRESH `GET /spaces/{id}`: a copy
//   that arrives after the receiver or the sender left the space is dropped.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/space_invite.dart';
import 'package:calltype_protocol/messaging/space_key.dart';
import 'package:calltype_protocol/messaging/space_state.dart';
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:drift/drift.dart';

import '../network/signalr_client.dart'
    show
        IdentityRelayUnsupported,
        NotIdentityDevice,
        NotOwnDevice,
        OwnDeviceRelayUnsupported;
import '../storage/database.dart';
import 'capabilities.dart';
import 'signer_resolver.dart';
import 'lost_channels.dart';
import 'space_api.dart';
import 'space_blob_opener.dart';
import 'space_control_sender.dart';
import 'space_key_store.dart';

/// A refusal of a SpaceService call. [code] is a server code (`space_full`,
/// `rekey_pending`, `invite_not_found`, ...) or a client one:
/// `invalid_link`, `missing_key`, `key_unverified`, `not_allowed`,
/// `conflict`, `invalid_state`, `offline`.
class SpaceServiceException implements Exception {
  const SpaceServiceException(this.code, [this.cause]);
  final String code;
  final Object? cause;

  @override
  String toString() => 'SpaceServiceException($code)';
}

/// [SpaceService.refreshAll] found that this device changed its identity
/// (it was linked as a companion, or unlinked) after `GET /spaces` was
/// answered: the list belongs to the former identity and nothing was
/// removed on its word. Sync again.
class SpaceSnapshotStale implements Exception {
  const SpaceSnapshotStale();

  @override
  String toString() => 'SpaceSnapshotStale';
}

/// Member state of a space on this device (section 6).
enum SpaceKeyState {
  /// Listed by the server, no verified key.
  listed,

  /// The key of the server's epoch is verified.
  ready,

  /// The server lists a newer epoch than the newest verified key.
  stale,

  /// Deleted, or this identity was removed.
  removed,
}

/// One channel as a join or a refresh sees it.
class SpaceChannelInfo {
  const SpaceChannelInfo({
    required this.groupId,
    required this.visibility,
    required this.name,
    this.archived = false,
  });

  final String groupId;
  final String visibility;

  /// Channel name from its verified `state` blob; null = placeholder.
  final String? name;
  final bool archived;
}

/// `backup_state` key prefix: `<prefix><spaceId>` = the space key epoch at
/// which this device last made sure no derived invite of its identity is
/// stale (SpaceService._rewrapDerivedInvites). Not exported by backups.
const spaceInvitesEpochPrefix = 'space-invites-epoch:';

/// Result of [SpaceService.previewInvite].
class SpaceJoinPreview {
  const SpaceJoinPreview({
    required this.spaceId,
    required this.memberCount,
    required this.inviterId,
    this.state,
  });

  final String spaceId;
  final int memberCount;
  final String inviterId;

  /// Verified space state (name, emoji, description); null when the
  /// server served none or it did not verify.
  final SpaceState? state;
}

/// Result of [SpaceService.joinByLink]. [channels] is never empty for a
/// successful join (the default channel at least).
class SpaceJoinResult {
  const SpaceJoinResult({
    required this.spaceId,
    required this.channels,
    required this.keyState,
    this.state,
  });

  final String spaceId;
  final List<SpaceChannelInfo> channels;
  final SpaceKeyState keyState;
  final SpaceState? state;
}

enum RotationResult {
  /// The new key is committed and current.
  committed,

  /// Another device's rotation of the scope is running (`rekey_in_progress`).
  busy,

  /// Another rotation won, or the scope moved on; nothing more to do here.
  superseded,

  /// Nothing to rotate (no permission, no flag, companion device).
  notNeeded,

  /// This device does not hold the current key of the scope yet (linked a
  /// moment ago). Nothing was started; the pending rotation is taken up
  /// again by the refresh that follows the key's arrival.
  missingKey,
}

/// What a received `space-key` message did.
class KeyMessageOutcome {
  const KeyMessageOutcome({
    this.promoted = 0,
    this.staged = 0,
    this.dropped = 0,
  });
  final int promoted;
  final int staged;
  final int dropped;
}

class SpaceService {
  SpaceService({
    required SpaceApi api,
    required AppDatabase db,
    required SpaceKeyStore keyStore,
    required SignerResolver signers,
    required CapabilityDirectory capabilities,
    required SpaceControlSender sender,
    required String selfDeviceId,
    required String Function() selfIdentityId,
    required Future<SimpleKeyPair> Function() signingKey,
    required Future<List<String>> Function(String identityId) devicesOf,
    Future<List<String>> Function()? verifiedOwnDevices,
    Future<List<int>?> Function()? identitySeed,
    DateTime Function()? now,
    Random? random,
    this.autoRotate = true,
    this.requestRetryAfter = const Duration(seconds: 30),
    this.rateLimitRetryAfter = const Duration(seconds: 61),
    this.onStep,
  }) : _api = api,
       _db = db,
       _signers = signers,
       _caps = capabilities,
       _sender = sender,
       selfDeviceId = selfDeviceId.toLowerCase(),
       _selfIdentity = selfIdentityId,
       _signingKey = signingKey,
       _devicesOf = devicesOf,
       _verifiedOwnDevices = verifiedOwnDevices,
       _identitySeed = identitySeed,
       _now = now ?? DateTime.now,
       _random = random ?? Random.secure() {
    keys = SpaceKeyRing(keyStore, now: _now);
    opener = SpaceBlobOpener(keys: keys, signers: signers);
  }

  final SpaceApi _api;
  final AppDatabase _db;
  final SignerResolver _signers;
  final CapabilityDirectory _caps;
  final SpaceControlSender _sender;
  final String selfDeviceId;
  final String Function() _selfIdentity;
  final Future<SimpleKeyPair> Function() _signingKey;
  final Future<List<String>> Function(String identityId) _devicesOf;

  /// The seed of the IDENTITY signing key as this device holds it, or null
  /// (a companion that was not sent the key yet). Invite secrets are
  /// derived from it, so every own device has them (see
  /// `deriveInviteSecret`). Not given (bots, which never invite): invites
  /// keep a random secret that lives on this device only.
  final Future<List<int>?> Function()? _identitySeed;

  /// The devices of the own identity after a refresh of the verified device
  /// list that succeeded NOW (throws when it did not). Null = this client
  /// has no such refresh (bots: one device per identity), and then no key
  /// is ever pushed to own devices ([shareKeysWithOwnDevices]).
  final Future<List<String>> Function()? _verifiedOwnDevices;

  final DateTime Function() _now;
  final Random _random;

  /// Run a pending rotation as soon as a refresh sees `rekeyPending` and this
  /// device may rotate (section 6 flow 4).
  final bool autoRotate;

  /// Delay before [requestMissingKeys] asks the next 5 devices.
  final Duration requestRetryAfter;

  /// Delay before the outbox is resumed after the server answered 429.
  /// The API budget is a fixed window of one minute per device, so one
  /// second more than the window is always inside the next one.
  final Duration rateLimitRetryAfter;

  /// Test hook: called at every durable step (`create:a`, `rotate:b`, ...);
  /// a throw simulates a crash at that point.
  final void Function(String step)? onStep;

  late final SpaceKeyRing keys;
  late final SpaceBlobOpener opener;

  /// Last refusal per blob slot (`<scopeId>/<kind>`), for diagnostics and
  /// the placeholder state of the UI.
  final blobErrors = <String, SpaceBlobError>{};

  final _changes = StreamController<String>.broadcast();

  /// Space ids whose local rows changed.
  Stream<String> get changes => _changes.stream;

  final _rotating = <String>{};
  final _answered = <String, List<DateTime>>{};
  final _requestCursor = <String, int>{};
  final _requestTimers = <String, Timer>{};
  Timer? _resumeTimer;
  bool _disposed = false;

  String get selfIdentityId => _selfIdentity().toLowerCase();
  bool get isCompanion => selfIdentityId != selfDeviceId;

  void dispose() {
    for (final t in _requestTimers.values) {
      t.cancel();
    }
    _requestTimers.clear();
    _disposed = true;
    _resumeTimer?.cancel();
    _resumeTimer = null;
    _changes.close();
  }

  void _step(String name) => onStep?.call(name);

  String _uuid() => newSpaceUuid(_random);

  // -------------------------------------------------------------------------
  // Crypto helpers
  // -------------------------------------------------------------------------

  Future<Uint8List> _seal({
    required String spaceId,
    required String scopeId,
    required String kind,
    required String keyKind,
    required int keyEpoch,
    required int version,
    required List<int> scopeKey,
    required Map<String, dynamic> content,
  }) async => sealSpaceBlob(
    scopeKey: scopeKey,
    aad: SpaceBlobAad(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: kind,
      keyKind: keyKind,
      keyEpoch: keyEpoch,
      version: version,
    ),
    content: content,
    authorDeviceId: selfDeviceId,
    signingKey: await _signingKey(),
  );

  Future<bool> _verifyKey(
    String spaceId,
    String scopeId,
    List<int> key,
    KeyDto dto,
  ) async {
    final signer = await _signers.signingKeyOf(dto.signer);
    if (signer == null) return false;
    return verifySpaceKey(
      scopeKey: key,
      spaceId: spaceId,
      scopeId: scopeId,
      epoch: dto.epoch,
      commitment: dto.commitment,
      signature: dto.signature,
      signerSigningKey: signer,
      signerRole: dto.signerRole,
    );
  }

  StoredSpaceKey _keyRow(
    String scopeId,
    int epoch,
    List<int> key,
    List<int> commitment,
    SpaceKeyStatus status,
  ) => StoredSpaceKey(
    scopeId: scopeId,
    epoch: epoch,
    key: Uint8List.fromList(key),
    commitment: Uint8List.fromList(commitment),
    status: status,
    receivedAt: _now().toUtc(),
  );

  /// Key, key kind and epoch that seal a NEW blob of [scopeId] now.
  Future<({Uint8List key, String keyKind, int epoch})> _sealingKey(
    String spaceId,
    String scopeId, {
    String? visibility,
  }) async {
    if (scopeId == spaceId) {
      final k = await keys.current(spaceId);
      if (k == null) throw const SpaceServiceException('missing_key');
      return (key: k.key, keyKind: SpaceKeyKind.space, epoch: k.epoch);
    }
    if (visibility == 'private') {
      final k = await keys.current(scopeId);
      if (k == null) throw const SpaceServiceException('missing_key');
      return (key: k.key, keyKind: SpaceKeyKind.private, epoch: k.epoch);
    }
    final k = await keys.current(spaceId);
    if (k == null) throw const SpaceServiceException('missing_key');
    return (
      key: await deriveOpenChannelKey(spaceKey: k.key, groupId: scopeId),
      keyKind: SpaceKeyKind.open,
      epoch: k.epoch,
    );
  }

  // -------------------------------------------------------------------------
  // Local rows
  // -------------------------------------------------------------------------

  Future<Space?> localSpace(String spaceId) => (_db.select(
    _db.spaces,
  )..where((s) => s.id.equals(spaceId))).getSingleOrNull();

  /// The verified space state of [spaceId], or null (placeholder).
  Future<SpaceState?> spaceState(String spaceId) async {
    final row = await localSpace(spaceId);
    final json = row?.stateJson;
    return json == null ? null : SpaceState.fromJson(jsonDecode(json));
  }

  Future<SpaceKeyState> keyState(String spaceId) async {
    final row = await localSpace(spaceId);
    if (row == null || row.deleted) return SpaceKeyState.removed;
    if (await keys.verified(spaceId, row.keyEpoch) != null) {
      return SpaceKeyState.ready;
    }
    return await keys.current(spaceId) == null
        ? SpaceKeyState.listed
        : SpaceKeyState.stale;
  }

  /// The channel conversations of [spaceId] this device holds.
  Future<List<SpaceChannelInfo>> channels(String spaceId) async {
    final rows = await (_db.select(
      _db.conversations,
    )..where((c) => c.spaceId.equals(spaceId))).get();
    return [
      for (final c in rows)
        SpaceChannelInfo(
          groupId: c.id,
          visibility: c.channelVisibility ?? 'open',
          name: c.title,
          archived: c.channelArchived,
        ),
    ];
  }

  Future<void> _writeSpaceRow(SpaceDto space, {DateTime? joinedAt}) async {
    final existing = await localSpace(space.spaceId);
    await _db.transaction(() async {
      await _db
          .into(_db.spaces)
          .insertOnConflictUpdate(
            SpacesCompanion(
              id: Value(space.spaceId),
              role: Value(space.role),
              keyEpoch: Value(space.keyEpoch),
              rekeyPending: Value(space.rekeyPending),
              memberVersion: Value(space.memberVersion),
              defaultChannelId: Value(space.defaultChannelId),
              settingsJson: Value(jsonEncode(space.settings.toJson())),
              memberCount: Value(space.members.length),
              joinedAt: Value(
                existing?.joinedAt ??
                    joinedAt ??
                    space.member(selfIdentityId)?.joinedAt ??
                    _now().toUtc(),
              ),
              deleted: const Value(false),
            ),
          );
      await (_db.delete(
        _db.spaceMembers,
      )..where((m) => m.spaceId.equals(space.spaceId))).go();
      for (final m in space.members) {
        await _db
            .into(_db.spaceMembers)
            .insert(
              SpaceMembersCompanion.insert(
                spaceId: space.spaceId,
                deviceId: m.deviceId,
                role: m.role,
                userHandle: m.userHandle,
                displayName: Value(m.displayName),
                isBot: Value(m.isBot),
                joinedAt: Value(m.joinedAt),
              ),
            );
      }
    });
  }

  // -------------------------------------------------------------------------
  // Create (flow 1)
  // -------------------------------------------------------------------------

  /// Creates a space with its default channel. Returns the space id.
  Future<String> create({
    required String name,
    String description = '',
    String? emoji,
    required String defaultChannelName,
  }) async {
    final spaceId = _uuid();
    final channelId = _uuid();
    final key = newSpaceKey(_random);
    final proof = await commitSpaceKey(
      scopeKey: key,
      spaceId: spaceId,
      scopeId: spaceId,
      epoch: 1,
      signingKey: await _signingKey(),
    );
    final state = SpaceState(
      name: name,
      description: description,
      emoji: emoji,
      order: [SpaceOrderEntry(id: channelId)],
    );
    if (state.validate() != null) {
      throw const SpaceServiceException('invalid_state');
    }
    final stateCt = await _seal(
      spaceId: spaceId,
      scopeId: spaceId,
      kind: SpaceBlobKind.state,
      keyKind: SpaceKeyKind.space,
      keyEpoch: 1,
      version: 1,
      scopeKey: key,
      content: state.toJson(),
    );
    final channelCt = await _seal(
      spaceId: spaceId,
      scopeId: channelId,
      kind: SpaceBlobKind.state,
      keyKind: SpaceKeyKind.open,
      keyEpoch: 1,
      version: 1,
      scopeKey: await deriveOpenChannelKey(spaceKey: key, groupId: channelId),
      content: ChannelState(name: defaultChannelName).toJson(),
    );
    final opId = _uuid();
    // One transaction (review 16 of 1.5.0): the outbox entry is what tells
    // the rest of the app that a space is being created ("disconnect and
    // link" refuses while one exists). A key stored without it could be
    // deleted by a reset that then let the creation go on without its key.
    await _db.transaction(() async {
      await keys.store.put(
        _keyRow(spaceId, 1, key, proof.commitment, SpaceKeyStatus.pending),
      );
      await _db
          .into(_db.spaceOutbox)
          .insert(
            SpaceOutboxCompanion.insert(
              id: opId,
              spaceId: spaceId,
              kind: 'create',
              payload: jsonEncode({
                'defaultChannelId': channelId,
                'commitment': base64Encode(proof.commitment),
                'signature': base64Encode(proof.signature),
                'state': base64Encode(stateCt),
                'defaultChannelState': base64Encode(channelCt),
              }),
              createdAt: _now().toUtc(),
            ),
          );
    });
    _step('create:a');
    await _runCreate(opId);
    return spaceId;
  }

  Future<SpaceOutboxEntry?> _outbox(String id) => (_db.select(
    _db.spaceOutbox,
  )..where((o) => o.id.equals(id))).getSingleOrNull();

  Future<void> _dropOutbox(String id) =>
      (_db.delete(_db.spaceOutbox)..where((o) => o.id.equals(id))).go();

  Future<void> _savePayload(String id, Map<String, dynamic> payload) =>
      (_db.update(_db.spaceOutbox)..where((o) => o.id.equals(id))).write(
        SpaceOutboxCompanion(payload: Value(jsonEncode(payload))),
      );

  Future<void> _runCreate(String opId) =>
      _resumedAfterRateLimit(() => _runCreateSteps(opId));

  Future<void> _runCreateSteps(String opId) async {
    final entry = await _outbox(opId);
    if (entry == null) return;
    final spaceId = entry.spaceId;
    final p = jsonDecode(entry.payload) as Map<String, dynamic>;
    final commitment = base64Decode(p['commitment'] as String);
    try {
      await _api.createSpace(
        spaceId: spaceId,
        defaultChannelId: p['defaultChannelId'] as String,
        key: KeyProofDto(
          commitment: commitment,
          signature: base64Decode(p['signature'] as String),
        ),
        state: base64Decode(p['state'] as String),
        defaultChannelState: base64Decode(p['defaultChannelState'] as String),
      );
    } on SpaceApiException catch (e) {
      // 409 space_exists for our own earlier request = it went through
      // before a crash or a lost answer: the server lists it for us.
      if (e.code != 'space_exists') {
        if (_permanent(e)) await _abandon(entry, spaceId, 1, commitment);
        rethrow;
      }
      final listed = await _api.getSpace(spaceId);
      if (listed.key == null ||
          !constantTimeEquals(listed.key!.commitment, commitment)) {
        await _abandon(entry, spaceId, 1, commitment);
        rethrow;
      }
    }
    _step('create:b');
    final pending = await keys.pending(spaceId, 1);
    if (pending != null) await keys.promote(pending);
    await refresh(spaceId);
    await _sendKeysToOwnDevices(spaceId);
    await _dropOutbox(opId);
  }

  /// Whether the server refused the request for good. 408 and 429 are
  /// "not now": a create or a rotation that is abandoned on a rate limit
  /// would throw away a key (and with it the operation) for a condition
  /// that ends with the request window.
  static bool _permanent(SpaceApiException e) =>
      e.status >= 400 && e.status < 500 && e.status != 408 && e.status != 429;

  /// Whether [e] is the server's "out of requests for this window".
  ///
  /// WHY two shapes: an outbox operation does not only call [SpaceApi]
  /// (which maps every answer to [SpaceApiException]). Sending a key
  /// encrypts for a device, and a device this one has no session with
  /// yet costs one key-bundle request through the app's ApiClient, which
  /// reports a 429 as a raw [DioException]. A companion linked a moment
  /// ago has no sessions at all, so rotating a large space runs out of
  /// requests exactly there. One test for both, used by every outbox
  /// path, so none of them can treat that 429 as "not a rate limit".
  static bool _rateLimited(Object e) =>
      (e is SpaceApiException && e.status == 429) ||
      (e is DioException && e.response?.statusCode == 429);

  /// Runs one outbox operation. Out of requests for this window: the
  /// outbox entry and everything already recorded in it stay, and the
  /// operation goes on by itself in the next window ([resumeOutbox] is
  /// idempotent per entry). Same rule for a create, a channel create and
  /// a rotation, whichever request of the operation was refused.
  Future<T> _resumedAfterRateLimit<T>(Future<T> Function() run) async {
    try {
      return await run();
    } catch (e) {
      if (_rateLimited(e)) _scheduleOutboxResume();
      rethrow;
    }
  }

  /// One automatic [resumeOutbox] after the rate-limit window, so an
  /// operation the server interrupted with 429 does not wait for the next
  /// unrelated event (reconnect, `SpaceChanged`, app start).
  void _scheduleOutboxResume() {
    if (_disposed || _resumeTimer != null) return;
    _resumeTimer = Timer(rateLimitRetryAfter, () {
      _resumeTimer = null;
      unawaited(resumeOutbox().catchError((Object _) {}));
    });
  }

  Future<void> _abandon(
    SpaceOutboxEntry entry,
    String scopeId,
    int epoch,
    List<int> commitment,
  ) async {
    await keys.store.remove(scopeId, epoch, commitment);
    await _dropOutbox(entry.id);
  }

  // -------------------------------------------------------------------------
  // Refresh and reconcile (flow 7, 8)
  // -------------------------------------------------------------------------

  /// `GET /spaces`, then `GET /spaces/{id}` for every listed space; a
  /// locally known space the server no longer lists is a removal.
  ///
  /// The list is a snapshot for ONE identity. A device that becomes a
  /// companion while the pass runs (linking does not reconnect) holds a
  /// list that was answered for the standalone identity it was before:
  /// empty. Reconciling it would mark the spaces the link just brought
  /// (rows from the follow-up sync, keys from the primary's push) as
  /// removed and delete their keys. Such a pass throws
  /// [SpaceSnapshotStale] before it removes anything; the caller syncs
  /// again (SpaceController.sync does).
  ///
  /// [shareWithOwnDevices] false leaves the push to our own devices to
  /// the caller. The app does that (SpaceController.sync): the pass in
  /// here swallows its failure, which is right for a caller without a
  /// retry (a bot), but hid a failed push from the app's retry timer.
  Future<void> refreshAll({bool shareWithOwnDevices = true}) async {
    final identity = selfIdentityId;
    void checkSnapshot() {
      if (selfIdentityId != identity) throw const SpaceSnapshotStale();
    }

    final listed = await _api.listSpaces();
    checkSnapshot();
    final ids = {for (final s in listed) s.spaceId};
    // WHY every listed space and not only those whose summary moved: a
    // channel rename, archive or open-to-private conversion leaves the
    // summary (epochs, versions, role) unchanged, so a client that missed
    // its SpaceChanged event would keep stale channel metadata. One detail
    // fetch per space on reconnect is the price of never missing it.
    // WHY one space's failure does not end the pass: a refresh can throw
    // for a reason local to that space (a pending rotation blocked on a
    // missing key, one failed request). The spaces after it would then keep
    // stale channels (a missed removal from a private channel) and the
    // outbox would not resume. Every space is tried; the first error is
    // reported at the end so the caller still sees the pass was incomplete.
    Object? firstError;
    StackTrace? firstStack;
    for (final s in listed) {
      try {
        await refresh(s.spaceId);
      } catch (e, st) {
        firstError ??= e;
        firstStack ??= st;
      }
    }
    final local = await (_db.select(
      _db.spaces,
    )..where((s) => s.deleted.equals(false))).get();
    for (final row in local) {
      // Checked right before every removal (no await in between): the
      // identity can change at any await of this pass.
      checkSnapshot();
      if (!ids.contains(row.id)) await _markRemoved(row.id);
    }
    await resumeOutbox();
    if (shareWithOwnDevices) {
      try {
        await shareKeysWithOwnDevices();
      } on Object {
        // Best effort: an unserved device is tried again at the next pass,
        // and it asks for its keys itself (requestMissingKeys).
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
  }

  /// Reacts to the hub's `SpaceChanged {spaceId, reason, scopeId?}` by
  /// refetching; the event itself is never trusted.
  Future<void> handleSpaceChanged(Map<String, dynamic> event) async {
    final spaceId = (event['spaceId'] as String?)?.toLowerCase();
    if (spaceId == null) return;
    // Every reason (also `removed` and `deleted`) is confirmed by the
    // refetch: a 404 there is what marks the space removed.
    await refresh(spaceId);
  }

  /// Refetches one space and reconciles keys, state, roster and channels.
  /// Returns null when the space is gone for this identity.
  Future<SpaceDto?> refresh(String spaceId) async {
    final SpaceDto space;
    try {
      space = await _api.getSpace(spaceId);
    } on SpaceApiException catch (e) {
      if (e.status == 404) {
        await _markRemoved(spaceId);
        return null;
      }
      rethrow;
    }
    await _writeSpaceRow(space);
    await _applyKeys(space);
    await _applySpaceState(space);
    await _reconcileChannels(space);
    await _rewrapOwnInvites(space);
    _changes.add(spaceId);
    if ((await _missingWants(space)).isNotEmpty) {
      try {
        await requestMissingKeys(spaceId, space: space);
      } on Object {
        // Asking is best effort; the next event or start asks again.
      }
    }
    if (autoRotate) await _maybeRotate(space);
    return space;
  }

  /// Promotes staged or pending keys the server now lists, drops losers.
  Future<void> _applyKeys(SpaceDto space) async {
    final scopes = <String, KeyDto>{
      if (space.key != null) space.spaceId: space.key!,
      for (final c in space.channels)
        if (c.isMember && c.isPrivate && c.key != null) c.groupId: c.key!,
    };
    for (final e in scopes.entries) {
      await keys.prune(e.key);
      final dto = e.value;
      for (final k in await keys.store.keysOf(e.key)) {
        if (k.epoch != dto.epoch || k.status == SpaceKeyStatus.current) {
          continue;
        }
        if (k.status == SpaceKeyStatus.previous) continue;
        if (!constantTimeEquals(k.commitment, dto.commitment)) continue;
        if (await _verifyKey(space.spaceId, e.key, k.key, dto)) {
          await keys.promote(k);
        }
      }
    }
  }

  Future<void> _applySpaceState(SpaceDto space) async {
    final meta = space.state;
    final row = await localSpace(space.spaceId);
    if (meta == null || row == null || meta.version <= row.stateVersion) {
      return;
    }
    final blob = await _api.getBlob(
      space.spaceId,
      space.spaceId,
      SpaceBlobKind.state,
    );
    if (blob == null) return;
    final outcome = await opener.open(
      spaceId: space.spaceId,
      scopeId: space.spaceId,
      kind: SpaceBlobKind.state,
      blob: blob,
      settings: space.settings,
      storedVersion: row.stateVersion,
    );
    final opened = outcome.blob;
    if (opened == null) {
      if (outcome.error != null) {
        blobErrors['${space.spaceId}/state'] = outcome.error!;
      }
      return;
    }
    blobErrors.remove('${space.spaceId}/state');
    await (_db.update(
      _db.spaces,
    )..where((s) => s.id.equals(space.spaceId))).write(
      SpacesCompanion(
        stateVersion: Value(blob.version),
        stateJson: Value(jsonEncode(opened.content)),
      ),
    );
  }

  Future<void> _reconcileChannels(SpaceDto space) async {
    final readable = <String>{};
    for (final c in space.channels) {
      if (!c.isMember) continue;
      readable.add(c.groupId);
      final conv = await (_db.select(
        _db.conversations,
      )..where((x) => x.id.equals(c.groupId))).getSingleOrNull();
      if (conv == null) {
        await _db
            .into(_db.conversations)
            .insert(
              ConversationsCompanion.insert(
                id: c.groupId,
                type: 'group',
                spaceId: Value(space.spaceId),
                channelVisibility: Value(c.visibility),
                channelArchived: Value(c.archived),
              ),
            );
      } else {
        // A moved group (A13) keeps its conversation id and history.
        await (_db.update(
          _db.conversations,
        )..where((x) => x.id.equals(c.groupId))).write(
          ConversationsCompanion(
            spaceId: Value(space.spaceId),
            channelVisibility: Value(c.visibility),
            channelArchived: Value(c.archived),
          ),
        );
      }
      await _applyChannelState(space, c);
      await (_db.delete(
        _db.backupState,
      )..where((r) => r.key.equals('$lostChannelKeyPrefix${c.groupId}'))).go();
      // Whether this identity manages the channel, for the local canvas
      // edit check (CanvasService.canEdit: a channel manager may write its
      // channel's canvas). Only a UI hint: the server decides on the write
      // and readers check the recorded role. In the key-value table, so no
      // schema version is needed.
      final managerKey = '$channelManagerKeyPrefix${c.groupId}';
      if (c.managers.contains(selfIdentityId)) {
        await _db
            .into(_db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(key: managerKey, value: '1'),
            );
      } else {
        await (_db.delete(
          _db.backupState,
        )..where((r) => r.key.equals(managerKey))).go();
      }
    }
    // Lost channels: history stays, sending is disabled (as built: the
    // conversation is marked archived), keys and canvas of the scope go.
    final local = await (_db.select(
      _db.conversations,
    )..where((x) => x.spaceId.equals(space.spaceId))).get();
    for (final conv in local) {
      if (readable.contains(conv.id)) continue;
      await (_db.update(_db.conversations)..where((x) => x.id.equals(conv.id)))
          .write(const ConversationsCompanion(channelArchived: Value(true)));
      // WHY a separate marker: `channelArchived` alone cannot tell a lost
      // channel from one an admin archived, and a lost channel's retained
      // history must never go into an `ask:` excerpt (search directory).
      // Kept in the key-value table so no schema version is needed.
      await _db
          .into(_db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: '$lostChannelKeyPrefix${conv.id}',
              value: '1',
            ),
          );
      await _forgetScope(conv.id);
    }
  }

  Future<void> _applyChannelState(SpaceDto space, ChannelDto c) async {
    final meta = c.state;
    if (meta == null) return;
    final conv = await (_db.select(
      _db.conversations,
    )..where((x) => x.id.equals(c.groupId))).getSingle();
    if (meta.version <= conv.channelStateVersion) return;
    final blob = await _api.getBlob(
      space.spaceId,
      c.groupId,
      SpaceBlobKind.state,
    );
    if (blob == null) return;
    final outcome = await opener.open(
      spaceId: space.spaceId,
      scopeId: c.groupId,
      kind: SpaceBlobKind.state,
      blob: blob,
      settings: space.settings,
      storedVersion: conv.channelStateVersion,
    );
    final opened = outcome.blob;
    final state = opened == null ? null : ChannelState.fromJson(opened.content);
    if (state == null) {
      if (outcome.error != null) {
        blobErrors['${c.groupId}/state'] = outcome.error!;
      }
      return;
    }
    blobErrors.remove('${c.groupId}/state');
    await (_db.update(
      _db.conversations,
    )..where((x) => x.id.equals(c.groupId))).write(
      ConversationsCompanion(
        title: Value(state.name),
        channelStateVersion: Value(blob.version),
      ),
    );
  }

  Future<void> _forgetScope(String scopeId) async {
    await keys.store.removeScope(scopeId);
    await (_db.delete(
      _db.canvases,
    )..where((c) => c.scopeId.equals(scopeId))).go();
    await (_db.delete(
      _db.canvasVersions,
    )..where((c) => c.scopeId.equals(scopeId))).go();
  }

  /// Flow 8: the space is gone for this identity. Conversations keep their
  /// history and titles and become read-only; keys, canvases, local invites
  /// and pending operations of the space are deleted.
  Future<void> _markRemoved(String spaceId) async {
    final row = await localSpace(spaceId);
    if (row == null) return;
    final convs = await (_db.select(
      _db.conversations,
    )..where((x) => x.spaceId.equals(spaceId))).get();
    for (final c in convs) {
      await _forgetScope(c.id);
    }
    await _forgetScope(spaceId);
    await _db.transaction(() async {
      await (_db.update(_db.spaces)..where((s) => s.id.equals(spaceId))).write(
        const SpacesCompanion(deleted: Value(true), rekeyPending: Value(false)),
      );
      await (_db.update(_db.conversations)
            ..where((x) => x.spaceId.equals(spaceId)))
          .write(const ConversationsCompanion(channelArchived: Value(true)));
      await (_db.delete(
        _db.spaceMembers,
      )..where((m) => m.spaceId.equals(spaceId))).go();
      await (_db.delete(
        _db.spaceInvitesLocal,
      )..where((i) => i.spaceId.equals(spaceId))).go();
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.equals('$spaceInvitesEpochPrefix$spaceId'))).go();
      await (_db.delete(
        _db.spaceOutbox,
      )..where((o) => o.spaceId.equals(spaceId))).go();
    });
    _changes.add(spaceId);
  }

  // -------------------------------------------------------------------------
  // Members, channels, state
  // -------------------------------------------------------------------------

  /// A6: adds an identity (a bot gets only the space row) and sends it the
  /// space key.
  ///
  /// WHY the server is read again before the key leaves (same rule as
  /// [addChannelMember], one rule for every key granted at an admission):
  /// the answer to the add can be late. If another admin removed the
  /// member and finished the rotation in between, "the current key of
  /// this device" is the REPLACEMENT key, and sending it would give the
  /// removed identity exactly what the rotation keeps from it. So the
  /// grant is bound to one server snapshot: the identity is in the roster
  /// and the key is the verified one of the epoch that snapshot lists. A
  /// member that is listed but was not sent a key here (this device does
  /// not hold that epoch yet) asks for it (key request, section 5.4).
  Future<void> addMember(String spaceId, String identityId) async {
    // WHY the identity is taken from the answer (review 15 of 1.5.0): the
    // caller may pass a COMPANION id (a contact saved by its linked
    // device). The server adds the identity that device belongs to, so
    // the roster never lists the id we asked with, and the key was
    // silently not sent.
    final added = await _api.addMember(spaceId, identityId.toLowerCase());
    identityId = added.identityId.toLowerCase();
    final space = await refresh(spaceId);
    if (space == null ||
        !space.members.any((m) => m.deviceId.toLowerCase() == identityId)) {
      return;
    }
    final key = await keys.verified(spaceId, space.keyEpoch);
    if (key != null) await _sendKeys(spaceId, [identityId], [key]);
  }

  /// A7 by an owner or admin; the refresh that follows starts the rotation.
  Future<void> removeMember(String spaceId, String identityId) async {
    await _api.removeMember(spaceId, identityId.toLowerCase());
    await refresh(spaceId);
  }

  /// Adds a space member to a channel (`PUT /groups/{id}/members`): a bot
  /// to any channel, a person to a private one. The caller is a channel
  /// manager, the owner or an admin, on its primary device. Returns the
  /// space as the server lists it after the change (null: gone).
  ///
  /// A private channel has its own key, so the new member is sent the
  /// current one right away, like a member picked at channel create. An
  /// open channel needs nothing: its key derives from the space key every
  /// space member holds. An owner or admin who manages a private channel
  /// without being in it holds no key to send; the new member then asks
  /// the channel's members for it (key request, section 5.4).
  ///
  /// WHY the key is sent only after the server was read AGAIN: the answer
  /// to the add can be late. If another manager removed the member and
  /// rotated the key in between, "the latest key this device holds" is the
  /// REPLACEMENT key, and sending it would hand the removed identity the
  /// very key the rotation keeps from it. So the grant is bound to what
  /// the server says now: the identity is still a member, no rotation is
  /// pending, and the key sent is the one of the listed epoch. In every
  /// other case nothing is sent here: a rotation delivers its key to the
  /// members it sees, and a member without the key asks for it. The check
  /// cannot be atomic with the send (the server never sees keys); a
  /// removal after it is covered by the rotation that removal starts.
  Future<SpaceDto?> addChannelMember(
    String spaceId,
    String groupId,
    String identityId,
  ) async {
    // The identity the server added, like [addMember]. A server before
    // 1.5.0 does not say: the id asked with is used, as before.
    identityId =
        (await _api.addChannelMember(
          groupId,
          identityId.toLowerCase(),
        ))?.toLowerCase() ??
        identityId.toLowerCase();
    final space = await refresh(spaceId);
    final channel = space?.channel(groupId);
    if (channel == null || !channel.isPrivate || channel.rekeyPending) {
      return space;
    }
    final key = await keys.verified(groupId, channel.keyEpoch);
    if (key == null) return space;
    final List<String> members;
    try {
      members = await _api.channelMembers(groupId);
    } on SpaceApiException {
      // Not readable (this manager is not in the channel): no key either.
      return space;
    }
    if (!members.contains(identityId)) return space;
    await _sendKeys(spaceId, [identityId], [key]);
    return space;
  }

  /// Removes a member from a channel (`DELETE /groups/{id}/members/{id}`):
  /// a bot from any channel, a person from a private one. For a private
  /// channel the server marks the key for rotation; the refresh that
  /// follows starts it when this device may rotate. Returns the space as
  /// the server lists it after the change.
  Future<SpaceDto?> removeChannelMember(
    String spaceId,
    String groupId,
    String identityId,
  ) async {
    await _api.removeChannelMember(groupId, identityId.toLowerCase());
    return refresh(spaceId);
  }

  /// A7 for the own identity.
  Future<void> leave(String spaceId) async {
    await _api.removeMember(spaceId, selfIdentityId);
    await _markRemoved(spaceId);
  }

  /// A9: creates a channel with its name (flow 5). Returns the group id.
  Future<String> createChannel(
    String spaceId, {
    required String name,
    String description = '',
    String visibility = 'open',
    List<String> memberIds = const [],
    List<String> botIds = const [],
  }) async {
    final groupId = _uuid();
    final state = ChannelState(name: name, description: description);
    if (state.validate() != null) {
      throw const SpaceServiceException('invalid_state');
    }
    Uint8List scopeKey;
    String keyKind;
    int epoch;
    KeyProofDto? proof;
    if (visibility == 'private') {
      scopeKey = newSpaceKey(_random);
      keyKind = SpaceKeyKind.private;
      epoch = 1;
      final p = await commitSpaceKey(
        scopeKey: scopeKey,
        spaceId: spaceId,
        scopeId: groupId,
        epoch: 1,
        signingKey: await _signingKey(),
      );
      proof = KeyProofDto(commitment: p.commitment, signature: p.signature);
      await keys.store.put(
        _keyRow(groupId, 1, scopeKey, p.commitment, SpaceKeyStatus.pending),
      );
    } else {
      final s = await _sealingKey(spaceId, groupId);
      (scopeKey, keyKind, epoch) = (s.key, s.keyKind, s.epoch);
    }
    final ct = await _seal(
      spaceId: spaceId,
      scopeId: groupId,
      kind: SpaceBlobKind.state,
      keyKind: keyKind,
      keyEpoch: epoch,
      version: 1,
      scopeKey: scopeKey,
      content: state.toJson(),
    );
    final opId = _uuid();
    await _db
        .into(_db.spaceOutbox)
        .insert(
          SpaceOutboxCompanion.insert(
            id: opId,
            spaceId: spaceId,
            kind: 'channel-create',
            payload: jsonEncode({
              'groupId': groupId,
              'visibility': visibility,
              'state': base64Encode(ct),
              'name': state.name,
              // Kept so a stale open-channel seal can be redone (below).
              'description': state.description,
              // The epoch the state was sealed under. A9 checks it for an
              // open channel under the space lock, so a removal that rotates
              // the space key before this entry is sent can never make the
              // server store state sealed under the old key.
              if (visibility != 'private') 'keyEpoch': epoch,
              'members': [for (final m in memberIds) m.toLowerCase()],
              'bots': [for (final b in botIds) b.toLowerCase()],
              if (proof != null) 'commitment': base64Encode(proof.commitment),
              if (proof != null) 'signature': base64Encode(proof.signature),
            }),
            createdAt: _now().toUtc(),
          ),
        );
    _step('channel:a');
    // ONE request stands between the tap and the channel (S2, 1.9.0): the
    // create itself. What followed it in line before (a full refetch of
    // the space, the member list, one encrypted key message per member
    // device, the own devices) now runs behind it, from the same durable
    // outbox entry.
    await _runChannelCreate(opId, defer: true);
    return groupId;
  }

  /// Work that goes on after the call that started it returned.
  final _tails = <Future<void>>{};

  void _later(Future<void> Function() work) {
    late final Future<void> tail;
    tail = Future<void>(() async {
      if (_disposed) return;
      try {
        await work();
      } catch (e) {
        // The outbox entry is still there: the next reconnect, start or
        // rate-limit window finishes it ([resumeOutbox]).
        if (_rateLimited(e)) _scheduleOutboxResume();
      }
    }).whenComplete(() => _tails.remove(tail));
    _tails.add(tail);
  }

  /// Completes when everything deferred so far is done or has failed
  /// (tests; a caller that must know the keys went out).
  Future<void> settled() async {
    while (_tails.isNotEmpty) {
      await Future.wait(_tails.toList());
    }
  }

  Future<void> _runChannelCreate(String opId, {bool defer = false}) =>
      _resumedAfterRateLimit(() => _runChannelCreateSteps(opId, defer: defer));

  /// [defer]: return once the channel exists and is listed locally; the
  /// rest runs behind ([_later]). A resume runs everything in line.
  Future<void> _runChannelCreateSteps(String opId, {bool defer = false}) async {
    final entry = await _outbox(opId);
    if (entry == null) return;
    final spaceId = entry.spaceId;
    final p = jsonDecode(entry.payload) as Map<String, dynamic>;
    final groupId = p['groupId'] as String;
    final private = p['visibility'] == 'private';
    final commitment = private ? base64Decode(p['commitment'] as String) : null;
    // Created by an earlier run that did not get to finish the rest.
    final resumed = p['created'] == true;
    for (var round = 0; p['created'] != true; round++) {
      try {
        await _api.createChannel(
          spaceId,
          groupId: groupId,
          visibility: p['visibility'] as String,
          state: base64Decode(p['state'] as String),
          memberDeviceIds: [for (final m in p['members'] as List) m as String],
          botDeviceIds: [for (final b in p['bots'] as List) b as String],
          key: private
              ? KeyProofDto(
                  commitment: commitment!,
                  signature: base64Decode(p['signature'] as String),
                )
              : null,
          keyEpoch: private ? null : p['keyEpoch'] as int?,
        );
        break;
      } on SpaceApiException catch (e) {
        if (!private && e.code == 'stale_key_epoch') {
          // Sealed under a space key that was rotated meanwhile: reseal
          // with the current key and retry. Without a newer key yet the
          // entry stays in the outbox (never dropped as permanent) and is
          // retried when the new key has arrived.
          if (round >= 2 || !await _resealChannelCreate(opId, p)) rethrow;
          continue;
        }
        await _channelCreateFailed(e, opId, spaceId, groupId, commitment);
        break;
      }
    }
    await _channelVisible(opId, spaceId, groupId, p, private, resumed: resumed);
    if (defer) {
      _later(() => _channelDistribute(opId, spaceId, groupId, p, private));
    } else {
      await _channelDistribute(opId, spaceId, groupId, p, private);
    }
  }

  /// Reseals the `state` of a pending open-channel create with the current
  /// space key. False when no newer key than the sealed one is known.
  Future<bool> _resealChannelCreate(String opId, Map<String, dynamic> p) async {
    final spaceId = (await _outbox(opId))?.spaceId;
    if (spaceId == null) return false;
    final groupId = p['groupId'] as String;
    final k = await _sealingKey(spaceId, groupId);
    final sealed = p['keyEpoch'] as int?;
    if (sealed != null && k.epoch <= sealed) return false;
    final state = ChannelState(
      name: p['name'] as String,
      description: p['description'] as String? ?? '',
    );
    final ct = await _seal(
      spaceId: spaceId,
      scopeId: groupId,
      kind: SpaceBlobKind.state,
      keyKind: k.keyKind,
      keyEpoch: k.epoch,
      version: 1,
      scopeKey: k.key,
      content: state.toJson(),
    );
    p['state'] = base64Encode(ct);
    p['keyEpoch'] = k.epoch;
    await _savePayload(opId, p);
    return true;
  }

  Future<void> _channelCreateFailed(
    SpaceApiException e,
    String opId,
    String spaceId,
    String groupId,
    List<int>? commitment,
  ) async {
    final ours =
        e.code == 'channel_exists' &&
        (await _api.getSpace(spaceId)).channel(groupId) != null;
    if (ours) return;
    if (_permanent(e)) {
      if (commitment != null) {
        await keys.store.remove(groupId, 1, commitment);
      }
      await _dropOutbox(opId);
    }
    throw e;
  }

  /// The server has the channel: it is listed here at once, with its name
  /// and (private) its key, so the creator can open it and write. Local
  /// work only, no request.
  Future<void> _channelVisible(
    String opId,
    String spaceId,
    String groupId,
    Map<String, dynamic> p,
    bool private, {
    bool resumed = false,
  }) async {
    _step('channel:b');
    final row = ConversationsCompanion.insert(
      id: groupId,
      type: 'group',
      title: Value(p['name'] as String),
      spaceId: Value(spaceId),
      channelVisibility: Value(p['visibility'] as String),
      channelStateVersion: const Value(1),
    );
    if (resumed) {
      // A retry of the key distribution: the channel was listed by the
      // run that created it and may have been renamed, switched or
      // synced since. The payload is what the CREATE said; writing it
      // again put the first name and state version 1 back, and they
      // stayed when this retry failed before its refetch (review 3 of
      // 1.9.0). Only a row that is missing is restored.
      await _db
          .into(_db.conversations)
          .insert(row, mode: InsertMode.insertOrIgnore);
    } else {
      await _db.into(_db.conversations).insertOnConflictUpdate(row);
    }
    if (private) {
      // The server stored this key's commitment with the create: it is
      // the channel's key from now on, before anybody else has it.
      final pending = await keys.pending(groupId, 1);
      if (pending != null) await keys.promote(pending);
      if (p['created'] != true) {
        p['created'] = true;
        await _savePayload(opId, p);
      }
    } else {
      // Nothing of an open channel is left to deliver.
      await _dropOutbox(opId);
    }
    if (!_changes.isClosed) _changes.add(spaceId);
  }

  /// What the creator does not wait for: the refetch of the space and,
  /// for a private channel, its key for the picked members and the own
  /// devices. Members see the channel through `SpaceChanged` and ask for
  /// a key they miss, so a key that arrives a moment later costs nothing.
  Future<void> _channelDistribute(
    String opId,
    String spaceId,
    String groupId,
    Map<String, dynamic> p,
    bool private,
  ) async {
    _step('channel:c');
    if (!private) {
      await refresh(spaceId);
      return;
    }
    // WHY also the promoted key, and why the outbox entry stays until the
    // key went out: the key is promoted before it is distributed. A 429
    // or a lost connection in the middle of the distribution leaves the
    // channel created and the key promoted; a retry that looked only for
    // a PENDING key found none, skipped the distribution and dropped the
    // entry, and the picked members never got the key. Same recovery as a
    // rotation ([_finishRotation]): the key is found again by its
    // commitment, and `delivered` in the payload names who has it.
    final commitment = base64Decode(p['commitment'] as String);
    final pending = await keys.pending(groupId, 1);
    final key = pending ?? await keys.verified(groupId, 1);
    if (pending != null) await keys.promote(pending);
    final space = await refresh(spaceId);
    final channel = space?.channel(groupId);
    if (key != null &&
        channel != null &&
        constantTimeEquals(key.commitment, commitment)) {
      // People and bots are two lists in the payload (the server admits
      // them by different rules); both hold the channel and need its key.
      final picked = {
        for (final m in p['members'] as List? ?? const []) m as String,
        for (final b in p['bots'] as List? ?? const []) b as String,
      };
      // Bound to what the server lists NOW, like every key granted at an
      // admission ([addMember]): a retry can run long after the create,
      // and a member removed since must not be sent the key. A channel
      // that was rotated meanwhile got its new key from that rotation;
      // the old one then only goes to this identity's own devices.
      var listed = const <String>{};
      if (channel.isPrivate && !channel.rekeyPending && channel.keyEpoch == 1) {
        try {
          listed = {
            for (final m in await _api.channelMembers(groupId)) m.toLowerCase(),
          };
        } on SpaceApiException catch (e) {
          // WHY only a definitive refusal counts as "left the channel": a
          // timeout, a lost connection or a 5xx says nothing about the
          // membership. Treating it as a loss dropped the outbox entry
          // below, and the picked members and bots never got their first
          // key. A transient failure keeps the entry ([resumeOutbox]).
          if (!_permanent(e)) rethrow;
          // Not readable any more: this identity left the channel, or the
          // channel is gone.
        }
      }
      await _deliverKey(opId, spaceId, p, [
        selfIdentityId,
        ...picked.where(listed.contains),
      ], key);
    }
    await _dropOutbox(opId);
    if (key != null) await _serveOwnDevicesAfter([key]);
  }

  /// Edits the space state (owner/admin). [edit] gets the newest verified
  /// state and is re-applied after a `version_conflict` (field-level edits),
  /// at most 3 times.
  Future<SpaceState> setState(
    String spaceId,
    SpaceState Function(SpaceState current) edit,
  ) async {
    for (var round = 0; round < 3; round++) {
      final row = await localSpace(spaceId);
      final current = await spaceState(spaceId);
      if (row == null || current == null) {
        throw const SpaceServiceException('missing_key');
      }
      final next = edit(current);
      if (next.validate() != null) {
        throw const SpaceServiceException('invalid_state');
      }
      final k = await _sealingKey(spaceId, spaceId);
      final version = row.stateVersion + 1;
      final ct = await _seal(
        spaceId: spaceId,
        scopeId: spaceId,
        kind: SpaceBlobKind.state,
        keyKind: k.keyKind,
        keyEpoch: k.epoch,
        version: version,
        scopeKey: k.key,
        content: next.toJson(),
      );
      try {
        await _api.putBlob(
          spaceId,
          spaceId,
          SpaceBlobKind.state,
          baseVersion: row.stateVersion,
          keyEpoch: k.epoch,
          keyKind: k.keyKind,
          ciphertext: ct,
        );
      } on SpaceApiException catch (e) {
        if (e.code == 'version_conflict') {
          await refresh(spaceId);
          continue;
        }
        throw SpaceServiceException(e.code, e);
      }
      await (_db.update(_db.spaces)..where((s) => s.id.equals(spaceId))).write(
        SpacesCompanion(
          stateVersion: Value(version),
          stateJson: Value(jsonEncode(next.toJson())),
        ),
      );
      _changes.add(spaceId);
      return next;
    }
    throw const SpaceServiceException('conflict');
  }

  /// The newest verified `state` of a channel and its version. Throws
  /// when it cannot be read: editing a state that cannot be verified would
  /// overwrite fields nobody saw.
  ///
  /// The space (scope metadata) and the blob come from two requests, and a
  /// visibility conversion can commit between them. WHY the kinds are
  /// compared before anything is opened or sealed: with the metadata of
  /// BEFORE the conversion ("open") and the blob of AFTER it (sealed under
  /// the private key, which a concurrent refresh may already have promoted
  /// locally), the edit would open the private state and seal it again
  /// under the OPEN key. The server refuses that write, but it has received
  /// a ciphertext every holder of the open key can read. On disagreement
  /// the pair is read again; a pair that never agrees is a `conflict` and
  /// nothing is sealed.
  Future<({ChannelState state, int version, String visibility})>
  _currentChannelState(String spaceId, String groupId) async {
    for (var read = 0; read < 3; read++) {
      final space = await _api.getSpace(spaceId);
      final c = space.channel(groupId);
      if (c == null) throw const SpaceServiceException('not_allowed');
      final blob = await _api.getBlob(spaceId, groupId, SpaceBlobKind.state);
      if (blob == null) throw const SpaceServiceException('blob_unreadable');
      final expected = c.isPrivate ? SpaceKeyKind.private : SpaceKeyKind.open;
      if (blob.keyKind != expected) continue;
      final outcome = await opener.open(
        spaceId: spaceId,
        scopeId: groupId,
        kind: SpaceBlobKind.state,
        blob: blob,
        settings: space.settings,
      );
      final opened = outcome.blob;
      final state = opened == null
          ? null
          : ChannelState.fromJson(opened.content);
      if (state == null) {
        if (outcome.missingKey) {
          throw const SpaceServiceException('missing_key');
        }
        throw SpaceServiceException(
          'blob_${outcome.error?.name ?? 'unreadable'}',
        );
      }
      // The visibility of the SAME server answer the state was verified
      // against, and the kind of key the blob itself names: the caller
      // seals its edit under the key of this visibility.
      return (
        state: state,
        version: blob.version,
        visibility: c.isPrivate ? 'private' : 'open',
      );
    }
    throw const SpaceServiceException('conflict');
  }

  /// Edits a channel's own `state` blob (a channel manager), same retry rule
  /// as [setState].
  Future<ChannelState> setChannelState(
    String spaceId,
    String groupId,
    ChannelState Function(ChannelState current) edit,
  ) async {
    for (var round = 0; round < 3; round++) {
      final conv = await (_db.select(
        _db.conversations,
      )..where((x) => x.id.equals(groupId))).getSingleOrNull();
      if (conv == null || conv.spaceId != spaceId) {
        throw const SpaceServiceException('not_allowed');
      }
      // WHY the verified blob and not the local title: the state also holds
      // the description (and future fields); an edit built from the title
      // alone would silently clear them, also on a conflict retry.
      final current = await _currentChannelState(spaceId, groupId);
      final next = edit(current.state);
      if (next.validate() != null) {
        throw const SpaceServiceException('invalid_state');
      }
      // WHY not the cached visibility of the local row: a device that
      // missed a conversion would seal a private channel's state under the
      // open key (readable by every space member who gets the ciphertext,
      // unreadable for the channel). The server's current answer decides,
      // and the server checks the kind again under its lock (`keyKind`).
      final k = await _sealingKey(
        spaceId,
        groupId,
        visibility: current.visibility,
      );
      final base = current.version;
      final version = base + 1;
      final ct = await _seal(
        spaceId: spaceId,
        scopeId: groupId,
        kind: SpaceBlobKind.state,
        keyKind: k.keyKind,
        keyEpoch: k.epoch,
        version: version,
        scopeKey: k.key,
        content: next.toJson(),
      );
      try {
        await _api.putBlob(
          spaceId,
          groupId,
          SpaceBlobKind.state,
          baseVersion: base,
          keyEpoch: k.epoch,
          keyKind: k.keyKind,
          ciphertext: ct,
        );
      } on SpaceApiException catch (e) {
        // A stale epoch or kind: the channel was rotated or converted
        // between the read and the write; read again.
        if (e.code == 'version_conflict' || e.code == 'stale_key_epoch') {
          await refresh(spaceId);
          continue;
        }
        throw SpaceServiceException(e.code, e);
      }
      await (_db.update(
        _db.conversations,
      )..where((x) => x.id.equals(groupId))).write(
        ConversationsCompanion(
          title: Value(next.name),
          channelStateVersion: Value(version),
        ),
      );
      _changes.add(spaceId);
      return next;
    }
    throw const SpaceServiceException('conflict');
  }

  /// Seals [content] as [version] of the [kind] blob of [scopeId] with the
  /// key that seals new blobs of that scope now, signed by this device.
  /// For the canvas editor (canvas_service.dart, S19); throws
  /// [SpaceServiceException] `missing_key` or `not_allowed` (the channel is
  /// not on this device).
  ///
  /// The key kind comes from the server's CURRENT visibility of the
  /// channel, never from the cached row (see [setChannelState]); the caller
  /// passes [keyKind] of the result to the A19 write.
  Future<({Uint8List ciphertext, int keyEpoch, String keyKind})> sealScopeBlob({
    required String spaceId,
    required String scopeId,
    required String kind,
    required int version,
    required Map<String, dynamic> content,
  }) async {
    String? visibility;
    if (scopeId != spaceId) {
      final conv = await (_db.select(
        _db.conversations,
      )..where((x) => x.id.equals(scopeId))).getSingleOrNull();
      if (conv == null || conv.spaceId != spaceId) {
        throw const SpaceServiceException('not_allowed');
      }
      final SpaceDto space;
      try {
        space = await _api.getSpace(spaceId);
      } on SpaceApiException catch (e) {
        throw SpaceServiceException(e.code, e);
      }
      final channel = space.channel(scopeId);
      if (channel == null) throw const SpaceServiceException('not_allowed');
      visibility = channel.isPrivate ? 'private' : 'open';
    }
    final k = await _sealingKey(spaceId, scopeId, visibility: visibility);
    final ct = await _seal(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: kind,
      keyKind: k.keyKind,
      keyEpoch: k.epoch,
      version: version,
      scopeKey: k.key,
      content: content,
    );
    return (ciphertext: ct, keyEpoch: k.epoch, keyKind: k.keyKind);
  }

  /// Flow 6: open <-> private through the staged rekey.
  Future<RotationResult> setVisibility(
    String spaceId,
    String groupId,
    String visibility,
  ) => rotateKey(spaceId, scopeId: groupId, targetVisibility: visibility);

  // -------------------------------------------------------------------------
  // Invites and join (flow 3)
  // -------------------------------------------------------------------------

  /// A14: a new invite link carrying the current space key.
  Future<SpaceInviteLink> createInvite(
    String spaceId, {
    DateTime? expiresAt,
    int? maxUses,
    bool allowBots = false,
  }) async {
    final row = await localSpace(spaceId);
    final k = await keys.current(spaceId);
    if (row == null || k == null || k.epoch != row.keyEpoch) {
      throw const SpaceServiceException('missing_key');
    }
    // Derived from the identity key when this device holds it: the other
    // devices of the identity can then copy and re-wrap this invite too.
    final seed = await _identitySeed?.call();
    final link = seed == null
        ? SpaceInviteLink.generate(_random)
        : await SpaceInviteLink.derived(seed, _random);
    final wrapped = await _wrapGrant(link.secret, spaceId, k);
    try {
      await _api.createInvite(
        spaceId,
        inviteId: link.inviteId,
        authTokenHash: inviteAuthTokenHash(
          await deriveInviteAuthToken(link.secret),
        ),
        wrappedKey: wrapped,
        keyEpoch: k.epoch,
        expiresAt: expiresAt,
        maxUses: maxUses,
        allowBots: allowBots,
      );
    } on SpaceApiException catch (e) {
      throw SpaceServiceException(e.code, e);
    }
    await _db
        .into(_db.spaceInvitesLocal)
        .insert(
          SpaceInvitesLocalCompanion.insert(
            inviteId: link.inviteId,
            spaceId: spaceId,
            secret: link.secret,
            keyEpoch: k.epoch,
            createdAt: _now().toUtc(),
            expiresAt: Value(expiresAt),
          ),
        );
    return link;
  }

  Future<Uint8List> _wrapGrant(
    List<int> secret,
    String spaceId,
    StoredSpaceKey key,
  ) async {
    // The grant names the IDENTITY as inviter, so it must carry the
    // identity's signing key: the joiner pins this pair as its trust root
    // and checks the space key signature (made by whichever device rotated
    // last) and every companion's device list against it. On a companion
    // that is the key pinned for its primary at linking, NOT the
    // companion's own key: pairing that with the primary's id would make
    // the joiner reject a primary-signed space as `key_unverified`.
    final pub = await _signers.signingKeyOf(selfIdentityId);
    if (pub == null) throw const SpaceServiceException('missing_key');
    return wrapInviteGrant(
      secret: secret,
      spaceId: spaceId,
      keyEpoch: key.epoch,
      grant: SpaceInviteGrant(
        spaceKey: key.key,
        inviterId: selfIdentityId,
        inviterSigningKey: Uint8List.fromList(pub),
      ),
    );
  }

  /// The link of an invite of this identity, or null when this device
  /// cannot rebuild it: a random-secret invite made on another device
  /// (apps before 1.5.0, or a device that had no identity key yet), or a
  /// derived one while this device has no identity key.
  Future<SpaceInviteLink?> inviteLink(
    String inviteId, {
    required String createdBy,
  }) async {
    final local = await (_db.select(
      _db.spaceInvitesLocal,
    )..where((i) => i.inviteId.equals(inviteId))).getSingleOrNull();
    if (local != null) {
      return SpaceInviteLink(inviteId: inviteId, secret: local.secret);
    }
    if (createdBy.toLowerCase() != selfIdentityId ||
        !isDerivedInviteId(inviteId)) {
      return null;
    }
    final seed = await _identitySeed?.call();
    return seed == null ? null : SpaceInviteLink.ofIdentity(seed, inviteId);
  }

  /// Secrets of the derived invites of this identity that the server lists
  /// for [spaceId] (not revoked; only stale ones with [staleOnly]), by
  /// invite id. Empty without the identity key. One request.
  Future<Map<String, List<int>>> _derivedInviteSecrets(
    String spaceId, {
    bool staleOnly = false,
  }) async {
    final seed = await _identitySeed?.call();
    if (seed == null) return const {};
    final self = selfIdentityId;
    return {
      for (final i in await _api.listInvites(spaceId))
        if (!i.revoked &&
            i.createdBy.toLowerCase() == self &&
            isDerivedInviteId(i.inviteId) &&
            (!staleOnly || i.stale))
          i.inviteId: await deriveInviteSecret(
            identitySeed: seed,
            inviteId: i.inviteId,
          ),
    };
  }

  /// After a rotation the invites of this identity are stale until a device
  /// of it re-wraps them under the new key (A15, section 5.3).
  Future<void> _rewrapOwnInvites(SpaceDto space) async {
    if (space.rekeyPending) return;
    await _rewrapLocalInvites(space);
    await _rewrapDerivedInvites(space);
  }

  /// Derived invites, whichever own device made them (review 12): the
  /// rotation may have been done by another member, or by an own device
  /// that had no identity key, while the creating device is away.
  ///
  /// WHY a marker per space and epoch: the pass needs the server's invite
  /// list, and a request on every refresh would eat the API budget of a
  /// rotation (plan F3). The epoch is recorded only when the list was read
  /// with the identity key at hand and every stale invite was dealt with,
  /// so a failed or keyless pass runs again at the next refresh.
  Future<void> _rewrapDerivedInvites(SpaceDto space) async {
    if (_identitySeed == null) return;
    final markerKey = '$spaceInvitesEpochPrefix${space.spaceId}';
    final marker = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(markerKey))).getSingleOrNull();
    if (marker?.value == '${space.keyEpoch}') return;
    final k = await keys.verified(space.spaceId, space.keyEpoch);
    if (k == null) return;
    try {
      if (await _identitySeed.call() == null) return;
      final stale = await _derivedInviteSecrets(space.spaceId, staleOnly: true);
      for (final e in stale.entries) {
        try {
          await _api.rewrapInvite(
            space.spaceId,
            e.key,
            wrappedKey: await _wrapGrant(e.value, space.spaceId, k),
            keyEpoch: k.epoch,
          );
        } on SpaceApiException catch (x) {
          // Gone meanwhile (revoked on another device): nothing to do.
          if (x.code != 'invite_not_found') return;
        }
      }
    } on Object {
      // Best effort inside a refresh; no marker, so the next one retries.
      return;
    }
    await _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: markerKey,
            value: '${space.keyEpoch}',
          ),
        );
  }

  Future<void> _rewrapLocalInvites(SpaceDto space) async {
    // Random-secret invites can only be re-wrapped where the secret is:
    // on the device that created them, a companion included.
    final k = await keys.verified(space.spaceId, space.keyEpoch);
    if (k == null) return;
    final stale =
        await (_db.select(_db.spaceInvitesLocal)..where(
              (i) =>
                  i.spaceId.equals(space.spaceId) &
                  i.keyEpoch.isSmallerThanValue(space.keyEpoch),
            ))
            .get();
    for (final invite in stale) {
      try {
        await _api.rewrapInvite(
          space.spaceId,
          invite.inviteId,
          wrappedKey: await _wrapGrant(invite.secret, space.spaceId, k),
          keyEpoch: k.epoch,
        );
      } on SpaceApiException catch (e) {
        if (e.code == 'invite_not_found') {
          await (_db.delete(
            _db.spaceInvitesLocal,
          )..where((i) => i.inviteId.equals(invite.inviteId))).go();
        }
        continue;
      }
      await (_db.update(_db.spaceInvitesLocal)
            ..where((i) => i.inviteId.equals(invite.inviteId)))
          .write(SpaceInvitesLocalCompanion(keyEpoch: Value(k.epoch)));
    }
  }

  /// Opens the grant of [link] and verifies the key it carries; shared by
  /// preview and join.
  Future<
    ({
      SpaceInviteLink link,
      Uint8List authToken,
      InvitePreviewDto preview,
      SpaceInviteGrant grant,
    })
  >
  _openInvite(String text) async {
    final link = SpaceInviteLink.parse(text);
    if (link == null) throw const SpaceServiceException('invalid_link');
    final authToken = await deriveInviteAuthToken(link.secret);
    final InvitePreviewDto preview;
    try {
      preview = await _api.previewInvite(link.inviteId, authToken);
    } on SpaceApiException catch (e) {
      throw SpaceServiceException(e.code, e);
    }
    final grant = await unwrapInviteGrant(
      secret: link.secret,
      spaceId: preview.spaceId,
      keyEpoch: preview.keyEpoch,
      wrappedKey: preview.wrappedKey,
    );
    if (grant == null || preview.key.epoch != preview.keyEpoch) {
      throw const SpaceServiceException('invite_not_found');
    }
    // The link secret is the joiner's only trust root: the inviter's
    // signing key comes from inside the grant, never from the server.
    _signers.pinGrant(grant.inviterId, grant.inviterSigningKey);
    if (!await _verifyKey(
      preview.spaceId,
      preview.spaceId,
      grant.spaceKey,
      preview.key,
    )) {
      throw const SpaceServiceException('key_unverified');
    }
    return (link: link, authToken: authToken, preview: preview, grant: grant);
  }

  Future<SpaceState?> _openPreviewState(
    InvitePreviewDto preview,
    Uint8List spaceKey,
  ) async {
    final blob = preview.state;
    if (blob == null || blob.keyKind != SpaceKeyKind.space) return null;
    if (blob.keyEpoch != preview.keyEpoch) return null;
    final signer = await _signers.resolve(blob.updatedBy);
    final result = await openSpaceBlobChecked(
      scopeKey: spaceKey,
      aad: SpaceBlobAad(
        spaceId: preview.spaceId,
        scopeId: preview.spaceId,
        kind: SpaceBlobKind.state,
        keyKind: blob.keyKind,
        keyEpoch: blob.keyEpoch,
        version: blob.version,
      ),
      ciphertext: blob.ciphertext,
      signingKeyOf: (id) async =>
          id == blob.updatedBy ? signer.signingKey : null,
      expectedAuthor: blob.updatedBy,
      authorRole: blob.authorRole,
    );
    final opened = result.blob;
    return opened == null ? null : SpaceState.fromJson(opened.content);
  }

  /// A16 preview: space name and member count before joining.
  Future<SpaceJoinPreview> previewInvite(String link) async {
    final o = await _openInvite(link);
    return SpaceJoinPreview(
      spaceId: o.preview.spaceId,
      memberCount: o.preview.memberCount,
      inviterId: o.grant.inviterId,
      state: await _openPreviewState(o.preview, o.grant.spaceKey),
    );
  }

  /// Flow 3: joins with a link. Works from an empty identity store with
  /// every other member offline: the link carries the CURRENT key (a stale
  /// invite answers 404), the server holds every name blob, and signers are
  /// resolved from the grant or the server's signed key bundles.
  Future<SpaceJoinResult> joinByLink(String link) async {
    final o = await _openInvite(link);
    final spaceId = o.preview.spaceId;
    final JoinSpaceDto joined;
    try {
      joined = await _api.joinSpace(o.link.inviteId, o.authToken);
    } on SpaceApiException catch (e) {
      throw SpaceServiceException(e.code, e);
    }
    // The join answer must name the key we verified, else the server raced
    // a rotation between preview and join: the grant is not the key then.
    if (joined.keyEpoch != o.preview.keyEpoch ||
        !constantTimeEquals(joined.key.commitment, o.preview.key.commitment)) {
      throw const SpaceServiceException('key_unverified');
    }
    await keys.promote(
      _keyRow(
        spaceId,
        joined.keyEpoch,
        o.grant.spaceKey,
        joined.key.commitment,
        SpaceKeyStatus.current,
      ),
    );
    final space = await refresh(spaceId);
    if (space == null) throw const SpaceServiceException('space_not_found');
    await _sendKeysToOwnDevices(spaceId);
    return SpaceJoinResult(
      spaceId: spaceId,
      channels: await channels(spaceId),
      keyState: await keyState(spaceId),
      state: await spaceState(spaceId),
    );
  }

  // -------------------------------------------------------------------------
  // Key messages (section 5.4)
  // -------------------------------------------------------------------------

  Future<List<String>> _capableDevices(String identityId) async {
    final devices = await _devicesOf(identityId);
    final others = [
      for (final d in devices)
        if (d.toLowerCase() != selfDeviceId) d.toLowerCase(),
    ];
    if (others.isEmpty) return const [];
    return _caps.withCapability(others, capabilitySpaces);
  }

  /// Sends [list] to every capable device of [identities]. This is the only
  /// function that sends `space-key` to members; WHO may get one is decided
  /// by the sender and the server, not here (see [HubSpaceControlSender]):
  ///
  /// - The devices come from the STORED device lists ([_devicesOf]). A
  ///   stored list can be behind (the member revoked a device since), so
  ///   every key for another member goes through the hub's identity-bound
  ///   relay, which delivers only while the device is in that member's
  ///   list as the server has it at that moment. A refused device
  ///   ([NotIdentityDevice]) is skipped. On an old server only the primary
  ///   gets the key ([IdentityRelayUnsupported] for a companion).
  /// - Own devices go through the checked own-device relay.
  ///
  /// WHY there is no "refresh the lists first" step any more: it was a
  /// second, weaker gate that every caller had to remember (it was missing
  /// on two of three rotation paths), it treated a list the server did not
  /// serve as confirmed, and it cost one request per member against a
  /// budget of 100 per minute. The relay check is made by the party that
  /// knows the current list, at the moment of delivery, for every caller.
  ///
  /// ONE capability query for the whole pass (the API takes 256 ids per
  /// call), not one per member.
  ///
  /// [onDelivered] is called after all devices of an identity were tried,
  /// so a rotation can record its progress ([_deliverKey]).
  ///
  /// What "delivered" does NOT promise, and who covers it (review 8):
  /// a device that was skipped here (capability not published yet, key
  /// bundle missing, refused by the server) holds no key afterwards.
  /// - Our OWN devices are tracked per device, scope and epoch by
  ///   [shareKeysWithOwnDevices]; every operation that makes a key current
  ///   ends with such a pass ([_serveOwnDevicesNow]), and a pass that left
  ///   a device unserved is repeated ([ownShareIncomplete],
  ///   [onOwnDevicesUnserved]).
  /// - A device of ANOTHER member is served by that member's own devices
  ///   the same way, and asks for the key itself ([requestMissingKeys]).
  ///   This side keeps no per-device list for other identities: it has no
  ///   verified view of their devices to retry against (plan.md, F1/F2).
  Future<void> _sendKeys(
    String spaceId,
    Iterable<String> identities,
    List<StoredSpaceKey> list, {
    Future<void> Function(String identity)? onDelivered,
  }) async {
    if (list.isEmpty) return;
    // Who "we" are for this pass, read before the first await: the keys in
    // [list] were collected under this identity (see [_sendOwn]).
    final self = selfIdentityId;
    final body = SpaceKeyPayload(
      spaceId: spaceId,
      keys: [
        for (final k in list)
          SpaceKeyEntry(
            scopeId: k.scopeId,
            epoch: k.epoch,
            key: k.key,
            commitment: k.commitment,
          ),
      ],
    ).encode();
    final targets = <String, List<String>>{};
    for (final identity in {for (final i in identities) i.toLowerCase()}) {
      targets[identity] = [
        for (final d in await _devicesOf(identity))
          if (d.toLowerCase() != selfDeviceId) d.toLowerCase(),
      ];
    }
    final all = {for (final devices in targets.values) ...devices};
    final capable = all.isEmpty
        ? const <String>{}
        : (await _caps.withCapability(all, capabilitySpaces)).toSet();
    for (final MapEntry(key: identity, value: devices) in targets.entries) {
      // An own device whose send could not even be encrypted (no key
      // bundle right now): the identity is not recorded as delivered, so
      // a resumed operation sends to our devices again.
      var retry = false;
      for (final device in devices) {
        if (!capable.contains(device)) continue;
        try {
          if (identity == self) {
            // Not accepted: no longer our device, or we are no longer
            // that identity. No marker, nothing to retry for it.
            if (!await _sendOwn(device, self, body)) continue;
            for (final k in list) {
              (_ownAccepted[base64Encode(k.commitment)] ??= {}).add(device);
            }
          } else {
            await _sender.send(
              deviceId: device,
              toIdentity: identity,
              type: spaceKeyType,
              body: body,
            );
          }
        } on NotOwnDevice {
          // The server no longer counts this device as ours (revoked, our
          // stored list is behind): it gets no key, and the operation that
          // sends (create, join) must not fail over it.
        } on OwnDeviceRelayUnsupported {
          // An old server: no key leaves through an unchecked relay. The
          // own devices ask for it (requestMissingKeys).
        } on SpaceControlUndelivered {
          // No key bundle for that own device right now: the next
          // shareKeysWithOwnDevices pass serves it (no marker is written).
          retry = true;
        } on NotIdentityDevice {
          // The server no longer has this device in the member's list
          // (revoked since our stored copy): nothing was stored for it.
        } on IdentityRelayUnsupported {
          // An old server cannot check a member's companion: it gets the
          // key from its own primary, or asks for it.
        }
      }
      if (!retry) await onDelivered?.call(identity);
    }
  }

  /// Sends the key [pending] of the outbox operation [opId] (a rotation,
  /// or the first key of a private channel) to the members in
  /// [identities] that were not sent it yet, and records each served
  /// identity in the outbox payload (`delivered`).
  ///
  /// WHY the progress is stored: a rotation that is interrupted (crash,
  /// 429, lost connection) is resumed from the outbox. Without it every
  /// resume sent the key to ALL members again; with the API budget of 100
  /// requests per minute a retry of a large space could cost as much as
  /// the attempt that failed and never get further. `recipients` keeps
  /// its meaning (who MAY hold the key, only grows, checked at commit);
  /// `delivered` is only "no need to send again". All three rotation
  /// paths (first distribution, members added during the rotation,
  /// recovery after a crash behind the commit) send through here.
  Future<void> _deliverKey(
    String opId,
    String spaceId,
    Map<String, dynamic> p,
    Iterable<String> identities,
    StoredSpaceKey pending,
  ) async {
    final delivered = {
      for (final d in p['delivered'] as List? ?? const []) d as String,
    };
    await _sendKeys(
      spaceId,
      [
        for (final i in identities)
          if (!delivered.contains(i.toLowerCase())) i,
      ],
      [pending],
      onDelivered: (identity) async {
        delivered.add(identity);
        p['delivered'] = delivered.toList();
        await _savePayload(opId, p);
      },
    );
  }

  /// The verified keys of [spaceId] this device holds: the space key and the
  /// key of every private channel it is in. Only `current` keys, so a
  /// staged or pending key is never passed on (section 5.4).
  ///
  /// WHY a missing space key does not end the list (review 3 of 1.6.0): a
  /// private channel key is generated on its own. A linked device that
  /// still waits for the space key can create a private channel; its key
  /// then exists only here, and a list that stopped at the missing space
  /// key let this device be deleted without a hand-over and without the
  /// warning.
  Future<List<StoredSpaceKey>> _heldKeys(String spaceId) async {
    final k = await keys.current(spaceId);
    final list = [?k];
    for (final c in await channels(spaceId)) {
      if (c.visibility != 'private') continue;
      final ck = await keys.current(c.groupId);
      if (ck != null) list.add(ck);
    }
    return list;
  }

  /// Sends a `space-key` [body] to our own [device] as a key of
  /// [identity], the identity this device had when it COLLECTED the keys
  /// in the body. Returns whether the message was sent.
  ///
  /// WHY the identity is a parameter and never read at the send (review
  /// 15 of 1.5.0): a pass awaits the network (list refresh, capability
  /// query) between collecting the keys and sending them. If this device
  /// and the recipient both moved to another identity meanwhile, "our
  /// identity now" names the new one, the hub's named relay (both devices
  /// in the named identity) agrees, and keys of the previous identity's
  /// spaces arrive on a device of the new one. With the captured identity
  /// the check here fails first, and the relay would refuse it too. The
  /// check runs inside the send queue, where list changes are applied, so
  /// nothing moves between it and the encryption (same rule as
  /// IdentityKeySync).
  Future<bool> _sendOwn(String device, String identity, String body) async {
    Future<bool> stillOwn() async =>
        selfIdentityId == identity &&
        _ownOtherDevices(await _devicesOf(identity)).contains(device) &&
        selfIdentityId == identity;
    final sender = _sender;
    if (sender is GuardedSpaceControlSender) {
      return sender.sendIf(
        deviceId: device,
        toIdentity: identity,
        type: spaceKeyType,
        body: body,
        allowed: stillOwn,
      );
    }
    // No queue of its own: the check and the send are adjacent.
    if (!await stillOwn()) return false;
    await sender.send(
      deviceId: device,
      toIdentity: identity,
      type: spaceKeyType,
      body: body,
    );
    return true;
  }

  Future<void> _sendKeysToOwnDevices(String spaceId) async {
    // Before the keys are read, see [_sendOwn].
    final identity = selfIdentityId;
    final held = await _heldKeys(spaceId);
    if (selfIdentityId != identity) return;
    await _sendKeys(spaceId, [identity], held);
    // Then the tracked pass: the devices just served get their marker,
    // a device that was skipped is tried again and reported.
    await _serveOwnDevicesAfter(held);
  }

  /// True when the last [shareKeysWithOwnDevices] pass ended normally but
  /// left an own device without a key it should have: its capability is
  /// not published yet (it registers, then publishes at its first
  /// connect) or its key bundle is missing. The caller repeats the pass
  /// (SpaceController's retry timer); nothing else would while both
  /// devices stay connected. Same meaning as IdentityKeySync.incomplete.
  bool get ownShareIncomplete => _ownShareIncomplete;
  bool _ownShareIncomplete = false;

  /// Called when a pass this service started ITSELF (after a create, a
  /// join, a committed rotation, a private channel's first key) failed or
  /// ended [ownShareIncomplete]. The owner of the retry timer hooks in.
  void Function()? onOwnDevicesUnserved;

  /// The tracked pass for our own devices, right after a key became
  /// current here. Never throws: the operation that made the key current
  /// has succeeded, and an unserved device is the retry's business.
  ///
  /// WHY (review 8): the distribution of a rotation records our identity
  /// as served after ONE try, whatever happened to each device, and the
  /// outbox entry is dropped at the commit. A linked device that was
  /// skipped (capability, bundle) then waited for the next sync of this
  /// device, which may be hours away while both stay connected. The
  /// per-device markers of [shareKeysWithOwnDevices] are the record of
  /// what really arrived; this runs that pass at once and hands a failure
  /// to the retry.
  ///
  /// [current] are the keys that just became current (or were just sent
  /// as current). The own devices the hub accepted them for during the
  /// distribution ([_ownAccepted]) get their
  /// marker first, so the pass sends them only to the devices that were
  /// skipped, not to everybody a second time.
  Future<void> _serveOwnDevicesAfter(List<StoredSpaceKey> current) async {
    if (_verifiedOwnDevices == null) return;
    // device -> {scope: epoch} the hub accepted during the distribution.
    final accepted = <String, Map<String, int>>{};
    for (final key in current) {
      for (final device
          in _ownAccepted.remove(base64Encode(key.commitment)) ??
              const <String>{}) {
        (accepted[device] ??= {})[key.scopeId] = key.epoch;
      }
    }
    if (accepted.isNotEmpty) {
      // In the chain of the passes: a running pass must not overwrite
      // these markers with the map it read before.
      final run = _shareTail.then((_) async {
        for (final MapEntry(key: device, value: got) in accepted.entries) {
          final row =
              await (_db.select(_db.backupState)..where(
                    (r) => r.key.equals('$ownKeysServedKeyPrefix$device'),
                  ))
                  .getSingleOrNull();
          final sentTo = row == null
              ? <String, int>{}
              : _decodeServed(row.value);
          sentTo.addAll(got);
          await _writeServed(device, sentTo);
        }
      });
      _shareTail = run.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      try {
        await run;
      } on Object {
        // No marker: the pass below sends the key once more, no harm.
      }
    }
    await _serveOwnDevicesNow();
  }

  /// Own devices the hub accepted a key for, by the key's commitment
  /// (base64). Memory only: after a restart the pass sends the key again,
  /// which the receiver drops as known. A key that is never committed
  /// (burnt by a removal) leaves a few ids here until the process ends.
  final _ownAccepted = <String, Set<String>>{};

  Future<void> _serveOwnDevicesNow() async {
    if (_verifiedOwnDevices == null) return;
    try {
      await shareKeysWithOwnDevices();
      if (!_ownShareIncomplete) return;
    } on Object {
      // Offline, 429, the own list not confirmed: retried below.
    }
    onOwnDevicesUnserved?.call();
  }

  /// Proactive key delivery to our OWN other devices (section 5.4, "Who
  /// sends"): every verified key this device holds goes to each own capable
  /// device that did not get that key yet. Returns the number of messages
  /// sent.
  ///
  /// WHY: a device linked AFTER a space existed got its keys only by asking
  /// (`space-key-request`), which needs another key holder to be running to
  /// answer. A phone in the background does not, so the new device showed
  /// placeholder names until the phone was opened and happened to process
  /// the request. Now whichever own device holds the keys pushes them: at
  /// the link itself ([force], called on the device-list change) and at
  /// every later refreshAll for keys a device was not sent yet (a link made
  /// while this device ran an older build, a push that failed, a key that
  /// was only staged at the last pass, a new epoch).
  ///
  /// Who gets a key (a space key opens everything in the space, so this is
  /// strict):
  /// - Only devices of the own VERIFIED device list as a refresh that
  ///   succeeded in this pass returned it. A stored snapshot is not enough:
  ///   after a reconnect the list refresh may still be pending or may have
  ///   failed, and a companion the primary revoked meanwhile would still be
  ///   in it. A failed refresh throws: nothing is sent, the next sync tries
  ///   again.
  /// - The stored list is read once more inside the send queue, right
  ///   before each message is encrypted, so a revocation stored during the
  ///   pass stops the remaining sends.
  /// - Both checks are local and a revocation can still commit on the
  ///   server between them and the send. The send therefore uses the hub's
  ///   own-device relay, which delivers only while sender and recipient
  ///   are in one device list at that moment ([NotOwnDevice] otherwise;
  ///   the device is then dropped like a revoked one).
  /// - Only devices that published `spaces1`; the receiver still runs every
  ///   check of section 5.4 (membership from a fresh GET, commitment,
  ///   signature).
  ///
  /// What counts as sent is kept per recipient device, scope and epoch
  /// ([ownKeysServedKeyPrefix]) and written after each message the hub
  /// accepted. One marker per device was wrong: a pass that held no key yet
  /// (still staged) or that failed halfway marked the device served, and
  /// the missing keys were never pushed.
  ///
  /// [force] first DELETES the bookkeeping of every own device. A device
  /// that was wiped and linked again under the same id still has the
  /// entries of its earlier link; if the forced pass then fails partway,
  /// the next normal sync would skip exactly the scopes that never
  /// arrived, because their old entries still match.
  Future<int> shareKeysWithOwnDevices({bool force = false}) {
    // One pass at a time: the link event and a sync may both start one, and
    // two passes would send twice and overwrite each other's bookkeeping.
    final run = _shareTail.then((_) => _shareKeysWithOwnDevices(force));
    _shareTail = run.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return run;
  }

  Future<void> _shareTail = Future.value();

  /// Before a linked device deletes itself: makes sure every key only
  /// this device may hold has left it. True when nothing is left behind.
  /// Throws when the own list could not be confirmed or the hub is away.
  ///
  /// Two things the ordinary tracked pass does not give (review 1 of
  /// 1.6.0):
  /// - A FORCED pass. A served entry says "the hub accepted this key
  ///   once", with no time. The server keeps a queued message for 30
  ///   days, so a phone that stayed away longer never got a key this
  ///   device was recorded to have sent, and the pass skipped it. While
  ///   this device lives that is harmless (the phone asks and gets it);
  ///   at its deletion it was the last copy. Sent again now, every own
  ///   device has the full 30 days from the deletion.
  /// - The OUTBOX. A space or channel creation or a rotation whose answer
  ///   was lost holds its key only in the outbox entry, which the pass
  ///   does not read. Pending operations are resumed first; one that is
  ///   still open afterwards (for a space this device has not left)
  ///   answers false, so the user is asked before the key is deleted.
  Future<bool> handOverKeysBeforeDeletion() async {
    await resumeOutbox();
    final open = await _db.select(_db.spaceOutbox).get();
    if (open.isNotEmpty) {
      final left = {
        for (final s in await (_db.select(
          _db.spaces,
        )..where((s) => s.deleted.equals(true))).get())
          s.id,
      };
      if (open.any((o) => !left.contains(o.spaceId))) return false;
    }
    // Read before the pass: the pass and the check below must be about
    // one identity.
    final identity = selfIdentityId;
    await shareKeysWithOwnDevices(force: true);
    if (_ownShareIncomplete) return false;
    return _handedOverTo(identity);
  }

  /// The proof for [handOverKeysBeforeDeletion]: a list confirmed AFTER
  /// the pass, and for every other device in it a served entry for every
  /// key this device holds.
  ///
  /// WHY not the result of the pass alone (review 3 of 1.6.0): the pass
  /// ends normally when a send was refused (the hub or the stored list no
  /// longer has the recipient in this identity), when this device moved
  /// to another identity meanwhile, or when its list changed between the
  /// refresh and the sends. None of that says the keys arrived anywhere.
  /// The served entries are written only per message the hub accepted,
  /// so they are the record; a device that was really removed is not in
  /// the final list and is not asked for.
  Future<bool> _handedOverTo(String identity) async {
    final refresh = _verifiedOwnDevices;
    if (refresh == null) return true;
    // Throws when the list cannot be confirmed, like the pass.
    final devices = await refresh();
    if (selfIdentityId != identity) return false;
    final held = <StoredSpaceKey>[];
    for (final space in await (_db.select(
      _db.spaces,
    )..where((s) => s.deleted.equals(false))).get()) {
      held.addAll(await _heldKeys(space.id));
    }
    if (held.isEmpty) return true;
    final own = _ownOtherDevices(devices);
    // No other device (a primary on its own): nothing to hand over to,
    // as in the pass.
    for (final device in own) {
      final row =
          await (_db.select(_db.backupState)
                ..where((r) => r.key.equals('$ownKeysServedKeyPrefix$device')))
              .getSingleOrNull();
      final sentTo = row == null
          ? const <String, int>{}
          : _decodeServed(row.value);
      if (held.any((k) => sentTo[k.scopeId] != k.epoch)) return false;
    }
    return true;
  }

  Set<String> _ownOtherDevices(List<String> devices) => {
    for (final d in devices)
      if (d.toLowerCase() != selfDeviceId) d.toLowerCase(),
  };

  Future<int> _shareKeysWithOwnDevices(bool force) async {
    final refresh = _verifiedOwnDevices;
    if (refresh == null) return 0;
    _ownShareIncomplete = false;
    if (force) {
      // Before anything that can fail (the list refresh, a send): what an
      // earlier link of a device id was sent says nothing about the device
      // as it is now. Entries are written again per accepted message, so
      // whatever this pass does not deliver the next normal sync sends.
      await (_db.delete(
        _db.backupState,
      )..where((r) => r.key.like('$ownKeysServedKeyPrefix%'))).go();
    }
    // Throws when the list could not be confirmed: send nothing.
    final devices = await refresh();
    // Refresh result and identity are read with no await in between, so
    // they describe one directory state. Everything below (the keys that
    // are collected, the checks, the relay call) is bound to THIS
    // identity, see [_sendOwn].
    final identity = selfIdentityId;
    final own = _ownOtherDevices(devices);
    final served = <String, Map<String, int>>{};
    final markers = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.like('$ownKeysServedKeyPrefix%'))).get();
    for (final m in markers) {
      final device = m.key.substring(ownKeysServedKeyPrefix.length);
      if (own.contains(device)) {
        served[device] = _decodeServed(m.value);
      } else {
        // No longer ours: a device linked again later starts unserved.
        await (_db.delete(
          _db.backupState,
        )..where((r) => r.key.equals(m.key))).go();
      }
    }
    if (own.isEmpty) return 0;

    final held = <String, List<StoredSpaceKey>>{};
    final spaces = await (_db.select(
      _db.spaces,
    )..where((s) => s.deleted.equals(false))).get();
    for (final space in spaces) {
      final list = await _heldKeys(space.id);
      if (list.isNotEmpty) held[space.id] = list;
    }
    final heldScopes = {
      for (final list in held.values)
        for (final k in list) k.scopeId,
    };
    // What each device still lacks. After [force] that is everything (the
    // bookkeeping was just deleted).
    final missing = <String, Map<String, List<StoredSpaceKey>>>{};
    for (final device in own) {
      final sentTo = served[device] ??= {};
      // A scope this device no longer holds (left, removed, lost channel)
      // starts over if it ever comes back.
      final before = sentTo.length;
      sentTo.removeWhere((scope, _) => !heldScopes.contains(scope));
      if (sentTo.length != before) await _writeServed(device, sentTo);
      for (final e in held.entries) {
        final list = [
          for (final k in e.value)
            if (sentTo[k.scopeId] != k.epoch) k,
        ];
        if (list.isNotEmpty) (missing[device] ??= {})[e.key] = list;
      }
    }
    if (missing.isEmpty) return 0;
    // The 10 minute capability cache may predate the device's first
    // publish (it registers, then publishes at its first connect).
    for (final d in missing.keys) {
      _caps.invalidate(d);
    }
    final targets = await _caps.withCapability(
      missing.keys.toSet(),
      capabilitySpaces,
    );
    // A device that lacks keys but has not published the capability yet.
    if (missing.keys.any((d) => !targets.contains(d))) {
      _ownShareIncomplete = true;
    }
    // Moved to another identity while the keys were collected: nothing
    // leaves, the next pass starts from the new state.
    if (selfIdentityId != identity) return 0;
    var sent = 0;
    for (final device in targets) {
      final sentTo = served[device]!;
      Future<bool> stillOwn() async =>
          selfIdentityId == identity &&
          _ownOtherDevices(await _devicesOf(identity)).contains(device);
      var refused = false;
      var unreachable = false;
      for (final e in missing[device]!.entries) {
        // The payload limit of 5.4 is 64 entries per message.
        for (var i = 0; i < e.value.length; i += 64) {
          final chunk = e.value.skip(i).take(64).toList();
          final body = SpaceKeyPayload(
            spaceId: e.key,
            keys: [
              for (final k in chunk)
                SpaceKeyEntry(
                  scopeId: k.scopeId,
                  epoch: k.epoch,
                  key: k.key,
                  commitment: k.commitment,
                ),
            ],
          ).encode();
          bool accepted;
          try {
            accepted = await _sendOwn(device, identity, body);
          } on NotOwnDevice {
            // The server's list is ahead of ours: revoked after our checks.
            refused = true;
            accepted = false;
          } on SpaceControlUndelivered {
            // Its key bundle is gone: nothing was sent, so no marker. The
            // next pass tries again; nothing else can reach it in this one.
            unreachable = true;
            _ownShareIncomplete = true;
            accepted = false;
          }
          if (!accepted) break;
          sent++;
          // Written per accepted message: a throw at a later one (offline)
          // keeps what arrived and leaves the rest for the next pass.
          for (final k in chunk) {
            sentTo[k.scopeId] = k.epoch;
          }
          await _writeServed(device, sentTo);
        }
        if (unreachable) break;
        if (refused || !await stillOwn()) {
          // Revoked during the pass: nothing more for it, and what it was
          // sent is forgotten with the device.
          await (_db.delete(
            _db.backupState,
          )..where((r) => r.key.equals('$ownKeysServedKeyPrefix$device'))).go();
          break;
        }
      }
    }
    return sent;
  }

  /// `{scopeId: epoch}`; anything else (also the `1` of the first version
  /// of this bookkeeping) reads as "nothing sent", which only sends again.
  Map<String, int> _decodeServed(String value) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map) {
        return {
          for (final e in decoded.entries)
            if (e.key is String && e.value is int)
              e.key as String: e.value as int,
        };
      }
    } on FormatException {
      // Falls through.
    }
    return {};
  }

  Future<void> _writeServed(String device, Map<String, int> sentTo) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: '$ownKeysServedKeyPrefix$device',
          value: jsonEncode(sentTo),
        ),
      );

  /// Receiver of `space-key` (section 5.4), for every sender including our
  /// own other devices. [senderIdentityId] is the AUTHENTICATED sender
  /// identity from the pairwise session.
  Future<KeyMessageOutcome> handleKeyMessage({
    required String senderIdentityId,
    required String body,
  }) async {
    final payload = SpaceKeyPayload.decode(body);
    if (payload == null) return const KeyMessageOutcome(dropped: 1);
    final spaceId = payload.spaceId;
    final SpaceDto space;
    try {
      space = await _api.getSpace(spaceId);
    } on SpaceApiException catch (e) {
      if (e.status == 404) {
        return KeyMessageOutcome(dropped: payload.keys.length);
      }
      rethrow;
    }
    final sender = senderIdentityId.toLowerCase();
    // WHY a sender that is no member is not dropped here any more (1.6.0,
    // V2c): [sender] is who the device that sent this is NOW. The message
    // may have waited in the queue. A linked device that created the space
    // while our other devices were off and was unlinked (or deleted)
    // before this one came back resolves to itself today, is no member,
    // and its message was the only copy of the key anywhere: dropping it
    // lost the space for good. The sender check protected nothing for the
    // case that matters: a key of the epoch the server lists proves ITSELF
    // (commitment equal to the listed one, HMAC under the key, signature
    // of the listed signer, see [_verifyKey]), and whoever can present it
    // already has it. Same reasoning as the identity key
    // (IdentityKeySync.handleMessage). Everything that does not prove
    // itself (staging for an epoch the server does not list yet) is still
    // taken from a current member only.
    final senderIsMember = space.member(sender) != null;
    var promoted = 0, staged = 0, dropped = 0;
    final channelMembers = <String, List<String>>{};
    for (final entry in payload.keys) {
      KeyDto? dto;
      if (entry.scopeId == spaceId) {
        dto = space.key;
      } else {
        final c = space.channel(entry.scopeId);
        // An OPEN channel is accepted too, for staging only: the rotator of
        // an open-to-private conversion sends the new key before its commit
        // lands, and dropping it would lock this member out of the channel
        // until another key holder answers. It is promoted only once the
        // server lists the committed private epoch and its proof verifies
        // (_applyKeys).
        if (c == null || !c.isMember) {
          dropped++;
          continue;
        }
        dto = c.isPrivate ? c.key : null;
      }
      // Whether the sender may hand us something that does NOT prove
      // itself: a member of the space and, for a channel, of the channel.
      // Asked only when it decides something (one request less for the
      // ordinary listed-epoch key).
      Future<bool> trustedSender() async {
        if (!senderIsMember) return false;
        if (entry.scopeId == spaceId) return true;
        final members = channelMembers[entry.scopeId] ??= await _api
            .channelMembers(entry.scopeId);
        return members.contains(sender);
      }

      final row = _keyRow(
        entry.scopeId,
        entry.epoch,
        entry.key,
        entry.commitment,
        SpaceKeyStatus.staged,
      );
      if (dto != null && dto.epoch == entry.epoch) {
        if (await keys.verified(entry.scopeId, entry.epoch) != null) {
          dropped++; // already hold the verified key
        } else if (constantTimeEquals(dto.commitment, entry.commitment) &&
            await _verifyKey(spaceId, entry.scopeId, entry.key, dto)) {
          await keys.promote(row);
          promoted++;
        } else {
          dropped++;
        }
      } else if (dto == null || entry.epoch > dto.epoch) {
        if (await trustedSender() && await keys.stage(row)) {
          staged++;
        } else {
          dropped++;
        }
      } else {
        dropped++; // an epoch older than the listed one: never needed
      }
    }
    if (promoted > 0) await refresh(spaceId);
    return KeyMessageOutcome(
      promoted: promoted,
      staged: staged,
      dropped: dropped,
    );
  }

  /// Receiver of `space-key-request`: answers only with `current` keys, only
  /// to a current member of every requested scope, at most 10 answers per
  /// requester identity per hour. Returns the number of keys sent.
  Future<int> handleKeyRequest({
    required String senderDeviceId,
    required String senderIdentityId,
    required String body,
  }) async {
    final request = SpaceKeyRequestPayload.decode(body);
    if (request == null) return 0;
    final requester = senderIdentityId.toLowerCase();
    final now = _now();
    final recent = (_answered[requester] ?? const <DateTime>[])
        .where((t) => now.difference(t) < const Duration(hours: 1))
        .toList();
    _answered[requester] = recent;
    if (recent.length >= 10) return 0;
    final SpaceDto space;
    try {
      space = await _api.getSpace(request.spaceId);
    } on SpaceApiException catch (e) {
      if (e.status == 404) return 0;
      rethrow;
    }
    if (space.member(requester) == null) return 0;
    final answer = <StoredSpaceKey>[];
    for (final want in request.want) {
      // The key the SNAPSHOT lists for the scope: the one `space` (the
      // roster the requester was just found in) names by epoch and
      // commitment.
      //
      // WHY not simply "our current key of the requested epoch": the
      // local key store moves on its own. A requester may ask for the
      // NEXT epoch, be removed, and the rotation that removal caused may
      // promote exactly that epoch here between the GET above and the
      // lookup below. The membership check is then about the old roster
      // and the key about the new one, and the removed member is handed
      // the key that was made to lock them out. Bound to the snapshot,
      // an answer can only ever be the key of the roster that was checked.
      final KeyDto? listed;
      if (want.scopeId != request.spaceId) {
        final c = space.channel(want.scopeId);
        if (c == null || !c.isMember || !c.isPrivate) continue;
        if (!(await _api.channelMembers(c.groupId)).contains(requester)) {
          continue;
        }
        listed = c.key;
      } else {
        listed = space.key;
      }
      if (listed == null || listed.epoch != want.epoch) continue;
      for (final k in await keys.store.keysOf(want.scopeId)) {
        if (k.epoch == listed.epoch &&
            k.status == SpaceKeyStatus.current &&
            constantTimeEquals(k.commitment, listed.commitment)) {
          answer.add(k);
        }
      }
    }
    if (answer.isEmpty) return 0;
    recent.add(now);
    try {
      await _sender.send(
        deviceId: senderDeviceId.toLowerCase(),
        toIdentity: requester,
        type: spaceKeyType,
        body: SpaceKeyPayload(
          spaceId: request.spaceId,
          keys: [
            for (final k in answer)
              SpaceKeyEntry(
                scopeId: k.scopeId,
                epoch: k.epoch,
                key: k.key,
                commitment: k.commitment,
              ),
          ],
        ).encode(),
      );
    } on NotIdentityDevice {
      // "[requester] is a member" was decided from OUR attribution of the
      // requesting device, which can be stale: the server says the device
      // is no longer one of that member's (revoked). It gets no key.
      return 0;
    } on IdentityRelayUnsupported {
      // An old server cannot check a companion; it asks its own devices.
      return 0;
    } on NotOwnDevice {
      // The same refusal for a request of one of OUR devices (the sender
      // picks the own-device relay for it): the device was removed from
      // our list after it asked. It gets no key.
      //
      // WHY every refusal of the sender ends here with "nothing sent"
      // (review 10): the app runs this from its control queue, which keeps
      // a row whose handler throws and stops. These answers never change
      // for this request, so the row would block every later control
      // message of the device for good, the identity signing key included.
      return 0;
    } on OwnDeviceRelayUnsupported {
      // An old server has no checked relay for own devices and there is
      // no unchecked fallback for a key (section 5.4).
      return 0;
    } on SpaceControlUndelivered {
      // The asking own device has no key bundle (deleted since): nothing
      // was encrypted. A device that still exists asks again.
      return 0;
    }
    return answer.length;
  }

  Future<List<SpaceKeyWant>> _missingWants(SpaceDto space) async {
    final wants = <SpaceKeyWant>[];
    if (space.keyEpoch >= 1 &&
        await keys.verified(space.spaceId, space.keyEpoch) == null) {
      wants.add(SpaceKeyWant(scopeId: space.spaceId, epoch: space.keyEpoch));
    }
    for (final c in space.channels) {
      final k = c.key;
      if (!c.isMember || !c.isPrivate || k == null) continue;
      if (await keys.verified(c.groupId, k.epoch) == null) {
        wants.add(SpaceKeyWant(scopeId: c.groupId, epoch: k.epoch));
      }
    }
    return wants;
  }

  /// Asks for the keys this device lacks: our own capable devices first,
  /// then the next 5 capable devices of other members (owner and admins
  /// first); again after [requestRetryAfter] while still missing. Returns
  /// the number of devices asked.
  Future<int> requestMissingKeys(String spaceId, {SpaceDto? space}) async {
    final SpaceDto s;
    try {
      s = space ?? await _api.getSpace(spaceId);
    } on SpaceApiException catch (e) {
      if (e.status == 404) return 0;
      rethrow;
    }
    final wants = await _missingWants(s);
    if (wants.isEmpty) {
      _requestTimers.remove(spaceId)?.cancel();
      _requestCursor.remove(spaceId);
      return 0;
    }
    // WHY one request per recipient: the request is readable by whoever
    // gets it. A private channel's id and epoch must not reach a space
    // member outside that channel (it would tell them the channel exists),
    // so each identity is asked only for scopes it belongs to. Our own
    // devices are asked for everything. A roster that cannot be read
    // limits that channel's want to our own devices (fail closed).
    final rosters = <String, Set<String>>{};
    for (final w in wants) {
      if (w.scopeId == spaceId) continue;
      try {
        rosters[w.scopeId] = (await _api.channelMembers(w.scopeId)).toSet();
      } on SpaceApiException {
        rosters[w.scopeId] = const {};
      }
    }
    String? bodyFor(String identity) {
      final want = [
        for (final w in wants)
          if (w.scopeId == spaceId ||
              identity == selfIdentityId ||
              (rosters[w.scopeId]?.contains(identity) ?? false))
            w,
      ];
      if (want.isEmpty) return null;
      return SpaceKeyRequestPayload(
        spaceId: spaceId,
        want: want.take(64).toList(),
      ).encode();
    }

    const rank = {'owner': 0, 'admin': 1, 'member': 2};
    final others = [
      for (final m in s.members)
        if (m.deviceId != selfIdentityId) m,
    ]..sort((a, b) => (rank[a.role] ?? 3).compareTo(rank[b.role] ?? 3));
    // ONE capability query for the whole roster (the answers are cached,
    // so the per-member lookups below cost nothing). Asked per member, a
    // device that lacks the key of a 100 member space spent its whole
    // request window (100 per minute) on this list alone.
    await _caps.of([
      for (final m in [...others.map((m) => m.deviceId), selfIdentityId])
        ...await _devicesOf(m),
    ]);
    final candidates = <(String, String)>[];
    for (final m in others) {
      for (final d in await _capableDevices(m.deviceId)) {
        candidates.add((d, m.deviceId));
      }
    }
    // WHY the pass starts over once every candidate was asked: the cursor
    // used to stay at the end, so after one unanswered round (everybody
    // offline) no later refresh, `SpaceChanged` or reconnect asked anybody
    // again, not even our own devices, until the app was restarted. The
    // key then never arrived although its holders came back online.
    var cursor = _requestCursor[spaceId] ?? 0;
    if (cursor >= candidates.length) cursor = 0;
    final targets = <(String, String)>[];
    if (cursor == 0) {
      for (final d in await _capableDevices(selfIdentityId)) {
        targets.add((d, selfIdentityId));
      }
    }
    final batch = candidates.skip(cursor).take(5).toList();
    targets.addAll(batch);
    _requestCursor[spaceId] = cursor + batch.length;
    var asked = 0;
    for (final (device, identity) in targets) {
      final body = bodyFor(identity);
      if (body == null) continue;
      try {
        await _sender.send(
          deviceId: device,
          toIdentity: identity,
          type: spaceKeyRequestType,
          body: body,
        );
      } on NotIdentityDevice {
        // Our stored copy of that member's list is behind: the device is
        // no longer theirs. It is not asked; the others still are (one
        // stale device must not end the pass for every holder after it).
        continue;
      } on IdentityRelayUnsupported {
        // An old server and a companion: only primaries can be asked.
        continue;
      }
      asked++;
    }
    _requestTimers.remove(spaceId)?.cancel();
    if (cursor + batch.length < candidates.length) {
      _requestTimers[spaceId] = Timer(requestRetryAfter, () {
        _requestTimers.remove(spaceId);
        unawaited(requestMissingKeys(spaceId).catchError((_) => 0));
      });
    }
    return asked;
  }

  // -------------------------------------------------------------------------
  // Rotation (flow 4, flow 6)
  // -------------------------------------------------------------------------

  /// Runs on every device of an owner, admin or manager (spec
  /// 2026-12-17-any-device-management C1): a pending rotation must not
  /// wait for one particular device. Two devices of one identity starting
  /// at once are like two admins: the server lets one begin, the other
  /// gets `rekey_in_progress` and reports busy.
  Future<void> _maybeRotate(SpaceDto space) async {
    final me = space.member(selfIdentityId);
    if (me == null) return;
    final admin = space.role == 'owner' || space.role == 'admin';
    if (space.rekeyPending && admin) {
      await rotateKey(space.spaceId, onlyIfPending: true);
    }
    for (final c in space.channels) {
      if (!c.isPrivate || !c.rekeyPending || !c.isMember || me.isBot) continue;
      if (admin || c.managers.contains(selfIdentityId)) {
        await rotateKey(space.spaceId, scopeId: c.groupId, onlyIfPending: true);
      }
    }
  }

  /// Rotates the key of [scopeId] (default: the space), or changes a
  /// channel's visibility with [targetVisibility], through the staged,
  /// membership-versioned rekey of section 6.4.
  Future<RotationResult> rotateKey(
    String spaceId, {
    String? scopeId,
    String? targetVisibility,
    bool onlyIfPending = false,
  }) async {
    scopeId ??= spaceId;
    if (!_rotating.add(scopeId)) return RotationResult.busy;
    try {
      final existing =
          await (_db.select(_db.spaceOutbox)..where(
                (o) => o.spaceId.equals(spaceId) & o.kind.equals('rotate'),
              ))
              .get();
      for (final e in existing) {
        final p = jsonDecode(e.payload) as Map<String, dynamic>;
        if (p['scopeId'] == scopeId) {
          return await _runRotation(e.id, resumed: true);
        }
      }
      final space = await _api.getSpace(spaceId);
      // A nested refresh may already have rotated this scope (the caller
      // decided on an older listing): rotate only while still pending.
      if (onlyIfPending &&
          !(scopeId == spaceId
              ? space.rekeyPending
              : space.channel(scopeId)?.rekeyPending ?? false)) {
        return RotationResult.notNeeded;
      }
      if (!await _holdsKeysToRotate(space, scopeId, targetVisibility)) {
        // [refresh] has asked for the key (own devices first); the
        // refresh that follows its arrival runs [_maybeRotate] again.
        if (onlyIfPending) return RotationResult.missingKey;
        throw const SpaceServiceException('missing_key');
      }
      final opId = await _startRotation(space, scopeId, targetVisibility);
      if (opId == null) return RotationResult.notNeeded;
      return await _runRotation(opId, resumed: false);
    } finally {
      _rotating.remove(scopeId);
    }
  }

  /// Whether this device can re-seal every slot of the rotation: it must
  /// hold the verified CURRENT key the slots are sealed under now.
  ///
  /// WHY before anything is begun: since 1.5.0 every device of an owner,
  /// admin or manager rotates, also one linked a moment ago that was not
  /// sent the keys yet. It would win the begin, send the replacement key
  /// to everybody, then fail with `missing_key` at the first slot, and
  /// the begun rekey keeps every other device out (`rekey_in_progress`)
  /// until it expires. A device that cannot finish must not start.
  Future<bool> _holdsKeysToRotate(
    SpaceDto space,
    String scopeId,
    String? target,
  ) async {
    Future<bool> spaceKey() async =>
        await keys.verified(space.spaceId, space.keyEpoch) != null;
    if (scopeId == space.spaceId) return spaceKey();
    final c = space.channel(scopeId);
    // Not listed: [_startRotation] decides (nothing to rotate).
    if (c == null) return true;
    // An open channel (turning private) is sealed under the space key.
    if (!c.isPrivate) return spaceKey();
    if (await keys.verified(scopeId, c.keyEpoch) == null) return false;
    // Private to open re-seals under a key derived from the space key.
    return target != 'open' || await spaceKey();
  }

  /// Step a: new key, commitment, signature, persisted before any request.
  Future<String?> _startRotation(
    SpaceDto space,
    String scopeId,
    String? target, {
    String? reuseOpId,
  }) async {
    final spaceId = space.spaceId;
    int epoch;
    Uint8List? key;
    if (scopeId == spaceId) {
      epoch = space.keyEpoch + 1;
      key = newSpaceKey(_random);
    } else {
      final c = space.channel(scopeId);
      if (c == null) return null;
      if (target == 'open') {
        if (!c.isPrivate) return null;
        epoch = space.keyEpoch;
      } else {
        if (target == 'private' && c.isPrivate) return null;
        if (target == null && !c.isPrivate) return null;
        epoch = c.keyEpoch + 1;
        key = newSpaceKey(_random);
      }
    }
    final payload = <String, dynamic>{
      'scopeId': scopeId,
      'epoch': epoch,
      'targetVisibility': ?target,
      'recipients': <String>[],
    };
    if (key != null) {
      final proof = await commitSpaceKey(
        scopeKey: key,
        spaceId: spaceId,
        scopeId: scopeId,
        epoch: epoch,
        signingKey: await _signingKey(),
      );
      payload['commitment'] = base64Encode(proof.commitment);
      payload['signature'] = base64Encode(proof.signature);
      await keys.store.put(
        _keyRow(scopeId, epoch, key, proof.commitment, SpaceKeyStatus.pending),
      );
    }
    final opId = reuseOpId ?? _uuid();
    if (reuseOpId != null) {
      await _savePayload(opId, payload);
    } else {
      await _db
          .into(_db.spaceOutbox)
          .insert(
            SpaceOutboxCompanion.insert(
              id: opId,
              spaceId: spaceId,
              kind: 'rotate',
              payload: jsonEncode(payload),
              createdAt: _now().toUtc(),
            ),
          );
    }
    _step('rotate:a');
    return opId;
  }

  Future<List<String>> _scopeMembers(SpaceDto space, String scopeId) async {
    if (scopeId == space.spaceId) {
      return [for (final m in space.members) m.deviceId];
    }
    return _api.channelMembers(scopeId);
  }

  /// Whether the server already lists the outcome of this rotation (a crash
  /// after commit), and whether another rotation moved past it.
  ({bool done, bool superseded}) _serverOutcome(
    SpaceDto space,
    Map<String, dynamic> p,
  ) {
    final scopeId = p['scopeId'] as String;
    final epoch = p['epoch'] as int;
    final target = p['targetVisibility'] as String?;
    final commitment = p['commitment'] == null
        ? null
        : base64Decode(p['commitment'] as String);
    if (scopeId == space.spaceId) {
      final dto = space.key;
      if (dto == null) return (done: false, superseded: false);
      final done =
          dto.epoch == epoch && constantTimeEquals(dto.commitment, commitment!);
      return (done: done, superseded: !done && dto.epoch >= epoch);
    }
    final c = space.channel(scopeId);
    if (c == null) return (done: false, superseded: true);
    if (target == 'open') {
      return (done: !c.isPrivate, superseded: false);
    }
    final dto = c.key;
    if (dto == null || !c.isPrivate) {
      return (done: false, superseded: target == null && !c.isPrivate);
    }
    final done =
        dto.epoch == epoch && constantTimeEquals(dto.commitment, commitment!);
    return (done: done, superseded: !done && dto.epoch >= epoch);
  }

  Future<RotationResult> _runRotation(String opId, {required bool resumed}) =>
      // What is already done (`delivered`, `staged`) is in the entry: the
      // resume sends no key and stages no slot a second time.
      _resumedAfterRateLimit(() => _runRotationSteps(opId, resumed: resumed));

  Future<RotationResult> _runRotationSteps(
    String opId, {
    required bool resumed,
  }) async {
    for (var restart = 0; restart < 5; restart++) {
      final entry = await _outbox(opId);
      if (entry == null) return RotationResult.superseded;
      final spaceId = entry.spaceId;
      final p = jsonDecode(entry.payload) as Map<String, dynamic>;
      final scopeId = p['scopeId'] as String;
      final epoch = p['epoch'] as int;
      final target = p['targetVisibility'] as String?;
      final commitment = p['commitment'] == null
          ? null
          : base64Decode(p['commitment'] as String);
      final pending = commitment == null
          ? null
          : await keys.pending(scopeId, epoch);

      if (resumed || p['rekeyId'] != null) {
        final space = await _api.getSpace(spaceId);
        final outcome = _serverOutcome(space, p);
        if (outcome.done) {
          return _finishRotation(opId, space, p, resendKeys: true);
        }
        if (outcome.superseded) {
          await _discardRotation(opId, scopeId, epoch, commitment);
          await refresh(spaceId);
          return RotationResult.superseded;
        }
      }
      if (commitment != null && pending == null) {
        // The key of the attempt is gone (wiped store): start over.
        await _discardRotation(opId, scopeId, epoch, commitment);
        return RotationResult.superseded;
      }

      // b. begin
      if (p['rekeyId'] == null) {
        final RekeyBeginDto begun;
        try {
          begun = await _api.beginRekey(
            spaceId,
            scopeId: scopeId,
            epoch: epoch,
            key: commitment == null
                ? null
                : KeyProofDto(
                    commitment: commitment,
                    signature: base64Decode(p['signature'] as String),
                  ),
            targetVisibility: target,
          );
        } on SpaceApiException catch (e) {
          if (e.code == 'rekey_in_progress' || e.code == 'rekey_pending') {
            await _discardRotation(opId, scopeId, epoch, commitment);
            return RotationResult.busy;
          }
          if (_permanent(e)) {
            await _discardRotation(opId, scopeId, epoch, commitment);
            if (e.code == 'stale_key_epoch') {
              await refresh(spaceId);
              return RotationResult.superseded;
            }
            throw SpaceServiceException(e.code, e);
          }
          rethrow;
        }
        p['rekeyId'] = begun.rekeyId;
        p['memberVersion'] = begun.memberVersion;
        p['slots'] = [
          for (final s in begun.slots)
            {'scopeId': s.scopeId, 'kind': s.kind, 'version': s.version},
        ];
        await _savePayload(opId, p);
        _step('rotate:b');
      }

      // c. distribute K' to every capable device of every CURRENT member.
      final space = await _api.getSpace(spaceId);
      final members = await _scopeMembers(space, scopeId);
      // WHY the recipients are recorded BEFORE the send and only ever grow:
      // after a crash mid-send, an expired rekey or a retry, anyone who may
      // already hold K' must stay on the list. If one of them has lost
      // access since, K' is burnt and the rotation restarts with a new key;
      // overwriting the list with the current roster would hide exactly
      // that removal from the commit check.
      final previous = [
        for (final r in p['recipients'] as List? ?? const []) r as String,
      ];
      final lostAccess = previous.any((r) => !members.contains(r));
      if (!lostAccess) {
        p['recipients'] = {...previous, ...members}.toList();
        await _savePayload(opId, p);
        if (pending != null) {
          await _deliverKey(opId, spaceId, p, members, pending);
        }
        _step('rotate:c');
      }

      // d. re-seal every slot under the new key.
      try {
        RotationResult? result;
        if (!lostAccess) {
          // A copy: a slot that left the scope is taken off the list
          // while it is walked.
          for (final s in [...p['slots'] as List]) {
            // Staged under this rekey id before an interruption: the
            // server still holds it. A slot that changed since is named
            // by the commit (`version_conflict`) and staged again there.
            if (_isStaged(p, s as Map)) continue;
            await _stageOrDropSlot(opId, space, p, pending, s);
          }
          _step('rotate:d');
          result = await _commit(opId, space, p, pending);
        }
        if (result == null) {
          // A removal since begin: K' reached the removed identity, so it
          // is discarded and the rotation restarts with a new key (a).
          await _discardRotation(opId, scopeId, epoch, commitment);
          final fresh = await _api.getSpace(spaceId);
          final again = await _startRotation(fresh, scopeId, target);
          if (again == null) return RotationResult.superseded;
          opId = again;
          resumed = false;
          continue;
        }
        return result;
      } on SpaceApiException catch (e) {
        if (e.code == 'rekey_not_found') {
          // Expired or replaced: begin again with the same key. What was
          // staged belonged to the old rekey id and is gone with it; who
          // was sent the key is still true (it is the same key).
          p.remove('rekeyId');
          p.remove('staged');
          await _savePayload(opId, p);
          resumed = false;
          continue;
        }
        rethrow;
      }
    }
    throw const SpaceServiceException('conflict');
  }

  Future<void> _discardRotation(
    String opId,
    String scopeId,
    int epoch,
    List<int>? commitment,
  ) async {
    if (commitment != null) {
      await keys.store.remove(scopeId, epoch, commitment);
    }
    await _dropOutbox(opId);
  }

  /// Key (and kind) a slot is re-sealed under by this rotation.
  Future<({Uint8List key, String keyKind, int epoch})> _targetKey(
    SpaceDto space,
    Map<String, dynamic> p,
    StoredSpaceKey? pending,
    String slotScope,
  ) async {
    final scopeId = p['scopeId'] as String;
    final epoch = p['epoch'] as int;
    if (scopeId == space.spaceId) {
      if (slotScope == space.spaceId) {
        return (key: pending!.key, keyKind: SpaceKeyKind.space, epoch: epoch);
      }
      return (
        key: await deriveOpenChannelKey(
          spaceKey: pending!.key,
          groupId: slotScope,
        ),
        keyKind: SpaceKeyKind.open,
        epoch: epoch,
      );
    }
    if (p['targetVisibility'] == 'open') {
      final k = await keys.verified(space.spaceId, epoch);
      if (k == null) throw const SpaceServiceException('missing_key');
      return (
        key: await deriveOpenChannelKey(spaceKey: k.key, groupId: slotScope),
        keyKind: SpaceKeyKind.open,
        epoch: epoch,
      );
    }
    return (key: pending!.key, keyKind: SpaceKeyKind.private, epoch: epoch);
  }

  /// Stages one slot, or takes it off the persisted slot list when it has
  /// left the scope of this rotation (see [_stageSlot]), so a resume does
  /// not walk it again. The server computes the slot set again at commit,
  /// so a dropped slot is not asked for; one that comes back is named by
  /// `rekey_incomplete` and staged then.
  Future<void> _stageOrDropSlot(
    String opId,
    SpaceDto space,
    Map<String, dynamic> p,
    StoredSpaceKey? pending,
    Map slot,
  ) async {
    if (await _stageSlot(space, p, pending, slot)) {
      p['staged'] = {
        ...(p['staged'] as List? ?? const []),
        _slotId(slot),
      }.toList();
      await _savePayload(opId, p);
      return;
    }
    p['slots'] = [
      for (final s in p['slots'] as List)
        if ((s as Map)['scopeId'] != slot['scopeId'] ||
            s['kind'] != slot['kind'])
          s,
    ];
    await _savePayload(opId, p);
    _step('rotate:slot-dropped');
  }

  static String _slotId(Map slot) => '${slot['scopeId']}/${slot['kind']}';

  /// Whether [slot] was staged under the current rekey id of [p] (progress
  /// of an interrupted rotation, so a resume does not fetch, seal and send
  /// every blob again: two requests per slot).
  static bool _isStaged(Map<String, dynamic> p, Map slot) =>
      (p['staged'] as List? ?? const []).contains(_slotId(slot));

  /// Re-seals one slot under the key of this rotation and stages it.
  /// Returns false when the slot no longer belongs to the rotation and
  /// nothing was opened, sealed or sent.
  ///
  /// WHY a space-wide rotation insists on an OPEN source blob for every
  /// channel slot: the slot list is the one of A17 begin, and the channel
  /// can turn private before its blob is fetched here. A rotator who is a
  /// member of that channel holds the private key, so it would open the
  /// newer private blob and seal its content under a key derived from the
  /// replacement space key, which step c already sent to EVERY space
  /// member. The server refuses the stage request, but by then it has
  /// received a ciphertext that members outside the private channel can
  /// read. The kind the blob itself names is checked before anything is
  /// opened, like `_currentChannelState` does for edits.
  Future<bool> _stageSlot(
    SpaceDto space,
    Map<String, dynamic> p,
    StoredSpaceKey? pending,
    Map slot,
  ) async {
    final slotScope = slot['scopeId'] as String;
    final kind = slot['kind'] as String;
    final blob = await _api.getBlob(space.spaceId, slotScope, kind);
    if (blob == null) return true;
    if (p['scopeId'] == space.spaceId &&
        slotScope != space.spaceId &&
        blob.keyKind != SpaceKeyKind.open) {
      return false;
    }
    final content = await _readForReseal(space, slotScope, kind, blob);
    final k = await _targetKey(space, p, pending, slotScope);
    final ct = await _seal(
      spaceId: space.spaceId,
      scopeId: slotScope,
      kind: kind,
      keyKind: k.keyKind,
      keyEpoch: k.epoch,
      version: blob.version + 1,
      scopeKey: k.key,
      content: content,
    );
    await _api.stageRekeyBlob(
      space.spaceId,
      p['rekeyId'] as String,
      scopeId: slotScope,
      kind: kind,
      baseVersion: blob.version,
      ciphertext: ct,
    );
    _step('rotate:stage');
    return true;
  }

  /// The content of a slot for re-sealing: verified like any read. When only
  /// the AUTHOR is unknown (its device was deleted), the AEAD under the old
  /// scope key still proves a key holder wrote it and the server recorded a
  /// role allowed for the kind, so the rotator re-seals it under its own
  /// signature: section 5.2 step 4 relies on exactly this to end the
  /// `unknownAuthor` placeholder at the next rotation.
  Future<Map<String, dynamic>> _readForReseal(
    SpaceDto space,
    String slotScope,
    String kind,
    BlobDto blob,
  ) async {
    final outcome = await opener.open(
      spaceId: space.spaceId,
      scopeId: slotScope,
      kind: kind,
      blob: blob,
      settings: space.settings,
    );
    if (outcome.blob != null) return outcome.blob!.content;
    if (outcome.missingKey) throw const SpaceServiceException('missing_key');
    if (outcome.error == SpaceBlobError.unknownAuthor ||
        outcome.error == SpaceBlobError.roleNotAllowed) {
      final key = await keys.slotKey(
        spaceId: space.spaceId,
        scopeId: slotScope,
        keyKind: blob.keyKind,
        keyEpoch: blob.keyEpoch,
      );
      final content = await _aeadContent(
        space.spaceId,
        slotScope,
        kind,
        blob,
        key!,
      );
      if (content != null) return content;
    }
    throw SpaceServiceException('blob_${outcome.error?.name ?? 'unreadable'}');
  }

  Future<Map<String, dynamic>?> _aeadContent(
    String spaceId,
    String scopeId,
    String kind,
    BlobDto blob,
    List<int> scopeKey,
  ) async {
    final aad = SpaceBlobAad(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: kind,
      keyKind: blob.keyKind,
      keyEpoch: blob.keyEpoch,
      version: blob.version,
    );
    final ct = blob.ciphertext;
    if (ct.length < 28) return null;
    try {
      final plain = await AesGcm.with256bits().decrypt(
        SecretBox(
          ct.sublist(12, ct.length - 16),
          nonce: ct.sublist(0, 12),
          mac: Mac(ct.sublist(ct.length - 16)),
        ),
        secretKey: SecretKey(
          await deriveSpaceBlobKey(scopeKey: scopeKey, kind: kind),
        ),
        aad: aad.bytes(),
      );
      final envelope = jsonDecode(utf8.decode(plain));
      final content = envelope is Map ? envelope['content'] : null;
      return content is Map<String, dynamic> ? content : null;
    } on SecretBoxAuthenticationError {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// e. commit. Returns null when a member was REMOVED since the keys were
  /// sent (the caller restarts with a new key).
  Future<RotationResult?> _commit(
    String opId,
    SpaceDto space,
    Map<String, dynamic> p,
    StoredSpaceKey? pending,
  ) async {
    final spaceId = space.spaceId;
    final scopeId = p['scopeId'] as String;
    // Read once, outside the retry rounds (one request per rotation). A
    // failure must not stop the rotation: an invite left out is re-wrapped
    // by the next refresh of any own device (_rewrapDerivedInvites).
    var derived = const <String, List<int>>{};
    if (scopeId == spaceId && pending != null) {
      try {
        derived = await _derivedInviteSecrets(spaceId);
      } on Object {
        derived = const {};
      }
    }
    for (var round = 0; round < 6; round++) {
      final invites = <String, List<int>>{};
      if (scopeId == spaceId && pending != null) {
        final own = await (_db.select(
          _db.spaceInvitesLocal,
        )..where((i) => i.spaceId.equals(spaceId))).get();
        for (final i in own) {
          invites[i.inviteId] = await _wrapGrant(i.secret, spaceId, pending);
        }
        // The identity's invites made on OTHER own devices (review 12):
        // their secrets are derived, so the commit carries them too and
        // no invite of the rotating identity goes stale.
        for (final e in derived.entries) {
          invites[e.key] ??= await _wrapGrant(e.value, spaceId, pending);
        }
      }
      try {
        await _api.commitRekey(
          spaceId,
          p['rekeyId'] as String,
          memberVersion: p['memberVersion'] as int,
          invites: invites,
        );
        _step('rotate:e');
        final fresh = await _api.getSpace(spaceId);
        return _finishRotation(opId, fresh, p, resendKeys: false);
      } on SpaceApiException catch (e) {
        switch (e.code) {
          case 'membership_changed':
            // The server records every removal since begin: then K' may be
            // held by someone who lost access, whatever the rosters say.
            if (e.body['removed'] == true) return null;
            final fresh = await _api.getSpace(spaceId);
            final now = await _scopeMembers(fresh, scopeId);
            final before = {for (final r in p['recipients'] as List) r};
            if (before.any((r) => !now.contains(r))) return null;
            // Only additions: send K' to the new members, commit again.
            // WHY the list is saved BEFORE the send (like step c): after a
            // crash mid-send a new member may hold K' while the stored list
            // does not name them. Were they removed and the staged rekey
            // expired before recovery, nothing would stop the same key
            // from being committed (the expired rekey's removal flag is
            // gone with it). The member version moves only after the send:
            // a crash in between resumes at step c, which sends again.
            p['recipients'] = {...before, ...now}.toList();
            await _savePayload(opId, p);
            if (pending != null) {
              await _deliverKey(opId, spaceId, p, [
                for (final m in now)
                  if (!before.contains(m)) m,
              ], pending);
            }
            _step('rotate:e-added');
            p['memberVersion'] =
                (e.body['memberVersion'] as int?) ?? fresh.memberVersion;
            await _savePayload(opId, p);
          case 'rekey_incomplete':
            for (final s in (e.body['missing'] as List? ?? const [])) {
              final slot = s as Map;
              final list = (p['slots'] as List)..add(slot);
              p['slots'] = list;
              await _stageOrDropSlot(opId, space, p, pending, slot);
            }
            await _savePayload(opId, p);
          case 'version_conflict':
            await _stageOrDropSlot(opId, space, p, pending, {
              'scopeId': e.body['scopeId'],
              'kind': e.body['kind'],
            });
          case 'stale_key_epoch':
            final fresh = await _api.getSpace(spaceId);
            if (_serverOutcome(fresh, p).done) {
              return _finishRotation(opId, fresh, p, resendKeys: false);
            }
            await _discardRotation(
              opId,
              scopeId,
              p['epoch'] as int,
              pending?.commitment,
            );
            await refresh(spaceId);
            return RotationResult.superseded;
          default:
            rethrow;
        }
      }
    }
    throw const SpaceServiceException('conflict');
  }

  Future<RotationResult> _finishRotation(
    String opId,
    SpaceDto space,
    Map<String, dynamic> p, {
    required bool resendKeys,
  }) async {
    final scopeId = p['scopeId'] as String;
    final epoch = p['epoch'] as int;
    final pending = p['commitment'] == null
        ? null
        : await keys.pending(scopeId, epoch);
    // WHY also the promoted key: the key is promoted before the resend. If
    // the resend then fails, the next resume finds no PENDING key any more;
    // looking only there, it would drop the outbox entry and the members
    // that were never sent the key would never be.
    final commitment = p['commitment'] == null
        ? null
        : base64Decode(p['commitment'] as String);
    final committed =
        pending ??
        (commitment == null ? null : await keys.verified(scopeId, epoch));
    if (pending != null) await keys.promote(pending);
    if (committed != null &&
        resendKeys &&
        constantTimeEquals(committed.commitment, commitment!)) {
      // A crash after the commit: members that were not sent the key yet
      // get it now (`delivered` names the others). Same sender, same
      // server-side device check as the first distribution.
      await _deliverKey(
        opId,
        space.spaceId,
        p,
        await _scopeMembers(space, scopeId),
        committed,
      );
    }
    if (committed != null && scopeId == space.spaceId) {
      await (_db.update(_db.spaceInvitesLocal)
            ..where((i) => i.spaceId.equals(space.spaceId)))
          .write(SpaceInvitesLocalCompanion(keyEpoch: Value(epoch)));
    }
    await _dropOutbox(opId);
    _step('rotate:f');
    try {
      await refresh(space.spaceId);
    } finally {
      // The new key is current now: our own devices that the distribution
      // skipped are served, and tracked, by the marker pass.
      //
      // WHY in `finally` (review 9): the outbox entry is gone, so nothing
      // resumes this operation. A refetch that fails here (429 at the end
      // of a rotation, offline right after the commit) used to skip the
      // pass, and a skipped own device waited for the next sync. The pass
      // needs nothing from the refetch (the key was promoted above), never
      // throws, and hands its own failure to the retry timer.
      if (committed != null) await _serveOwnDevicesAfter([committed]);
    }
    return RotationResult.committed;
  }

  // -------------------------------------------------------------------------
  // Outbox
  // -------------------------------------------------------------------------

  /// Resumes every pending create, channel create and rotation (app start,
  /// reconnect). Transient failures keep the entry for the next run.
  Future<void> resumeOutbox() async {
    final entries = await (_db.select(
      _db.spaceOutbox,
    )..orderBy([(o) => OrderingTerm.asc(o.createdAt)])).get();
    for (final e in entries) {
      try {
        switch (e.kind) {
          case 'create':
            await _runCreate(e.id);
          case 'channel-create':
            await _runChannelCreate(e.id);
          case 'rotate':
            final p = jsonDecode(e.payload) as Map<String, dynamic>;
            final scopeId = p['scopeId'] as String;
            if (!_rotating.add(scopeId)) continue;
            try {
              await _runRotation(e.id, resumed: true);
            } finally {
              _rotating.remove(scopeId);
            }
        }
      } on Exception catch (e) {
        // The window is used up: every further entry would be refused
        // too. Stop the pass; the operation that hit the limit has
        // scheduled the next one ([_resumedAfterRateLimit]).
        if (_rateLimited(e)) break;
        // Anything else (offline, a refusal, a transport error while a
        // key was encrypted) is this entry's problem: the others still
        // get their turn.
        continue;
      }
    }
  }
}
