import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/storage/database.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

const aPhoneId = 'a0000000-0000-4000-8000-000000000001';
const aWebId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';

/// One app instance: real database, real ratchets, the real inbox and chat
/// controller. Only the network is the in-memory fake server.
class _Node {
  _Node(this.device, this.server) : hub = FakeHubClient(server, device.id) {
    directory = server.directoryFor(device);
    inbox = MessageInboxService(
      database: device.db,
      sessionManager: device.sessions,
      incomingMessages: server.inboxes[device.id]!.stream,
      directory: () => directory,
      apiClient: FakeDeviceApi(server),
      acknowledge: hub.acknowledgeMessage,
    )..start();
  }

  final TestDevice device;
  final FakeMultiDeviceServer server;
  final FakeHubClient hub;
  late final DeviceDirectory directory;
  late final MessageInboxService inbox;

  ChatController chat(String conversationId) => ChatController(
    database: device.db,
    signalRClient: hub,
    sessionManager: device.sessions,
    inbox: inbox,
    apiClient: FakeDeviceApi(server),
    conversationId: conversationId,
    directory: directory,
  );

  Future<List<Message>> messages() => device.db.select(device.db.messages).get();

  Future<Conversation?> conversation(String id) => (device.db.select(
    device.db.conversations,
  )..where((c) => c.id.equals(id))).getSingleOrNull();

  Future<void> settle() =>
      MessageProcessingQueue.forDatabase(device.db).run(() async {});

  Future<void> close() async {
    await inbox.dispose();
    hub.dispose();
  }
}

void main() {
  late FakeMultiDeviceServer server;
  late _Node aPhone;
  late _Node aWeb;
  late _Node bob;

  /// Lets every delivered envelope reach its inbox and be processed.
  Future<void> settle() async {
    for (var round = 0; round < 3; round++) {
      await Future<void>.delayed(Duration.zero);
      for (final node in [aPhone, aWeb, bob]) {
        await node.settle();
      }
    }
  }

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    server = FakeMultiDeviceServer();
    final devices = [
      for (final id in [aPhoneId, aWebId, bobId]) await TestDevice.create(id),
    ];
    devices.forEach(server.add);
    aPhone = _Node(devices[0], server);
    aWeb = _Node(devices[1], server);
    bob = _Node(devices[2], server);
    // A links its web device (what Settings > Linked devices does) and both
    // of A's devices verify the list.
    await server.link(aPhone.device, [aWeb.device], version: 1);
    await aPhone.directory.refresh(aPhoneId, ensurePinned: (_) async {});
    await aWeb.directory.refresh(aPhoneId, ensurePinned: server.pinFor(aWeb.device));
    await bob.device.db
        .into(bob.device.db.conversations)
        .insert(ConversationsCompanion.insert(id: aPhoneId, type: 'direct'));
  });

  tearDown(() async {
    for (final node in [aPhone, aWeb, bob]) {
      await node.close();
    }
    await server.close();
    for (final node in [aPhone, aWeb, bob]) {
      await node.device.close();
    }
  });

  test('a message to A reaches both of A\'s devices, in the chat with B', () async {
    final toA = bob.chat(aPhoneId);
    addTearDown(toA.dispose);

    await toA.sendMessage('hello both');
    await settle();

    expect((await bob.messages()).single.status, 'sent');
    for (final node in [aPhone, aWeb]) {
      final message = (await node.messages()).single;
      expect(message.body, 'hello both');
      expect(message.conversationId, bobId);
      expect(message.senderId, bobId);
      expect(message.status, 'delivered');
      expect((await node.conversation(bobId))!.unreadCount, 1);
    }
    // B learned A's list from the stale answer and keeps it.
    expect(await bob.directory.devicesOf(aPhoneId), [aPhoneId, aWebId]);
  });

  test('the web device replies and retracts; B and A\'s phone follow', () async {
    final toA = bob.chat(aPhoneId);
    addTearDown(toA.dispose);
    await toA.sendMessage('hello both');
    await settle();

    final fromWeb = aWeb.chat(bobId);
    addTearDown(fromWeb.dispose);
    expect(fromWeb.myIdentityId, aPhoneId);
    await fromWeb.sendMessage('from the web');
    await settle();

    final atBob = (await bob.messages()).firstWhere((m) => m.body == 'from the web');
    expect(atBob.conversationId, aPhoneId);
    expect(atBob.senderId, aPhoneId);
    final copy = (await aPhone.messages()).firstWhere((m) => m.body == 'from the web');
    expect(copy.conversationId, bobId);
    expect(copy.senderId, aPhoneId);
    expect(copy.status, 'sent');
    // Only B's message is unread on the phone; its own copy is not.
    expect((await aPhone.conversation(bobId))!.unreadCount, 1);

    final sent = (await aWeb.messages()).firstWhere((m) => m.body == 'from the web');
    expect(await fromWeb.deleteForEveryone(sent.id), isTrue);
    await settle();
    for (final node in [bob, aPhone]) {
      expect(
        (await node.messages()).firstWhere((m) => m.id == sent.id).deleted,
        isTrue,
      );
    }
  });

  test('after A removes the web device, B\'s next message leaves it out', () async {
    final toA = bob.chat(aPhoneId);
    addTearDown(toA.dispose);
    await toA.sendMessage('hello both');
    await settle();
    await server.link(aPhone.device, [], version: 2);
    final webBefore = (await aWeb.messages()).length;

    await toA.sendMessage('phone only');
    await settle();

    expect((await bob.messages()).map((m) => m.status), everyElement('sent'));
    expect((await aPhone.messages()).map((m) => m.body), contains('phone only'));
    expect(await aWeb.messages(), hasLength(webBefore));
    expect(await bob.directory.devicesOf(aPhoneId), [aPhoneId]);
  });

  test('a companion whose bundle is gone is skipped and reported as vanished', () async {
    // The server forgot the web device (it deleted itself) but A's signed
    // list still names it and A has no session with it.
    server.members.remove(aWebId);
    await aPhone.device.db
        .into(aPhone.device.db.conversations)
        .insert(ConversationsCompanion.insert(id: bobId, type: 'direct'));
    final devices = await server.deviceServiceFor(aPhone.device);
    await devices.checkOwnList(aPhoneId);
    final controller = ChatController(
      database: aPhone.device.db,
      signalRClient: aPhone.hub,
      sessionManager: aPhone.device.sessions,
      inbox: aPhone.inbox,
      apiClient: _GoneBundleApi(server, aWebId),
      conversationId: bobId,
      directory: aPhone.directory,
      onMissingOwnDevice: (d) => unawaited(devices.reportVanishedCompanions([d])),
    );
    addTearDown(controller.dispose);

    await controller.sendMessage('still works');
    await until(() => devices.vanishedCompanions.contains(aWebId));
    await settle();

    expect((await aPhone.messages()).single.status, 'sent');
    expect((await bob.messages()).single.body, 'still works');
    expect(devices.vanishedCompanions, {aWebId});
  });

  test('a group message reaches both devices of A and the web replies into it', () async {
    server.groups['g'] = [bobId, aPhoneId];
    await bob.device.db
        .into(bob.device.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'g', type: 'group'));
    final fromBob = bob.chat('g');
    addTearDown(fromBob.dispose);
    await fromBob.sendMessage('hi group');
    await settle();

    for (final node in [aPhone, aWeb]) {
      final m = (await node.messages()).single;
      expect(m.conversationId, 'g');
      expect(m.senderId, bobId);
    }

    final fromWeb = aWeb.chat('g');
    addTearDown(fromWeb.dispose);
    await fromWeb.sendMessage('web here');
    await settle();

    final atBob = (await bob.messages()).firstWhere((m) => m.body == 'web here');
    expect(atBob.conversationId, 'g');
    expect(atBob.senderId, aPhoneId);
    final atPhone = (await aPhone.messages()).firstWhere((m) => m.body == 'web here');
    expect(atPhone.senderId, aPhoneId);
    expect(atPhone.status, 'sent');
  });

  test('a member added between encrypt and send still gets the message', () async {
    final carol = await TestDevice.create('c0000000-0000-4000-8000-000000000001');
    server.add(carol);
    final carolNode = _Node(carol, server);
    addTearDown(() async {
      await carolNode.close();
      await carol.close();
    });
    server.groups['g'] = [bobId, aPhoneId];
    await bob.device.db
        .into(bob.device.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'g', type: 'group'));
    // The hub already sees carol when the send arrives, the client encrypted
    // for the two-member group.
    final hub = _GrowingHub(server, bobId, () => server.groups['g']!.add(carol.id));
    addTearDown(hub.dispose);
    final controller = ChatController(
      database: bob.device.db,
      signalRClient: hub,
      sessionManager: bob.device.sessions,
      inbox: bob.inbox,
      apiClient: FakeDeviceApi(server),
      conversationId: 'g',
      directory: bob.directory,
    );
    addTearDown(controller.dispose);

    await controller.sendMessage('welcome');
    await settle();
    await carolNode.settle();

    expect((await bob.messages()).single.status, 'sent');
    expect((await carolNode.messages()).single.body, 'welcome');
    expect((await aWeb.messages()).single.body, 'welcome');
  });

  // Review 10 of 1.5.0. The server moves the group rows of a device that
  // is linked to the identity it joins, so the hub requires every device
  // of that identity. A peer that knew the device as a contact used to
  // refuse the list that names it (device_claimed_by_other_identity) and
  // could never send to the group again.
  test('a device bob knows as a contact is linked to A: bob still sends to '
      'the group they share, now to every device of A', () async {
    final tablet = await TestDevice.create('c0000000-0000-4000-8000-000000000001');
    server.add(tablet);
    final tabletNode = _Node(tablet, server);
    addTearDown(() async {
      await tabletNode.close();
      await tablet.close();
    });
    server.groups['g'] = [bobId, tablet.id];
    await bob.device.db
        .into(bob.device.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'g', type: 'group'));
    await bob.device.db.into(bob.device.db.contacts).insert(
      ContactsCompanion.insert(
        deviceId: tablet.id,
        userHandle: 'CT-TABL-0000',
        identityKey: base64Decode(await tablet.keys.getPublicIdentityKey()),
        addedAt: DateTime.now(),
      ),
    );
    final fromBob = bob.chat('g');
    addTearDown(fromBob.dispose);
    await fromBob.sendMessage('before');
    await settle();
    await tabletNode.settle();
    expect((await tabletNode.messages()).single.body, 'before');

    // The link: A's list names the tablet, the group row is A's now.
    await server.link(aPhone.device, [aWeb.device, tablet], version: 2);
    server.groups['g'] = [bobId, aPhoneId];

    await fromBob.sendMessage('after');
    await settle();
    await tabletNode.settle();

    final sent = (await bob.messages()).firstWhere((m) => m.body == 'after');
    expect(sent.status, 'sent');
    expect(await bob.directory.identityOf(tablet.id), aPhoneId);
    for (final node in [aPhone, aWeb, tabletNode]) {
      expect(
        (await node.messages()).where((m) => m.body == 'after'),
        hasLength(1),
        reason: node.device.id,
      );
    }
  });

  // Review 11 of 1.5.0. Adding a contact stores no keys before the first
  // handshake, so bob has no pin for the tablet when it is linked. The
  // refresh takes the pin through the normal session start; without that
  // the list stayed refused and bob's group sends failed for good.
  test('a saved contact bob never wrote to is linked to A: bob sends to the '
      'group, every device of A gets it', () async {
    final tablet = await TestDevice.create('c0000000-0000-4000-8000-000000000002');
    server.add(tablet);
    final tabletNode = _Node(tablet, server);
    addTearDown(() async {
      await tabletNode.close();
      await tablet.close();
    });
    await bob.device.db
        .into(bob.device.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'g2', type: 'group'));
    await bob.device.db.into(bob.device.db.contacts).insert(
      ContactsCompanion.insert(
        deviceId: tablet.id,
        userHandle: 'CT-TABL-0002',
        identityKey: Uint8List(0),
        addedAt: DateTime.now(),
      ),
    );
    expect(await bob.device.sessions.hasSession(tablet.id), isFalse);

    await server.link(aPhone.device, [aWeb.device, tablet], version: 2);
    server.groups['g2'] = [bobId, aPhoneId];

    final fromBob = bob.chat('g2');
    addTearDown(fromBob.dispose);
    await fromBob.sendMessage('first');
    await settle();
    await tabletNode.settle();

    expect((await bob.messages()).single.status, 'sent');
    expect(await bob.directory.identityOf(tablet.id), aPhoneId);
    for (final node in [aPhone, aWeb, tabletNode]) {
      expect(
        (await node.messages()).where((m) => m.body == 'first'),
        hasLength(1),
        reason: node.device.id,
      );
    }
  });
}

/// The key bundle of [gone] answers 404, like a device that deleted itself.
class _GoneBundleApi extends FakeDeviceApi {
  _GoneBundleApi(super.server, this.gone);
  final String gone;

  @override
  Future<Map<String, dynamic>> getKeyBundle(String deviceId) {
    if (deviceId != gone) return super.getKeyBundle(deviceId);
    final request = RequestOptions(path: '/devices/$deviceId/key-bundle');
    throw DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 404),
    );
  }
}

/// A hub whose group grows right before the first send is judged.
class _GrowingHub extends FakeHubClient {
  _GrowingHub(super.server, super.deviceId, this.grow);
  final void Function() grow;
  var _grown = false;

  @override
  Future<void> sendGroupFanout(
    String groupId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) {
    if (!_grown) {
      _grown = true;
      grow();
    }
    return super.sendGroupFanout(groupId, encryptedPayloads, messageId: messageId);
  }
}
