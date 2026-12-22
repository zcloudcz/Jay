// ---------------------------------------------------------------------------
// space_controller.dart - app state of spaces and channels (package S09)
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md sections 6 (flows) and 8 (data for the
// UI and user actions); ui.md section 3 for which states the screens need.
// Every state change goes through SpaceService (calltype_core); this class
// only reads drift rows, keeps the last server listing per space for the
// detail view and turns every refusal into
// a [SpaceFailure]. No widget and no text lives here (the screens are S11).
// ---------------------------------------------------------------------------

import 'dart:async';
import 'package:calltype_core/messaging/profile.dart' show capabilityProfile;
import 'dart:convert';

import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/devices/identity_key_sync.dart';
import 'package:calltype_core/messaging/identity_key.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/signalr_client.dart' as core;
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/lost_channels.dart';
import 'package:calltype_core/spaces/signer_resolver.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/spaces/space_key_store.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import '../chat/message_inbox_service.dart' show MessageProcessingQueue;
import '../../shared/models/member_names.dart';
import '../devices/device_service.dart' show OwnLinkEvent;
import 'space_control_queue.dart';
import 'space_error.dart';
import 'space_models.dart';

/// Capabilities this build publishes, in full, at every start (A20): a
/// device that lost one (downgrade, web rollback) withdraws it, so senders
/// stop sending it control messages it cannot read. Later packages add
/// theirs here.
// `runs1`: the inbox handles `bot-run-state` (arch-steering-model.md 2.3).
// `idkey1`: the inbox accepts `identity-key` from own devices (spec
// 2026-12-17-any-device-management C2), published since 1.6.0. Not
// published while the switch is off: the full list is sent at every
// start, so a build that published it withdraws it.
// `idmove1`: DeviceDirectory verifies a known identity that became a
// companion, so the hub requires every device from this app (review 11).
// `gcall1`: group calls; the server rings only devices that publish it.
// `bgsync1` (iOS only, see [appCapabilitiesFor]): the app syncs chat
// messages when a push wakes it; the server then adds content-available.
const appCapabilities = [
  capabilitySpaces,
  capabilityDelegation,
  capabilityRuns,
  if (identityKeyCopyEnabled) capabilityIdentityKey,
  capabilityIdentityMove,
  capabilityGroupCalls,
  // The shared inbox (foreground and headless) stores profile controls sealed.
  capabilityProfile,
];

/// [appCapabilities] plus what only one platform has. WHY iOS only for
/// `bgsync1`: the token makes the server add `content-available` to the
/// APNs alert; Android is woken by the unchanged FCM message and needs no
/// token, and the full list is published at every start, so a build
/// without background sync withdraws it by itself.
List<String> appCapabilitiesFor({required bool ios}) => [
  ...appCapabilities,
  if (ios) capabilityBackgroundSync,
];

/// The objects one opened device needs for spaces.
class SpaceRuntime {
  SpaceRuntime({
    required this.service,
    required this.api,
    required this.capabilities,
    this.canvas,
    this.identityKeys,
  });

  final SpaceService service;
  final SpaceApi api;
  final CapabilityDirectory capabilities;

  /// The canvas editor over the same service (S19); null only in tests
  /// that build a runtime by hand.
  final CanvasService? canvas;

  /// Copies the identity signing key between own devices (spec
  /// 2026-12-17-any-device-management C2); null only in tests that build a
  /// runtime by hand.
  final IdentityKeySync? identityKeys;
}

/// Sends a space control message through the inbox's processing queue.
///
/// WHY: the send encrypts with the pairwise ratchet, and the inbox decrypts
/// with the same ratchet. Both write the session row; running them
/// concurrently could store a stale chain. Every ratchet use of the app goes
/// through [MessageProcessingQueue] (MessageSender does too).
class QueuedSpaceControlSender implements GuardedSpaceControlSender {
  QueuedSpaceControlSender(this._db, this._inner);

  final AppDatabase _db;
  final SpaceControlSender _inner;

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) => MessageProcessingQueue.forDatabase(_db).run(
    () => _inner.send(
      deviceId: deviceId,
      toIdentity: toIdentity,
      type: type,
      body: body,
    ),
  );

  /// Device-list refreshes run in the same queue, so between [allowed] and
  /// the encryption no revocation can be stored.
  @override
  Future<bool> sendIf({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
    required Future<bool> Function() allowed,
  }) => MessageProcessingQueue.forDatabase(_db).run(() async {
    if (!await allowed()) return false;
    await _inner.send(
      deviceId: deviceId,
      toIdentity: toIdentity,
      type: type,
      body: body,
    );
    return true;
  });
}

/// The app's wiring of [SpaceService]; the same function builds it in tests
/// so flows run exactly the production composition.
SpaceRuntime buildSpaceRuntime({
  required AppDatabase database,
  required SpaceApi api,
  required ApiClient apiClient,
  required DeviceDirectory directory,
  required KeyManager keyManager,
  required SessionManager sessionManager,
  required core.SignalRClient hub,
  bool Function(String identityId)? linkExpectedFrom,
  // Only tests of the kept C2 code pass true (see identityKeyCopyEnabled).
  bool identityKeyCopy = identityKeyCopyEnabled,
}) {
  final capabilities = CapabilityDirectory(api: api);
  final signers = SignerResolver(
    api: api,
    identities: DriftProtocolStore(database),
    selfDeviceId: directory.selfDeviceId,
    selfSigningKey: () async =>
        (await (await keyManager.getSigningKeyPair()).extractPublicKey()).bytes,
  );
  final sender = QueuedSpaceControlSender(
    database,
    HubSpaceControlSender(
      fanout: FanoutSender(
        directory: directory,
        sessions: sessionManager,
        apiClient: apiClient,
      ),
      hub: hub,
    ),
  );
  // Keys go to own devices only after the own list was re-read and
  // verified in this very pass (a revoked companion must never get one).
  // In the inbox queue like every list refresh: it may pin the primary,
  // which creates a session.
  Future<void> ensurePinned(String deviceId) async {
    if (!await sessionManager.hasSession(deviceId)) {
      await sessionManager.initiateSession(
        deviceId,
        await apiClient.getKeyBundle(deviceId),
      );
    }
  }

  Future<List<String>> verifiedOwnDevices() =>
      MessageProcessingQueue.forDatabase(
        database,
      ).run(() => directory.refreshOwnDevices(ensurePinned: ensurePinned));
  final identityKey = IdentitySigningKey(
    keys: keyManager,
    identities: DriftProtocolStore(database),
    selfDeviceId: directory.selfDeviceId,
    selfIdentityId: () => directory.selfIdentityId,
    copyEnabled: identityKeyCopy,
  );
  final service = SpaceService(
    api: api,
    db: database,
    keyStore: DriftSpaceKeyStore(database),
    signers: signers,
    capabilities: capabilities,
    sender: sender,
    selfDeviceId: directory.selfDeviceId,
    selfIdentityId: () => directory.selfIdentityId,
    signingKey: keyManager.getSigningKeyPair,
    devicesOf: directory.devicesOf,
    verifiedOwnDevices: verifiedOwnDevices,
    // Invite secrets follow from the identity key (review 12): the copy
    // this device holds, checked against the pin on every read, or null
    // on a companion that was not sent it yet. While C2 is off (1.5.0)
    // only the primary has it: a companion makes invites with a random
    // secret, as before, and shows the primary's as "on another device".
    identitySeed: identityKey.seedToShare,
  );
  // The identity signing key travels to own devices under the same rules
  // and through the same queue and relay as the space keys above. Built
  // also while C2 is off: it then sends nothing and drops what arrives.
  final identityKeys = IdentityKeySync(
    db: database,
    key: identityKey,
    sender: sender,
    capabilities: capabilities,
    selfDeviceId: directory.selfDeviceId,
    selfIdentityId: () => directory.selfIdentityId,
    verifiedOwnDevices: verifiedOwnDevices,
    devicesOf: directory.devicesOf,
    // A key that arrives before this device applied its own link waits
    // in the control queue instead of being dropped.
    linkExpectedFrom: linkExpectedFrom,
    // Accepted only in the queue the wipes run in (DeviceService).
    exclusive: MessageProcessingQueue.forDatabase(database).run,
  );
  // The editor reads through the SAME shared reader the bots use, so a
  // canvas the app accepts is exactly one a bot would accept.
  final canvas = CanvasService(
    db: database,
    spaces: service,
    api: api,
    reader: CanvasReader(
      api: api,
      keys: service.keys,
      signers: signers,
      cache: DriftCanvasCache(database),
      onMissingKey: (spaceId) =>
          unawaited(service.requestMissingKeys(spaceId).catchError((_) => 0)),
    ),
  );
  return SpaceRuntime(
    service: service,
    api: api,
    capabilities: capabilities,
    canvas: canvas,
    identityKeys: identityKeys,
  );
}

class SpaceController extends ChangeNotifier {
  SpaceController({
    required AppDatabase database,
    required SpaceRuntime? Function() runtime,
    SpaceControlQueue? controls,
    Stream<Map<String, dynamic>>? spaceChanged,
    Stream<OwnLinkEvent>? linkEvents,
    List<String> capabilities = appCapabilities,
    DateTime Function()? now,
    this.ownDeviceRetryAfter = const Duration(seconds: 61),
  }) : _db = database,
       _runtimeFactory = runtime,
       _controls = controls,
       _spaceChanged = spaceChanged,
       _linkEvents = linkEvents,
       _capabilities = capabilities,
       _now = now ?? DateTime.now;

  /// How long after a failed key push to the own devices the controller
  /// tries again by itself: just over the API's one minute rate window,
  /// so a pass that ran into 429 starts with a fresh budget.
  final Duration ownDeviceRetryAfter;

  /// Called when this device stored the identity signing key it was sent
  /// (it can sign delegations now). Set by the app once the delegation
  /// service exists; the space runtime is the only receiver of that
  /// message, and nothing else listened to it.
  void Function()? onIdentityKeyStored;

  final AppDatabase _db;
  final SpaceRuntime? Function() _runtimeFactory;
  final SpaceControlQueue? _controls;
  final Stream<Map<String, dynamic>>? _spaceChanged;
  final Stream<OwnLinkEvent>? _linkEvents;
  final List<String> _capabilities;
  final DateTime Function() _now;

  SpaceRuntime? _runtime;
  final _subscriptions = <StreamSubscription<Object?>>[];
  StreamSubscription<String>? _serviceChanges;
  bool _disposed = false;
  Future<void>? _loadRun;
  bool _loadAgain = false;

  /// Null until the first sync; false when the server has no spaces (old
  /// server): the UI hides spaces and Home works as today.
  bool? get supported => _supported;
  bool? _supported;

  /// Spaces this identity is a member of, in the user's order.
  List<SpaceListItem> get spaces => List.unmodifiable(_spaces);
  List<SpaceListItem> _spaces = const [];

  /// Spaces that were deleted or that this identity left or was removed
  /// from: their channels keep their history read only (flow 8).
  List<SpaceListItem> get removedSpaces => List.unmodifiable(_removed);
  List<SpaceListItem> _removed = const [];

  /// The last [sync] refusal (null after a good one), for a Retry hint.
  SpaceFailure? get lastSyncError => _lastSyncError;
  SpaceFailure? _lastSyncError;

  final _details = <String, SpaceDetail>{};
  final _listings = <String, SpaceDto>{};

  /// The detail last built by [loadDetail], if any.
  SpaceDetail? detail(String spaceId) => _details[spaceId];

  /// The service, built once the device is open (a fresh install gets its
  /// identity during onboarding).
  SpaceService? get service => _ensureRuntime()?.service;

  /// The canvas editor (S19), built with the service.
  CanvasService? get canvas => _ensureRuntime()?.canvas;

  /// Home = every conversation outside a space: 1:1 chats, bot chats and
  /// standalone groups, exactly as before spaces (README migration).
  static bool isHomeConversation(Conversation c) => c.spaceId == null;

  SpaceRuntime? _ensureRuntime() {
    if (_runtime != null) return _runtime;
    final runtime = _runtimeFactory();
    if (runtime == null) return null;
    _runtime = runtime;
    final svc = runtime.service;
    _serviceChanges = svc.changes.listen((_) => unawaited(load()));
    // A pass the service ran itself (after a rotation, a create) left an
    // own device unserved: a new event, so the retry count starts again.
    svc.onOwnDevicesUnserved = () {
      _ownDeviceRetries = 0;
      _retryOwnDevicesLater();
    };
    _controls?.handler =
        ({
          required String type,
          required String body,
          required String senderDeviceId,
          required String senderIdentityId,
        }) async {
          if (type == spaceKeyType) {
            await svc.handleKeyMessage(
              senderIdentityId: senderIdentityId,
              body: body,
            );
          } else if (type == spaceKeyRequestType) {
            await svc.handleKeyRequest(
              senderDeviceId: senderDeviceId,
              senderIdentityId: senderIdentityId,
              body: body,
            );
          } else if (type == identityKeyType) {
            // Throws while the primary is not pinned yet: the row stays
            // queued and is handled at the next drain.
            final outcome = await runtime.identityKeys?.handleMessage(
              senderIdentityId: senderIdentityId,
              body: body,
            );
            if (outcome == IdentityKeyOutcome.stored) {
              onIdentityKeyStored?.call();
            }
          } else if (type == identityKeyRequestType) {
            final serve =
                await runtime.identityKeys?.handleRequest(
                  senderDeviceId: senderDeviceId,
                  senderIdentityId: senderIdentityId,
                  body: body,
                ) ??
                false;
            if (serve) {
              // A new event, like a link: the retry count starts again.
              // Not awaited: the pass refreshes the own list in the queue
              // this handler may run in.
              _ownDeviceRetries = 0;
              unawaited(_serveOwnDevices(spaceKeys: false));
            }
          }
        };
    return runtime;
  }

  /// Subscribes to the hub's `SpaceChanged` and to local row changes (unread
  /// counts, names) and loads the cached rows. Call once at app start.
  Future<void> start() async {
    final changed = _spaceChanged;
    if (changed != null) {
      _subscriptions.add(
        changed.listen((event) => unawaited(_onSpaceChanged(event))),
      );
    }
    final links = _linkEvents;
    if (links != null) {
      _subscriptions.add(
        links.listen((event) => unawaited(_onLinkEvent(event))),
      );
    }
    _subscriptions.add(
      _db.select(_db.spaces).watch().listen((_) => unawaited(load())),
    );
    _subscriptions.add(
      (_db.select(_db.conversations)..where((c) => c.spaceId.isNotNull()))
          .watch()
          .listen((_) => unawaited(load())),
    );
    // S3 (1.9.0): the member rows of an open space carry the viewer's
    // names for them. They were read once per load, so a nickname that
    // arrived later (contact sync on a companion, a rename on the phone)
    // or a member row the service wrote later never showed.
    _subscriptions.add(
      _db.select(_db.contacts).watch().listen((_) => _reloadDetails()),
    );
    _subscriptions.add(
      _db.select(_db.spaceMembers).watch().listen((_) => _reloadDetails()),
    );
    await load();
  }

  Future<void> _onSpaceChanged(Map<String, dynamic> event) async {
    final svc = service;
    if (svc == null) return;
    try {
      final spaceId = (event['spaceId'] as String?)?.toLowerCase();
      // The event is never trusted, only the refetch it causes (as in
      // SpaceService.handleSpaceChanged). WHY the answer is kept: the
      // detail is rebuilt from the cached listing, and a stale one kept
      // showing a channel this identity had just been removed from and
      // hid nothing a newer listing dropped (review 2 of 1.9.0).
      if (spaceId != null) _listed(spaceId, await svc.refresh(spaceId));
      final scopeId = (event['scopeId'] as String?)?.toLowerCase();
      // Section 1.2: a canvas change refreshes the canvas of its scope.
      if (event['reason'] == 'canvas' && spaceId != null) {
        await canvas?.refresh(spaceId, scopeId ?? spaceId);
      }
      if (spaceId != null && _details.containsKey(spaceId)) {
        await loadDetail(spaceId, refresh: false);
      }
    } on Object {
      // The next connect refetches everything (flow 7).
    }
  }

  /// The own device list changed (flow 7, "after linking").
  ///
  /// WHY: linking does not reconnect the hub, and [sync] used to run only
  /// on a connect. A device that had just become a companion therefore kept
  /// the (empty) space list of the standalone identity it was a moment ago,
  /// until the app was restarted; and the primary never sent the new device
  /// any key.
  Future<void> _onLinkEvent(OwnLinkEvent event) async {
    try {
      switch (event) {
        case OwnLinkEvent.becameCompanion:
          // Now the server answers GET /spaces for the identity we joined;
          // missing keys are asked for inside the refresh. A sync already
          // in flight (started before the link) is followed by a fresh one.
          await sync();
        case OwnLinkEvent.companionsAdded:
          // Forced: the new device may be an earlier companion that was
          // wiped and linked again under the same id. What it was sent
          // before is forgotten first, so a push that fails partway is
          // completed by the next sync.
          _ownDeviceRetries = 0;
          await _serveOwnDevices(force: true);
      }
    } on Object {
      // The next connect syncs and serves unserved devices again.
    }
  }

  /// Pushes the space keys ([spaceKeys]) and the identity signing key
  /// ([identityKey]) to
  /// the own devices that lack them, and tries again by itself when a
  /// push failed.
  ///
  /// WHY a timer: both pushes used to be retried only by the next link
  /// event or reconnect. A link is exactly when the API budget is used up
  /// (the space key sync before it), so the identity key push often met a
  /// 429 or a missing key bundle; with both devices staying connected
  /// nothing ever tried again, and the new desktop could read the spaces
  /// but not issue delegations, with no hint why. The identity key has no
  /// request flow the new device could use instead. A retry is an
  /// ordinary pass (never forced: the forced pass already forgot the
  /// markers before it failed), bounded, and one timer at a time.
  /// Before a linked device deletes itself (AccountDeletionService): one
  /// tracked pass of every space and channel key this device holds to its
  /// other devices. True when nothing is left: every own device was sent
  /// every key and the hub accepted it (the server keeps such a message
  /// for the same identity when the sender is deleted). Throws when the
  /// own list could not be confirmed or the hub is away.
  Future<bool> handOverKeysToOwnDevices() async {
    final runtime = _ensureRuntime();
    // No spaces on this device: nothing it alone could hold.
    if (runtime == null) return true;
    // Forced and after the pending operations: see the service method.
    return runtime.service.handOverKeysBeforeDeletion();
  }

  Future<void> _serveOwnDevices({
    bool force = false,
    bool spaceKeys = true,
    bool identityKey = true,
  }) async {
    final runtime = _ensureRuntime();
    if (runtime == null) return;
    var failed = false;
    // Each in its own try: a failure of one push must not cost the new
    // device the other one.
    if (spaceKeys) {
      try {
        await runtime.service.shareKeysWithOwnDevices(force: force);
        // Like the identity key below: a device whose capability or key
        // bundle was not there yet is tried again.
        if (runtime.service.ownShareIncomplete) failed = true;
      } on Object {
        failed = true;
      }
    }
    try {
      final identityKeys = identityKey ? runtime.identityKeys : null;
      await identityKeys?.shareWithOwnDevices(force: force);
      // A pass that ended normally but left a device unserved (bundle not
      // there yet, capability not published yet) is retried like a failed
      // one: nothing else would try while both devices stay connected.
      if (identityKeys?.incomplete ?? false) failed = true;
    } on Object {
      // The own list could not be confirmed, the budget is used up or the
      // hub is away: nothing more was sent.
      failed = true;
    }
    if (failed) {
      _retryOwnDevicesLater();
    } else if (spaceKeys && identityKey) {
      // Only a pass that covered both may say that nothing is left.
      _ownDeviceRetries = 0;
    }
  }

  /// One bounded retry timer for every push to own devices: the passes
  /// of [_serveOwnDevices] and the ones the service starts itself after a
  /// key became current (SpaceService.onOwnDevicesUnserved).
  void _retryOwnDevicesLater() {
    if (_disposed ||
        _ownDeviceRetry != null ||
        _ownDeviceRetries >= _maxOwnDeviceRetries) {
      return;
    }
    _ownDeviceRetries++;
    _ownDeviceRetry = Timer(ownDeviceRetryAfter, () {
      _ownDeviceRetry = null;
      unawaited(_serveOwnDevices());
    });
  }

  /// A companion without the identity signing key asks its own devices
  /// for it (IdentityKeySync.requestFromOwnDevices). Only after its
  /// capabilities were published: a holder sends the key to a device that
  /// lists `idkey1`.
  ///
  /// WHY (review 4 of 1.6.0): [_maxOwnDeviceRetries] bounds the holders'
  /// pushes. A device that publishes `idkey1` later (the app was updated
  /// after the phone's) was never served while both stayed connected,
  /// because a publication notifies nobody.
  Future<void> _requestIdentityKey(SpaceRuntime runtime) async {
    try {
      await runtime.identityKeys?.requestFromOwnDevices();
    } on Object {
      // Offline or the own list could not be confirmed: the next sync
      // asks again (nothing was recorded).
    }
  }

  /// Publishes this device's capability list. False = the server has no
  /// such route (it predates spaces); null = it failed for now and a
  /// bounded retry is scheduled.
  ///
  /// WHY a retry of its own (review 10): a failed publication used to
  /// wait for the next connect. A device that was just linked publishes
  /// `idkey1` in the sync of the link, exactly when the API budget is
  /// used up; after one 429 or 5xx its capability stayed unknown while
  /// both devices remained online, the phone's bounded retries of the
  /// identity key push all found "not capable", and delegations could not
  /// be issued from the new device with no hint why. Same timer length
  /// and bound as the own-device pushes (longer than the rate window).
  Future<bool?> _publishCapabilities(SpaceRuntime runtime) async {
    try {
      await runtime.capabilities.publish(
        runtime.service.selfDeviceId,
        _capabilities,
      );
      _capabilityRetries = 0;
      return true;
    } on SpaceApiException catch (e) {
      if (e.status == 404) return false;
      // A refusal that will not change (400, 403) is not asked again.
      if (!e.isOffline &&
          e.status != 408 &&
          e.status != 429 &&
          e.status < 500) {
        return null;
      }
    } on Object {
      // A transport error outside the API layer: transient as well.
    }
    if (_disposed ||
        _capabilityRetry != null ||
        _capabilityRetries >= _maxOwnDeviceRetries) {
      return null;
    }
    _capabilityRetries++;
    _capabilityRetry = Timer(ownDeviceRetryAfter, () {
      _capabilityRetry = null;
      final current = _runtime;
      if (_disposed || current == null) return;
      unawaited(() async {
        // Published at last: the sync that would have asked for the
        // identity key ran while holders could not see the capability.
        if (await _publishCapabilities(current) == true) {
          await _requestIdentityKey(current);
        }
      }());
    });
    return null;
  }

  Timer? _capabilityRetry;
  int _capabilityRetries = 0;

  /// A failure that outlasts these (offline for minutes) is picked up by
  /// the sync of the next connect, which starts the count again.
  static const _maxOwnDeviceRetries = 5;
  Timer? _ownDeviceRetry;
  int _ownDeviceRetries = 0;

  /// Flow 7 at app start and on every (re)connect: publishes the full
  /// capability list, refetches the spaces, resumes pending operations and
  /// processes queued key messages.
  ///
  /// Single-flight: a call while a sync runs does not start a second one
  /// next to it. It marks the running one dirty, which then runs ONCE more
  /// after it finished, and returns the future that covers that rerun.
  ///
  /// WHY: two overlapping passes reconcile two `GET /spaces` snapshots in
  /// whatever order their requests return. A connect sync that started
  /// while this device was still standalone holds an empty list; when it
  /// finished after the sync of the link event, it marked every space the
  /// link had just brought as removed and deleted their keys and cached
  /// canvases. With one pass at a time the sync a link asks for always
  /// STARTS after the one in flight, so the newest snapshot is reconciled
  /// last. (The service additionally refuses to remove anything on a
  /// snapshot of a former identity, [SpaceSnapshotStale].)
  Future<void> sync() {
    final running = _syncRun;
    if (running != null) {
      _syncAgain = true;
      return running;
    }
    final run = _syncLoop().whenComplete(() => _syncRun = null);
    _syncRun = run;
    return run;
  }

  Future<void>? _syncRun;
  bool _syncAgain = false;

  Future<void> _syncLoop() async {
    do {
      _syncAgain = false;
      await _syncOnce();
    } while (_syncAgain && !_disposed);
  }

  Future<void> _syncOnce() async {
    final runtime = _ensureRuntime();
    if (runtime == null) return;
    final svc = runtime.service;
    // A sync starts the retry count of the publication again, like the
    // one of the own-device pushes below.
    _capabilityRetry?.cancel();
    _capabilityRetry = null;
    _capabilityRetries = 0;
    final published = await _publishCapabilities(runtime);
    if (published == false) return _unsupported();
    var snapshotStale = false;
    try {
      // The push to own devices is ours (below): the one inside
      // refreshAll swallows its failure, and the retry never heard of it.
      await svc.refreshAll(shareWithOwnDevices: false);
      _supported = true;
      _lastSyncError = null;
    } on SpaceApiException catch (e) {
      // Only `GET /spaces` itself can answer 404 out of refreshAll (a gone
      // space is handled inside): the server predates spaces.
      if (e.status == 404) return _unsupported();
      _lastSyncError = spaceFailureOf(e);
    } on SpaceSnapshotStale {
      // The identity changed under the pass (a link): its list was for
      // the former identity and was dropped. Not an error to show; run
      // again even if the link event has not asked yet.
      _syncAgain = true;
      snapshotStale = true;
    } on Object catch (e) {
      _lastSyncError = spaceFailureOf(e);
    }
    // WHY the space keys are pushed from here and not inside refreshAll
    // (review 8): a link made while this device was offline is first seen
    // by this sync. Inside refreshAll a transient failure (429 right
    // after the refetch, a capability or bundle not there yet) was
    // swallowed, and the companion waited for the next reconnect although
    // the retry timer exists. Same place in the order as before (after
    // the refetch, before the drain). Not for a snapshot of the identity
    // this device was before a link: the sync that follows does it.
    _ownDeviceRetries = 0;
    if (!snapshotStale) await _serveOwnDevices(identityKey: false);
    await _controls?.drain();
    // After the drain: a companion that has just been handed the identity
    // key passes it on in the same pass (a phone in the background would
    // not). Devices served before are skipped by their marker.
    await _serveOwnDevices(spaceKeys: false);
    // After the drain as well: a key that waited in the queue is stored
    // by now, and a device that holds it asks nobody.
    if (published == true && !snapshotStale) {
      await _requestIdentityKey(runtime);
    }
    await load();
  }

  void _unsupported() {
    _supported = false;
    _notify();
  }

  /// Rebuilds [spaces] and [removedSpaces] from drift. A call while a
  /// rebuild runs joins it and makes it read once more, so the returned
  /// future always covers the rows as they were at the call.
  Future<void> load() {
    final running = _loadRun;
    if (running != null) {
      _loadAgain = true;
      return running;
    }
    final run = _loadLoop().whenComplete(() => _loadRun = null);
    _loadRun = run;
    return run;
  }

  bool _detailReload = false;

  /// Rebuilds every loaded space detail from the local tables (no
  /// request). Changes that arrive together are one pass.
  void _reloadDetails() {
    if (_detailReload || _disposed || _details.isEmpty) return;
    _detailReload = true;
    scheduleMicrotask(() async {
      _detailReload = false;
      for (final spaceId in _details.keys.toList()) {
        if (_disposed) return;
        try {
          await loadDetail(spaceId, refresh: false);
        } catch (_) {
          // A space that just went away: its own event removes the detail.
        }
      }
    });
  }

  Future<void> _loadLoop() async {
    do {
      _loadAgain = false;
      await _load();
    } while (_loadAgain && !_disposed);
    _notify();
  }

  Future<void> _load() async {
    // Row order = the order this device learned of the spaces; the last
    // tie-breaker of the list order.
    final rows = await (_db.select(
      _db.spaces,
    )..orderBy([(s) => OrderingTerm.asc(s.rowId)])).get();
    final arrival = {for (var i = 0; i < rows.length; i++) rows[i].id: i};
    final convs = await (_db.select(
      _db.conversations,
    )..where((c) => c.spaceId.isNotNull())).get();
    final unread = <String, int>{}, threadUnread = <String, int>{};
    for (final c in convs) {
      unread[c.spaceId!] = (unread[c.spaceId!] ?? 0) + c.unreadCount;
      threadUnread[c.spaceId!] =
          (threadUnread[c.spaceId!] ?? 0) + c.threadUnreadCount;
    }
    final svc = _runtime?.service;
    final items = <SpaceListItem>[];
    final removed = <SpaceListItem>[];
    for (final r in rows) {
      final item = SpaceListItem(
        spaceId: r.id,
        state: _stateOf(r),
        role: r.role,
        keyState: r.deleted
            ? SpaceKeyState.removed
            : svc == null
            ? SpaceKeyState.listed
            : await svc.keyState(r.id),
        sortOrder: r.sortOrder,
        memberCount: r.memberCount,
        unread: unread[r.id] ?? 0,
        threadUnread: threadUnread[r.id] ?? 0,
        rekeyPending: r.rekeyPending,
        joinedAt: r.joinedAt,
      );
      (r.deleted ? removed : items).add(item);
    }
    int byUserOrder(SpaceListItem a, SpaceListItem b) {
      final r = _byUserOrder(a, b);
      return r != 0 ? r : arrival[a.spaceId]!.compareTo(arrival[b.spaceId]!);
    }

    items.sort(byUserOrder);
    removed.sort(byUserOrder);
    _spaces = items;
    _removed = removed;
  }

  /// The user's manual order; spaces never moved (sortOrder 0) follow, the
  /// oldest membership first, so a new space appears at the end. Ties fall
  /// to the arrival order on this device (see [_load]).
  static int _byUserOrder(SpaceListItem a, SpaceListItem b) {
    final ao = a.sortOrder == 0 ? 1 << 30 : a.sortOrder;
    final bo = b.sortOrder == 0 ? 1 << 30 : b.sortOrder;
    if (ao != bo) return ao.compareTo(bo);
    final aj = a.joinedAt?.millisecondsSinceEpoch ?? 0;
    final bj = b.joinedAt?.millisecondsSinceEpoch ?? 0;
    return aj.compareTo(bj);
  }

  static SpaceState? _stateOf(Space row) {
    final json = row.stateJson;
    if (json == null) return null;
    try {
      return SpaceState.fromJson(_decodeMap(json));
    } on FormatException {
      return null;
    }
  }

  /// Moves [spaceId] to [toIndex] of [spaces] (drag or Move up/down). Local
  /// only; carried by backups and history transfer.
  Future<void> moveSpace(String spaceId, int toIndex) async {
    final order = [for (final s in _spaces) s.spaceId];
    if (!order.remove(spaceId)) return;
    order.insert(toIndex.clamp(0, order.length), spaceId);
    await _db.transaction(() async {
      for (var i = 0; i < order.length; i++) {
        await (_db.update(_db.spaces)..where((s) => s.id.equals(order[i])))
            .write(SpacesCompanion(sortOrder: Value(i + 1)));
      }
    });
    await load();
  }

  // -------------------------------------------------------------------------
  // Detail
  // -------------------------------------------------------------------------

  /// Builds the detail of [spaceId]. With [refresh] the server is asked
  /// first (flow 7); offline the cached rows are used ([SpaceDetail.fresh]
  /// false). Null when this device knows nothing about the space.
  Future<SpaceDetail?> loadDetail(String spaceId, {bool refresh = true}) =>
      _loadDetail(spaceId, refresh: refresh);

  /// Permission checks must distinguish a capacity failure from stale history.
  /// Unlike display refreshes this path never hides a failed live request.
  Future<SpaceDetail?> loadDetailForPermission(String spaceId) =>
      _loadDetail(spaceId, refresh: true, requireFresh: true);

  Future<SpaceDetail?> _loadDetail(
    String spaceId, {
    required bool refresh,
    bool requireFresh = false,
  }) async {
    final svc = service;
    if (svc == null) return null;
    var fresh = false;
    if (refresh) {
      try {
        final dto = await svc.refresh(spaceId);
        if (dto == null) {
          _listings.remove(spaceId);
        } else {
          _listings[spaceId] = dto;
          fresh = true;
        }
      } on Object {
        if (requireFresh) rethrow;
        // Offline or refused: cached rows below.
      }
    } else {
      fresh = _listings.containsKey(spaceId);
    }
    final row = await svc.localSpace(spaceId);
    if (row == null) {
      _details.remove(spaceId);
      _notify();
      return null;
    }
    final detail = await _buildDetail(svc, row, _listings[spaceId], fresh);
    _details[spaceId] = detail;
    _notify();
    return detail;
  }

  Future<SpaceDetail> _buildDetail(
    SpaceService svc,
    Space row,
    SpaceDto? dto,
    bool fresh,
  ) async {
    final state = _stateOf(row);
    final convs = {
      for (final c in await (_db.select(
        _db.conversations,
      )..where((c) => c.spaceId.equals(row.id))).get())
        c.id: c,
    };
    final settings =
        dto?.settings ??
        SpaceSettings.fromJson(_decodeMap(row.settingsJson ?? '{}'));
    final defaultChannel = dto?.defaultChannelId ?? row.defaultChannelId;
    // Server listing order = creation order (A3), else the local rows.
    // Plus the channels this device created after that listing was taken:
    // they are shown before the next listing arrives (S2).
    //
    // WHY not every local row the listing lacks (review 2 of 1.9.0): a
    // channel this identity was removed from, or one deleted on the
    // server, keeps its conversation as read-only history. The refresh
    // that brought the listing marked each of those as lost
    // (`SpaceService._reconcileChannels`), so "not listed and not marked"
    // is exactly "created since"; without the check a removed private
    // channel came back into the list as a member channel.
    final listed = {for (final c in dto?.channels ?? const []) c.groupId};
    final unlisted = [
      for (final c in convs.values)
        if (!listed.contains(c.id)) c.id,
    ];
    final lost = dto == null || unlisted.isEmpty
        ? const <String>{}
        : {
            for (final r
                in await (_db.select(_db.backupState)..where(
                      (r) => r.key.isIn([
                        for (final id in unlisted) '$lostChannelKeyPrefix$id',
                      ]),
                    ))
                    .get())
              r.key.substring(lostChannelKeyPrefix.length),
          };
    final ids = dto != null
        ? [
            for (final c in dto.channels) c.groupId,
            for (final id in unlisted)
              if (!lost.contains(id)) id,
          ]
        : [for (final c in convs.values) c.id];
    final arranged = (state ?? const SpaceState(name: '-')).arrange(ids);
    final channels = <SpaceChannelRow>[];
    for (final entry in arranged) {
      final c = dto?.channel(entry.id);
      final conv = convs[entry.id];
      final isMember = c?.isMember ?? conv != null;
      // Owners and admins see private channels they are not in: no name,
      // no history (ui.md "Private channel" placeholder).
      final named = isMember && conv != null && conv.channelStateVersion > 0;
      channels.add(
        SpaceChannelRow(
          groupId: entry.id,
          name: named ? conv.title : null,
          visibility: c?.visibility ?? conv?.channelVisibility ?? 'open',
          isMember: isMember,
          category: entry.category,
          archived: (c?.archived ?? false) || (conv?.channelArchived ?? false),
          isDefault: entry.id == defaultChannel,
          unread: conv?.unreadCount ?? 0,
          threadUnread: conv?.threadUnreadCount ?? 0,
          memberCount: c?.memberCount ?? 0,
          deviceCount: c?.deviceCount ?? 0,
          managers: c?.managers ?? const [],
          botDeviceIds: c?.botDeviceIds ?? const [],
          rekeyPending: c?.rekeyPending ?? false,
          rekeyPendingSince: c?.rekeyPendingSince,
        ),
      );
    }
    final self = svc.selfIdentityId;
    final members = await (_db.select(
      _db.spaceMembers,
    )..where((m) => m.spaceId.equals(row.id))).get();
    final names = await MemberNames.load(_db);
    final rows = [
      for (final m in members)
        SpaceMemberRow(
          identityId: m.deviceId,
          role: m.role,
          userHandle: m.userHandle,
          // Like chats and mentions: my name for the contact first.
          displayName: names.name(m.deviceId, m.displayName),
          profileName: names.profileIfDifferent(m.deviceId, m.displayName),
          isBot: m.isBot,
          joinedAt: m.joinedAt,
          isSelf: m.deviceId == self,
        ),
    ]..sort(_byRoleThenName);
    return SpaceDetail(
      spaceId: row.id,
      state: state,
      role: row.role,
      keyState: await svc.keyState(row.id),
      settings: settings,
      defaultChannelId: defaultChannel,
      channels: channels,
      people: [
        for (final m in rows)
          if (!m.isBot) m,
      ],
      bots: [
        for (final m in rows)
          if (m.isBot) m,
      ],
      joinedAt: row.joinedAt,
      rekeyPending: dto?.rekeyPending ?? row.rekeyPending,
      rekeyPendingSince: dto?.rekeyPendingSince,
      capacity: SpaceCapacity(
        members: dto?.members.length ?? row.memberCount,
        devices: dto?.deviceCount ?? 0,
        channels: channels.where((c) => !c.archived).length,
      ),
      fresh: fresh,
    );
  }

  static const _roleRank = {'owner': 0, 'admin': 1, 'member': 2};

  static int _byRoleThenName(SpaceMemberRow a, SpaceMemberRow b) {
    final r = (_roleRank[a.role] ?? 3).compareTo(_roleRank[b.role] ?? 3);
    if (r != 0) return r;
    final an = (a.displayName ?? a.userHandle).toLowerCase();
    final bn = (b.displayName ?? b.userHandle).toLowerCase();
    return an.compareTo(bn);
  }

  // -------------------------------------------------------------------------
  // Actions (arch section 8). Each throws a [SpaceFailure].
  // -------------------------------------------------------------------------

  Future<T> _act<T>(
    Future<T> Function(SpaceRuntime runtime) action, {
    String? reload,
  }) async {
    final runtime = _ensureRuntime();
    if (runtime == null) throw const SpaceFailure(SpaceError.unknown);
    try {
      return await action(runtime);
    } on Object catch (e) {
      throw spaceFailureOf(e);
    } finally {
      await load();
      if (reload != null && _details.containsKey(reload)) {
        await loadDetail(reload, refresh: false);
      }
    }
  }

  Future<void> _refreshed(SpaceRuntime r, String spaceId) async =>
      _listed(spaceId, await r.service.refresh(spaceId));

  /// Keeps the server's listing [dto] of [spaceId] (null: the space is
  /// gone). WHY after a channel member change too: the detail is rebuilt
  /// from this listing, and a stale one would keep showing a removed bot.
  void _listed(String spaceId, SpaceDto? dto) {
    if (dto == null) {
      _listings.remove(spaceId);
    } else {
      _listings[spaceId] = dto;
    }
  }

  /// Creates a space with its default channel; returns the space id.
  Future<String> createSpace({
    required String name,
    required String defaultChannelName,
    String description = '',
    String? emoji,
  }) => _act(
    (r) => r.service.create(
      name: name,
      description: description,
      emoji: emoji,
      defaultChannelName: defaultChannelName,
    ),
  );

  /// The join preview with a local fallback for the inviter.
  Future<SpaceJoinPreviewData> previewInvite(String link) => _act((r) async {
    final preview = await r.service.previewInvite(link);
    final inviter = await (_db.select(
      _db.contacts,
    )..where((c) => c.deviceId.equals(preview.inviterId))).getSingleOrNull();
    final local = await r.service.localSpace(preview.spaceId);
    return SpaceJoinPreviewData(
      spaceId: preview.spaceId,
      state: preview.state,
      memberCount: preview.memberCount,
      inviterId: preview.inviterId,
      // The one naming rule; the preview carries no profile name.
      inviterName: inviter == null
          ? null
          : MemberNames.fromContacts([
              inviter,
            ]).title(identityId: inviter.deviceId, handle: inviter.userHandle),
      alreadyMember: local != null && !local.deleted,
    );
  });

  /// Flow 3. Works with every other member offline; [SpaceJoinResult]
  /// lists at least the default channel.
  Future<SpaceJoinResult> joinByLink(String link) =>
      _act((r) => r.service.joinByLink(link));

  Future<void> leave(String spaceId) => _act((r) async {
    await r.service.leave(spaceId);
    _listings.remove(spaceId);
  });

  Future<void> deleteSpace(String spaceId) => _act((r) async {
    await r.api.deleteSpace(spaceId);
    await _refreshed(r, spaceId);
  });

  /// Rename, description and emoji; null keeps the value, [clearEmoji]
  /// removes the emoji.
  Future<void> updateSpace(
    String spaceId, {
    String? name,
    String? description,
    String? emoji,
    bool clearEmoji = false,
  }) => _act(
    (r) => r.service.setState(
      spaceId,
      (s) => SpaceState(
        name: name ?? s.name,
        description: description ?? s.description,
        emoji: clearEmoji ? null : (emoji ?? s.emoji),
        categories: s.categories,
        order: s.order,
      ),
    ),
    reload: spaceId,
  );

  /// Reorders channels and categories (owner and admins).
  Future<void> arrangeChannels(
    String spaceId, {
    required List<SpaceCategory> categories,
    required List<SpaceOrderEntry> order,
  }) => _act(
    (r) => r.service.setState(
      spaceId,
      (s) => SpaceState(
        name: s.name,
        description: s.description,
        emoji: s.emoji,
        categories: categories,
        order: order,
      ),
    ),
    reload: spaceId,
  );

  Future<void> updateSettings(
    String spaceId, {
    bool? membersCanCreateChannels,
    bool? membersCanInvite,
    String? canvasEdit,
    bool? botsEditCanvas,
  }) => _act((r) async {
    await r.api.patchSpace(
      spaceId,
      membersCanCreateChannels: membersCanCreateChannels,
      membersCanInvite: membersCanInvite,
      canvasEdit: canvasEdit,
      botsEditCanvas: botsEditCanvas,
    );
    await _refreshed(r, spaceId);
  }, reload: spaceId);

  /// Returns the new channel's group id (= its conversation id).
  Future<String> createChannel(
    String spaceId, {
    required String name,
    String description = '',
    String visibility = 'open',
    List<String> memberIds = const [],
    List<String> botIds = const [],
  }) => _act(
    (r) => r.service.createChannel(
      spaceId,
      name: name,
      description: description,
      visibility: visibility,
      memberIds: memberIds,
      botIds: botIds,
    ),
    reload: spaceId,
  );

  /// Channel name and description (a channel manager).
  Future<void> updateChannel(
    String spaceId,
    String groupId, {
    String? name,
    String? description,
  }) => _act(
    (r) => r.service.setChannelState(
      spaceId,
      groupId,
      (c) => ChannelState(
        name: name ?? c.name,
        description: description ?? c.description,
      ),
    ),
    reload: spaceId,
  );

  Future<void> setChannelArchived(
    String spaceId,
    String groupId, {
    required bool archived,
  }) => _act((r) async {
    await r.api.setChannelArchived(spaceId, groupId, archived: archived);
    await _refreshed(r, spaceId);
  }, reload: spaceId);

  Future<void> deleteChannel(String spaceId, String groupId) => _act((r) async {
    await r.api.deleteChannel(spaceId, groupId);
    await _refreshed(r, spaceId);
  }, reload: spaceId);

  Future<void> setDefaultChannel(String spaceId, String groupId) =>
      _act((r) async {
        await r.api.setDefaultChannel(spaceId, groupId);
        await _refreshed(r, spaceId);
      }, reload: spaceId);

  /// Flow 6 (`open` <-> `private`).
  Future<RotationResult> setVisibility(
    String spaceId,
    String groupId,
    String visibility,
  ) => _act(
    (r) => r.service.setVisibility(spaceId, groupId, visibility),
    reload: spaceId,
  );

  /// Adds a space member to a channel: a bot to any channel, a person to a
  /// private one (an open channel has every person of the space already:
  /// [SpaceError.openChannel]). For a channel manager, the owner or an
  /// admin.
  Future<void> addChannelMember(
    String spaceId,
    String groupId,
    String identityId,
  ) => _act(
    (r) async => _listed(
      spaceId,
      await r.service.addChannelMember(spaceId, groupId, identityId),
    ),
    reload: spaceId,
  );

  /// Removes a bot from a channel, or a person from a private channel.
  Future<void> removeChannelMember(
    String spaceId,
    String groupId,
    String identityId,
  ) => _act(
    (r) async => _listed(
      spaceId,
      await r.service.removeChannelMember(spaceId, groupId, identityId),
    ),
    reload: spaceId,
  );

  /// Who is in the channel [groupId] and who can still be added (spec
  /// 2026-12-15-mentions-and-channel-members section 5). Built from the
  /// loaded [SpaceDetail] (call [loadDetail] first; null without it or for
  /// an unknown channel) plus the channel's member list from the server.
  ///
  /// The member list of a private channel is readable only by its members.
  /// An owner or admin who manages one without being in it gets
  /// [SpaceChannelRoster.membersKnown] false: [SpaceChannelRoster.members]
  /// then holds only the bots the space listing names, and every other
  /// space member is offered (the server answers `already_member`).
  Future<SpaceChannelRoster?> channelRoster(
    String spaceId,
    String groupId,
  ) async {
    final detail = _details[spaceId];
    final row = detail?.channels.where((c) => c.groupId == groupId).firstOrNull;
    final runtime = _ensureRuntime();
    if (detail == null || row == null || runtime == null) return null;
    Set<String>? ids;
    try {
      ids = (await runtime.api.channelMembers(groupId)).toSet();
    } on Object {
      // Not a member of it, or offline: see the doc above.
    }
    return SpaceChannelRoster.of(detail, row, ids);
  }

  /// Adds a person or a bot (identity id) to the space (A6).
  Future<void> addMember(String spaceId, String identityId) =>
      _act((r) => r.service.addMember(spaceId, identityId), reload: spaceId);

  Future<void> removeMember(String spaceId, String identityId) =>
      _act((r) => r.service.removeMember(spaceId, identityId), reload: spaceId);

  /// `admin` or `member`; `owner` transfers ownership.
  Future<void> setRole(String spaceId, String identityId, String role) =>
      _act((r) async {
        await r.api.setRole(spaceId, identityId.toLowerCase(), role);
        await _refreshed(r, spaceId);
      }, reload: spaceId);

  Future<void> transferOwnership(String spaceId, String identityId) =>
      setRole(spaceId, identityId, 'owner');

  /// A new invite; returns its link. Defaults follow ui.md (7 days, 25
  /// uses); pass null for no expiry or no use limit.
  Future<String> createInvite(
    String spaceId, {
    Duration? expiresIn = const Duration(days: 7),
    int? maxUses = 25,
    bool allowBots = false,
  }) => _act((r) async {
    final link = await r.service.createInvite(
      spaceId,
      expiresAt: expiresIn == null ? null : _now().toUtc().add(expiresIn),
      maxUses: maxUses,
      allowBots: allowBots,
    );
    return link.toUri();
  });

  /// The invites this identity may see (owner/admin: all, others: own),
  /// with `hasSecret` = THIS device can copy the link: every invite of the
  /// identity made by an app since 1.5.0 (the secret follows from the
  /// identity key), and older ones on the device that made them.
  Future<List<SpaceInviteRow>> invites(String spaceId) => _act((r) async {
    final listed = await r.api.listInvites(spaceId);
    final links = {
      for (final i in listed)
        // A revoked link opens nothing: there is nothing to copy.
        i.inviteId: i.revoked
            ? null
            : await r.service.inviteLink(i.inviteId, createdBy: i.createdBy),
    };
    final now = _now();
    return [
      for (final i in listed)
        SpaceInviteRow(
          inviteId: i.inviteId,
          createdBy: i.createdBy,
          createdAt: i.createdAt,
          expiresAt: i.expiresAt,
          maxUses: i.maxUses,
          uses: i.uses,
          allowBots: i.allowBots,
          revoked: i.revoked,
          stale: i.stale,
          hasSecret: links[i.inviteId] != null,
          link: links[i.inviteId]?.toUri(),
          now: now,
        ),
    ];
  });

  Future<void> revokeInvite(String spaceId, String inviteId) => _act((r) async {
    await r.api.revokeInvite(spaceId, inviteId);
    await (_db.delete(
      _db.spaceInvitesLocal,
    )..where((i) => i.inviteId.equals(inviteId))).go();
  });

  /// "Retry sync" for missing keys or placeholder names: refetches and asks
  /// members for the keys this device lacks.
  Future<void> retrySync(String spaceId) =>
      _act((r) => _refreshed(r, spaceId), reload: spaceId);

  /// Account deletion and linking reset: forget everything in memory (the
  /// rows are deleted by the caller).
  void reset() {
    _serviceChanges?.cancel();
    _serviceChanges = null;
    _ownDeviceRetry?.cancel();
    _ownDeviceRetry = null;
    _capabilityRetry?.cancel();
    _capabilityRetry = null;
    _ownDeviceRetries = 0;
    _runtime?.service.dispose();
    _runtime?.canvas?.dispose();
    _runtime = null;
    _controls?.handler = null;
    _details.clear();
    _listings.clear();
    _spaces = const [];
    _removed = const [];
    _supported = null;
    _lastSyncError = null;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    _serviceChanges?.cancel();
    _ownDeviceRetry?.cancel();
    _capabilityRetry?.cancel();
    _runtime?.service.dispose();
    _runtime?.canvas?.dispose();
    super.dispose();
  }
}

/// `jsonDecode` that yields a map or throws [FormatException].
Map<String, dynamic> _decodeMap(String text) {
  final value = jsonDecode(text);
  if (value is Map<String, dynamic>) return value;
  throw const FormatException('not a JSON object');
}
