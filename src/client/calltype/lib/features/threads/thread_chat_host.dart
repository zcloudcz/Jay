import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../core/network/signalr_client.dart';
import '../../l10n/l10n.dart';
import '../chat/chat_controller.dart';
import '../notifications/notification_platform.dart' show webDocumentFocused;
import '../notifications/notification_service.dart';
import 'thread_log.dart';
import 'thread_service.dart';
import 'thread_widgets.dart';

/// The conversation URL owns the secondary destination so browser history
/// and cold notification taps can restore it.
class ThreadChatHost extends StatefulWidget {
  const ThreadChatHost({
    super.key,
    required this.conversationId,
    required this.uri,
    required this.channel,
    required this.threadBuilder,
  });

  final String conversationId;
  final Uri uri;
  final Widget Function(Map<String, ThreadSummary> threads) channel;
  final Widget Function(
    ThreadSummary thread,
    VoidCallback close,
    VoidCallback openRoot,
  )
  threadBuilder;

  @override
  State<ThreadChatHost> createState() => _ThreadChatHostState();
}

class _ThreadChatHostState extends State<ThreadChatHost> {
  late final _threads = context.read<ThreadService?>()?.watchThreads(
    widget.conversationId,
  );

  void _navigate(Map<String, String> query) {
    context.go(
      Uri(
        path: widget.uri.path,
        queryParameters: query.isEmpty ? null : query,
      ).toString(),
    );
  }

  @override
  Widget build(BuildContext context) => StreamBuilder(
    stream: _threads,
    builder: (context, snapshot) {
      final rows = snapshot.data ?? const <ThreadSummary>[];
      final byRoot = {for (final row in rows) row.rootId: row};
      final root = widget.uri.queryParameters['thread'];
      final thread = byRoot[root];
      final list =
          widget.uri.queryParameters['threads'] == '1' ||
          (snapshot.hasData && root != null && thread == null);
      final channel = widget.channel(byRoot);
      if (_threads == null) return channel;
      final layout = ThreadLayout(
        channel: channel,
        secondary: thread != null
            ? KeyedSubtree(
                key: ValueKey(thread.rootId),
                child: _ThreadEventScope(
                  thread: thread,
                  child: widget.threadBuilder(
                    thread,
                    () => _navigate(list ? {'threads': '1'} : {}),
                    () {
                      context.read<ChatController>().jumpTo(thread.rootId);
                      _navigate({});
                    },
                  ),
                ),
              )
            : list
            ? ThreadDirectory(
                threads: rows,
                onOpen: (root) => _navigate({'threads': '1', 'thread': root}),
                onClose: () => _navigate({}),
              )
            : null,
      );
      final secondaryOpen = thread != null || list;
      void close() => _navigate(thread != null && list ? {'threads': '1'} : {});
      return PopScope(
        canPop: !secondaryOpen,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && secondaryOpen) close();
        },
        child: CallbackShortcuts(
          bindings: {
            if (secondaryOpen)
              const SingleActivator(LogicalKeyboardKey.escape): close,
          },
          child: layout,
        ),
      );
    },
  );
}

class _ThreadEventScope extends StatefulWidget {
  const _ThreadEventScope({required this.thread, required this.child});

  final ThreadSummary thread;
  final Widget child;

  @override
  State<_ThreadEventScope> createState() => _ThreadEventScopeState();
}

class _ThreadEventScopeState extends State<_ThreadEventScope> {
  late final _events = context.read<ThreadService?>()!.watchEvents(
    widget.thread.conversationId,
    widget.thread.rootId,
  );

  @override
  Widget build(BuildContext context) =>
      StreamProvider<Map<String, ThreadEventRecord>?>.value(
        initialData: null,
        value: _events,
        child: widget.child,
      );
}

void openThread(
  BuildContext context,
  String root, {
  bool compose = false,
  String? message,
}) {
  final uri = GoRouterState.of(context).uri;
  context.go(
    uri
        .replace(
          queryParameters: {
            if (uri.queryParameters['threads'] == '1') 'threads': '1',
            'thread': root,
            if (compose) 'compose': '1',
            'message': ?message,
          },
        )
        .toString(),
  );
}

void openThreadDirectory(BuildContext context) {
  final uri = GoRouterState.of(context).uri;
  context.go(uri.replace(queryParameters: {'threads': '1'}).toString());
}

class ThreadToolbar extends StatefulWidget {
  const ThreadToolbar({
    super.key,
    required this.thread,
    required this.writable,
  });
  final ThreadSummary thread;
  final bool writable;

  @override
  State<ThreadToolbar> createState() => _ThreadToolbarState();
}

enum _ThreadMenu { rename, archive, reopen, notify, read }

class _ThreadToolbarState extends State<ThreadToolbar> {
  late final _service = context.read<ThreadService?>()!;
  late Future<ThreadPermissions> _permissions = _loadPermissions();

  final _roleUpdates = <StreamSubscription<Map<String, dynamic>>>[];

  @override
  void initState() {
    super.initState();
    final hub = context.read<SignalRClient?>();
    if (hub == null) return;
    _roleUpdates.addAll([
      hub.onGroupChanged.listen((event) {
        if (event['groupId'] == null ||
            event['groupId'] == widget.thread.conversationId) {
          setState(() => _permissions = _loadPermissions());
        }
      }),
      hub.onSpaceChanged.listen((event) {
        if (event['reason'] == 'members') {
          setState(() => _permissions = _loadPermissions());
        }
      }),
    ]);
  }

  @override
  void dispose() {
    for (final update in _roleUpdates) {
      unawaited(update.cancel());
    }
    super.dispose();
  }

  Future<ThreadPermissions> _loadPermissions() =>
      _service.permissions(widget.thread.conversationId, widget.thread.rootId);

  @override
  void didUpdateWidget(ThreadToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.thread.createdBy != widget.thread.createdBy ||
        (!oldWidget.writable && widget.writable)) {
      _permissions = _loadPermissions();
    }
  }

  Future<void> _select(_ThreadMenu action) async {
    final thread = widget.thread;
    final id = thread.conversationId;
    final root = thread.rootId;
    final l10n = context.l10n;
    try {
      final ThreadActionResult result;
      switch (action) {
        case _ThreadMenu.rename:
          final title = await promptThreadTitle(
            context,
            heading: l10n.threadRename,
            initialTitle: thread.title,
          );
          if (title == null || !mounted || !widget.writable) return;
          result = await _service.rename(id, root, title);
        case _ThreadMenu.archive:
        case _ThreadMenu.reopen:
          result = await _service.setArchived(
            id,
            root,
            action == _ThreadMenu.archive,
          );
        case _ThreadMenu.notify:
          final mode = await chooseThreadNotify(context, thread.notify);
          if (mode != null) await _service.setNotify(id, root, mode);
          return;
        case _ThreadMenu.read:
          final notifications = context.read<NotificationService?>();
          await _service.markRead(id, root);
          await notifications?.onThreadRead(id, root);
          return;
      }
      if (!result.ok && mounted) {
        setState(() => _permissions = _loadPermissions());
        showThreadActionError(context);
      }
    } catch (_) {
      if (mounted) showThreadActionError(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return FutureBuilder(
      future: _permissions,
      builder: (context, snapshot) => PopupMenuButton<_ThreadMenu>(
        key: const ValueKey('thread-menu'),
        onSelected: _select,
        itemBuilder: (_) => [
          if (widget.writable && snapshot.data?.canRename == true)
            PopupMenuItem(
              value: _ThreadMenu.rename,
              child: Text(l10n.threadRename),
            ),
          if (widget.writable && widget.thread.archived)
            PopupMenuItem(
              value: _ThreadMenu.reopen,
              child: Text(l10n.threadReopen),
            )
          else if (widget.writable && snapshot.data?.canArchive == true)
            PopupMenuItem(
              value: _ThreadMenu.archive,
              child: Text(l10n.threadArchive),
            ),
          PopupMenuItem(
            value: _ThreadMenu.notify,
            child: Text(l10n.threadNotifications),
          ),
          PopupMenuItem(
            value: _ThreadMenu.read,
            child: Text(l10n.threadMarkRead),
          ),
        ],
      ),
    );
  }
}

/// Advances read state only when the latest items of this timeline are visible.
class TimelineReadObserver extends StatefulWidget {
  const TimelineReadObserver({
    super.key,
    required this.unread,
    required this.markRead,
    required this.builder,
  });

  final int unread;
  final Future<void> Function() markRead;
  final Widget Function(ValueChanged<bool> onLatestVisible) builder;

  @override
  State<TimelineReadObserver> createState() => _TimelineReadObserverState();
}

class _TimelineReadObserverState extends State<TimelineReadObserver>
    with WidgetsBindingObserver {
  bool _scheduled = false;
  bool _latestVisible = false;

  void _showingLatest(bool visible) {
    _latestVisible = visible;
    if (visible) _scheduleRead();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _scheduleRead();

  void _scheduleRead() {
    if (!_latestVisible || _scheduled || widget.unread == 0) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted ||
            !_latestVisible ||
            !TickerMode.valuesOf(context).enabled ||
            ModalRoute.isCurrentOf(context) != true ||
            !webDocumentFocused) {
          return;
        }
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
        if (widget.unread > 0) await widget.markRead();
      } catch (_) {
        // A later stream update or explicit Mark as read can retry.
      } finally {
        _scheduled = false;
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) {
    if (TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) == true) {
      _scheduleRead();
    }
    return widget.builder(_showingLatest);
  }
}
