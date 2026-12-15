import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/mention_store.dart';
import 'package:calltype/features/chat/mentions.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/messaging/mentions.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';

/// Mentions by name end to end (spec 2026-12-15-mentions-and-channel-members
/// sections 1 to 3): real databases, ratchets, inboxes and chat controllers;
/// only the hub is the in-memory fake server. Anna has a phone (primary)
/// and a linked web device; Bob is a member of the same group. Anna calls
/// Bob "Bobik" on her phone only.
const aPhoneId = 'a0000000-0000-4000-8000-000000000001';
const aWebId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';
const botId = 'c0000000-0000-4000-8000-000000000001';

const _profiles = [
  GroupMemberInfo(
    deviceId: aPhoneId,
    userHandle: 'CT-ANNA-0001',
    displayName: 'Anna',
  ),
  GroupMemberInfo(
    deviceId: bobId,
    userHandle: 'CT-BOB0-0001',
    displayName: 'Robert',
  ),
  GroupMemberInfo(
    deviceId: botId,
    userHandle: 'CT-B0T0-0001',
    displayName: 'Hermes',
    isBot: true,
  ),
];

/// `GET /groups/{id}` answers "not business"; the member list carries the
/// public profiles like the real endpoint.
class _Api extends FakeDeviceApi {
  _Api(super.server);

  @override
  Dio get transport {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) => handler.resolve(
          Response(requestOptions: options, data: <String, dynamic>{}),
        ),
      ),
    );
    return dio;
  }

  @override
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async => [
    for (final id in server.groupMembers(groupId))
      _profiles.firstWhere((p) => p.deviceId == id),
  ];
}

class _Node {
  _Node(this.device, this.server) : hub = FakeHubClient(server, device.id) {
    directory = server.directoryFor(device);
    inbox = MessageInboxService(
      database: device.db,
      sessionManager: device.sessions,
      incomingMessages: server.inboxes[device.id]!.stream,
      directory: () => directory,
      apiClient: _Api(server),
      acknowledge: hub.acknowledgeMessage,
    )..start();
  }

  final TestDevice device;
  final FakeMultiDeviceServer server;
  final FakeHubClient hub;
  late final DeviceDirectory directory;
  late final MessageInboxService inbox;

  AppDatabase get db => device.db;

  ChatController chat(String conversationId) => ChatController(
    database: device.db,
    signalRClient: hub,
    sessionManager: device.sessions,
    inbox: inbox,
    apiClient: _Api(server),
    conversationId: conversationId,
    directory: directory,
  );

  Future<List<Contact>> contacts() => db.select(db.contacts).get();

  Future<Message> message(String id) =>
      (db.select(db.messages)..where((m) => m.id.equals(id))).getSingle();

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

  Future<void> settle() async {
    for (var round = 0; round < 3; round++) {
      await Future<void>.delayed(Duration.zero);
      for (final node in [aPhone, aWeb, bob]) {
        await node.settle();
      }
    }
  }

  /// A chat with its member list loaded and its drift watchers delivered.
  Future<ChatController> open(_Node node) async {
    final controller = node.chat('g');
    addTearDown(controller.dispose);
    for (var i = 0; i < 50 && controller.groupMembers.isEmpty; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    await Future<void>.delayed(Duration.zero);
    return controller;
  }

  Future<List<MentionView>> views(_Node node, String messageId) async {
    final controller = await open(node);
    return controller.mentionViewsOf(
      await node.message(messageId),
      contacts: await node.contacts(),
    );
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
    await server.link(aPhone.device, [aWeb.device], version: 1);
    await aPhone.directory.refresh(aPhoneId, ensurePinned: (_) async {});
    await aWeb.directory.refresh(
      aPhoneId,
      ensurePinned: server.pinFor(aWeb.device),
    );
    server.groups['g'] = [aPhoneId, bobId];
    for (final node in [aPhone, aWeb, bob]) {
      await node.db
          .into(node.db.conversations)
          .insert(ConversationsCompanion.insert(id: 'g', type: 'group'));
    }
    // Only Anna's phone knows Bob as "Bobik".
    await aPhone.db
        .into(aPhone.db.contacts)
        .insert(
          ContactsCompanion.insert(
            deviceId: bobId,
            userHandle: 'CT-BOB0-0001',
            displayName: const Value('Bobik'),
            identityKey: Uint8List(0),
            addedAt: DateTime(2026),
          ),
        );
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

  /// Anna picks Bob from the suggestions and sends; returns the message id.
  Future<String> sendPicked(
    ChatController atPhone,
    String Function(String token) text,
  ) async {
    final candidate = buildMentionCandidates(
      members: atPhone.groupMembers,
      contacts: await aPhone.contacts(),
      myIdentityId: aPhoneId,
    ).single;
    expect(
      candidate.token,
      'Bobik',
      reason: 'the user\'s own name is inserted',
    );
    expect(candidate.profileName, 'Robert');
    expect(candidate.detail, 'CT-BOB0-0001');
    final body = text(candidate.token);
    await atPhone.sendMessage(body, mentions: [candidate.id!.toUpperCase()]);
    await settle();
    return (await aPhone.db.select(aPhone.db.messages).get())
        .firstWhere((m) => m.body == body)
        .id;
  }

  test('a picked nickname goes out as typed with the id and the token; every '
      'viewer sees a chip with its own name', () async {
    final atPhone = await open(aPhone);
    final id = await sendPicked(atPhone, (t) => 'Ahoj @$t, mrkni na to');

    // The wire text is what Anna typed (old clients show exactly this).
    for (final node in [aPhone, aWeb, bob]) {
      expect((await node.message(id)).body, 'Ahoj @Bobik, mrkni na to');
      final stored = await readMentions(node.db, 'g', id);
      expect(stored!.ids, [bobId]);
      expect(stored.tokens, [const MentionToken(id: bobId, token: 'Bobik')]);
    }

    final atAnna = (await views(aPhone, id)).single;
    expect((atAnna.start, atAnna.end), (5, 11));
    expect(atAnna.label, 'Bobik');
    expect(atAnna.isSelf, isFalse);
    // Anna's web has no contact for Bob: his profile name.
    expect((await views(aWeb, id)).single.label, 'Robert');
    // Bob reads his own profile name, marked as himself.
    final atBob = (await views(bob, id)).single;
    expect(atBob.label, 'Robert');
    expect(atBob.isSelf, isTrue);
    expect(atBob.id, bobId);

    // has:mention finds it although the text holds no name of Bob's.
    final directory = await SearchDirectory.load(bob.db, selfIdentityId: bobId);
    expect(directory.mentionedMessageIds, {id});
    expect(
      (await SearchDirectory.load(
        aWeb.db,
        selfIdentityId: aPhoneId,
      )).mentionedMessageIds,
      isEmpty,
    );
  });

  test(
    'a typed profile name or handle of a mentioned member is a token too',
    () async {
      final atBob = await open(bob);
      await atBob.sendMessage(
        '@anna and @CT-ANNA-0001 again',
        mentions: [aPhoneId],
      );
      await settle();
      final id = (await bob.db.select(bob.db.messages).get()).single.id;
      final stored = await readMentions(aPhone.db, 'g', id);
      expect(stored!.tokens, [
        const MentionToken(id: aPhoneId, token: 'anna'),
        const MentionToken(id: aPhoneId, token: 'CT-ANNA-0001'),
      ]);
      final chips = await views(aPhone, id);
      expect(chips.map((v) => v.label), ['Anna', 'Anna']);
      expect(chips.every((v) => v.isSelf), isTrue);
    },
  );

  test('a message without mentions stores nothing and draws no chip', () async {
    final atPhone = await open(aPhone);
    await atPhone.sendMessage('plain @Bobik text');
    await settle();
    final id = (await aPhone.db.select(aPhone.db.messages).get()).single.id;
    for (final node in [aPhone, aWeb, bob]) {
      expect(await readMentions(node.db, 'g', id), isNull);
      expect(await views(node, id), isEmpty);
    }
  });

  test('an edit replaces the mentions; a deleted message keeps none', () async {
    final atPhone = await open(aPhone);
    final id = await sendPicked(atPhone, (t) => 'ping @$t');

    expect(await atPhone.editMessage(id, 'second try: @Bobik ping'), isTrue);
    await settle();
    for (final node in [aPhone, aWeb, bob]) {
      final chip = (await views(node, id)).single;
      expect((chip.start, chip.end), (12, 18));
    }

    // The name is gone from the text: nobody is mentioned any more.
    expect(await atPhone.editMessage(id, 'never mind'), isTrue);
    await settle();
    for (final node in [aPhone, aWeb, bob]) {
      expect(await readMentions(node.db, 'g', id), isNull);
    }

    final second = await sendPicked(atPhone, (t) => 'again @$t');
    expect(await atPhone.deleteForEveryone(second), isTrue);
    await settle();
    for (final node in [aPhone, aWeb, bob]) {
      expect(await readMentions(node.db, 'g', second), isNull);
    }
  });

  test('delete for me removes the stored mentions of that message', () async {
    final atPhone = await open(aPhone);
    final id = await sendPicked(atPhone, (t) => 'ping @$t');
    final atBob = await open(bob);
    await atBob.deleteForMe(id);
    expect(await readMentions(bob.db, 'g', id), isNull);
    expect(await readMentions(aPhone.db, 'g', id), isNotNull);
  });

  test(
    'backup and restore keep the mentions; a bad entry is skipped',
    () async {
      final atPhone = await open(aPhone);
      final id = await sendPicked(atPhone, (t) => 'ping @$t');
      final data = await buildBackupData(bob.db);
      final section = data[mentionsBackupKey] as List;
      expect(section.single, {
        'conversationId': 'g',
        'messageId': id,
        'm': [bobId],
        't': [
          {'id': bobId, 'token': 'Bobik'},
        ],
      });

      final restored = AppDatabase(NativeDatabase.memory());
      addTearDown(restored.close);
      await importBackup(restored, {
        ...data,
        mentionsBackupKey: [
          ...section,
          'garbage',
          {'conversationId': 'g', 'messageId': 'x', 'm': 'nope'},
          // Not a conversation of this archive.
          {
            'conversationId': 'other',
            'messageId': 'y',
            'm': [bobId],
          },
        ],
      });
      expect((await allMentions(restored)).map((r) => r.messageId), [id]);
      expect(
        (await readMentions(restored, 'g', id))!.tokens.single.token,
        'Bobik',
      );
    },
  );
}
