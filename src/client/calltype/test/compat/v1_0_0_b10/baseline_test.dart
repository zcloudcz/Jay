// Baseline of the compatibility harness (package S03): today's payloads and
// today's backup file, read by the FROZEN receiver of the release 1.0.0
// build 10 (Play production 1.0.0 (10)). Later packages add their own
// scenarios next to this file; they never replace it with fixtures only the
// new parser reads.
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/groups/group_topic_store.dart';
import 'package:calltype_core/messaging/group_topic.dart';
import 'package:calltype_core/messaging/pin.dart';
import 'package:calltype_core/messaging/poll.dart';
import 'package:calltype_core/messaging/reaction.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';
import 'frozen_b10.dart';

const alice = 'a11ce000-0000-4000-8000-000000000001';
const botty = 'b0770000-0000-4000-8000-000000000002';
const teamGroup = '6a0f0000-0000-4000-8000-000000000003';
final sentAt = DateTime.utc(2026, 12, 9, 10);

/// The envelope today's MessageSender encrypts (message_sender.dart, the
/// `payload` map), with the keys a type does not use left out.
Map<String, Object?> envelope({
  required String id,
  required String body,
  String type = 'text',
  String? groupId,
  String? groupName,
  String? to,
  Map<String, Object?> extra = const {},
}) => {
  'v': 1,
  'id': id,
  'body': body,
  'type': type,
  'groupId': groupId,
  'groupName': groupName,
  'createdAt': sentAt.toIso8601String(),
  'to': ?to,
  ...extra,
};

/// A `space-key` body exactly as the new sender writes it: the protocol
/// vector re-encoded by today's [SpaceKeyPayload].
String spaceKeyBody() {
  final vectors =
      jsonDecode(
            File(
              '../calltype_protocol/test/vectors/space_v1.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  final messages = vectors['messages'] as Map<String, dynamic>;
  return SpaceKeyPayload.decode(messages[spaceKeyType])!.encode();
}

/// Today's backup file (buildBackupData) of a device that knows a person, a
/// bot, a group with the bot in it, a topic, messages and a reaction.
Future<Map<String, Object?>> todaysBackup() async {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final device = await TestDevice.create('carol');
  final db = device.db;
  final added = DateTime.utc(2026, 11, 1);
  await db
      .into(db.contacts)
      .insert(
        ContactsCompanion.insert(
          deviceId: alice,
          userHandle: 'CT-ALIC-E001',
          displayName: const Value('Alice'),
          identityKey: Uint8List.fromList(List.filled(32, 1)),
          addedAt: added,
        ),
      );
  await db
      .into(db.contacts)
      .insert(
        ContactsCompanion.insert(
          deviceId: botty,
          userHandle: 'CT-B0TT-Y002',
          displayName: const Value('Helper bot'),
          identityKey: Uint8List.fromList(List.filled(32, 2)),
          addedAt: added,
          isBot: const Value(true),
        ),
      );
  await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          id: alice,
          type: 'direct',
          lastMessageAt: Value(sentAt),
        ),
      );
  await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          id: teamGroup,
          type: 'group',
          title: const Value('Release team'),
          lastMessageAt: Value(sentAt),
          unreadCount: const Value(1),
        ),
      );
  Future<void> message(String id, String conv, String sender, String body) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: id,
          conversationId: conv,
          senderId: sender,
          body: Value(body),
          createdAt: sentAt,
        ),
      );
  await message('b-1', alice, alice, 'hi carol');
  await message('b-2', teamGroup, alice, 'ship it?');
  await message('b-3', teamGroup, botty, 'Build is green.');
  await db
      .into(db.messageReactions)
      .insert(
        MessageReactionsCompanion.insert(
          messageId: 'b-3',
          reactorId: alice,
          conversationId: teamGroup,
          emoji: '👍',
          reactedAt: sentAt.millisecondsSinceEpoch,
        ),
      );
  await writeGroupTopicIfNewer(
    db,
    teamGroup,
    const StoredGroupTopic(topic: 'Ship 1.1', version: 5, setBy: alice),
  );
  final backup = await buildBackupData(db);
  await device.close();
  return backup;
}

void main() {
  late FrozenResult payloads;
  late FrozenResult backup;
  late Map<String, int> step;

  setUpAll(() async {
    step = {};
    final s = FrozenScenario('todays payloads');
    s.group(
      teamGroup,
      members: [alice, 'bob', botty],
      details: {
        'groupId': teamGroup,
        'topic': {'version': 5, 'updatedBy': alice},
      },
    );
    step['text'] = s.inbound(
      from: alice,
      messageId: 'm-text',
      plaintext: envelope(id: 'm-text', body: 'hello bob', to: 'bob'),
    );
    step['group'] = s.inbound(
      from: alice,
      messageId: 'm-group',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-group',
        body: 'ship it?',
        groupId: teamGroup,
        groupName: 'Release team',
      ),
    );
    step['bot reply'] = s.inbound(
      from: botty,
      messageId: 'm-bot',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-bot',
        body: 'Build is green.',
        groupId: teamGroup,
        groupName: 'Release team',
        extra: {
          'replyTo': {'id': 'm-group', 'senderId': alice, 'preview': 'ship'},
        },
      ),
    );
    step['reaction'] = s.inbound(
      from: alice,
      messageId: 'm-react',
      plaintext: envelope(
        id: 'm-react',
        type: reactionType,
        body: const ReactionPayload(targetId: 'm-text', emoji: '👍').encode(),
        to: 'bob',
      ),
    );
    step['pin'] = s.inbound(
      from: alice,
      messageId: 'm-pin',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-pin',
        type: pinType,
        body: const PinPayload(targetId: 'm-bot', pinned: true).encode(),
        groupId: teamGroup,
        groupName: 'Release team',
      ),
    );
    final poll = PollPayload.create(
      question: 'Release today?',
      options: ['Yes', 'No'],
    );
    step['poll'] = s.inbound(
      from: alice,
      messageId: 'm-poll',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-poll',
        body: poll.fallbackText('Update the app to vote'),
        groupId: teamGroup,
        groupName: 'Release team',
        extra: {pollKey: poll.toJson()},
      ),
    );
    step['topic'] = s.inbound(
      from: alice,
      messageId: 'm-topic',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-topic',
        type: groupTopicType,
        body: const GroupTopicPayload(topic: 'Ship 1.1', version: 5).encode(),
        groupId: teamGroup,
        groupName: 'Release team',
      ),
    );
    // A control type build 10 does not know (a space key, sent only to
    // devices that publish the capability, but queued for this one after a
    // downgrade, README "Backward compatibility").
    step['unknown'] = s.inbound(
      from: alice,
      messageId: 'm-space-key',
      plaintext: envelope(
        id: 'm-space-key',
        type: spaceKeyType,
        body: spaceKeyBody(),
        to: 'bob',
      ),
    );
    step['after'] = s.inbound(
      from: alice,
      messageId: 'm-after',
      plaintext: envelope(id: 'm-after', body: 'still flowing', to: 'bob'),
    );
    // The server retries the unknown one on reconnect.
    step['retry'] = s.redeliver(step['unknown']!);
    step['group after'] = s.inbound(
      from: botty,
      messageId: 'm-group-after',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-group-after',
        body: 'Deployed.',
        groupId: teamGroup,
        groupName: 'Release team',
      ),
    );

    final b = FrozenScenario('todays backup');
    step['import'] = b.importBackup(await todaysBackup());

    final results = await runFrozenB10([s, b]);
    payloads = results[0];
    backup = results[1];
  });

  group('frozen receiver, today\'s payloads', () {
    test('every known payload is stored or applied and acked', () {
      for (final name in [
        'text',
        'group',
        'bot reply',
        'reaction',
        'pin',
        'poll',
        'topic',
        'after',
        'group after',
      ]) {
        final outcome = payloads.step(step[name]!);
        expect(outcome['acked'], isTrue, reason: name);
        expect(outcome['error'], isNull, reason: name);
      }
      expect(payloads.message('m-text')!['body'], 'hello bob');
      expect(payloads.message('m-text')!['conversationId'], alice);
      expect(payloads.message('m-group')!['conversationId'], teamGroup);
      expect(payloads.conversation(teamGroup)!['title'], 'Release team');
      expect(payloads.conversation(teamGroup)!['type'], 'group');
      final bot = payloads.message('m-bot')!;
      expect(bot['senderId'], botty);
      expect(bot['replyToId'], 'm-group');
      expect(payloads.message('m-poll')!['type'], 'poll');
      expect(payloads.rows('message_reactions').single['messageId'], 'm-text');
      expect(payloads.rows('message_pins').single['messageId'], 'm-bot');
      final topic = payloads
          .rows('backup_state')
          .where((r) => r['key'] == 'group-topic:$teamGroup')
          .single;
      expect(jsonDecode(topic['value'] as String)['topic'], 'Ship 1.1');
      // Control messages never become rows.
      for (final id in ['m-react', 'm-pin', 'm-topic']) {
        expect(payloads.message(id), isNull, reason: id);
      }
    });

    test('an unknown control type stays queued, shows nothing and does not '
        'block the messages after it', () {
      final unknown = payloads.step(step['unknown']!);
      expect(unknown['acked'], isFalse);
      expect(unknown['error'], contains('Unsupported message type'));
      final retry = payloads.step(step['retry']!);
      expect(retry['acked'], isFalse);
      expect(payloads.acks, isNot(contains('m-space-key')));
      expect(payloads.message('m-space-key'), isNull);
      expect(
        payloads.rows('backup_state').map((r) => r['key']),
        isNot(contains('control:m-space-key')),
      );
      // The ratchet step of the refused message was rolled back with its
      // transaction; the next messages of the same session still decrypt.
      expect(payloads.message('m-after')!['body'], 'still flowing');
      expect(payloads.message('m-group-after')!['body'], 'Deployed.');
      expect(payloads.conversation(alice)!['unreadCount'], 2);
    });
  });

  group('frozen importer, today\'s backup file', () {
    test('restores contacts with isBot, the group, its topic and messages', () {
      expect(backup.step(step['import']!)['error'], isNull);
      final bot = backup.contacts.where((c) => c['deviceId'] == botty).single;
      expect(bot['isBot'], isTrue);
      expect(bot['displayName'], 'Helper bot');
      expect(
        backup.contacts.where((c) => c['deviceId'] == alice).single['isBot'],
        isFalse,
      );
      expect(backup.conversation(teamGroup)!['title'], 'Release team');
      expect(backup.message('b-3')!['senderId'], botty);
      expect(backup.messages.map((m) => m['id']), containsAll(['b-1', 'b-2']));
      expect(backup.rows('message_reactions').single['messageId'], 'b-3');
      final topic = backup
          .rows('backup_state')
          .where((r) => r['key'] == 'group-topic:$teamGroup')
          .single;
      expect(jsonDecode(topic['value'] as String)['topic'], 'Ship 1.1');
    });
  });
}
