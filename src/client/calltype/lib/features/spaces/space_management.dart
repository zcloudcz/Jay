import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/spaces/space_service.dart' show RotationResult;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../../l10n/l10n.dart';
import '../../shared/widgets/bot_badge.dart';
import '../contacts/contacts_controller.dart';
import 'space_controller.dart';
import 'space_directory.dart';
import 'space_error.dart';
import 'space_forms.dart';
import 'space_models.dart';
import 'space_ui.dart';

enum SpaceManagementPage { settings, members, channel }

class SpaceManagement extends StatefulWidget {
  const SpaceManagement({
    super.key,
    required this.spaceId,
    required this.page,
    this.groupId,
  });
  final String spaceId;
  final SpaceManagementPage page;
  final String? groupId;

  @override
  State<SpaceManagement> createState() => _SpaceManagementState();
}

class _SpaceManagementState extends State<SpaceManagement> {
  final _action = SpaceAction();
  bool _loading = false;
  final _roster = ValueNotifier<SpaceChannelRoster?>(null);
  int _request = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = Provider.of<SpaceController>(context);
    if (widget.page == SpaceManagementPage.channel &&
        controller.detail(_id) != null) {
      _refreshRoster();
    }
  }

  Future<void> _refreshRoster() async {
    final request = ++_request;
    final roster = await _controller.channelRoster(_id, widget.groupId!);
    // A membership action can finish while an earlier read is in flight.
    if (mounted && request == _request) {
      setState(() => _roster.value = roster);
    }
  }

  @override
  void dispose() {
    _roster.dispose();
    super.dispose();
  }

  SpaceController get _controller => context.read<SpaceController>();
  String get _id => widget.spaceId;

  Future<void> _run(Future<void> Function() task) =>
      _action.run(this, task, () => setState(() {}));

  Future<void> _confirm(
    String title,
    String body,
    Future<void> Function() task,
  ) async {
    if (await confirmSpaceChange(context, title, body) && mounted) {
      await _run(task);
    }
  }

  @override
  void initState() {
    super.initState();
    final controller = _controller;
    if (controller.detail(_id) == null) {
      final id = _id;
      _loading = true;
      Future.microtask(() => controller.loadDetail(id)).whenComplete(() {
        if (mounted) setState(() => _loading = false);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<SpaceController>();
    final l = context.l10n;
    final detail = controller.detail(_id);
    final channel = detail?.channels
        .where((row) => row.groupId == widget.groupId)
        .firstOrNull;
    final removed = spaceIsRemoved(controller, _id);
    return Scaffold(
      appBar: AppBar(
        title: Text(switch (widget.page) {
          SpaceManagementPage.settings => l.settingsTitle,
          SpaceManagementPage.members => l.groupMembersHeader,
          SpaceManagementPage.channel =>
            channel == null ? l.groupInfoTitle : channelTitle(l, channel),
        }),
      ),
      body: detail == null || removed
          ? Center(
              child: _loading && !removed
                  ? const CircularProgressIndicator()
                  : Text(removed ? l.spaceRemoved : l.spaceUnavailable),
            )
          : ListView(
              padding: const EdgeInsets.all(12),
              children: [
                if (detail.isCompanion) SpaceNotice(l.spaceCompanion),
                ?_action.status(context),
                ...switch (widget.page) {
                  SpaceManagementPage.settings => _settings(l, detail),
                  SpaceManagementPage.members => _members(l, detail),
                  SpaceManagementPage.channel =>
                    channel == null
                        ? [SpaceNotice(l.spaceUnavailable)]
                        : _channel(l, detail, channel),
                },
              ],
            ),
    );
  }

  List<Widget> _settings(AppLocalizations l, SpaceDetail detail) {
    final manage = detail.canManage && !_action.busy;
    final state = detail.state;
    final canEdit = manage && state != null && !detail.rekeyPending;
    final settings = detail.settings;
    return [
      ListTile(
        title: Text(state?.name ?? l.spacePlaceholder),
        subtitle: Text(state?.description ?? ''),
      ),
      if (detail.rekeyPending)
        rekeyNotice(
          context,
          detail.rekeyPendingSince,
          canManage: detail.canManage,
        ),
      if (detail.canManage) ...[
        _tile(
          l.spaceEdit,
          Icons.edit_outlined,
          canEdit ? () => editSpace(context, detail) : null,
        ),
        _tile(
          l.spaceOrganize,
          Icons.sort,
          canEdit ? () => _organize(context, detail) : null,
        ),
      ],
      _switch(
        l.spaceMembersCreate,
        settings.membersCanCreateChannels,
        manage
            ? (v) => _run(
                () => _controller.updateSettings(
                  _id,
                  membersCanCreateChannels: v,
                ),
              )
            : null,
      ),
      _switch(
        l.spaceMembersInvite,
        settings.membersCanInvite,
        manage
            ? (v) => _run(
                () => _controller.updateSettings(_id, membersCanInvite: v),
              )
            : null,
      ),
      _switch(
        l.spaceCanvasMembers,
        settings.canvasEdit == 'members',
        manage
            ? (v) => _run(
                () => _controller.updateSettings(
                  _id,
                  canvasEdit: v ? 'members' : 'admins',
                ),
              )
            : null,
      ),
      _switch(
        l.spaceCanvasBots,
        settings.botsEditCanvas,
        manage
            ? (v) =>
                  _run(() => _controller.updateSettings(_id, botsEditCanvas: v))
            : null,
      ),
      if (detail.canManage)
        _tile(
          l.spaceChangeDefault,
          Icons.push_pin_outlined,
          manage ? () => _chooseDefault(detail) : null,
        ),
      if (!detail.isCompanion && detail.role != 'owner')
        _tile(
          l.spaceLeave,
          Icons.exit_to_app,
          _action.busy
              ? null
              : () => _confirm(l.spaceLeave, l.spaceLeaveWarning, () async {
                  await _controller.leave(_id);
                  if (mounted) context.go('/spaces');
                }),
        ),
      if (!detail.isCompanion && detail.role == 'owner') ...[
        SpaceNotice(l.spaceTransferFirst),
        _tile(
          l.spaceDelete,
          Icons.delete_outline,
          manage
              ? () => _confirm(l.spaceDelete, l.spaceDeleteWarning, () async {
                  await _controller.deleteSpace(_id);
                  if (mounted) context.go('/spaces');
                })
              : null,
        ),
      ],
    ];
  }

  Future<void> _chooseDefault(SpaceDetail detail) async {
    final id = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(context.l10n.spaceChangeDefault),
        children: [
          for (final row in detail.channels.where(
            (c) => !c.isPrivate && !c.archived,
          ))
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, row.groupId),
              child: Text(channelTitle(context.l10n, row)),
            ),
        ],
      ),
    );
    if (id != null && mounted) {
      await _run(() => _controller.setDefaultChannel(_id, id));
    }
  }

  List<Widget> _members(AppLocalizations l, SpaceDetail detail) => [
    ListTile(
      title: Text(l.spaceMembersCount(detail.capacity.members)),
      subtitle: Text(l.spaceMembersLeft(detail.capacity.membersLeft)),
      trailing: detail.canManage
          ? IconButton(
              tooltip: l.commonAdd,
              onPressed: _action.busy || detail.capacity.membersLeft == 0
                  ? null
                  : () => _addMember(detail),
              icon: const Icon(Icons.person_add_outlined),
            )
          : null,
    ),
    ListTile(title: Text(l.spacePeople)),
    for (final person in detail.people) _member(l, detail, person),
    ListTile(title: Text(l.botsTitle)),
    for (final bot in detail.bots) _member(l, detail, bot),
  ];

  Widget _member(AppLocalizations l, SpaceDetail detail, SpaceMemberRow row) {
    final menu = <String, String>{};
    if (detail.canManage && !row.isSelf && row.role != 'owner') {
      if (row.role == 'member' || detail.role == 'owner') {
        menu['remove'] = l.spaceRemoveMember;
      }
      if (detail.role == 'owner' && !row.isBot) {
        if (row.role == 'admin') {
          menu['member'] = l.groupRemoveAdmin;
        } else {
          menu['admin'] = l.groupMakeAdmin;
        }
        menu['owner'] = l.spaceTransfer;
      }
    }
    return _memberTile(l, row, trailing: _memberMenu(l, row, menu));
  }

  Widget _memberTile(
    AppLocalizations l,
    SpaceMemberRow row, {
    Key? key,
    Widget? trailing,
    VoidCallback? onTap,
  }) {
    final role = switch (row.role) {
      'owner' => l.channelRoleOwner,
      'admin' => l.groupRoleAdmin,
      _ => l.spaceMemberRole,
    };
    return ListTile(
      key: key,
      onTap: onTap,
      leading: Icon(
        row.isBot ? Icons.smart_toy_outlined : Icons.person_outline,
      ),
      title: NameWithBotBadge(name: memberTitle(l, row), isBot: row.isBot),
      subtitle: Text(
        [
          if (row.userHandle.isNotEmpty) row.userHandle,
          role,
          if (row.isSelf) l.groupMemberYou,
        ].join(' · '),
      ),
      trailing: trailing,
    );
  }

  Widget? _memberMenu(
    AppLocalizations l,
    SpaceMemberRow row,
    Map<String, String> menu,
  ) => menu.isEmpty
      ? null
      : PopupMenuButton<String>(
          enabled: !_action.busy,
          tooltip: l.groupMemberActions,
          onSelected: (action) {
            if (action == 'remove') {
              _confirm(
                l.spaceRemoveMember,
                l.spaceRemoveWarning,
                () => _controller.removeMember(_id, row.identityId),
              );
            } else if (action == 'owner') {
              _confirm(
                l.spaceTransfer,
                l.spaceTransferWarning,
                () => _controller.transferOwnership(_id, row.identityId),
              );
            } else {
              _run(() => _controller.setRole(_id, row.identityId, action));
            }
          },
          itemBuilder: (_) => [
            for (final entry in menu.entries)
              PopupMenuItem(value: entry.key, child: Text(entry.value)),
          ],
        );

  Future<void> _addMember(SpaceDetail detail) async {
    final contacts = context.read<ContactsController?>()?.contacts ?? [];
    final members = {
      ...detail.people.map((row) => row.identityId),
      ...detail.bots.map((row) => row.identityId),
    };
    final available = contacts
        .where((c) => !members.contains(c.deviceId))
        .toList();
    final l = context.l10n;
    final selected = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(l.spaceAddMember),
        children: [
          if (available.isEmpty)
            SimpleDialogOption(child: Text(l.spaceNoContacts)),
          for (final (index, contact) in available.indexed)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, index),
              child: NameWithBotBadge(
                name: contact.displayName ?? contact.userHandle,
                isBot: contact.isBot,
              ),
            ),
        ],
      ),
    );
    if (selected == null || !mounted) return;
    final contact = available[selected];
    if (contact.isBot &&
        !await confirmSpaceChange(
          context,
          l.spaceAddMember,
          l.spaceBotWarning,
        )) {
      return;
    }
    if (mounted) await _run(() => _controller.addMember(_id, contact.deviceId));
  }

  List<Widget> _channel(
    AppLocalizations l,
    SpaceDetail detail,
    SpaceChannelRow row,
  ) {
    final self = [
      ...detail.people,
      ...detail.bots,
    ].where((r) => r.isSelf).firstOrNull;
    final manage =
        !detail.isCompanion &&
        (detail.isAdmin || row.managers.contains(self?.identityId));
    final enabled = manage && !_action.busy;
    final archive = row.archived ? l.spaceRestore : l.spaceArchive;
    return [
      ListTile(
        leading: Icon(
          row.isPrivate ? Icons.lock_outline : Icons.forum_outlined,
        ),
        title: Text(row.isPrivate ? l.spacePrivate : l.spaceOpen),
        subtitle: Text(l.spaceMembersCount(row.memberCount)),
      ),
      if (row.deviceCount > 0)
        SpaceNotice(l.spaceChannelDevices(row.deviceCount)),
      if (row.description.isNotEmpty) ListTile(title: Text(row.description)),
      if (row.archived) SpaceNotice(l.spaceArchived),
      if (row.isDefault)
        SpaceNotice(
          l.spaceDefault,
          action: detail.canManage
              ? IconButton(
                  tooltip: l.spaceChangeDefault,
                  onPressed: enabled ? () => _chooseDefault(detail) : null,
                  icon: const Icon(Icons.push_pin_outlined),
                )
              : null,
        ),
      if (row.rekeyPending || detail.rekeyPending)
        rekeyNotice(
          context,
          row.rekeyPendingSince ?? detail.rekeyPendingSince,
          canManage: manage,
          retry: enabled ? () => _run(() => _controller.retrySync(_id)) : null,
        ),
      if (detail.joinedAt case final date? when row.isMember)
        SpaceNotice(
          '${l.spaceHistoryBoundary}\n${MaterialLocalizations.of(context).formatShortDate(date.toLocal())}',
        ),
      if (row.isMember)
        ListTile(
          key: const ValueKey('channel-bot-talk'),
          leading: const Icon(Icons.smart_toy_outlined),
          title: Text(l.botTalkTitle),
          onTap: () =>
              context.push('${spaceChannelPath(_id, row.groupId)}/bot-talk'),
        ),
      if (manage) ...[
        _tile(
          l.channelEdit,
          Icons.edit_outlined,
          enabled &&
                  row.name != null &&
                  !row.archived &&
                  !row.rekeyPending &&
                  !detail.rekeyPending &&
                  row.isMember
              ? () => editSpaceChannel(context, detail, row)
              : null,
        ),
        if (!row.isDefault) ...[
          _tile(
            archive,
            Icons.archive_outlined,
            enabled
                ? () => _confirm(
                    archive,
                    l.spaceArchiveWarning,
                    () => _controller.setChannelArchived(
                      _id,
                      row.groupId,
                      archived: !row.archived,
                    ),
                  )
                : null,
          ),
          _tile(
            l.channelDelete,
            Icons.delete_outline,
            enabled
                ? () =>
                      _confirm(l.channelDelete, l.spaceDeleteWarning, () async {
                        await _controller.deleteChannel(_id, row.groupId);
                        if (mounted) context.go(spacePath(_id));
                      })
                : null,
          ),
          _tile(
            l.spaceVisibility,
            Icons.lock_outline,
            enabled &&
                    row.isMember &&
                    !row.archived &&
                    !row.rekeyPending &&
                    !detail.rekeyPending
                ? () => _confirm(
                    row.isPrivate ? l.spaceOpen : l.spaceSelectedMembers,
                    row.isPrivate
                        ? l.spaceAudienceHistory
                        : l.spaceCloseWarning,
                    () async {
                      final result = await _controller.setVisibility(
                        _id,
                        row.groupId,
                        row.isPrivate ? 'open' : 'private',
                      );
                      if (result == RotationResult.busy) {
                        throw const SpaceFailure(SpaceError.rekeyPending);
                      }
                      if (result == RotationResult.superseded) {
                        throw const SpaceFailure(SpaceError.conflict);
                      }
                    },
                  )
                : null,
          ),
        ],
      ],
      if (_roster.value case final roster?) ...[
        if (!roster.membersKnown)
          SpaceNotice(
            row.isMember
                ? l.chatListCannotConnect
                : l.spaceChannelMembersUnknown,
          ),
        for (final bots in [false, true]) ...[
          const Divider(),
          ListTile(title: Text(bots ? l.botsTitle : l.spacePeople)),
          if (!bots && !row.isPrivate)
            SpaceNotice(l.spaceChannelOpenPeopleNote),
          if (bots && detail.bots.isEmpty)
            SpaceNotice(l.spaceChannelNoBotsInSpace),
          if (roster.canManage &&
              (bots ? roster.addableBots : roster.addablePeople).isNotEmpty)
            ListTile(
              key: ValueKey(bots ? 'channel-add-bot' : 'channel-add-people'),
              leading: Icon(
                bots ? Icons.smart_toy_outlined : Icons.person_add_outlined,
              ),
              title: Text(
                bots ? l.spaceChannelAddBot : l.spaceChannelAddPeople,
              ),
              onTap: _action.busy ? null : () => _pickChannelMembers(bots),
            ),
          for (final member in roster.members.where((m) => m.isBot == bots))
            _memberTile(
              l,
              member,
              trailing: roster.canRemove(member)
                  ? IconButton(
                      key: ValueKey('channel-remove-${member.identityId}'),
                      tooltip: l.spaceRemoveMember,
                      icon: const Icon(Icons.person_remove_outlined),
                      onPressed: _action.busy
                          ? null
                          : () => _confirm(
                              l.spaceRemoveMember,
                              [
                                l.spaceChannelRemoveConfirm(
                                  memberTitle(l, member),
                                  channelTitle(l, row),
                                ),
                                if (row.isPrivate) l.spaceChannelKeyChange,
                              ].join('\n'),
                              () async {
                                await _controller.removeChannelMember(
                                  _id,
                                  row.groupId,
                                  member.identityId,
                                );
                                if (mounted) await _refreshRoster();
                              },
                            ),
                    )
                  : null,
            ),
        ],
      ],
    ];
  }

  Future<void> _pickChannelMembers(bool bots) async {
    final action = SpaceAction();
    final controller = _controller;
    final id = _id;
    final group = widget.groupId!;
    Widget picker(BuildContext sheet, StateSetter rebuild) {
      final l = sheet.l10n;
      void add(SpaceMemberRow member) {
        action.run(
          this,
          () async {
            await controller.addChannelMember(id, group, member.identityId);
            if (mounted) await _refreshRoster();
            if (bots && sheet.mounted) {
              ScaffoldMessenger.of(sheet).showSnackBar(
                SnackBar(
                  content: Text(l.spaceChannelBotAdded(memberTitle(l, member))),
                ),
              );
            }
          },
          () {
            if (sheet.mounted) rebuild(() {});
          },
        );
      }

      return ValueListenableBuilder(
        valueListenable: _roster,
        builder: (context, roster, _) => ListView(
          children: [
            ListTile(
              title: Text(
                bots ? l.spaceChannelAddBot : l.spaceChannelAddPeople,
              ),
              trailing: const CloseButton(),
            ),
            ?action.status(context),
            if (roster != null && roster.canManage)
              for (final member
                  in bots ? roster.addableBots : roster.addablePeople)
                _memberTile(
                  l,
                  member,
                  key: ValueKey('channel-add-${member.identityId}'),
                  onTap: action.busy ? null : () => add(member),
                ),
          ],
        ),
      );
    }

    // Keep the access notice above the modal barrier while the picker stays open.
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      builder: (context) => ScaffoldMessenger(
        child: Scaffold(
          body: SafeArea(child: StatefulBuilder(builder: picker)),
        ),
      ),
    );
  }

  Widget _tile(String title, IconData icon, VoidCallback? tap) => ListTile(
    leading: Icon(icon),
    title: Text(title),
    onTap: tap,
    enabled: tap != null,
  );

  Widget _switch(String title, bool value, ValueChanged<bool>? change) =>
      SwitchListTile(title: Text(title), value: value, onChanged: change);

  Future<void> _organize(BuildContext context, SpaceDetail detail) async {
    final controller = _controller;
    await showDialog<void>(
      context: context,
      builder: (_) => _ArrangeChannels(
        detail: detail,
        save: (categories, order) => controller.arrangeChannels(
          detail.spaceId,
          categories: categories,
          order: order,
        ),
      ),
    );
  }
}

class _ArrangeChannels extends StatefulWidget {
  const _ArrangeChannels({required this.detail, required this.save});
  final SpaceDetail detail;
  final Future<void> Function(List<SpaceCategory>, List<SpaceOrderEntry>) save;

  @override
  State<_ArrangeChannels> createState() => _ArrangeChannelsState();
}

class _ArrangeChannelsState extends State<_ArrangeChannels> {
  late final _categories = [...widget.detail.categories];
  late final _order = [
    for (final row in widget.detail.channels)
      SpaceOrderEntry(id: row.groupId, category: row.category),
  ];
  final _action = SpaceAction();

  void _move<T>(List<T> rows, int from, int to) =>
      setState(() => rows.insert(to, rows.removeAt(from)));

  Future<void> _category([int? index]) async {
    final l = context.l10n;
    var name = index == null ? '' : _categories[index].name;
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.spaceCategory),
        content: TextFormField(
          initialValue: name,
          onChanged: (value) => name = value,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, name.trim()),
            child: Text(l.commonSave),
          ),
        ],
      ),
    );
    if (value == null || value.isEmpty || !mounted) return;
    setState(() {
      if (index == null) {
        _categories.add(SpaceCategory(id: const Uuid().v4(), name: value));
      } else {
        _categories[index] = SpaceCategory(
          id: _categories[index].id,
          name: value,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return AlertDialog(
      title: Text(l.spaceOrganize),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ?_action.status(context),
            TextButton.icon(
              onPressed: _action.busy ? null : _category,
              icon: const Icon(Icons.create_new_folder_outlined),
              label: Text(l.spaceCategoryAdd),
            ),
            for (final (i, category) in _categories.indexed)
              ListTile(
                title: Text(category.name),
                onTap: _action.busy ? null : () => _category(i),
                trailing: _orderMenu(
                  i,
                  _categories.length,
                  (to) => _move(_categories, i, to),
                  onDelete: () async {
                    if (await confirmSpaceChange(
                          context,
                          l.commonDelete,
                          l.spaceCategoryWarning,
                        ) &&
                        mounted) {
                      setState(() {
                        _categories.removeAt(i);
                        for (var j = 0; j < _order.length; j++) {
                          final row = _order[j];
                          if (row.category == category.id) {
                            _order[j] = SpaceOrderEntry(id: row.id);
                          }
                        }
                      });
                    }
                  },
                ),
              ),
            const Divider(),
            for (final (i, entry) in _order.indexed)
              ListTile(
                title: Text(
                  channelTitle(
                    l,
                    widget.detail.channels.firstWhere(
                      (row) => row.groupId == entry.id,
                    ),
                  ),
                ),
                subtitle: DropdownButton<String>(
                  isExpanded: true,
                  value: _categories.any((row) => row.id == entry.category)
                      ? entry.category
                      : '',
                  items: [
                    DropdownMenuItem(
                      value: '',
                      child: Text(l.spaceUncategorized),
                    ),
                    for (final category in _categories)
                      DropdownMenuItem(
                        value: category.id,
                        child: Text(
                          category.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _action.busy
                      ? null
                      : (id) => setState(() {
                          _order[i] = SpaceOrderEntry(
                            id: entry.id,
                            category: id == '' ? null : id,
                          );
                        }),
                ),
                trailing: _orderMenu(
                  i,
                  _order.length,
                  (to) => _move(_order, i, to),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _action.busy ? null : () => Navigator.pop(context),
          child: Text(l.commonCancel),
        ),
        FilledButton(
          onPressed: _action.busy
              ? null
              : () => _action.run(this, () async {
                  await widget.save(_categories, _order);
                  if (context.mounted) Navigator.pop(context);
                }, () => setState(() {})),
          child: Text(l.commonSave),
        ),
      ],
    );
  }

  Widget _orderMenu(
    int index,
    int count,
    ValueChanged<int> move, {
    VoidCallback? onDelete,
  }) {
    final l = context.l10n;
    return PopupMenuButton<int>(
      enabled: !_action.busy && (count > 1 || onDelete != null),
      onSelected: (value) => value < 0 ? onDelete?.call() : move(value),
      itemBuilder: (_) => [
        if (index > 0)
          PopupMenuItem(value: index - 1, child: Text(l.spaceMoveUp)),
        if (index + 1 < count)
          PopupMenuItem(value: index + 1, child: Text(l.spaceMoveDown)),
        if (onDelete != null)
          PopupMenuItem(value: -1, child: Text(l.commonDelete)),
      ],
    );
  }
}
