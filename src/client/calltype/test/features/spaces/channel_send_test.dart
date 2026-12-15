// Sending into a space channel whose only member is the sender (bug report
// 2026-12-15: "when I send a message in a channel it says not sent, and
// sending again fails too").
//
// A fresh space has exactly one member in its default channel (bots join the
// space, not its channels), so the sender has no recipient identity at all:
// only its own other devices, or nobody. Spec 2026-12-15-send-reliability,
// section B1. Real pipeline: ChatController -> MessageSender -> FanoutSender
// -> hub model of FakeMultiDeviceServer -> the other device's inbox.

import 'dart:async';

import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/chat/resend_service.dart';
import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';
import 'space_node.dart';

const phoneId = 'a0000000-0000-4000-8000-000000000001';
const webId = 'a0000000-0000-4000-8000-000000000002';

void main() {
  late FakeMultiDeviceServer server;
  final nodes = <SpaceNode>[];

  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<SpaceNode> node(String id) async {
    final n = await SpaceNode.create(
      server,
      id,
      handle: 'CT-${id.substring(0, 4).toUpperCase()}-0000',
      deviceService: true,
    );
    nodes.add(n);
    return n;
  }

  Future<void> link(SpaceNode phone, SpaceNode web) async {
    web.devices!.expectLink(phone.id);
    server.recordConsent(web.id, phone.id);
    await phone.devices!.addCompanion(
      DeviceListEntry(
        deviceId: web.id,
        identityKey: await web.device.keys.getPublicIdentityKey(),
        signingKey: (await web.device.keys
            .getSignedIdentityBundle())['signingKey']!,
        consentSig: await signDeviceLinkConsent(
          companionSigningKey: await web.device.keys.getSigningKeyPair(),
          primaryDeviceId: phone.id,
          companionDeviceId: web.id,
        ),
      ),
    );
    await until(() => web.devices!.isCompanion);
  }

  /// The phone with one space; returns the id of its default channel.
  Future<(SpaceNode, String, String)> phoneWithSpace() async {
    final phone = await node(phoneId);
    await phone.start();
    await phone.spaces.sync();
    final spaceId = await phone.spaces.createSpace(
      name: 'Jay dev',
      defaultChannelName: 'general',
    );
    final channel = (await (phone.db.select(
      phone.db.conversations,
    )..where((c) => c.spaceId.equals(spaceId))).getSingle()).id;
    return (phone, spaceId, channel);
  }

  Future<List<Message>> own(SpaceNode n, String conversationId) =>
      (n.db.select(n.db.messages)..where(
            (m) =>
                m.conversationId.equals(conversationId) & m.type.equals('text'),
          ))
          .get();

  Future<String?> failure(SpaceNode n, String messageId) async =>
      (await (n.db.select(n.db.backupState)
                ..where((s) => s.key.equals('$sendFailPrefix$messageId')))
              .getSingleOrNull())
          ?.value;

  setUp(() {
    server = FakeMultiDeviceServer();
  });

  tearDown(() async {
    final all = [...nodes];
    nodes.clear();
    for (final n in all) {
      await n.close();
    }
    await server.close();
    for (final n in all) {
      await n.device.close();
    }
  });

  test('the only member of a channel, with one device, sends: the message is '
      'sent (nobody else has to receive it) and nothing is stored as a '
      'failure', () async {
    final (phone, _, channel) = await phoneWithSpace();

    final chat = phone.chat(channel);
    await chat.sendMessage('note to the channel');
    await phone.settle();

    final message = (await own(phone, channel)).single;
    expect(message.status, 'sent');
    expect(await failure(phone, message.id), isNull);
    // The hub was asked: only it knows whether a device this app has not
    // heard of must get a copy.
    expect(phone.hub.fanoutCalls.single.devices, isEmpty);
    chat.dispose();
  });

  test('the only member of a channel sends from the phone: the linked web '
      'app shows the message in the channel, and the web can answer', () async {
    final (phone, _, channel) = await phoneWithSpace();
    final web = await node(webId);
    await web.start();
    await web.spaces.sync();
    await link(phone, web);
    await settleAll([phone, web]);
    await until(() async => await web.conversation(channel) != null);

    final onPhone = phone.chat(channel);
    await onPhone.sendMessage('from the phone');
    await settleAll([phone, web]);

    final sent = (await own(phone, channel)).single;
    expect(sent.status, 'sent');
    expect((await own(web, channel)).single.body, 'from the phone');

    final onWeb = web.chat(channel);
    await onWeb.sendMessage('from the web');
    await settleAll([phone, web]);

    final webOwn = (await own(
      web,
      channel,
    )).singleWhere((m) => m.body == 'from the web');
    expect(webOwn.status, 'sent');
    expect(
      (await own(phone, channel)).map((m) => m.body),
      containsAll(['from the phone', 'from the web']),
    );
    onPhone.dispose();
    onWeb.dispose();
  });

  test('alone in a channel, a reply in a thread (the split fan-out has no '
      'leg to send) still asks the hub once and is sent', () async {
    final (phone, _, channel) = await phoneWithSpace();
    final chat = phone.chat(channel);
    await chat.sendMessage('root');
    await phone.settle();
    final root = (await own(phone, channel)).single;

    final thread = phone.chat(channel, threadRootId: root.id);
    await thread.sendMessage('reply to myself');
    await phone.settle();

    final reply = (await own(
      phone,
      channel,
    )).singleWhere((m) => m.body == 'reply to myself');
    expect(reply.status, 'sent');
    expect(reply.threadRootId, root.id);
    final call = phone.hub.fanoutCalls.singleWhere(
      (c) => c.messageId == reply.id,
    );
    expect(call.part, isFalse, reason: 'one whole call, no split leg');
    expect(call.devices, isEmpty);
    chat.dispose();
    thread.dispose();
  });

  test('alone in a group, with a companion this phone has not verified '
      'yet: the empty send is the question, device_list_stale the answer, '
      'and the repaired send reaches the companion', () async {
    const groupId = 'd0000000-0000-4000-8000-000000000001';
    final phone = await TestDevice.create(phoneId);
    final web = await TestDevice.create(webId);
    server
      ..add(phone)
      ..add(web);
    // Linked on the server; the phone's directory never fetched the list.
    await server.link(phone, [web], version: 1);
    server.groups[groupId] = [phoneId];
    final directory = server.directoryFor(phone);
    final hub = FakeHubClient(server, phoneId);
    final inbox = MessageInboxService(
      database: phone.db,
      sessionManager: phone.sessions,
      incomingMessages: server.inboxes[phoneId]!.stream,
      directory: () => directory,
      apiClient: FakeDeviceApi(server),
      acknowledge: hub.acknowledgeMessage,
    )..start();
    await phone.db
        .into(phone.db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: groupId,
            type: 'group',
            title: const Value('general'),
          ),
        );
    final chat = ChatController(
      database: phone.db,
      signalRClient: hub,
      sessionManager: phone.sessions,
      inbox: inbox,
      apiClient: FakeDeviceApi(server),
      conversationId: groupId,
      directory: directory,
    );
    addTearDown(() async {
      chat.dispose();
      await inbox.dispose();
      hub.dispose();
      await phone.close();
      await web.close();
    });

    await chat.sendMessage('after a stale list');
    await MessageProcessingQueue.forDatabase(phone.db).run(() async {});

    final message = await phone.db.select(phone.db.messages).getSingle();
    expect(message.status, 'sent');
    expect(hub.fanoutCalls.single.devices, {webId});
    // The companion got exactly one copy.
    final copies = <Map<String, dynamic>>[];
    server.inboxes[webId]!.stream.listen(copies.add);
    await pumpEventQueue();
    expect(copies.map((c) => c['messageId']), [message.id]);
  });

  test('a message app 1.2.0 left as "not sent" in a channel (stored reason '
      'no_recipients) goes out by itself after the update, without a tap; '
      'the same stored reason in a 1:1 chat stays a failure', () async {
    final (phone, _, channel) = await phoneWithSpace();
    const peer = 'b0000000-0000-4000-8000-000000000001';
    await phone.db
        .into(phone.db.conversations)
        .insert(ConversationsCompanion.insert(id: peer, type: 'direct'));
    // What 1.2.0 left behind: the row failed before anything was sealed
    // (no outbox), with the permanent reason.
    for (final (id, conversation) in [
      ('legacy-channel', channel),
      ('legacy-direct', peer),
    ]) {
      await phone.db
          .into(phone.db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              conversationId: conversation,
              senderId: phoneId,
              body: const Value('written on 1.2.0'),
              status: const Value('failed'),
              createdAt: DateTime.now().subtract(const Duration(days: 3)),
            ),
          );
      await phone.db
          .into(phone.db.backupState)
          .insert(
            BackupStateCompanion.insert(
              key: '$sendFailPrefix$id',
              value: 'no_recipients',
            ),
          );
    }
    final resend = ResendService(
      database: phone.db,
      sender: () => MessageSender(
        database: phone.db,
        signalRClient: phone.hub,
        sessionManager: phone.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: phone.directory,
      ),
      selfIdentityId: () => phoneId,
      timer: (_, _) => Timer(const Duration(days: 365), () {}),
    );
    addTearDown(resend.dispose);

    // The first connect after the update.
    await resend.trigger();
    await phone.settle();

    Future<Message> row(String id) => (phone.db.select(
      phone.db.messages,
    )..where((m) => m.id.equals(id))).getSingle();
    expect((await row('legacy-channel')).status, 'sent');
    expect(await failure(phone, 'legacy-channel'), isNull);
    expect(
      phone.hub.fanoutCalls.map((c) => c.messageId),
      contains('legacy-channel'),
    );
    expect((await row('legacy-direct')).status, 'failed');
    expect(await failure(phone, 'legacy-direct'), 'no_recipients');
  });

  test('a server before this fix rejects a fan-out without payloads AFTER '
      'its completeness check passed: the app reads that as "nobody had to '
      'get it" and the message is sent', () async {
    server.rejectEmptyFanout = true;
    final (phone, _, channel) = await phoneWithSpace();

    final chat = phone.chat(channel);
    await chat.sendMessage('old server');
    await phone.settle();

    final message = (await own(phone, channel)).single;
    expect(message.status, 'sent');
    expect(await failure(phone, message.id), isNull);
    chat.dispose();
  });
}
