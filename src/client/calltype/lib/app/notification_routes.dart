import 'dart:async';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import 'package:go_router/go_router.dart';

import '../features/channels/channels_controller.dart';
import '../features/groups/group_conversation.dart';
import '../features/spaces/space_controller.dart';
import '../features/spaces/space_models.dart';
import '../features/spaces/space_ui.dart' show spaceChannelPath, spaceIsRemoved;

/// Holds a tap received before the navigator is mounted or while Jay is locked.
final pendingNotificationRoute = ValueNotifier<String?>(null);

const notificationTapParameter = 'notificationTap';
const notificationUnavailableParameter = 'notificationUnavailable';

/// [ringingCallPeer]: the peer of a 1:1 call that rings in the app right
/// now. WHY: `go()` below replaces the stack, and with it the incoming call
/// screen; the overlay opens that screen once per call, so after a tap on
/// the "Incoming call" notification the user stood in the chat with no way
/// to accept (1.9.0, D5). The call screen is put back on top.
void openNotificationRoute(
  GoRouter router,
  String route, {
  String? ringingCallPeer,
}) {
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
  if (ringingCallPeer != null && !uri.path.startsWith('/call/')) {
    unawaited(router.push<void>('/call/$ringingCallPeer'));
  }
}

/// The channel [id] of a space this identity is a member of, from the
/// space details already built. A channel may be open (and may have a call)
/// before any conversation row exists for it: the row is created by the
/// first message, a group call creates none.
({String spaceId, SpaceChannelRow row})? memberChannel(
  SpaceController? spaces,
  String id,
) {
  if (spaces == null) return null;
  for (final space in spaces.spaces) {
    final detail = spaces.detail(space.spaceId);
    if (detail == null) continue;
    for (final channel in detail.channels) {
      if (channel.groupId == id && channel.isMember) {
        return (spaceId: space.spaceId, row: channel);
      }
    }
  }
  return null;
}

/// [memberChannel] for a tap that may come before the spaces were built
/// (a cold start from the notification): rebuilds the list and the details
/// from local rows first, and with [refresh] asks the server.
Future<({String spaceId, SpaceChannelRow row})?> _findMemberChannel(
  SpaceController? spaces,
  String id, {
  required bool refresh,
  required Duration window,
}) async {
  if (spaces == null) return null;
  final known = memberChannel(spaces, id);
  if (known != null && !refresh) return known;
  // One window for the whole pass, however many spaces there are: a tap
  // must not hang on a slow network.
  return _loadMemberChannel(
    spaces,
    id,
    refresh,
  ).timeout(window, onTimeout: () => memberChannel(spaces, id));
}

Future<({String spaceId, SpaceChannelRow row})?> _loadMemberChannel(
  SpaceController spaces,
  String id,
  bool refresh,
) async {
  try {
    await spaces.load();
    for (final space in spaces.spaces) {
      if (!refresh && spaces.detail(space.spaceId) != null) continue;
      await spaces.loadDetail(space.spaceId, refresh: refresh);
      final found = memberChannel(spaces, id);
      if (found != null) return found;
    }
  } catch (_) {
    // Offline or slow: what is known decides.
  }
  return memberChannel(spaces, id);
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
    // Read before the first await (the context may be gone after it).
    final api = context.read<ApiClient?>();
    if (db == null) return fallback;
    final query = db.select(db.conversations)
      ..where((row) => row.id.equals(id));
    var conversation = await query.getSingleOrNull();
    if (conversation == null) {
      // No row: a first message that is still being saved, or a channel or
      // group nobody wrote in yet. The second is the normal case of a group
      // call alert (a call stores no message), so a channel this identity
      // is a member of opens without a row, like the router's own fallback
      // for `/chats/<id>`, and an ordinary group gets its row now. Known
      // channels first, then the server's word on the group, then the row,
      // then the spaces from the server.
      var channel = await _findMemberChannel(
        spaces,
        id,
        refresh: false,
        window: syncWindow,
      );
      if (channel == null && api != null) {
        // A group created a moment ago whose first event here is a call.
        final group = await ensureGroupConversation(
          db,
          api,
          id,
        ).timeout(syncWindow, onTimeout: () => null);
        if (group?.spaceId != null) {
          // A channel of a space this device has not built yet.
          channel = await _findMemberChannel(
            spaces,
            id,
            refresh: true,
            window: syncWindow,
          );
          if (channel == null) return fallback;
        } else if (group != null) {
          conversation = await query.getSingleOrNull();
        }
      }
      if (channel == null && conversation == null) {
        try {
          conversation = await query
              .watchSingleOrNull()
              .timeout(syncWindow)
              .firstWhere((row) => row != null);
        } on TimeoutException {
          channel = await _findMemberChannel(
            spaces,
            id,
            refresh: true,
            window: syncWindow,
          );
          if (channel == null) return fallback;
        }
      }
      if (channel != null) {
        return spaceIsRemoved(spaces!, channel.spaceId)
            ? fallback
            : spaceChannelPath(channel.spaceId, id);
      }
    }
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
