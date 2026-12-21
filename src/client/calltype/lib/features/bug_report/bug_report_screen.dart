import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat, NumberFormat;

import '../../l10n/l10n.dart';
import 'bug_report.dart';
import 'bug_report_wiring.dart';

enum _Action { load, preview, send, share }

class BugReportScreen extends StatefulWidget {
  const BugReportScreen({super.key, this.service, this.share});

  final BugReportService? service;
  final Future<bool> Function(BugReport)? share;

  @override
  State<BugReportScreen> createState() => _BugReportScreenState();
}

class _BugReportScreenState extends State<BugReportScreen> {
  late final BugReportService _service;
  final _note = TextEditingController();
  final _shareKey = GlobalKey();
  BugReport? _report;
  _Action? _busy;
  BugReportResult? _result;
  bool _fileError = false;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? bugReportService(context);
    _run(_Action.load);
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _run(_Action action) async {
    if (_busy != null) return;
    setState(() {
      _busy = action;
      _fileError = false;
      if (action == _Action.send) _result = null;
    });
    try {
      final report = await _service.prepare(_note.text);
      if (!mounted) return;
      setState(() => _report = report);
      switch (action) {
        case _Action.load:
          return;
        case _Action.preview:
          final pretty = const JsonEncoder.withIndent(
            '  ',
          ).convert(jsonDecode(report.json));
          await Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (context) => Scaffold(
                appBar: AppBar(title: Text(context.l10n.bugReportShow)),
                body: SafeArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: SelectableText(
                      pretty,
                      textDirection: TextDirection.ltr,
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                  ),
                ),
              ),
            ),
          );
        case _Action.share:
          final box =
              _shareKey.currentContext!.findRenderObject()! as RenderBox;
          final origin = box.localToGlobal(Offset.zero) & box.size;
          await (widget.share?.call(report) ??
              shareBugReport(report, origin: origin));
        case _Action.send:
          final result = await _service.send(report);
          if (!mounted) return;
          _result = result;
          if (result == BugReportResult.queued) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(context.l10n.bugReportSent)));
            if (ModalRoute.of(context)?.isCurrent == true) {
              Navigator.of(context).pop();
            }
          }
      }
    } catch (_) {
      _fileError = true;
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final report = _report;
    final error = _fileError
        ? l.bugReportFileError
        : switch (_result) {
            BugReportResult.failed => l.bugReportFailed,
            BugReportResult.tooSoon => l.bugReportTooSoon,
            BugReportResult.supportUnavailable => l.bugReportUnavailable,
            _ => null,
          };
    final ready = _busy == null && report != null;
    final emphasize = _result == BugReportResult.failed;
    return Scaffold(
      appBar: AppBar(title: Text(l.bugReportTitle)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  Text(l.bugReportIntro),
                  TextField(
                    controller: _note,
                    minLines: 3,
                    maxLines: 6,
                    maxLength: bugReportNoteMax,
                    readOnly: _busy != null,
                    decoration: InputDecoration(
                      labelText: l.bugReportNote,
                      alignLabelWithHint: true,
                      border: const OutlineInputBorder(),
                      helperText: l.bugReportHelper,
                      helperMaxLines: 6,
                    ),
                  ),
                  if (report != null)
                    _summary(report, l, theme, ready)
                  else if (_busy != null)
                    const LinearProgressIndicator(),
                  if (error != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        error,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  if (report == null && _busy == null)
                    TextButton(
                      onPressed: () => _run(_Action.load),
                      child: Text(l.commonRetry),
                    ),
                  FilledButton.icon(
                    onPressed: ready ? () => _run(_Action.send) : null,
                    icon: _busy == _Action.send
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send_outlined),
                    label: Text(l.bugReportSend),
                  ),
                  OutlinedButton.icon(
                    key: _shareKey,
                    onPressed: ready ? () => _run(_Action.share) : null,
                    style: emphasize
                        ? OutlinedButton.styleFrom(
                            backgroundColor: theme.colorScheme.primaryContainer,
                            foregroundColor:
                                theme.colorScheme.onPrimaryContainer,
                          )
                        : null,
                    icon: const Icon(Icons.ios_share),
                    label: Text(l.bugReportShare),
                  ),
                  Text(l.bugReportReadable, style: theme.textTheme.bodySmall),
                  Text(l.bugReportRetention, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _summary(
    BugReport report,
    AppLocalizations l,
    ThemeData theme,
    bool ready,
  ) {
    final size = NumberFormat(
      '0.00',
      l.localeName,
    ).format(report.logBytes / 1024);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6,
          children: [
            Text(l.bugReportSummary, style: theme.textTheme.titleMedium),
            Text(
              '${l.bugReportEvents}  ${report.events} · ${l.sizeKilobytes(size)}',
            ),
            Text(_range(report, l)),
            Text(l.settingsVersion(report.appVersion)),
            Text([
              '${report.platform} ${report.osVersion}'.trim(),
              if (report.deviceModel.isNotEmpty) report.deviceModel,
            ].join(', ')),
            Text('${l.bugReportRecipient} · ${_service.handle}'),
            TextButton.icon(
              onPressed: ready ? () => _run(_Action.preview) : null,
              icon: const Icon(Icons.article_outlined),
              label: Text(l.bugReportShow),
            ),
          ],
        ),
      ),
    );
  }

  String _range(BugReport report, AppLocalizations l) {
    final from = report.from?.toLocal();
    final to = report.to?.toLocal();
    if (from == null || to == null) return l.bugReportEmpty;
    final format = DateFormat.MMMd(l.localeName).add_jms();
    return '${format.format(from)} – ${format.format(to)}';
  }
}
