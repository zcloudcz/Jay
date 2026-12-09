import 'dart:async';

import 'package:calltype_core/storage/database.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import 'package:go_router/go_router.dart';

import '../features/channels/channels_controller.dart';
import '../features/spaces/space_controller.dart';
import '../features/spaces/space_ui.dart' show spaceChannelPath, spaceIsRemoved;

/// Holds a tap received before the navigator is mounted or while Jay is locked.
final pendingNotificationRoute = ValueNotifier<String?>(null);

const notificationTapParameter = 'notificationTap';
const notificationUnavailableParameter = 'notificationUnavailable';

void openNotificationRoute(GoRouter router, String route) {
  final uri = Uri.parse(route);
  final destination = uri
      .replace(
        queryParameters: {
          ...uri.queryParameters,
          notificationTapParameter: '1',
        },
      )
      .toString();
  if (uri.path.startsWith('/channels/feed/')) {
    router.go('/updates');
    unawaited(router.push<void>(destination));
  } else {
    router.go(destination);
  }
}

/// Resolve against local data. The inbox may still be saving the first
/// message in a chat when a tap launches Jay, so watch for that row briefly.
Future<String> resolveNotificationRoute(BuildContext context, Uri uri) async {
  const fallback = '/chats?$notificationUnavailableParameter=1';
  const syncWindow = Duration(seconds: 5);
  final segments = uri.pathSegments;
  final id = segments.lastOrNull;
  if (id == null || !RegExp(r'^[A-Za-z0-9-]{1,64}$').hasMatch(id)) {
    return fallback;
  }
  try {
    if (segments.length == 3 &&
        segments[0] == 'channels' &&
        segments[1] == 'feed') {
      final channels = context.read<ChannelsController?>();
      if (channels == null) return fallback;
      if (channels.channel(id) == null) {
        await channels.sync().timeout(syncWindow);
      }
      return channels.channel(id) == null || channels.isBlocked(channelId: id)
          ? fallback
          : '/channels/feed/$id';
    }
    if (segments.length != 2 || segments.first != 'chats') return fallback;
    final db = context.read<AppDatabase?>();
    final spaces = context.read<SpaceController?>();
    if (db == null) return fallback;
    final query = db.select(db.conversations)
      ..where((row) => row.id.equals(id));
    final conversation = await query
        .watchSingleOrNull()
        .timeout(syncWindow)
        .firstWhere((row) => row != null);
    var path = '/chats/$id';
    if (conversation?.spaceId case final spaceId?) {
      if (spaces == null) return fallback;
      final detail = await spaces.loadDetail(spaceId).timeout(syncWindow);
      if (spaceIsRemoved(spaces, spaceId) ||
          detail?.channels.any((row) => row.groupId == id && row.isMember) !=
              true) {
        return fallback;
      }
      path = spaceChannelPath(spaceId, id);
    }
    final root = uri.queryParameters['thread'];
    return Uri(
      path: path,
      queryParameters:
          root != null &&
              conversation?.type == 'group' &&
              RegExp(r'^[A-Za-z0-9-]{1,64}$').hasMatch(root)
          ? {'thread': root}
          : null,
    ).toString();
  } catch (_) {
    return fallback;
  }
}
