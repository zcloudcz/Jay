import 'package:calltype/features/sharing/share_page.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:flutter/material.dart' hide Table, Column;
import '../../helpers/localized_app.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/media/media_message.dart';
import 'package:calltype/features/media/media_service.dart';
import 'package:calltype/features/media/media_store.dart';
import 'package:calltype/features/media/media_store_memory.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:calltype/features/sharing/share_runtime.dart';
import 'package:calltype/features/sharing/share_send_service.dart';
import 'package:calltype/features/sharing/share_target_policy.dart';
import 'package:dio/dio.dart';
import '../profile/profile_api_test.dart' show Adapter;
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype/features/media/media_store_io.dart';
import 'package:drift/native.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';
import '../media/media_fakes.dart';

const batchId = '00000000-0000-4000-8000-000000000001';

SharedPayload payload({String text = 'shared link', int files = 0}) =>
    SharedPayload.parse({
      'v': 1,
      'id': batchId,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'text': text,
      'items': List.generate(
        files,
        (i) => {
          'path': '/private/shares/$batchId/$i',
          'name': '$i.bin',
          'mime': 'application/octet-stream',
          'size': 3,
        },
      ),
    });

class Intake implements ShareIntake {
  List<SharedPayload> rows = [];
  final hints = StreamController<void>.broadcast(sync: true);
  final cleared = <String>[];
  bool failClear = false;
  int listings = 0;
  Future<void>? listingGate;
  @override
  Stream<void> get changes => hints.stream;
  @override
  Future<List<SharedPayload>> pending() async {
    listings++;
    await listingGate;
    return List.of(rows);
  }

  @override
  Future<void> clear(String id) async {
    if (failClear) throw StateError('disk full');
    cleared.add(id);
    rows.removeWhere((p) => p.id == id);
  }
}

class Api extends ApiClient {
  Api(this.peer, {super.dio}) : super(baseUrl: 'http://unused');
  final TestDevice peer;
  @override
  Future<Map<String, dynamic>> getKeyBundle(String id) => peer.keyBundle();
}

class Hub extends SignalRClient {
  Hub() : super(baseUrl: 'http://unused', deviceId: 'alice');
  bool fail = false;
  final sent = <(String, String)>[];
  @override
  Future<void> sendGroupFanout(
    String groupId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) => sendDirectFanout(
    groupId,
    encryptedPayloads,
    messageId: messageId,
    silent: silent,
  );
  @override
  Future<void> sendDirectFanout(
    String recipientIdentityId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) async {
    if (fail) throw StateError('offline');
    sent.add((messageId, encryptedPayloads['bob']!));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestDevice alice;
  late TestDevice bob;
  late Hub hub;
  late Intake intake;
  late ShareGate gate;
  late ChatController chat;
  late MessageInboxService inbox;
  late MediaService media;
  late MemoryMediaStore store;
  late FakeMediaRemote remote;
  late bool writable;

  Future<PickedMedia> open(SharedItem item) async => PickedMedia.bytes(
    item.name,
    Uint8List.fromList([1, 2, 3]),
    mimeType: item.mime,
  );
  ShareSendService sender({
    Future<PickedMedia> Function(SharedItem)? source,
    Future<bool> Function(ChatController)? permission,
    Future<void> Function(Duration)? wait,
  }) => ShareSendService(
    database: alice.db,
    media: media,
    secrets: alice.secureStorage,
    intake: intake,
    gate: gate,
    identity: 'alice',
    canSend: permission ?? (_) async => writable,
    openFile: source ?? open,
    waitForRateLimit: wait,
  );
  ChatController makeChat() => ChatController(
    database: alice.db,
    signalRClient: hub,
    sessionManager: alice.sessions,
    inbox: inbox,
    apiClient: Api(bob),
    conversationId: 'bob',
    directory: alice.directory,
    media: media,
    autoMarkRead: false,
  );
  ShareReview review({
    String text = 'shared link',
    List<int> items = const [],
    String caption = '',
  }) => ShareReview(
    conversationId: 'bob',
    text: text,
    items: items,
    caption: caption,
  );

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    alice = await TestDevice.create('alice');
    bob = await TestDevice.create('bob');
    hub = Hub();
    intake = Intake();
    gate = ShareGate()
      ..identity = 'alice'
      ..resumed = true
      ..onboarded = true
      ..unlocked = true;
    writable = true;
    remote = FakeMediaRemote();
    store = MemoryMediaStore();
    media = MediaService(remote: remote, store: store, web: false);
    inbox = MessageInboxService(
      database: alice.db,
      sessionManager: alice.sessions,
      directory: () => alice.directory,
      incomingMessages: const Stream.empty(),
    );
    await alice.db
        .into(alice.db.conversations)
        .insert(ConversationsCompanion.insert(id: 'bob', type: 'direct'));
    chat = makeChat();
  });
  tearDown(() async {
    chat.dispose();
    await intake.hints.close();
    await inbox.dispose();
    media.dispose();
    hub.dispose();
    await alice.close();
    await bob.close();
  });

  Future<Map<String, dynamic>> decrypt(String envelope) async =>
      jsonDecode(
            await bob.sessions.decryptMessage(
              'alice',
              utf8.decode(base64Decode(envelope)),
            ),
          )
          as Map<String, dynamic>;

  test(
    'autosave never commits a review or receipt and clears on expiry, cancel and send',
    () async {
      final service = sender();
      final p = payload();
      intake.rows = [p];
      final edit = review(text: 'edited');
      final lease = gate.capture();
      await service.draft.save(lease, p, edit);
      expect(await service.loadReview(batchId), isNull);
      expect(
        await (alice.db.select(
          alice.db.backupState,
        )..where((t) => t.key.like('share:receipt:%'))).get(),
        isEmpty,
      );
      expect(hub.sent, isEmpty);
      await service.pruneExpired(
        now: p.createdAt.add(const Duration(hours: 25)),
      );
      expect(await service.draft.load(lease, batchId), isNull);
      await service.draft.save(lease, p, edit);
      await service.send(
        payload: p,
        review: review(text: 'final'),
        chat: chat,
      );
      expect((await decrypt(hub.sent.single.$2))['body'], 'final');
      expect(await service.draft.load(lease, batchId), isNull);
      final next = SharedPayload(
        id: 'second',
        createdAt: DateTime.now(),
        text: 'cancel',
        items: const [],
      );
      intake.rows = [next];
      await service.draft.save(lease, next, edit);
      await service.cancel(next.id);
      expect(await service.draft.load(lease, next.id), isNull);
      expect(hub.sent, hasLength(1));
    },
  );

  testWidgets(
    'review explicitly imports text and media, and Cancel clears a second batch',
    (tester) async {
      final service = sender();
      final p = payload(files: 1, text: 'caption');
      intake.rows = [p];
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(),
        ),
      );
      late Future<void> operation;
      Future<void> show(SharedPayload draft) async {
        nav.currentState!.push(
          MaterialPageRoute<bool>(
            builder: (_) => SharePage(
              session: gate.capture(),
              payload: draft,
              open: open,
              initialTarget: const ShareTarget('bob', 'Bob', direct: true),
              targets: () => const Stream.empty(),
              send: (r) => operation = service
                  .send(payload: draft, review: r, chat: chat)
                  .then<void>((_) {}),
              cancel: () => operation = service.cancel(draft.id),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(p);
      expect(hub.sent, isEmpty);
      await tester.enterText(find.byType(TextField).last, 'separate');
      await tester.pump();
      await tester.runAsync(() async {
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, l10nEn.chatInputSend),
            )
            .onPressed!();
        await operation.timeout(const Duration(seconds: 10));
        expect(hub.sent, hasLength(2));
        expect((await decrypt(hub.sent.first.$2))['body'], 'separate');
        expect(
          (await decrypt(hub.sent.last.$2))['media']['caption'],
          'caption',
        );
      });
      await tester.pumpAndSettle();
      expect(find.byType(SharePage), findsNothing);
      final next = SharedPayload(
        id: '00000000-0000-4000-8000-000000000002',
        createdAt: DateTime.now(),
        text: 'cancel this',
        items: const [],
      );
      intake.rows = [next];
      await show(next);
      await tester.runAsync(() async {
        tester
            .widget<TextButton>(
              find.widgetWithText(TextButton, l10nEn.commonCancel),
            )
            .onPressed!();
        await operation.timeout(const Duration(seconds: 10));
      });
      await tester.pumpAndSettle();
      expect(intake.rows, isEmpty);
      expect(hub.sent, hasLength(2));
    },
  );

  test(
    'explicit text handoff reaches the real E2E sender and clears once',
    () async {
      final p = payload();
      intake.rows = [p];
      final ids = await sender().send(payload: p, review: review(), chat: chat);
      final row = await alice.db.select(alice.db.messages).getSingle();
      expect(row.id, ids.single);
      expect(row.status, 'sent');
      expect(hub.sent.single.$1, row.id);
      expect((await decrypt(hub.sent.single.$2))['body'], 'shared link');
      expect(intake.cleared, [batchId]);
      final receipts = await (alice.db.select(
        alice.db.backupState,
      )..where((s) => s.key.like('share:%'))).get();
      expect(receipts.single.value, isNot(contains('shared link')));
      expect(
        await alice.secureStorage.read('ct_share_review:alice:$batchId'),
        isNull,
      );
    },
  );

  test(
    'mixed ordered files/caption and text use normal encrypted media path',
    () async {
      final p = payload(files: 3);
      intake.rows = [p];
      final ids = await sender().send(
        payload: p,
        review: review(items: [2, 0], caption: 'my caption'),
        chat: chat,
      );
      expect(ids.length, 3);
      final decoded = <Map<String, dynamic>>[];
      for (final sent in hub.sent) {
        decoded.add(await decrypt(sent.$2));
      }
      expect(decoded[0]['body'], 'shared link');
      expect(decoded[1]['media']['name'], '2.bin');
      expect(decoded[1]['media']['caption'], 'my caption');
      expect(decoded[2]['media']['name'], '0.bin');
      expect(decoded[2]['media']['caption'], isNull);
      expect(remote.created.length, 2);
      final rows = await alice.db.select(alice.db.messages).get();
      expect(rows.map((m) => m.status), everyElement('sent'));
      for (final row in rows.where((m) => m.type == 'media')) {
        final info = MediaInfo.tryDecode(row.body)!;
        expect(store.bytesOf(info.id, info.name), [1, 2, 3]);
      }
    },
  );

  test(
    '20 group files consolidate checks and continue across HTTP 429',
    () async {
      final paths = <String>[];
      final waits = <Duration>[];
      var windowRequests = 0;
      final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
        ..httpClientAdapter = Adapter((request, _) async {
          paths.add(request.path);
          if (++windowRequests > 45) {
            return ResponseBody.fromString(
              '',
              429,
              headers: {
                'retry-after': ['7'],
              },
            );
          }
          final Object body;
          if (request.path == '/groups/bob') {
            body = <String, Object>{};
          } else if (request.path == '/groups/bob/members') {
            body = [
              for (final id in ['alice', 'bob'])
                {'deviceId': id, 'role': 'member'},
            ];
          } else {
            throw StateError('Unexpected endpoint: ${request.path}');
          }
          return ResponseBody.fromString(
            jsonEncode(body),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });
      final api = Api(bob, dio: dio);
      chat.dispose();
      await (alice.db.update(alice.db.conversations)
            ..where((c) => c.id.equals('bob')))
          .write(const ConversationsCompanion(type: Value('group')));
      chat = ChatController(
        database: alice.db,
        signalRClient: hub,
        sessionManager: alice.sessions,
        inbox: inbox,
        apiClient: api,
        conversationId: 'bob',
        directory: alice.directory,
        media: media,
        autoMarkRead: false,
      );
      final policy = ShareTargetPolicy(
        database: alice.db,
        api: api,
        directory: () => alice.directory,
        isBlocked: (_) => false,
        loadSpace: (_) async => null,
      );
      final p = payload(text: '', files: 20);
      intake.rows = [p];
      final service = sender(
        permission: policy.canSend,
        wait: (delay) async {
          waits.add(delay);
          windowRequests = 0;
        },
      );
      final ids = await service.send(
        payload: p,
        review: review(text: '', items: List.generate(20, (i) => i)),
        chat: chat,
      );
      expect(waits, [const Duration(seconds: 7)]);
      expect(
        paths.length,
        lessThan(90),
        reason: 'No redundant pre-stream roster fetch per file',
      );
      expect(ids.toSet(), hasLength(20));
      expect(await alice.db.select(alice.db.messages).get(), hasLength(20));
      expect(hub.sent.map((s) => s.$1).toSet(), ids.toSet());
      expect(remote.created, hasLength(20));
      expect(intake.cleared, [batchId]);
    },
  );

  for (final business in [false, true]) {
    test(
      'business check 429 retries without bypassing policy, business=$business',
      () async {
        var reads = 0;
        final waits = <Duration>[];
        final dio = Dio(BaseOptions(baseUrl: 'http://unused'))
          ..httpClientAdapter = Adapter((request, _) async {
            final Object body;
            if (request.path == '/groups/bob') {
              // The controller also does a best-effort metadata read on open.
              // Exhaust that read AND the import check to exercise our waiter.
              if (++reads <= 2) {
                return ResponseBody.fromString(
                  '',
                  429,
                  headers: {
                    'retry-after': ['1'],
                  },
                );
              }
              body = {if (business) 'organizationId': 'org'};
            } else if (request.path == '/groups/bob/members') {
              body = [
                for (final id in ['alice', 'bob']) {'deviceId': id},
              ];
            } else {
              throw StateError('Unexpected endpoint: ${request.path}');
            }
            return ResponseBody.fromString(
              jsonEncode(body),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          });
        chat.dispose();
        await (alice.db.update(alice.db.conversations)
              ..where((c) => c.id.equals('bob')))
            .write(const ConversationsCompanion(type: Value('group')));
        chat = ChatController(
          database: alice.db,
          signalRClient: hub,
          sessionManager: alice.sessions,
          inbox: inbox,
          apiClient: Api(bob, dio: dio),
          conversationId: 'bob',
          directory: alice.directory,
          media: media,
          autoMarkRead: false,
        );
        final service = sender(
          wait: (delay) async {
            waits.add(delay);
          },
        );
        final p = payload(text: '', files: 1);
        intake.rows = [p];
        final flow = service.send(
          payload: p,
          review: review(text: '', items: [0]),
          chat: chat,
        );
        if (business) {
          await expectLater(flow, throwsA(isA<MediaNotAllowed>()));
          expect(await alice.db.select(alice.db.messages).get(), isEmpty);
          expect(remote.created, isEmpty);
          expect(intake.cleared, isEmpty);
        } else {
          expect(await flow, hasLength(1));
          expect(remote.created, hasLength(1));
          expect(hub.sent, hasLength(1));
          expect(intake.cleared, [batchId]);
        }
        expect(reads, 3);
        expect(waits, [const Duration(seconds: 1)]);
      },
    );
  }

  DioException limited([String? retryAfter = '2']) {
    final request = RequestOptions(path: '/groups/bob');
    return DioException(
      requestOptions: request,
      response: Response(
        requestOptions: request,
        statusCode: 429,
        headers: Headers.fromMap({
          if (retryAfter != null) 'retry-after': [retryAfter],
        }),
      ),
    );
  }

  test(
    'rate-limited partial receipt survives retry exhaustion and restart',
    () async {
      final p = payload(text: '', files: 2);
      intake.rows = [p];
      var checks = 0;
      final waits = <Duration>[];
      final first = sender(
        permission: (_) async {
          if (++checks > 2) throw limited(null);
          return true;
        },
        wait: (delay) async {
          waits.add(delay);
        },
      );
      await expectLater(
        first.send(
          payload: p,
          review: review(text: '', items: [0, 1]),
          chat: chat,
        ),
        throwsA(isA<DioException>()),
      );
      expect(waits, List.filled(3, const Duration(seconds: 60)));
      expect(await alice.db.select(alice.db.messages).get(), hasLength(1));
      expect(intake.cleared, isEmpty);
      final restarted = sender();
      final ids = await restarted.send(
        payload: p,
        review: (await restarted.loadReview(batchId))!,
        chat: chat,
      );
      expect(ids, hasLength(2));
      expect(hub.sent.map((s) => s.$1).toSet(), ids.toSet());
      expect(hub.sent, hasLength(2));
      expect(remote.created, hasLength(2));
      expect(intake.cleared, [batchId]);
    },
  );

  test(
    'lock then unlock during Retry-After invalidates the batch lease',
    () async {
      final waits = <Duration>[];
      await expectLater(
        sender(
          permission: (_) async => throw limited(),
          wait: (delay) async {
            waits.add(delay);
            gate.close();
            gate.unlocked = true;
          },
        ).send(payload: payload(), review: review(), chat: chat),
        throwsStateError,
      );
      expect(waits, [const Duration(seconds: 2)]);
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(hub.sent, isEmpty);
    },
  );

  test(
    'partial file failure restores review and only imports remaining item after restart',
    () async {
      final p = payload(text: '', files: 2);
      intake.rows = [p];
      final r = review(text: '', items: [0, 1], caption: 'retained caption');
      final first = sender(
        source: (item) {
          if (item.name == '1.bin') throw StateError('staging unavailable');
          return open(item);
        },
      );
      await expectLater(
        first.send(payload: p, review: r, chat: chat),
        throwsStateError,
      );
      final committed = await alice.db.select(alice.db.messages).getSingle();
      expect(hub.sent.length, 1);
      expect(intake.cleared, isEmpty);
      chat.dispose();
      chat = makeChat();
      final restarted = sender();
      final restored = (await restarted.loadReview(batchId))!;
      expect(restored.caption, 'retained caption');
      expect(restored.items, [0, 1]);
      final ids = await restarted.send(
        payload: p,
        review: restored,
        chat: chat,
      );
      expect(ids.first, committed.id);
      expect((await alice.db.select(alice.db.messages).get()).length, 2);
      expect(hub.sent.map((s) => s.$1).toSet().length, 2);
      expect(remote.created.length, 2);
      expect(intake.cleared, [batchId]);
    },
  );

  test(
    'native clear failure after restart cleans receipts without duplicate messages',
    () async {
      final p = payload();
      intake.rows = [p];
      intake.failClear = true;
      await expectLater(
        sender().send(payload: p, review: review(), chat: chat),
        throwsStateError,
      );
      intake.failClear = false;
      expect(await sender().cleanupCompleted(batchId), isTrue);
      expect(hub.sent.length, 1);
      expect((await alice.db.select(alice.db.messages).get()).length, 1);
      expect(intake.cleared, [batchId]);
    },
  );

  test(
    'offline delivery remains one durable outbox message, not an unsent share',
    () async {
      final p = payload();
      intake.rows = [p];
      hub.fail = true;
      final ids = await sender().send(payload: p, review: review(), chat: chat);
      expect(
        (await alice.db.select(alice.db.messages).getSingle()).status,
        'failed',
      );
      expect(intake.cleared, [batchId]);
      hub.fail = false;
      await chat.retryMessage(ids.single);
      expect(hub.sent.single.$1, ids.single);
      expect((await alice.db.select(alice.db.messages).get()).length, 1);
    },
  );

  test(
    'lock then unlock during streaming invalidates lease and cleans local copy',
    () async {
      final p = payload(text: '', files: 1);
      intake.rows = [p];
      final entered = Completer<void>();
      final release = Completer<void>();
      final service = sender(
        source: (item) async => PickedMedia(
          name: item.name,
          mimeType: item.mime,
          length: () async => 3,
          read: () async => Uint8List.fromList([1, 2, 3]),
          openRead: () async* {
            entered.complete();
            await release.future;
            yield [1, 2, 3];
          },
        ),
      );
      final flow = service.send(
        payload: p,
        review: review(text: '', items: [0]),
        chat: chat,
      );
      final assertion = expectLater(flow, throwsStateError);
      await entered.future.timeout(const Duration(seconds: 5));
      gate.close();
      gate.unlocked = true;
      release.complete();
      await assertion;
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(hub.sent, isEmpty);
      final receipt = await (alice.db.select(
        alice.db.backupState,
      )..where((s) => s.key.like('share:receipt:%'))).getSingle();
      final data = jsonDecode(receipt.value);
      expect(data['done'], [false]);
      expect(
        await store.exists(MediaService.uploadFolder(data['ids'][0]), '0.bin'),
        isFalse,
      );
      await sender().send(
        payload: p,
        review: review(text: '', items: [0]),
        chat: chat,
      );
      expect((await alice.db.select(alice.db.messages).get()).length, 1);
    },
  );

  test(
    'SQLite and disk media reopen preserves a partial batch and E2E sessions',
    () async {
      final dir = await Directory.systemTemp.createTemp('jay-share-reopen-');
      final p = payload(text: '', files: 2);
      intake.rows = [p];
      Future<(AppDatabase, ChatController, MessageInboxService, MediaService)>
      boot() async {
        final db = AppDatabase.forTesting(
          NativeDatabase(File('${dir.path}/app.db')),
        );
        final sessions = SessionManager(
          store: DriftProtocolStore(db),
          keyManager: alice.keys,
        );
        final directory = DeviceDirectory(
          database: db,
          apiClient: NoDeviceListsApi(),
          selfDeviceId: 'alice',
          selfSigningKey: () async =>
              (await alice.keys.getSignedIdentityBundle())['signingKey']!,
          selfIdentityKey: alice.keys.getPublicIdentityKey,
        );
        final localMedia = MediaService(
          remote: remote,
          store: IoMediaStore(root: () async => Directory('${dir.path}/media')),
          web: false,
        );
        final localInbox = MessageInboxService(
          database: db,
          sessionManager: sessions,
          directory: () => directory,
          incomingMessages: const Stream.empty(),
        );
        final localChat = ChatController(
          database: db,
          signalRClient: hub,
          sessionManager: sessions,
          inbox: localInbox,
          apiClient: Api(bob),
          conversationId: 'bob',
          directory: directory,
          media: localMedia,
          autoMarkRead: false,
        );
        return (db, localChat, localInbox, localMedia);
      }

      Future<void> shutdown(
        (AppDatabase, ChatController, MessageInboxService, MediaService) node,
      ) async {
        node.$2.dispose();
        await node.$3.dispose();
        node.$4.dispose();
        await node.$1.close();
      }

      ShareSendService diskSender(
        AppDatabase db,
        MediaService diskMedia, {
        bool failSecond = false,
      }) => ShareSendService(
        database: db,
        media: diskMedia,
        secrets: alice.secureStorage,
        intake: intake,
        gate: gate,
        identity: 'alice',
        canSend: (_) async => true,
        openFile: (item) {
          if (failSecond && item.name == '1.bin') {
            throw StateError('missing');
          }
          return open(item);
        },
      );
      var node = await boot();
      try {
        await node.$1
            .into(node.$1.conversations)
            .insert(ConversationsCompanion.insert(id: 'bob', type: 'direct'));
        await expectLater(
          diskSender(node.$1, node.$4, failSecond: true).send(
            payload: p,
            review: review(text: '', items: [0, 1], caption: 'disk caption'),
            chat: node.$2,
          ),
          throwsStateError,
        );
        final first = await node.$1.select(node.$1.messages).getSingle();
        final firstMedia = MediaInfo.tryDecode(first.body)!;
        await shutdown(node);
        node = await boot();
        final resumed = diskSender(node.$1, node.$4);
        final restored = (await resumed.loadReview(batchId))!;
        final ids = await resumed.send(
          payload: p,
          review: restored,
          chat: node.$2,
        );
        expect(ids.first, first.id);
        expect((await node.$1.select(node.$1.messages).get()).length, 2);
        expect(await node.$4.store.readBytes(firstMedia.id, firstMedia.name), [
          1,
          2,
          3,
        ]);
        for (final sent in hub.sent) {
          final plain = await decrypt(sent.$2);
          expect(plain['media']['name'], isIn(['0.bin', '1.bin']));
        }
        expect(hub.sent.map((s) => s.$1).toSet().length, 2);
      } finally {
        await shutdown(node);
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'media receipt rollback cleans local bytes and permission is rechecked after import',
    () async {
      await expectLater(
        chat.importSharedMessage(
          handoff: ChatLocalHandoff(
            database: alice.db,
            messageId: batchId,
            checkSession: () {},
            commitReceipt: () async => throw StateError('disk'),
          ),
          file: await open(payload(text: '', files: 1).items.single),
        ),
        throwsStateError,
      );
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(
        await store.exists(MediaService.uploadFolder(batchId), '0.bin'),
        isFalse,
      );
      final service = sender(
        source: (item) async => PickedMedia(
          name: item.name,
          length: () async => 3,
          read: () async => Uint8List.fromList([1, 2, 3]),
          openRead: () async* {
            writable = false;
            yield [1, 2, 3];
          },
        ),
      );
      await expectLater(
        service.send(
          payload: payload(text: '', files: 1),
          review: review(text: '', items: [0]),
          chat: chat,
        ),
        throwsStateError,
      );
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(hub.sent, isEmpty);
    },
  );

  test('receipt write failure rolls back the message transaction', () async {
    var commitCalls = 0;
    await expectLater(
      chat.importSharedMessage(
        handoff: ChatLocalHandoff(
          database: alice.db,
          messageId: batchId,
          checkSession: () {},
          commitReceipt: () async {
            commitCalls++;
            throw StateError('receipt disk error');
          },
        ),
        text: 'not committed',
      ),
      throwsStateError,
    );
    expect(commitCalls, 1);
    expect(await alice.db.select(alice.db.messages).get(), isEmpty);
    expect(hub.sent, isEmpty);
  });

  test(
    'locked, wrong identity, call and nonwritable target fail before handoff',
    () async {
      for (final close in <void Function()>[
        () => gate.unlocked = false,
        () => gate.identity = 'other',
        () => gate.callActive = true,
        () => writable = false,
      ]) {
        gate.identity = 'alice';
        gate.unlocked = true;
        gate.callActive = false;
        writable = true;
        close();
        await expectLater(
          sender().send(payload: payload(), review: review(), chat: chat),
          throwsStateError,
        );
      }
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(intake.cleared, isEmpty);
    },
  );

  test(
    'cancel partial batch preserves committed message and discards remainder',
    () async {
      final p = payload(files: 1);
      intake.rows = [p];
      final service = sender(
        source: (_) async => throw StateError('file missing'),
      );
      await expectLater(
        service.send(
          payload: p,
          review: review(items: [0]),
          chat: chat,
        ),
        throwsStateError,
      );
      await sender().cancel(batchId);
      expect(intake.rows, isEmpty);
      expect((await alice.db.select(alice.db.messages).get()).length, 1);
      expect(await sender().cleanupCompleted(batchId), isTrue);
      await expectLater(
        sender().send(
          payload: p,
          review: review(items: [0]),
          chat: chat,
        ),
        throwsStateError,
      );
    },
  );

  test('share does not steal composer draft or active reply', () async {
    await chat.sendMessage('existing');
    final original = await alice.db.select(alice.db.messages).getSingle();
    chat.startReply(original);
    await chat.saveDraft('unfinished composer');
    await sender().send(payload: payload(), review: review(), chat: chat);
    final row = await (alice.db.select(
      alice.db.messages,
    )..where((m) => m.id.equals(original.id).not())).getSingle();
    expect(row.replyToId, isNull);
    expect(await chat.loadDraft(), 'unfinished composer');
    await chat.sendMessage('composer reply');
    final last = await (alice.db.select(
      alice.db.messages,
    )..where((m) => m.body.equals('composer reply'))).getSingle();
    expect(last.replyToId, original.id);
  });

  test(
    'business media prohibition remains enforced by ChatController',
    () async {
      await (alice.db.update(alice.db.conversations)
            ..where((c) => c.id.equals('bob')))
          .write(const ConversationsCompanion(organizationId: Value('org')));
      await expectLater(
        sender().send(
          payload: payload(text: '', files: 1),
          review: review(text: '', items: [0]),
          chat: chat,
        ),
        throwsA(isA<MediaNotAllowed>()),
      );
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(remote.created, isEmpty);
    },
  );

  test('caption-only file is one E2E message, not duplicate text', () async {
    final p = payload(text: 'my caption', files: 1);
    intake.rows = [p];
    final ids = await sender().send(
      payload: p,
      review: review(text: '', items: [0], caption: p.text),
      chat: chat,
    );
    expect(ids.length, 1);
    final decoded = await decrypt(hub.sent.single.$2);
    expect(decoded['media']['caption'], 'my caption');
  });

  test(
    'concurrent import and cancel cannot clear an in-flight batch',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final p = payload(text: '', files: 1);
      intake.rows = [p];
      final r = review(text: '', items: [0]);
      final first = sender(
        source: (item) async {
          entered.complete();
          await release.future;
          return open(item);
        },
      );
      final flow = first.send(payload: p, review: r, chat: chat);
      await entered.future.timeout(const Duration(seconds: 5));
      await expectLater(
        sender().send(payload: p, review: r, chat: chat),
        throwsStateError,
      );
      await expectLater(sender().cancel(batchId), throwsStateError);
      expect(intake.cleared, isEmpty);
      release.complete();
      await flow;
      expect(hub.sent.length, 1);
    },
  );

  test('restart rejects changed review after a partial import', () async {
    final p = payload(files: 1);
    intake.rows = [p];
    await expectLater(
      sender(source: (_) async => throw StateError('missing')).send(
        payload: p,
        review: review(items: [0]),
        chat: chat,
      ),
      throwsStateError,
    );
    await expectLater(
      sender().send(
        payload: p,
        review: review(text: 'changed', items: [0]),
        chat: chat,
      ),
      throwsStateError,
    );
    expect((await alice.db.select(alice.db.messages).get()).length, 1);
    expect(intake.cleared, isEmpty);
  });

  test('permission callback await cannot bridge a switched identity', () async {
    final checked = Completer<void>();
    final permission = Completer<bool>();
    final service = ShareSendService(
      database: alice.db,
      media: media,
      secrets: alice.secureStorage,
      intake: intake,
      gate: gate,
      identity: 'alice',
      canSend: (_) {
        checked.complete();
        return permission.future;
      },
    );
    final flow = service.send(payload: payload(), review: review(), chat: chat);
    final assertion = expectLater(flow, throwsStateError);
    await checked.future.timeout(const Duration(seconds: 5));
    gate.identity = 'other';
    permission.complete(true);
    await assertion;
    expect(await alice.db.select(alice.db.messages).get(), isEmpty);
    expect(hub.sent, isEmpty);
  });

  test(
    'reset waits for active import and prevents handoff to next identity',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final p = payload(text: '', files: 1);
      intake.rows = [p];
      final service = sender(
        source: (item) async {
          entered.complete();
          await release.future;
          return open(item);
        },
      );
      final flow = service.send(
        payload: p,
        review: review(text: '', items: [0]),
        chat: chat,
      );
      final assertion = expectLater(flow, throwsStateError);
      await entered.future.timeout(const Duration(seconds: 5));
      final reset = service.discardPending();
      expect(gate.canPresent, isFalse);
      release.complete();
      await assertion;
      await reset;
      expect(intake.rows, isEmpty);
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
      expect(
        await alice.secureStorage.read('ct_share_review:alice:$batchId'),
        isNull,
      );
    },
  );

  test(
    'expired partial receipts and private reviews are pruned without removing sent rows',
    () async {
      final p = payload(files: 1);
      intake.rows = [p];
      await expectLater(
        sender(source: (_) async => throw StateError('missing')).send(
          payload: p,
          review: review(items: [0]),
          chat: chat,
        ),
        throwsStateError,
      );
      final receiptRow = await (alice.db.select(
        alice.db.backupState,
      )..where((s) => s.key.like('share:receipt:%'))).getSingle();
      final reserved =
          (jsonDecode(receiptRow.value)['ids'] as List).last as String;
      final orphanFolder = MediaService.uploadFolder(reserved);
      store.put(orphanFolder, '0.bin', Uint8List.fromList([1, 2, 3]));
      await sender().pruneExpired(
        now: p.createdAt.add(const Duration(hours: 25)),
      );
      expect(await store.exists(orphanFolder, '0.bin'), isFalse);
      expect(
        await (alice.db.select(
          alice.db.backupState,
        )..where((s) => s.key.like('share:%'))).get(),
        isEmpty,
      );
      expect(
        await alice.secureStorage.read('ct_share_review:alice:$batchId'),
        isNull,
      );
      expect((await alice.db.select(alice.db.messages).get()).length, 1);
      expect(intake.rows, isEmpty);
    },
  );

  test(
    'runtime skips a completed draft after cleanup failure and respects calls',
    () async {
      final p = payload();
      intake.rows = [p];
      intake.failClear = true;
      await expectLater(
        sender().send(payload: p, review: review(), chat: chat),
        throwsStateError,
      );
      intake.failClear = false;
      var presentations = 0;
      final runtime = ShareRuntime(
        intake: intake,
        gate: gate,
        sender: sender(),
        present: (_) async {
          presentations++;
          return false;
        },
        onError: (e, s) => fail('$e'),
      );
      runtime.callChanged(true);
      runtime.start();
      await runtime.idle;
      expect(intake.rows, hasLength(1));
      expect(presentations, 0);
      runtime.callChanged(false);
      runtime.activate(onboarded: true, callActive: false);
      await runtime.idle;
      expect(intake.rows, isEmpty);
      expect(presentations, 0);
      expect(hub.sent.length, 1);
      await runtime.dispose();
    },
  );

  test(
    'native file source streams measured bytes and rejects changed size',
    () async {
      final dir = await Directory.systemTemp.createTemp('jay-share-runtime-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/item');
      await file.writeAsBytes([1, 2, 3]);
      SharedItem item(int size) => SharedItem(
        path: file.path,
        name: 'a.bin',
        size: size,
        mime: 'application/octet-stream',
      );
      final source = await ShareSendService.openNativeFile(item(3));
      expect(await source.openRead().expand((c) => c).toList(), [1, 2, 3]);
      await expectLater(
        ShareSendService.openNativeFile(item(4)),
        throwsStateError,
      );
      await file.writeAsBytes([1, 2, 3, 4]);
      await expectLater(source.openRead().drain<void>(), throwsStateError);
    },
  );

  test(
    'runtime starts closed, activates and rescans coalesced native hints',
    () async {
      gate.close();
      intake.rows = [payload()];
      var presentations = 0;
      final runtime = ShareRuntime(
        intake: intake,
        gate: gate,
        sender: sender(),
        onError: (e, s) => fail('$e'),
        present: (_) async {
          presentations++;
          return false;
        },
      );
      runtime.start();
      await runtime.idle;
      expect(intake.listings, 0);
      runtime.activate(onboarded: true, callActive: false);
      await runtime.idle;
      expect(presentations, 1);
      final listing = Completer<void>();
      intake.listingGate = listing.future;
      runtime.refresh();
      await Future<void>.value();
      intake.hints.add(null);
      listing.complete();
      await runtime.idle;
      expect(presentations, 3);
      runtime.close(paused: true);
      intake.hints.add(null);
      await runtime.idle;
      expect(presentations, 3);
      await runtime.dispose();
    },
  );

  test(
    'identity reset closes import and clears staged drafts before changing identity',
    () async {
      intake.rows = [payload()];
      final runtime = ShareRuntime(
        intake: intake,
        gate: gate,
        sender: sender(),
        present: (_) async => false,
        onError: (e, s) => fail('$e'),
      );
      await runtime.endSession(discardPending: true);
      expect(gate.canPresent, isFalse);
      expect(intake.rows, isEmpty);
      gate.identity = 'other';
      expect(await alice.db.select(alice.db.messages).get(), isEmpty);
    },
  );
}
