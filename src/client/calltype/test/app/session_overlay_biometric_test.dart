import 'package:calltype/features/sharing/foreground_shares.dart';
import 'dart:async';
import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/sharing/binary_paste.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:calltype/features/sharing/share_page.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';

import 'package:calltype/app/session_overlay.dart';
import 'package:calltype/core/auth/app_lock.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/core/network/webrtc_manager.dart';
import 'package:calltype/core/storage/secure_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../helpers/localized_app.dart';

/// Lock with biometrics turned on; each prompt is answered from [answers]
/// (true = recognized, false = cancelled), or held open by [pending].
class _BioLock extends AppLock {
  _BioLock() : super(secureStorage: SecureStorage());
  bool enabled = true;
  bool biometricEnabled = true;
  bool available = true;
  final answers = <bool>[];
  Completer<bool>? pending;
  int prompts = 0;

  @override
  Future<bool> isEnabled() async => enabled;
  @override
  Future<bool> verifyPin(String pin) async => pin == '1234';
  @override
  Future<bool> isBiometricEnabled() async => biometricEnabled;
  @override
  Future<bool> isBiometricAvailable() async => available;
  @override
  Future<bool> authenticateWithBiometrics({required String reason}) {
    prompts++;
    if (pending != null) return pending!.future;
    return Future.value(answers.isEmpty ? false : answers.removeAt(0));
  }
}

/// Owner feedback (2026-11-09): with biometrics on, the lock screen should
/// ask for the fingerprint / face by itself instead of waiting for a tap on
/// "Use biometrics", like other apps.
class _Lifecycle implements ShareLifecycle, ComposerShares {
  @override
  final ShareGate gate = ShareGate()..identity = 'me';
  final pending = ValueNotifier<SharedPayload?>(null);
  int attempts = 0;
  Completer<void>? copying;
  SharedPayload? staged;

  @override
  Future<void> stage(
    List<PickedMedia> files,
    String conversation,
    ShareSession lease,
  ) async {
    attempts++;
    expect(conversation, 'chat');
    await copying?.future;
    try {
      lease.check();
    } on StateError {
      return;
    }
    staged = SharedPayload(
      id: 'drop',
      createdAt: DateTime.now(),
      text: '',
      items: [
        SharedItem(
          path: 'private',
          name: files.single.name,
          size: 3,
          mime: 'application/octet-stream',
        ),
      ],
    );
    if (gate.canPresent) pending.value = staged;
  }

  @override
  void failed() => fail('Unexpected drop failure');

  @override
  void loseDesktopFocus() => gate.loseDesktopFocus();
  bool get active => gate.canPresent;
  int activations = 0;
  @override
  void activate() {
    gate
      ..onboarded = true
      ..resumed = true
      ..unlocked = true;
    pending.value = staged;
    activations++;
  }

  @override
  void close({bool paused = false}) => gate.close();
  @override
  void callChanged(bool value) {
    if (value) close();
  }

  @override
  Future<void> dispose() async => close();
}

void main() {
  late _Lifecycle shares;
  late WebRTCManager calls;

  Future<void> pump(
    WidgetTester tester,
    _BioLock lock, {
    FocusNode? focus,
  }) async {
    shares = _Lifecycle();
    FlutterSecureStorage.setMockInitialValues({});
    calls = WebRTCManager(
      signalRClient: SignalRClient(baseUrl: 'http://unused', deviceId: 'me'),
      apiClient: ApiClient(baseUrl: 'http://unused'),
      myDeviceId: 'me',
    );
    addTearDown(calls.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<AppLock>.value(value: lock),
          ChangeNotifierProvider.value(value: calls),
        ],
        child: localizedApp(
          home: SessionOverlay(
            shares: shares,
            openCall: (_) {},
            child: focus == null
                ? const Text('app')
                : ValueListenableBuilder(
                    valueListenable: shares.pending,
                    builder: (_, payload, _) => payload == null
                        ? BinaryPaste(
                            focus: focus,
                            conversation: 'chat',
                            child: const SizedBox.expand(),
                          )
                        : SharePage(
                            payload: payload,
                            session: shares.gate.capture(),
                            initialTarget: const ShareTarget('chat', 'Friend'),
                            targets: () => const Stream.empty(),
                            open: (_) => fail('unexpected preview'),
                            send: (_) => fail('auto send'),
                            cancel: () async {},
                          ),
                  ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
    for (final state in states) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  const toBackground = [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ];
  const toForeground = [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ];

  Future<void> desktop(
    WidgetTester tester,
    _BioLock lock,
    Future<void> Function(void Function()) run,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    try {
      await pump(tester, lock, focus: focus);
      final target = tester.widget<DropTarget>(find.byType(DropTarget));
      await run(
        () => target.onDragDone!(
          DropDoneDetails(
            files: [DropItemFile('/folder with spaces/file name.pdf')],
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        ),
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  testWidgets('inactive desktop stages a drop and reviews only on resume', (
    tester,
  ) async {
    await desktop(tester, _BioLock()..enabled = false, (drop) async {
      final oldSend = shares.gate.capture();
      lifecycle(tester, [AppLifecycleState.inactive]);
      expect(shares.gate.capture, throwsStateError);
      drop();
      await tester.pump();
      expect(shares.staged, isNotNull);
      expect(find.byType(SharePage), findsNothing);
      lifecycle(tester, [AppLifecycleState.resumed]);
      await tester.pumpAndSettle();
      expect(oldSend.check, throwsStateError);
      expect(find.byType(SharePage), findsOneWidget);
      expect(find.textContaining('file name.pdf'), findsOneWidget);
    });
  });

  testWidgets('a drop can finish streaming after focus returns', (
    tester,
  ) async {
    await desktop(tester, _BioLock()..enabled = false, (drop) async {
      shares.copying = Completer<void>();
      lifecycle(tester, [AppLifecycleState.inactive]);
      drop();
      lifecycle(tester, [AppLifecycleState.resumed]);
      await tester.pumpAndSettle();
      expect(find.byType(SharePage), findsNothing);
      shares.copying!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(SharePage), findsOneWidget);
      expect(shares.attempts, 1);
    });
  });

  testWidgets(
    'hidden and paused invalidate a copying drop, cancelled auth keeps drops closed',
    (tester) async {
      final lock = _BioLock()..answers.addAll([true, false, true]);
      await desktop(tester, lock, (drop) async {
        shares.copying = Completer<void>();
        lifecycle(tester, [AppLifecycleState.inactive]);
        drop();
        lifecycle(tester, [AppLifecycleState.hidden]);
        drop();
        lifecycle(tester, [AppLifecycleState.paused]);
        drop();
        await tester.pump();
        lifecycle(tester, toForeground);
        await tester.pumpAndSettle();
        expect(lock.prompts, 2);
        drop();
        expect(shares.attempts, 1);
        expect(shares.gate.canStageDrop, isFalse);
        await tester.tap(find.text(l10nEn.lockUseBiometrics));
        await tester.pumpAndSettle();
        expect(shares.gate.canPresent, isTrue);
        shares.copying!.complete();
        await tester.pumpAndSettle();
        expect(shares.staged, isNull);
      });
    },
  );

  testWidgets(
    'share activation requires unlock after cold start and each pause',
    (tester) async {
      final lock = _BioLock()..answers.addAll([false, true, false, true]);
      await pump(tester, lock);
      expect(shares.activations, 0);
      await tester.tap(find.text(l10nEn.lockUseBiometrics));
      await tester.pumpAndSettle();
      expect(shares.active, isTrue);
      lifecycle(tester, toBackground);
      expect(shares.active, isFalse);
      await tester.pumpAndSettle();
      lifecycle(tester, toForeground);
      await tester.pumpAndSettle();
      expect(shares.active, isFalse);
      await tester.tap(find.text(l10nEn.lockUseBiometrics));
      await tester.pumpAndSettle();
      expect(shares.activations, 2);
    },
  );

  testWidgets('a cold start asks for biometrics by itself and unlocks', (
    tester,
  ) async {
    final lock = _BioLock()..answers.add(true);
    await pump(tester, lock);
    expect(lock.prompts, 1);
    expect(find.text(l10nEn.lockUnlockTitle), findsNothing);
    expect(find.text('app'), findsOneWidget);
  });

  testWidgets('a cancelled automatic prompt shows no error and does not '
      'come back by itself; the button still works', (tester) async {
    final lock = _BioLock()..answers.addAll([false, true]);
    await pump(tester, lock);
    expect(lock.prompts, 1);
    expect(find.text(l10nEn.lockUnlockTitle), findsOneWidget);
    expect(find.text(l10nEn.lockErrorRejected), findsNothing);

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(lock.prompts, 1, reason: 'no prompt loop after a cancel');

    await tester.tap(find.text(l10nEn.lockUseBiometrics));
    await tester.pumpAndSettle();
    expect(lock.prompts, 2);
    expect(find.text('app'), findsOneWidget);
  });

  testWidgets('returning to the locked app asks again, once', (tester) async {
    // Recognized at the cold start, cancelled after coming back.
    final lock = _BioLock()..answers.addAll([true, false]);
    await pump(tester, lock);
    expect(lock.prompts, 1);
    expect(find.text('app'), findsOneWidget);

    lifecycle(tester, toBackground);
    await tester.pumpAndSettle();
    expect(lock.prompts, 1, reason: 'no prompt while in the background');

    lifecycle(tester, toForeground);
    await tester.pumpAndSettle();
    expect(lock.prompts, 2);
    expect(find.text(l10nEn.lockUnlockTitle), findsOneWidget);
    expect(find.text(l10nEn.lockErrorRejected), findsNothing);
  });

  testWidgets('the system dialog pausing the app (Android device credential) '
      'neither re-locks nor re-prompts', (tester) async {
    final lock = _BioLock()..pending = Completer<bool>();
    await pump(tester, lock);
    expect(lock.prompts, 1);

    // The OS dialog covers the app while it is open.
    lifecycle(tester, toBackground);
    lifecycle(tester, toForeground);
    await tester.pump();
    expect(lock.prompts, 1, reason: 'one dialog at a time');

    lock.pending!.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('app'), findsOneWidget);
  });

  testWidgets('biometrics off or unavailable: no automatic prompt', (
    tester,
  ) async {
    final off = _BioLock()..biometricEnabled = false;
    await pump(tester, off);
    expect(off.prompts, 0);
    expect(find.text(l10nEn.lockUnlockTitle), findsOneWidget);
  });

  testWidgets('no biometric hardware: no automatic prompt', (tester) async {
    final none = _BioLock()..available = false;
    await pump(tester, none);
    expect(none.prompts, 0);
    expect(find.text(l10nEn.lockUnlockTitle), findsOneWidget);
  });
}
