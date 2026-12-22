import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/attachment.dart';
import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/chat/image_attachment.dart';
import 'package:provider/provider.dart';
import '../../helpers/fake_attachment_media.dart';
import 'package:calltype/features/media/media_gallery.dart';
import 'package:calltype/features/media/media_auto_download.dart';
import 'package:calltype/features/media/object_url_video_controller.dart';
import 'package:calltype/features/media/media_gallery_screen.dart';
import 'package:calltype/features/media/media_service.dart';
import 'package:calltype/features/media/media_store_memory.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';
import 'media_auto_policy_test.dart' show policyInfo;
import 'media_fakes.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);
Message _row(int i) => Message(
  id: '$i',
  conversationId: 'chat',
  senderId: 'peer',
  type: 'file',
  status: 'read',
  forwarded: false,
  deleted: false,
  createdAt: DateTime.utc(2026, 1, i),
  body: Attachment(name: '$i.png', bytes: _png, caption: 'caption $i').encode(),
);
RelayMediaItem _relay(int i, {bool video = false, bool expired = false}) =>
    RelayMediaItem(
      messageId: '$i',
      senderId: 'peer',
      createdAt: DateTime.utc(2026),
      info: policyInfo(
        id: '$i',
        kind: video ? MediaKind.video : MediaKind.image,
        expiresAt: expired ? DateTime.utc(2020) : null,
      ),
    );

class _Media extends MediaService {
  _Media()
    : super(remote: FakeMediaRemote(), store: MemoryMediaStore(), web: true);
  final local = <String>{};
  final calls = <(String, bool)>[];
  final pins = <String>{};
  bool budget = true;
  @override
  bool? isLocal(MediaInfo info) =>
      pending.contains(info.id) ? null : local.contains(info.id);
  final pending = <String>{};
  MediaProgress? progress;
  @override
  MediaProgress? downloadOf(String id) => progress;
  void resolve(String id) {
    pending.remove(id);
    notifyListeners();
  }

  @override
  Future<Uint8List?> bytesOf(MediaInfo info) async => _png;
  @override
  bool canAutoDownload(MediaInfo info) => budget;
  @override
  Future<void> download(MediaInfo info, {bool automatic = false}) async {
    calls.add((info.id, automatic));
  }

  @override
  void setDisplayed(MediaInfo info, bool displayed) {
    expect(displayed ? pins.add(info.id) : pins.remove(info.id), isTrue);
    expect(pins.length, lessThanOrEqualTo(3));
  }
}

class _Player extends ObjectUrlVideoController {
  _Player(this.log, this.fail, this.wait, String url, List<String> revoked)
    : super(url, revoked.add);
  final Future<void>? wait;
  final List<String> log;
  final bool fail;
  @override
  Future<void> initialize() async {
    log.add('init');
    if (wait != null) {
      await wait;
      return;
    }
    if (fail) throw StateError('init');
    value = value.copyWith(
      isInitialized: true,
      duration: const Duration(seconds: 10),
    );
  }

  @override
  Future<void> play() async {
    log.add('play');
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    log.add('pause');
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> dispose() async {
    log.add('dispose');
    await super.dispose();
  }
}

void main() {
  late _Media media;
  late MediaAutoDownloader queue;
  late List<String> log;
  late List<String> created, revoked;
  setUp(() {
    media = _Media();
    log = [];
    created = [];
    revoked = [];
  });
  Future<void> open(
    WidgetTester t,
    MediaGallerySource source, {
    int index = 0,
    bool rtl = false,
    bool fail = false,
    Future<void>? wait,
    TargetPlatform? platform,
    MediaService? service,
  }) async {
    queue = MediaAutoDownloader(media: service ?? media, foreground: true);
    addTearDown(queue.dispose);
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      source.dispose();
    });
    await t.pumpWidget(
      localizedApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.push(
              context,
              PageRouteBuilder<void>(
                transitionDuration: Duration.zero,
                reverseTransitionDuration: Duration.zero,
                pageBuilder: (_, _, _) => Directionality(
                  textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
                  child: ChangeNotifierProvider.value(
                    value: queue,
                    child: MediaGalleryScreen(
                      initial: source.items[index],
                      gallery: GalleryContext(
                        service ?? media,
                        (_) => 'Alex',
                        source: source,
                      ),
                      videoFactory: ({path, bytes, required mime}) {
                        final url = 'blob:video-${created.length}';
                        created.add(url);
                        return _Player(log, fail, wait, url, revoked);
                      },
                    ),
                  ),
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await t.tap(find.text('open'));
    await t.pump();
    await t.pump();
  }

  Future<void> key(WidgetTester t, LogicalKeyboardKey key) async {
    await t.sendKeyEvent(key);
    await t.pump();
    await t.pump();
  }

  testWidgets(
    'inline tap captures the source and actions follow the selected image',
    (t) async {
      final attachments = FakeMedia();
      final original = AttachmentMedia.instance;
      AttachmentMedia.instance = attachments;
      addTearDown(() => AttachmentMedia.instance = original);
      final source = MediaGallerySource([_row(1), _row(2)]);
      addTearDown(source.dispose);
      final tapped = source.items.last as InlineImageItem;
      await t.pumpWidget(
        localizedApp(
          home: ChangeNotifierProvider.value(
            value: source,
            child: Center(
              child: SizedBox.square(
                dimension: 120,
                child: ImageAttachmentThumbnail(
                  messageId: tapped.messageId,
                  attachment: tapped.attachment,
                  fallback: const Icon(Icons.error),
                ),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.byType(ImageAttachmentThumbnail));
      await t.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await t.tap(find.byTooltip(l10nEn.commonSave));
      await t.pump();
      expect(attachments.galleryWrites, ['2.png']);
      await key(t, LogicalKeyboardKey.home);
      await t.tap(find.byTooltip(l10nEn.commonShare));
      await t.pump();
      expect(attachments.shares, ['1.png']);
    },
  );
  testWidgets('initial page, keyboard bounds, semantics and live edits', (
    t,
  ) async {
    final source = MediaGallerySource([_row(1), _row(2), _row(3)]);
    await open(t, source, index: 1, platform: TargetPlatform.windows);
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.textContaining('Alex'), findsOneWidget);
    expect(find.text('caption 2'), findsOneWidget);
    expect(find.bySemanticsLabel('Next page'), findsOneWidget);
    await t.tap(find.byTooltip('Previous page'));
    await t.pump();
    expect(find.text('1.png'), findsOneWidget);
    await key(t, LogicalKeyboardKey.arrowLeft);
    expect(find.text('1 / 3'), findsOneWidget);
    await key(t, LogicalKeyboardKey.end);
    await key(t, LogicalKeyboardKey.pageDown);
    expect(find.text('3 / 3'), findsOneWidget);
    await key(t, LogicalKeyboardKey.home);
    await key(t, LogicalKeyboardKey.arrowRight);
    expect(find.text('2 / 3'), findsOneWidget);
    final controller = t.widget<PageView>(find.byType(PageView)).controller;
    source.updateMessages([_row(0), _row(1), _row(2), _row(3)]);
    await t.pump();
    expect(find.text('2 / 4'), findsOneWidget);
    expect(
      t.widget<PageView>(find.byType(PageView)).controller,
      same(controller),
    );
    expect(controller!.page, 1);
    source.updateMessages([_row(2), _row(3)]);
    await t.pump();
    expect(find.text('2.png'), findsOneWidget);
    expect(controller.page, 0);
    source.updateMessages([_row(3)]);
    await t.pump();
    expect(find.text('3.png'), findsOneWidget);
    source.updateMessages([]);
    await t.pump();
    expect(find.text(l10nEn.mediaGalleryEmpty), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
  testWidgets('RTL mirrors both keys, mobile hides edges, Escape closes', (
    t,
  ) async {
    await open(t, MediaGallerySource([_row(1), _row(2)]), rtl: true);
    expect(find.byTooltip('Next page'), findsNothing);
    await key(t, LogicalKeyboardKey.pageUp);
    expect(find.text('2 / 2'), findsOneWidget);
    await key(t, LogicalKeyboardKey.arrowRight);
    expect(find.text('1 / 2'), findsOneWidget);
    await key(t, LogicalKeyboardKey.escape);
    expect(find.byType(MediaGalleryScreen), findsNothing);
  });
  testWidgets('double tap locks swipe, keyboard resets zoom and fling works', (
    t,
  ) async {
    await open(t, MediaGallerySource([_row(1), _row(2), _row(3)]));
    final view = find.byType(PageView);
    await t.tap(view);
    await t.pump(const Duration(milliseconds: 80));
    await t.tap(view);
    await t.pump();
    expect(
      t.widget<PageView>(view).physics,
      isA<NeverScrollableScrollPhysics>(),
    );
    await t.fling(view, const Offset(-620, 0), 1200);
    await t.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    await key(t, LogicalKeyboardKey.pageDown);
    expect(t.widget<PageView>(view).physics, isNull);
    await t.fling(view, const Offset(-620, 0), 1200);
    await t.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
  });
  testWidgets(
    'Manual chat dwell, leave, expired, budget and explicit download',
    (t) async {
      await open(
        t,
        MediaGallerySource.fromItems([
          _relay(1),
          _relay(2, video: true),
          _relay(3, expired: true),
          _relay(4),
        ]),
      );
      await t.pump(const Duration(milliseconds: 299));
      expect(media.calls, isEmpty);
      await key(t, LogicalKeyboardKey.arrowRight);
      await t.pump(const Duration(seconds: 1));
      expect(media.calls, isEmpty);
      await key(t, LogicalKeyboardKey.arrowRight);
      await t.pump(const Duration(seconds: 1));
      expect(find.text(l10nEn.mediaExpired), findsOneWidget);
      expect(media.calls, isEmpty);
      await key(t, LogicalKeyboardKey.home);
      await t.pump(const Duration(milliseconds: 300));
      expect(media.calls, [('1', true)]);
      media.budget = false;
      await key(t, LogicalKeyboardKey.end);
      await t.pump(const Duration(milliseconds: 300));
      expect(media.calls, hasLength(1));
      await t.tap(find.text(l10nEn.mediaDownload));
      await t.pump();
      expect(media.calls.last, ('4', false));
    },
  );
  testWidgets(
    'dwells share two slots, withdraw stale pages and preserve manual promotion',
    (t) async {
      final remote = FakeMediaRemote()..downloadGate = Completer<void>();
      final store = MemoryMediaStore();
      final service = MediaService(remote: remote, store: store, web: true);
      final items = <RelayMediaItem>[];
      for (var i = 1; i <= 5; i++) {
        final (info, blob) = (await t.runAsync(
          () => encryptForTest(
            Uint8List(100000),
            id: '11111111-2222-4333-8444-55555555555$i',
            kind: MediaKind.image,
            name: 'photo.png',
            mime: 'image/png',
          ),
        ))!;
        remote.blobs[info.id] = blob;
        items.add(
          RelayMediaItem(
            messageId: '$i',
            senderId: 'peer',
            createdAt: DateTime.utc(2026),
            info: info,
          ),
        );
      }
      await open(t, MediaGallerySource.fromItems(items), service: service);
      const dwell = Duration(milliseconds: 300);
      await t.pump(dwell);
      for (var i = 2; i <= 4; i++) {
        await key(t, LogicalKeyboardKey.arrowRight);
        await t.pump(dwell);
      }
      expect(remote.downloads, 2);
      expect(queue.activeCount, 2);
      expect(queue.queuedCount, 1);
      expect(queue.isWaiting(items[3].info.id), isTrue);
      final promoted = service.download(items.first.info);
      queue.setForeground(false);
      remote.downloadGate!.complete();
      await t.pump();
      await promoted;
      expect(service.isLocal(items.first.info), isTrue);
      expect(service.isLocal(items[1].info), isFalse);
      await key(t, LogicalKeyboardKey.end);
      await t.pump(dwell);
      expect(remote.downloads, 2);
      expect(queue.queuedCount, 1);
      queue.setForeground(true);
      await t.pump();
      expect(remote.downloads, 3);
      expect(service.isLocal(items.last.info), isTrue);
      queue.setForeground(false);
      await key(t, LogicalKeyboardKey.arrowLeft);
      await t.pump(dwell);
      expect(queue.queuedCount, 1);
      await key(t, LogicalKeyboardKey.escape);
      expect(queue.queuedCount, 0);
      queue.setForeground(true);
      await t.pump();
      expect(remote.downloads, 3);
    },
  );

  testWidgets(
    'dwell can revisit an evicted image while policy remains suppressed',
    (t) async {
      final remote = FakeMediaRemote();
      final store = MemoryMediaStore(autoBudgetBytes: 1024);
      final item = _relay(1);
      store.reserveAuto(item.info.id, 1024);
      store.finishAuto(item.info.id, success: true);
      store.reserveAuto('other', 1024);
      store.finishAuto('other', success: true);
      final service = MediaService(remote: remote, store: store, web: true);
      expect(service.canScheduleAutoDownload(item.info), isFalse);
      await open(t, MediaGallerySource.fromItems([item]), service: service);
      await t.pump(const Duration(milliseconds: 300));
      expect(remote.downloads, 1);
    },
  );

  testWidgets('local image window holds three pins and releases on pop', (
    t,
  ) async {
    media.local.addAll(['1', '2', '3', '4', '5']);
    await open(
      t,
      MediaGallerySource.fromItems([for (var i = 1; i <= 5; i++) _relay(i)]),
      index: 1,
    );
    expect(media.pins, {'1', '2', '3'});
    await key(t, LogicalKeyboardKey.arrowRight);
    expect(media.pins, {'2', '3', '4'});
    await key(t, LogicalKeyboardKey.escape);
    expect(media.pins, isEmpty);
  });
  testWidgets(
    'only tapped video autoplays, Space plays, leave and pop release',
    (t) async {
      media.local.addAll(['1', '2']);
      await open(
        t,
        MediaGallerySource.fromItems([
          _relay(1, video: true),
          _relay(2, video: true),
        ]),
      );
      expect(log, ['init', 'play']);
      expect(revoked, isEmpty);
      await key(t, LogicalKeyboardKey.arrowRight);
      expect(log, ['init', 'play', 'pause', 'dispose']);
      expect(revoked, [created.single]);
      await key(t, LogicalKeyboardKey.space);
      expect(log.last, 'play');
      await key(t, LogicalKeyboardKey.escape);
      expect(created, hasLength(2));
      expect(revoked, created);
      expect(log, [
        'init',
        'play',
        'pause',
        'dispose',
        'init',
        'play',
        'pause',
        'dispose',
      ]);
    },
  );
  testWidgets(
    'failed player initialization disposes and shows a retry action',
    (t) async {
      media.local.add('1');
      await open(
        t,
        MediaGallerySource.fromItems([_relay(1, video: true)]),
        fail: true,
      );
      expect(log, ['init', 'pause', 'dispose']);
      expect(revoked, [created.single]);
      expect(find.text(l10nEn.mediaPlaybackFailed), findsOneWidget);
      expect(find.text(l10nEn.mediaPlay), findsOneWidget);
    },
  );
  testWidgets('superseded initialization releases the URL exactly once', (
    t,
  ) async {
    final ready = Completer<void>();
    media.local.add('1');
    await open(
      t,
      MediaGallerySource.fromItems([_relay(1, video: true), _relay(2)]),
      wait: ready.future,
    );
    expect(log, ['init']);
    await key(t, LogicalKeyboardKey.end);
    expect(revoked, [created.single]);
    ready.complete();
    await key(t, LogicalKeyboardKey.escape);
    expect(log, ['init', 'pause', 'dispose']);
    expect(revoked, [created.single]);
  });

  for (final outcome in [
    'missing',
    'local',
    'expired',
    'damaged',
    'running',
    'leave',
    'pop',
  ]) {
    testWidgets('lookup resolves after image dwell: $outcome', (t) async {
      media.pending.add('1');
      await open(
        t,
        MediaGallerySource.fromItems([_relay(1), _relay(2, video: true)]),
      );
      await t.pump(const Duration(milliseconds: 450));
      expect(media.calls, isEmpty);
      switch (outcome) {
        case 'local':
          media.local.add('1');
        case 'expired':
          media.progress = const MediaProgress(MediaPhase.expired);
        case 'damaged':
          media.progress = const MediaProgress(MediaPhase.damaged);
        case 'running':
          media.progress = const MediaProgress(MediaPhase.downloading, 0);
        case 'leave':
          await key(t, LogicalKeyboardKey.end);
        case 'pop':
          await key(t, LogicalKeyboardKey.escape);
      }
      media.resolve('1');
      await t.pump();
      expect(media.calls, [if (outcome == 'missing') ('1', true)]);
      media.progress = null;
      media.resolve('1');
      await t.pump(const Duration(seconds: 1));
      expect(media.calls, [if (outcome == 'missing') ('1', true)]);
    });
  }
  testWidgets('closing the gallery cancels pending image intent', (t) async {
    await open(t, MediaGallerySource.fromItems([_relay(1)]));
    await key(t, LogicalKeyboardKey.escape);
    await t.pump(const Duration(seconds: 1));
    expect(media.calls, isEmpty);
  });
  testWidgets('Windows uses the system player', (t) async {
    media.local.add('1');
    await open(
      t,
      MediaGallerySource.fromItems([_relay(1, video: true)]),
      platform: TargetPlatform.windows,
    );
    expect(find.text(l10nEn.mediaSystemPlayer), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
    expect(log, isEmpty);
  });
}
