import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../calls/call_ring.dart';
import 'local_notifier.dart';
import 'notification_service.dart';

/// The app provides FullScreenIntentAccess only on Android. Earlier Android
/// versions report that full-screen calls are already allowed.
class FullScreenPrompt extends StatefulWidget {
  const FullScreenPrompt({super.key});

  @override
  State<FullScreenPrompt> createState() => _FullScreenPromptState();
}

class _FullScreenPromptState extends State<FullScreenPrompt> {
  static const _key = 'calls:fullScreenPromptDismissed';
  bool _checked = false;

  bool get _eligible {
    final service = context.read<NotificationService?>();
    return service != null &&
        service.enabled &&
        service.permission == NotifierPermission.granted &&
        ModalRoute.of(context)?.isCurrent == true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final access = context.watch<FullScreenIntentAccess?>();
    context.watch<NotificationService?>();
    if (access == null || _checked || !_eligible) return;
    _checked = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final db = context.read<AppDatabase?>();
      if (db == null) return;
      try {
        final dismissed = await (db.select(
          db.backupState,
        )..where((row) => row.key.equals(_key))).getSingleOrNull();
        if (dismissed != null || await access.canUseFullScreenIntent()) return;
        if (!mounted) return;
        if (!_eligible) {
          _checked = false;
          return;
        }
        final open = await showDialog<bool>(
          context: context,
          builder: (context) {
            final l = context.l10n;
            return AlertDialog(
              title: Text(l.notificationsFullScreenTitle),
              content: Text(l.callsPermission),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(l.notificationsBannerDismiss),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(l.callsOpenSettings),
                ),
              ],
            );
          },
        );
        await db
            .into(db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(key: _key, value: '1'),
            );
        if (open == true) await access.requestFullScreenIntent();
      } catch (_) {
        // Best effort. The permission remains available in Settings.
      }
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
