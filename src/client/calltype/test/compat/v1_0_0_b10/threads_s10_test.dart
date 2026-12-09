// Threads through the FROZEN 1.0.0 build 10 app (package S10, AC-B2): a
// root, a thread event and a thread reply written by today's real send path
// are stored by the vendored release receiver as normal text messages and
// acked. The payloads are captured from MessageSender, not built by hand.
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';

import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/threads/thread_outbox.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../features/spaces/space_node.dart';
import '../../helpers/fake_multi_device_server.dart';
import 'frozen_b10.dart';

const ownerId = 'a11ce000-0000-4000-8000-000000000001';
const bobId = 'b0b00000-0000-4000-8000-000000000002';
const groupId = '91aa0000-0000-4000-8000-0000000000aa';

/// (messageId, plaintext) of the root, the start event and the reply, as
/// Bob's device received them.
Future<List<(String, String)>> threadPayloads() async {
  final server = FakeMultiDeviceServer();
  final owner = await SpaceNode.create(server, ownerId);
  final bob = await SpaceNode.create(server, bobId);
  await owner.start();
  await bob.start(withInbox: false);
  server.groups[groupId] = [ownerId, bobId];
  await owner.db
      .into(owner.db.conversations)
      .insert(
        ConversationsCompanion.insert(
          id: groupId,
          type: 'group',
          title: const Value('release'),
        ),
      );
  final received = <Map<String, dynamic>>[];
  final sub = server.inboxes[bobId]!.stream.listen(received.add);
  ChatController chat({String? thread}) => ChatController(
    database: owner.db,
    signalRClient: owner.hub,
    sessionManager: owner.device.sessions,
    inbox: owner.inbox!,
    apiClient: FakeDeviceApi(server),
    conversationId: groupId,
    directory: owner.directory,
    threadRootId: thread,
  );
  final main = chat();
  await main.sendMessage('Who does the release?');
  final root = (await owner.db.select(owner.db.messages).get()).single.id;
  final eventId = await owner.db.transaction(
    () => insertOwnThreadEvent(
      owner.db,
      conversationId: groupId,
      root: root,
      event: ThreadEvent.start,
      title: 'Release 1.1',
      selfIdentityId: ownerId,
      language: 'cs',
    ),
  );
  final sent = await MessageSender(
    database: owner.db,
    signalRClient: owner.hub,
    sessionManager: owner.device.sessions,
    apiClient: FakeDeviceApi(server),
    directory: owner.directory,
  ).send(eventId);
  expect(sent.status, SendStatus.sent);
  final inThread = chat(thread: root);
  await inThread.sendMessage('I take Android');
  await Future<void>.delayed(Duration.zero);
  final result = <(String, String)>[];
  for (final event in received) {
    result.add((
      event['messageId'] as String,
      await bob.device.sessions.decryptMessage(
        ownerId,
        utf8.decode(base64Decode(event['encryptedBody'] as String)),
      ),
    ));
  }
  main.dispose();
  inThread.dispose();
  await sub.cancel();
  await owner.close();
  await bob.close();
  await server.close();
  await owner.device.close();
  await bob.device.close();
  return result;
}

void main() {
  late FrozenResult result;
  late List<(String, String)> payloads;

  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    payloads = await threadPayloads();
    expect(payloads, hasLength(3));
    final s = FrozenScenario('thread payloads');
    s.group(groupId, members: [ownerId, 'bob']);
    for (final (id, plaintext) in payloads) {
      s.inbound(
        from: ownerId,
        messageId: id,
        groupId: groupId,
        plaintext: plaintext,
      );
    }
    result = (await runFrozenB10([s])).single;
  });

  test('the payloads carry the thread key (sanity of the capture)', () {
    final event = jsonDecode(payloads[1].$2) as Map<String, dynamic>;
    final reply = jsonDecode(payloads[2].$2) as Map<String, dynamic>;
    expect(event['type'], 'text');
    expect(event['body'], 'Vlákno: Release 1.1');
    expect((event['thread'] as Map)['event'], 'start');
    expect(reply['thread'], {'v': 1, 'root': payloads[0].$1});
    expect(
      (reply['replyTo'] as Map)['id'],
      payloads[0].$1,
      reason: 'old apps show the reply with a quote of the root',
    );
  });

  test('AC-B2: 1.0.0 stores a thread event and a thread reply as normal '
      'text messages and acks them', () {
    for (var i = 0; i < 3; i++) {
      expect(result.step(i)['error'], isNull, reason: 'step $i');
    }
    expect(result.acks, [for (final (id, _) in payloads) id]);
    expect(result.message(payloads[1].$1)!['body'], 'Vlákno: Release 1.1');
    expect(result.message(payloads[1].$1)!['type'], 'text');
    final reply = result.message(payloads[2].$1)!;
    expect(reply['body'], 'I take Android');
    expect(reply['replyToId'], payloads[0].$1);
    expect(result.conversation(groupId)!['unreadCount'], 3);
  });
}
