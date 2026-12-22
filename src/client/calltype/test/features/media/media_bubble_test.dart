import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/chat_media_scope.dart';
import 'package:calltype/features/media/media_gallery.dart';
import 'package:calltype/features/media/media_auto_download.dart';
import 'package:calltype/features/media/media_auto_runtime.dart';
import 'package:calltype/features/media/media_bubble.dart';
import 'package:calltype/features/media/media_message.dart';
import 'package:calltype/features/media/media_service.dart';
import 'package:calltype/features/media/media_store_memory.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';
import 'media_auto_policy_test.dart' show policyInfo;
import 'media_fakes.dart';

class _Chat extends ChangeNotifier implements ChatController {
  @override
  List<Message> messages = [];
  @override
  bool scopeLoaded = false;
  void load(List<Message> rows) {
    scopeLoaded = true;
    messages = rows;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Runtime extends MediaAutoDownloadRuntime {
  _Runtime({required super.db, required super.media, required super.settings})
    : super(selfIdentity: () => 'me');

  final scans = <List<String>>[];
  @override
  Future<void> scanMessages(Iterable<Message> messages) {
    scans.add(messages.map((m) => m.id).toList());
    return super.scanMessages(messages);
  }
}

void main() {
  late FakeMediaRemote remote;
  late MemoryMediaStore store;

  setUp(() {
    remote = FakeMediaRemote();
    store = MemoryMediaStore();
  });

  Future<MediaService> pump(
    WidgetTester tester,
    MediaInfo info, {
    bool web = false,
    DateTime Function()? now,
  }) async {
    final media = MediaService(remote: remote, store: store, web: web);
    await tester.pumpWidget(
      localizedApp(
        home: Scaffold(
          body: Center(
            child: MediaMessageContent(
              messageId: 'm1',
              info: info,
              media: media,
              sending: false,
              now: now ?? () => DateTime.utc(2026, 11, 8),
            ),
          ),
        ),
      ),
    );
    // The local-presence check resolves asynchronously.
    await tester.pump();
    await tester.pump();
    return media;
  }

  Future<(MediaInfo, Uint8List)> encrypted(
    WidgetTester tester,
    int size, {
    MediaKind kind = MediaKind.file,
    String name = 'notes.pdf',
    String mime = 'application/pdf',
    DateTime? expiresAt,
    int? durationMs,
    Uint8List? waveform,
  }) async => (await tester.runAsync(
    () => encryptForTest(
      Uint8List.fromList(List.generate(size, (i) => i & 0xff)),
      kind: kind,
      name: name,
      mime: mime,
      expiresAt: expiresAt,
      durationMs: durationMs,
      waveform: waveform,
    ),
  ))!;

  final download = find.byKey(const ValueKey('media-download'));

  testWidgets(
    'real image cache releases recycled photos and DPR keys after the last viewer',
    (t) async {
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      store = MemoryMediaStore(autoBudgetBytes: 2 * png.length);
      final media = MediaService(remote: remote, store: store, web: true);
      final a = policyInfo(id: 'a', size: png.length);
      final b = policyInfo(id: 'b', size: png.length);
      for (final info in [a, b]) {
        expect(store.reserveAuto(info.id, png.length), isTrue);
        store.put(info.id, info.name, Uint8List.fromList(png));
        store.finishAuto(info.id, success: true);
      }
      Future<void> show(List<MediaInfo> photos, double dpr) async {
        await t.pumpWidget(
          localizedApp(
            home: MediaQuery(
              data: MediaQueryData(devicePixelRatio: dpr),
              child: Scaffold(
                body: Row(
                  children: [
                    for (final info in photos)
                      MediaMessageContent(
                        messageId: info.id,
                        info: info,
                        media: media,
                        sending: false,
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
        await t.pump();
        await t.pump();
        await t.pump();
      }

      Future<Object> currentKey() async {
        final image = t.widget<Image>(
          find.byKey(const ValueKey('media-image')).first,
        );
        final key = await image.image.obtainKey(ImageConfiguration.empty);
        expect(imageCache.containsKey(key), isTrue);
        return key;
      }

      await show([a, a], 1);
      final first = await currentKey();
      await show([a], 1);
      expect(imageCache.containsKey(first), isTrue);
      await show([a], 2);
      final resized = await currentKey();
      expect(resized, isNot(first));
      expect(imageCache.statusForKey(first).untracked, isTrue);
      await show([b], 2);
      final second = await currentKey();
      expect(imageCache.statusForKey(resized).untracked, isTrue);
      expect(store.reserveAuto('c', png.length), isTrue);
      expect(store.bytesOf(a.id, a.name), isNull);
      expect(imageCache.containsKey(second), isTrue);
      await show([], 2);
      expect(imageCache.statusForKey(second).untracked, isTrue);
      expect(store.reserveAuto('d', png.length), isTrue);
      expect(store.bytesOf(b.id, b.name), isNull);
      await show([a, b], 2);
      expect(download, findsNWidgets(2));
    },
  );

  for (final empty in [true, false]) {
    testWidgets(
      'mounted chat (initially empty: $empty) scans once, ignores restore and handles live media',
      (tester) async {
        final (info, blob) = await encrypted(
          tester,
          100,
          kind: MediaKind.image,
          name: 'photo.jpg',
          mime: 'image/jpeg',
        );
        remote.blobs[info.id] = blob;
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final chat = _Chat();
        final settings = MediaAutoSettingsStore(db);
        final media = MediaService(remote: remote, store: store);
        final runtime = _Runtime(db: db, media: media, settings: settings)
          ..start();
        runtime.downloader.setForeground(true);
        final row = Message(
          id: 'late',
          senderId: 'peer',
          conversationId: 'chat',
          type: 'media',
          body: info.encode(),
          status: 'read',
          forwarded: false,
          deleted: false,
          createdAt: DateTime.now().toUtc(),
        );
        final (liveInfo, liveBlob) = (await tester.runAsync(
          () => encryptForTest(
            Uint8List(20),
            id: '22222222-2222-4333-8444-555555555555',
            kind: MediaKind.image,
            mime: 'image/jpeg',
            name: 'live.jpg',
          ),
        ))!;
        remote.blobs[liveInfo.id] = liveBlob;
        final live = row.copyWith(id: 'live', body: Value(liveInfo.encode()));
        final restored = row.copyWith(
          id: 'restored',
          body: Value(
            policyInfo(id: '33333333-2222-4333-8444-555555555555').encode(),
          ),
        );
        await tester.runAsync(() async {
          await db
              .into(db.conversations)
              .insert(ConversationsCompanion.insert(id: 'chat', type: 'group'));
          if (!empty) await db.into(db.messages).insert(row);
        });
        late MediaGallerySource source;
        Widget scope(_Chat controller) =>
            Provider<MediaAutoDownloadRuntime>.value(
              value: runtime,
              child: ChatMediaScope(
                controller: controller,
                child: Builder(
                  builder: (context) {
                    source = context.read<MediaGallerySource>();
                    return const SizedBox();
                  },
                ),
              ),
            );
        await tester.pumpWidget(scope(chat));
        expect(runtime.scans, isEmpty);
        expect(source.items, isEmpty);
        expect(remote.downloads, 0);
        Future<void> waitForDownload(
          MediaInfo target,
          VoidCallback trigger,
        ) async {
          final ready = Completer<void>();
          void check() {
            if (media.isLocal(target) == true && !ready.isCompleted) {
              ready.complete();
            }
          }

          media.addListener(check);
          trigger();
          await ready.future.timeout(const Duration(seconds: 5));
          media.removeListener(check);
        }

        final initial = [if (!empty) row];
        await tester.runAsync(() async {
          if (empty) {
            chat.load(initial);
          } else {
            await waitForDownload(info, () => chat.load(initial));
          }
          expect(runtime.scans, [
            [if (!empty) 'late'],
          ]);
          await db.into(db.messages).insert(restored);
          chat.load([restored, ...initial]);
          expect(source.items.map((i) => i.messageId), contains('restored'));
          expect(runtime.scans, hasLength(1));
          expect(remote.downloads, empty ? 0 : 1);
          await db.into(db.messages).insert(live);
          chat.load([live, restored, ...initial]);
          await waitForDownload(liveInfo, () => runtime.onMediaStored(live));
        });
        expect(runtime.scans, [
          [if (!empty) 'late'],
          ['live'],
        ]);
        expect(remote.downloads, empty ? 1 : 2);
        final replacement = _Chat()..load([]);
        await tester.pumpWidget(scope(replacement));
        expect(runtime.scans, hasLength(3));
        chat.load([row]);
        expect(source.items, isEmpty);
        replacement.load([restored]);
        expect(source.items.single.messageId, 'restored');
        expect(runtime.scans, hasLength(3));
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          await runtime.dispose();
          replacement.dispose();
          chat.dispose();
          settings.dispose();
          await db.close();
        });
      },
    );
  }

  for (final manual in [true, false]) {
    testWidgets('chat scan with Manual = $manual and automatic inbox hook', (
      tester,
    ) async {
      final (info, blob) = await encrypted(
        tester,
        2000,
        kind: MediaKind.image,
        mime: 'image/jpeg',
        name: 'photo.jpg',
      );
      remote.blobs[info.id] = blob;
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final settings = MediaAutoSettingsStore(db);
      final media = MediaService(remote: remote, store: store, web: true);
      final runtime = MediaAutoDownloadRuntime(
        db: db,
        media: media,
        settings: settings,
        selfIdentity: () => 'me',
      )..start();
      final queue = runtime.downloader;
      final row = Message(
        id: 'm1',
        senderId: 'peer',
        conversationId: 'chat',
        type: 'media',
        body: info.encode(),
        status: 'read',
        forwarded: false,
        deleted: false,
        createdAt: DateTime.now().toUtc(),
      );
      await tester.runAsync(() async {
        await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(id: 'chat', type: 'group'));
        await db.into(db.messages).insert(row);
        if (manual) {
          await settings.setOverride('chat', MediaAutoOverride.manual);
        }
      });
      Widget bubble() => MultiProvider(
        providers: [
          Provider.value(value: runtime),
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: queue),
        ],
        child: localizedApp(
          home: Scaffold(
            body: MediaMessageContent(
              messageId: 'm1',
              info: info,
              media: media,
              sending: false,
              row: row,
              conversation: MediaConversationKind.group,
            ),
          ),
        ),
      );
      await tester.pumpWidget(bubble());
      await tester.pump();
      expect(find.text('photo.jpg'), findsOneWidget);
      expect(find.text('2.0 KB'), findsOneWidget);
      expect(find.textContaining('Available until'), findsOneWidget);
      if (manual) {
        queue.setForeground(true);
        await tester.runAsync(() => runtime.scanMessages([row]));
        expect(remote.downloads, 0);
        expect(download, findsOneWidget);
      } else {
        queue.enqueue(info);
        await tester.pump();
        expect(find.text(l10nEn.mediaWaiting), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('media-cancel')));
        await tester.pump();
        expect(queue.cancelledForSession(info.id), isTrue);
        expect(download, findsOneWidget);
        await tester.runAsync(() async {
          await queue.clear();
          queue.setForeground(true);
          final ready = Completer<void>();
          media.addListener(() {
            if (media.isLocal(info) == true && !ready.isCompleted) {
              ready.complete();
            }
          });
          runtime.onMediaStored(row);
          await ready.future.timeout(const Duration(seconds: 5));
        });
        await tester.pump();
        await tester.pump();
        expect(remote.downloads, 1);
        expect(find.byKey(const ValueKey('media-downloaded')), findsOneWidget);
        expect(store.canAutoDownload('next', store.autoBudgetBytes), isFalse);
        await tester.pumpWidget(const SizedBox());
        expect(store.reserveAuto('next', store.autoBudgetBytes), isTrue);
        await tester.pumpWidget(bubble());
        await tester.pump();
        expect(download, findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        await runtime.dispose();
        settings.dispose();
        await db.close();
      });
    });
  }

  testWidgets('failed request offers Retry', (tester) async {
    final (info, blob) = await encrypted(tester, 100);
    remote
      ..blobs[info.id] = blob
      ..failAfterBytes = 0;
    await pump(tester, info);
    await tester.tap(download);
    await tester.pump();
    await tester.pump();
    expect(find.text(l10nEn.mediaDownloadFailed), findsOneWidget);
    expect(find.byKey(const ValueKey('media-retry')), findsOneWidget);
  });

  testWidgets('tap: downloading with progress and Cancel, then downloaded '
      'with Open and Save', (tester) async {
    final (info, blob) = await encrypted(tester, 200 * 1000);
    remote
      ..blobs[info.id] = blob
      ..downloadGate = Completer<void>();
    await pump(tester, info);
    await tester.tap(download);
    await tester.pump();
    await tester.pump();
    expect(remote.downloads, 1);
    expect(find.byKey(const ValueKey('media-downloading')), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byKey(const ValueKey('media-cancel')), findsOneWidget);
    remote.downloadGate!.complete();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('media-downloaded')), findsOneWidget);
    expect(find.byKey(const ValueKey('media-open')), findsOneWidget);
    expect(find.byKey(const ValueKey('media-save')), findsOneWidget);
    expect(store.bytesOf(info.id, info.name), hasLength(200 * 1000));
  });

  testWidgets('expired: no button, "Media expired"', (tester) async {
    final (info, _) = await encrypted(
      tester,
      10,
      expiresAt: DateTime.utc(2026, 11, 1),
    );
    await pump(tester, info);
    expect(find.byKey(const ValueKey('media-expired')), findsOneWidget);
    expect(find.text(l10nEn.mediaExpired), findsOneWidget);
    expect(download, findsNothing);
  });

  testWidgets('the server copy is gone (404) -> expired', (tester) async {
    final (info, _) = await encrypted(tester, 10);
    final media = await pump(tester, info);
    await tester.tap(download);
    await tester.pump();
    await tester.pump();
    final queue = MediaAutoDownloader(media: media)..enqueue(info);
    expect(queue.queuedCount, 0);
    queue.dispose();
    expect(find.text(l10nEn.mediaExpired), findsOneWidget);
  });

  testWidgets('a tampered blob -> "File is damaged" with Retry', (
    tester,
  ) async {
    final (info, blob) = await encrypted(tester, 100);
    blob[5] ^= 1;
    remote.blobs[info.id] = blob;
    final media = await pump(tester, info);
    await tester.tap(download);
    await tester.pump();
    await tester.pump();
    final queue = MediaAutoDownloader(media: media)..enqueue(info);
    expect(queue.queuedCount, 0);
    queue.dispose();
    expect(find.text(l10nEn.mediaDamaged), findsOneWidget);
    expect(find.byKey(const ValueKey('media-retry')), findsOneWidget);
    expect(await store.exists(info.id, info.name), isFalse);
  });

  testWidgets('voice before download: waveform and duration from the '
      'message; after download the inline player', (tester) async {
    final (info, blob) = await encrypted(
      tester,
      500,
      kind: MediaKind.voice,
      name: 'voice.m4a',
      mime: 'audio/mp4',
      durationMs: 12000,
      waveform: Uint8List.fromList(List.filled(64, 200)),
    );
    remote.blobs[info.id] = blob;
    await pump(tester, info);
    expect(find.byType(WaveformBars), findsOneWidget);
    expect(find.text('500 B · 0:12'), findsOneWidget);
    expect(find.byType(AudioMessagePlayer), findsNothing);
    await tester.tap(download);
    await tester.pump();
    await tester.pump();
    expect(find.byType(AudioMessagePlayer), findsOneWidget);
    expect(find.byKey(const ValueKey('media-audio-speed')), findsOneWidget);
    expect(find.text('1×'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('media-audio-speed')));
    await tester.pump();
    expect(find.text('1.5×'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('media-audio-speed')));
    await tester.pump();
    expect(find.text('2×'), findsOneWidget);
  });

  testWidgets('web: a file over 512 MiB says so instead of downloading', (
    tester,
  ) async {
    final (small, _) = await encrypted(tester, 10);
    final huge = MediaInfo.tryParse({
      ...small.toJson(),
      'size': mediaMaxBytesWeb + 1,
    })!;
    await pump(tester, huge, web: true);
    expect(find.text(l10nEn.mediaTooLargeForWeb), findsOneWidget);
    expect(download, findsNothing);
  });

  testWidgets('an own upload shows its progress and Cancel', (tester) async {
    final (info, _) = await encrypted(tester, 10);
    final draft = MediaInfo.tryParse(
      {...info.toJson(), 'id': ''}..remove('expiresAt'),
      draft: true,
    )!;
    final media = MediaService(remote: remote, store: store, web: false);
    var cancelled = 0;
    await tester.pumpWidget(
      localizedApp(
        home: Scaffold(
          body: MediaMessageContent(
            messageId: 'm1',
            info: draft,
            media: media,
            sending: true,
            onCancelUpload: () => cancelled++,
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('media-uploading')), findsOneWidget);
    expect(find.text(l10nEn.mediaUploading(0)), findsOneWidget);
    expect(download, findsNothing);
    expect(cancelled, 0);
  });
}
