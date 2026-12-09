// Spaces through the FROZEN 1.0.0 build 10 app (package S09, README.md
// "Backward compatibility", AC-A8): a channel message written by today's
// sender in a space channel, and today's backup file with the spaces
// sections, read by the vendored release code (see README.md next to this
// file). The payload is captured from the real send path, not built by hand.
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../features/spaces/space_node.dart';
import '../../helpers/fake_multi_device_server.dart';
import 'frozen_b10.dart';

const ownerId = 'a11ce000-0000-4000-8000-000000000001';
const bobId = 'b0b00000-0000-4000-8000-000000000002';

/// What today's app sends into a space channel: owner creates a space, Bob
/// joins by link, the owner writes in the default channel. Returns the
/// channel id, the message id and the decrypted plaintext Bob's device got.
Future<(String, String, String)> channelPayload() async {
  final server = FakeMultiDeviceServer();
  final owner = await SpaceNode.create(server, ownerId);
  final bob = await SpaceNode.create(server, bobId);
  await owner.start();
  await bob.start(withInbox: false);
  final spaceId = await owner.spaces.createSpace(
    name: 'Release',
    defaultChannelName: 'general',
  );
  await bob.spaces.joinByLink(await owner.spaces.createInvite(spaceId));
  final channelId = (await owner.spaces.loadDetail(
    spaceId,
  ))!.channels.single.groupId;
  final delivered = server.inboxes[bobId]!.stream.first;
  final chat = owner.chat(channelId);
  await chat.sendMessage('ship it?');
  final event = await delivered;
  final plaintext = await bob.device.sessions.decryptMessage(
    ownerId,
    utf8.decode(base64Decode(event['encryptedBody'] as String)),
  );
  chat.dispose();
  await owner.close();
  await bob.close();
  await server.close();
  await owner.device.close();
  await bob.device.close();
  return (channelId, event['messageId'] as String, plaintext);
}

/// Today's backup of a device in a space: a channel with a message, the
/// space row, its current key and an invite secret.
Future<Map<String, Object?>> spaceBackup() async {
  final server = FakeMultiDeviceServer();
  final owner = await SpaceNode.create(server, ownerId);
  await owner.start();
  final spaceId = await owner.spaces.createSpace(
    name: 'Backup space',
    defaultChannelName: 'general',
  );
  await owner.spaces.createInvite(spaceId);
  final db = owner.db;
  final channel = (await (db.select(
    db.conversations,
  )..where((c) => c.spaceId.equals(spaceId))).get()).single;
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: 'bk-1',
          conversationId: channel.id,
          senderId: ownerId,
          body: const Value('from the channel'),
          createdAt: DateTime.utc(2026, 12, 9, 10),
        ),
      );
  final backup = await buildBackupData(db);
  await owner.close();
  await server.close();
  await owner.device.close();
  return backup;
}

void main() {
  late FrozenResult message;
  late FrozenResult backup;
  late String channelId;
  late String messageId;
  late String backupChannel;

  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final (channel, id, plaintext) = await channelPayload();
    channelId = channel;
    messageId = id;
    final s = FrozenScenario('channel message');
    s.group(channelId, members: [ownerId, 'bob']);
    s.inbound(
      from: ownerId,
      messageId: messageId,
      groupId: channelId,
      plaintext: plaintext,
    );
    final data = await spaceBackup();
    backupChannel = [
      for (final c in data['conversations'] as List)
        if ((c as Map)['spaceId'] != null) c['id'] as String,
    ].single;
    expect(data['spaces'], isNotEmpty);
    expect(data['spaceKeys'], isNotEmpty);
    expect(data['spaceInvites'], isNotEmpty);
    final b = FrozenScenario('space backup');
    b.importBackup(jsonDecode(jsonEncode(data)));
    final results = await runFrozenB10([s, b]);
    message = results[0];
    backup = results[1];
  });

  test('a channel message is a normal group message for 1.0.0 (AC-A8)', () {
    expect(message.step(0)['error'], isNull);
    expect(message.acks, [messageId]);
    final row = message.message(messageId)!;
    expect(row['body'], 'ship it?');
    expect(row['conversationId'], channelId);
    expect(row['senderId'], ownerId);
    final conv = message.conversation(channelId)!;
    expect(conv['type'], 'group');
    expect(conv['title'], 'general', reason: 'groupName = channel name');
    expect(conv['unreadCount'], 1);
  });

  test('the frozen importer restores a backup with the spaces sections: the '
      'channel is a group with its history', () {
    expect(backup.step(0)['error'], isNull);
    final conv = backup.conversation(backupChannel)!;
    expect(conv['type'], 'group');
    expect(conv['title'], 'general');
    expect(backup.message('bk-1')!['body'], 'from the channel');
  });
}
