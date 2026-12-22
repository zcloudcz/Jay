import 'dart:async';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../app/router.dart';
import '../../core/storage/secure_storage.dart';
import '../../l10n/l10n.dart';
import '../chat/attachment_media.dart';
import '../devices/device_service.dart';
import '../media/media_service.dart';
import '../privacy/block_controller.dart';
import '../spaces/space_controller.dart';
import 'binary_paste.dart';
import 'composer_intake.dart';
import 'native_share_intake.dart';
import 'share_intake.dart';
import 'share_target_scan.dart';
import 'share_page.dart';
import 'share_runtime.dart';
import 'share_send_service.dart';
import 'share_target_policy.dart';

abstract interface class ShareLifecycle {
  void loseDesktopFocus();
  void close({bool paused = false});
  void callChanged(bool active);
  void activate();
  Future<void> dispose();
}

/// Constructed only by the foreground SessionOverlay. Even the native
/// method-channel handler is deferred until the first unlocked app frame.
class ForegroundShares implements ShareLifecycle, ComposerShares {
  ForegroundShares(this.context, this.devices) {
    devices.beforeIdentityChange = endSession;
  }
  final BuildContext context;
  final DeviceService devices;
  ShareRuntime? _runtime;
  Route<bool>? _route;
  int _epoch = 0;
  bool _disposed = false;
  Future<void>? _ending;
  static const _ownerKey = 'ct_share_foreground_owner';
  @override
  ShareGate? get gate => _runtime?.gate;
  NavigatorState? get _navigator =>
      router.routerDelegate.navigatorKey.currentState;

  bool _dropFailed = false;
  @override
  void failed() {
    if (gate?.canPresent != true && gate?.canStageDrop == true) {
      _dropFailed = true;
      return;
    }
    final ctx = _navigator?.context;
    if (ctx != null && ctx.mounted && !_disposed) {
      ScaffoldMessenger.of(
        ctx,
      ).showSnackBar(SnackBar(content: Text(ctx.l10n.shareFailed)));
    }
  }

  @override
  void close({bool paused = false}) {
    _epoch++;
    _dropFailed = false;
    _runtime?.close(paused: paused);
    _dismiss();
  }

  @override
  void loseDesktopFocus() {
    _epoch++;
    gate?.loseDesktopFocus();
    _dismiss();
  }

  // A preferred target is checked before a route exists. Wake that wait on
  // dismissal so a reset or fast unlock need not wait for the API window.
  Completer<void>? _preferredWait;
  Future<void> _waitForPreferred(Duration delay) async {
    final wake = _preferredWait = Completer<void>();
    final timer = Timer(delay, wake.complete);
    try {
      await wake.future;
    } finally {
      timer.cancel();
      _preferredWait = null;
    }
  }

  void _dismiss() {
    final wake = _preferredWait;
    if (wake != null && !wake.isCompleted) wake.complete();
    final route = _route;
    _route = null;
    if (route != null && route.isActive) {
      route.navigator?.removeRoute(route, false);
    }
  }

  @override
  void callChanged(bool active) {
    if (active) close();
    _runtime?.callChanged(active);
  }

  @override
  void activate() {
    if (_disposed || !devices.isOpen || _ending != null || _route != null) {
      return;
    }
    final path = router.routerDelegate.currentConfiguration.uri.path;
    if (path.isEmpty || path.startsWith('/onboarding') || _navigator == null) {
      close();
      return;
    }
    final id = devices.directory.selfIdentityId;
    final epoch = ++_epoch;
    unawaited(
      _open(id, epoch).catchError((Object _) {
        if (_epoch == epoch) failed();
      }),
    );
  }

  bool _valid(int epoch, String id) =>
      !_disposed &&
      context.mounted &&
      _epoch == epoch &&
      devices.isOpen &&
      devices.directory.selfIdentityId == id;

  Future<void> _open(String identity, int epoch) async {
    final storage = context.read<SecureStorage>();
    if (_runtime == null) {
      final owner = await storage.read(_ownerKey);
      if (!_valid(epoch, identity)) return;
      if (owner != null && owner != identity) {
        // A background revocation or interrupted switch cannot give the next
        // user ownership of a native manifest.
        _runtime = _create(owner);
        await _discard();
        if (!_valid(epoch, identity)) return;
      }
      await storage.write(_ownerKey, identity);
      if (!_valid(epoch, identity)) return;
      _runtime ??= _create(identity);
    }
    if (_runtime!.sender.identity != identity) {
      await _discard();
      if (_valid(epoch, identity)) await _open(identity, epoch);
      return;
    }
    _runtime!.activate(onboarded: true, callActive: false);
    if (_dropFailed) {
      _dropFailed = false;
      failed();
    }
  }

  ShareRuntime _create(String identity) {
    final db = context.read<AppDatabase>();
    final storage = context.read<SecureStorage>();
    final media = MediaService.instance;
    final spaces = context.read<SpaceController>();
    final policy = ShareTargetPolicy.forSession(
      database: db,
      api: context.read<ApiClient>(),
      directory: () => devices.directory,
      isBlocked: context.read<BlockController>().isBlocked,
      spaces: spaces,
    );
    final gate = ShareGate()..identity = identity;
    // iOS share extension is deferred to 1.10.1 (needs its own signing
    // profile and app group); until then only Android has a native intake.
    final ShareIntake intake =
        AttachmentMedia.isMobile &&
            defaultTargetPlatform == TargetPlatform.android
        ? NativeShareIntake()
        : ComposerIntake(media.store, storage, identity);
    final open = intake is ComposerIntake
        ? intake.open
        : ShareSendService.openNativeFile;
    final sender = ShareSendService(
      database: db,
      secrets: storage,
      intake: intake,
      gate: gate,
      identity: identity,
      canSend: policy.canSend,
      media: media,
      openFile: open,
    );
    return ShareRuntime(
      intake: intake,
      gate: gate,
      sender: sender,
      onError: (_, _) {
        if (gate.canPresent) failed();
      },
      present: (payload) async {
        final lease = gate.capture();
        final saved = await sender.loadReview(payload.id);
        lease.check();
        if (!context.mounted) return false;
        final draft = saved == null
            ? await sender.draft.load(lease, payload.id)
            : null;
        lease.check();
        if (!context.mounted) return false;
        final preferred =
            saved?.conversationId ??
            draft?.conversationId ??
            (intake is ComposerIntake ? intake.target : null);
        ShareTarget? initial;
        if (preferred != null && preferred.isNotEmpty) {
          final row = await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(preferred))).getSingleOrNull();
          lease.check();
          if (!context.mounted) return false;
          if (row != null &&
              (saved != null ||
                  await withShareRateLimit(
                    () => policy.chooserCheck(lease.check)(preferred),
                    lease.check,
                    wait: _waitForPreferred,
                  ))) {
            lease.check();
            if (!context.mounted) return false;
            initial = await _target(db, row, spaces, lease);
          }
        }
        lease.check();
        final nav = _navigator;
        if (!context.mounted || nav == null || !nav.mounted || _route != null) {
          return false;
        }
        final scan = _targets(
          db,
          policy,
          spaces,
          lease,
          payload.items.isNotEmpty,
        );
        final route = MaterialPageRoute<bool>(
          fullscreenDialog: true,
          builder: (_) => Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => SharePage(
                payload: payload,
                session: lease,
                restored: saved,
                initialTarget: initial,
                open: open,
                draft: draft,
                saveDraft: (review) =>
                    sender.draft.save(lease, payload, review),
                targets: scan.resume,
                cancel: () => sender.cancel(payload.id),
                retry: () {
                  if (gate.canPresent) _runtime?.refresh();
                },
                send: (review) async {
                  lease.check();
                  if (!context.mounted) throw StateError('Session ended');
                  final chat = chatControllerFor(
                    context,
                    review.conversationId,
                  );
                  try {
                    await sender.send(
                      payload: payload,
                      review: review,
                      chat: chat,
                    );
                  } finally {
                    chat.dispose();
                  }
                },
              ),
            ),
          ),
        );
        _route = route;
        try {
          return await nav.push(route) ?? false;
        } finally {
          if (_route == route) _route = null;
        }
      },
    )..start();
  }

  Future<ShareTarget> _target(
    AppDatabase db,
    Conversation row,
    SpaceController spaces,
    ShareSession lease,
  ) async {
    final direct = row.type == 'direct';
    final contact = direct
        ? await (db.select(
            db.contacts,
          )..where((t) => t.deviceId.equals(row.id))).getSingleOrNull()
        : null;
    lease.check();
    final space = row.spaceId == null ? null : spaces.detail(row.spaceId!);
    final channel = space?.channels
        .where((c) => c.groupId == row.id)
        .firstOrNull;
    final title = channel?.name == null
        ? contact?.displayName ?? row.title ?? contact?.userHandle ?? row.id
        : [?space?.state?.name, '#${channel!.name}'].join(' · ');
    return ShareTarget(
      row.id,
      title,
      direct: direct,
      handle: contact?.userHandle,
    );
  }

  ShareTargetScan<Conversation> _targets(
    AppDatabase db,
    ShareTargetPolicy policy,
    SpaceController spaces,
    ShareSession lease,
    bool attachments,
  ) {
    final allowed = policy.chooserCheck(lease.check);
    return ShareTargetScan(
      lease,
      () async {
        final rows = await db.select(db.conversations).get();
        lease.check();
        rows.sort(
          (a, b) => (b.lastMessageAt?.millisecondsSinceEpoch ?? 0).compareTo(
            a.lastMessageAt?.millisecondsSinceEpoch ?? 0,
          ),
        );
        return rows;
      },
      (row) async {
        if (attachments && row.organizationId != null) return null;
        if (!await allowed(row.id)) return null;
        lease.check();
        if (!context.mounted) throw StateError('Session ended');
        return _target(db, row, spaces, lease);
      },
    );
  }

  @override
  Future<void> stage(
    List<PickedMedia> files,
    String conversation,
    ShareSession lease,
  ) async {
    try {
      lease.check();
      final intake = _runtime?.intake;
      if (intake is ComposerIntake) {
        await intake.stage(files, conversation, lease);
      }
    } catch (_) {
      if (gate?.canStageDrop == true) failed();
    }
  }

  Future<void> _discard() =>
      _ending ??= _cleanup().whenComplete(() => _ending = null);

  Future<void> _cleanup() async {
    final runtime = _runtime;
    if (runtime == null) return;
    final intake = runtime.intake;
    if (intake is ComposerIntake) await intake.idle;
    // The route has already been removed. Let the old scan unwind before
    // touching receipts or disposing its method channel.
    await runtime.idle;
    await runtime.endSession(discardPending: true);
    await _disposeIntake(intake);
    _runtime = null;
  }

  Future<void> endSession() {
    close();
    return _discard();
  }

  Future<void> _disposeIntake(ShareIntake intake) async {
    if (intake is NativeShareIntake) await intake.dispose();
    if (intake is ComposerIntake) await intake.dispose();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    devices.beforeIdentityChange = null;
    close();
    final runtime = _runtime;
    if (runtime != null) {
      await runtime.sender.draft.idle;
      await runtime.dispose();
      await _disposeIntake(runtime.intake);
    }
  }
}
