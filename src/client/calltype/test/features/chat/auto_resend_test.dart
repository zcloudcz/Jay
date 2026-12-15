import 'dart:async';
import 'dart:ui' show Locale;

import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/chat/resend_service.dart';
import 'package:calltype/features/media/media_service.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype/l10n/app_localizations.dart';
import 'package:calltype/features/media/media_store_memory.dart';
import 'package:calltype_core/crypto/device_list.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/test_device.dart';
import '../media/media_fakes.dart';

/// Automatic resend of failed messages end to end (spec
/// 2026-11-09-auto-resend-read-sync, part 1): real databases, ratchets,
/// inboxes, chat controllers and the app-wide ResendService; only the hub
/// is the in-memory fake server and the clock is fake. A has a phone
/// (primary) and a linked web device; B is a contact.
const aPhoneId = 'a0000000-0000-4000-8000-000000000001';
const aWebId = 'a0000000-0000-4000-8000-000000000002';
const bobId = 'b0000000-0000-4000-8000-000000000001';

/// The tests drive ResendService.runDue with a fake clock; no real timer
/// may run a pass in between.
Timer _noTimer(Duration wait, void Function() callback) =>
    Timer(const Duration(days: 365), () {});

/// A hub whose next [failures] sends throw [error] (network down by
/// default); [calls] counts every send, [duplicate] delivers every
/// successful send twice (a lost ack: same envelope again).
class _FlakyHub extends FakeHubClient {
  _FlakyHub(super.server, super.deviceId);

  int failures = 0;
  String error = 'Connection closed before the invocation completed';
  int calls = 0;
  bool duplicate = false;

  /// The next send is stored by the server, but its answer is lost.
  bool loseAck = false;

  /// The next send reaches only these devices (one frame of a fan-out
  /// that is sent in several), then the connection drops.
  Set<String>? partial;

  @override
  Future<void> sendDirectFanout(
    String recipientIdentityId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) async {
    calls++;
    if (failures > 0) {
      failures--;
      throw Exception(error);
    }
    final only = partial;
    if (only != null) {
      partial = null;
      for (final device in only) {
        server.inboxes[device]!.add({
          'senderId': deviceId,
          'messageId': messageId,
          'encryptedBody': encryptedPayloads[device],
          'groupId': null,
        });
      }
      throw Exception(error);
    }
    if (loseAck) {
      loseAck = false;
      await super.sendDirectFanout(
        recipientIdentityId,
        encryptedPayloads,
        messageId: messageId,
      );
      throw Exception(error);
    }
    await super.sendDirectFanout(
      recipientIdentityId,
      encryptedPayloads,
      messageId: messageId,
    );
    if (duplicate) {
      await super.sendDirectFanout(
        recipientIdentityId,
        encryptedPayloads,
        messageId: messageId,
      );
    }
  }
}

class _Node {
  _Node(this.device, this.server, {DateTime Function()? clock})
    : hub = _FlakyHub(server, device.id),
      media = MediaService(
        remote: FakeMediaRemote(),
        store: MemoryMediaStore(),
        web: false,
      ) {
    directory = server.directoryFor(device);
    inbox = MessageInboxService(
      database: device.db,
      sessionManager: device.sessions,
      incomingMessages: server.inboxes[device.id]!.stream,
      directory: () => directory,
      apiClient: FakeDeviceApi(server),
      acknowledge: hub.acknowledgeMessage,
    )..start();
    resend = ResendService(
      database: device.db,
      sender: () => MessageSender(
        database: device.db,
        signalRClient: hub,
        sessionManager: device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: directory,
        media: media,
      ),
      selfIdentityId: () => directory.selfIdentityId,
      clock: clock,
      timer: _noTimer,
    );
  }

  final TestDevice device;
  final FakeMultiDeviceServer server;
  final _FlakyHub hub;
  final MediaService media;
  late final DeviceDirectory directory;
  late final MessageInboxService inbox;
  late final ResendService resend;

  ChatController chat(String conversationId) => ChatController(
    database: device.db,
    signalRClient: hub,
    sessionManager: device.sessions,
    inbox: inbox,
    apiClient: FakeDeviceApi(server),
    conversationId: conversationId,
    directory: directory,
    media: media,
    resend: resend,
  );

  AppDatabase get db => device.db;

  Future<List<Message>> messages() => db.select(db.messages).get();

  Future<Message?> message(String id) =>
      (db.select(db.messages)..where((m) => m.id.equals(id))).getSingleOrNull();

  Future<String?> sendFail(String id) async =>
      (await (db.select(db.backupState)
                ..where((s) => s.key.equals('$sendFailPrefix$id')))
              .getSingleOrNull())
          ?.value;

  Future<void> settle() =>
      MessageProcessingQueue.forDatabase(db).run(() async {});

  Future<void> close() async {
    resend.dispose();
    await inbox.dispose();
    hub.dispose();
  }
}

void main() {
  late FakeMultiDeviceServer server;
  late _Node aPhone;
  late _Node aWeb;
  late _Node bob;
  late DateTime now;

  Future<void> settle() async {
    for (var round = 0; round < 3; round++) {
      await Future<void>.delayed(Duration.zero);
      for (final node in [aPhone, aWeb, bob]) {
        await node.settle();
      }
    }
  }

  /// Lets the controllers' drift watchers deliver.
  Future<void> watchers() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    now = DateTime.now();
    server = FakeMultiDeviceServer();
    final devices = [
      for (final id in [aPhoneId, aWebId, bobId]) await TestDevice.create(id),
    ];
    devices.forEach(server.add);
    aPhone = _Node(devices[0], server, clock: () => now);
    aWeb = _Node(devices[1], server);
    bob = _Node(devices[2], server);
    await server.link(aPhone.device, [aWeb.device], version: 1);
    await aPhone.directory.refresh(aPhoneId, ensurePinned: (_) async {});
    await aWeb.directory.refresh(
      aPhoneId,
      ensurePinned: server.pinFor(aWeb.device),
    );
    await aPhone.db
        .into(aPhone.db.conversations)
        .insert(ConversationsCompanion.insert(id: bobId, type: 'direct'));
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

  /// A sends [text] to B from an open chat; returns the row.
  Future<Message> send(String text, {ChatController? chat}) async {
    final controller = chat ?? aPhone.chat(bobId);
    if (chat == null) addTearDown(controller.dispose);
    await controller.sendMessage(text);
    await settle();
    return (await aPhone.messages()).firstWhere((m) => m.body == text);
  }

  int acksOf(_Node node, String id) =>
      node.hub.acks.where((a) => a == id).length;

  test('a failed message goes out by itself after the backoff, delivered '
      'exactly once', () async {
    aPhone.hub.failures = 2;
    final chat = aPhone.chat(bobId);
    addTearDown(chat.dispose);
    final first = await send('hello?', chat: chat);
    expect(first.status, 'failed');
    expect(aPhone.resend.dueAt(first.id), now.add(ResendService.backoff[0]));
    await watchers();
    expect(
      chat.retryPending(first),
      isTrue,
      reason: 'shown as sending while a resend is pending (R8)',
    );

    now = now.add(ResendService.backoff[0]);
    await aPhone.resend.runDue();
    expect((await aPhone.message(first.id))!.status, 'failed');
    expect(aPhone.hub.calls, 2);

    now = now.add(ResendService.backoff[1] - const Duration(seconds: 1));
    await aPhone.resend.runDue();
    expect(aPhone.hub.calls, 2, reason: 'the second step is longer');

    now = now.add(const Duration(seconds: 1));
    await aPhone.resend.runDue();
    await settle();
    expect((await aPhone.message(first.id))!.status, 'sent');
    expect(aPhone.resend.dueAt(first.id), isNull);
    expect((await bob.messages()).single.body, 'hello?');
    expect(acksOf(bob, first.id), 1, reason: 'one envelope, one delivery');
    expect((await aWeb.messages()).single.status, 'sent');
  });

  test('backoff is 2 s, 5 s, 15 s, 30 s, 1 min, 2 min, then every 5 min '
      '(spec 2026-12-15-send-reliability D2)', () async {
    aPhone.hub.failures = 1000;
    final row = await send('down');
    var calls = aPhone.hub.calls;
    for (final step in const [
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(minutes: 1),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 5),
    ]) {
      final due = aPhone.resend.dueAt(row.id)!;
      expect(due.difference(now), step);
      now = due.subtract(const Duration(seconds: 1));
      await aPhone.resend.runDue();
      expect(aPhone.hub.calls, calls, reason: 'not before $step');
      now = due;
      await aPhone.resend.runDue();
      expect(aPhone.hub.calls, ++calls);
    }
  });

  test('a manual retry always runs and resets the backoff', () async {
    aPhone.hub.failures = 1000;
    final chat = aPhone.chat(bobId);
    addTearDown(chat.dispose);
    final row = await send('down', chat: chat);
    for (var i = 0; i < 3; i++) {
      now = aPhone.resend.dueAt(row.id)!;
      await aPhone.resend.runDue();
    }
    expect(
      aPhone.resend.dueAt(row.id)!.difference(now),
      ResendService.backoff[3],
    );
    await chat.retryMessage(row.id);
    expect(
      aPhone.resend.dueAt(row.id)!.difference(now),
      ResendService.backoff[0],
    );
  });

  test(
    'a permanent failure is never resent and keeps the manual button',
    () async {
      aPhone.hub
        ..failures = 1
        ..error = 'HubException: business_conversation_required';
      final chat = aPhone.chat(bobId);
      addTearDown(chat.dispose);
      final row = await send('hi', chat: chat);
      expect(row.status, 'failed');
      expect(await aPhone.sendFail(row.id), 'business_conversation_required');
      expect(chat.consumeBusinessConversationRequired(), isTrue);
      expect(aPhone.resend.dueAt(row.id), isNull);
      await watchers();
      expect(
        chat.failureReason((await aPhone.message(row.id))!),
        'business_conversation_required',
      );

      now = now.add(const Duration(hours: 1));
      await aPhone.resend.trigger();
      expect(aPhone.hub.calls, 1);
      await watchers();
      expect(chat.retryPending((await aPhone.message(row.id))!), isFalse);

      // The user decides: a manual retry still works.
      await chat.retryMessage(row.id);
      await settle();
      expect((await aPhone.message(row.id))!.status, 'sent');
      expect(await aPhone.sendFail(row.id), isNull);
    },
  );

  test(
    'the code\'s permanent errors are classified, the rest is transient',
    () {
      expect(permanentSendFailure(const MediaCancelled()), 'media_cancelled');
      expect(
        permanentSendFailure(const PermanentSendError('conversation_missing')),
        'conversation_missing',
      );
      expect(
        permanentSendFailure(
          Exception(
            'HubException: Sender and recipients must be group members',
          ),
        ),
        'not_a_member',
      );
      expect(
        permanentSendFailure(
          Exception('HubException: audit_recipient_missing'),
        ),
        'audit_recipient_missing',
      );
      // Spec 2026-12-15-send-reliability D4.
      expect(
        permanentSendFailure(Exception('HubException: channel_archived')),
        'channel_archived',
      );
      expect(
        permanentSendFailure(
          Exception('HubException: recipient_is_not_primary'),
        ),
        'recipient_is_not_primary',
      );
      // Review 2: a 4xx whose code passes with time is retried.
      DioException http(int status, String code) => DioException(
        requestOptions: RequestOptions(path: '/media'),
        response: Response(
          requestOptions: RequestOptions(path: '/media'),
          statusCode: status,
          data: {'code': code},
        ),
      );
      expect(permanentSendFailure(http(409, 'media_incomplete')), 'http_409');
      expect(permanentSendFailure(http(413, 'media_too_large')), 'http_413');
      for (final transient in [
        http(409, 'media_quota_exceeded'),
        http(409, 'rekey_pending'),
        http(503, 'media_storage_full'),
        http(429, 'media_rate_limited'),
        DioException.receiveTimeout(
          timeout: const Duration(seconds: 30),
          requestOptions: RequestOptions(path: '/groups/x/members'),
        ),
        StateError('Offline. Reconnect and retry.'),
        TimeoutException('hub call'),
        Exception(
          'HubException: Fan-out payloads must target declared recipients',
        ),
        const DeviceListException('server_requires_unverified_device'),
        Exception('HubException: auditor_unavailable'),
        Exception('HubException: device_list_stale:a,b'),
        Exception('Connection closed'),
        StateError('network down'),
      ]) {
        expect(permanentSendFailure(transient), isNull, reason: '$transient');
      }
    },
  );

  test('a message is resent whatever its age: a device back after 60 days '
      'offline sends it by itself (no expiry, D3)', () async {
    aPhone.hub.failures = 1;
    final chat = aPhone.chat(bobId);
    addTearDown(chat.dispose);
    final row = await send('late', chat: chat);
    expect(row.status, 'failed');

    now = row.createdAt.add(const Duration(days: 60));
    await watchers();
    expect(chat.retryPending((await aPhone.message(row.id))!), isTrue);
    await aPhone.resend.trigger();
    await settle();
    expect(await aPhone.sendFail(row.id), isNull);
    expect((await aPhone.message(row.id))!.status, 'sent');
    expect(acksOf(bob, row.id), 1);
  });

  test('a row an older app gave up on after its 24 h window (`expired`) '
      'keeps its manual button and is not sent out of the blue', () async {
    aPhone.hub.failures = 1;
    final chat = aPhone.chat(bobId);
    addTearDown(chat.dispose);
    final row = await send('old', chat: chat);
    await aPhone.db
        .into(aPhone.db.backupState)
        .insert(
          BackupStateCompanion.insert(
            key: '$sendFailPrefix${row.id}',
            value: sendFailExpired,
          ),
        );
    final calls = aPhone.hub.calls;
    await aPhone.resend.trigger();
    expect(aPhone.hub.calls, calls);
    await watchers();
    expect(chat.retryPending((await aPhone.message(row.id))!), isFalse);

    await chat.retryMessage(row.id);
    await settle();
    expect((await aPhone.message(row.id))!.status, 'sent');
  });

  group('a media message whose upload finished but whose send did not', () {
    late FakeMediaRemote remote;
    late MemoryMediaStore store;
    late MediaService media;
    late ResendService resend;
    late ChatController chat;

    setUp(() {
      remote = FakeMediaRemote();
      store = MemoryMediaStore();
      media = MediaService(remote: remote, store: store, web: false);
      resend = ResendService(
        database: aPhone.db,
        sender: () => MessageSender(
          database: aPhone.db,
          signalRClient: aPhone.hub,
          sessionManager: aPhone.device.sessions,
          apiClient: FakeDeviceApi(server),
          directory: aPhone.directory,
          media: media,
          clock: () => now,
        ),
        selfIdentityId: () => aPhoneId,
        clock: () => now,
        timer: _noTimer,
      );
      chat = ChatController(
        database: aPhone.db,
        signalRClient: aPhone.hub,
        sessionManager: aPhone.device.sessions,
        inbox: aPhone.inbox,
        apiClient: FakeDeviceApi(server),
        conversationId: bobId,
        directory: aPhone.directory,
        media: media,
        resend: resend,
      );
      addTearDown(resend.dispose);
      addTearDown(chat.dispose);
    });

    /// Uploads fine, the hub send fails once: `failed` with a sealed outbox
    /// that carries the uploaded reference, expiring in 72 h.
    Future<(Message, MediaInfo)> uploadedButNotSent() async {
      remote.expiresAt = now.add(const Duration(hours: 72));
      aPhone.hub.failures = 1;
      await chat.sendMedia(
        PickedMedia.bytes(
          'note.txt',
          Uint8List.fromList(List.filled(300, 7)),
          mimeType: 'text/plain',
        ),
      );
      await settle();
      final row = (await aPhone.messages()).single;
      expect(row.status, 'failed');
      final info = MediaInfo.tryDecode(row.body)!;
      expect(remote.blobs.keys, [info.id]);
      return (row, info);
    }

    Future<MediaInfo> receivedByBob(String id) async =>
        MediaInfo.tryDecode((await bob.message(id))!.body)!;

    test('inside the retention the same upload goes out', () async {
      final (row, info) = await uploadedButNotSent();
      now = now.add(const Duration(hours: 70));
      await resend.trigger();
      await settle();
      expect((await aPhone.message(row.id))!.status, 'sent');
      expect(remote.created, hasLength(1));
      expect((await receivedByBob(row.id)).id, info.id);
    });

    test('after the retention (the server dropped the blob) the file is '
        'uploaded again under a new id and key, and THAT reference is what '
        'the recipient gets', () async {
      final (row, old) = await uploadedButNotSent();
      now = now.add(const Duration(days: 5));
      remote.blobs.remove(old.id);
      remote.expiresAt = now.add(const Duration(hours: 72));

      await resend.trigger();
      await settle();

      final sent = (await aPhone.message(row.id))!;
      expect(sent.status, 'sent');
      expect(await aPhone.sendFail(row.id), isNull);
      final renewed = MediaInfo.tryDecode(sent.body)!;
      expect(renewed.id, isNot(old.id));
      expect(renewed.key, isNot(old.key));
      expect(remote.blobs.keys, [renewed.id]);
      final got = await receivedByBob(row.id);
      expect(got.id, renewed.id);
      expect(got.key, renewed.key);
      expect(acksOf(bob, row.id), 1);
      // The linked web device got the new reference too.
      expect(
        MediaInfo.tryDecode((await aWeb.message(row.id))!.body)!.id,
        renewed.id,
      );
    });

    // Review 2: a failed hub call does not prove the server got nothing.
    test(
      'the first send was STORED and only its answer was lost: the '
      'renewal is still sent and ends as sent; every device keeps the '
      'one copy the server stored first (one bubble, no second message)',
      () async {
        server.offline.add(aWebId);
        final (row, old) = await uploadedButNotSent();
        // The retry reaches the server, the connection drops before the ack.
        aPhone.hub.loseAck = true;
        await resend.trigger();
        await settle();
        expect((await aPhone.message(row.id))!.status, 'failed');
        expect((await receivedByBob(row.id)).id, old.id, reason: 'delivered');
        expect(await aWeb.message(row.id), isNull, reason: 'still queued');

        now = now.add(const Duration(days: 5));
        remote.blobs.remove(old.id);
        remote.expiresAt = now.add(const Duration(hours: 72));
        await resend.trigger();
        await settle();

        final sent = (await aPhone.message(row.id))!;
        expect(sent.status, 'sent');
        final renewed = MediaInfo.tryDecode(sent.body)!;
        expect(renewed.id, isNot(old.id));
        // Bob: still exactly one message, unchanged.
        expect(
          (await bob.messages()).where((m) => m.id == row.id),
          hasLength(1),
        );
        expect((await receivedByBob(row.id)).id, old.id);
        // The web device was offline past the retention. The server keeps
        // the copy it stored FIRST (it never replaces ciphertext), so this
        // device gets the old reference: exactly what it would have got had
        // the first answer not been lost (spec Limits). It can still read
        // the envelopes that follow.
        server.comeOnline(aWebId);
        await settle();
        expect(
          MediaInfo.tryDecode((await aWeb.message(row.id))!.body)!.id,
          old.id,
        );
        final next = await send('after the renewal', chat: chat);
        expect((await aWeb.message(next.id))!.body, 'after the renewal');
        expect((await bob.message(next.id))!.body, 'after the renewal');
      },
    );

    test('a fan-out that reached only SOME devices before the connection '
        'dropped: after the retention the others get the renewed '
        'reference, nobody gets two bubbles', () async {
      remote.expiresAt = now.add(const Duration(hours: 72));
      aPhone.hub.partial = {bobId};
      await chat.sendMedia(
        PickedMedia.bytes(
          'note.txt',
          Uint8List.fromList(List.filled(300, 7)),
          mimeType: 'text/plain',
        ),
      );
      await settle();
      final row = (await aPhone.messages()).single;
      expect(row.status, 'failed');
      final old = MediaInfo.tryDecode(row.body)!;
      expect((await receivedByBob(row.id)).id, old.id);
      expect(await aWeb.message(row.id), isNull);

      now = now.add(const Duration(days: 5));
      remote.blobs.remove(old.id);
      remote.expiresAt = now.add(const Duration(hours: 72));
      await resend.trigger();
      await settle();

      final sent = (await aPhone.message(row.id))!;
      expect(sent.status, 'sent');
      final renewed = MediaInfo.tryDecode(sent.body)!;
      expect(renewed.id, isNot(old.id));
      expect((await bob.messages()).where((m) => m.id == row.id), hasLength(1));
      expect((await receivedByBob(row.id)).id, old.id);
      expect(
        MediaInfo.tryDecode((await aWeb.message(row.id))!.body)!.id,
        renewed.id,
      );
      // Bob's session survived the envelope he never decrypted.
      final next = await send('after the renewal', chat: chat);
      expect(next.status, 'sent');
      expect((await bob.message(next.id))!.body, 'after the renewal');
    });

    // Review 2: a forward has no upload state and skipped the expiry check.
    test('a forwarded reference (no upload of this device) that expired '
        'while it waited fails for good and nothing is sent; inside the '
        'retention it goes out', () async {
      final (row, _) = await uploadedButNotSent();
      // What a forward looks like: the media object, no upload state.
      await (aPhone.db.delete(
        aPhone.db.backupState,
      )..where((s) => s.key.equals('mediaup:${row.id}'))).go();

      now = now.add(const Duration(hours: 71, minutes: 30));
      final calls = aPhone.hub.calls;
      aPhone.hub.failures = 1;
      await resend.trigger();
      await settle();
      expect(aPhone.hub.calls, calls + 1, reason: 'still alive: it is sent');
      expect(await aPhone.sendFail(row.id), isNull);

      now = now.add(const Duration(hours: 1));
      await resend.trigger();
      await settle();
      expect(aPhone.hub.calls, calls + 1, reason: 'nothing left the device');
      expect((await aPhone.message(row.id))!.status, 'failed');
      expect(await aPhone.sendFail(row.id), sendFailMediaExpired);
      expect(await bob.message(row.id), isNull);
      expect(remote.created, hasLength(1), reason: 'no second upload');
    });

    test('when the local copy is gone too, the message fails for good with '
        'a reason instead of delivering a dead reference', () async {
      final (row, old) = await uploadedButNotSent();
      now = now.add(const Duration(days: 5));
      remote.blobs.remove(old.id);
      await store.deleteFolder(old.id);

      final calls = aPhone.hub.calls;
      await resend.trigger();
      await settle();
      expect(aPhone.hub.calls, calls, reason: 'nothing left the device');
      expect((await aPhone.message(row.id))!.status, 'failed');
      expect(await aPhone.sendFail(row.id), sendFailMediaExpired);
      expect(await bob.message(row.id), isNull);
    });
  });

  test('a reconnect resends at once, also in a chat that is not open; two '
      'triggers at once send once', () async {
    aPhone.hub.failures = 1;
    final chat = aPhone.chat(bobId);
    final row = await send('from a closed chat', chat: chat);
    chat.dispose();
    expect(row.status, 'failed');
    await Future.wait([
      aPhone.resend.trigger(),
      aPhone.resend.trigger(),
      aPhone.resend.runDue(all: true),
    ]);
    await settle();
    expect((await aPhone.message(row.id))!.status, 'sent');
    expect(aPhone.hub.calls, 2, reason: 'one failure, one resend');
    expect(acksOf(bob, row.id), 1);
  });

  test(
    'a sending leftover of a killed app is taken over after 2 minutes',
    () async {
      // Encrypted and stored, but the app died before the hub call ended.
      aPhone.hub.failures = 1;
      final row = await send('in flight');
      await (aPhone.db.update(aPhone.db.messages)
            ..where((m) => m.id.equals(row.id)))
          .write(const MessagesCompanion(status: Value('sending')));
      // The old process is gone with its schedule.
      aPhone.resend.dispose();
      final restarted = ResendService(
        database: aPhone.db,
        sender: () => MessageSender(
          database: aPhone.db,
          signalRClient: aPhone.hub,
          sessionManager: aPhone.device.sessions,
          apiClient: FakeDeviceApi(server),
          directory: aPhone.directory,
        ),
        selfIdentityId: () => aPhoneId,
        clock: () => now,
        timer: _noTimer,
      );
      addTearDown(restarted.dispose);
      await restarted.trigger();
      expect(aPhone.hub.calls, 1, reason: 'may still be a first send');
      // ...but it is looked at again by itself when it is old enough, not
      // only at the next reconnect.
      expect(
        restarted.dueAt(row.id),
        row.createdAt.add(ResendService.orphanAge),
      );
      // createdAt keeps whole seconds and may round past the test's start.
      now = row.createdAt.add(ResendService.orphanAge);
      await restarted.trigger();
      await settle();
      expect((await aPhone.message(row.id))!.status, 'sent');
      expect(acksOf(bob, row.id), 1);
    },
  );

  test(
    'a leftover delete control row is sent and finishes the delete',
    () async {
      final original = await send('oops');
      await settle();
      expect((await bob.messages()).single.body, 'oops');
      await aPhone.db
          .into(aPhone.db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'ctl-1',
              conversationId: bobId,
              senderId: aPhoneId,
              body: Value(original.id),
              type: const Value('delete'),
              status: const Value('sending'),
              createdAt: now.subtract(const Duration(minutes: 3)),
            ),
          );
      await aPhone.resend.trigger();
      await settle();
      expect((await aPhone.message('ctl-1')), isNull);
      expect((await aPhone.message(original.id))!.deleted, isTrue);
      expect((await bob.messages()).single.deleted, isTrue);
    },
  );

  test('a control row held by its flow is never touched', () async {
    final registry = OutboxRegistry.forDatabase(aPhone.db);
    await aPhone.db
        .into(aPhone.db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'ctl-held',
            conversationId: bobId,
            senderId: aPhoneId,
            body: const Value('x'),
            type: const Value('delete'),
            status: const Value('failed'),
            createdAt: now.subtract(const Duration(minutes: 3)),
          ),
        );
    registry.hold('ctl-held');
    addTearDown(() => registry.release('ctl-held'));
    await aPhone.resend.trigger();
    expect(aPhone.hub.calls, 0);
    expect(await aPhone.message('ctl-held'), isNotNull);
  });

  test('a failed media upload is resumed by the resend', () async {
    final remote = FakeMediaRemote()..failPutAt = 0;
    final media = MediaService(
      remote: remote,
      store: MemoryMediaStore(),
      web: false,
    );
    final resend = ResendService(
      database: aPhone.db,
      sender: () => MessageSender(
        database: aPhone.db,
        signalRClient: aPhone.hub,
        sessionManager: aPhone.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: aPhone.directory,
        media: media,
      ),
      selfIdentityId: () => aPhoneId,
      clock: () => now,
      timer: _noTimer,
    );
    addTearDown(resend.dispose);
    final chat = ChatController(
      database: aPhone.db,
      signalRClient: aPhone.hub,
      sessionManager: aPhone.device.sessions,
      inbox: aPhone.inbox,
      apiClient: FakeDeviceApi(server),
      conversationId: bobId,
      directory: aPhone.directory,
      media: media,
      resend: resend,
    );
    addTearDown(chat.dispose);
    await chat.sendMedia(
      PickedMedia.bytes(
        'note.txt',
        Uint8List.fromList(List.filled(300, 7)),
        mimeType: 'text/plain',
      ),
    );
    final row = (await aPhone.messages()).single;
    expect(row.status, 'failed');
    expect(aPhone.hub.calls, 0, reason: 'nothing sent before the upload');
    remote.failPutAt = null;
    now = resend.dueAt(row.id)!;
    await resend.runDue();
    await settle();
    expect((await aPhone.message(row.id))!.status, 'sent');
    expect(aPhone.hub.calls, 1);
  });

  // Review 2: on web an unfinished upload loses its file with a reload.
  test('an unfinished upload whose local file is gone fails for good with '
      'a reason instead of being retried for ever; a network error with '
      'the file still there stays transient', () async {
    final remote = FakeMediaRemote()..failPutAt = 0;
    final store = MemoryMediaStore();
    final media = MediaService(remote: remote, store: store, web: false);
    final resend = ResendService(
      database: aPhone.db,
      sender: () => MessageSender(
        database: aPhone.db,
        signalRClient: aPhone.hub,
        sessionManager: aPhone.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: aPhone.directory,
        media: media,
      ),
      selfIdentityId: () => aPhoneId,
      clock: () => now,
      timer: _noTimer,
    );
    addTearDown(resend.dispose);
    final chat = ChatController(
      database: aPhone.db,
      signalRClient: aPhone.hub,
      sessionManager: aPhone.device.sessions,
      inbox: aPhone.inbox,
      apiClient: FakeDeviceApi(server),
      conversationId: bobId,
      directory: aPhone.directory,
      media: media,
      resend: resend,
    );
    addTearDown(chat.dispose);
    await chat.sendMedia(
      PickedMedia.bytes(
        'note.txt',
        Uint8List.fromList(List.filled(300, 7)),
        mimeType: 'text/plain',
      ),
    );
    final row = (await aPhone.messages()).single;
    expect(row.status, 'failed');
    expect(await aPhone.sendFail(row.id), isNull, reason: 'file is there');

    // The reload: the session's copy is gone.
    await store.deleteFolder(MediaInfo.tryDecode(row.body)!.id);
    remote.failPutAt = null;
    await resend.trigger();
    await settle();
    expect((await aPhone.message(row.id))!.status, 'failed');
    expect(await aPhone.sendFail(row.id), sendFailMediaSourceMissing);
    expect(resend.dueAt(row.id), isNull, reason: 'no further attempt');
    expect(aPhone.hub.calls, 0);
  });

  // Review 2 (D9): a send that ran into the hub call limit frees the queue.
  test('a send whose hub call timed out does not hold later messages: the '
      'next one goes out, and the first follows by itself', () async {
    aPhone.hub
      ..failures = 1
      ..error =
          'TimeoutException after 0:01:00.000000: Hub call '
          'SendReliableDirectFanout got no answer';
    final chat = aPhone.chat(bobId);
    addTearDown(chat.dispose);
    final first = await send('stalled', chat: chat);
    expect(first.status, 'failed');
    expect(await aPhone.sendFail(first.id), isNull, reason: 'transient');
    final second = await send('right after', chat: chat);
    expect(second.status, 'sent');
    now = aPhone.resend.dueAt(first.id)!;
    await aPhone.resend.runDue();
    await settle();
    expect((await aPhone.message(first.id))!.status, 'sent');
    expect((await bob.message(first.id))!.body, 'stalled');
  });

  test('the same envelope delivered twice is one bubble', () async {
    aPhone.hub.duplicate = true;
    final row = await send('twice');
    await settle();
    expect(acksOf(bob, row.id), 2, reason: 'both deliveries acked');
    expect((await bob.messages()).map((m) => m.id), [row.id]);
    final conversation = await (bob.db.select(
      bob.db.conversations,
    )..where((c) => c.id.equals(aPhoneId))).getSingle();
    expect(conversation.unreadCount, 1);
  });

  // Spec 2026-12-15-send-reliability D2: what the timer does while offline.
  test('offline no timer is armed for a failed message (no busy loop); the '
      'reconnect sends it without the user', () async {
    var online = true;
    final timers = <Duration>[];
    aPhone.resend.dispose();
    final service = ResendService(
      database: aPhone.db,
      sender: () => MessageSender(
        database: aPhone.db,
        signalRClient: aPhone.hub,
        sessionManager: aPhone.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: aPhone.directory,
      ),
      selfIdentityId: () => aPhoneId,
      connected: () => online,
      clock: () => now,
      timer: (wait, callback) {
        timers.add(wait);
        return _noTimer(wait, callback);
      },
    );
    addTearDown(service.dispose);
    final chat = ChatController(
      database: aPhone.db,
      signalRClient: aPhone.hub,
      sessionManager: aPhone.device.sessions,
      inbox: aPhone.inbox,
      apiClient: FakeDeviceApi(server),
      conversationId: bobId,
      directory: aPhone.directory,
      media: aPhone.media,
      resend: service,
    );
    addTearDown(chat.dispose);

    // The connection drops while the user sends.
    aPhone.hub.failures = 1;
    final row = await send('typed in a tunnel', chat: chat);
    expect(row.status, 'failed');
    expect(timers, [ResendService.backoff[0]], reason: 'armed while online');

    online = false;
    timers.clear();
    now = now.add(const Duration(minutes: 10));
    // The armed timer fires offline: nothing is sent and nothing is armed
    // again (before the fix: a zero-delay timer, for ever).
    await service.runDue();
    await service.runDue();
    expect(aPhone.hub.calls, 1);
    expect(timers, isEmpty);
    await watchers();
    expect(
      chat.retryPending((await aPhone.message(row.id))!),
      isTrue,
      reason: 'still shown as sending, not as failed',
    );

    // main.dart calls trigger() on every transition to connected.
    online = true;
    await service.trigger();
    await settle();
    expect((await aPhone.message(row.id))!.status, 'sent');
    expect((await bob.messages()).single.body, 'typed in a tunnel');
    expect(acksOf(bob, row.id), 1);
  });

  test('an app started with a failed message in the database sends it on '
      'its first connect', () async {
    aPhone.hub.failures = 1;
    final row = await send('before the restart');
    expect(row.status, 'failed');
    // A new process: nothing in memory, the row and its outbox on disk.
    aPhone.resend.dispose();
    final restarted = ResendService(
      database: aPhone.db,
      sender: () => MessageSender(
        database: aPhone.db,
        signalRClient: aPhone.hub,
        sessionManager: aPhone.device.sessions,
        apiClient: FakeDeviceApi(server),
        directory: aPhone.directory,
      ),
      selfIdentityId: () => aPhoneId,
      connected: () => true,
      clock: () => now,
      timer: _noTimer,
    );
    addTearDown(restarted.dispose);

    await restarted.trigger();
    await settle();

    expect((await aPhone.message(row.id))!.status, 'sent');
    expect(acksOf(bob, row.id), 1);
  });

  test('a message that failed for good says why (D5); only a cancelled '
      'upload has no line', () {
    final en = lookupAppLocalizations(const Locale('en'));
    expect(sendFailureText(en, 'not_a_member'), en.chatSendFailNotMember);
    expect(sendFailureText(en, 'http_404'), en.chatSendFailNotMember);
    expect(sendFailureText(en, 'channel_archived'), en.spaceArchivedSend);
    expect(sendFailureText(en, sendFailExpired), en.chatSendFailExpired);
    expect(
      sendFailureText(en, sendFailMediaExpired),
      en.chatSendFailMediaExpired,
    );
    expect(sendFailureText(en, 'invalid_payload'), en.chatSendFailRejected);
    expect(sendFailureText(en, 'something_new'), en.chatSendFailRejected);
    expect(sendFailureText(en, 'media_cancelled'), isNull);
    expect(
      sendFailureText(en, sendFailMediaSourceMissing),
      en.chatSendFailMediaExpired,
    );
    expect(
      sendFailureText(en, 'business_conversation_required'),
      en.hubErrorBusinessConversationRequired,
    );
  });
}
