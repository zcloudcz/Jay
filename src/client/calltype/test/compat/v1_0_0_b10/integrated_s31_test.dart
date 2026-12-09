// Integrated gate (package S31) through the FROZEN 1.0.0 build 10 app: the
// payloads of the later epics, written by today's codecs and send helpers,
// as an installed build 10 receives them.
//
// - A group message that addresses a bot with a per-message model choice
//   (`run` key, epic E) and a bot's answer inside a thread (`thread` key,
//   epic B) are normal text messages for build 10 and are acked.
// - Capability withdrawal (README "Backward compatibility", downgrade row):
//   control messages of epics A, C and E that a device got queued while it
//   still published the capability (`space-key-request`, `bot-run-state`,
//   `bot-delegation-state`) stay unacked, show nothing and do not block the
//   messages after them; the server's redelivery changes nothing.
// - A thread read state (`read-state` v2) from the user's own new companion
//   is dropped silently by build 10 (it only knows v1).
@Timeout(Duration(minutes: 10))
library;

import 'package:calltype/features/chat/bot_runs.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/messaging/read_state.dart';
import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:flutter_test/flutter_test.dart';

import 'frozen_b10.dart';

const alice = 'a11ce000-0000-4000-8000-000000000001';
const botty = 'b0770000-0000-4000-8000-000000000002';
const bobWeb = 'b0b00000-0000-4000-8000-0000000000e1';
const teamGroup = '6a0f0000-0000-4000-8000-000000000003';
final sentAt = DateTime.utc(2026, 12, 9, 10);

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

void main() {
  late FrozenResult r;
  final step = <String, int>{};

  setUpAll(() async {
    final s = FrozenScenario('integrated epics');
    s.group(teamGroup, members: [alice, 'bob', botty]);
    // Epic E: a member addresses the bot and picks a model for this one
    // message; the run key is what today's ChatController attaches.
    final run = runKeyFor(
      run: const RunRequest(bot: botty, model: 'deep', effort: 'high'),
      conversationId: teamGroup,
      isGroup: true,
      mentions: [botty],
    )!;
    step['run'] = s.inbound(
      from: alice,
      messageId: 'm-run',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-run',
        body: '@Helper review the release notes',
        groupId: teamGroup,
        groupName: 'Release team',
        extra: {
          'mentions': [
            {'id': botty, 'start': 0, 'length': 7},
          ],
          runKey: run,
        },
      ),
    );
    // Epic B: the bot answers inside the thread of that message.
    step['thread'] = s.inbound(
      from: botty,
      messageId: 'm-thread',
      groupId: teamGroup,
      plaintext: envelope(
        id: 'm-thread',
        body: 'Notes reviewed, two typos fixed.',
        groupId: teamGroup,
        groupName: 'Release team',
        extra: {
          threadKey: const ThreadRef(root: 'm-run').toJson(),
          'replyTo': {'id': 'm-run', 'senderId': alice, 'preview': 'review'},
        },
      ),
    );
    // Capability withdrawal: controls queued for bob before a downgrade.
    step['key request'] = s.inbound(
      from: alice,
      messageId: 'm-key-request',
      plaintext: envelope(
        id: 'm-key-request',
        type: spaceKeyRequestType,
        body: const SpaceKeyRequestPayload(
          spaceId: '5aace000-0000-4000-8000-000000000004',
          want: [
            SpaceKeyWant(
              scopeId: '5aace000-0000-4000-8000-000000000004',
              epoch: 2,
            ),
          ],
        ).encode(),
        to: 'bob',
      ),
    );
    step['run state'] = s.inbound(
      from: botty,
      messageId: 'm-run-state',
      plaintext: envelope(
        id: 'm-run-state',
        type: botRunStateType,
        body: BotRunState(
          bot: botty,
          conversation: teamGroup,
          seq: 1,
          at: sentAt.millisecondsSinceEpoch,
          queued: 0,
          you: const BotRunRights(
            chat: true,
            steer: false,
            stop: false,
            model: false,
          ),
          run: BotRunInfo(
            id: 'r8fk2m1q',
            phase: BotRunPhase.running,
            initiator: alice,
            startedAt: sentAt.millisecondsSinceEpoch,
            steer: SteerSupport.queue,
          ),
        ).encode(),
        to: 'bob',
      ),
    );
    step['delegation state'] = s.inbound(
      from: botty,
      messageId: 'm-delegation-state',
      plaintext: envelope(
        id: 'm-delegation-state',
        type: botDelegationStateType,
        body: BotDelegationState(
          deviceId: botty,
          status: BotDelegationStatus.current,
          requestId: 'c0ffee00-0000-4000-8000-000000000005',
          mode: BotDelegationMode.legacy,
          version: 0,
          root: const BotRootOwner(
            ownerId: 'b0b00000-0000-4000-8000-000000000006',
            keyFp: '0123 4567 89ab cdef 0123 4567 89ab cdef',
            verified: false,
          ),
          botTime: sentAt.millisecondsSinceEpoch,
        ).encode(),
        to: 'bob',
      ),
    );
    step['after'] = s.inbound(
      from: alice,
      messageId: 'm-after',
      plaintext: envelope(id: 'm-after', body: 'still flowing', to: 'bob'),
    );
    step['retry'] = s.redeliver(step['run state']!);
    // A thread read state from bob's own new companion.
    step['read state v2'] = s.inbound(
      from: bobWeb,
      senderPrimaryId: 'bob',
      messageId: 'm-read-v2',
      plaintext: envelope(
        id: 'm-read-v2',
        type: readStateType,
        body: ReadStatePayload(
          conversationId: teamGroup,
          readUpTo: sentAt.millisecondsSinceEpoch,
          threadRoot: 'm-run',
        ).encode(),
        to: 'bob',
      ),
    );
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
    r = (await runFrozenB10([s])).single;
  });

  test('a run choice and a bot thread answer are plain text for 1.0.0 and '
      'are acked', () {
    for (final name in ['run', 'thread', 'after', 'group after']) {
      expect(r.step(step[name]!)['acked'], isTrue, reason: name);
      expect(r.step(step[name]!)['error'], isNull, reason: name);
    }
    expect(r.message('m-run')!['body'], '@Helper review the release notes');
    final answer = r.message('m-thread')!;
    expect(answer['senderId'], botty);
    expect(answer['replyToId'], 'm-run', reason: 'shown as a quoted reply');
    expect(answer['conversationId'], teamGroup);
  });

  test('capability withdrawal: queued controls of epics A, C and E stay '
      'unacked, show nothing and do not block later messages', () {
    for (final name in ['key request', 'run state', 'delegation state']) {
      final outcome = r.step(step[name]!);
      expect(outcome['acked'], isFalse, reason: name);
      expect(outcome['error'], contains('Unsupported message type'));
    }
    expect(r.step(step['retry']!)['acked'], isFalse);
    for (final id in ['m-key-request', 'm-run-state', 'm-delegation-state']) {
      expect(r.message(id), isNull, reason: id);
      expect(r.acks, isNot(contains(id)));
    }
    expect(r.message('m-after')!['body'], 'still flowing');
    expect(r.message('m-group-after')!['body'], 'Deployed.');
  });

  test('a thread read state v2 from an own companion is acked and dropped: '
      'no row, the unread count stays', () {
    final outcome = r.step(step['read state v2']!);
    expect(outcome['acked'], isTrue);
    expect(outcome['error'], isNull);
    expect(r.message('m-read-v2'), isNull);
    // Only the dedup marker of a handled control is written.
    expect(
      r.rows('backup_state').map((row) => row['key']),
      contains('control:m-read-v2'),
    );
    // A v1 state with this readUpTo would have cleared the three unread
    // messages of the group; v2 is ignored by build 10.
    expect(r.conversation(teamGroup)!['unreadCount'], 3);
  });
}
