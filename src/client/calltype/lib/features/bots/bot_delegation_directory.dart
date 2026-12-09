import 'dart:async';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import 'bot_delegation_screen.dart';
import 'bot_delegation_service.dart';
import 'bot_grant_editor.dart';

/// Discovers management access through the authenticated bot state exchange.
class BotDelegationDirectory extends StatefulWidget {
  const BotDelegationDirectory({super.key, required this.bot});

  final Contact bot;

  @override
  State<BotDelegationDirectory> createState() => _BotDelegationDirectoryState();
}

class _BotDelegationDirectoryState extends State<BotDelegationDirectory> {
  late final BotDelegationService _service;
  late final StreamSubscription<String> _changes;
  BotDelegationSnapshot? _snapshot;

  String get _id => widget.bot.deviceId;
  String get _name => widget.bot.displayName ?? widget.bot.userHandle;

  @override
  void initState() {
    super.initState();
    _service = context.read<BotDelegationService>();
    _changes = _service.changes.where((id) => id == _id).listen((_) {
      unawaited(_read());
    });
    unawaited(_read(refresh: true));
  }

  Future<void> _read({bool refresh = false}) async {
    try {
      final snapshot = await _service.snapshot(_id);
      if (!mounted) return;
      setState(() => _snapshot = snapshot);
      if (refresh) {
        final loaded = await _service.load(_id);
        if (mounted) setState(() => _snapshot = loaded);
      }
    } catch (_) {
      // An unreachable bot can still have a cached report.
    }
  }

  @override
  void dispose() {
    unawaited(_changes.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    if (snapshot == null || !snapshot.answered) return const SizedBox.shrink();
    final l10n = context.l10n;
    if (snapshot.keyMismatch) {
      return ListTile(
        leading: const Icon(Icons.warning_amber_outlined),
        title: Text(_name),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.delegationKeyMismatch),
            if (snapshot.root case final root?)
              Text(l10n.delegationPinned(root.keyFp)),
            if (snapshot.ownFingerprint case final fingerprint?)
              Text(l10n.delegationOwnKey(fingerprint)),
          ],
        ),
      );
    }
    if (!snapshot.isMine) return const SizedBox.shrink();
    final database = context.read<AppDatabase>();
    final api = context.read<ApiClient?>();
    return Card(
      child: ListTile(
        leading: const Icon(Icons.admin_panel_settings_outlined),
        title: Text(_name),
        subtitle: Text(l10n.delegationTitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => BotDelegationScreen(
              service: _service,
              initial: snapshot,
              botName: _name,
              loadTargets: () => loadBotGrantTargets(database),
              loadModels: () async =>
                  (await api?.getBotMenu(_id))?.run?.models ?? const [],
            ),
          ),
        ),
      ),
    );
  }
}
