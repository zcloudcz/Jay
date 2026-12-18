// Shared test node for the spaces flows (package S09): one real device with
// its database, ratchets, inbox, key-message queue and SpaceController,
// wired exactly like main.dart (buildSpaceRuntime), against
// FakeMultiDeviceServer (hub, device lists, group fan-out) and its spaces
// model.

import 'dart:async';

import 'package:calltype/features/bots/bot_delegation_service.dart';
import 'package:calltype/features/chat/bot_runs.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/devices/device_service.dart';
import 'package:calltype/features/spaces/space_control_queue.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/threads/thread_roster.dart';
import 'package:calltype/features/threads/thread_service.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/identity_key_sync.dart'
    show identityKeyCopyEnabled;
import 'package:calltype_core/spaces/capabilities.dart'
    show capabilityIdentityKey;
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter_test/flutter_test.dart' show addTearDown;

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

class SpaceNode {
  SpaceNode._(this.server, this.device, this.identity)
    : hub = FakeHubClient(server, device.id) {
    server.hubs[device.id] = hub;
  }

  final FakeMultiDeviceServer server;
  final TestDevice device;
  final String identity;
  final FakeHubClient hub;
  late final DeviceDirectory directory;

  /// The real multi-device state of the app (link, device-list hints),
  /// when the node was created with `deviceService: true`; [directory] is
  /// then the service's own.
  DeviceService? devices;

  /// Wire the own link events into the SpaceController like main.dart.
  /// False = the app before the companion sync fix (an old build).
  bool linkHook = true;
  late final SpaceControlQueue controls = SpaceControlQueue(
    database: device.db,
    seal: (
      seal: device.keys.sealIdentityKeyInTransit,
      open: device.keys.openIdentityKeyInTransit,
    ),
  );
  MessageInboxService? inbox;
  SpaceController? _spaces;
  SpaceController get spaces => _spaces!;

  /// [SpaceController.ownDeviceRetryAfter] of this node (null: default).
  Duration? ownDeviceRetryAfter;

  /// C2 (the identity signing key copied to linked devices) for this
  /// node. As the app ships it (identityKeyCopyEnabled: on since 1.6.0);
  /// tests of the off mode call [disableIdentityKeyCopy].
  bool identityKeyCopy = identityKeyCopyDefault;

  /// What new nodes start with. A test of the kept C2 code calls
  /// [enableIdentityKeyCopy] first; it is reset when that test ends.
  static bool identityKeyCopyDefault = identityKeyCopyEnabled;

  /// The off mode (as 1.5.0 shipped) for the nodes of one test.
  static void disableIdentityKeyCopy() {
    identityKeyCopyDefault = false;
    addTearDown(() => identityKeyCopyDefault = identityKeyCopyEnabled);
  }

  static void enableIdentityKeyCopy() {
    identityKeyCopyDefault = true;
    addTearDown(() => identityKeyCopyDefault = identityKeyCopyEnabled);
  }

  /// Replaces the spaces API (an old server, a failing one).
  SpaceApi Function()? apiOverride;

  String get id => device.id;
  AppDatabase get db => device.db;

  /// A device registered with the hub and the spaces model; nothing runs
  /// yet (an offline device). [primary] makes it a companion. [isBot]
  /// registers it as a bot device; [recordPlaintext] keeps every payload it
  /// decrypts (`device.sessions` is a [RecordingSessionManager]).
  static Future<SpaceNode> create(
    FakeMultiDeviceServer server,
    String id, {
    String? primary,
    String handle = 'CT-TEST-0000',
    bool isBot = false,
    bool recordPlaintext = false,
    bool deviceService = false,
  }) async {
    final device = await TestDevice.create(
      id,
      recordPlaintext: recordPlaintext,
    );
    server.add(device);
    await server.registerSpaceDevice(
      device,
      primary: primary,
      handle: handle,
      isBot: isBot,
    );
    final node = SpaceNode._(server, device, primary ?? id);
    await node._open(deviceService: deviceService);
    return node;
  }

  Future<void> _open({required bool deviceService}) async {
    if (deviceService) {
      final service = DeviceService(
        database: device.db,
        apiClient: FakeDeviceApi(server),
        keyManager: device.keys,
        sessionManager: device.sessions,
        signalRClient: hub,
      );
      await service.open(id);
      devices = service;
      directory = service.directory;
    } else {
      directory = server.directoryFor(device);
    }
  }

  /// The app was killed and is started again: the SAME database and keys,
  /// but a new DeviceService (it loads whatever device list the database
  /// holds), hub client and SpaceController; nothing in memory survives.
  /// Returns the new node, not started yet. Only for a node whose inbox
  /// never ran (the server's inbox stream has a single listener).
  Future<SpaceNode> reopen() async {
    assert(inbox == null, 'reopen() needs a node started withInbox: false');
    await close();
    hub.dispose();
    final node = SpaceNode._(server, device, identity);
    await node._open(deviceService: devices != null);
    return node;
  }

  /// Comes online: the inbox drains the queued hub messages and the
  /// controller starts (like main.dart). Does not sync by itself.
  /// Without [withInbox] the device's hub messages stay queued on the
  /// server (a test reads them itself). [threadRoster], [botRuns] and
  /// [botDelegations] wire the thread, run state and delegation paths of
  /// the inbox like main.dart does.
  Future<void> start({
    bool listenToEvents = false,
    bool withInbox = true,
    ThreadRoster? threadRoster,
    BotRunStore? botRuns,
    BotDelegationStateQueue? botDelegations,
  }) async {
    if (withInbox) {
      startInbox(
        threadRoster: threadRoster,
        botRuns: botRuns,
        botDelegations: botDelegations,
      );
    }
    _spaces = SpaceController(
      database: db,
      runtime: () => buildSpaceRuntime(
        database: db,
        api: apiOverride?.call() ?? server.spaceApiFor(id),
        apiClient: FakeDeviceApi(server),
        directory: directory,
        keyManager: device.keys,
        sessionManager: device.sessions,
        hub: hub,
        linkExpectedFrom: (id) => devices?.expectsLinkTo(id) ?? false,
        identityKeyCopy: identityKeyCopy,
      ),
      capabilities: [
        // The off mode publishes no `idkey1`, like the app with the
        // switch off.
        for (final c in appCapabilities)
          if (identityKeyCopy || c != capabilityIdentityKey) c,
        if (identityKeyCopy && !appCapabilities.contains(capabilityIdentityKey))
          capabilityIdentityKey,
      ],
      controls: controls,
      spaceChanged: listenToEvents ? hub.onSpaceChanged : null,
      linkEvents: linkHook ? devices?.ownLinkEvents : null,
      ownDeviceRetryAfter: ownDeviceRetryAfter ?? const Duration(seconds: 61),
    );
    await spaces.start();
  }

  /// The inbox starts reading: the hub messages queued for this device
  /// while it was away (started `withInbox: false`) are processed now.
  void startInbox({
    ThreadRoster? threadRoster,
    BotRunStore? botRuns,
    BotDelegationStateQueue? botDelegations,
  }) {
    inbox ??= MessageInboxService(
      database: db,
      sessionManager: device.sessions,
      incomingMessages: server.inboxes[id]!.stream,
      directory: () => directory,
      apiClient: FakeDeviceApi(server),
      acknowledge: hub.acknowledgeMessage,
      spaceControls: controls,
      threadRoster: threadRoster,
      botRuns: botRuns,
      botDelegations: botDelegations,
    )..start();
  }

  /// Lets the inbox process what arrived and the key queue run.
  Future<void> settle() async {
    for (var round = 0; round < 4; round++) {
      await Future<void>.delayed(Duration.zero);
      await MessageProcessingQueue.forDatabase(db).run(() async {});
      await controls.drain();
    }
  }

  ChatController chat(
    String conversationId, {
    String? threadRootId,
    ThreadService? threads,
    BotRunStore? botRuns,
  }) => ChatController(
    database: db,
    signalRClient: hub,
    sessionManager: device.sessions,
    inbox: inbox!,
    apiClient: FakeDeviceApi(server),
    conversationId: conversationId,
    directory: directory,
    threadRootId: threadRootId,
    threads: threads,
    botRuns: botRuns,
  );

  Future<Conversation?> conversation(String id) => (db.select(
    db.conversations,
  )..where((c) => c.id.equals(id))).getSingleOrNull();

  /// The hub is disposed by [FakeMultiDeviceServer.close].
  Future<void> close() async {
    _spaces?.dispose();
    devices?.dispose();
    await inbox?.dispose();
  }
}

/// Settles every node a few times (messages may bounce between them).
Future<void> settleAll(Iterable<SpaceNode> nodes) async {
  for (var round = 0; round < 3; round++) {
    for (final n in nodes) {
      await n.settle();
    }
  }
}
