// The inbox side of `bot-delegation-state` (package S21,
// arch-delegation.md 3.2): a control type with no row, no unread and a
// `control:` marker, queued durably in the inbox transaction and handed to
// BotDelegationService after the commit; `bot-delegation` and
// `bot-delegation-request` are acked and dropped.

import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/bots/bot_delegation_service.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

const _botId = '77f00000-0000-4000-8000-0000000000b0';
const _ownerId = '8a1d0000-0000-4000-8000-000000000001';

class _RequestRecorder implements SpaceControlSender {
  final request = Completer<String>();

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) async {
    if (type == botDelegationRequestType) {
      request.complete(BotDelegationRequest.decode(body)!.requestId);
    }
  }
}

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
    bot = await TestDevice.create(_botId);
    owner = await TestDevice.create(_ownerId);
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
        'to': owner.id,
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
    expect(calls.single.device, _botId);
    expect(calls.single.identity, _botId);
  });

  test(
    'an encrypted clock-skew rejection reaches the owner snapshot',
    () async {
      final sender = _RequestRecorder();
      final service = BotDelegationService(
        database: owner.db,
        directory: () => owner.directory,
        keyManager: owner.keys,
        sender: () => sender,
      );
      addTearDown(service.close);
      queue.handler = service.handleState;
      final root = BotRootOwner(
        ownerId: owner.id,
        keyFp: (await service.ownFingerprint())!,
        verified: true,
      );
      const botTime = 1765270800000;
      final loading = service.load(bot.id);
      final requestId = await sender.request.future;
      await deliver(
        botDelegationStateType,
        BotDelegationState(
          deviceId: bot.id,
          status: BotDelegationStatus.current,
          requestId: requestId,
          mode: BotDelegationMode.legacy,
          version: 0,
          root: root,
          botTime: botTime,
        ).encode(),
      );
      await queue.drain();
      expect((await loading).canSign, isTrue);

      await service.publish(
        bot.id,
        policy: const BotDelegationPolicy(groupMembers: false, publicDm: false),
        grants: const [],
      );
      await deliver(
        botDelegationStateType,
        BotDelegationState(
          deviceId: bot.id,
          status: BotDelegationStatus.rejected,
          mode: BotDelegationMode.legacy,
          version: 0,
          reason: BotDelegationReason.clockSkew,
          root: root,
          botTime: botTime,
        ).encode(),
      );
      await queue.drain();
      final rejected = await service.snapshot(bot.id);
      expect(rejected.status, BotDelegationProgress.rejected);
      expect(rejected.reason, BotDelegationReason.clockSkew);
      expect(rejected.acks[bot.id]?.botTime, botTime);
      expect(await owner.db.select(owner.db.messages).get(), isEmpty);
    },
  );

  test('the owner-side types are acked and dropped', () async {
    await deliver(botDelegationType, '{"v":1}');
    await deliver(botDelegationRequestType, '{"v":1}');
    await queue.drain();
    expect(acks, hasLength(2));
    expect(calls, isEmpty);
    expect(await owner.db.select(owner.db.messages).get(), isEmpty);
  });
}
