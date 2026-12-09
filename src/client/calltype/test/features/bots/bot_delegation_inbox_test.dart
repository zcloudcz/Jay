// The inbox side of `bot-delegation-state` (package S21,
// arch-delegation.md 3.2): a control type with no row, no unread and a
// `control:` marker, queued durably in the inbox transaction and handed to
// BotDelegationService after the commit; `bot-delegation` and
// `bot-delegation-request` are acked and dropped.

import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/bots/bot_delegation_service.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

void main() {
  late TestDevice bot;
  late TestDevice owner;
  late StreamController<Map<String, dynamic>> transport;
  late MessageInboxService inbox;
  late BotDelegationStateQueue queue;
  late List<String> acks;
  late List<({String body, String device, String identity})> calls;
  var nextId = 0;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    bot = await TestDevice.create('bot');
    owner = await TestDevice.create('owner');
    transport = StreamController<Map<String, dynamic>>();
    acks = [];
    calls = [];
    queue = BotDelegationStateQueue(
      database: owner.db,
      handler:
          ({
            required String body,
            required String senderDeviceId,
            required String senderIdentityId,
          }) async => calls.add((
            body: body,
            device: senderDeviceId,
            identity: senderIdentityId,
          )),
    );
    inbox = MessageInboxService(
      database: owner.db,
      sessionManager: owner.sessions,
      directory: () => owner.directory,
      incomingMessages: transport.stream,
      acknowledge: (sender, id) async => acks.add(id),
      botDelegations: queue,
    );
    inbox.start();
    await bot.sessions.initiateSession(owner.id, await owner.keyBundle());
  });

  tearDown(() async {
    await inbox.dispose();
    await transport.close();
    await bot.close();
    await owner.close();
  });

  Future<String> deliver(String type, String body, {String? groupId}) async {
    final messageId = 'd-${nextId++}';
    final envelope = await bot.sessions.encryptMessage(
      owner.id,
      jsonEncode({
        'v': 1,
        'id': messageId,
        'type': type,
        'body': body,
        'groupId': groupId,
        'to': 'owner',
        'createdAt': '2026-12-09T10:00:00Z',
      }),
    );
    transport.add({
      'messageId': messageId,
      'senderId': bot.id,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
      'groupId': groupId,
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(owner.db).run(() async {});
    return messageId;
  }

  test('a state answer is acked, leaves no row and reaches the service '
      'with the authenticated sender', () async {
    final id = await deliver(botDelegationStateType, '{"v":1}');
    await queue.drain();
    expect(acks, [id]);
    expect(await owner.db.select(owner.db.messages).get(), isEmpty);
    expect(await owner.db.select(owner.db.conversations).get(), isEmpty);
    expect(calls.single.body, '{"v":1}');
    expect(calls.single.device, 'bot');
    expect(calls.single.identity, 'bot');
  });

  test('the owner-side types are acked and dropped', () async {
    await deliver(botDelegationType, '{"v":1}');
    await deliver(botDelegationRequestType, '{"v":1}');
    await queue.drain();
    expect(acks, hasLength(2));
    expect(calls, isEmpty);
    expect(await owner.db.select(owner.db.messages).get(), isEmpty);
  });
}
