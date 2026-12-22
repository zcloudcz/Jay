import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../core/network/group_call_manager.dart';
import '../../l10n/l10n.dart';
import '../../shared/models/member_names.dart';
import '../../shared/widgets/avatar.dart';
import 'audio_output_button.dart';
import 'call_screen.dart' show CallToggle;

/// Localized text for a [GroupCallError] (call screen and chat snackbars).
String groupCallErrorText(AppLocalizations l10n, GroupCallError error) =>
    switch (error) {
      GroupCallError.cannotStart => l10n.callErrorCannotStart,
      GroupCallError.full => l10n.groupCallErrorFull,
      GroupCallError.ended => l10n.groupCallErrorEnded,
      GroupCallError.removed => l10n.groupCallErrorRemoved,
      GroupCallError.nobodyJoined => l10n.groupCallErrorNobodyJoined,
      GroupCallError.busy => l10n.callBusyElsewhere,
      GroupCallError.elsewhere => l10n.groupCallErrorElsewhere,
      GroupCallError.archived => l10n.groupCallErrorArchived,
      GroupCallError.switched => l10n.groupCallErrorSwitched,
    };

/// `/group-call/<groupId>`: the incoming ring (Join / Decline), the in-call
/// grid, or the end state of a group call (spec 2026-11-08 section 7).
class GroupCallScreen extends StatelessWidget {
  const GroupCallScreen({
    super.key,
    required this.manager,
    required this.groupId,
    this.groupTitle,
    this.onClose,
  });

  final GroupCallManager manager;
  final String groupId;

  /// The group's local name; null shows the generic title.
  final String? groupTitle;

  /// Leaves the screen. Defaults to popping, or opening the group chat when
  /// there is nothing to pop; a test seam like SessionOverlay.openCall.
  final void Function(BuildContext context)? onClose;

  void _close(BuildContext context) {
    if (onClose != null) return onClose!(context);
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/chats/$groupId');
    }
  }

  String _name(BuildContext context, String deviceId) =>
      manager.isMine(deviceId)
      ? context.l10n.groupCallYou
      : context.watch<LiveMemberNames?>()?.nickname(manager.identityOf(deviceId)) ??
            manager.nameOf(deviceId) ??
            (deviceId.length > 8 ? deviceId.substring(0, 8) : deviceId);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: manager,
    builder: (context, _) {
      final l10n = context.l10n;
      final id = groupId.toLowerCase();
      final ring = manager.incoming;
      final Widget body;
      if (manager.inCall && manager.groupId == id) {
        body = _inCall(context);
      } else if (!manager.inCall && ring != null && ring.groupId == id) {
        body = _incoming(context, ring);
      } else {
        body = _ended(context);
      }
      return Scaffold(
        appBar: AppBar(title: Text(groupTitle ?? l10n.groupCallTitle)),
        body: SafeArea(child: body),
      );
    },
  );

  Widget _incoming(BuildContext context, IncomingGroupCall ring) {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              alignment: AlignmentDirectional.bottomEnd,
              children: [
                UserAvatar(
                  identityId: manager.identityOf(ring.callerId),
                  name: _name(context, ring.callerId),
                  radius: 40,
                ),
                const CircleAvatar(radius: 14, child: Icon(Icons.groups_rounded, size: 20)),
              ],
            ),
            const SizedBox(height: 16),
            Text(
              groupTitle ?? l10n.groupCallTitle,
              style: Theme.of(context).textTheme.headlineSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              l10n.groupCallCalling(_name(context, ring.callerId)),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            Text(
              ring.video
                  ? l10n.groupCallIncomingVideo
                  : l10n.groupCallIncomingVoice,
              style: Theme.of(context).textTheme.labelMedium,
            ),
            const SizedBox(height: 32),
            Wrap(
              spacing: 16,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: () async {
                    final ok = await manager.acceptIncoming();
                    final error = manager.error;
                    if (!ok && error != null) {
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(groupCallErrorText(l10n, error)),
                        ),
                      );
                    }
                  },
                  icon: Icon(
                    ring.video ? Icons.videocam_rounded : Icons.call_rounded,
                  ),
                  label: Text(l10n.groupCallJoin),
                ),
                OutlinedButton.icon(
                  onPressed: () {
                    manager.declineIncoming();
                    _close(context);
                  },
                  icon: const Icon(Icons.call_end),
                  label: Text(l10n.callDecline),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _inCall(BuildContext context) {
    final l10n = context.l10n;
    final peers = manager.peers;
    final status = manager.phase == GroupCallPhase.joining
        ? l10n.callStateConnecting
        : peers.isEmpty
        ? l10n.groupCallWaiting
        : l10n.groupCallParticipants(peers.length + 1);
    final tiles = <Widget>[
      _Tile(
        identityId: manager.localIdentity,
        name: l10n.groupCallYou,
        renderer:
            manager.isVideo &&
                !manager.isCameraOff &&
                manager.localRenderer != null
            ? manager.localRenderer
            : null,
        mirror: true,
        muted: manager.isMuted,
      ),
      for (final peer in peers)
        _Tile(
          key: ValueKey(peer.deviceId),
          identityId: manager.identityOf(peer.deviceId),
          name: _name(context, peer.deviceId),
          renderer: manager.isVideo && peer.hasVideo ? peer.renderer : null,
          status: peer.failed
              ? l10n.groupCallPeerFailed
              : peer.connected
              ? null
              : l10n.callStateConnecting,
        ),
    ];
    return Column(
      children: [
        Expanded(
          // Every tile on screen at once (at most 6), no scrolling: columns
          // follow the orientation, the aspect ratio fills the space.
          child: LayoutBuilder(
            builder: (context, box) {
              final count = tiles.length;
              final landscape = box.maxWidth > box.maxHeight;
              final columns = count <= 1
                  ? 1
                  : landscape
                  ? (count <= 3 ? count : 3)
                  : (count <= 2 ? 1 : 2);
              final rows = (count / columns).ceil();
              const gap = 8.0;
              final width = (box.maxWidth - gap * (columns + 1)) / columns;
              final height = (box.maxHeight - gap * (rows + 1)) / rows;
              return GridView.count(
                physics: const NeverScrollableScrollPhysics(),
                padding: const EdgeInsets.all(gap),
                crossAxisCount: columns,
                mainAxisSpacing: gap,
                crossAxisSpacing: gap,
                childAspectRatio: height > 0 ? width / height : 1,
                children: tiles,
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(status, textAlign: TextAlign.center),
        ),
        for (final hint in [
          if (manager.cameraUnavailable)
            l10n.groupCallCameraUnavailable
          else if (manager.cameraOffByDefault)
            l10n.groupCallCameraOffHint,
          if (manager.nobodyRung && peers.isEmpty) l10n.groupCallNobodyRung,
        ])
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              hint,
              style: Theme.of(context).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 16,
          runSpacing: 12,
          alignment: WrapAlignment.center,
          children: [
            CallToggle(
              active: manager.isMuted,
              onPressed: manager.toggleMute,
              icon: Icons.mic,
              activeIcon: Icons.mic_off,
              label: l10n.callMic,
              activeLabel: l10n.callMicOff,
            ),
            CallToggle(
              active: manager.isSpeakerMuted,
              onPressed: manager.toggleSpeaker,
              icon: Icons.hearing,
              activeIcon: Icons.hearing_disabled,
              label: l10n.callMuteSound,
              activeLabel: l10n.callSoundOff,
            ),
            ?audioOutputButton(context),
            if (manager.isVideo)
              CallToggle(
                active: manager.isCameraOff,
                onPressed: manager.toggleCamera,
                icon: Icons.videocam,
                activeIcon: Icons.videocam_off,
                label: l10n.callCamera,
                activeLabel: l10n.callCameraOff,
              ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
                foregroundColor: Theme.of(context).colorScheme.onError,
              ),
              onPressed: () async {
                await manager.leave();
                manager.reset();
                if (context.mounted) _close(context);
              },
              icon: const Icon(Icons.call_end),
              label: Text(l10n.groupCallLeave),
            ),
          ],
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _ended(BuildContext context) {
    final l10n = context.l10n;
    final error = manager.error;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.groups_rounded, size: 64),
            const SizedBox(height: 16),
            Text(
              error == null ? l10n.callEnded : groupCallErrorText(l10n, error),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: () {
                manager.reset();
                _close(context);
              },
              child: Text(l10n.callClose),
            ),
          ],
        ),
      ),
    );
  }
}

/// One participant: video when there is some, else a letter avatar.
class _Tile extends StatelessWidget {
  const _Tile({
    super.key,
    required this.name,
    required this.identityId,
    this.renderer,
    this.mirror = false,
    this.status,
    this.muted = false,
  });

  final String name;
  final String identityId;
  final RTCVideoRenderer? renderer;
  final bool mirror;
  final String? status;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: ColoredBox(
        color: scheme.surfaceContainerHighest,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (renderer != null)
              RTCVideoView(
                renderer!,
                mirror: mirror,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
              )
            else
              Center(child: UserAvatar(identityId: identityId, name: name, radius: 32)),
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: Row(
                children: [
                  if (muted) const Icon(Icons.mic_off, size: 16),
                  Expanded(
                    child: Text(
                      status == null ? name : '$name · $status',
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
