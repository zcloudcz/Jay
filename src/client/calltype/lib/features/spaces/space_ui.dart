import 'package:calltype_core/spaces/space_service.dart' show SpaceKeyState;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import 'space_controller.dart';
import 'space_error.dart';
import 'space_models.dart';

String spacePath(String id) => '/spaces/$id';
String spaceChannelPath(String id, String group) =>
    '/spaces/$id/channels/$group';

bool spaceIsRemoved(SpaceController controller, String id) =>
    controller.detail(id)?.keyState == SpaceKeyState.removed ||
    controller.removedSpaces.any((row) => row.spaceId == id);

String channelTitle(AppLocalizations l, SpaceChannelRow channel) =>
    channel.name ?? (channel.isPrivate ? l.spacePrivate : l.spaceChannel);

String spaceErrorText(AppLocalizations l, Object error) {
  final failure = spaceFailureOf(error);
  return switch (failure.error) {
    SpaceError.invalidLink => l.spaceInvalidLink,
    SpaceError.inviteUnusable ||
    SpaceError.keyUnverified => l.spaceInvalidInvite,
    SpaceError.spaceFull => l.spaceFull,
    SpaceError.deviceLimit => l.spaceDeviceLimit,
    SpaceError.botsNotAllowed => l.spaceBotsDenied,
    SpaceError.businessConversationRequired => l.spaceBusinessRequired,
    SpaceError.spaceLimit => l.spaceLimit,
    SpaceError.channelLimit => l.spaceChannelLimit,
    SpaceError.inviteLimit => l.spaceInviteLimit,
    SpaceError.rekeyPending => l.spaceRekey,
    SpaceError.companion => l.spaceCompanion,
    SpaceError.ownerMustTransfer => l.spaceTransferFirst,
    SpaceError.defaultChannel => l.spaceChangeDefault,
    SpaceError.missingKey => l.spaceSyncNames,
    SpaceError.notFound ||
    SpaceError.notAllowed ||
    SpaceError.unsupported => l.spaceUnavailable,
    SpaceError.rateLimited =>
      failure.retryAfter == null
          ? l.spaceRateLimit
          : l.spaceRetryDelay(failure.retryAfter!.inSeconds),
    SpaceError.offline => l.chatListCannotConnect,
    SpaceError.openChannel => l.spaceChannelOpenPeopleNote,
    SpaceError.alreadyMember => l.spaceAlreadyMember,
    SpaceError.invalidInput => l.spaceInvalidInput,
    _ => l.backupErrorUnknown,
  };
}

Future<void> openSpaceDefault(
  BuildContext context,
  String id, {
  bool refresh = true,
}) async {
  final detail = await context.read<SpaceController>().loadDetail(
    id,
    refresh: refresh,
  );
  if (!context.mounted) return;
  final channel = detail?.defaultChannelId;
  context.go(channel == null ? spacePath(id) : spaceChannelPath(id, channel));
}

class SpaceNotice extends StatelessWidget {
  const SpaceNotice(
    this.message, {
    super.key,
    this.action,
    this.icon = Icons.info_outline,
  });
  final String message;
  final Widget? action;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Card(
    child: ListTile(
      leading: Icon(icon),
      title: Text(message),
      trailing: action,
    ),
  );
}

/// Keeps progress and typed errors local to this surface, so failed edits
/// keep their input and server codes never appear in the UI.
class SpaceAction {
  bool busy = false;
  Object? error;

  Future<void> run(
    State state,
    Future<void> Function() task,
    VoidCallback rebuild,
  ) async {
    if (busy) return;
    busy = true;
    error = null;
    rebuild();
    try {
      await task();
    } on Object catch (failure) {
      error = failure;
    } finally {
      busy = false;
      if (state.mounted) rebuild();
    }
  }

  Widget? status(BuildContext context) => busy
      ? const LinearProgressIndicator()
      : error == null
      ? null
      : SpaceNotice(
          spaceErrorText(context.l10n, error!),
          icon: Icons.error_outline,
        );
}

Future<bool> confirmSpaceChange(
  BuildContext context,
  String action,
  String description,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(action),
        content: Text(description),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;
