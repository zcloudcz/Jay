import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import 'package:calltype_core/storage/database.dart';
import '../../features/channels/channels_controller.dart';
import '../../features/chat_list/chat_list_controller.dart';
import '../../features/mute/mute_controller.dart';
import '../../features/spaces/space_controller.dart';
import '../../l10n/l10n.dart';

enum MainTab { chats, spaces, updates }

class SpaceWideNavigation extends InheritedWidget {
  const SpaceWideNavigation({
    super.key,
    required this.active,
    required super.child,
  });
  final bool active;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<SpaceWideNavigation>()
          ?.active ??
      false;

  @override
  bool updateShouldNotify(SpaceWideNavigation oldWidget) =>
      active != oldWidget.active;
}

/// Compact navigation shared by Home, Spaces and public Updates.
class MainNavigationBar extends StatelessWidget {
  const MainNavigationBar({super.key, required this.current});

  final MainTab current;

  @override
  Widget build(BuildContext context) {
    if (SpaceWideNavigation.of(context)) return const SizedBox.shrink();
    final spaces = context.watch<SpaceController?>();
    final showSpaces = spaces != null && spaces.supported != false;
    final tabs = [
      MainTab.chats,
      if (showSpaces) MainTab.spaces,
      MainTab.updates,
    ];
    final spaceUnread =
        spaces?.spaces.fold(
          0,
          (total, s) => total + s.unread + s.threadUnread,
        ) ??
        0;
    final unread = mainUnread(context);
    Widget badge(IconData icon) => Badge(
      isLabelVisible: unread.updates > 0,
      label: Text(context.l10n.spaceCount(unread.updates)),
      child: Icon(icon),
    );
    Widget chatBadge(IconData icon) => Badge(
      isLabelVisible: unread.home > 0,
      label: Text(context.l10n.spaceCount(unread.home)),
      child: Icon(icon),
    );
    return NavigationBar(
      selectedIndex: tabs.contains(current) ? tabs.indexOf(current) : 0,
      onDestinationSelected: (index) {
        final tab = tabs[index];
        if (tab == current) return;
        context.go(switch (tab) {
          MainTab.chats => '/chats',
          MainTab.spaces => '/spaces',
          MainTab.updates => '/updates',
        });
      },
      destinations: [
        NavigationDestination(
          icon: chatBadge(Icons.chat_bubble_outline_rounded),
          selectedIcon: chatBadge(Icons.chat_bubble_rounded),
          label: showSpaces ? context.l10n.spaceHome : context.l10n.navChats,
        ),
        if (showSpaces)
          NavigationDestination(
            icon: Badge(
              isLabelVisible: spaceUnread > 0,
              label: Text(context.l10n.spaceCount(spaceUnread)),
              child: const Icon(Icons.workspaces_outline),
            ),
            label: context.l10n.spaceDirectory,
          ),
        NavigationDestination(
          icon: badge(Icons.campaign_outlined),
          // The selected state replaces `icon` entirely, so it needs the
          // badge too — posts keep arriving while Updates is open.
          selectedIcon: badge(Icons.campaign_rounded),
          label: context.l10n.navUpdates,
        ),
      ],
    );
  }
}

/// Keep the same unread totals in the compact bar and the wide rail.
({int home, int updates}) mainUnread(BuildContext context) {
  final updates = context.select<ChannelsController?, int>(
    (c) => c?.totalUnread ?? 0,
  );
  final chats = context.watch<ChatListController?>();
  final mutes = context.watch<MuteController?>();
  final rows = chats?.homeConversations ?? const <Conversation>[];
  final home =
      mutes?.unreadTotal(rows) ??
      rows.fold<int>(0, (sum, c) => sum + c.unreadCount + c.threadUnreadCount);
  return (home: home, updates: updates);
}
