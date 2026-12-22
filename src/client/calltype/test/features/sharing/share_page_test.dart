import 'dart:async';
import 'package:dio/dio.dart';
import 'package:calltype/features/sharing/share_target_scan.dart';
import 'package:calltype/features/sharing/share_draft.dart';
import 'package:calltype/l10n/l10n.dart';

import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/chat/message_input.dart';
import 'package:calltype/features/media/indexed_upload_store.dart';
import 'package:calltype/features/sharing/binary_paste.dart';
import 'package:calltype/features/sharing/composer_intake.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:calltype/features/sharing/share_page.dart';
import 'package:calltype/features/sharing/share_send_service.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:idb_shim/idb_client_memory.dart';
import 'package:provider/provider.dart';
import '../../helpers/localized_app.dart';

ShareGate _gate() => ShareGate()
  ..identity = 'me'
  ..resumed = true
  ..unlocked = true
  ..onboarded = true;

class _Secrets extends SecretStore {
  Future<void>? barrier;
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    await barrier;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _Shares implements ComposerShares {
  @override
  final ShareGate gate = _gate();
  final names = <String>[];
  @override
  void failed() => fail('Unexpected failure');
  @override
  Future<void> stage(
    List<PickedMedia> files,
    String conversation,
    ShareSession lease,
  ) async {
    lease.check();
    expect(conversation, 'chat');
    names.addAll(files.map((file) => file.name));
  }
}

DioException _limited() {
  final request = RequestOptions(path: '/groups');
  return DioException(
    requestOptions: request,
    response: Response(
      requestOptions: request,
      statusCode: 429,
      headers: Headers.fromMap({
        'retry-after': ['7'],
      }),
    ),
  );
}

void main() {
  testWidgets(
    'editable review survives a window switch with a fresh send lease',
    (tester) async {
      final gate = _gate();
      final secrets = _Secrets();
      final draft = ShareDraft(secrets, 'me');
      final payload = SharedPayload(
        id: 'batch',
        createdAt: DateTime.now(),
        text: 'original',
        items: [
          for (var i = 0; i < 3; i++)
            SharedItem(
              path: 'private',
              name: '$i.jpg',
              size: 3,
              mime: 'image/jpeg',
            ),
        ],
      );
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(),
        ),
      );
      final sent = <ShareReview>[];
      Future<void> show(ShareReview? edit) async {
        final lease = gate.capture();
        nav.currentState!.push(
          MaterialPageRoute<bool>(
            builder: (_) => SharePage(
              session: lease,
              payload: payload,
              draft: edit,
              initialTarget: edit?.conversationId == 'friend'
                  ? const ShareTarget('friend', 'Friend')
                  : null,
              saveDraft: (r) => draft.save(lease, payload, r),
              targets: () =>
                  Stream.value(const ShareTarget('friend', 'Friend')),
              open: (_) async => throw const FormatException(),
              send: (r) async => sent.add(r),
              cancel: () async {},
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(
        ShareReview(
          conversationId: '',
          text: '',
          caption: 'original',
          items: [0, 1, 2],
          resized: [0, 2],
        ),
      );
      await tester.tap(find.text('Friend'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(FilterChip).first);
      await tester.pump();
      await tester.tap(find.byTooltip(l10nEn.devicesRemove).at(1));
      await tester.pump();
      await tester.tap(find.byTooltip(l10nEn.spaceMoveUp).last);
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, 'edited caption');
      await tester.enterText(find.byType(TextField).last, 'edited text');
      await tester.pump();
      final oldSend = tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, l10nEn.chatInputSend),
          )
          .onPressed!;
      gate.loseDesktopFocus();
      oldSend();
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(sent, isEmpty);
      gate.resumed = true;
      await draft.idle;
      final restored = await ShareDraft(
        secrets,
        'me',
      ).load(gate.capture(), payload.id);
      expect(restored!.conversationId, 'friend');
      await show(restored);
      expect(find.text('edited caption'), findsOneWidget);
      expect(find.text('edited text'), findsOneWidget);
      expect(
        tester
            .widgetList<FilterChip>(find.byType(FilterChip))
            .map((c) => c.selected),
        [true, false],
      );
      expect(sent, isEmpty);
      await tester.ensureVisible(find.text(l10nEn.chatInputSend));
      await tester.tap(find.text(l10nEn.chatInputSend));
      await tester.pumpAndSettle();
      expect(sent.single.items, [2, 0]);
      expect(sent.single.resized, [2]);
      expect(sent.single.caption, 'edited caption');
      expect(sent.single.text, 'edited text');
    },
  );

  for (final event in ['lock', 'call', 'switch']) {
    test('pending save and rate wait respect $event', () async {
      final gate = _gate();
      final lease = gate.capture();
      final barrier = Completer<void>();
      final secrets = _Secrets()..barrier = barrier.future;
      final draft = ShareDraft(secrets, 'me');
      final payload = SharedPayload(
        id: 'batch',
        createdAt: DateTime.now(),
        text: 'hello',
        items: const [],
      );
      final started = Completer<void>();
      var attempts = 0;
      final scan = ShareTargetScan<int>(
        lease,
        () async => [1, 2],
        (i) async {
          attempts++;
          throw _limited();
        },
        wait: (delay) {
          started.complete();
          return barrier.future;
        },
      );
      final stopped = expectLater(scan.resume().toList(), throwsStateError);
      final save = draft.save(
        lease,
        payload,
        ShareReview(conversationId: 'friend', text: 'private', items: []),
      );
      await started.future;
      gate.close();
      if (event == 'call') gate.callActive = true;
      if (event == 'switch') gate.identity = 'other';
      final cleanup = event == 'switch' ? draft.clear() : null;
      gate.callActive = false;
      gate.unlocked = true;
      barrier.complete();
      await save;
      await cleanup;
      await stopped;
      expect(attempts, 1);
      await expectLater(draft.load(lease, 'batch'), throwsStateError);
      if (event == 'switch') {
        expect(secrets.values, isEmpty);
        expect(
          await ShareDraft(secrets, 'other').load(gate.capture(), 'batch'),
          isNull,
        );
      } else {
        expect((await draft.load(gate.capture(), 'batch'))!.text, 'private');
      }
    });
  }

  testWidgets(
    'partial search survives 429 exhaustion and Retry continues at the same group',
    (tester) async {
      final gate = _gate();
      final calls = <int>[];
      final waits = <Duration>[];
      var loads = 0;
      final scan = ShareTargetScan<int>(
        gate.capture(),
        () async {
          loads++;
          return List.generate(75, (i) => i);
        },
        (i) async {
          calls.add(i);
          if (i == 32 && calls.where((n) => n == 32).length <= 4) {
            throw _limited();
          }
          if (i == 55 && calls.where((n) => n == 55).length == 1) {
            throw _limited();
          }
          return ShareTarget('$i', 'Group $i');
        },
        wait: (delay) async => waits.add(delay),
      );
      await tester.pumpWidget(
        localizedApp(
          home: SharePage(
            session: gate.capture(),
            payload: SharedPayload(
              id: 'batch',
              createdAt: DateTime.now(),
              text: 'hello',
              items: const [],
            ),
            open: (_) => throw StateError('unexpected'),
            targets: scan.resume,
            send: (_) async => fail('auto send'),
            cancel: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(waits, List.filled(3, const Duration(seconds: 7)));
      await tester.enterText(find.byType(TextField), 'group 31');
      await tester.pump();
      expect(find.text('Group 31'), findsOneWidget);
      await tester.tap(find.text(l10nEn.commonRetry));
      await tester.pumpAndSettle();
      expect(find.text('Group 31'), findsOneWidget);
      expect(find.text(l10nEn.shareFailed), findsNothing);
      await tester.enterText(find.byType(TextField), 'group 74');
      await tester.pump();
      expect(find.text('Group 74'), findsOneWidget);
      expect(loads, 1);
      expect(waits, List.filled(4, const Duration(seconds: 7)));
      expect(calls, [
        for (var i = 0; i < 75; i++)
          ...List.filled(
            i == 32
                ? 5
                : i == 55
                ? 2
                : 1,
            i,
          ),
      ]);
    },
  );

  test(
    'private streamed staging survives reopen, crosses chunks and clears without deleting imported media',
    () async {
      final secrets = _Secrets();
      final ShareGate gate = _gate();
      final store = IndexedUploadStore(idbFactoryMemory);
      final intake = ComposerIntake(store, secrets, 'me');
      const size = 1024 * 1024 + 3;
      final file = PickedMedia(
        name: 'path with spaces.bin',
        length: () async => size,
        read: () => throw StateError('must stream'),
        openRead: () => Stream.fromIterable([
          Uint8List(size - 3),
          [1, 2, 3],
        ]),
      );
      await intake.stage([file], 'chat', gate.capture());
      await intake.dispose();
      final next = IndexedUploadStore(idbFactoryMemory);
      final reopened = ComposerIntake(next, secrets, 'me');
      final p = (await reopened.pending()).single;
      expect(reopened.target, 'chat');
      expect(p.items.single.name, file.name);
      final stored = await reopened.open(p.items.single);
      await next.import('upload', 'file', stored.openRead(), maxBytes: size);
      await next.renameFolder('upload', 'done');
      await reopened.clear(p.id);
      expect(await reopened.pending(), isEmpty);
      final reader = await next.openReader('done', 'file');
      expect(await reader.read(size - 4, 4), [0, 1, 2, 3]);
      await reader.close();
      expect(await next.exists(p.items.single.path, 'data'), isFalse);
      await next.deleteAll();
      await reopened.dispose();
    },
  );

  testWidgets(
    'selection never sends, mixed files retain original indexes and first caption, retry is frozen',
    (tester) async {
      final gate = _gate();
      final payload = SharedPayload(
        id: 'id',
        createdAt: DateTime.now(),
        text: 'caption',
        items: [
          for (var i = 0; i < 3; i++)
            SharedItem(
              path: 'private',
              name: '$i.bin',
              size: 3,
              mime: 'application/octet-stream',
            ),
        ],
      );
      ShareReview? saved;
      var attempts = 0;
      var cancelled = false;
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(),
        ),
      );
      Future<void> show() async {
        nav.currentState!.push(
          MaterialPageRoute<bool>(
            builder: (_) => SharePage(
              payload: payload,
              session: gate.capture(),
              restored: saved,
              open: (_) => throw StateError('no binary preview'),
              targets: () => Stream.value(
                const ShareTarget(
                  'friend',
                  'Friend',
                  direct: true,
                  handle: 'CT-JANE-0001',
                ),
              ),
              send: (r) async {
                saved = r;
                attempts++;
                if (attempts == 1) throw StateError('partial');
              },
              cancel: () async {
                cancelled = true;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show();
      await tester.enterText(find.byType(TextField), 'jane');
      await tester.pump();
      await tester.tap(find.text('Friend'));
      await tester.pumpAndSettle();
      expect(attempts, 0);
      expect(find.text('caption'), findsOneWidget);
      await tester.tap(find.byTooltip(l10nEn.devicesRemove).at(1));
      await tester.pump();
      await tester.tap(find.byTooltip(l10nEn.spaceMoveUp).last);
      await tester.pump();
      await tester.enterText(find.byType(TextField).last, 'separate');
      await tester.pump();
      await tester.ensureVisible(find.text(l10nEn.chatInputSend));
      await tester.tap(find.text(l10nEn.chatInputSend));
      await tester.pumpAndSettle();
      expect(saved!.items, [2, 0]);
      expect(saved!.caption, 'caption');
      expect(saved!.text, 'separate');
      await show();
      expect(find.byTooltip(l10nEn.devicesRemove), findsNothing);
      expect(
        tester
            .widgetList<TextField>(find.byType(TextField))
            .every((f) => f.readOnly),
        isTrue,
      );
      await tester.tap(find.text(l10nEn.shareRemaining));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      saved = null;
      await show();
      await tester.tap(find.text(l10nEn.commonCancel));
      await tester.pumpAndSettle();
      expect(cancelled, isTrue);
      expect(attempts, 2);
    },
  );

  testWidgets(
    'desktop paste and drop respect focus, lock, ordinary text and draft',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final shares = _Shares();
      final messenger = tester.binding.defaultBinaryMessenger;
      var binary = false;
      const channel = MethodChannel('pasteboard');
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'files'
            ? <String>[]
            : binary
            ? Uint8List.fromList([1, 2])
            : null,
      );
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': 'hello'} : null,
      );
      try {
        await tester.pumpWidget(
          Provider<ComposerShares>.value(
            value: shares,
            child: localizedApp(
              home: Scaffold(
                body: MessageInput(
                  shareConversation: 'chat',
                  onSend: (_) async => fail('auto send'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byType(TextField));
        await tester.pump();
        Future<void> paste() async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
        }

        await paste();
        expect(find.text('hello'), findsOneWidget);
        binary = true;
        await paste();
        expect(shares.names, ['clipboard.png']);
        final drop = tester.widget<DropTarget>(find.byType(DropTarget));
        void simulateDrop() => drop.onDragDone!(
          DropDoneDetails(
            files: [DropItemFile('/folder with spaces/file name.pdf')],
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        simulateDrop();
        expect(shares.names.last, 'file name.pdf');
        shares.gate.close();
        simulateDrop();
        await paste();
        expect(shares.names, hasLength(2));
        expect(find.text('hello'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      }
    },
  );
}
