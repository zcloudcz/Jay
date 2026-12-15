// ---------------------------------------------------------------------------
// thread_service.dart - app-wide thread actions and data (arch-threads.md
// section 6)
// ---------------------------------------------------------------------------
// App-wide like GroupTopicService: the thread panel, the thread list and the
// message menu use it without owning a chat controller. Controllers and data
// only: the screens and their strings are package S12.
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/messaging/read_state.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

import '../chat/message_sender.dart';
import '../chat/resend_service.dart';
import '../devices/own_device_sender.dart';
import 'thread_log.dart';
import 'thread_notifications.dart';
import 'thread_outbox.dart';
import 'thread_roster.dart';
import 'thread_store.dart';

/// Why a thread action was refused before anything was sent. The UI maps
/// it to a localized message.
enum ThreadError {
  /// No such conversation, root message or thread here.
  notFound,

  /// Threads exist only in group conversations (not 1:1).
  notGroup,

  /// Business conversations have no threads in v1.
  business,

  /// The message is itself in a thread (threads do not nest).
  nested,

  /// The thread already has a creator (a `start` was seen).
  alreadyStarted,

  /// Empty, or more than [maxThreadTitleLength] characters after trimming.
  invalidTitle,

  /// Rename / archive: neither the creator nor a group admin.
  notAllowed,

  /// The roster could not be fetched (network): try again.
  failed,
}

/// Outcome of a thread action: an [error], or the id of the event message
/// and how its first send attempt ended (a failed send is retried by the
/// automatic resend like any message).
class ThreadActionResult {
  const ThreadActionResult.failed(ThreadError this.error)
    : messageId = null,
      status = null;
  const ThreadActionResult.done({this.messageId, this.status}) : error = null;

  final ThreadError? error;
  final String? messageId;
  final SendStatus? status;
  bool get ok => error == null;
}

/// What the thread list and the thread summary under a root show.
class ThreadSummary {
  const ThreadSummary({
    required this.row,
    required this.rootPreview,
    required this.rootSenderId,
    required this.rootDeleted,
    this.rootMessage,
  });

  final Thread row;

  /// Text of the root message (null when the root is not stored here, is
  /// not plain text, or was deleted).
  final String? rootPreview;
  final String? rootSenderId;
  final bool rootDeleted;
  final Message? rootMessage;

  String get conversationId => row.conversationId;
  String get rootId => row.rootId;

  /// May be empty: the UI then shows a localized "Thread" (section 2).
  String get title => row.title;
  String? get createdBy => row.createdBy;
  int get replyCount => row.replyCount;
  DateTime? get lastActivityAt => row.lastActivityAt;
  bool get archived => row.archived;
  int get unreadCount => row.unreadCount;
  bool get participating => row.participating;
  bool get provisional => row.provisional;
  ThreadNotifyMode get notify => ThreadNotifyMode.parse(row.notify);

  /// The documented offline push limit for these settings (AC-B11).
  ThreadPushLimit get offlineLimit =>
      threadOfflinePushLimit(participating: participating, notify: notify);
}

/// Permission flags of section 6.
class ThreadPermissions {
  const ThreadPermissions({required this.canRename, required this.canArchive});
  final bool canRename;
  final bool canArchive;
}

class ThreadService {
  ThreadService({
    required AppDatabase database,
    required MessageSender Function() sender,
    required DeviceDirectory Function() directory,
    required String Function() language,
    ThreadRoster? roster,
    OwnDeviceSender? ownDevices,
    CapabilityDirectory? Function()? capabilities,
    ResendService? resend,
  }) : _db = database,
       _resend = resend,
       _sender = sender,
       _directory = directory,
       _language = language,
       _roster = roster,
       _ownDevices = ownDevices,
       _capabilities = capabilities;

  final AppDatabase _db;

  /// The app-wide automatic resend, told how every event send ended (null
  /// in tests that do not need it).
  final ResendService? _resend;
  final MessageSender Function() _sender;
  final DeviceDirectory Function() _directory;
  final String Function() _language;
  final ThreadRoster? _roster;
  final OwnDeviceSender? _ownDevices;
  final CapabilityDirectory? Function()? _capabilities;

  /// The documented offline push limits of v1 (section 4), for the notify
  /// mode screen: every value but [ThreadPushLimit.none] applies offline.
  static const offlinePushLimits = [
    ThreadPushLimit.pushedDespiteNone,
    ThreadPushLimit.noPushDespiteAll,
    ThreadPushLimit.sharedCollapseKey,
  ];

  String get _me => _directory().selfIdentityId;

  Future<Conversation?> _conversation(String id) => (_db.select(
    _db.conversations,
  )..where((c) => c.id.equals(id))).getSingleOrNull();

  /// Null when threads are possible in [conversation], else why not.
  ThreadError? _threadable(Conversation? conversation) {
    if (conversation == null) return ThreadError.notFound;
    if (conversation.type != 'group') return ThreadError.notGroup;
    if (conversation.organizationId != null) return ThreadError.business;
    return null;
  }

  static String? _validTitle(String title) {
    final t = title.trim();
    return t.isEmpty || t.length > maxThreadTitleLength ? null : t;
  }

  Future<bool> _isAdmin(String conversationId) async =>
      await _roster?.isAdmin(conversationId, _me) ?? false;

  /// Starts a thread from [rootMessageId] with [title] (any member).
  Future<ThreadActionResult> start(
    String conversationId,
    String rootMessageId,
    String title,
  ) async {
    final refused = _threadable(await _conversation(conversationId));
    if (refused != null) return ThreadActionResult.failed(refused);
    final clean = _validTitle(title);
    if (clean == null) {
      return const ThreadActionResult.failed(ThreadError.invalidTitle);
    }
    final root = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(rootMessageId))).getSingleOrNull();
    if (root == null ||
        root.conversationId != conversationId ||
        root.deleted ||
        root.type == threadEventMessageType) {
      return const ThreadActionResult.failed(ThreadError.notFound);
    }
    if (root.threadRootId != null) {
      return const ThreadActionResult.failed(ThreadError.nested);
    }
    final existing = await threadRow(_db, conversationId, rootMessageId);
    if (existing?.startEventId != null) {
      return const ThreadActionResult.failed(ThreadError.alreadyStarted);
    }
    return _sendEvent(
      conversationId,
      rootMessageId,
      ThreadEvent.start,
      title: clean,
    );
  }

  /// Renames the thread (creator or group admin).
  Future<ThreadActionResult> rename(
    String conversationId,
    String root,
    String title,
  ) async {
    final clean = _validTitle(title);
    if (clean == null) {
      return const ThreadActionResult.failed(ThreadError.invalidTitle);
    }
    return _managed(conversationId, root, ThreadEvent.rename, title: clean);
  }

  /// Archives or reopens the thread. Archive: creator or group admin;
  /// reopen: any member (a reply reopens too, see MessageSender).
  Future<ThreadActionResult> setArchived(
    String conversationId,
    String root,
    bool archived,
  ) async {
    if (!archived) {
      final refused = _threadable(await _conversation(conversationId));
      if (refused != null) return ThreadActionResult.failed(refused);
      final row = await threadRow(_db, conversationId, root);
      if (row == null) {
        return const ThreadActionResult.failed(ThreadError.notFound);
      }
      if (!row.archived) return const ThreadActionResult.done();
      return _sendEvent(conversationId, root, ThreadEvent.unarchive);
    }
    return _managed(conversationId, root, ThreadEvent.archive);
  }

  Future<ThreadActionResult> _managed(
    String conversationId,
    String root,
    ThreadEvent event, {
    String? title,
  }) async {
    final refused = _threadable(await _conversation(conversationId));
    if (refused != null) return ThreadActionResult.failed(refused);
    final row = await threadRow(_db, conversationId, root);
    if (row == null) {
      return const ThreadActionResult.failed(ThreadError.notFound);
    }
    final bool admin;
    try {
      admin = await _isAdmin(conversationId);
    } catch (_) {
      return const ThreadActionResult.failed(ThreadError.failed);
    }
    if (!admin && row.createdBy != _me.toLowerCase()) {
      return const ThreadActionResult.failed(ThreadError.notAllowed);
    }
    if (event == ThreadEvent.archive && row.archived) {
      return const ThreadActionResult.done();
    }
    return _sendEvent(conversationId, root, event, title: title, admin: admin);
  }

  Future<ThreadActionResult> _sendEvent(
    String conversationId,
    String root,
    ThreadEvent event, {
    String? title,
    bool admin = false,
  }) async {
    final id = await _db.transaction(
      () => insertOwnThreadEvent(
        _db,
        conversationId: conversationId,
        root: root,
        event: event,
        title: title,
        selfIdentityId: _me,
        language: _language(),
        admin: admin,
      ),
    );
    final outcome = await _sender().send(id);
    // WHY reported: only a reported failure gets a backoff timer. Without
    // it a transient failure on a connected hub (a slow server, a stale
    // device list) left the event waiting for the next reconnect or app
    // resume, and every reply into the thread waits for its event.
    _resend?.attempted(id, outcome);
    return ThreadActionResult.done(messageId: id, status: outcome.status);
  }

  /// Sets the local notification mode (never sent anywhere).
  Future<void> setNotify(
    String conversationId,
    String root,
    ThreadNotifyMode mode,
  ) => _db.transaction(() async {
    await (_db.update(_db.threads)..where(
          (t) =>
              t.conversationId.equals(conversationId) & t.rootId.equals(root),
        ))
        .write(ThreadsCompanion(notify: Value(mode.wire)));
    await recountThreadUnread(_db, conversationId);
  });

  /// The thread was opened (or read): its unread goes to 0, the
  /// conversation's `threadUnreadCount` drops, and the other own devices
  /// get a `read-state` v2 (section 4). Returns whether one was sent.
  Future<bool> markRead(String conversationId, String root) async {
    final readUpTo = await _db.transaction(() async {
      final row = await threadRow(_db, conversationId, root);
      if (row == null) return null;
      final newest =
          await (_db.select(_db.messages)
                ..where(
                  (m) =>
                      m.conversationId.equals(conversationId) &
                      m.threadRootId.equals(root) &
                      m.senderId.equals(_me).not() &
                      m.type.equals(threadEventMessageType).not(),
                )
                ..orderBy([(m) => OrderingTerm.desc(m.createdAt)])
                ..limit(1))
              .getSingleOrNull();
      final upTo = newest?.createdAt.millisecondsSinceEpoch ?? 0;
      final grows = upTo > row.readUpTo;
      await (_db.update(_db.threads)..where(
            (t) =>
                t.conversationId.equals(conversationId) & t.rootId.equals(root),
          ))
          .write(
            ThreadsCompanion(
              unreadCount: const Value(0),
              readUpTo: grows ? Value(upTo) : const Value.absent(),
            ),
          );
      await recountThreadUnread(_db, conversationId);
      return grows ? upTo : null;
    });
    final own = _ownDevices;
    if (readUpTo == null || own == null) return false;
    try {
      if ((await own.otherDevices()).isEmpty) return false;
      return await own.send(
        readStateType,
        ReadStatePayload(
          conversationId: conversationId,
          readUpTo: readUpTo,
          threadRoot: root,
        ).encode(),
      );
    } catch (_) {
      return false;
    }
  }

  JoinedSelectStatement<HasResultSet, dynamic> _summaries(
    String conversationId,
  ) =>
      _db.select(_db.threads).join([
          leftOuterJoin(
            _db.messages,
            _db.messages.id.equalsExp(_db.threads.rootId) &
                _db.messages.conversationId.equalsExp(
                  _db.threads.conversationId,
                ),
          ),
        ])
        ..where(_db.threads.conversationId.equals(conversationId))
        ..orderBy([
          OrderingTerm.desc(_db.threads.lastActivityAt),
          OrderingTerm.desc(_db.threads.createdAt),
          OrderingTerm.asc(_db.threads.rootId),
        ]);

  ThreadSummary _summary(TypedResult result) {
    final row = result.readTable(_db.threads);
    final root = result.readTableOrNull(_db.messages);
    return ThreadSummary(
      row: row,
      rootPreview: root != null && root.type == 'text' && !root.deleted
          ? root.body
          : null,
      rootSenderId: root?.senderId,
      rootDeleted: root?.deleted ?? false,
      rootMessage: root,
    );
  }

  /// Threads of [conversationId], most recent activity first.
  Future<List<ThreadSummary>> threads(String conversationId) async =>
      (await _summaries(conversationId).get()).map(_summary).toList();

  /// [threads], updated when a thread or its root changes.
  Stream<List<ThreadSummary>> watchThreads(String conversationId) => _summaries(
    conversationId,
  ).watch().map((rows) => rows.map(_summary).toList());

  /// One thread (the summary under its root message), null when none.
  Future<ThreadSummary?> thread(String conversationId, String root) async {
    final result =
        await (_summaries(conversationId)..where(
              _db.threads.conversationId.equals(conversationId) &
                  _db.threads.rootId.equals(root),
            ))
            .getSingleOrNull();
    return result == null ? null : _summary(result);
  }

  /// Structured system lines so each device can render them in its own locale.
  Stream<Map<String, ThreadEventRecord>> watchEvents(
    String conversationId,
    String root,
  ) =>
      (_db.select(_db.backupState)
            ..where((s) => s.key.equals(threadStateKey(conversationId, root))))
          .watchSingleOrNull()
          .map(
            (row) => {
              for (final event in ThreadLog.decode(row?.value).events)
                event.id: event,
            },
          );

  /// The messages of a thread in order, `thread-event` lines included.
  Stream<List<Message>> watchMessages(String conversationId, String root) =>
      (_db.select(_db.messages)
            ..where(
              (m) =>
                  m.conversationId.equals(conversationId) &
                  m.threadRootId.equals(root),
            )
            ..orderBy([
              (m) => OrderingTerm.asc(m.createdAt),
              (m) => OrderingTerm.asc(m.rowId),
            ]))
          .watch();

  /// `canRename` / `canArchive` (section 6): the creator or a group admin.
  /// A roster failure answers false (the UI hides the action).
  Future<ThreadPermissions> permissions(
    String conversationId,
    String root,
  ) async {
    final conversation = await _conversation(conversationId);
    final row = await threadRow(_db, conversationId, root);
    if (_threadable(conversation) != null || row == null) {
      return const ThreadPermissions(canRename: false, canArchive: false);
    }
    var allowed = row.createdBy == _me.toLowerCase();
    if (!allowed) {
      try {
        allowed = await _isAdmin(conversationId);
      } catch (_) {
        allowed = false;
      }
    }
    return ThreadPermissions(canRename: allowed, canArchive: allowed);
  }

  /// Which of [botDeviceIds] published `threads1` (they keep a per-thread
  /// context; an old bot answers in the main timeline). Empty when the
  /// capability directory is not available or the server is old.
  Future<Set<String>> threadAwareBots(Iterable<String> botDeviceIds) async {
    final directory = _capabilities?.call();
    if (directory == null) return const {};
    try {
      return (await directory.withCapability(
        botDeviceIds,
        capabilityThreads,
      )).toSet();
    } catch (_) {
      return const {};
    }
  }
}
