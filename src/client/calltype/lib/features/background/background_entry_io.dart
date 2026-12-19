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

/// The whole run, from the push to the last notification. A call that
/// follows a message can ring late by at most the rest of this.
const backgroundSyncBudget = Duration(seconds: 10);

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

Future<void>? _running;

/// One run at a time in this isolate: a push that arrives during a run
/// waits for it (the run fetches every pending message anyway).
Future<void> runMessagePushSync(Map<String, String> push) {
  final running = _running;
  if (running != null) return running;
  final run = _runOnce(push).whenComplete(() => _running = null);
  _running = run;
  return run;
}

Future<void> _runOnce(Map<String, String> push) async {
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

Future<void> _sync({
  required AppDatabase db,
  required SecureStorage storage,
  required KeyManager keys,
  required String deviceId,
  required Map<String, String> push,
  required bool Function() yieldRequested,
}) async {
  // No `onCredentialsRejected`: deciding that this device no longer exists
  // (and deleting key copies) is the running app's business.
  final auth = AuthService(secureStorage: storage, baseUrl: _apiBaseUrl);
  final api = ApiClient(
    baseUrl: _apiBaseUrl,
    authService: auth,
    // Short: the whole run has ten seconds.
    connectTimeout: const Duration(seconds: 5),
    requestTimeout: const Duration(seconds: 8),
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
  final mutesLoading = _loadMutes(api, MuteSnapshot(db));
  final recording = RecordingNotifier(createLocalNotifier());
  Map<String, MuteSetting>? mutes;
  final service = NotificationService(
    notifier: recording,
    prefs: SecureStoragePrefs(storage),
    strings: ringStrings,
    directory: AppNotificationDirectory.headless(
      database: db,
      directory: directory,
      remoteIsBot: (id) async =>
          (await api.getDeviceProfile(id))['isBot'] == true,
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
      pushedConversationId: push['conversationId'],
    ),
    yieldRequested: yieldRequested,
  ).run(budget: backgroundSyncBudget, reserve: backgroundSyncReserve);
  await sessions.finalizePreKeyCleanup();
  await inbox.dispose();
}

/// Fresh from the server (and stored for next time), else the snapshot,
/// else null = unknown.
Future<Map<String, MuteSetting>?> _loadMutes(
  ApiClient api,
  MuteSnapshot snapshot,
) async {
  try {
    final fresh = MuteSnapshot.fromEntries(
      await api.getMutes().timeout(const Duration(seconds: 4)),
    );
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
