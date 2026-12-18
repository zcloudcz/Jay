// The inbox side of `space-key` / `space-key-request` (package S09,
// arch-spaces-channels.md 5.4): control types with no row, no unread and a
// `control:` marker; queued durably in the inbox transaction and handed to
// SpaceService after the commit by SpaceControlQueue.

import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/spaces/space_control_queue.dart';
import 'package:calltype_core/messaging/identity_key.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';

typedef _Call = ({String type, String body, String device, String identity});

void main() {
  late TestDevice alice;
  late TestDevice bob;
  late StreamController<Map<String, dynamic>> transport;
  late MessageInboxService inbox;
  late SpaceControlQueue queue;
  late List<String> acks;
  late List<Object> errors;
  late List<_Call> calls;
  Object? failWith;
  var nextId = 0;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    alice = await TestDevice.create('alice');
    bob = await TestDevice.create('bob');
    transport = StreamController<Map<String, dynamic>>();
    acks = [];
    errors = [];
    calls = [];
    failWith = null;
    queue = SpaceControlQueue(
      database: bob.db,
      seal: (
        seal: bob.keys.sealIdentityKeyInTransit,
        open: bob.keys.openIdentityKeyInTransit,
      ),
      handler:
          ({
            required String type,
            required String body,
            required String senderDeviceId,
            required String senderIdentityId,
          }) async {
            final error = failWith;
            if (error != null) throw error;
            calls.add((
              type: type,
              body: body,
              device: senderDeviceId,
              identity: senderIdentityId,
            ));
          },
    );
    inbox = MessageInboxService(
      database: bob.db,
      sessionManager: bob.sessions,
      directory: () => bob.directory,
      incomingMessages: transport.stream,
      acknowledge: (sender, id) async => acks.add(id),
      spaceControls: queue,
    );
    inbox.errors.listen(errors.add);
    inbox.start();
    await alice.sessions.initiateSession(bob.id, await bob.keyBundle());
  });

  tearDown(() async {
    await inbox.dispose();
    await transport.close();
    await alice.close();
    await bob.close();
  });

  Future<String> deliver(
    String type,
    String body, {
    String? groupId,
    String? id,
  }) async {
    final messageId = id ?? 'k-${nextId++}';
    final envelope = await alice.sessions.encryptMessage(
      bob.id,
      jsonEncode({
        'v': 1,
        'id': messageId,
        'type': type,
        'body': body,
        'groupId': groupId,
        'to': 'bob',
        'createdAt': '2026-12-09T10:00:00Z',
      }),
    );
    transport.add({
      'messageId': messageId,
      'senderId': alice.id,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
      'groupId': groupId,
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(bob.db).run(() async {});
    return messageId;
  }

  Future<List<String>> queued() async => [
    for (final r in await (bob.db.select(
      bob.db.backupState,
    )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get())
      r.key,
  ];

  const keyBody = '{"v":1,"spaceId":"x","keys":[]}';

  test(
    'a key message is acked, leaves no row, no conversation and no '
    'unread, and reaches the handler with the authenticated sender',
    () async {
      final id = await deliver(spaceKeyType, keyBody);
      await queue.drain();
      expect(errors, isEmpty);
      expect(acks, [id]);
      expect(await bob.db.select(bob.db.messages).get(), isEmpty);
      expect(await bob.db.select(bob.db.conversations).get(), isEmpty);
      expect(calls.single.type, spaceKeyType);
      expect(calls.single.body, keyBody);
      expect(calls.single.device, 'alice');
      expect(calls.single.identity, 'alice');
      expect(await queued(), isEmpty, reason: 'handled rows are deleted');

      // A redelivery (lost ack) is acked again and not handled twice.
      final again = await deliver(spaceKeyType, keyBody, id: id);
      await queue.drain();
      expect(again, id);
      expect(acks, [id, id]);
      expect(calls, hasLength(1));
    },
  );

  // Review 1 of 1.6.0: the identity signing seed must not wait in SQLite
  // in clear text.
  group('identity-key waits sealed', () {
    const seed = 'c2VlZC1zZWVkLXNlZWQtc2VlZC1zZWVkLXNlZWQtc2VlZA==';
    const idBody = '{"v":1,"identityId":"alice","seed":"$seed"}';

    Future<List<String>> rows() async => [
      for (final r in await (bob.db.select(
        bob.db.backupState,
      )..where((s) => s.key.like('$spaceControlKeyPrefix%'))).get())
        r.value,
    ];

    test('the row never holds the body; the handler gets it', () async {
      failWith = StateError('identity_not_pinned');
      await deliver(identityKeyType, idBody);
      await queue.drain();
      final row = (await rows()).single;
      expect(row, isNot(contains(seed)));
      expect(row, isNot(contains('identityId')));
      expect(calls, isEmpty);

      failWith = null;
      await queue.drain();
      expect(calls.single.type, identityKeyType);
      expect(calls.single.body, idBody);
      expect(await rows(), isEmpty);
    });

    test('an unlink (the copy is cleared) makes a waiting row unreadable: '
        'it is dropped and never handled, also after a new key was '
        'sealed', () async {
      failWith = StateError('identity_not_pinned');
      await deliver(identityKeyType, idBody);
      await queue.drain();
      expect(await rows(), hasLength(1));

      await bob.keys.clearSyncedIdentitySigningSeed();
      // A later message creates a new transit key; the old row stays shut.
      await bob.keys.sealIdentityKeyInTransit('other');
      failWith = null;
      await queue.drain();
      expect(calls, isEmpty);
      expect(await rows(), isEmpty);
    });

    test('a clear-text row of an older build and a queue without a seal: '
        'nothing is handled, nothing is stored', () async {
      await bob.db
          .into(bob.db.backupState)
          .insert(
            BackupStateCompanion.insert(
              key: '${spaceControlKeyPrefix}old',
              value: jsonEncode({
                'type': identityKeyType,
                'body': idBody,
                'device': 'alice',
                'identity': 'alice',
              }),
            ),
          );
      await queue.drain();
      expect(calls, isEmpty);
      expect(await rows(), isEmpty);

      await SpaceControlQueue(database: bob.db).enqueue(
        messageId: 'm',
        type: identityKeyType,
        body: idBody,
        senderDeviceId: 'alice',
        senderIdentityId: 'alice',
      );
      expect(await rows(), isEmpty);
    });
  });

  test('a key request goes the same way', () async {
    await deliver(spaceKeyRequestType, '{"v":1}');
    await queue.drain();
    expect(calls.single.type, spaceKeyRequestType);
  });

  test('a key message inside a group fan-out is acked and dropped: key '
      'messages are single-device sends only (5.4)', () async {
    final id = await deliver(spaceKeyType, keyBody, groupId: 'g-1');
    await queue.drain();
    expect(acks, [id]);
    expect(calls, isEmpty);
    expect(await queued(), isEmpty);
    expect(await bob.db.select(bob.db.messages).get(), isEmpty);
  });

  test(
    'offline: the row stays queued until a later drain, then goes',
    () async {
      failWith = const SpaceApiException(0, 'offline');
      final id = await deliver(spaceKeyType, keyBody);
      await queue.drain();
      expect(acks, [id], reason: 'acked: the queue is durable locally');
      expect(await queued(), ['$spaceControlKeyPrefix$id']);
      failWith = null;
      await queue.drain();
      expect(calls, hasLength(1));
      expect(await queued(), isEmpty);
    },
  );

  test(
    'a final refusal (4xx) drops the row instead of retrying forever',
    () async {
      failWith = const SpaceApiException(403, 'not_allowed');
      await deliver(spaceKeyType, keyBody);
      await queue.drain();
      expect(await queued(), isEmpty);
    },
  );

  test('no handler yet (device not open): rows wait', () async {
    queue.handler = null;
    final id = await deliver(spaceKeyType, keyBody);
    await queue.drain();
    expect(await queued(), ['$spaceControlKeyPrefix$id']);
  });

  test('an inbox without a queue (spaces off) acks and drops', () async {
    final plain = await TestDevice.create('carol');
    final stream = StreamController<Map<String, dynamic>>();
    final plainAcks = <String>[];
    final plainInbox = MessageInboxService(
      database: plain.db,
      sessionManager: plain.sessions,
      directory: () => plain.directory,
      incomingMessages: stream.stream,
      acknowledge: (sender, id) async => plainAcks.add(id),
    )..start();
    await alice.sessions.initiateSession(plain.id, await plain.keyBundle());
    final envelope = await alice.sessions.encryptMessage(
      plain.id,
      jsonEncode({
        'v': 1,
        'id': 'k-plain',
        'type': spaceKeyType,
        'body': keyBody,
        'groupId': null,
      }),
    );
    stream.add({
      'messageId': 'k-plain',
      'senderId': alice.id,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
      'groupId': null,
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(plain.db).run(() async {});
    expect(plainAcks, ['k-plain']);
    expect(await plain.db.select(plain.db.messages).get(), isEmpty);
    await plainInbox.dispose();
    await stream.close();
    await plain.close();
  });
}
