import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../../shared/widgets/main_navigation_bar.dart';
import '../canvas/canvas_screen.dart';
import '../chat_list/chat_list_controller.dart';
import '../chat_list/chat_list_screen.dart';
import 'space_controller.dart';
import 'space_forms.dart';
import 'space_models.dart';
import 'space_ui.dart';

class SpaceDirectory extends StatefulWidget {
  const SpaceDirectory({super.key});

  @override
  State<SpaceDirectory> createState() => _SpaceDirectoryState();
}

class _SpaceDirectoryState extends State<SpaceDirectory> {
  final _action = SpaceAction();
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<SpaceController>();
    final l = context.l10n;
    final spaces = controller.spaces;
    final visible = _query.isEmpty
        ? spaces
        : spaces
              .where(
                (space) => (space.name ?? l.spacePlaceholder)
                    .toLowerCase()
                    .contains(_query),
              )
              .toList();
    final status = _action.status(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l.spaceDirectory),
        actions: [
          IconButton(
            tooltip: l.searchMessagesTooltip,
            onPressed: () => context.push('/search'),
            icon: const Icon(Icons.search),
          ),
          PopupMenuButton<String>(
            onSelected: (route) => context.push(route),
            itemBuilder: (_) => [
              PopupMenuItem(value: '/contacts', child: Text(l.contactsTitle)),
              PopupMenuItem(value: '/settings', child: Text(l.settingsTitle)),
              PopupMenuItem(
                value: '/settings/report-bug',
                child: Text(l.bugReportTitle),
              ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: const MainNavigationBar(current: MainTab.spaces),
      body: ReorderableListView(
        buildDefaultDragHandles: false,
        onReorder: (from, to) {
          if (_query.isNotEmpty || _action.busy) return;
          final target = from < to ? to - 1 : to;
          if (target == from) return;
          _action.run(
            this,
            () => controller.moveSpace(spaces[from].spaceId, target),
            () => setState(() {}),
          );
        },
        padding: const EdgeInsets.all(16),
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (controller.supported == false)
              SpaceNotice(l.spaceUnavailable)
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: () => editSpace(context),
                    icon: const Icon(Icons.add),
                    label: Text(l.spaceCreate),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => context.push('/join'),
                    icon: const Icon(Icons.link),
                    label: Text(l.spaceJoin),
                  ),
                ],
              ),
            ?status,
            if (controller.lastSyncError case final error?)
              SpaceNotice(
                spaceErrorText(l, error),
                action: IconButton(
                  tooltip: l.commonRetry,
                  onPressed: controller.sync,
                  icon: const Icon(Icons.sync),
                ),
              ),
            if (spaces.isEmpty && controller.supported != false)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(l.spaceEmpty),
              ),
            if (spaces.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: TextField(
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: l.spaceFind,
                    prefixIcon: const Icon(Icons.search),
                  ),
                  onChanged: (text) =>
                      setState(() => _query = text.trim().toLowerCase()),
                ),
              ),
            if (_query.isNotEmpty && visible.isEmpty) Text(l.spaceNoResults),
          ],
        ),
        children: [
          for (final (index, space) in visible.indexed)
            ListTile(
              key: ValueKey(space.spaceId),
              leading: SpaceAvatar(space),
              title: Text(space.name ?? l.spacePlaceholder),
              subtitle: space.description.isEmpty
                  ? null
                  : Text(
                      space.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
              onTap: () => context.go(spacePath(space.spaceId)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (space.unread + space.threadUnread > 0)
                    Badge(
                      label: Text(
                        l.spaceCount(space.unread + space.threadUnread),
                      ),
                    ),
                  if (_query.isEmpty && spaces.length > 1 && !_action.busy)
                    ReorderableDragStartListener(
                      index: index,
                      child: Tooltip(
                        message: l.spaceReorder,
                        child: const SizedBox(
                          width: 48,
                          height: 48,
                          child: Icon(Icons.drag_handle),
                        ),
                      ),
                    ),
                  if (visible.length > 1)
                    PopupMenuButton<int>(
                      enabled: !_action.busy,
                      onSelected: (to) => _action.run(
                        this,
                        () => controller.moveSpace(space.spaceId, to),
                        () => setState(() {}),
                      ),
                      itemBuilder: (_) => [
                        if (index > 0)
                          PopupMenuItem(
                            value: spaces.indexOf(visible[index - 1]),
                            child: Text(l.spaceMoveUp),
                          ),
                        if (index + 1 < visible.length)
                          PopupMenuItem(
                            value: spaces.indexOf(visible[index + 1]),
                            child: Text(l.spaceMoveDown),
                          ),
                      ],
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class SpaceAvatar extends StatelessWidget {
  const SpaceAvatar(this.space, {super.key});
  final SpaceListItem space;

  @override
  Widget build(BuildContext context) => CircleAvatar(
    child: space.emoji == null
        ? const Icon(Icons.workspaces_outline)
        : Text(space.emoji!, maxLines: 1, overflow: TextOverflow.clip),
  );
}

/// The route child stays in the same element across breakpoints. Moving it
/// between separate builders would dispose the live chat and its scroll state.
class SpaceShell extends StatelessWidget {
  const SpaceShell({super.key, required this.uri, required this.child});
  final Uri uri;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<SpaceController?>();
    final l = context.l10n;
    final unread = mainUnread(context);
    final segments = uri.pathSegments;
    final inSpace = segments.firstOrNull == 'spaces' && segments.length > 1;
    final inHomeChat = segments.firstOrNull == 'chats' && segments.length > 1;
    final inChannel =
        inSpace && segments.length >= 4 && segments[2] == 'channels';
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            context.push('/search'),
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
            context.push('/search'),
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide =
              constraints.maxWidth >= 720 &&
              constraints.maxWidth >=
                  MediaQuery.textScalerOf(context).scale(540);
          final picker = wide && inChannel;
          final homePicker =
              wide &&
              inHomeChat &&
              controller != null &&
              controller.supported != false;
          return SpaceWideNavigation(
            active: wide && controller != null && controller.supported != false,
            child: Row(
              children: [
                if (wide && controller != null && controller.supported != false)
                  SizedBox(
                    width: 64,
                    child: Material(
                      color: Theme.of(context).colorScheme.surfaceContainer,
                      child: SafeArea(
                        right: false,
                        left: false,
                        child: ListView(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          children: [
                            _rail(
                              context,
                              '/chats',
                              l.spaceHome,
                              Icons.chat_bubble_outline,
                              segments.firstOrNull == 'chats',
                              unreadCount: unread.home,
                            ),
                            _rail(
                              context,
                              '/spaces',
                              l.spaceDirectory,
                              Icons.workspaces_outline,
                              uri.path == '/spaces',
                            ),
                            for (final space in controller.spaces)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 2,
                                ),
                                child: IconButton(
                                  tooltip: space.name ?? l.spacePlaceholder,
                                  isSelected:
                                      inSpace && segments[1] == space.spaceId,
                                  style: IconButton.styleFrom(
                                    backgroundColor:
                                        inSpace && segments[1] == space.spaceId
                                        ? Theme.of(
                                            context,
                                          ).colorScheme.secondaryContainer
                                        : null,
                                  ),
                                  onPressed: () =>
                                      context.go(spacePath(space.spaceId)),
                                  icon: Badge(
                                    isLabelVisible:
                                        space.unread + space.threadUnread > 0,
                                    label: Text(
                                      l.spaceCount(
                                        space.unread + space.threadUnread,
                                      ),
                                    ),
                                    child: SpaceAvatar(space),
                                  ),
                                ),
                              ),
                            PopupMenuButton<bool>(
                              tooltip: l.spaceCreateOrJoin,
                              icon: const Icon(Icons.add),
                              onSelected: (create) => create
                                  ? editSpace(context)
                                  : context.push('/join'),
                              itemBuilder: (_) => [
                                PopupMenuItem(
                                  value: true,
                                  child: Text(l.spaceCreate),
                                ),
                                PopupMenuItem(
                                  value: false,
                                  child: Text(l.spaceJoin),
                                ),
                              ],
                            ),
                            _rail(
                              context,
                              '/updates',
                              l.navUpdates,
                              Icons.campaign_outlined,
                              uri.path == '/updates',
                              unreadCount: unread.updates,
                            ),
                            _rail(
                              context,
                              '/search',
                              l.searchMessagesTooltip,
                              Icons.search,
                              false,
                              overlay: true,
                            ),
                            _rail(
                              context,
                              '/contacts',
                              l.contactsTitle,
                              Icons.people_outline,
                              false,
                              overlay: true,
                            ),
                            _rail(
                              context,
                              '/settings/report-bug',
                              l.bugReportTitle,
                              Icons.bug_report_outlined,
                              false,
                              overlay: true,
                            ),
                            _rail(
                              context,
                              '/settings',
                              l.settingsTitle,
                              Icons.settings_outlined,
                              false,
                              overlay: true,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (picker)
                  SizedBox(
                    width: 248,
                    child: SpaceChannelList(
                      key: ValueKey(segments[1]),
                      spaceId: segments[1],
                      selected: segments[3],
                      embedded: true,
                    ),
                  ),
                if (homePicker)
                  SizedBox(
                    width: 248,
                    child: ChatListScreen(selectedId: segments[1]),
                  ),
                if (picker || homePicker) const VerticalDivider(width: 1),
                Expanded(
                  key: const ValueKey('space-route-content'),
                  child: child,
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _rail(
    BuildContext context,
    String route,
    String label,
    IconData icon,
    bool selected, {
    int unreadCount = 0,
    bool overlay = false,
  }) => IconButton(
    tooltip: label,
    onPressed: overlay ? () => context.push(route) : () => context.go(route),
    style: IconButton.styleFrom(
      backgroundColor: selected
          ? Theme.of(context).colorScheme.secondaryContainer
          : null,
    ),
    icon: Badge(
      isLabelVisible: unreadCount > 0,
      label: Text(context.l10n.spaceCount(unreadCount)),
      child: Icon(icon),
    ),
  );
}

class SpaceChannelList extends StatefulWidget {
  const SpaceChannelList({
    super.key,
    required this.spaceId,
    this.selected,
    this.embedded = false,
  });
  final String spaceId;
  final String? selected;
  final bool embedded;

  @override
  State<SpaceChannelList> createState() => _SpaceChannelListState();
}

class _SpaceChannelListState extends State<SpaceChannelList> {
  late Future<SpaceDetail?> _load;
  final _action = SpaceAction();

  @override
  void initState() {
    super.initState();
    final controller = context.read<SpaceController>();
    final id = widget.spaceId;
    final inbox = context.read<ChatListController?>();
    _load = Future.microtask(() async {
      if (inbox != null && inbox.conversations.isEmpty) {
        await inbox.loadConversations();
      }
      return controller.detail(id) ?? controller.loadDetail(id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<SpaceController>();
    final liveUnread = {
      for (final row
          in context.watch<ChatListController?>()?.conversations ?? [])
        row.id: row.unreadCount + row.threadUnreadCount,
    };
    int unread(SpaceChannelRow row) => row.isMember
        ? liveUnread[row.groupId] ?? row.unread + row.threadUnread
        : 0;
    return FutureBuilder<SpaceDetail?>(
      future: _load,
      builder: (context, snapshot) {
        final l = context.l10n;
        final id = widget.spaceId;
        final detail = controller.detail(id);
        final removed = spaceIsRemoved(controller, id);
        final showCreate = !removed && detail != null && detail.canCreateChannel;
        final enableCreate = showCreate &&
            !detail.rekeyPending &&
            detail.capacity.channelsLeft > 0;
        return Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: !widget.embedded,
            title: Text(detail?.state?.name ?? l.spacePlaceholder),
            actions: [
              if (!removed && detail != null && controller.canvas != null)
                IconButton(
                  tooltip: l.canvasTitle,
                  icon: const Icon(Icons.description_outlined),
                  onPressed: () => openCanvas(context, spaceId: id),
                ),
              if (showCreate)
                IconButton(
                  tooltip: l.channelNew,
                  icon: const Icon(Icons.add_comment_outlined),
                  onPressed: enableCreate
                      ? () => editSpaceChannel(context, detail)
                      : null,
                ),
              if (detail != null && !removed)
                PopupMenuButton<String>(
                  onSelected: (action) {
                    if (action == 'new') {
                      editSpaceChannel(context, detail);
                    } else {
                      context.go('${spacePath(id)}/$action');
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'members',
                      child: Text(l.groupMembersHeader),
                    ),
                    PopupMenuItem(
                      value: 'settings',
                      child: Text(l.settingsTitle),
                    ),
                    PopupMenuItem(
                      value: 'invites',
                      child: Text(l.spaceInvites),
                    ),
                    if (detail.canCreateChannel)
                      PopupMenuItem(
                        value: 'new',
                        enabled: enableCreate,
                        child: Text(l.channelNew),
                      ),
                  ],
                ),
            ],
          ),
          body: removed || detail == null
              ? Center(
                  child:
                      !removed &&
                          snapshot.connectionState != ConnectionState.done
                      ? const CircularProgressIndicator()
                      : Text(removed ? l.spaceRemoved : l.spaceUnavailable),
                )
              : ListView(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  children: [
                    if (detail.state?.description case final description?
                        when description.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(description),
                      ),
                    if (detail.state == null ||
                        detail.channels.any(
                          (row) => row.isMember && row.name == null,
                        ))
                      SpaceNotice(
                        l.spaceSyncNames,
                        action: IconButton(
                          tooltip: l.commonRetry,
                          onPressed: () => _action.run(
                            this,
                            () => controller.retrySync(id),
                            () => setState(() {}),
                          ),
                          icon: const Icon(Icons.sync),
                        ),
                      ),
                    if (detail.rekeyPending)
                      rekeyNotice(
                        context,
                        detail.rekeyPendingSince,
                        canManage: detail.canManage,
                        retry: detail.canManage
                            ? () => _action.run(
                                this,
                                () => controller.retrySync(id),
                                () => setState(() {}),
                              )
                            : null,
                      ),
                    if (detail.canCreateChannel &&
                        detail.capacity.channelsLeft == 0)
                      SpaceNotice(l.spaceChannelLimit),
                    ?_action.status(context),
                    if (!detail.channels.any((row) => row.isMember))
                      SpaceNotice(
                        l.spaceNoChannels,
                        action: IconButton(
                          tooltip: l.commonRetry,
                          onPressed: () => _action.run(
                            this,
                            () => controller.retrySync(id),
                            () => setState(() {}),
                          ),
                          icon: const Icon(Icons.sync),
                        ),
                      ),
                    for (final row in detail.channels.where(
                      (row) => row.category == null,
                    ))
                      _channel(context, detail, row, unread(row)),
                    for (final category in detail.categories)
                      ExpansionTile(
                        key: PageStorageKey('$id/${category.id}'),
                        initiallyExpanded: true,
                        title: Text(category.name),
                        subtitle: _categoryUnread(
                          context,
                          detail.channels
                              .where((row) => row.category == category.id)
                              .map(unread),
                        ),
                        children: [
                          for (final row in detail.channels.where(
                            (row) => row.category == category.id,
                          ))
                            _channel(context, detail, row, unread(row)),
                        ],
                      ),
                  ],
                ),
        );
      },
    );
  }

  Widget? _categoryUnread(BuildContext context, Iterable<int> counts) {
    final count = counts.fold(0, (sum, count) => sum + count);
    return count == 0 ? null : Text(context.l10n.spaceUnreadCount(count));
  }

  Widget _channel(
    BuildContext context,
    SpaceDetail detail,
    SpaceChannelRow row,
    int unread,
  ) {
    final l = context.l10n;
    final id = detail.spaceId;
    final route = spaceChannelPath(id, row.groupId);
    return ListTile(
      leading: Icon(row.isPrivate ? Icons.lock_outline : Icons.forum_outlined),
      selected: widget.selected == row.groupId,
      title: Text(
        channelTitle(l, row),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        row.archived
            ? l.spaceArchived
            : row.isDefault
            ? l.spaceDefault
            : l.spaceMembersCount(row.memberCount),
      ),
      onTap: row.isMember && widget.selected != row.groupId
          ? () => context.go(route)
          : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (unread > 0) Badge(label: Text(l.spaceCount(unread))),
          IconButton(
            tooltip: l.groupInfoTitle,
            onPressed: () => context.go('$route/details'),
            icon: const Icon(Icons.more_vert),
          ),
        ],
      ),
    );
  }
}

Widget rekeyNotice(
  BuildContext context,
  DateTime? start, {
  required bool canManage,
  VoidCallback? retry,
}) {
  final l = context.l10n;
  final material = MaterialLocalizations.of(context);
  final local = start?.toLocal();
  final date = local == null
      ? null
      : '${material.formatShortDate(local)} · ${material.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
  return SpaceNotice(
    [l.spaceRekey, ?date, if (canManage) l.spaceRekeyHint].join('\n'),
    action: retry == null
        ? null
        : IconButton(
            tooltip: l.commonRetry,
            onPressed: retry,
            icon: const Icon(Icons.sync),
          ),
  );
}
