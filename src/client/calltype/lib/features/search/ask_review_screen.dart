import 'dart:async';

import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/l10n.dart';
import 'ask_controller.dart';
import 'search_problem_label.dart';

class AskReviewScreen extends StatefulWidget {
  const AskReviewScreen({
    super.key,
    required this.controller,
    required this.input,
    this.scope,
    this.connection,
    this.isOnline,
    this.disposeController = false,
  });

  final AskController controller;
  final String input;
  final SearchScope? scope;
  final Listenable? connection;
  final bool Function()? isOnline;
  final bool disposeController;

  @override
  State<AskReviewScreen> createState() => _AskReviewScreenState();
}

class _AskReviewScreenState extends State<AskReviewScreen> {
  AskController get _ask => widget.controller;
  bool get _online => widget.isOnline?.call() ?? true;
  late Future<List<SearchPerson>> _bots;
  String? _botId;
  String? _defaultBot;
  bool _picking = false;
  bool _busy = false;
  bool _error = false;
  bool _needsFreshReview = false;
  bool _confirming = false;
  int _connectionEpoch = 0;

  @override
  void initState() {
    super.initState();
    _bots = _ask.bots();
    widget.connection?.addListener(_connectionChanged);
    unawaited(_prepare());
  }

  void _connectionChanged() {
    if (!mounted) return;
    if (!_online) {
      _connectionEpoch++;
      _needsFreshReview = true;
    }
    setState(() {});
  }

  Future<void> _prepare({String? botId}) async {
    if (_busy) return;
    final epoch = _connectionEpoch;
    final online = _online;
    setState(() {
      _busy = true;
      _error = false;
      _picking = false;
    });
    try {
      await _ask.prepare(widget.input, botId: botId, scope: widget.scope);
      final defaultBot = await _ask.defaultBot();
      if (!mounted) return;
      setState(() {
        _defaultBot = defaultBot;
        _botId = _ask.preview?.bot.identityId ?? botId;
        _needsFreshReview = !online || !_online || epoch != _connectionEpoch;
      });
    } catch (_) {
      if (mounted) setState(() => _error = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setDefault(String? id) async {
    try {
      await _ask.setDefaultBot(id);
      if (mounted) setState(() => _defaultBot = id);
    } catch (_) {
      if (mounted) setState(() => _error = true);
    }
  }

  Future<void> _send(AskPreview preview) async {
    if (_confirming || !_online || _needsFreshReview) return;
    final epoch = _connectionEpoch;
    setState(() => _confirming = true);
    try {
      final confirmed = preview.excerptEmpty || await _disclosure(preview);
      if (!mounted ||
          !confirmed ||
          !_online ||
          epoch != _connectionEpoch ||
          !identical(preview, _ask.preview)) {
        return;
      }
      final outgoing = await _ask.confirm(
        stillConfirmed: () => mounted && _online && epoch == _connectionEpoch,
      );
      if (!mounted || outgoing == null) return;
      if (outgoing.dropped.isNotEmpty) {
        final l = context.l10n;
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.askDropped),
            scrollable: true,
            content: Text(outgoing.dropped.map((item) => item.line).join('\n')),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.commonOpen),
              ),
            ],
          ),
        );
      }
      if (mounted) Navigator.pop(context, outgoing.botId);
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<bool> _disclosure(AskPreview preview) async {
    final l = context.l10n;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l.askDisclosure),
            scrollable: true,
            content: SizedBox(
              width: 540,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(l.askDestination(preview.bot.name)),
                  if (preview.bot.handle case final handle?) Text(handle),
                  Text(l.askPersistence),
                  _dataNote(l, preview.data),
                  const Divider(),
                  Text(preview.question),
                  if (preview.query.isNotEmpty) Text(preview.query),
                  for (final item in preview.selectedItems)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: SelectableText(item.line),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l.commonCancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l.askConfirmSend),
              ),
            ],
          ),
        ) ??
        false;
  }

  @override
  void dispose() {
    widget.connection?.removeListener(_connectionChanged);
    if (widget.disposeController) _ask.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return ListenableBuilder(
      listenable: _ask,
      builder: (context, _) {
        final preview = _ask.preview;
        final sending = _ask.status == AskStatus.sending;
        return PopScope(
          canPop: !sending,
          child: Scaffold(
            appBar: AppBar(title: Text(l.searchAskReview)),
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      if (_busy || sending) const LinearProgressIndicator(),
                      if (!_online || _needsFreshReview) Text(l.askRefresh),
                      if (_error) Text(l.backupErrorUnknown),
                      if (_ask.problem case final problem?)
                        Text(searchProblemLabel(l, problem)),
                      if (!_busy && (_picking || preview == null)) _picker(l),
                      if (!_picking && !_busy && preview != null)
                        ..._review(l, preview),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _picker(AppLocalizations l) => FutureBuilder(
    future: _bots,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return TextButton(
          onPressed: () => setState(() => _bots = _ask.bots()),
          child: Text(l.commonRetry),
        );
      }
      if (!snapshot.hasData) return const LinearProgressIndicator();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l.askPickBot),
          if (snapshot.data!.isEmpty) Text(l.askNoBots),
          for (final bot in snapshot.data!)
            ListTile(
              title: Text(bot.label),
              subtitle: bot.handle == null ? null : Text(bot.handle!),
              leading: Icon(
                bot.id == _defaultBot ? Icons.star : Icons.smart_toy_outlined,
              ),
              onTap: () => _prepare(botId: bot.id),
            ),
          if (_picking && _ask.preview != null)
            TextButton(
              onPressed: () => setState(() => _picking = false),
              child: Text(l.commonCancel),
            ),
        ],
      );
    },
  );

  List<Widget> _review(AppLocalizations l, AskPreview preview) {
    final canEdit = _ask.status == AskStatus.review && !_confirming;
    final failed = _ask.status == AskStatus.failed;
    final format = NumberFormat.decimalPattern(l.localeName);
    return [
      Text(
        l.askDestination(preview.bot.name),
        style: Theme.of(context).textTheme.titleLarge,
      ),
      if (preview.bot.handle case final handle?) Text(handle),
      SelectableText(preview.question),
      if (preview.query.isNotEmpty) Text(preview.query),
      _dataNote(l, preview.data),
      Wrap(
        spacing: 8,
        children: [
          TextButton(
            onPressed: canEdit ? () => setState(() => _picking = true) : null,
            child: Text(l.askPickBot),
          ),
          TextButton(
            onPressed: canEdit
                ? () => _setDefault(
                    _defaultBot == preview.bot.identityId
                        ? null
                        : preview.bot.identityId,
                  )
                : null,
            child: Text(
              _defaultBot == preview.bot.identityId
                  ? l.askRemoveDefault
                  : l.askSetDefault,
            ),
          ),
        ],
      ),
      Text(
        l.askSelectionSize(
          format.format(preview.selectedItems.length),
          format.format(preview.bytes),
        ),
      ),
      if (preview.truncated) Text(l.askTruncated),
      for (final source in preview.sources) ...[
        SwitchListTile(
          key: ValueKey('ask-source:${source.key}'),
          title: Text('${source.title} · ${l.askLineCount(source.count)}'),
          subtitle: Text(_boundary(l, source.boundary)),
          value: source.included,
          onChanged: canEdit
              ? (included) => _ask.setSourceIncluded(source.key, included)
              : null,
        ),
        for (final item in preview.items)
          if (item.conversationId == source.conversationId &&
              item.boundary == source.boundary)
            CheckboxListTile(
              key: ValueKey('ask-line:${item.messageId}'),
              title: Text(item.line),
              value:
                  source.included && !preview.removed.contains(item.messageId),
              onChanged: canEdit && source.included
                  ? (included) =>
                        _ask.setItemIncluded(item.messageId, included ?? false)
                  : null,
            ),
      ],
      Text(l.askNever),
      if (failed) Text(l.formSendFailed),
      if (_needsFreshReview || !_online)
        FilledButton(
          onPressed: _online && !_confirming
              ? () => _prepare(botId: _botId)
              : null,
          child: Text(l.searchAskReview),
        )
      else
        FilledButton(
          onPressed: _confirming || (!canEdit && !failed)
              ? null
              : () => _send(preview),
          child: Text(
            failed
                ? l.commonRetry
                : preview.excerptEmpty
                ? l.pollSend
                : l.askDisclosure,
          ),
        ),
    ];
  }

  Widget _dataNote(AppLocalizations l, BotRunDataNote? data) {
    if (data == null) return Text(l.askData(l.askUnknown, l.askUnknown));
    final processing = switch (data.processing) {
      BotDataProcessing.local => l.askLocal,
      BotDataProcessing.remote => l.askRemote,
      BotDataProcessing.unknown => l.askUnknown,
    };
    final retention = switch (data.retention) {
      BotDataRetention.none => l.askRetentionNone,
      BotDataRetention.session => l.askRetentionSession,
      BotDataRetention.stored => l.askRetentionStored,
      BotDataRetention.unknown => l.askUnknown,
    };
    return Text(l.askData(processing, retention));
  }

  String _boundary(AppLocalizations l, AskBoundary boundary) =>
      switch (boundary) {
        AskBoundary.botIsMember => l.askMember,
        AskBoundary.beforeBotJoined => l.askBeforeJoined,
        AskBoundary.botNotMember => l.askNotMember,
        AskBoundary.otherPersonDirect => l.askOtherDirect,
      };
}
