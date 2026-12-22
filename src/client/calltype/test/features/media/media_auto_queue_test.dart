import 'dart:async';
import 'dart:typed_data';

import 'package:calltype/features/media/media_auto_download.dart';
import 'package:calltype/features/media/media_service.dart';
import 'package:calltype/features/media/media_store_memory.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/network/media_api.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'media_auto_policy_test.dart' show policyInfo;
import 'media_fakes.dart';

class QueueMedia extends MediaService {
  QueueMedia() : super(remote: FakeMediaRemote(), store: MemoryMediaStore());
  final calls = <String>[];
  final gates = <String, Completer<void>>{};
  final phases = <String, MediaPhase>{};
  final local = <String>{};
  final cancelled = <String>[];
  int cancellations = 0;
  MediaPhase? result;

  @override
  bool? isLocal(MediaInfo info) => local.contains(info.id);
  @override
  MediaProgress? downloadOf(String id) =>
      phases[id] == null ? null : MediaProgress(phases[id]!);
  @override
  Future<void> download(MediaInfo info, {bool automatic = false}) async {
    calls.add(info.id);
    phases[info.id] = MediaPhase.downloading;
    await (gates[info.id] ??= Completer<void>()).future;
    gates.remove(info.id);
    if (cancelled.contains(info.id)) {
      cancelled.remove(info.id);
      phases.remove(info.id);
      return;
    }
    if (result case final phase?) {
      phases[info.id] = phase;
    } else {
      phases.remove(info.id);
      local.add(info.id);
    }
  }

  @override
  void cancelDownload(String id) {
    cancellations++;
    cancelled.add(id);
    gates[id]?.complete();
  }

  @override
  Future<void> waitForDownload(String id) =>
      gates[id]?.future ?? Future.value();
  void finish(String id) => gates[id]!.complete();
}

/// A gate at relay entry makes ownership assertions independent of wall time.
class OwnershipRemote extends FakeMediaRemote {
  final entered = Completer<void>();
  final release = Completer<void>();
  CancelToken? token;

  @override
  Future<MediaDownload> download(
    String id, {
    int from = 0,
    CancelToken? cancel,
  }) async {
    token = cancel;
    entered.complete();
    await release.future;
    return super.download(id, from: from, cancel: cancel);
  }
}

void main() {
  for (final manualFirst in [true, false]) {
    for (final action in ['pause', 'preference', 'cancel', 'dispose']) {
      test('manual first=$manualFirst survives scheduler $action', () async {
        final remote = OwnershipRemote();
        final store = MemoryMediaStore(autoBudgetBytes: 8);
        final media = MediaService(remote: remote, store: store);
        final (info, blob) = await encryptForTest(Uint8List(4));
        remote.blobs[info.id] = blob;
        final queue = MediaAutoDownloader(media: media, foreground: true);
        var allowed = true;
        late Future<void> manual;
        if (manualFirst) {
          manual = media.download(info);
          await remote.entered.future.timeout(const Duration(seconds: 5));
          queue.enqueue(info, allowed: () => allowed);
        } else {
          queue.enqueue(info, allowed: () => allowed);
          await remote.entered.future.timeout(const Duration(seconds: 5));
          manual = media.download(info); // Promote the existing automatic job.
        }
        switch (action) {
          case 'pause':
            queue.setForeground(false);
          case 'preference':
            allowed = false;
            queue.recheck();
          case 'cancel':
            queue.cancel(info.id);
          case 'dispose':
            queue.dispose();
        }
        expect(remote.token!.isCancelled, isFalse);
        expect(store.automaticBytes, 0);
        remote.release.complete();
        await manual.timeout(const Duration(seconds: 5));
        expect(remote.downloads, 1);
        expect(media.isLocal(info), isTrue);
        expect(store.reserveAuto('pressure', 8), isTrue);
        expect(await store.exists(info.id, info.name), isTrue);
        if (action != 'dispose') {
          await queue.clear();
          queue.dispose();
        }
        media.dispose();
      });
    }
  }

  test(
    'manual retry promotes failed automatic partial before relay resumes',
    () async {
      final remote = FakeMediaRemote();
      final store = MemoryMediaStore(autoBudgetBytes: 2 * mediaMinChunkSize);
      final media = MediaService(remote: remote, store: store);
      final (info, blob) = await encryptForTest(
        Uint8List(mediaMinChunkSize + 123),
      );
      remote.blobs[info.id] = blob;
      remote.failAfterBytes = mediaMinChunkSize + 16;
      await media.download(info, automatic: true);
      expect(media.downloadOf(info.id)?.phase, MediaPhase.failed);
      expect(store.automaticBytes, info.size);
      remote.failAfterBytes = null;
      final retry = media.download(info);
      expect(store.automaticBytes, 0, reason: 'promotion is synchronous');
      expect(store.reserveAuto('pressure', 2 * mediaMinChunkSize), isTrue);
      expect(
        (await store.openPart(info.id, info.name)).existingLength,
        mediaMinChunkSize,
      );
      await retry;
      expect(remote.downloadFrom, [0, mediaMinChunkSize + 16]);
      expect(await store.exists(info.id, info.name), isTrue);
      media.dispose();
    },
  );

  test(
    'two concurrent, id dedupe, newest-first bounded queue and session cancel',
    () {
      fakeAsync((clock) {
        final media = QueueMedia();
        final queue = MediaAutoDownloader(media: media);
        for (var i = 0; i < 60; i++) {
          queue.enqueue(
            policyInfo(id: '$i'),
            priority: DateTime.utc(2026).add(Duration(seconds: i)),
          );
        }
        expect(queue.queuedCount, 50);
        queue.setForeground(true);
        clock.flushMicrotasks();
        expect(media.calls, ['59', '58']);
        queue.enqueue(policyInfo(id: '59'));
        expect(queue.activeCount, 2);
        queue.cancel('57');
        media.finish('59');
        clock.flushMicrotasks();
        expect(media.calls, ['59', '58', '56']);
        queue.enqueue(policyInfo(id: '57'));
        expect(queue.cancelledForSession('57'), isTrue);
        queue.dispose();
        clock.flushMicrotasks();
      });
    },
  );

  test(
    'failed retries 30s, 2m, 10m and reconnect cannot reset exhausted retries',
    () {
      fakeAsync((clock) {
        final media = QueueMedia()..result = MediaPhase.failed;
        final queue = MediaAutoDownloader(
          media: media,
          foreground: true,
          now: () => DateTime.utc(2026).add(clock.elapsed),
        );
        final info = policyInfo();
        queue.enqueue(info);
        clock.flushMicrotasks();
        for (var i = 0; i < 3; i++) {
          media.finish(info.id);
          clock.flushMicrotasks();
          clock.elapse(
            MediaAutoDownloader.retryDelays[i] - const Duration(seconds: 1),
          );
          expect(media.calls.length, i + 1);
          clock.elapse(const Duration(seconds: 1));
          clock.flushMicrotasks();
          expect(media.calls.length, i + 2);
        }
        media.finish(info.id);
        clock.flushMicrotasks();
        queue.enqueue(info);
        clock.elapse(const Duration(hours: 1));
        expect(media.calls.length, 4);
        expect(queue.stoppedForSession(info.id), isTrue);
        queue.dispose();
      });
    },
  );

  for (final phase in [MediaPhase.damaged, MediaPhase.expired]) {
    test('pending failed retry is dropped after manual $phase', () {
      fakeAsync((clock) {
        final media = QueueMedia()..result = MediaPhase.failed;
        final queue = MediaAutoDownloader(
          media: media,
          foreground: true,
          now: () => DateTime.utc(2026).add(clock.elapsed),
        );
        final info = policyInfo();
        queue.enqueue(info);
        clock.flushMicrotasks();
        media.finish(info.id);
        clock.flushMicrotasks();
        expect(queue.queuedCount, 1);
        media.phases[info.id] = phase; // Explicit Retry finished meanwhile.
        queue.recheck();
        expect(queue.queuedCount, 0);
        clock.elapse(const Duration(hours: 1));
        expect(media.calls, [info.id]);
        queue.dispose();
      });
    });

    test('manual $phase during retry preflight wins over scheduled work', () {
      fakeAsync((clock) {
        final media = QueueMedia()..result = MediaPhase.failed;
        final preflight = Completer<bool>();
        var validations = 0;
        final queue = MediaAutoDownloader(
          media: media,
          foreground: true,
          now: () => DateTime.utc(2026).add(clock.elapsed),
        );
        final info = policyInfo();
        queue.enqueue(
          info,
          validate: () {
            return ++validations == 1 ? Future.value(true) : preflight.future;
          },
        );
        clock.flushMicrotasks();
        media.finish(info.id);
        clock.flushMicrotasks();
        clock.elapse(MediaAutoDownloader.retryDelays.first);
        clock.flushMicrotasks();
        expect(validations, 2);
        media.phases[info.id] = phase;
        preflight.complete(true);
        clock.flushMicrotasks();
        clock.elapse(const Duration(hours: 1));
        expect(media.calls, [info.id]);
        expect(queue.queuedCount, 0);
        expect(queue.stoppedForSession(info.id), isTrue);
        queue.dispose();
      });
    });

    test('$phase never retries', () {
      fakeAsync((clock) {
        final media = QueueMedia()..result = phase;
        final queue = MediaAutoDownloader(media: media, foreground: true);
        final info = policyInfo();
        queue.enqueue(info);
        clock.flushMicrotasks();
        media.finish(info.id);
        clock.flushMicrotasks();
        clock.elapse(const Duration(hours: 1));
        queue.enqueue(info);
        expect(media.calls.length, 1);
        queue.dispose();
      });
    });
  }

  test(
    'pause cancels auto only, resume retries without consuming a retry slot',
    () {
      fakeAsync((clock) {
        final media = QueueMedia();
        final queue = MediaAutoDownloader(media: media, foreground: true);
        final info = policyInfo();
        queue.enqueue(info);
        clock.flushMicrotasks();
        queue.setForeground(false);
        clock.flushMicrotasks();
        expect(media.cancellations, 1);
        // A cancellation is not a successful local copy in the real service.
        media.local.clear();
        queue.setForeground(true);
        clock.flushMicrotasks();
        expect(media.calls.length, 2);
        queue.dispose();
        clock.flushMicrotasks();
      });
    },
  );

  test('queued policy changes and deleted preflight never request', () {
    fakeAsync((clock) {
      final media = QueueMedia();
      final queue = MediaAutoDownloader(media: media);
      var allowed = true;
      queue.enqueue(policyInfo(id: 'changed'), allowed: () => allowed);
      media.phases['deleted'] = MediaPhase.failed;
      queue.enqueue(policyInfo(id: 'deleted'), validate: () async => false);
      allowed = false;
      queue.setForeground(true);
      clock.flushMicrotasks();
      expect(media.calls, isEmpty);
      expect(
        queue.queuedCount,
        0,
        reason: 'deleted failed row must not reschedule retries',
      );
      clock.elapse(const Duration(minutes: 20));
      expect(media.calls, isEmpty);
      queue.dispose();
    });
  });

  test('wipe invalidates preflight work even when a new identity resumes', () {
    fakeAsync((clock) {
      final media = QueueMedia();
      final queue = MediaAutoDownloader(media: media, foreground: true);
      final preflight = Completer<bool>();
      queue.enqueue(policyInfo(), validate: () => preflight.future);
      clock.flushMicrotasks();
      unawaited(queue.clear());
      clock.flushMicrotasks();
      queue.setForeground(true);
      preflight.complete(true);
      clock.flushMicrotasks();
      expect(media.calls, isEmpty);
      expect(queue.queuedCount, 0);
      queue.dispose();
    });
  });

  test(
    'real service manual tap and queued automatic request share one transfer',
    () async {
      final remote = FakeMediaRemote();
      final store = MemoryMediaStore();
      final media = MediaService(remote: remote, store: store);
      final (info, blob) = await encryptForTest(
        Uint8List(5000),
        kind: MediaKind.image,
      );
      remote.blobs[info.id] = blob;
      final automatic = media.download(info, automatic: true);
      final manual = media.download(info);
      expect(identical(automatic, manual), isTrue);
      await Future.wait([automatic, manual]);
      expect(
        store.automaticBytes,
        0,
        reason: 'manual promotion during exists must prevent auto reservation',
      );
      expect(remote.downloads, 1);
      await media.download(info);
      expect(
        remote.downloads,
        1,
        reason: 'queued work after a tap must see the local file',
      );
      expect(media.isLocal(info), isTrue);
    },
  );

  test(
    'failed automatic transfer retains verified part and resumes with Range',
    () async {
      final remote = FakeMediaRemote();
      final store = MemoryMediaStore();
      final media = MediaService(remote: remote, store: store);
      final (info, blob) = await encryptForTest(
        Uint8List(mediaMinChunkSize + 123),
        kind: MediaKind.image,
      );
      remote.blobs[info.id] = blob;
      remote.failAfterBytes = mediaMinChunkSize + 16;
      await media.download(info, automatic: true);
      expect(media.downloadOf(info.id)?.phase, MediaPhase.failed);
      final part = await store.openPart(info.id, info.name);
      expect(part.existingLength, mediaMinChunkSize);
      await part.close();
      expect(store.automaticBytes, info.size);
      remote.failAfterBytes = null;
      await media.download(info, automatic: true);
      expect(remote.downloadFrom, [0, mediaMinChunkSize + 16]);
      expect(media.isLocal(info), isTrue);
      expect(store.automaticBytes, info.size);
    },
  );

  test(
    'memory eviction invalidates service local status and never fetches expired media',
    () async {
      final remote = FakeMediaRemote();
      final store = MemoryMediaStore(autoBudgetBytes: 5);
      final media = MediaService(remote: remote, store: store);
      final (a, aBlob) = await encryptForTest(Uint8List(4));
      final (b, bBlob) = await encryptForTest(
        Uint8List(4),
        id: '22222222-2222-4333-8444-555555555555',
      );
      remote.blobs[a.id] = aBlob;
      remote.blobs[b.id] = bBlob;
      await media.download(a, automatic: true);
      expect(media.isLocal(a), isTrue);
      await media.download(b, automatic: true);
      expect(media.isLocal(a), isFalse);
      expect(media.isLocal(b), isTrue);
      expect(media.canScheduleAutoDownload(a), isFalse);
      expect(
        media.canAutoDownload(a),
        isTrue,
        reason: 'gallery intent may reserve evicted media again',
      );
      final queue = MediaAutoDownloader(media: media, foreground: true);
      for (var i = 0; i < 3; i++) {
        final drained = Completer<void>();
        void onIdle() {
          if (queue.activeCount == 0 &&
              queue.queuedCount == 0 &&
              !drained.isCompleted) {
            drained.complete();
          }
        }

        queue.addListener(onIdle);
        queue.enqueue(a);
        await drained.future.timeout(const Duration(seconds: 5));
        queue.removeListener(onIdle);
      }
      await queue.clear();
      queue.dispose();
      expect(remote.downloads, 2, reason: 'scans must not cycle evicted files');
      await media.download(a, automatic: true); // Explicit gallery intent.
      expect(media.isLocal(a), isTrue);
      expect(remote.downloads, 3);
      await media.download(b); // Explicit Download also remains available.
      expect(media.isLocal(b), isTrue);
      expect(remote.downloads, 4);
      await store.deleteAll();
      expect(
        media.canScheduleAutoDownload(a),
        isTrue,
        reason: 'identity wipe clears session eviction history',
      );
      await media.download(policyInfo(expiresAt: DateTime.utc(2000)));
      expect(remote.downloads, 4);
      expect(media.downloadOf(a.id)?.phase, MediaPhase.expired);
    },
  );

  test(
    'memory budget evicts LRU auto only, protects displayed and in-flight reservations',
    () async {
      final store = MemoryMediaStore(autoBudgetBytes: 10);
      final evicted = <String>[];
      store.onAutoEvicted = evicted.add;
      void completed(String id, int bytes) {
        expect(store.reserveAuto(id, bytes), isTrue);
        store.put(id, 'photo', Uint8List(bytes));
        store.finishAuto(id, success: true);
      }

      completed('a', 4);
      completed('b', 4);
      store.put('manual', 'photo', Uint8List(50));
      store.bytesOf('a', 'photo'); // a is more recent than b.
      completed('c', 4);
      expect(evicted, ['b']);
      expect(await store.exists('manual', 'photo'), isTrue);
      store.setDisplayed('a', true);
      store.setDisplayed('c', true);
      expect(store.reserveAuto('d', 4), isFalse);
      store.setDisplayed('c', false);
      expect(store.reserveAuto('d', 4), isTrue);
      expect(evicted, ['b', 'c']);
      expect(
        store.reserveAuto('e', 8),
        isFalse,
        reason: 'a displayed, d in flight',
      );
      store.finishAuto('d', success: false);
      expect(store.automaticBytes, 4);
      final part = await store.openPart('p', 'photo');
      expect(store.reserveAuto('p', 4), isTrue);
      await part.append(Uint8List(2));
      await part.close();
      store.finishAuto('p', success: false);
      expect(
        store.automaticBytes,
        8,
        reason: 'cancelled partial stays within the budget',
      );
      expect((await store.openPart('p', 'photo')).existingLength, 2);
    },
  );
}
