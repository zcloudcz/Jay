import 'dart:async';

import 'package:calltype_core/network/group_dtos.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:intl/intl.dart';
import '../../core/network/signalr_client.dart';
import '../../l10n/l10n.dart';
import '../../shared/widgets/avatar.dart';
import '../../shared/widgets/bot_badge.dart';
import '../../shared/widgets/main_navigation_bar.dart';
import '../chat/chat_delete_dialogs.dart';
import '../chat/chat_deletion.dart';
import '../contacts/contacts_controller.dart';
import '../devices/device_service.dart';
import '../devices/devices_screen.dart' show LinkWebButton;
import '../mute/mute_controller.dart';
import '../mute/mute_dialog.dart' show muteIcon;
import '../notifications/full_screen_prompt.dart';
import '../notifications/notifications_screen.dart';
import '../organization/business_banner.dart';
import '../privacy/block_controller.dart';
import 'chat_list_controller.dart';

/// Live conversations from the device database, including offline history.
class ChatListScreen extends StatefulWidget {
  const ChatListScreen({
    super.key,
    this.selectedId,
    this.notificationUnavailable = false,
  });

  final bool notificationUnavailable;

  final String? selectedId;
  @override
  State<ChatListScreen> createState() => _ChatListScreenState();
}

class _ChatListScreenState extends State<ChatListScreen> {
  bool _loading = true;
  bool _error = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    // Mute icons are a nicety: a failed GET /mutes must not turn the whole
    // list into an error, so it runs on the side and errors are dropped.
    final mutes = context.read<MuteController?>();
    if (mutes != null) unawaited(mutes.load().catchError((Object _) {}));
    try {
      await Future.wait([
        context.read<ChatListController>().loadConversations(),
        context.read<ContactsController>().loadContacts(),
      ]);
      if (mounted) {
        setState(() {
          _loading = false;
          _error = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = true;
        });
      }
    }
  }

  Future<void> _connect() async {
    try {
      await context.read<SignalRClient>().connect();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.chatListCannotConnect)),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ChatListController>();
    final contactsController = context.watch<ContactsController>();
    final contacts = contactsController.contacts;
    final network = context.watch<SignalRClient>();
    final devices = context.watch<DeviceService>();
    // Spec 2026-11-14-go-live A8: a blocked person's 1:1 chat is hidden
    // (Settings > Privacy > Blocked people brings it back). Optional so
    // screens pumped without it still build.
    final blocks = context.watch<BlockController?>();
    final rows = [
      for (final c in controller.homeConversations)
        if (c.type != 'direct' || !(blocks?.isBlocked(c.id) ?? false)) c,
    ];
    // Optional so screens pumped without it (older tests) still build.
    final mutes = context.watch<MuteController?>();
    final canDelete = context.watch<ChatDeletionService?>() != null;
    // Web/desktop width: a visible overflow button next to each row (right
    // click works too); phones use long press and swipe (spec D1).
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final l10n = context.l10n;
    final wideNavigation = SpaceWideNavigation.of(context);
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: widget.selectedId == null,
        title: widget.selectedId == null ? const Text('Jay') : Text(l10n.spaceHome),
        actions: [
          if (widget.selectedId == null) ...[
            // Spec 2026-11-08-chat-extras: searches this device's history.
            IconButton(
              key: const ValueKey('chat-list-search'),
              icon: const Icon(Icons.search_rounded),
              tooltip: l10n.searchMessagesTooltip,
              onPressed: () => context.push('/search'),
            ),
            IconButton(
              icon: const Icon(Icons.group_add_outlined),
              tooltip: l10n.chatListNewGroup,
              onPressed: () => context.push('/groups/create'),
            ),
            // Link UX A2: linking the web or a computer was three levels deep
            // in Settings; it is what people look for on this screen.
            const LinkWebButton(),
            IconButton(
              icon: const Icon(Icons.qr_code),
              tooltip: l10n.chatListMyIdentity,
              onPressed: () => context.push('/settings/identity'),
            ),
            PopupMenuButton<String>(
              onSelected: (route) => context.push(route),
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: '/settings',
                  child: Text(l10n.settingsTitle),
                ),
                PopupMenuItem(
                  value: '/settings/report-bug',
                  child: Text(l10n.bugReportTitle),
                ),
              ],
            ),
          ] else
            IconButton(
              icon: const Icon(Icons.group_add_outlined),
              tooltip: l10n.chatListNewGroup,
              onPressed: () => context.push('/groups/create'),
            ),
        ],
      ),
      body: Column(
        children: [
          if (!network.connected)
            MaterialBanner(
              content: Text(l10n.chatListOffline),
              actions: [
                TextButton(onPressed: _connect, child: Text(l10n.chatListReconnect)),
              ],
            ),
          // Web only, until answered or dismissed: the browser allows the
          // permission prompt only from a click (spec section 2).
          const NotificationPermissionBanner(),
          const FullScreenPrompt(),
          if (widget.notificationUnavailable)
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: Text(l10n.spaceUnavailable),
            ),
          // Decision 7: "cannot verify" deletes nothing and says so; a
          // verified removal says that the chats were deleted.
          if (devices.status != CompanionStatus.ok)
            ListTile(
              leading: const Icon(Icons.warning_amber_rounded),
              title: Text(
                devices.status == CompanionStatus.removed
                    ? l10n.devicesRemovedNotice
                    : l10n.devicesCannotVerify,
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error || controller.error != null
                ? Center(
                    child: TextButton(
                      onPressed: _load,
                      child: Text(
                        l10n.chatListLoadFailed,
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : rows.isEmpty
                ? Center(
                    // First-run users looked for a place to enter a friend's
                    // code and found none: the only route was the unlabeled
                    // chat FAB. Give the empty state an explicit action.
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Text(
                            l10n.chatListEmpty,
                            textAlign: TextAlign.center,
                          ),
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: () => context.push('/contacts'),
                          icon: const Icon(Icons.person_add_rounded),
                          label: Text(l10n.chatListAddContact),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (context, index) {
                      final row = rows[index];
                      final muteMode = mutes?.modeOf(row.id) ?? MuteMode.off;
                      final matches = contacts.where(
                        (c) => c.deviceId == row.id,
                      );
                      final contact = matches.isEmpty ? null : matches.first;
                      // A non-contact 1:1 peer: its public profile instead
                      // of the raw device id (spec contacts-from-replies C4).
                      final peer =
                          row.title != null ||
                              contact != null ||
                              row.type == 'group'
                          ? null
                          : contactsController.peerProfile(row.id);
                      final title =
                          row.title ??
                          contact?.displayName ??
                          contact?.userHandle ??
                          peer?.label ??
                          row.id;
                      final business = row.organizationId != null;
                      void actions() => showChatActions(
                        context,
                        conversationId: row.id,
                        title: title,
                        group: row.type == 'group',
                        business: business,
                        hasContact: contact != null,
                      );
                      final hasActions = mutes != null || canDelete;
                      final tile = ListTile(
                        leading: row.type == 'direct'
                            ? UserAvatar(identityId: row.id, name: title)
                            : LetterAvatar(name: title),
                        title: NameWithBotBadge(
                          name: title,
                          isBot: contact?.isBot ?? peer?.isBot ?? false,
                        ),
                        subtitle: Row(
                          children: [
                            if (row.organizationName != null) ...[
                              BusinessBadge(
                                organizationName: row.organizationName!,
                              ),
                              const SizedBox(width: 4),
                            ],
                            Flexible(
                              child: Text(
                                row.type == 'group'
                                    ? l10n.chatListGroupConversation
                                    : l10n.chatListEncryptedConversation,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                if (row.lastMessageAt != null)
                                  Text(
                                    DateFormat.Hm(l10n.localeName).format(
                                      row.lastMessageAt!.toLocal(),
                                    ),
                                  ),
                                if (muteMode != MuteMode.off)
                                  Icon(
                                    muteIcon(muteMode),
                                    size: 16,
                                    semanticLabel: muteMode == MuteMode.bots
                                        ? l10n.muteStateBots
                                        : l10n.muteStateAll,
                                  ),
                                if (row.threadUnreadCount > 0)
                                  Badge(
                                    label: Text(l10n.threadUnreadCount(row.threadUnreadCount)),
                                    child: const Icon(Icons.forum_outlined, size: 18),
                                  ),
                                if (row.unreadCount > 0)
                                  Badge(
                                    label: Text('${row.unreadCount}'),
                                    // A muted chat keeps its count (the user
                                    // may still want to know) but greyed out,
                                    // like the app badge that ignores it.
                                    backgroundColor: muteMode == MuteMode.off
                                        ? null
                                        : Theme.of(context).disabledColor,
                                  ),
                              ],
                            ),
                            if (wide && hasActions)
                              IconButton(
                                key: ValueKey('chat-row-menu-${row.id}'),
                                icon: const Icon(Icons.more_vert_rounded),
                                tooltip: l10n.chatListRowActions,
                                onPressed: actions,
                              ),
                          ],
                        ),
                        selected: widget.selectedId == row.id,
                        onTap: widget.selectedId == row.id
                            ? null
                            : () {
                                final route = '/chats/${row.id}';
                                if (wideNavigation) {
                                  context.go(route);
                                } else {
                                  context.push(route);
                                }
                              },
                        // Mute, delete, leave, delete contact (spec
                        // 2026-11-09-delete-chats-contacts D1).
                        onLongPress: hasActions ? actions : null,
                      );
                      final withRightClick = GestureDetector(
                        onSecondaryTap: hasActions ? actions : null,
                        child: tile,
                      );
                      if (wide || !canDelete) return withRightClick;
                      // Phones: swipe left asks to delete; the row goes when
                      // the database stream drops it, never by the swipe.
                      return Dismissible(
                        key: ValueKey('chat-swipe-${row.id}'),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          color: Theme.of(context).colorScheme.errorContainer,
                          alignment: AlignmentDirectional.centerEnd,
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Icon(
                            Icons.delete_outline_rounded,
                            color: Theme.of(
                              context,
                            ).colorScheme.onErrorContainer,
                            semanticLabel: l10n.chatDeleteChat,
                          ),
                        ),
                        confirmDismiss: (_) async {
                          await confirmDeleteChat(
                            context,
                            conversationId: row.id,
                            group: row.type == 'group',
                            business: business,
                          );
                          return false;
                        },
                        child: withRightClick,
                      );
                    },
                  ),
          ),
        ],
      ),
      // Labeled FAB: an icon-only bubble did not read as "add contact / start
      // chat" next to the similar-looking "New group" action in the app bar.
      bottomNavigationBar: const MainNavigationBar(current: MainTab.chats),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => context.push('/contacts'),
        tooltip: l10n.chatListNewChat,
        icon: const Icon(Icons.chat_rounded),
        label: Text(l10n.chatListNewChat),
      ),
    );
  }
}
