// ---------------------------------------------------------------------------
// background_entry_io.dart - a message push while the app is closed (Android)
// ---------------------------------------------------------------------------
// Spec 2026-12-19-background-sync B1. Runs in the background isolate
// firebase_messaging starts for a push (also after the app was swiped away
// and after a reboot: the plugin keeps the callback handle). The OS has
// already shown the generic "New message" itself; this code only tries to
// do better within a budget. Whatever fails here, that notification stays.
//
// Order: (1) hand the push to a living UI isolate, which owns the inbox;
// (2) otherwise read the identity fail closed; (3) open the database, run
// one BackgroundSync through the same inbox code as the app, notify;
// (4) close the database, THEN release the inbox.
// ---------------------------------------------------------------------------

import '../../core/diag/diag.dart';
import 'dart:async';

import 'package:calltype_core/auth/auth_service.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/group_dtos.dart' show MuteSetting;
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_core/storage/secret_store.dart';

import '../../core/network/push_service.dart';
import '../../core/storage/database.dart';
import '../../core/storage/secure_storage.dart';
import '../bots/bot_delegation_service.dart';
import '../calls/callkit_ring_platform.dart' show ringStrings;
import '../chat/message_inbox_service.dart';
import '../media/media_service.dart';
import '../media/media_store.dart';
import '../mute/mute_controller.dart';
import '../notifications/notification_directory.dart';
import '../notifications/notification_platform.dart';
import '../notifications/notification_service.dart';
import '../spaces/space_control_queue.dart';
import '../threads/thread_roster.dart';
import 'background_sync.dart';
import 'headless_notifications.dart';
import 'inbox_ownership_io.dart';

/// The whole run, from the moment the push handler starts to the last
/// notification: asking the UI isolate, reading the identity, opening the
/// database and the sync all draw on this ONE deadline. A call that
/// follows a message can ring late by at most the rest of this, and a
/// starting app waits for it (UiInboxOwner.handoffTimeout).
const backgroundSyncBudget = Duration(seconds: 10);

/// One HTTP exchange of the headless run. Far below the app's limits (15 s
/// for a token): a request that cannot answer in this time would use up
/// the run anyway.
const _headlessRequestTimeout = Duration(seconds: 5);

/// Kept back from [backgroundSyncBudget] for the notification step.
const backgroundSyncReserve = Duration(seconds: 2);

const _apiBaseUrl = String.fromEnvironment(
  'API_BASE_URL',
  defaultValue: 'http://localhost:8080',
);

bool isMessagePushType(String? type) =>
    type == 'message' || type == 'group_message';

/// True when [data] is a chat message push and was handled here (the ring
/// handler must not look at it). Never throws.
Future<bool> handleMessagePush(
  Map<String, Object?> data, {
  PushDataDecoder? decoder,
  Future<void> Function(Map<String, String> push)? sync,
}) async {
  final DecodedPush decoded;
  try {
    decoded = await (decoder ?? PushDataDecoder(SecurePushKeyStore())).decode(
      data,
    );
  } on Object {
    return false;
  }
  if (!isMessagePushType(decoded.type)) return false;
  try {
    await (sync ?? runMessagePushSync)({
      'type': decoded.type!,
      'conversationId': ?decoded.conversationId,
    });
  } on Object {
    // Nothing to report to in a background isolate; the generic
    // notification is on screen and the next app start fetches everything.
  }
  return true;
}

/// The device id when this installation has a complete identity that can
/// be READ right now, else null. WHY its own step before anything else:
/// the app's start treats an unreadable device id as "no identity" and
/// cleans up, and the key accessors create what they do not find. A push
/// wake with a failing secret store must do neither: it stops.
Future<String?> readHeadlessIdentity(
  SecretStore storage,
  KeyManager keys,
) async {
  try {
    final deviceId = await storage.getDeviceId();
    final secret = await storage.getDeviceSecret();
    if (deviceId == null || deviceId.isEmpty) return null;
    if (secret == null || secret.isEmpty) return null;
    if (!await keys.hasIdentityKeyPair()) return null;
    return deviceId;
  } on Object {
    return null;
  }
}

/// "Decline" on the system call screen while the app is not running
/// (Android, 1.9.0 C5): tells the server over HTTP, which tells the caller.
///
/// WHY HTTP and not the hub: this isolate has no hub, and one opened only
/// to decline would make the device online for the server (no ring push
/// for the next call, queued messages taken from the push path) and race
/// the app's own connection when the user opens Jay at that moment. The
/// request is idempotent: a living app declines over its hub as well, and
/// whichever comes second finds nothing to decline.
///
/// Throws when the request fails; does nothing without a readable
/// identity (the same fail-closed rule as the message sync).
Future<void> declineRingHeadless(String callId) async {
  final storage = SecureStorage();
  final keys = KeyManager(secureStorage: storage);
  if (await readHeadlessIdentity(storage, keys) == null) return;
  await ApiClient(
    baseUrl: _apiBaseUrl,
    authService: headlessAuthService(storage),
    connectTimeout: _headlessRequestTimeout,
    requestTimeout: _headlessRequestTimeout,
  ).declinePendingCall(callId);
}

final _wakes = CoalescedWakes<Map<String, String>, void>(
  _runOnce,
  // The follow-up run settles the chat of EVERY push that came meanwhile.
  merge: mergePushes,
);

/// One run at a time in this isolate. A push that arrives during a run
/// waits for it AND for one more run after it: its message may have been
/// queued after the running sync fetched its last page.
Future<void> runMessagePushSync(Map<String, String> push) async {
  final started = DateTime.now();
  Diag.log('sync', 'bg_start', {
    'type': Diag.oneOf(push['type'], diagPushTypes),
  });
  try {
    await _wakes.wake(push);
  } finally {
    Diag.log('sync', 'bg_end', {'ms': DateTime.now().difference(started)});
  }
}

Future<void> _runOnce(Map<String, String> push) async {
  final deadline = DateTime.now().add(backgroundSyncBudget);
  final owner = BackgroundInboxOwner();
  if (await owner.delegate(
    push,
    wait: backgroundSyncBudget + const Duration(seconds: 5),
  )) {
    return;
  }
  AppDatabase? db;
  try {
    final storage = SecureStorage();
    final keys = KeyManager(secureStorage: storage);
    final deviceId = await readHeadlessIdentity(storage, keys);
    if (deviceId == null) return;
    // A file that cannot be opened (a failed migration) is the app's to
    // resolve, with its recovery screen.
    final opened = await openAppDatabase('calltype');
    if (opened is! AppDatabaseOpened) return;
    db = opened.database;
    await _sync(
      db: db,
      storage: storage,
      keys: keys,
      deviceId: deviceId,
      push: push,
      deadline: deadline,
      yieldRequested: () => owner.yieldRequested,
    );
  } on Object {
    // See [handleMessagePush].
  } finally {
    // Close first: a waiting UI isolate opens the same file right after
    // the release.
    try {
      await db?.close();
    } on Object {
      // Nothing more to do with it.
    }
    owner.release();
  }
}

/// The token service of a push wake without the app.
///
/// - `persistToken`: every wake builds its services from nothing; without
///   the stored token each push of a burst spent one of the 10 token
///   exchanges a minute the server allows per address, which stopped the
///   background sync and could refuse the app's own login (review 1 of
///   1.8.0).
/// - No `onCredentialsRejected`: deciding that this device no longer exists
///   (and deleting key copies) is the running app's business.
AuthService headlessAuthService(SecretStore storage) => AuthService(
  secureStorage: storage,
  baseUrl: _apiBaseUrl,
  exchangeTimeout: _headlessRequestTimeout,
  persistToken: true,
);

Future<void> _sync({
  required AppDatabase db,
  required SecureStorage storage,
  required KeyManager keys,
  required String deviceId,
  required Map<String, String> push,
  required DateTime deadline,
  required bool Function() yieldRequested,
}) async {
  Duration left() => deadline.difference(DateTime.now());
  final api = ApiClient(
    baseUrl: _apiBaseUrl,
    authService: headlessAuthService(storage),
    // Short: the whole run has ten seconds.
    connectTimeout: _headlessRequestTimeout,
    requestTimeout: _headlessRequestTimeout,
  );
  final sessions = SessionManager(
    store: DriftProtocolStore(db),
    keyManager: keys,
  );
  final directory = DeviceDirectory(
    database: db,
    apiClient: api,
    selfDeviceId: deviceId,
    selfSigningKey: () async =>
        (await keys.getSignedIdentityBundle())['signingKey']!,
    selfIdentityKey: keys.getPublicIdentityKey,
    // Nobody listens to its changes here; the app replays them at its
    // next start (DeviceService.replayDeviceChanges).
    journalChanges: true,
  );
  await directory.load();
  final inbox = MessageInboxService(
    database: db,
    sessionManager: sessions,
    // Fed only through process(): there is no hub in the background.
    incomingMessages: const Stream.empty(),
    directory: () => directory,
    apiClient: api,
    // Explicit: the app-wide MediaService.instance is not set here.
    media: MediaService(
      remote: ApiMediaRemote(api),
      store: MediaStore.create(),
    ),
    // Key and delegation messages are queued in the inbox transaction as
    // in the app and wait there: no handler, so nothing drains them
    // before the app starts.
    spaceControls: SpaceControlQueue(
      database: db,
      seal: (
        seal: keys.sealIdentityKeyInTransit,
        open: keys.openIdentityKeyInTransit,
      ),
    ),
    botDelegations: BotDelegationStateQueue(database: db),
    threadRoster: ThreadRoster.fromApi(api),
  );

  // Mutes and the first page do not depend on each other.
  final mutesLoading = _loadMutes(api, MuteSnapshot(db), left);
  final recording = RecordingNotifier(createLocalNotifier());
  Map<String, MuteSetting>? mutes;
  final service = NotificationService(
    notifier: recording,
    prefs: SecureStoragePrefs(storage),
    strings: ringStrings,
    directory: AppNotificationDirectory.headless(
      database: db,
      directory: directory,
      remoteProfile: (id) async =>
          remoteProfileOf(await api.getDeviceProfile(id)),
    ),
    currentPath: () => null,
    appFocused: () => false,
    openRoute: (_) {},
    muteOf: (id) => (mutes?[id.toLowerCase()] ?? MuteSetting.off).effectiveMode(
      DateTime.now(),
    ),
    contentLocked: () async => await storage.getPinHash() != null,
  );
  await service.prepareForBackground();
  mutes = await mutesLoading;

  await BackgroundSync(
    fetch: (after) => api.getPendingMessages(after: after),
    process: (delivery, ack) => inbox.process(delivery, acknowledge: ack),
    acknowledge: api.acknowledgeMessages,
    notifications: HeadlessNotifications(
      service: service,
      notifier: recording,
      threadDecisionOf: inbox.threadDecisionOf,
      mutesKnown: mutes != null,
      pushed: pushedConversations(push),
      // Read or deleted on another device: the notification goes now,
      // this run acknowledges the control and nobody sees it again.
      readElsewhere: inbox.readElsewhere,
      threadsReadElsewhere: inbox.threadsReadElsewhere,
      previewsDeleted: inbox.previewsDeleted,
    ),
    yieldRequested: yieldRequested,
    // What is LEFT of the deadline set when the push arrived, not a new
    // ten seconds: everything above already drew on it.
  ).run(budget: left(), reserve: backgroundSyncReserve);
  await sessions.finalizePreKeyCleanup();
  await inbox.dispose();
}

/// Fresh from the server (and stored for next time), else the snapshot,
/// else null = unknown.
Future<Map<String, MuteSetting>?> _loadMutes(
  ApiClient api,
  MuteSnapshot snapshot,
  Duration Function() left,
) async {
  try {
    // At most four seconds and never past the point where the
    // notification step must start.
    var wait = left() - backgroundSyncReserve;
    if (wait > const Duration(seconds: 4)) wait = const Duration(seconds: 4);
    if (wait <= Duration.zero) throw TimeoutException('no time for mutes');
    final fresh = MuteSnapshot.fromEntries(await api.getMutes().timeout(wait));
    try {
      await snapshot.save(fresh);
    } on Object {
      // The fresh answer is still good for this run.
    }
    return fresh;
  } on Object {
    try {
      return await snapshot.load();
    } on Object {
      return null;
    }
  }
}
