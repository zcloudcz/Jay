import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import 'active_call.dart';

/// Reserves space above the navigator, including its dialogs. SessionOverlay
/// covers both the controls and the navigator whenever the app is locked.
class ActiveCallBar extends StatefulWidget {
  const ActiveCallBar({super.key, required this.router, required this.child});

  final GoRouter router;
  final Widget child;

  @override
  State<ActiveCallBar> createState() => _ActiveCallBarState();
}

class _ActiveCallBarState extends State<ActiveCallBar> {
  @override
  void initState() {
    super.initState();
    widget.router.routerDelegate.addListener(_routeChanged);
  }

  @override
  void didUpdateWidget(ActiveCallBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.router != oldWidget.router) {
      oldWidget.router.routerDelegate.removeListener(_routeChanged);
      widget.router.routerDelegate.addListener(_routeChanged);
    }
  }

  @override
  void dispose() {
    widget.router.routerDelegate.removeListener(_routeChanged);
    super.dispose();
  }

  void _routeChanged() {
    // Router can publish its initial route while this ancestor is building.
    Future.microtask(() {
      if (mounted && context.read<ActiveCallController?>()?.current != null) {
        setState(() {});
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // Nullable on purpose: the bar wraps EVERY route, also the ones shown
    // before (or without) the call stack exists: registration, onboarding,
    // a widget test of one screen. No controller means no call, never a
    // ProviderNotFoundException that takes the whole screen down.
    final controller = context.watch<ActiveCallController?>();
    final router = widget.router;
    final delegate = router.routerDelegate;
    // A push keeps the base URI in currentConfiguration. The last
    // match's state includes the pushed page, even on browser back.
    final config = delegate.currentConfiguration;
    final path = config.isEmpty ? null : delegate.state.uri.toString();
    final call = controller != null && controller.visibleOn(path)
        ? controller.current
        : null;
    // Keep the router in the same slot so toggling the bar preserves
    // navigation history, focus and unsent drafts.
    return Column(
      children: [
        if (call != null)
          _Controls(
            call: call,
            onReturn: () {
              if (controller?.current?.route == call.route) {
                router.push(call.route);
              }
            },
            onHangUp: () => controller?.hangUp(),
          )
        else
          const SizedBox.shrink(),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: call != null,
            // Confine route barriers to the navigator so they cannot hide
            // the preceding call controls from screen readers.
            child: Semantics(container: true, child: widget.child),
          ),
        ),
      ],
    );
  }
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.call,
    required this.onReturn,
    required this.onHangUp,
  });

  final ActiveCall call;
  final VoidCallback onReturn;
  final VoidCallback onHangUp;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final title = switch (call.kind) {
      ActiveCallKind.group =>
        call.video ? l10n.groupCallIncomingVideo : l10n.groupCallIncomingVoice,
      ActiveCallKind.direct =>
        call.video ? l10n.callEventMediaVideo : l10n.callEventMediaAudio,
    };
    final state = call.connected
        ? l10n.callStateConnected
        : l10n.callStateConnecting;
    return Material(
      color: colors.primaryContainer,
      child: SafeArea(
        bottom: false,
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                label: l10n.callReturn,
                child: InkWell(
                  onTap: onReturn,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          call.video ? Icons.videocam : Icons.call,
                          color: colors.onPrimaryContainer,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  color: colors.onPrimaryContainer,
                                ),
                              ),
                              Text(
                                state,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onPrimaryContainer,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            _HangUpButton(onHangUp),
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}

/// The lock may expose hang-up, but never call details or navigation.
class LockedCallBar extends StatelessWidget {
  const LockedCallBar({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ActiveCallController?>();
    if (controller == null || controller.current == null) {
      return const SizedBox.shrink();
    }
    final colors = Theme.of(context).colorScheme;
    return ColoredBox(
      color: colors.primaryContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 8, 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                context.l10n.callInProgress,
                style: TextStyle(color: colors.onPrimaryContainer),
              ),
            ),
            _HangUpButton(controller.hangUp),
          ],
        ),
      ),
    );
  }
}

class _HangUpButton extends StatelessWidget {
  const _HangUpButton(this.onHangUp);
  final VoidCallback onHangUp;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    return IconButton.filled(
      style: IconButton.styleFrom(
        backgroundColor: colors.error,
        foregroundColor: colors.onError,
      ),
      icon: Icon(Icons.call_end, semanticLabel: l10n.callEnd),
      onPressed: onHangUp,
    );
  }
}
