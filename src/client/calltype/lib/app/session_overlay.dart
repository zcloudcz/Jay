import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../core/auth/app_lock.dart';
import '../core/network/group_call_manager.dart';
import '../core/network/webrtc_manager.dart';
import '../features/calls/active_call_bar.dart';
import '../l10n/l10n.dart';
import '../features/devices/device_service.dart';
import '../features/sharing/binary_paste.dart';
import '../features/sharing/foreground_shares.dart';
import 'notification_routes.dart';
import 'router.dart';

/// Why unlocking failed. Kept as a code (not text) so the message follows the
/// current locale and is built where a BuildContext exists.
enum _LockError { storageUnavailable, rejected, unavailable }

/// Keeps call invitations and the local privacy lock active across routes.
class SessionOverlay extends StatefulWidget {
  const SessionOverlay({
    super.key,
    required this.child,
    this.openCall,
    this.enableShares = false,
    this.shares,
    this.openGroupCall,
  });
  final Widget child;
  final bool enableShares;
  final ShareLifecycle? shares;

  /// Opens the call screen for a remote device id. Defaults to pushing
  /// `/call/<id>` on the app router; a test seam, because the global router
  /// cannot be built in a widget test.
  final void Function(String remoteDeviceId)? openCall;

  /// Opens the group call screen for a ringing group (`/group-call/<id>`);
  /// same test seam as [openCall].
  final void Function(String groupId)? openGroupCall;
  @override
  State<SessionOverlay> createState() => _SessionOverlayState();
}

class _SessionOverlayState extends State<SessionOverlay>
    with WidgetsBindingObserver {
  ShareLifecycle? _shares;
  DeviceService? _devices;
  int _check = 0;
  bool _callBusy = false;
  bool _scheduled = false;
  bool get _resumed =>
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  bool get _calling =>
      (_calls.state != CallState.idle && _calls.state != CallState.ended) ||
      _groupCalls?.incoming != null ||
      _groupCalls?.inCall == true;

  void _scheduleShares() {
    if (_shares == null ||
        _scheduled ||
        _checking ||
        _locked ||
        !_resumed ||
        _calling ||
        pendingNotificationRoute.value != null) {
      return;
    }
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted ||
          !_resumed ||
          _locked ||
          _checking ||
          _calling ||
          pendingNotificationRoute.value != null) {
        return;
      }
      _shares?.activate();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _shareCallChanged() {
    if (_shares == null || _callBusy == _calling) return;
    _callBusy = _calling;
    _shares?.callChanged(_callBusy);
    if (!_callBusy && !_locked && !_checking) _checkLock();
  }

  final _pin = TextEditingController();
  bool _checking = true;
  bool _locked = false;
  bool _callOpen = false;

  /// Whether the app (widget.child) has been built once; from then on it
  /// stays mounted under the lock screen.
  bool _appBuilt = false;

  /// Whether the biometric prompt was already offered automatically for the
  /// current lock screen. Reset when the app unlocks or goes to the
  /// background, so every return to a locked app asks once, but a cancelled
  /// prompt does not come back on its own (the button stays for that).
  bool _autoPrompted = false;

  /// A system authentication dialog is open. On Android the device
  /// credential fallback is its own activity, so the app reports `paused`
  /// while it is shown: that must not count as leaving the app.
  bool _authInProgress = false;
  _LockError? _error;
  late WebRTCManager _calls;

  /// Optional so widget tests that only care about 1:1 calls or the lock
  /// need not provide it.
  GroupCallManager? _groupCalls;

  /// The ring already shown, so a rebuild does not push the screen twice.
  String? _groupRingShown;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _calls = context.read<WebRTCManager>()..addListener(_callChanged);
    pendingNotificationRoute.addListener(_scheduleNotificationTap);
    _groupCalls = context.read<GroupCallManager?>()
      ?..addListener(_groupCallChanged);
    _shares = widget.shares;
    if (widget.enableShares) {
      final devices = _devices = context.read<DeviceService>();
      _shares = ForegroundShares(context, devices);
      devices.addListener(_scheduleShares);
      router.routerDelegate.addListener(_scheduleShares);
    }
    _shareCallChanged();
    _checkLock();
  }

  Future<void> _checkLock() async {
    _shares?.close();
    final check = ++_check;
    _checking = true;
    try {
      final enabled = await context.read<AppLock>().isEnabled();
      if (!mounted || check != _check) return;
      if (mounted) {
        setState(() {
          _checking = false;
          _locked = enabled;
        });
      }
      if (!enabled) {
        _callChanged();
        _groupCallChanged();
      }
      if (enabled) _maybeAutoBiometric();
      if (!enabled) _scheduleShares();
    } catch (_) {
      if (mounted && check == _check) {
        setState(() {
          _checking = false;
          _locked = true;
          _error = _LockError.storageUnavailable;
        });
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final desktop = switch (defaultTargetPlatform) {
      TargetPlatform.windows ||
      TargetPlatform.macOS ||
      TargetPlatform.linux => true,
      _ => false,
    };
    if (desktop &&
        state == AppLifecycleState.inactive &&
        !_locked &&
        !_checking &&
        !_calling &&
        !_authInProgress) {
      _shares?.loseDesktopFocus();
      return;
    }
    if (state != AppLifecycleState.resumed) _shares?.close(paused: true);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (_authInProgress) return;
      _autoPrompted = false;
      _checkLock();
    } else if (state == AppLifecycleState.resumed) {
      _maybeAutoBiometric();
      _scheduleShares();
    }
  }

  /// Opens the biometric prompt by itself when the lock screen shows and the
  /// user turned biometrics on, like other apps do: no extra tap on "Use
  /// biometrics". Only while the app is in the foreground (a prompt cannot
  /// show from the background) and once per lock screen.
  void _maybeAutoBiometric() {
    if (!_locked || _autoPrompted || _authInProgress || !mounted) return;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    _autoPrompted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || !_locked) return;
      final lock = context.read<AppLock>();
      try {
        if (!await lock.isBiometricEnabled() ||
            !await lock.isBiometricAvailable()) {
          return;
        }
      } catch (_) {
        return;
      }
      if (mounted && _locked) await _unlock(biometric: true, automatic: true);
    });
  }

  void _callChanged() {
    _shareCallChanged();
    // The flag is cleared by the CALL ending, not by the pushed route
    // completing: the call screen closes with `context.go('/chats')`, and
    // go_router (17.x) never completes a push() future whose page was removed
    // by go(). Waiting for that future left the flag set for good after the
    // first call, so the next call — incoming or outgoing — never opened the
    // call screen, the callee could not accept and the caller ran into the
    // 45 s timeout ("the second call cannot be established").
    if (_calls.state == CallState.ended || _calls.state == CallState.idle) {
      _callOpen = false;
    }
    if (!mounted || _locked || _checking || _callOpen) return;
    if (_calls.state != CallState.ringing &&
        _calls.state != CallState.connecting) {
      return;
    }
    // Rings in CallKit / the Android call screen (call ringing spec): the
    // call screen opens once it is accepted there (state connecting).
    if (_calls.ringsInSystemUi) return;
    _callOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final remote = _calls.remoteDeviceId;
      if (!mounted || _locked || remote == null) {
        _callOpen = false;
        return;
      }
      // A call screen left open on "Call ended" already shows the manager's
      // state, so it displays the new call by itself — do not stack a second one.
      if (widget.openCall == null &&
          router.routerDelegate.currentConfiguration.uri.path.startsWith(
            '/call/',
          )) {
        return;
      }
      (widget.openCall ?? (id) => unawaited(router.push('/call/$id')))(remote);
    });
  }

  /// A group call ring opens its screen (incoming view with Join/Decline),
  /// under the same rules as a 1:1 ring: never over the lock screen.
  void _groupCallChanged() {
    _shareCallChanged();
    final ring = _groupCalls?.incoming;
    if (ring == null) {
      _groupRingShown = null;
      return;
    }
    if (!mounted || _locked || _checking || ring.callId == _groupRingShown) {
      return;
    }
    _groupRingShown = ring.callId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // The frame may come much later (the app was in the background): the
      // ring this callback was made for can be over by then, answered on
      // another device of this person or timed out. Opening the screen
      // then would show an ended call.
      if (_groupCalls?.incoming?.callId != ring.callId) return;
      if (!mounted || _locked) {
        // Locked meanwhile: the ring is shown after the unlock.
        _groupRingShown = null;
        return;
      }
      if (widget.openGroupCall == null &&
          router.routerDelegate.currentConfiguration.uri.path ==
              '/group-call/${ring.groupId}') {
        return;
      }
      (widget.openGroupCall ??
          (id) => unawaited(router.push('/group-call/$id')))(ring.groupId);
    });
    // A ring arrives from the network, not from a frame: without this the
    // callback waits for whatever draws next.
    WidgetsBinding.instance.scheduleFrame();
  }

  /// [automatic]: the prompt opened by itself; a cancel there is not an
  /// error worth a red message, the PIN field and the button are right there.
  Future<void> _unlock({bool biometric = false, bool automatic = false}) async {
    if (biometric && _authInProgress) return;
    _shares?.close();
    final check = _check;
    try {
      final lock = context.read<AppLock>();
      // Read before the first await: the OS prompt shows this reason.
      final reason = context.l10n.lockUnlockTitle;
      if (biometric) _authInProgress = true;
      final bool accepted;
      try {
        accepted = biometric
            ? await lock.isBiometricEnabled() &&
                  await lock.authenticateWithBiometrics(reason: reason)
            : await lock.verifyPin(_pin.text);
      } finally {
        if (biometric) _authInProgress = false;
      }
      if (!mounted || check != _check) return;
      if (accepted) {
        setState(() {
          _locked = false;
          _autoPrompted = false;
          _error = null;
          _pin.clear();
        });
        _callChanged();
        _groupCallChanged();
        _scheduleShares();
      } else if (!automatic) {
        setState(() => _error = _LockError.rejected);
      }
    } catch (_) {
      if (mounted && !automatic) {
        setState(() => _error = _LockError.unavailable);
      }
    }
  }

  void _scheduleNotificationTap() {
    if (_checking || _locked || pendingNotificationRoute.value == null) return;
    _shares?.close();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _checking || _locked) return;
      final route = pendingNotificationRoute.value;
      if (route == null) return;
      pendingNotificationRoute.value = null;
      openNotificationRoute(
        router,
        route,
        ringingCallPeer: _calls.isIncoming && !_calls.ringsInSystemUi
            ? _calls.remoteDeviceId
            : null,
      );
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) {
    final covered = _checking || _locked;
    if (!covered) {
      _appBuilt = true;
      _scheduleNotificationTap();
    }
    // Until the first unlock nothing of the app is built (as before): a cold
    // start with the lock on must not run any screen behind it.
    if (!_appBuilt) return _lockScreen(context);
    // Once built, the app stays MOUNTED under the lock: replacing it with the
    // lock screen disposed the whole navigator, so an open chat lost the text
    // being typed every time the app went to the background with the lock
    // on. While covered it is not painted, not hit-testable, not in the
    // semantics tree, its animations are paused, and nothing in it can hold
    // focus (a focused composer would otherwise raise the keyboard over the
    // lock screen).
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: covered,
          child: TickerMode(
            enabled: !covered,
            child: ExcludeSemantics(
              excluding: covered,
              child: IgnorePointer(
                ignoring: covered,
                child: Offstage(
                  offstage: covered,
                  child: _shares is ComposerShares
                      ? Provider<ComposerShares>.value(
                          value: _shares as ComposerShares,
                          child: widget.child,
                        )
                      : widget.child,
                ),
              ),
            ),
          ),
        ),
        if (covered) _lockScreen(context),
      ],
    );
  }

  Widget _lockScreen(BuildContext context) {
    final l10n = context.l10n;
    final prompt = Center(
      child: SingleChildScrollView(
        child: SizedBox(
          width: 320,
          child: _checking
              ? const Center(child: CircularProgressIndicator())
              : Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.lock_outline, size: 48),
                      const SizedBox(height: 16),
                      Text(l10n.lockUnlockTitle),
                      TextField(
                        controller: _pin,
                        obscureText: true,
                        keyboardType: TextInputType.number,
                        maxLength: 6,
                        decoration: InputDecoration(
                          labelText: l10n.lockPinLabel,
                          errorText: switch (_error) {
                            null => null,
                            _LockError.storageUnavailable =>
                              l10n.lockErrorStorageUnavailable,
                            _LockError.rejected => l10n.lockErrorRejected,
                            _LockError.unavailable => l10n.lockErrorUnavailable,
                          },
                        ),
                        onSubmitted: (_) => _unlock(),
                      ),
                      FilledButton(
                        onPressed: _unlock,
                        child: Text(l10n.lockUnlockButton),
                      ),
                      TextButton(
                        onPressed: () => _unlock(biometric: true),
                        child: Text(l10n.lockUseBiometrics),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );
    return Material(
      child: SafeArea(
        child: Column(
          children: [
            const LockedCallBar(),
            // The lock sits above the navigator. PIN selection needs its own overlay.
            Expanded(child: Overlay.wrap(child: prompt)),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _devices?.removeListener(_scheduleShares);
    if (widget.enableShares) {
      router.routerDelegate.removeListener(_scheduleShares);
    }
    unawaited(_shares?.dispose());
    pendingNotificationRoute.removeListener(_scheduleNotificationTap);
    WidgetsBinding.instance.removeObserver(this);
    _calls.removeListener(_callChanged);
    _groupCalls?.removeListener(_groupCallChanged);
    _pin.dispose();
    super.dispose();
  }
}
