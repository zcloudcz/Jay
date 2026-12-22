import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app/app.dart';
import 'app/notification_routes.dart';
import 'app/router.dart';
import 'app/theme.dart';
import 'app/space_invite_url.dart';
import 'features/spaces/migration_recovery_screen.dart';
import 'core/auth/app_lock.dart';
import 'package:calltype_core/auth/auth_service.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/identity_key_sync.dart'
    show clearIdentityKeyCopyOnRejection, purgeIdentityKeyCopy;
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/spaces/space_api.dart' show SpaceApiClient;
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'core/network/signalr_client.dart';
import 'core/app_version.dart';
import 'core/diag/device_model.dart';
import 'core/diag/diag_store.dart';
import 'core/network/call_audio.dart';
import 'shared/models/member_names.dart';
import 'core/network/hub_lifecycle.dart';
import 'core/network/push_service.dart' show pushCanRing;
import 'core/network/reconnect_triggers.dart';
import 'core/network/group_call_manager.dart';
import 'core/network/webrtc_manager.dart';
import 'core/storage/database.dart';
import 'core/storage/secure_storage.dart';
import 'features/threads/thread_roster.dart';
import 'features/threads/thread_service.dart';
import 'features/calls/call_event_sender.dart';
import 'features/calls/call_ring.dart';
import 'features/calls/call_ring_coordinator.dart';
import 'features/calls/callkit_ring_platform.dart';
import 'features/channels/channels_controller.dart';
import 'features/chat/bot_runs.dart';
import 'features/chat/chat_deletion.dart';
import 'features/chat/message_inbox_service.dart';
import 'features/chat/message_sender.dart';
import 'features/chat/resend_service.dart';
import 'features/chat/participant_colors.dart';
import 'features/chat/read_sync.dart';
import 'features/chat_list/chat_list_controller.dart';
import 'features/contacts/contact_sync.dart';
import 'features/contacts/contacts_controller.dart';
import 'features/devices/device_service.dart';
import 'features/devices/history_transfer.dart';
import 'features/devices/own_device_sender.dart';
import 'features/groups/group_conversation.dart';
import 'features/groups/group_topic_service.dart';
import 'features/media/media_service.dart';
import 'features/media/media_auto_download.dart';
import 'features/media/media_auto_runtime.dart';
import 'features/media/media_store.dart';
import 'features/mute/mute_controller.dart';
import 'features/privacy/block_controller.dart';
import 'features/profile/profile_runtime.dart';
import 'features/settings/account_deletion.dart';
import 'features/bots/bot_delegation_service.dart';
import 'features/spaces/space_control_queue.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/spaces/capabilities.dart'
    show CapabilityDirectory;
import 'package:calltype_core/spaces/space_control_sender.dart'
    show HubSpaceControlSender;
import 'features/spaces/space_controller.dart';
import 'features/background/background_sync.dart' show pushedConversations;
import 'features/background/headless_notifications.dart';
import 'features/calls/active_call.dart';
import 'features/background/inbox_ownership.dart';
import 'features/background/ui_push_sync.dart';
import 'features/notifications/notification_directory.dart';
import 'features/notifications/notification_platform.dart';
import 'features/notifications/notification_service.dart';
import 'l10n/l10n.dart';

/// Application entry point with full dependency injection wiring.
///
/// All shared services are created here and provided to the widget tree
/// via MultiProvider. This ensures:
///   - Single instances of DB, API client, and SignalR across the app
///   - No inline construction of services in route builders
///   - Easy testability — swap providers in test harness
///   - Proper lifecycle management (ChangeNotifierProviders auto-dispose)
///
/// The initialization is async because we need the device ID from secure
/// storage before constructing SignalR (it's used as a query parameter
/// for connection identity).
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Device diagnostic log (spec 2026-12-21, C2): opened first, so a failing
  // start is in it too.
  openDiag('ui');
  _logUncaughtErrors();
  Diag.log('app', 'start', {
    // `v`: a code starts with a letter, a bare `1.9.0` is not one.
    'version': 'v$appVersion',
    'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
  });
  // Phone model for the log and bug reports (never the device's name).
  unawaited(DeviceModel.load());
  configureSpaceInviteUrl(spaceInviteIntent.capture);

  await _start();
}

/// Uncaught errors go to the diagnostic log (type and code locations, never
/// the message) and on to whoever handled them before.
void _logUncaughtErrors() {
  final previous = FlutterError.onError;
  FlutterError.onError = (details) {
    Diag.error('flutter_error', details.exception, details.stack);
    previous?.call(details);
  };
  final previousPlatform = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    Diag.error('uncaught', error, stack);
    return previousPlatform?.call(error, stack) ?? false;
  };
}

/// Single writer across isolates (spec 2026-12-19-background-sync): on
/// Android a message push can be handled by a background isolate with its
/// own database connection. One owner for the app's lifetime; [_start] may
/// run again (migration retry).
final _inboxOwner = UiInboxOwner();

Future<void> _start() async {
  // BEFORE the database is opened: a background sync that holds the inbox
  // right now is asked to stop, and this waits (bounded) until it closed
  // its connection. From here on every message push is handed to this
  // isolate. Android only: nothing else has a second isolate.
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    await _inboxOwner.claim();
  }
  // Resolve the migration before any service reads from the database.
  final result = await openAppDatabase('calltype');
  if (result is MigrationFailure) {
    runApp(
      MaterialApp(
        title: 'Jay',
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        home: MigrationRecoveryScreen(failure: result, retry: _start),
      ),
    );
    return;
  }
  final db = (result as AppDatabaseOpened).database;
  final secureStorage = SecureStorage();

  // Retrieve the device ID set during onboarding. Empty string is a safe
  // fallback — SignalR will connect but the server won't route messages
  // until onboarding completes and sets a real device ID.
  final deviceId = await secureStorage.getDeviceId() ?? '';

  // Base URL for all backend communication. Defaults to localhost for
  // development; production builds should override via environment config.
  const baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'http://localhost:8080',
  );

  // AuthService exchanges the device secret (stored at registration) for
  // short-lived JWTs. ApiClient attaches them as Bearer headers; SignalR
  // passes them as access_token during the WebSocket handshake. Without
  // this, every protected endpoint returns 401.
  // KeyManager wraps secure storage (identity + pre-keys); created here
  // because the rejected-credentials hook below needs it.
  final keyManager = KeyManager(secureStorage: secureStorage);
  final authService = AuthService(
    secureStorage: secureStorage,
    baseUrl: baseUrl,
    // The server no longer knows this device (deleted, for example with
    // its whole identity while it was offline): no list will ever tell it
    // so, and the copy of the identity signing key must not stay.
    onCredentialsRejected: () => clearIdentityKeyCopyOnRejection(
      keys: keyManager,
      inQueue: MessageProcessingQueue.forDatabase(db).run,
    ),
  );

  final apiClient = ApiClient(baseUrl: baseUrl, authService: authService);
  // Encrypted media relay (uploads, downloads, local copies): one service
  // for the app so a transfer survives leaving the chat screen.
  MediaService.instance = MediaService(
    remote: ApiMediaRemote(apiClient),
    store: MediaStore.create(),
  );
  final signalRClient = SignalRClient(
    baseUrl: baseUrl,
    deviceId: deviceId,
    authService: authService,
  );

  // E2E crypto services. Single instances app-wide: KeyManager (created
  // above), SessionManager owns Double Ratchet session state in the local
  // DB. Both are needed by every chat screen.
  // The copy of the identity signing key on a linked device (C2, on since
  // 1.6.0) is checked before any service can read it: DeviceService.open
  // below deletes a copy that does not belong to a current companion. With
  // no device id there is no identity at all, so whatever the secret store
  // still holds (a reinstall that kept the Keychain, an account deletion
  // that died half way) goes here. A failing secret store must not stop
  // the start; the next one tries again.
  if (deviceId.isEmpty) {
    try {
      await keyManager.clearSyncedIdentitySigningSeed();
    } on Object {
      // See above.
    }
  }
  // A deletion of this device whose answer never arrived: the server may
  // have deleted it, so the copy goes (see resolveInterruptedDeletion).
  await resolveInterruptedDeletion(
    storage: secureStorage,
    clearIdentityKeyCopy: keyManager.clearSyncedIdentitySigningSeed,
  );
  // Off mode only (a no-op while C2 is on).
  await purgeIdentityKeyCopy(keys: keyManager, db: db);
  final sessionManager = SessionManager(
    store: DriftProtocolStore(db),
    keyManager: keyManager,
  );

  // Multi-device: owns the verified device lists, the companion state and the
  // device's own list. Opened before the inbox can see a message: routing
  // needs selfIdentityId (constraint 8). A fresh install opens it in the
  // onboarding route instead.
  final devices = DeviceService(
    database: db,
    apiClient: apiClient,
    keyManager: keyManager,
    sessionManager: sessionManager,
    signalRClient: signalRClient,
  );
  if (deviceId.isNotEmpty) await devices.open(deviceId);
  final mediaAutoSettings = MediaAutoSettingsStore(db);
  await mediaAutoSettings.load();
  mediaAutoSettings.start();
  final mediaAuto = MediaAutoDownloadRuntime(
    db: db,
    media: MediaService.instance,
    settings: mediaAutoSettings,
    selfIdentity: () => devices.isOpen ? devices.directory.selfIdentityId : null,
    identityChanges: devices,
  )..start();
  mediaAuto.onLifecycle(WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.detached);
  final profileRuntime = ProfileRuntime(
    db: db, api: apiClient, devices: devices,
    sessions: sessionManager, hub: signalRClient,
  )..start();

  // Built here (not inside a provider `create:`) so its callReports stream
  // can be wired to CallEventSender below, app-wide and before runApp.
  // Audio output of calls (E1): one router for 1:1 and group calls, read
  // by the in-call output switch.
  final callAudio = CallAudioRouter();
  // The viewer's names for people, live (S3): every member label reads it.
  final memberNames = LiveMemberNames(db);
  final webrtcManager = WebRTCManager(
    signalRClient: signalRClient,
    apiClient: apiClient,
    myDeviceId: deviceId,
    audio: callAudio,
  );
  // Group calls (spec 2026-11-08). Subscribed before SignalR connects, like
  // the 1:1 manager. One call at a time across both kinds (G14): each
  // manager asks the other whether it is busy.
  final groupCalls = GroupCallManager(
    signalRClient: signalRClient,
    apiClient: apiClient,
    otherCallActive: () =>
        webrtcManager.state == CallState.ringing ||
        webrtcManager.state == CallState.connecting ||
        webrtcManager.state == CallState.connected,
    forceIceRelay: () => webrtcManager.forceIceRelay,
    audio: callAudio,
    nickname: memberNames.nickname,
    // On a linked device "me" is the identity (the primary), not this
    // device: a call answered on the phone must stop the ring here.
    selfIdentity: () {
      try {
        return devices.directory.selfIdentityId;
      } catch (_) {
        // A fresh install has no directory until onboarding opened it.
        return null;
      }
    },
  );
  webrtcManager.otherCallActive = () => groupCalls.inCall;
  // A call can be the first thing that happens in a new group: give it its
  // conversation row, so the chat behind the call screen exists.
  groupCalls.groupSeen = (groupId) =>
      unawaited(ensureGroupConversation(db, apiClient, groupId));

  // App-wide inbox: decrypts + persists EVERY incoming message, even when
  // no chat screen is open. Must start before SignalR connects — the server
  // flushes queued (offline) messages immediately on connect and deletes
  // them after delivery, so a late subscriber would lose them permanently.
  // Space key messages (arch-spaces-channels.md 5.4) are queued by the
  // inbox in its transaction and checked by SpaceService after the commit.
  // An `identity-key` body waits there sealed, never in clear text.
  final spaceControls = SpaceControlQueue(
    database: db,
    seal: (
      seal: keyManager.sealIdentityKeyInTransit,
      open: keyManager.openIdentityKeyInTransit,
    ),
  );
  // Bot delegation (arch-delegation.md 3.2): the bots' state answers are
  // queued by the inbox and handled by BotDelegationService after commit.
  final botDelegationStates = BotDelegationStateQueue(database: db);
  // Threads (arch-threads.md section 2): admin authority of rename and
  // archive, refetched when older than 60 s or after a membership event.
  final threadRoster = ThreadRoster.fromApi(
    apiClient,
    groupChanged: signalRClient.onGroupChanged,
    spaceChanged: signalRClient.onSpaceChanged,
  );
  final inbox = MessageInboxService(
    database: db,
    sessionManager: sessionManager,
    incomingMessages: signalRClient.onMessage,
    directory: () => devices.directory,
    apiClient: apiClient,
    acknowledge: signalRClient.acknowledgeMessage,
    spaceControls: spaceControls,
    threadRoster: threadRoster,
    botDelegations: botDelegationStates,
    onMediaStored: mediaAuto.onMediaStored,
  );
  inbox.start();
  // Spaces (package S09): app-wide like the inbox, so `SpaceChanged` and
  // queued key messages are handled whatever screen is open. The service
  // exists once the device is open (after onboarding on a fresh install).
  final spaces = SpaceController(
    database: db,
    runtime: () => devices.isOpen
        ? buildSpaceRuntime(
            database: db,
            api: apiClient.spaces,
            apiClient: apiClient,
            directory: devices.directory,
            keyManager: keyManager,
            sessionManager: sessionManager,
            hub: signalRClient,
            linkExpectedFrom: devices.expectsLinkTo,
          )
        : null,
    controls: spaceControls,
    spaceChanged: signalRClient.onSpaceChanged,
    // A link changes which spaces this device may read (a new companion)
    // or who needs the keys (the primary); neither reconnects the hub.
    linkEvents: devices.ownLinkEvents,
    capabilities: appCapabilitiesFor(
      ios: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS,
    ),
  );
  await spaces.start();

  // Run state of bots (arch-steering-model.md 2.3, 4): a chat with a bot
  // that published `runs1` asks it for its state on open and after a
  // reconnect; the answers land in BotRunStore.shared through the inbox.
  final runCapabilities = CapabilityDirectory(api: apiClient.spaces);
  final botRunQueries = BotRunQueries(
    capabilitiesOf: (id) async =>
        (await runCapabilities.of([id]))[id.toLowerCase()] ?? const {},
    send:
        ({
          required String deviceId,
          required String toIdentity,
          required String type,
          required String body,
        }) {
          // A fresh install has no directory until onboarding opened it.
          if (!devices.isOpen) return Future.value();
          return QueuedSpaceControlSender(
            db,
            HubSpaceControlSender(
              fanout: FanoutSender(
                directory: devices.directory,
                sessions: sessionManager,
                apiClient: apiClient,
              ),
              hub: signalRClient,
            ),
          ).send(
            deviceId: deviceId,
            toIdentity: toIdentity,
            type: type,
            body: body,
          );
        },
  );

  // Owner-signed bot delegation (package S21): app-wide like the inbox so a
  // state answer is handled whatever screen is open. Single-device sends go
  // through the inbox's processing queue (shared ratchet).
  final botDelegation = BotDelegationService(
    database: db,
    directory: () => devices.directory,
    keyManager: keyManager,
    // Lazy: a fresh install has no directory until onboarding opened it.
    sender: () => QueuedSpaceControlSender(
      db,
      HubSpaceControlSender(
        fanout: FanoutSender(
          directory: devices.directory,
          sessions: sessionManager,
          apiClient: apiClient,
        ),
        hub: signalRClient,
      ),
    ),
    resolveHandle: (handle) async =>
        (await apiClient.findDeviceByHandle(handle))['deviceId'] as String?,
    // A linked device signs for the identity only after its own list was
    // confirmed with the server in that very call.
    verifiedOwnDevices: () => devices.verifiedOwnDevices(),
    // A bot list the server contradicted is re-read like any other list:
    // in the processing queue, with session pinning.
    refreshDevices: (identityId) => devices.refreshDevicesOf(identityId),
  );
  // Before the device is open the handler throws and the rows wait.
  botDelegationStates.handler = botDelegation.handleState;
  // A companion that is handed the identity signing key while the bot
  // access screen is open becomes able to sign without reopening it.
  spaces.onIdentityKeyStored = () =>
      unawaited(botDelegation.signingKeyChanged());
  if (devices.isOpen) {
    unawaited(
      botDelegationStates.drain().then((_) => botDelegation.resendPending()),
    );
  }

  // Contact sync and history transfer between own devices (spec
  // 2026-11-08-contact-sync): app-wide like the inbox, so a snapshot request
  // or a transfer key is handled whatever screen is open.
  final ownDevices = OwnDeviceSender(
    database: db,
    signalRClient: signalRClient,
    sessionManager: sessionManager,
    apiClient: apiClient,
    directory: () => devices.directory,
  );
  final contactSync = ContactSyncService(
    database: db,
    sender: ownDevices,
    directory: () => devices.directory,
    controls: inbox.ownControls,
    linkEvents: devices.ownLinkEvents,
  )..start();
  final historyTransfer = HistoryTransferService(
    database: db,
    sender: ownDevices,
    directory: () => devices.directory,
    controls: inbox.ownControls,
  )..start();
  // Own-device requests a background sync stored while nobody listened
  // (spec 2026-12-19-background-sync): both consumers listen now.
  unawaited(inbox.replayOwnControls().catchError((Object _) {}));
  // The same for device-list changes such a run stored (a contact's new
  // device, this device linked or removed): every consumer of the link
  // events listens by now.
  unawaited(devices.replayDeviceChanges().catchError((Object _) {}));

  // Automatic resend of failed own messages (spec
  // 2026-11-09-auto-resend-read-sync, part 1): app-wide, so a message that
  // failed in a chat the user left is retried too. Same send path as the
  // chat screen (MessageSender), built per attempt because a fresh install
  // gets its directory only after onboarding.
  final resend = ResendService(
    database: db,
    sender: () => MessageSender(
      database: db,
      signalRClient: signalRClient,
      sessionManager: sessionManager,
      apiClient: apiClient,
      directory: devices.directory,
      onStale: devices.reportStaleFanout,
      onMissingOwnDevice: (d) =>
          unawaited(devices.reportVanishedCompanions([d])),
    ),
    selfIdentityId: () =>
        devices.isOpen ? devices.directory.selfIdentityId : null,
    connected: () => signalRClient.connected,
    strings: () => lookupAppLocalizations(_appLocale()),
  );

  // Group topics (spec 2026-11-13-group-topics row 14): set from the group
  // create screen and Group info, which have no chat controller, so the
  // sender is app-wide like the resend above and shares its send path.
  final groupTopics = GroupTopicService(
    database: db,
    apiClient: apiClient,
    sender: () => MessageSender(
      database: db,
      signalRClient: signalRClient,
      sessionManager: sessionManager,
      apiClient: apiClient,
      directory: devices.directory,
      onStale: devices.reportStaleFanout,
      onMissingOwnDevice: (d) =>
          unawaited(devices.reportVanishedCompanions([d])),
    ),
    directory: () => devices.directory,
    resend: resend,
  );

  // Threads (arch-threads.md section 6): app-wide actions and data for the
  // thread panel and list; same send path as the chat screen.
  final threads = ThreadService(
    database: db,
    sender: () => MessageSender(
      database: db,
      signalRClient: signalRClient,
      sessionManager: sessionManager,
      apiClient: apiClient,
      directory: devices.directory,
      onStale: devices.reportStaleFanout,
      onMissingOwnDevice: (d) =>
          unawaited(devices.reportVanishedCompanions([d])),
    ),
    resend: resend,
    directory: () => devices.directory,
    language: () => _appLocale().languageCode,
    roster: threadRoster,
    ownDevices: ownDevices,
  );

  // Read state between own devices (spec 2026-11-09, part 2): the open
  // chat reports a read, the other devices drop unread and notifications.
  final readSync = ReadStateService(
    database: db,
    sender: ownDevices,
    directory: () => devices.isOpen ? devices.directory : null,
    foreground: () =>
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    openConversation: () {
      try {
        return openConversationOf(
          router.routerDelegate.currentConfiguration.uri.path,
        );
      } catch (_) {
        return null;
      }
    },
  );

  // H2: archives every business call as a `call-event` group message as
  // soon as it ends, whether or not that conversation's chat screen is open
  // — same "app-wide, starts before connect" reasoning as the inbox above.
  final callEventSender = CallEventSender(
    database: db,
    signalRClient: signalRClient,
    sessionManager: sessionManager,
    apiClient: apiClient,
    callReports: webrtcManager.callReports,
  );
  callEventSender.start();

  // Channels (public posts, NOT end-to-end encrypted — kept apart from the
  // inbox above on purpose). Created before SignalR connects for the same
  // reason as the inbox: hub events must find a subscriber.
  final channels = ChannelsController(
    database: db,
    apiClient: apiClient,
    channelPosts: signalRClient.onChannelPost,
    channelDeleted: signalRClient.onChannelDeleted,
    joinChannels: signalRClient.joinChannels,
    leaveChannel: signalRClient.leaveChannel,
  );
  await channels.load();
  // Conversation mutes (spec D6) live on the server per device; this is
  // only the cache behind the list icons and the Chats badge.
  // The snapshot is what a push wake without the app falls back to.
  final mutes = MuteController(
    apiClient: apiClient,
    snapshot: MuteSnapshot(db),
  );
  // Blocked people (spec 2026-11-14-go-live D5): the server enforces the
  // block, this is the cache that hides their chats, refreshed on connect.
  final blocks = BlockController(database: db, apiClient: apiClient);
  await blocks.load();

  // Calls that ring while the app is closed (call ringing spec, section 2):
  // CallKit + PushKit on iOS, the full-screen call notification on Android.
  // Null on web and desktop, which keep today's in-app ringing only.
  final ringPlatform = ringsInSystemUi
      ? CallkitRingPlatform(strings: () => lookupAppLocalizations(_appLocale()))
      : null;
  final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  final isIos = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  CallRingCoordinator? ringCoordinator;
  // Set once the notification service exists (it is suppressed during an
  // iOS push wake); the APNs channel may call earlier and gets `noData`.
  Future<String> Function()? iosBackgroundPush;

  // Local notifications for messages, calls and channel posts, plus the
  // server push registration (spec 2026-11-06). App-wide and subscribed
  // before SignalR connects, like the inbox: the first queued messages
  // flushed on connect must already produce notifications.
  final notifications = NotificationService(
    notifier: createLocalNotifier(),
    prefs: SecureStoragePrefs(secureStorage),
    // No BuildContext here: the texts follow the same OS locale resolution
    // MaterialApp uses (no in-app language switch exists).
    strings: () => lookupAppLocalizations(_appLocale()),
    directory: AppNotificationDirectory(
      database: db,
      devices: devices,
      channels: channels,
      remoteProfile: (id) async =>
          remoteProfileOf(await apiClient.getDeviceProfile(id)),
    ),
    currentPath: () {
      try {
        return router.routerDelegate.currentConfiguration.uri.toString();
      } catch (_) {
        return null;
      }
    },
    // "Foreground and focused" (spec section 2): a minimized window or a
    // background tab still gets notifications for the open chat.
    appFocused: () =>
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
        webDocumentFocused,
    openRoute: (route) => pendingNotificationRoute.value = route,
    muteOf: mutes.modeOf,
    mutesKnown: () => mutes.known,
    apiClient: apiClient,
    pushProvider: createPushProvider(
      apiClient,
      onBackgroundPush: () =>
          iosBackgroundPush?.call() ?? Future.value('noData'),
    ),
    deviceId: () => devices.isOpen ? devices.directory.selfDeviceId : null,
    // Contract 1.1: the server localizes its generic push texts by this.
    locale: () => _appLocale().toLanguageTag(),
    // A channel push means the hub was down (the server only pushes to
    // offline followers): pull the missed posts. If the hub is up again
    // meanwhile, sync() finds nothing new and is cheap.
    onForegroundPush: (data) {
      if (data['type'] == 'channel_post') {
        unawaited(channels.sync().catchError((Object _) {}));
      }
      // A message push while the app is visible means the hub was down:
      // look at the connection now, the hub replay brings the messages.
      Diag.log('push', 'foreground', {
        'type': Diag.oneOf(data['type'], diagPushTypes),
      });
      if (data['type'] == 'message' || data['type'] == 'group_message') {
        unawaited(signalRClient.reconnectNow());
      }
      ringCoordinator?.onForegroundPush(data);
    },
    // R2: this build shows a full-screen call for a data-only ring push.
    ringCalls: isAndroid && ringPlatform != null,
    voip: isIos ? ringPlatform : null,
    // Private push: sealed only to a gateway key pinned in this build.
    pushSealing: createPushSealing(baseUrl),
    // App lock set = no names and no text in message notifications.
    contentLocked: () async => await secureStorage.getPinHash() != null,
  );
  // Background sync run by THIS isolate (spec 2026-12-19-background-sync):
  // an Android push handed over by the background isolate, or an iOS
  // content-available wake. Same inbox, same queue as the hub stream.
  // Phones park the hub in the background so the server rings them through
  // the push path (HubLifecycle says why); desktop and web never do.
  CallRingCoordinator? coordinatorForHub;
  final hubLifecycle = HubLifecycle(
    holdsHub: () =>
        callHoldsHub(
          calls: webrtcManager,
          groupCalls: groupCalls,
          ringing: coordinatorForHub?.hasRing ?? false,
        ) ||
        // A file being uploaded: its message is sent over the hub when the
        // upload ends, also when the user switched to another app.
        MediaService.instance.uploading,
    canRingOffline: () =>
        ringPlatform != null &&
        pushCanRing(
          status: notifications.pushStatus,
          alert: notifications.pushTransport,
          voip: notifications.voipTransport,
          ios: isIos,
        ),
    disconnect: signalRClient.disconnect,
    connect: () {
      if (devices.isOpen) {
        unawaited(signalRClient.connect().catchError((Object _) {}));
      }
    },
    reconnectNow: () => unawaited(signalRClient.reconnectNow()),
    // iOS suspends within seconds; Android gets a grace so a quick look at
    // another app does not rebuild the connection.
    grace: isIos ? Duration.zero : const Duration(seconds: 5),
  );
  signalRClient.onDiag = (event, fields) => Diag.log('hub', event, fields);
  final pushSync = UiPushSync(
    fetch: (after) => apiClient.getPendingMessages(after: after),
    acknowledge: apiClient.acknowledgeMessages,
    inbox: inbox,
    ready: () => devices.isOpen,
    resumed: () =>
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    parkHub: () async {
      // Never under a call or a system ring that waits for its offer: its
      // signalling runs over the hub.
      await hubLifecycle.park(force: true);
    },
    suppressNotifications: (value) => notifications.suppressMessages = value,
    reconnect: () => unawaited(signalRClient.reconnectNow()),
    // Android hand-over: the listeners below show what there is to show;
    // when they show nothing for the pushed chat, its generic "New
    // message" goes, as in the headless run. iOS cannot remove a push.
    notificationsFor: (push) => isAndroid
        ? HandoverNotifications(
            service: notifications,
            pushed: pushedConversations(push),
          )
        : null,
    // The hand-over fetches the queue of EVERY chat. After an offline
    // start the mute cache was never filled: ask the server, else the
    // snapshot; still unknown = the service shows nothing in this run.
    prepare: isAndroid
        ? () async {
            await mutes.ensureKnown();
          }
        : null,
  );
  iosBackgroundPush = () async {
    Diag.log('sync', 'ios_wake');
    final result = await pushSync.onIosBackgroundPush();
    Diag.log('sync', 'ios_wake_done', {'result': result});
    return result;
  };
  _inboxOwner.onSync = (push) async {
    Diag.log('sync', 'ui_handover', {
      'type': Diag.oneOf(push['type'], diagPushTypes),
    });
    await pushSync.run(uiPushSyncBudget, push: push);
    Diag.log('sync', 'ui_handover_done');
  };
  if (ringPlatform != null) {
    ringCoordinator = CallRingCoordinator(
      platform: ringPlatform,
      calls: webrtcManager,
      signalR: signalRClient,
      onMissedCall: notifications.onMissedCall,
      // Phones only (ringPlatform is null elsewhere).
      // Unknown (null, the first moments of a start) counts as visible:
      // the in-app ringing screen is about to be there.
      inBackground: () {
        final state = WidgetsBinding.instance.lifecycleState;
        return state != null && state != AppLifecycleState.resumed;
      },
    );
    coordinatorForHub = ringCoordinator;
    // Subscribes before SignalR connects: the hub delivers pending calls and
    // `cancelled` tombstones right on connect.
    unawaited(ringCoordinator.start());
  }
  // Delete chats (spec 2026-11-09-delete-chats-contacts): here, then on the
  // other own devices; a deleted chat's notifications go like after a read.
  final chatDeletion = ChatDeletionService(
    database: db,
    sender: ownDevices,
    directory: () => devices.isOpen ? devices.directory : null,
    apiClient: apiClient,
    onDeleted: (id, threads) =>
        unawaited(notifications.onConversationDeleted(id, threads)),
  );
  inbox.persistedMessages.listen(
    (m) => unawaited(
      notifications.onMessage(m, thread: inbox.threadDecisionOf(m.id)),
    ),
  );
  inbox.appliedReactions.listen((r) => unawaited(notifications.onReaction(r)));
  inbox.readElsewhere.listen(
    (id) => unawaited(notifications.onConversationRead(id)),
  );
  // A thread notification has its own tag; the conversation's cancel
  // above does not name it.
  inbox.threadsReadElsewhere.listen(
    (t) => unawaited(notifications.onThreadRead(t.conversationId, t.root)),
  );
  // Deleted for everyone: the notification that still shows its text goes.
  inbox.previewsDeleted.listen(
    (p) => unawaited(
      notifications.onPreviewDeleted(p.conversationId, threadRoot: p.root),
    ),
  );
  channels.newPosts.listen((p) => unawaited(notifications.onChannelPost(p)));
  // An incoming call while the app is in the background: ring visibly. The
  // notification is withdrawn as soon as the call stops ringing.
  var ringingFrom = '';
  webrtcManager.addListener(hubLifecycle.onCallsChanged);
  // Also a group call that ended, and its `leave` that went out.
  groupCalls.addListener(hubLifecycle.onCallsChanged);
  // A contact renamed while a group call runs: the tiles follow.
  memberNames.addListener(groupCalls.namesChanged);
  webrtcManager.addListener(() {
    final remote = webrtcManager.remoteDeviceId;
    // A call ringing in CallKit / the Android call screen needs no second
    // notification.
    final ringing =
        webrtcManager.isIncoming &&
        !webrtcManager.ringsInSystemUi &&
        remote != null;
    if (ringing && remote != ringingFrom) {
      ringingFrom = remote;
      unawaited(notifications.onIncomingCall(remote));
    } else if (!ringing && ringingFrom.isNotEmpty) {
      ringingFrom = '';
      unawaited(notifications.onCallNotRinging());
    }
  });
  // Same for a group call ring (titled with the group's local name).
  var ringingGroupCall = '';
  groupCalls.addListener(() {
    final ring = groupCalls.incoming;
    if (ring != null && ring.callId != ringingGroupCall) {
      ringingGroupCall = ring.callId;
      unawaited(notifications.onIncomingGroupCall(ring.groupId));
    } else if (ring == null && ringingGroupCall.isNotEmpty) {
      ringingGroupCall = '';
      unawaited(notifications.onCallNotRinging());
    }
  });
  unawaited(notifications.start());
  // Started without ever being on screen (iOS: launched by a VoIP push
  // for a call, Android: by a push): the pause event that parks the hub
  // never comes, the process is suspended with its socket open and the
  // server would take the phone for online. A start that is still not
  // resumed after a moment counts as the background; `onResume` undoes it.
  if (isAndroid || isIos) {
    Timer(const Duration(seconds: 10), () {
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        hubLifecycle.onBackground();
      }
    });
  }
  // Back from the system settings (or another app): the permission may have
  // changed there.
  AppLifecycleListener(
    onStateChange: (state) {
      Diag.log('app', 'lifecycle', {'state': state});
      mediaAuto.onLifecycle(state);
      // The process may be frozen right after: write what is buffered.
      if (state != AppLifecycleState.resumed) unawaited(Diag.flush());
    },
    onPause: () {
      if (isAndroid || isIos) hubLifecycle.onBackground();
    },
    onResume: () {
      unawaited(notifications.refreshPermission());
      // A parked hub (background, or an iOS push wake) is connected again;
      // otherwise the connection is probed (send-reliability C3).
      hubLifecycle.onForeground();
      // Back in the foreground: failed messages get a try now (R2), and
      // the chat on screen counts as read now (S2).
      unawaited(resend.trigger());
      unawaited(readSync.onResume().catchError((Object _) {}));
    },
  );
  // The network changed, the browser came back online or the tab became
  // visible (C3): same immediate look at the connection. Lives as long as
  // the app, so the stop function is not kept.
  startReconnectTriggers(() => unawaited(signalRClient.reconnectNow()));
  // The server keeps no offline queue for channels, so every transition to
  // "connected" (app start, reconnect, first connect after onboarding) pulls
  // what was missed and re-joins the hub groups. One sync per transition —
  // not a polling loop.
  var wasConnected = false;
  signalRClient.addListener(() {
    final connected = signalRClient.connected;
    if (connected && !wasConnected) {
      unawaited(channels.sync().catchError((Object _) {}));
      // A DeviceListChanged hint sent while this device was offline is lost,
      // so a (re)connect re-checks the own list (cheap no-op when unlinked).
      if (devices.isOpen) unawaited(devices.checkOwnList());
      // Own-device sync messages that failed while offline.
      if (devices.isOpen) {
        unawaited(ownDevices.resendPending().catchError((Object _) {}));
      }
      // Failed chat messages, also those of chats that are not open, and
      // leftovers of a killed app (spec auto-resend R1/R2).
      unawaited(resend.trigger());
      // A connect is the first moment the device is surely registered (also
      // right after onboarding), and after an outage the chat list may have
      // loaded while GET /mutes failed; one cheap re-read per transition.
      unawaited(mutes.load().catchError((Object _) {}));
      unawaited(blocks.refresh());
      // First connect after onboarding = the moment for the one automatic
      // permission prompt (mobile); every connect re-registers the push
      // token, which also retries a registration that failed offline.
      unawaited(notifications.onConnected());
      // Flow 7: capabilities, spaces, pending space operations, queued key
      // messages. A hub event missed while offline is caught up here.
      unawaited(spaces.sync().catchError((Object _) {}));
      profileRuntime.trigger();
      mediaAuto.onConnected();
      // Banners of running group calls, and a rejoin when this device was
      // in one while the connection was down (group calls G11/G12).
      unawaited(groupCalls.onConnected());
    }
    wasConnected = connected;
  });

  // Delete account (spec 2026-11-14-go-live D12): after the server deleted
  // the identity, this empties the app in-process and starts onboarding
  // again. Order: stop the network first so nothing writes while the
  // tables are emptied; the database key stays (the file is reused).
  final accountDeletion = AccountDeletionService(
    api: apiClient,
    storage: secureStorage,
    isCompanion: () => devices.isCompanion,
    // A linked device hands its space keys to the other devices before it
    // goes; the identity key copy goes before the tables are emptied.
    keysHandedOver: spaces.handOverKeysToOwnDevices,
    // In the queue in which a received key is accepted, so none is
    // stored half way through this.
    clearIdentityKeyCopy: () => MessageProcessingQueue.forDatabase(
      db,
    ).run(keyManager.clearSyncedIdentitySigningSeed),
    wipeLocal: () async {
      await devices.beforeIdentityChange?.call();
      await signalRClient.disconnect();
      await profileRuntime.quiesceForWipe();
      await mediaAuto.quiesceForWipe();
      authService.clearToken();
      await wipeDatabase(db);
      await devices.close();
      await MediaService.instance.deleteAllLocal();
      await secureStorage.deleteAllExceptDbKey();
      blocks.clear();
      spaces.reset();
      await channels.load();
      router.go('/onboarding');
    },
  );

  await sessionManager.finalizePreKeyCleanup();
  if (deviceId.isNotEmpty) {
    unawaited(signalRClient.connect().catchError((Object _) {}));
  }

  runApp(
    MultiProvider(
      providers: [
        // -- Infrastructure providers (non-disposable) ----------------------
        // These are plain Provider.value because they don't extend
        // ChangeNotifier and have no dispose logic.
        Provider.value(value: db),
        Provider.value(value: apiClient),
        Provider.value(value: authService),
        Provider.value(value: secureStorage),
        Provider.value(value: keyManager),
        ChangeNotifierProvider.value(value: profileRuntime.profiles),
        Provider.value(value: profileRuntime.distribution),
        Provider.value(value: botDelegation),
        Provider.value(value: botRunQueries),
        Provider.value(value: sessionManager),
        Provider.value(value: inbox),
        Provider.value(value: mediaAuto),
        ChangeNotifierProvider.value(value: mediaAutoSettings),
        ChangeNotifierProvider.value(value: mediaAuto.downloader),
        Provider.value(value: contactSync),
        Provider.value(value: resend),
        Provider<GroupTopicService?>.value(value: groupTopics),
        Provider<ThreadService?>.value(value: threads),
        Provider.value(value: readSync),
        Provider.value(value: chatDeletion),
        ChangeNotifierProvider.value(value: historyTransfer),

        // -- Network providers (ChangeNotifier-based) -----------------------
        // SignalR and WebRTC are ChangeNotifiers so UI can react to
        // connection state changes (offline banner, call state).
        ChangeNotifierProvider.value(value: signalRClient),
        ChangeNotifierProvider.value(value: webrtcManager),
        ChangeNotifierProvider.value(value: groupCalls),
        ChangeNotifierProvider.value(value: callAudio),
        ChangeNotifierProvider.value(value: memberNames),
        // Requirement B5: the call in progress for the app-wide bar, from
        // the two managers alone (no chat row, no member profiles).
        ChangeNotifierProvider(
          create: (_) => ActiveCallController(
            calls: webrtcManager,
            groupCalls: groupCalls,
          ),
        ),
        ChangeNotifierProvider.value(value: devices),

        // -- Feature controllers --------------------------------------------
        // Chat list and contacts controllers are app-wide singletons because
        // multiple screens reference them (e.g. group create reads contacts,
        // chat screen updates chat list timestamps).
        ChangeNotifierProvider(create: (_) => ChatListController(database: db)),
        ChangeNotifierProvider(
          create: (_) => ContactsController(
            database: db,
            apiClient: apiClient,
            onLocalChange: (deviceId) async {
              if (devices.isOpen) await contactSync.contactChanged(deviceId);
            },
            onLocalRemove: (deviceId, removedAt) async {
              if (devices.isOpen) {
                await contactSync.contactRemoved(deviceId, removedAt);
              }
            },
            remoteChanges: inbox.contactsChanged,
          ),
        ),
        ChangeNotifierProvider.value(value: channels),
        ChangeNotifierProvider.value(value: spaces),
        ChangeNotifierProvider.value(value: mutes),
        ChangeNotifierProvider.value(value: blocks),
        Provider.value(value: accountDeletion),
        ChangeNotifierProvider.value(value: notifications),
        // Group participant colors (spec 2026-11-09-participant-colors):
        // app-wide so every open chat repaints when a choice changes.
        ChangeNotifierProvider(
          create: (_) => ParticipantColors(database: db)..start(),
        ),
        // Settings > Notifications: Android 14+ full-screen call permission.
        Provider<FullScreenIntentAccess?>.value(
          value: isAndroid ? ringPlatform : null,
        ),

        // -- Auth / security ------------------------------------------------
        Provider(create: (_) => AppLock(secureStorage: secureStorage)),
      ],
      child: const CallTypeApp(),
    ),
  );
}

/// The UI language: the OS preference list resolved against the shipped
/// locales, exactly like MaterialApp without a `locale:` does.
Locale _appLocale() => basicLocaleListResolution(
  PlatformDispatcher.instance.locales,
  AppLocalizations.supportedLocales,
);
