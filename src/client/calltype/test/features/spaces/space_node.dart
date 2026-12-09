// Shared test node for the spaces flows (package S09): one real device with
// its database, ratchets, inbox, key-message queue and SpaceController,
// wired exactly like main.dart (buildSpaceRuntime), against
// FakeMultiDeviceServer (hub, device lists, group fan-out) and its spaces
// model.

import 'dart:async';

import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/spaces/space_control_queue.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

class SpaceNode {
  SpaceNode._(this.server, this.device, this.identity)
    : hub = FakeHubClient(server, device.id) {
    server.hubs[device.id] = hub;
    directory = server.directoryFor(device);
  }

  final FakeMultiDeviceServer server;
  final TestDevice device;
  final String identity;
  final FakeHubClient hub;
  late final DeviceDirectory directory;
  late final SpaceControlQueue controls = SpaceControlQueue(
    database: device.db,
  );
  MessageInboxService? inbox;
  SpaceController? _spaces;
  SpaceController get spaces => _spaces!;

  /// Replaces the spaces API (an old server, a failing one).
  SpaceApi Function()? apiOverride;

  String get id => device.id;
  AppDatabase get db => device.db;

  /// A device registered with the hub and the spaces model; nothing runs
  /// yet (an offline device). [primary] makes it a companion.
  static Future<SpaceNode> create(
    FakeMultiDeviceServer server,
    String id, {
    String? primary,
    String handle = 'CT-TEST-0000',
  }) async {
    final device = await TestDevice.create(id);
    server.add(device);
    await server.registerSpaceDevice(device, primary: primary, handle: handle);
    return SpaceNode._(server, device, primary ?? id);
  }

  /// Comes online: the inbox drains the queued hub messages and the
  /// controller starts (like main.dart). Does not sync by itself.
  /// Without [withInbox] the device's hub messages stay queued on the
  /// server (a test reads them itself).
  Future<void> start({
    bool listenToEvents = false,
    bool withInbox = true,
  }) async {
    if (withInbox) {
      inbox ??= MessageInboxService(
        database: db,
        sessionManager: device.sessions,
        incomingMessages: server.inboxes[id]!.stream,
        directory: () => directory,
        apiClient: FakeDeviceApi(server),
        acknowledge: hub.acknowledgeMessage,
        spaceControls: controls,
      )..start();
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
      ),
      controls: controls,
      spaceChanged: listenToEvents ? hub.onSpaceChanged : null,
    );
    await spaces.start();
  }

  /// Lets the inbox process what arrived and the key queue run.
  Future<void> settle() async {
    for (var round = 0; round < 4; round++) {
      await Future<void>.delayed(Duration.zero);
      await MessageProcessingQueue.forDatabase(db).run(() async {});
      await controls.drain();
    }
  }

  ChatController chat(String conversationId) => ChatController(
    database: db,
    signalRClient: hub,
    sessionManager: device.sessions,
    inbox: inbox!,
    apiClient: FakeDeviceApi(server),
    conversationId: conversationId,
    directory: directory,
  );

  Future<Conversation?> conversation(String id) => (db.select(
    db.conversations,
  )..where((c) => c.id.equals(id))).getSingleOrNull();

  /// The hub is disposed by [FakeMultiDeviceServer.close].
  Future<void> close() async {
    _spaces?.dispose();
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
