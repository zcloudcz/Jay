import '../../shared/widgets/avatar.dart';
import 'package:calltype_core/messaging/space_state.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../../shared/models/member_names.dart';
import '../../shared/widgets/bot_badge.dart';
import 'space_controller.dart';
import 'space_error.dart';
import 'space_models.dart';
import 'space_ui.dart';

Future<void> editSpace(BuildContext context, [SpaceDetail? detail]) async {
  final controller = context.read<SpaceController>();
  final l = context.l10n;
  final state = detail?.state;
  final result = await showDialog<String>(
    context: context,
    builder: (_) => SpaceEditor(
      title: detail == null ? l.spaceCreate : l.spaceEdit,
      nameLabel: l.spaceName,
      name: state?.name ?? '',
      description: state?.description ?? '',
      emoji: state?.emoji ?? '',
      firstChannel: detail == null ? l.spaceWelcome : null,
      syncCreation: detail == null ? () => _syncCreation(controller) : null,
      hint: detail == null
          ? l.spaceCreateCapacity(
              (20 - controller.spaces.where((s) => s.role == 'owner').length)
                  .clamp(0, 20),
              (50 - controller.spaces.length).clamp(0, 50),
            )
          : null,
      save: (name, description, emoji, first, private, people, bots) async {
        if (detail == null) {
          return controller.createSpace(
            name: name,
            description: description,
            emoji: emoji.isEmpty ? null : emoji,
            defaultChannelName: first,
          );
        }
        await controller.updateSpace(
          detail.spaceId,
          name: name,
          description: description,
          emoji: emoji,
          clearEmoji: emoji.isEmpty,
        );
        return null;
      },
    ),
  );
  if (result != null && context.mounted) {
    await openSpaceDefault(context, result);
  }
}

Future<void> editSpaceChannel(
  BuildContext context,
  SpaceDetail detail, [
  SpaceChannelRow? row,
]) async {
  final controller = context.read<SpaceController>();
  final l = context.l10n;
  final created = await showDialog<String>(
    context: context,
    builder: (_) => SpaceEditor(
      title: row == null ? l.spaceCreateChannel : l.channelEdit,
      nameLabel: l.channelNameLabel,
      name: row?.name ?? '',
      description: row?.description ?? '',
      audience: row == null ? detail : null,
      syncCreation: row == null
          ? () async {
              await _syncCreation(controller);
              await controller.loadDetail(detail.spaceId);
            }
          : null,
      hint: row == null
          ? l.spaceChannelsLeft(detail.capacity.channelsLeft)
          : null,
      save: (name, description, emoji, first, private, people, bots) async {
        if (row == null) {
          return controller.createChannel(
            detail.spaceId,
            name: name,
            description: description,
            visibility: private ? 'private' : 'open',
            memberIds: private ? people : const [],
            botIds: bots,
          );
        }
        await controller.updateChannel(
          detail.spaceId,
          row.groupId,
          name: name,
          description: description,
        );
        return null;
      },
    ),
  );
  if (created != null && context.mounted) {
    context.go(spaceChannelPath(detail.spaceId, created));
  }
}

Future<void> _syncCreation(SpaceController controller) async {
  await controller.sync();
  if (controller.lastSyncError case final error?) throw error;
  if (controller.supported == false) {
    throw const SpaceFailure(SpaceError.unsupported);
  }
}

class SpaceEditor extends StatefulWidget {
  const SpaceEditor({
    super.key,
    required this.title,
    required this.nameLabel,
    required this.name,
    required this.description,
    required this.save,
    this.emoji,
    this.firstChannel,
    this.hint,
    this.audience,
    this.syncCreation,
  });

  final String title;
  final String nameLabel;
  final String name;
  final String description;
  final String? emoji;
  final String? firstChannel;
  final String? hint;
  final SpaceDetail? audience;
  final Future<void> Function()? syncCreation;
  final Future<String?> Function(
    String name,
    String description,
    String emoji,
    String firstChannel,
    bool private,
    List<String> people,
    List<String> bots,
  )
  save;

  @override
  State<SpaceEditor> createState() => _SpaceEditorState();
}

class _SpaceEditorState extends State<SpaceEditor> {
  late final _name = TextEditingController(text: widget.name);
  late final _description = TextEditingController(text: widget.description);
  late final _emoji = TextEditingController(text: widget.emoji);
  late final _first = TextEditingController(text: widget.firstChannel);
  final _form = GlobalKey<FormState>();
  final _action = SpaceAction();
  final _people = <String>{};
  final _bots = <String>{};
  bool _private = false;
  bool _syncPending = false;

  Future<void> _save() async {
    if (_syncPending) {
      // S09 queues a durable create before sending. A second create call
      // would allocate another space or channel if only the reply was lost.
      await _action.run(this, () async {
        await widget.syncCreation!();
        if (mounted) Navigator.pop(context);
      }, () => setState(() {}));
      return;
    }
    if (!_form.currentState!.validate()) return;
    await _action.run(this, () async {
      final result = await widget.save(
        _name.text.trim(),
        _description.text.trim(),
        _emoji.text.trim(),
        _first.text.trim(),
        _private,
        _people.toList(),
        _bots.toList(),
      );
      if (mounted) Navigator.pop(context, result);
    }, () => setState(() {}));
    final error = _action.error;
    if (mounted && widget.syncCreation != null && error != null) {
      final code = spaceFailureOf(error).error;
      if (code == SpaceError.offline || code == SpaceError.unknown) {
        setState(() => _syncPending = true);
      }
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    _emoji.dispose();
    _first.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final audience = widget.audience;
    return AlertDialog(
      title: Text(widget.title),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Form(
          key: _form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?_action.status(context),
              if (_syncPending) Text(l.spacePendingCreate),
              if (widget.hint case final hint?) Text(hint),
              _field(
                _name,
                widget.nameLabel,
                required: true,
                limit: maxSpaceNameLength,
              ),
              _field(
                _description,
                l.channelDescriptionLabel,
                lines: 3,
                limit: maxSpaceDescriptionLength,
              ),
              if (widget.emoji != null) _field(_emoji, l.spaceEmoji),
              if (widget.firstChannel != null) ...[
                _field(
                  _first,
                  l.channelNameLabel,
                  required: true,
                  limit: maxSpaceNameLength,
                ),
                const SizedBox(height: 12),
                Text(l.spaceOpen),
              ],
              if (audience != null) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_private ? l.spaceSelectedMembers : l.spaceOpen),
                  value: _private,
                  onChanged: _action.busy || _syncPending
                      ? null
                      : (value) => setState(() => _private = value),
                ),
                Text(l.spaceAudienceHistory),
                if (_private)
                  for (final row in audience.people.where((row) => !row.isSelf))
                    _pick(row, _people),
                if (audience.bots.isNotEmpty) Text(l.botsTitle),
                for (final row in audience.bots.where((row) => !row.isSelf))
                  _pick(row, _bots),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _action.busy ? null : () => Navigator.pop(context),
          child: Text(l.commonCancel),
        ),
        FilledButton(
          onPressed: _action.busy ? null : _save,
          child: Text(_syncPending ? l.commonRetry : l.commonSave),
        ),
      ],
    );
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool required = false,
    int lines = 1,
    int? limit,
  }) => TextFormField(
    enabled: !_action.busy && !_syncPending,
    controller: controller,
    maxLines: lines,
    decoration: InputDecoration(labelText: label),
    validator: (value) {
      final text = value?.trim() ?? '';
      if ((required && text.isEmpty) ||
          (limit != null && text.runes.length > limit)) {
        return context.l10n.spaceInvalidInput;
      }
      return null;
    },
  );

  Widget _pick(SpaceMemberRow row, Set<String> selected) => CheckboxListTile(
    secondary: UserAvatar(identityId: row.identityId, name: context.watch<LiveMemberNames?>()?.nickname(row.identityId) ?? memberTitle(context.l10n, row)),
    contentPadding: EdgeInsets.zero,
    title: NameWithBotBadge(
      name: context.watch<LiveMemberNames?>()?.nickname(row.identityId) ??
          memberTitle(context.l10n, row),
      isBot: row.isBot,
    ),
    value: selected.contains(row.identityId),
    onChanged: _action.busy || _syncPending
        ? null
        : (value) => setState(() {
            if (value == true) {
              selected.add(row.identityId);
            } else {
              selected.remove(row.identityId);
            }
          }),
  );
}

String memberTitle(AppLocalizations l, SpaceMemberRow row) =>
    row.displayName ??
    (row.userHandle.isEmpty ? l.spaceNameLoading : row.userHandle);
