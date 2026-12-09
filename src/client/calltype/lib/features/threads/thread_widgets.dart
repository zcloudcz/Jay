import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../chat/chat_controller.dart';
import 'thread_notifications.dart';
import 'thread_service.dart';

String threadTitle(AppLocalizations l10n, ThreadSummary thread) =>
    thread.title.isEmpty ? l10n.threadUntitled : thread.title;

String? threadRootPreview(AppLocalizations l10n, ThreadSummary thread) {
  final root = thread.rootMessage;
  if (root == null) return thread.rootPreview;
  if (!canStartThreadFrom(root)) return null;
  final preview = ChatController.replyPreviewOf(root, l10n);
  return preview.isEmpty ? null : preview;
}

class ThreadSummaryTile extends StatelessWidget {
  const ThreadSummaryTile({
    super.key,
    required this.thread,
    required this.onOpen,
    this.showPreview = false,
  });

  final ThreadSummary thread;
  final VoidCallback onOpen;
  final bool showPreview;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final activity = thread.lastActivityAt;
    final preview = showPreview ? threadRootPreview(l10n, thread) : null;
    return ListTile(
      leading: const Icon(Icons.forum_outlined),
      title: Text(threadTitle(l10n, thread)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (preview != null)
            Text(preview, maxLines: 2, overflow: TextOverflow.ellipsis)
          else if (showPreview &&
              (thread.rootDeleted || thread.rootSenderId == null))
            Text(l10n.threadRootUnavailable),
          Text(l10n.threadReplyCount(thread.replyCount)),
          if (activity != null)
            Text(
              DateFormat.yMMMd(
                l10n.localeName,
              ).add_jm().format(activity.toLocal()),
            ),
        ],
      ),
      trailing: thread.unreadCount == 0
          ? null
          : Badge(label: Text(l10n.threadUnreadCount(thread.unreadCount))),
      onTap: onOpen,
    );
  }
}

class ThreadDirectory extends StatelessWidget {
  const ThreadDirectory({
    super.key,
    required this.threads,
    required this.onOpen,
    required this.onClose,
  });

  final List<ThreadSummary> threads;
  final ValueChanged<String> onOpen;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: Focus(autofocus: true, child: Text(l10n.threadList)),
          actions: [CloseButton(onPressed: onClose)],
          bottom: TabBar(
            tabs: [
              Tab(text: l10n.threadActive),
              Tab(text: l10n.threadArchived),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            for (final archived in [false, true])
              Builder(
                builder: (context) {
                  final rows = threads
                      .where((thread) => thread.archived == archived)
                      .toList();
                  if (rows.isEmpty) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          archived ? l10n.threadNoArchived : l10n.threadEmpty,
                        ),
                      ),
                    );
                  }
                  return ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (_, index) => ThreadSummaryTile(
                      thread: rows[index],
                      showPreview: true,
                      onOpen: () => onOpen(rows[index].rootId),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// Keep the channel mounted when changing layout or opening a secondary pane.
class ThreadLayout extends StatelessWidget {
  const ThreadLayout({super.key, required this.channel, this.secondary});

  final Widget channel;
  final Widget? secondary;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final wide =
          constraints.maxWidth >= 760 &&
          constraints.maxWidth >= MediaQuery.textScalerOf(context).scale(540);
      final hideChannel = secondary != null && !wide;
      return Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            right: secondary != null && wide ? 381 : 0,
            child: Offstage(
              offstage: hideChannel,
              child: TickerMode(
                enabled: !hideChannel,
                child: ExcludeFocus(excluding: hideChannel, child: channel),
              ),
            ),
          ),
          if (secondary != null)
            Positioned(
              top: 0,
              bottom: 0,
              right: 0,
              width: wide ? 381 : constraints.maxWidth,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(color: Theme.of(context).dividerColor),
                  ),
                ),
                child: secondary,
              ),
            ),
        ],
      );
    },
  );
}

Future<String?> promptThreadTitle(
  BuildContext context, {
  required String heading,
  String? initialTitle,
  String? preview,
}) => showDialog<String>(
  context: context,
  builder: (context) => _ThreadTitleDialog(
    heading: heading,
    initialTitle: initialTitle,
    preview: preview,
  ),
);

class _ThreadTitleDialog extends StatefulWidget {
  const _ThreadTitleDialog({
    required this.heading,
    this.initialTitle,
    this.preview,
  });

  final String heading;
  final String? initialTitle;
  final String? preview;

  @override
  State<_ThreadTitleDialog> createState() => _ThreadTitleDialogState();
}

class _ThreadTitleDialogState extends State<_ThreadTitleDialog> {
  late final _title = TextEditingController(text: widget.initialTitle);

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  void _save() {
    final title = _title.text.trim();
    if (title.isNotEmpty && title.length <= maxThreadTitleLength) {
      Navigator.pop(context, title);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(widget.heading),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.preview case final preview?)
            Text(preview, maxLines: 3, overflow: TextOverflow.ellipsis),
          TextField(
            autofocus: true,
            controller: _title,
            maxLength: maxThreadTitleLength,
            decoration: InputDecoration(labelText: l10n.threadName),
            onSubmitted: (_) => _save(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        ValueListenableBuilder(
          valueListenable: _title,
          builder: (context, value, _) => FilledButton(
            onPressed:
                value.text.trim().isEmpty ||
                    value.text.trim().length > maxThreadTitleLength
                ? null
                : _save,
            child: Text(l10n.commonSave),
          ),
        ),
      ],
    );
  }
}

Future<ThreadNotifyMode?> chooseThreadNotify(
  BuildContext context,
  ThreadNotifyMode selected,
) => showDialog<ThreadNotifyMode>(
  context: context,
  builder: (context) {
    final l10n = context.l10n;
    return SimpleDialog(
      title: Text(l10n.threadNotifications),
      children: [
        for (final (mode, label) in [
          (ThreadNotifyMode.defaultMode, l10n.threadNotifyDefault),
          (ThreadNotifyMode.all, l10n.threadNotifyAll),
          (ThreadNotifyMode.none, l10n.threadNotifyNone),
        ])
          ListTile(
            title: Text(label),
            selected: mode == selected,
            trailing: mode == selected ? const Icon(Icons.check) : null,
            onTap: () => Navigator.pop(context, mode),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
          child: Text(l10n.threadOfflineLimits),
        ),
      ],
    );
  },
);

bool canStartThreadFrom(Message message) =>
    !message.deleted &&
    const {'text', 'file', 'media', 'poll'}.contains(message.type);

void showThreadActionError(BuildContext context) {
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(context.l10n.threadActionFailed)));
}

class ThreadBotNotice extends StatefulWidget {
  const ThreadBotNotice({super.key, required this.botIds});

  final List<String> botIds;

  @override
  State<ThreadBotNotice> createState() => _ThreadBotNoticeState();
}

class _ThreadBotNoticeState extends State<ThreadBotNotice> {
  late Future<Set<String>> _aware = _load();

  Future<Set<String>> _load() =>
      context.read<ThreadService?>()!.threadAwareBots(widget.botIds);

  @override
  void didUpdateWidget(ThreadBotNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.botIds.length != oldWidget.botIds.length ||
        !widget.botIds.toSet().containsAll(oldWidget.botIds)) {
      _aware = _load();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _aware,
    builder: (context, snapshot) {
      final aware = snapshot.data;
      if (aware == null) return const SizedBox.shrink();
      final l10n = context.l10n;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Text(
          [
            if (aware.isNotEmpty) l10n.threadBotFollowUp,
            if (widget.botIds.any((id) => !aware.contains(id)))
              l10n.threadLegacyBot,
          ].join('\n'),
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    },
  );
}
