import 'package:calltype_core/network/api_client.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/network/conflict_code.dart';
import '../../l10n/l10n.dart';
import '../../shared/widgets/avatar.dart';
import '../contacts/member_picker.dart';
import '../../shared/widgets/bot_badge.dart';
import '../privacy/block_controller.dart';
import '../privacy/chat_safety.dart';
import '../privacy/user_safety_actions.dart';
import 'group_info_controller.dart';
import 'group_topic_widgets.dart';

/// Group info (spec 2026-11-13-group-topics rows 12/13): the name, the full
/// topic (selectable), "Edit topic" for admins and the members with their
/// roles. Admins get a per-member menu to promote or demote other people.
class GroupInfoScreen extends StatefulWidget {
  const GroupInfoScreen({super.key});

  @override
  State<GroupInfoScreen> createState() => _GroupInfoScreenState();
}

class _GroupInfoScreenState extends State<GroupInfoScreen> {
  @override
  void initState() {
    super.initState();
    final controller = context.read<GroupInfoController>();
    if (controller.loading) controller.load();
  }

  bool _changingMembers = false;

  bool _canManageMembers(GroupInfoController controller) =>
      controller.isAdmin &&
      !controller.business &&
      controller.conversation != null &&
      controller.conversation!.spaceId == null;

  Future<void> _changeMember(
    GroupInfoController controller, [
    GroupMemberInfo? remove,
  ]) async {
    if (_changingMembers || controller.busy || !_canManageMembers(controller)) {
      return;
    }
    final l = context.l10n;
    final api = context.read<ApiClient>();
    String? id;
    if (remove == null) {
      final contact = await pickNewMember(
        context,
        controller.members.map((m) => m.deviceId),
      );
      id = contact?.deviceId;
    } else {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l.spaceRemoveMember),
          content: Text(controller.nameOf(remove)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.commonCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l.spaceRemoveMember),
            ),
          ],
        ),
      );
      if (confirmed == true) id = remove.deviceId;
    }
    if (!mounted || id == null || !_canManageMembers(controller)) return;
    setState(() => _changingMembers = true);
    try {
      if (remove == null) {
        await api.addGroupMember(controller.groupId, id);
      } else {
        await api.removeGroupMember(controller.groupId, id);
      }
    } catch (error) {
      if (!mounted) return;
      final full =
          remove == null && conflictCode(error) == 'group_device_limit';
      _snack(full ? l.groupDeviceLimit : l.backupErrorUnknown);
    } finally {
      if (mounted) await controller.load();
      if (mounted) setState(() => _changingMembers = false);
    }
  }

  void _snack(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _editTopic(GroupInfoController controller) async {
    final text = await showEditTopicDialog(
      context,
      controller.topic?.topic ?? '',
    );
    if (text == null || !mounted) return;
    final l10n = context.l10n;
    final result = await controller.setTopic(text);
    if (!mounted) return;
    _snack(groupTopicResultText(l10n, result));
  }

  Future<void> _setRole(
    GroupInfoController controller,
    GroupMemberInfo member,
    bool admin,
  ) async {
    final l10n = context.l10n;
    final error = await controller.setRole(member, admin);
    if (error == null || !mounted) return;
    _snack(switch (error) {
      GroupRoleError.lastAdmin => l10n.groupRoleErrorLastAdmin,
      GroupRoleError.bot => l10n.groupRoleErrorBot,
      GroupRoleError.notAdmin => l10n.groupRoleErrorNotAdmin,
      GroupRoleError.unsupported => l10n.groupRoleErrorUnsupported,
      GroupRoleError.failed => l10n.groupRoleErrorFailed,
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<GroupInfoController>();
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final name = controller.conversation?.title ?? controller.groupId;
    final topic = controller.topic?.topic ?? '';
    final Widget body;
    if (controller.loading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (controller.loadFailed) {
      body = Center(
        child: TextButton(
          onPressed: controller.load,
          child: Text(l10n.groupInfoLoadFailed, textAlign: TextAlign.center),
        ),
      );
    } else {
      body = ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          ListTile(
            leading: LetterAvatar(name: name),
            title: Text(name, style: theme.textTheme.titleLarge),
          ),
          // No topic section in business groups (spec row 11).
          if (!controller.business) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text(
                l10n.groupTopicLabel,
                style: theme.textTheme.titleSmall,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: topic.isEmpty
                  ? Text(
                      l10n.groupTopicNone,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    )
                  : SelectableText(
                      topic,
                      key: const ValueKey('group-info-topic'),
                    ),
            ),
            if (controller.canEditTopic)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const ValueKey('group-info-edit-topic'),
                    onPressed: controller.busy
                        ? null
                        : () => _editTopic(controller),
                    icon: const Icon(Icons.edit_outlined),
                    label: Text(l10n.groupTopicEdit),
                  ),
                ),
              ),
          ],
          const Divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              l10n.groupMembersHeader,
              style: theme.textTheme.titleSmall,
            ),
          ),
          if (_canManageMembers(controller))
            ListTile(
              key: const ValueKey('group-add-member'),
              leading: const Icon(Icons.person_add_outlined),
              title: Text(l10n.spaceAddMember),
              onTap: controller.busy || _changingMembers
                  ? null
                  : () => _changeMember(controller),
            ),
          for (final member in controller.members)
            _memberTile(context, controller, member),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(l10n.groupInfoTitle)),
      body: body,
    );
  }

  Widget _memberTile(
    BuildContext context,
    GroupInfoController controller,
    GroupMemberInfo member,
  ) {
    final l10n = context.l10n;
    final self = controller.isSelf(member);
    final name = self ? l10n.groupMemberYou : controller.nameOf(member);
    final labels = [
      if (member.role == 'admin') l10n.groupRoleAdmin,
      if (member.role == 'auditor') l10n.groupRoleAuditor,
      if (member.isBot && member.role != 'auditor') l10n.groupRoleBot,
    ];
    final removeMember =
        _canManageMembers(controller) && !self && member.role != 'auditor';
    final makeAdmin = controller.canMakeAdmin(member);
    final removeAdmin = controller.canRemoveAdmin(member);
    // Spec 2026-11-14-go-live A7: report / block another member; not in
    // business groups (the organization handles conduct there) and never
    // the auditor.
    final blocks = context.watch<BlockController?>();
    final safety =
        blocks != null &&
        !self &&
        !controller.business &&
        member.role != 'auditor';
    final blocked = safety && blocks.isBlocked(member.deviceId);
    final subtitle = [
      ?controller.profileNameOf(member),
      if (member.userHandle != null && member.userHandle != name)
        member.userHandle!,
      ...labels,
    ].join(' · ');
    return ListTile(
      key: ValueKey('group-member-${member.deviceId}'),
      leading: UserAvatar(identityId: member.deviceId, name: name),
      title: NameWithBotBadge(name: name, isBot: member.isBot),
      subtitle: subtitle.isEmpty ? null : Text(subtitle),
      trailing: makeAdmin || removeAdmin || removeMember || safety
          ? PopupMenuButton<_MemberAction>(
              key: ValueKey('group-member-menu-${member.deviceId}'),
              tooltip: l10n.groupMemberActions,
              enabled: !controller.busy && !_changingMembers,
              onSelected: (action) => switch (action) {
                _MemberAction.makeAdmin => _setRole(controller, member, true),
                _MemberAction.removeAdmin => _setRole(
                  controller,
                  member,
                  false,
                ),
                _MemberAction.remove => _changeMember(controller, member),
                _MemberAction.report => reportPersonFromMenu(
                  context,
                  personId: member.deviceId,
                  name: name,
                  conversationId: controller.groupId,
                  groupId: controller.groupId,
                ),
                _MemberAction.block => confirmAndBlockUser(
                  context,
                  id: member.deviceId,
                  name: name,
                ),
                _MemberAction.unblock => unblockUser(
                  context,
                  id: member.deviceId,
                  name: name,
                ),
              },
              itemBuilder: (_) => [
                if (makeAdmin)
                  PopupMenuItem(
                    key: const ValueKey('group-make-admin'),
                    value: _MemberAction.makeAdmin,
                    child: Text(l10n.groupMakeAdmin),
                  ),
                if (removeAdmin)
                  PopupMenuItem(
                    key: const ValueKey('group-remove-admin'),
                    value: _MemberAction.removeAdmin,
                    child: Text(l10n.groupRemoveAdmin),
                  ),
                if (removeMember)
                  PopupMenuItem(
                    key: const ValueKey('group-remove-member'),
                    value: _MemberAction.remove,
                    child: Text(l10n.spaceRemoveMember),
                  ),
                if (safety) ...[
                  PopupMenuItem(
                    key: const ValueKey('group-report-member'),
                    value: _MemberAction.report,
                    child: Text(l10n.userReport),
                  ),
                  PopupMenuItem(
                    key: ValueKey(
                      blocked ? 'group-unblock-member' : 'group-block-member',
                    ),
                    value: blocked
                        ? _MemberAction.unblock
                        : _MemberAction.block,
                    child: Text(blocked ? l10n.userUnblock : l10n.userBlock),
                  ),
                ],
              ],
            )
          : null,
    );
  }
}

enum _MemberAction { remove, makeAdmin, removeAdmin, report, block, unblock }
