import 'dart:convert';

import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'bot_delegation_labels.dart';

class BotGrantTarget {
  const BotGrantTarget(this.kind, this.id, this.name, {this.spaceId});

  final GranteeKind kind;
  final String id;
  final String name;
  final String? spaceId;
}

Future<List<BotGrantTarget>> loadBotGrantTargets(AppDatabase db) async {
  final contacts = await db.select(db.contacts).get();
  final spaces = await db.select(db.spaces).get();
  final conversations = await db.select(db.conversations).get();
  return [
    for (final contact in contacts)
      BotGrantTarget(
        GranteeKind.identity,
        contact.deviceId,
        contact.displayName ?? contact.userHandle,
      ),
    for (final space in spaces)
      if (!space.deleted)
        BotGrantTarget(GranteeKind.space, space.id, _spaceName(space)),
    for (final group in conversations)
      if (group.type == 'group' && !group.channelArchived)
        BotGrantTarget(
          GranteeKind.group,
          group.id,
          group.title ?? group.id,
          spaceId: group.spaceId,
        ),
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}

String _spaceName(Space space) {
  try {
    return SpaceState.fromJson(jsonDecode(space.stateJson ?? 'null'))?.name ??
        space.id;
  } on FormatException {
    return space.id;
  }
}

class BotGrantEditor extends StatefulWidget {
  const BotGrantEditor({
    super.key,
    required this.targets,
    required this.models,
    required this.allowedScopes,
    this.grant,
  });

  final List<BotGrantTarget> targets;
  final List<BotRunModel> models;
  final Set<BotScope> allowedScopes;
  final BotGrant? grant;

  @override
  State<BotGrantEditor> createState() => _BotGrantEditorState();
}

class _BotGrantEditorState extends State<BotGrantEditor> {
  late final _form = GlobalKey<FormState>();
  late final _label = TextEditingController(text: widget.grant?.label);
  late var _kind = widget.grant?.kind ?? GranteeKind.identity;
  late String? _target = widget.grant?.granteeId;
  late final _scopes = {...?widget.grant?.scopes};
  late final _models = {...?widget.grant?.models};
  late final _locations = {...?widget.grant?.inConversations};
  late var _direct = widget.grant?.direct ?? false;
  late int? _expiry = widget.grant?.expiresAt;
  bool _checked = false;

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  void _save() {
    setState(() => _checked = true);
    if (!_form.currentState!.validate() ||
        _scopes.isEmpty ||
        !widget.allowedScopes.containsAll(_scopes) ||
        _models.length > maxGrantModels ||
        _locations.length > maxGrantIn ||
        (_expiry != null &&
            _expiry! <= DateTime.now().millisecondsSinceEpoch)) {
      return;
    }
    Navigator.pop(
      context,
      BotGrant(
        kind: _kind,
        granteeId: _target!,
        scopes: Set.of(_scopes),
        models: _scopes.contains(BotScope.model) && _models.isNotEmpty
            ? _models.toList()
            : null,
        inConversations: _locations.isEmpty ? null : _locations.toList(),
        direct: _kind == GranteeKind.space && _direct,
        expiresAt: _expiry,
        label: _label.text.trim().isEmpty ? null : _label.text.trim(),
      ),
    );
  }

  Future<void> _pickExpiry() async {
    final today = DateUtils.dateOnly(DateTime.now());
    final old = _expiry == null
        ? today
        : DateTime.fromMillisecondsSinceEpoch(
            _expiry!.clamp(0, 8640000000000000),
          );
    final date = await showDatePicker(
      context: context,
      initialDate: old.isBefore(today) || old.year > 9998 ? today : old,
      firstDate: today,
      lastDate: DateTime(9998, 12, 31),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(old),
    );
    if (time == null || !mounted) return;
    setState(() {
      _expiry = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      ).millisecondsSinceEpoch;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final targets = {
      for (final entry in widget.targets)
        if (entry.kind == _kind) entry.id: entry.name,
      if (_target != null &&
          !widget.targets.any(
            (entry) => entry.kind == _kind && entry.id == _target,
          ))
        _target!: _target!,
    };
    final locations = {
      for (final entry in widget.targets)
        if (entry.kind == GranteeKind.group &&
            switch (_kind) {
              GranteeKind.identity => true,
              GranteeKind.space => entry.spaceId == _target && _target != null,
              GranteeKind.group => entry.id == _target,
            })
          entry.id: entry.name,
    };
    final models = {for (final model in widget.models) model.id: model.label};
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.grant == null ? l10n.delegationAdd : l10n.delegationEdit,
        ),
      ),
      body: Form(
        key: _form,
        autovalidateMode: _checked
            ? AutovalidateMode.onUserInteraction
            : AutovalidateMode.disabled,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            DropdownButtonFormField<GranteeKind>(
              initialValue: _kind,
              isExpanded: true,
              items: [
                for (final kind in GranteeKind.values)
                  DropdownMenuItem(
                    value: kind,
                    child: Text(granteeKindLabel(l10n, kind)),
                  ),
              ],
              onChanged: (kind) => setState(() {
                _kind = kind!;
                _target = null;
                _locations.clear();
                _direct = false;
              }),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey(_kind),
              initialValue: _target,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: granteeKindLabel(l10n, _kind),
              ),
              items: [
                for (final entry in targets.entries)
                  DropdownMenuItem(
                    value: entry.key,
                    child: Text(entry.value, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (target) => setState(() {
                _target = target;
                if (_kind != GranteeKind.identity) _locations.clear();
              }),
              validator: (value) =>
                  value == null ? l10n.spaceInvalidInput : null,
            ),
            if (_kind == GranteeKind.space) Text(l10n.delegationSpaceHelp),
            if (_kind == GranteeKind.group) Text(l10n.delegationGroupHelp),
            const SizedBox(height: 16),
            Text(l10n.delegationScopes),
            Wrap(
              spacing: 8,
              children: [
                for (final scope in BotScope.values)
                  FilterChip(
                    label: Text(scopeLabel(l10n, scope)),
                    selected: _scopes.contains(scope),
                    onSelected:
                        widget.allowedScopes.contains(scope) ||
                            _scopes.contains(scope)
                        ? (selected) => setState(() {
                            if (selected) {
                              _scopes.add(scope);
                            } else {
                              _scopes.remove(scope);
                              if (scope == BotScope.model) _models.clear();
                            }
                          })
                        : null,
                  ),
              ],
            ),
            if (_checked &&
                (_scopes.isEmpty || !widget.allowedScopes.containsAll(_scopes)))
              Text(l10n.delegationScopeRequired),
            if (_scopes.contains(BotScope.model))
              _RestrictionChoices(
                title: l10n.delegationModels,
                emptySelection: l10n.delegationAnyModel,
                options: models,
                selected: _models,
                limit: maxGrantModels,
                onChanged: () => setState(() {}),
              ),
            _RestrictionChoices(
              title: l10n.delegationLocations,
              emptySelection: l10n.delegationAnyLocation,
              options: locations,
              selected: _locations,
              limit: maxGrantIn,
              onChanged: () => setState(() {}),
            ),
            if (_kind == GranteeKind.space)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.delegationDirect),
                value: _direct,
                onChanged: (value) => setState(() => _direct = value),
              ),
            TextFormField(
              controller: _label,
              maxLength: maxGrantLabelLength,
              decoration: InputDecoration(labelText: l10n.delegationLabel),
              validator: (value) =>
                  (value?.trim().length ?? 0) > maxGrantLabelLength
                  ? l10n.spaceInvalidInput
                  : null,
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.delegationExpiry),
              subtitle: Text(
                _expiry == null
                    ? l10n.spaceNoExpiry
                    : delegationTime(context, _expiry!),
              ),
              onTap: _pickExpiry,
              trailing: _expiry == null
                  ? const Icon(Icons.event_outlined)
                  : IconButton(
                      tooltip: l10n.spaceNoExpiry,
                      onPressed: () => setState(() => _expiry = null),
                      icon: const Icon(Icons.clear),
                    ),
            ),
            if (_checked &&
                _expiry != null &&
                _expiry! <= DateTime.now().millisecondsSinceEpoch)
              Text(l10n.delegationFutureExpiry),
            FilledButton(onPressed: _save, child: Text(l10n.commonSave)),
          ],
        ),
      ),
    );
  }
}

class _RestrictionChoices extends StatelessWidget {
  const _RestrictionChoices({
    required this.title,
    required this.emptySelection,
    required this.options,
    required this.selected,
    required this.limit,
    required this.onChanged,
  });

  final String title;
  final String emptySelection;
  final Map<String, String> options;
  final Set<String> selected;
  final int limit;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final choices = {
      ...options,
      for (final id in selected)
        if (!options.containsKey(id)) id: id,
    };
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: Text(
        selected.isEmpty
            ? emptySelection
            : selected.map((id) => choices[id]!).join(', '),
      ),
      children: [
        for (final option in choices.entries)
          CheckboxListTile(
            title: Text(option.value),
            value: selected.contains(option.key),
            onChanged: selected.contains(option.key) || selected.length < limit
                ? (value) {
                    if (value == true) {
                      selected.add(option.key);
                    } else {
                      selected.remove(option.key);
                    }
                    onChanged();
                  }
                : null,
          ),
      ],
    );
  }
}
