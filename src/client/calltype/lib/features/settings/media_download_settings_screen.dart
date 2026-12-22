import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../media/media_auto_download.dart';

const _mib = 1024 * 1024;
const _limits = [1, 5, 10, 25];

void _failed(BuildContext context) {
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(context.l10n.mediaSettingsFailed)));
}

class MediaDownloadSettingsScreen extends StatefulWidget {
  const MediaDownloadSettingsScreen({super.key});
  @override
  State<MediaDownloadSettingsScreen> createState() => _MediaSettingsState();
}

class _MediaSettingsState extends State<MediaDownloadSettingsScreen> {
  bool _busy = false;
  int _cap = 10;

  Future<void> _save(MediaAutoSettings settings) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await context.read<MediaAutoSettingsStore>().setGlobal(settings);
    } catch (_) {
      if (mounted) _failed(context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<MediaAutoSettingsStore>().global;
    final l = context.l10n;
    final cap = _limits.contains(s.image ~/ _mib) ? s.image ~/ _mib : _cap;
    return Scaffold(
      appBar: AppBar(title: Text(l.settingsMedia)),
      body: ListView(
        children: [
          SwitchListTile(
            title: Text(l.mediaAutoImages),
            value: s.image > 0,
            onChanged: _busy
                ? null
                : (v) {
                    _cap = cap;
                    _save(s.copyWith(image: v ? cap * _mib : 0));
                  },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              children: [
                for (final n in _limits)
                  ChoiceChip(
                    label: Text(l.mediaLimit(n)),
                    selected: cap == n,
                    onSelected: _busy || s.image == 0
                        ? null
                        : (_) => _save(s.copyWith(image: n * _mib)),
                  ),
              ],
            ),
          ),
          SwitchListTile(
            title: Text(l.mediaAutoVoice),
            subtitle: Text(l.mediaLimit(2)),
            value: s.voice > 0,
            onChanged: _busy
                ? null
                : (v) => _save(s.copyWith(voice: v ? 2 * _mib : 0)),
          ),
          const Divider(),
          SwitchListTile(
            title: Text(l.mediaStrangers),
            value: s.strangers,
            onChanged: _busy ? null : (v) => _save(s.copyWith(strangers: v)),
          ),
        ],
      ),
    );
  }
}

Future<void> showMediaDownloadDialog(
  BuildContext context,
  String id, {
  required bool stranger,
}) async {
  final store = context.read<MediaAutoSettingsStore>();
  final l = context.l10n;
  final s = store.global;
  String limit(int bytes) => bytes == 0 || (stranger && !s.strangers)
      ? l.mediaManual
      : l.mediaLimit(bytes ~/ _mib);
  final summary = [
    '${l.mediaKindImage} · ${limit(s.image)}',
    '${l.mediaKindVoice} · ${limit(s.voice)}',
    '${l.mediaStrangers} · ${s.strangers ? l.mediaAutomatic : l.mediaManual}',
  ].join('\n');
  final choices = {
    null: l.mediaUseDefault,
    MediaAutoOverride.auto: l.mediaAutomatic,
    MediaAutoOverride.manual: l.mediaManual,
  };
  final pick = await showDialog<int>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text(l.settingsMedia),
      children: [
        for (final (index, entry) in choices.entries.indexed)
          ListTile(
            title: Text(entry.value),
            subtitle: entry.key == null ? Text(summary) : null,
            leading: Icon(
              store.overrideFor(id) == entry.key
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off,
            ),
            selected: store.overrideFor(id) == entry.key,
            onTap: () => Navigator.pop(ctx, index),
          ),
      ],
    ),
  );
  if (pick == null) return;
  try {
    await store.setOverride(id, choices.keys.elementAt(pick));
  } catch (_) {
    if (context.mounted) _failed(context);
  }
}
