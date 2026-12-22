import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/media/media_auto_download.dart';
import 'package:calltype/features/media/media_auto_runtime.dart';
import 'package:calltype/features/media/media_service.dart';
import 'package:calltype/features/media/media_store_memory.dart';
import 'package:calltype/features/settings/account_deletion.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';
import 'media_auto_policy_test.dart' show policyInfo;
import 'media_fakes.dart';

class RecordingAutoMedia extends MediaService {
  RecordingAutoMedia({MemoryMediaStore? store})
    : super(remote: FakeMediaRemote(), store: store ?? MemoryMediaStore());
  final calls = <String>[];
  final local = <String>{};
  final called = Completer<void>();
  final signals = <String, Completer<void>>{};
  Future<void> requested(String id) => calls.contains(id)
      ? Future<void>.value()
      : (signals[id] ??= Completer<void>()).future.timeout(
          const Duration(seconds: 5),
        );
  @override
  bool? isLocal(MediaInfo info) => local.contains(info.id);
  @override
  Future<void> download(MediaInfo info, {bool automatic = false}) async {
    calls.add(info.id);
    signals.remove(info.id)?.complete();
    local.add(info.id);
    if (!called.isCompleted) called.complete();
  }
}

void main() {
  setUp(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  test(
    'committed inbox callback auto vs manual, duplicate delivery and background default',
    () async {
      final alice = await TestDevice.create('alice');
      final bob = await TestDevice.create('bob');
      final media = RecordingAutoMedia();
      final settings = MediaAutoSettingsStore(bob.db);
      final runtime = MediaAutoDownloadRuntime(
        db: bob.db,
        media: media,
        settings: settings,
        selfIdentity: () => bob.id,
      )..start();
      runtime.onLifecycle(AppLifecycleState.resumed);
      await runtime.scanRecent();
      await settings.setOverride(alice.id, MediaAutoOverride.auto);
      final seen = <Message>[];
      final acks = <String>[];
      final inbox = MessageInboxService(
        database: bob.db,
        sessionManager: bob.sessions,
        directory: () => bob.directory,
        incomingMessages: const Stream.empty(),
        acknowledge: (_, id) async => acks.add(id),
        onMediaStored: (row) {
          seen.add(row);
          runtime.onMediaStored(row);
        },
      );
      addTearDown(() async {
        await runtime.dispose();
        settings.dispose();
        await inbox.dispose();
        await alice.close();
        await bob.close();
      });
      await alice.sessions.initiateSession(bob.id, await bob.keyBundle());
      Future<Map<String, dynamic>> delivery(
        String messageId,
        MediaInfo info,
      ) async {
        final envelope = await alice.sessions.encryptMessage(
          bob.id,
          jsonEncode({
            'v': 1,
            'id': messageId,
            'groupId': null,
            'type': 'text',
            'body': 'photo',
            'media': info.toJson(),
            'createdAt': DateTime.now().toUtc().toIso8601String(),
          }),
        );
        return {
          'messageId': messageId,
          'senderId': alice.id,
          'groupId': null,
          'encryptedBody': base64Encode(utf8.encode(envelope)),
        };
      }

      final first = await delivery('auto-message', policyInfo());
      final outcome = await inbox.process(first);
      expect(outcome.result, InboxResult.stored);
      await media.called.future.timeout(const Duration(seconds: 5));
      expect(media.calls, [policyInfo().id]);
      expect(seen.single.id, 'auto-message');
      expect(
        (await (bob.db.select(
          bob.db.messages,
        )..where((m) => m.id.equals('auto-message'))).getSingle()).type,
        'media',
      );
      await inbox.process(first);
      expect(
        seen.length,
        1,
        reason: 'duplicates do not trigger the committed hook',
      );
      await settings.setOverride(alice.id, MediaAutoOverride.manual);
      await inbox.process(
        await delivery(
          'manual-message',
          policyInfo(id: '22222222-2222-4333-8444-555555555555'),
        ),
      );
      expect(seen.length, 2);
      expect(media.calls.length, 1);
      runtime.onLifecycle(AppLifecycleState.paused);
      await settings.setOverride(alice.id, MediaAutoOverride.auto);
      await inbox.process(
        await delivery(
          'background-message',
          policyInfo(id: '33333333-2222-4333-8444-555555555555'),
        ),
      );
      expect(
        media.calls.length,
        1,
        reason: 'foreground inbox does not download while paused',
      );
      expect(
        acks,
        containsAll(['auto-message', 'manual-message', 'background-message']),
      );
    },
  );

  test(
    'restore does not trigger a scan; reconnect only downloads recent eligible media',
    () async {
      final source = AppDatabase.forTesting(NativeDatabase.memory());
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final settings = MediaAutoSettingsStore(db);
      final media = RecordingAutoMedia();
      final now = DateTime.utc(2026, 12, 22);
      final runtime = MediaAutoDownloadRuntime(
        db: db,
        media: media,
        settings: settings,
        selfIdentity: () => 'self',
        now: () => now,
      )..start();
      addTearDown(() async {
        await runtime.dispose();
        settings.dispose();
        await source.close();
        await db.close();
      });
      runtime.onLifecycle(AppLifecycleState.resumed);
      await runtime.scanRecent();
      await source
          .into(source.conversations)
          .insert(ConversationsCompanion.insert(id: 'group', type: 'group'));
      for (final (id, age, mediaId) in [
        (
          'recent',
          const Duration(hours: 1),
          '11111111-2222-4333-8444-555555555555',
        ),
        (
          'old',
          const Duration(hours: 73),
          '22222222-2222-4333-8444-555555555555',
        ),
      ]) {
        await source
            .into(source.messages)
            .insert(
              MessagesCompanion.insert(
                id: id,
                conversationId: 'group',
                senderId: 'peer',
                createdAt: now.subtract(age),
                type: const Value('media'),
                body: Value(policyInfo(id: mediaId).encode()),
              ),
            );
      }
      await importBackup(
        db,
        jsonDecode(jsonEncode(await buildBackupData(source))),
      );
      await settings.load();
      expect(
        media.calls,
        isEmpty,
        reason: 'no messages-table auto watcher on import',
      );
      await runtime.scanRecent();
      await media.called.future.timeout(const Duration(seconds: 5));
      expect(media.calls, [policyInfo().id]);
      runtime.onLifecycle(AppLifecycleState.paused);
      await runtime.scanRecent();
      expect(media.calls.length, 1);
    },
  );

  for (final state in [AppLifecycleState.resumed, AppLifecycleState.paused]) {
    test(
      'delete then onboard in-process restores $state without lifecycle trip',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final settings = MediaAutoSettingsStore(db);
        final media = RecordingAutoMedia();
        final identity = ValueNotifier<String?>('old');
        final runtime = MediaAutoDownloadRuntime(
          db: db,
          media: media,
          settings: settings,
          selfIdentity: () => identity.value,
          identityChanges: identity,
        )..start();
        addTearDown(() async {
          await runtime.dispose();
          identity.dispose();
          settings.dispose();
          await db.close();
        });
        runtime.onLifecycle(AppLifecycleState.resumed);
        await runtime.scanRecent();
        await runtime.quiesceForWipe();
        await wipeDatabase(db);
        await media.deleteAllLocal();
        identity.value =
            null; // DeviceService.close after deleting the account.
        runtime.onLifecycle(state);
        runtime.onConnected();
        await runtime.scanRecent();
        expect(
          runtime.downloader.foreground,
          isFalse,
          reason: 'lifecycle/connect events cannot undo an identity wipe',
        );
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(id: 'new-group', type: 'group'),
            );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: 'new-message',
                conversationId: 'new-group',
                senderId: 'peer',
                createdAt: DateTime.now(),
                type: const Value('media'),
                body: Value(policyInfo().encode()),
              ),
            );
        identity.value =
            'new'; // Onboarding opens the new DeviceService directory.
        expect(
          runtime.downloader.foreground,
          state == AppLifecycleState.resumed,
        );
        await runtime.scanRecent();
        if (state == AppLifecycleState.paused) {
          expect(media.calls, isEmpty);
          runtime.onLifecycle(AppLifecycleState.resumed);
        }
        await media.requested(policyInfo().id);
        expect(media.calls, [policyInfo().id]);
        final row = await db.select(db.messages).getSingle();
        runtime.onMediaStored(row);
        await runtime.scanMessages([row]);
        expect(media.calls, [
          policyInfo().id,
        ], reason: 'inbox still deduplicates');
      },
    );
  }

  test('reconnect and chat scans skip session-evicted media', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final settings = MediaAutoSettingsStore(db);
    final store = MemoryMediaStore(autoBudgetBytes: 5);
    final media = RecordingAutoMedia(store: store);
    final a = policyInfo(size: 4);
    final b = policyInfo(id: '22222222-2222-4333-8444-555555555555', size: 4);
    expect(store.reserveAuto(a.id, a.size), isTrue);
    store.put(a.id, a.name, Uint8List(4));
    store.finishAuto(a.id, success: true);
    expect(store.reserveAuto(b.id, b.size), isTrue);
    store.put(b.id, b.name, Uint8List(4));
    store.finishAuto(b.id, success: true);
    media.local.add(b.id);
    final runtime = MediaAutoDownloadRuntime(
      db: db,
      media: media,
      settings: settings,
      selfIdentity: () => 'self',
    )..start();
    addTearDown(() async {
      await runtime.dispose();
      settings.dispose();
      await db.close();
    });
    await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(id: 'group', type: 'group'));
    for (final info in [a, b]) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: info.id,
              conversationId: 'group',
              senderId: 'peer',
              createdAt: DateTime.now(),
              type: const Value('media'),
              body: Value(info.encode()),
            ),
          );
    }
    runtime.onLifecycle(AppLifecycleState.resumed);
    for (var i = 0; i < 3; i++) {
      await runtime.scanRecent();
      await runtime.scanMessages(await db.select(db.messages).get());
      runtime.onLifecycle(AppLifecycleState.paused);
      runtime.onLifecycle(AppLifecycleState.resumed);
    }
    await runtime.scanRecent();
    expect(media.calls, isEmpty);
    final row = (await db.select(db.messages).get()).firstWhere(
      (m) => m.id == a.id,
    );
    expect(
      runtime.decisionFor(row, a, MediaConversationKind.group),
      MediaAutoDecision.manual,
    );
  });

  test(
    'manual unknown DM is excluded while own-device copy and space channel qualify',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final settings = MediaAutoSettingsStore(db);
      final media = RecordingAutoMedia();
      final runtime = MediaAutoDownloadRuntime(
        db: db,
        media: media,
        settings: settings,
        selfIdentity: () => 'self',
      )..start();
      addTearDown(() async {
        await runtime.dispose();
        settings.dispose();
        await db.close();
      });
      runtime.onLifecycle(AppLifecycleState.resumed);
      await runtime.scanRecent();
      await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(id: 'stranger', type: 'direct'),
          );
      await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              id: 'channel',
              type: 'group',
              spaceId: const Value('space'),
            ),
          );
      for (final (id, conversation, sender, mediaId) in [
        (
          'stranger-row',
          'stranger',
          'peer',
          '11111111-2222-4333-8444-555555555555',
        ),
        ('own-row', 'stranger', 'self', '22222222-2222-4333-8444-555555555555'),
        (
          'channel-row',
          'channel',
          'peer',
          '33333333-2222-4333-8444-555555555555',
        ),
      ]) {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: id,
                conversationId: conversation,
                senderId: sender,
                createdAt: DateTime.now(),
                type: const Value('media'),
                body: Value(policyInfo(id: mediaId).encode()),
              ),
            );
        await runtime.scanMessages(
          await (db.select(db.messages)..where((m) => m.id.equals(id))).get(),
        );
      }
      await media.called.future.timeout(const Duration(seconds: 5));
      await media.requested('33333333-2222-4333-8444-555555555555');
      await runtime.quiesceForWipe();
      expect(
        media.calls,
        isNot(contains('11111111-2222-4333-8444-555555555555')),
      );
      expect(media.calls, contains('22222222-2222-4333-8444-555555555555'));
    },
  );
}
