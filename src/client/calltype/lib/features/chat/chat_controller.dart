import '../../shared/models/member_names.dart';
import 'package:calltype_core/messaging/data_images.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/messaging/agent_payload.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Locale;

import 'package:calltype_core/messaging/group_topic.dart' show groupTopicType;
import 'package:calltype_core/messaging/mentions.dart'
    show MentionToken, isValidMentionToken, mentionIdsOf;
import 'package:calltype_core/messaging/ask.dart' show askKey;
import 'package:calltype_core/messaging/run_options.dart'
    show RunRequest, runKey;
import 'package:calltype_core/search/ask_builder.dart'
    show AskItem, AskOutgoing;
import 'package:drift/drift.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../../l10n/app_localizations.dart';
import '../media/media_cleanup.dart';
import '../media/media_crypto.dart';
import '../media/media_message.dart';
import '../media/media_service.dart';
import '../media/media_store.dart' show MediaNotAllowed;
import 'attachment_media.dart';
import 'package:calltype_core/network/organization_api.dart';
import 'package:calltype_core/network/organization_dtos.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/bot_dtos.dart' show BotMenu;
import '../../core/network/signalr_client.dart';
import 'package:calltype_core/messaging/thread.dart'
    show threadEventMessageType;
import 'package:calltype_core/storage/database.dart';
import 'mention_store.dart';
import 'mentions.dart';
import 'message_inbox_service.dart';
import '../threads/thread_service.dart';
import '../threads/thread_store.dart'
    show draftMentionsKey, threadDraftPrefix, threadRow;
import 'message_sender.dart';
import 'read_sync.dart';
import 'resend_service.dart';
import 'attachment.dart';
import 'bot_commands.dart';
import 'bot_runs.dart';
import '../forms/form_response_service.dart';
import '../forms/form_summary.dart';
import '../groups/group_topic_store.dart';
import 'chat_message_list.dart' show JumpRequest;
import 'pins.dart';
import 'polls.dart';
import 'reactions.dart';

/// Handed to the chat route (`GoRouter` `extra`) by the forward dialog; the
/// route's `create:` sends it once on the freshly created controller.
class ForwardDraft {
  const ForwardDraft({required this.body, required this.type});
  final String body;
  final String type;
}

/// Local `messages.type` values that are outbox control messages, never
/// chat bubbles.
const controlTypes = [
  'delete',
  'edit',
  reactionType,
  pinType,
  pollVoteType,
  // Spec 2026-11-13-group-topics: sent by GroupTopicService, never a bubble.
  groupTopicType,
];

/// Handed to the chat route (`GoRouter` `extra`) by search: the chat opens
/// scrolled to [messageId].
class JumpToMessage {
  const JumpToMessage(this.messageId);
  final String messageId;
}

/// Handed to the chat route (`GoRouter` `extra`) by the bot deep link: text
/// put into the composer, NEVER sent on its own (the user presses send).
class ComposerDraft {
  const ComposerDraft(this.text);
  final String text;
}

/// Non-widget ingress hook. Receipt and message must commit in the SAME database
/// transaction, before the ordinary outbox is allowed to deliver the message.
class ChatLocalHandoff {
  const ChatLocalHandoff({
    required this.database,
    required this.messageId,
    required this.checkSession,
    required this.commitReceipt,
    this.beforeCommit,
  });
  final AppDatabase database;
  final String messageId;
  final void Function() checkSession;
  final Future<void> Function() commitReceipt;
  final Future<void> Function()? beforeCommit;
}

class ChatController extends ChangeNotifier {
  ChatController({
    required AppDatabase database,
    required SignalRClient signalRClient,
    required SessionManager sessionManager,
    required MessageInboxService inbox,
    required ApiClient apiClient,
    required this.conversationId,
    required DeviceDirectory directory,
    void Function(Set<String> required)? onStale,
    void Function(String deviceId)? onMissingOwnDevice,
    BotCommandsCache? commandsCache,
    MediaService? media,
    ResendService? resend,
    ReadStateService? readSync,
    this.onOwnSend,
    this.threadRootId,
    ThreadService? threads,
    bool autoMarkRead = true,
    BotRunStore? botRuns,
    BotRunQueries? runQueries,
    Stream<Map<String, dynamic>>? groupChanged,
  }) : _db = database,
       _botRuns = botRuns ?? runQueries?.store ?? BotRunStore.shared,
       _runQueries = runQueries,
       _signalR = signalRClient,
       _threads = threads,
       _readSync = readSync,
       media = media ?? MediaService.instance,
       _commandsCache = commandsCache ?? BotCommandsCache.shared,
       _api = apiClient,
       _directory = directory,
       _resend = resend,
       // Stateless apart from these references, so each chat builds its own
       // instead of sharing one through the provider tree. The same send
       // path the app-wide ResendService uses (spec R9).
       _sender = MessageSender(
         database: database,
         signalRClient: signalRClient,
         sessionManager: sessionManager,
         apiClient: apiClient,
         directory: directory,
         onStale: onStale,
         onMissingOwnDevice: onMissingOwnDevice,
         media: media ?? MediaService.instance,
       ),
       _forms = FormResponseService(
         database: database,
         signalRClient: signalRClient,
         sessionManager: sessionManager,
         apiClient: apiClient,
         directory: directory,
       ) {
    // Run state of bots (arch-steering-model.md 4): a new state repaints
    // the busy state; a reconnect re-queries the bots of this chat.
    _botRuns.addListener(_onBotRunsChanged);
    if (runQueries != null) {
      _wasConnected = signalRClient.connected;
      signalRClient.addListener(_onHubChanged);
    }
    _subscription =
        (_db.select(_db.messages)
              ..where((m) => m.conversationId.equals(conversationId))
              // 'delete' / 'edit' rows are hidden control messages (see
              // deleteForEveryone, editMessage); they ride the outbox but
              // are not chat.
              ..where((m) => m.type.isIn(controlTypes).not())
              // arch-threads.md section 6: a thread scope shows only that
              // thread; the main timeline never shows thread replies.
              ..where(
                (m) => threadRootId == null
                    ? m.threadRootId.isNull()
                    : m.threadRootId.equals(threadRootId!),
              )
              // rowId breaks ties: timestamps are stored with second
              // precision, so a quick answer could otherwise land ABOVE the
              // message it answers.
              ..orderBy([
                (m) => OrderingTerm.desc(m.createdAt),
                (m) => OrderingTerm.desc(m.rowId),
              ]))
            .watch()
            .listen((rows) {
              _messages = rows;
              _scopeLoaded = true;
              _byId = {for (final m in rows) m.id: m};
              if (!_disposed) notifyListeners();
            });
    // Bound to THIS conversation: a reaction stored under another
    // conversation never shows here, even if it names a message id of ours.
    _reactionSubscription =
        (_db.select(_db.messageReactions)
              ..where((r) => r.conversationId.equals(conversationId))
              ..where((r) => r.emoji.equals('').not()))
            .watch()
            .listen((rows) {
              final byMessage = <String, List<MessageReaction>>{};
              for (final row in rows) {
                (byMessage[row.messageId] ??= []).add(row);
              }
              _reactionRows = byMessage;
              _reactions = {
                for (final MapEntry(:key, :value) in byMessage.entries)
                  key: summarizeReactions(value, myId: myIdentityId),
              };
              if (!_disposed) notifyListeners();
            });
    // Pins and votes, bound to THIS conversation like the reactions.
    _pinSubscription =
        (_db.select(_db.messagePins)
              ..where((p) => p.conversationId.equals(conversationId)))
            .watch()
            .listen((rows) {
              _pins = rows;
              if (!_disposed) notifyListeners();
            });
    _voteSubscription =
        (_db.select(_db.pollVotes)
              ..where((v) => v.conversationId.equals(conversationId)))
            .watch()
            .listen((rows) {
              final byPoll = <String, List<PollVote>>{};
              for (final row in rows) {
                (byPoll[row.pollId] ??= []).add(row);
              }
              _votes = byPoll;
              if (!_disposed) notifyListeners();
            });
    // Which failed messages wait for the manual button only (R8): the
    // others are still retried automatically and show as sending.
    if (resend != null) {
      _sendFailSubscription =
          (_db.select(_db.backupState)
                ..where((s) => s.key.like('$sendFailPrefix%')))
              .watch()
              .listen((rows) {
                _failReasons = {
                  for (final row in rows)
                    row.key.substring(sendFailPrefix.length): row.value,
                };
                _manualOnly = _failReasons.keys.toSet();
                if (!_disposed) notifyListeners();
              });
    }
    // Spec 2026-11-13-group-topics row 12: the header line follows the
    // stored topic (a drift watch, so a topic the inbox applies shows now).
    _topicSubscription = watchGroupTopic(_db, conversationId).listen((t) {
      _groupTopic = t;
      if (!_disposed) notifyListeners();
    });
    // Mentions spec section 3. WHY compared before notifying: the watch
    // fires on every `backup_state` write (outbox rows, read marks), and
    // nearly none of them changes a mention.
    _mentionSubscription = watchMentions(_db, conversationId).listen((rows) {
      if (mapEquals(rows, _mentions)) return;
      _mentions = rows;
      if (!_disposed) notifyListeners();
    });
    // The hub hint carries no data; it only says "re-read this group". WHY
    // the open chat listens: a member (a bot) added from the channel
    // details must show in the mention suggestions and bot commands when
    // the user returns, without reopening the chat.
    _groupChangedSubscription = groupChanged?.listen((payload) {
      final id = payload['groupId'];
      if (id is String && id.toLowerCase() == conversationId.toLowerCase()) {
        unawaited(_loadGroupMembers());
      }
    });
    _incoming = inbox.persistedMessages.listen((message) {
      if (autoMarkRead &&
          message.conversationId == conversationId &&
          message.threadRootId == threadRootId &&
          message.type != threadEventMessageType) {
        markRead();
      }
    });
    if (autoMarkRead) markRead();
    _syncBusinessInfo();
    _loadGroupMembers();
  }

  /// Backfills the local `organizationId`/`organizationName` cache for this
  /// conversation from the server, once. This is what lets the chat list
  /// badge and this screen's banner appear WITHOUT a network call on every
  /// render — see `Conversations` table doc in `calltype_core` (E05).
  Future<void> _syncBusinessInfo() => _sender.syncBusinessInfo(conversationId);

  late final StreamSubscription<Map<String, MessageMentions>>
  _mentionSubscription;
  Map<String, MessageMentions> _mentions = const {};

  /// The structured mentions of [messageId] (whom it mentions and what the
  /// sender wrote for each), or null when it mentions nobody.
  MessageMentions? mentionsOf(String messageId) => _mentions[messageId];

  /// The mention chips of [message] with THIS user's names (mentions spec
  /// section 3): the bubble replaces `body.substring(start, end)` of every
  /// entry by a chip `@label`; a tap opens the member [MentionView.id].
  /// Empty for a message without structured mentions, for a deleted one
  /// and for every non-text type: the text then shows as sent.
  ///
  /// [contacts] comes from the caller (the screen already watches them).
  List<MentionView> mentionViewsOf(
    Message message, {
    MemberNames? names,
    required List<Contact> contacts,
  }) {
    final stored = _mentions[message.id];
    final body = message.body;
    if (stored == null ||
        body == null ||
        message.deleted ||
        message.type != 'text') {
      return const [];
    }
    return mentionViews(
      body,
      names: names,
      ids: stored.ids,
      tokens: stored.tokens,
      members: _groupMembers,
      contacts: contacts,
      myIdentityId: myIdentityId,
    );
  }

  /// The mentions [text] would carry for the picked or typed [ids]: the ids
  /// plus, for each one found in the text, what stands for it there.
  Future<MessageMentions?> _mentionsFor(
    String text,
    List<String> ids, {
    List<MentionToken> known = const [],
  }) async {
    final mentions = parseMentions(ids);
    if (mentions.isEmpty) return null;
    return MessageMentions(
      ids: mentions,
      tokens: outgoingMentionTokens(
        text,
        mentions,
        members: _groupMembers,
        contacts: await _db.select(_db.contacts).get(),
        known: known,
      ),
    );
  }

  List<GroupMemberInfo> _groupMembers = [];
  StreamSubscription<Map<String, dynamic>>? _groupChangedSubscription;
  var _memberLoads = 0;

  /// Members of this conversation when it is a group (empty for direct chats
  /// and until the first load finishes); feeds @mentions and sender names.
  List<GroupMemberInfo> get groupMembers => List.unmodifiable(_groupMembers);

  /// Loads the member profiles: when the chat opens and after every
  /// `GroupChanged` hint for it. Best effort like [_syncBusinessInfo]:
  /// offline or an old server just means no suggestions / raw sender ids,
  /// and a failed reload keeps the list the chat already has.
  Future<void> _loadGroupMembers() async {
    final load = ++_memberLoads;
    try {
      final conversation = await (_db.select(
        _db.conversations,
      )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
      if (conversation?.type != 'group') return;
      final members = await _api.getGroupMemberInfos(conversationId);
      // Two hints in a row: only the answer to the latest request counts.
      if (_disposed || load != _memberLoads) return;
      _groupMembers = members;
      notifyListeners();
    } catch (_) {}
  }

  /// H2: a business "1:1" is really a business GROUP with exactly one other
  /// non-auditor member plus the auditor — the only shape calls make sense
  /// for (there is no such thing as a group call). Returns that member's
  /// device id, or null when this isn't a business group or has more than
  /// one other member. Not cached: membership can change between opens.
  Future<String?> businessCallTarget() async {
    final info = await _api.getGroupBusinessInfo(conversationId);
    if (!info.isBusiness) return null;
    final members = await _api.getGroupMembers(conversationId);
    final others = members
        .where((id) => id != myIdentityId && id != info.auditorDeviceId)
        .toList();
    return others.length == 1 ? others.single : null;
  }

  final AppDatabase _db;
  final ApiClient _api;
  final String conversationId;
  final DeviceDirectory _directory;
  final BotCommandsCache _commandsCache;

  // -- Bot runs (arch-steering-model.md section 4; state only) -------------

  final BotRunStore _botRuns;
  final BotRunQueries? _runQueries;
  final SignalRClient _signalR;

  /// The bots of this chat the UI asked about ([refreshBotRuns]); a
  /// reconnect queries them again.
  Set<String> _runBots = const {};
  bool _wasConnected = true;
  Timer? _runFreshnessTimer;
  Set<String> _staleRuns = const {};

  /// The bot's menu: commands and run options ([BotMenu.run]: models,
  /// efforts, defaults, `steer`, `stop`, `data`) through the 10-minute
  /// cache. No options = no picker and no `run` key.
  Future<BotMenu> botMenu(String botId) =>
      _commandsCache.menu(botId, _api.getBotMenu);

  /// The busy state of [botId] in this conversation key: from the bot's
  /// newest run state (bots with `runs1`, also runs other members started,
  /// also with reactions off), else derived from reactions (older bots).
  BotBusyState botBusyState(String botId) {
    final conversation = runStateConversation(
      conversationId: conversationId,
      botId: botId,
      myIdentityId: myIdentityId,
    );
    if (!_botRuns.knows(botId, conversation, threadRootId)) {
      return _reactionBusyState(botId);
    }
    return _botRuns.busyState(
      botId: botId,
      conversation: conversation,
      threadRoot: threadRootId,
      myIdentityId: myIdentityId,
    );
  }

  Future<bool> supportsBotRuns(String botId) async =>
      await _runQueries?.supports(botId) ?? false;

  /// Asks [botIds] for their run state here (on open; [force] false only
  /// asks for unknown or stale keys). Remembered for the next reconnect.
  Future<void> refreshBotRuns(Iterable<String> botIds, {bool force = true}) {
    if (_disposed) return Future.value();
    _runBots = {for (final b in botIds) b.toLowerCase()};
    _runFreshnessTimer?.cancel();
    if (_runBots.isNotEmpty && _runQueries != null) {
      _runFreshnessTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        final stale = _runBots.where((bot) => botBusyState(bot).stale).toSet();
        final changed = !setEquals(_staleRuns, stale);
        _staleRuns = stale;
        if (changed) notifyListeners();
        if (stale.isNotEmpty) unawaited(_queryBotRuns(force: false));
      });
    }
    return _queryBotRuns(force: force);
  }

  Future<void> _queryBotRuns({required bool force}) async {
    final queries = _runQueries;
    if (queries == null || _runBots.isEmpty) return;
    for (final bot in _runBots) {
      await queries.query(
        [bot],
        conversation: conversationId,
        stateConversation: runStateConversation(
          conversationId: conversationId,
          botId: bot,
          myIdentityId: myIdentityId,
        ),
        threadRoot: threadRootId,
        force: force,
      );
    }
  }

  void _onHubChanged() {
    final connected = _signalR.connected;
    // A reconnect may have missed state messages (2.3): ask again.
    if (connected && !_wasConnected) unawaited(_queryBotRuns(force: true));
    _wasConnected = connected;
  }

  void _onBotRunsChanged() {
    if (!_disposed) notifyListeners();
  }

  /// Section 4 fallback for an older bot: the bot's reactions on the
  /// newest own message it reacted to, and a visible Stop button of it.
  BotBusyState _reactionBusyState(String botId) {
    final bot = botId.toLowerCase();
    Set<String>? onNewest;
    for (final m in _messages) {
      if (m.senderId != myIdentityId || m.deleted) continue;
      final rows = _reactionRows[m.id];
      final mine = {
        for (final r in rows ?? const <MessageReaction>[])
          if (r.reactorId.toLowerCase() == bot) r.emoji,
      };
      if (mine.isEmpty &&
          conversationId.toLowerCase() != bot &&
          m.replySenderId?.toLowerCase() != bot) {
        continue;
      }
      onNewest = mine;
      break;
    }
    // A progress message keeps its Stop button until the run ends (3.4).
    String? stopRun;
    for (final m in _messages.take(20)) {
      if (m.senderId.toLowerCase() != bot ||
          m.deleted ||
          m.actionsJson == null) {
        continue;
      }
      for (final b in decodeActionsJson(m.actionsJson)) {
        stopRun ??= runIdOfStopButton(b.id);
      }
      if (stopRun != null) break;
    }
    return busyFromReactions(
      botReactionsOnNewest: onNewest ?? const {},
      stopButtonRunId: stopRun,
    );
  }

  /// The "/" menu for [bots] of this chat (the 1:1 bot, or the group's bot
  /// members). Lists come from `GET /devices/{id}/bot-commands` through the
  /// 10-minute cache, fetched in parallel; a bot whose list fails just
  /// offers nothing.
  Future<List<CommandSuggestion>> commandSuggestions(
    List<CommandBot> bots, {
    required bool group,
  }) async {
    final lists = await Future.wait([
      for (final bot in bots)
        _commandsCache.get(bot.deviceId, _api.getBotCommands),
    ]);
    return buildCommandSuggestions(
      bots: bots,
      commands: {for (final (i, bot) in bots.indexed) bot.deviceId: lists[i]},
      group: group,
    );
  }

  /// "Me" in this conversation: the IDENTITY id (the primary device id),
  /// which `messages.senderId` stores for every device of this user. Equals
  /// the device id unless this device is a companion; the transport id is
  /// SignalRClient.deviceId.
  String get myIdentityId => _directory.selfIdentityId;

  /// v1: a companion has no calls and no business conversations.
  bool get isCompanion => _directory.isCompanion;

  final MessageSender _sender;

  /// Sends the answer to a bot form (spec 2026-12-08-bot-forms).
  final FormResponseService _forms;

  /// The app-wide automatic resend (null in tests that do not need it):
  /// told about every manual attempt, which resets its backoff (R3).
  final ResendService? _resend;
  StreamSubscription<List<BackupStateData>>? _sendFailSubscription;
  Set<String> _manualOnly = const {};
  Map<String, String> _failReasons = const {};

  /// Why the own [message] failed for good (the stored `sendfail:` reason,
  /// e.g. `not_a_member`, `expired`), or null while it is still resent
  /// automatically. The screen turns it into a line under the bubble
  /// (spec 2026-12-15-send-reliability D5).
  String? failureReason(Message message) =>
      message.status == 'failed' ? _failReasons[message.id] : null;

  /// Whether the failed own [message] is still retried automatically: the
  /// chat then shows it as sending, not failed (R8). False only after a
  /// permanent failure (the manual button is left); there is no age limit
  /// (spec 2026-12-15-send-reliability D3).
  bool retryPending(Message message) =>
      _resend != null &&
      message.status == 'failed' &&
      !_manualOnly.contains(message.id);

  late StreamSubscription<List<Message>> _subscription;
  late StreamSubscription<List<MessageReaction>> _reactionSubscription;

  /// The raw reactions per message (who reacted), for the busy fallback.
  Map<String, List<MessageReaction>> _reactionRows = const {};
  Map<String, List<ReactionSummary>> _reactions = const {};

  /// Reaction chips of [messageId] (empty for none).
  List<ReactionSummary> reactionsOf(String messageId) =>
      _reactions[messageId] ?? const [];

  /// The emoji the local user put on [messageId], or null.
  String? myReactionOf(String messageId) {
    for (final chip in reactionsOf(messageId)) {
      if (chip.mine) return chip.emoji;
    }
    return null;
  }

  late StreamSubscription<List<MessagePin>> _pinSubscription;
  late StreamSubscription<StoredGroupTopic?> _topicSubscription;
  StoredGroupTopic? _groupTopic;

  /// The topic of this group as stored here (null: none, or a 1:1 chat).
  String get groupTopic => _groupTopic?.topic ?? '';
  late StreamSubscription<List<PollVote>> _voteSubscription;
  List<MessagePin> _pins = const [];
  Map<String, List<PollVote>> _votes = const {};
  Map<String, Message> _byId = const {};

  /// The pinned messages this chat shows, newest pin first (at most
  /// [maxPinsPerConversation]).
  List<Message> get pinnedMessages => visiblePins(_pins, _byId);

  bool isPinned(String messageId) =>
      pinnedMessages.any((m) => m.id == messageId);

  /// Totals of the poll [message]; null when it is not a valid poll.
  PollResults? pollResultsOf(Message message) {
    if (message.type != pollMessageType || message.deleted) return null;
    final poll = PollPayload.tryDecode(message.body);
    if (poll == null) return null;
    return tallyPoll(poll, _votes[message.id] ?? const [], myId: myIdentityId);
  }

  /// A message of this conversation by id (null when not loaded here).
  Message? messageById(String id) => _byId[id];

  /// The own answer to the form request [message], or null while open.
  FormSummary? formSummaryOf(Message message) {
    final row = _byId[formSummaryId(message.id)];
    return row == null ? null : FormSummary.tryDecode(row.body);
  }

  /// Whether [message] is the newest request of its form id from its sender:
  /// an older one is superseded and cannot be answered any more (spec
  /// 2026-12-08-bot-forms section 4).
  bool isCurrentForm(Message message) {
    final form = FormRequest.tryDecode(message.body);
    if (form == null) return false;
    for (final m in _messages) {
      // `_messages` is newest first: the first match is the newest.
      if (m.type == formMessageType &&
          !m.deleted &&
          m.senderId == message.senderId &&
          FormRequest.tryDecode(m.body)?.id == form.id) {
        return m.id == message.id;
      }
    }
    return true;
  }

  /// Answers the form request [message]. [botIsSender] is the chat's
  /// verdict that its sender is a bot. The values live only in [answers] of
  /// the caller; nothing here keeps them (decision F12).
  Future<FormSendResult> submitForm(
    Message message,
    Map<String, Object?> answers, {
    required bool botIsSender,
  }) => _forms.send(
    requestMessageId: message.id,
    state: BotFormState.submitted,
    answers: answers,
    botIsSender: botIsSender,
  );

  /// "Decline" on the form card.
  Future<FormSendResult> declineForm(
    Message message, {
    required bool botIsSender,
  }) => _forms.send(
    requestMessageId: message.id,
    state: BotFormState.declined,
    botIsSender: botIsSender,
  );

  JumpRequest? _jumpRequest;

  /// The last "scroll to this message" request (search, pinned bar); the
  /// message list carries it out once per request.
  JumpRequest? get jumpRequest => _jumpRequest;

  /// Scrolls the chat to [messageId] and highlights it.
  void jumpTo(String messageId) {
    _jumpRequest = JumpRequest(messageId);
    if (!_disposed) notifyListeners();
  }

  Future<Message?> findMessage(String id) =>
      (_db.select(_db.messages)..where(
            (m) => m.id.equals(id) & m.conversationId.equals(conversationId),
          ))
          .getSingleOrNull();

  late StreamSubscription<Message> _incoming;
  bool _disposed = false;
  // The first drift snapshot can legitimately be empty.
  bool _scopeLoaded = false;
  bool get scopeLoaded => _scopeLoaded;
  List<Message> _messages = [];
  List<Message> get messages => List.unmodifiable(_messages);
  static const _uuid = Uuid();

  /// Set when the hub rejects a send with `audit_recipient_missing` (Jay
  /// Business mode, KB1) — the archiver was dropped from the fan-out, which
  /// must never happen silently. Cleared on the next send attempt.
  bool _auditRecipientMissing = false;
  bool get auditRecipientMissing => _auditRecipientMissing;

  /// One-shot read: the UI calls this to show its snackbar exactly once per
  /// failure, instead of re-showing it on every rebuild while the flag
  /// stays true.
  bool consumeAuditRecipientMissing() {
    final value = _auditRecipientMissing;
    _auditRecipientMissing = false;
    return value;
  }

  /// Set when the hub rejects a send with `auditor_unavailable` (Jay
  /// Business mode, W2-F fail-closed rule) — the organization's auditor is
  /// not alive right now. Deliberately a SEPARATE flag from
  /// [auditRecipientMissing]: the two causes need distinct wording (one is a
  /// tamper/bug signal, the other an availability problem the user can just
  /// retry). Cleared on the next send attempt.
  bool _auditorUnavailable = false;
  bool get auditorUnavailable => _auditorUnavailable;

  /// One-shot read, same contract as [consumeAuditRecipientMissing].
  bool consumeAuditorUnavailable() {
    final value = _auditorUnavailable;
    _auditorUnavailable = false;
    return value;
  }

  /// Set when the hub/REST rejects a send/group action with
  /// `business_conversation_required` (Jay Business mode, P1 —
  /// `Organization.RequireBusinessConversations`): the recipient is enrolled
  /// in an organization that only allows this pair to talk inside a business
  /// conversation. Deliberately a separate flag — unlike
  /// [auditRecipientMissing]/[auditorUnavailable] this is not a failure to
  /// retry, it's a redirect: the UI offers to open/create the business
  /// conversation instead (see [createBusinessConversationWithPeer]).
  String? _spaceSendError;

  /// The screen localizes the latest channel refusal once.
  String? takeSpaceSendError() {
    final error = _spaceSendError;
    _spaceSendError = null;
    return error;
  }

  bool _businessConversationRequired = false;
  bool get businessConversationRequired => _businessConversationRequired;

  /// One-shot read, same contract as [consumeAuditRecipientMissing].
  bool consumeBusinessConversationRequired() {
    final value = _businessConversationRequired;
    _businessConversationRequired = false;
    return value;
  }

  /// P1 UI action: finds the organization both the caller and the peer are
  /// actively enrolled in (there is exactly one that could have triggered
  /// `business_conversation_required` for a 1:1 conversation) and creates a
  /// two-member business group with them — the same call the "new business
  /// chat" flow uses. Only meaningful for a 1:1 conversation, where
  /// [conversationId] IS the peer's device id. Returns the new group's id, or
  /// null if no shared organization could be found (should not happen if the
  /// server just rejected the send for this reason, but network state can
  /// have moved on).
  Future<String?> createBusinessConversationWithPeer() async {
    final myOrgs = await _api.getMyOrganizations();
    for (final org in myOrgs) {
      final enrollments = await _api.getOrganizationEnrollments(
        org.organizationId,
      );
      if (enrollments.any((e) => e.deviceId == conversationId)) {
        final response = await _api.createGroup('', [
          conversationId,
        ], organizationId: org.organizationId);
        return response['groupId'] as String;
      }
    }
    return null;
  }

  Future<void> markRead() async {
    final root = threadRootId;
    if (root != null) {
      // A thread scope reads the thread, never the main timeline.
      final threads = _threads;
      if (threads != null && !_disposed) {
        unawaited(
          threads
              .markRead(conversationId, root)
              .catchError((Object _) => false),
        );
      }
      return;
    }
    await (_db.update(_db.conversations)
          ..where((c) => c.id.equals(conversationId)))
        .write(const ConversationsCompanion(unreadCount: Value(0)));
    // Our other devices drop their unread count and notification too
    // (spec 2026-11-09-auto-resend-read-sync, S2). Best effort.
    final readSync = _readSync;
    if (readSync != null && !_disposed) {
      unawaited(
        readSync
            .conversationRead(conversationId)
            .catchError((Object _) => false),
      );
    }
  }

  /// Sends the read state to our other devices; null in tests without it.
  final ReadStateService? _readSync;

  /// Thread scope (arch-threads.md section 6): the root of the thread this
  /// controller shows and sends into; null = the main timeline. Messages
  /// sent here carry the thread key (MessageSender adds it).
  final String? threadRootId;

  /// Marks a thread scope read; null in tests without it.
  final ThreadService? _threads;

  /// Text the composer starts with (bot deep link `/start <payload>`), set
  /// once by the route; never sent without the user pressing send. Wins over
  /// a stored [loadDraft] because the user just asked for it explicitly.
  String? initialDraft;

  String get _draftKey => threadRootId == null
      ? 'draft:$conversationId'
      : '${threadDraftPrefix(conversationId)}$threadRootId';

  /// The unsent composer text of this conversation, or null. Kept in the
  /// local key-value table (never backed up, never sent) so it survives the
  /// OS killing the app in the background, not only a locked screen.
  Future<String?> loadDraft() async {
    final row = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(_draftKey))).getSingleOrNull();
    final text = row?.value;
    return text == null || text.trim().isEmpty ? null : text;
  }

  /// Own prefix, outside the draft texts: see [draftMentionsKey].
  String get _draftMentionsKey =>
      draftMentionsKey(conversationId, threadRootId);

  /// The suggestions the user picked in the stored draft (token and id),
  /// so a restored draft still addresses whom the user picked: the text
  /// alone holds only the user's private name. Empty when none; a
  /// malformed row is no picks.
  Future<List<PickedMention>> loadDraftMentions() async {
    final row = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(_draftMentionsKey))).getSingleOrNull();
    if (row == null) return const [];
    try {
      final raw = jsonDecode(row.value);
      if (raw is! List) return const [];
      return [
        for (final e in raw)
          if (e is Map)
            if ((e['id'], e['token']) case (
              final String id,
              final String token,
            ) when id.isNotEmpty && isValidMentionToken(token))
              (token: token, id: id),
      ];
    } on FormatException {
      return const [];
    }
  }

  /// Stores the picks of the current draft (see [loadDraftMentions]); an
  /// empty list removes the row. Call it with [saveDraft]; a blank draft
  /// removes the picks on its own.
  Future<void> saveDraftMentions(List<PickedMention> picked) async {
    if (picked.isEmpty) {
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.equals(_draftMentionsKey))).go();
      return;
    }
    Future<void> persist() => _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: _draftMentionsKey,
            value: jsonEncode([
              for (final p in picked) {'id': p.id, 'token': p.token},
            ]),
          ),
        );
    final root = threadRootId;
    if (root == null) {
      await persist();
    } else {
      await _db.transaction(() async {
        // Like [saveDraft]: never for a thread whose chat is gone.
        if (await threadRow(_db, conversationId, root) != null) await persist();
      });
    }
  }

  /// Stores [text] as the draft; blank text removes it (sent or cleared).
  Future<void> saveDraft(String text) async {
    if (text.trim().isEmpty) {
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.isIn([_draftKey, _draftMentionsKey]))).go();
      return;
    }
    Future<void> persist() => _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(key: _draftKey, value: text),
        );
    final root = threadRootId;
    if (root == null) {
      await persist();
    } else {
      await _db.transaction(() async {
        // A composer can flush during disposal after its chat was deleted.
        if (await threadRow(_db, conversationId, root) != null) await persist();
      });
    }
  }

  Message? _replyingTo;

  /// The message the next sent message will quote, or null.
  Message? get replyingTo => _replyingTo;

  void startReply(Message message) {
    _replyingTo = message;
    notifyListeners();
  }

  void cancelReply() {
    if (_replyingTo == null) return;
    _replyingTo = null;
    notifyListeners();
  }

  /// What a quote of [message] shows: the text, or for a file its caption
  /// (photo with a caption) or else its name, cut to [maxReplyPreview]. It
  /// is copied into the outgoing payload because the receiver may not have
  /// the original. A media message is quoted by its caption, else kind +
  /// name / duration ([l10n], default English).
  static String replyPreviewOf(Message message, [AppLocalizations? l10n]) {
    var text = message.body ?? '';
    if (message.type == 'file') {
      try {
        final file = Attachment.decode(text);
        text = file.caption ?? file.name;
      } catch (_) {
        text = '';
      }
    } else if (message.type == 'media') {
      final info = MediaInfo.tryDecode(text);
      text = info == null ? '' : mediaSummary(l10n ?? _english, info);
    } else if (message.type == pollMessageType) {
      final poll = PollPayload.tryDecode(text);
      text = poll == null ? '' : '📊 ${poll.question}';
    } else if (message.type == formMessageType) {
      // Never the body: it is JSON, and a summary must not leak answers.
      text = '📝 ${FormRequest.tryDecode(text)?.title ?? ''}';
    } else if (message.type == formSummaryMessageType) {
      text = FormSummary.tryDecode(text)?.title ?? '';
    }
    text = collapseDataImages(text);
    return text.length > maxReplyPreview
        ? text.substring(0, maxReplyPreview)
        : text;
  }

  /// Sends a text message. [mentions] are the identity ids of the members
  /// the user picked from the @ suggestions whose `@token` is still in
  /// [text] (MessageInput decides that); they travel as `mentions` so a bot
  /// is addressed even when its handle or name is ambiguous in the text.
  ///
  /// [run] (arch-steering-model.md 2.1, 4): the model, effort or send mode
  /// chosen for THIS message for a bot; attached only when that bot is
  /// addressed (1:1 with it, a mention of or a reply to it in a group) and
  /// something was chosen. A steer, interrupt or `/stop` carries the id of
  /// the bot's known run. The caller resets its choice after the send.
  ///
  /// The text may name a member by ANY name this user knows it by (the own
  /// contact name the suggestions insert, the profile name, the handle):
  /// `mentionTokens` tells the receivers which text stands for which id
  /// (mentions spec section 2). Clients without it show the text as typed.
  Future<void> sendMessage(
    String text, {
    List<String> mentions = const [],
    RunRequest? run,
  }) async {
    final mentioned = await _mentionsFor(text.trim(), mentions);
    final runJson = run == null
        ? null
        : runKeyFor(
            run: run,
            conversationId: conversationId,
            // Only the bot's own 1:1 chat is direct; anywhere else the bot
            // must be mentioned or replied to.
            isGroup: conversationId.toLowerCase() != run.bot.toLowerCase(),
            mentions: mentions,
            replyToSenderId: _replyingTo?.senderId,
            busy: botBusyState(run.bot),
            isStopCommand: isBotStopCommand(text),
          );
    return _send(
      text,
      'text',
      extra: {...?mentioned?.toPayload(), runKey: ?runJson},
      mentions: mentioned,
    );
  }

  /// Sends an `ask:` (arch-canvas-search-ask.md 3.1 step 6) built and
  /// re-checked by `AskBuilder.finalize`: a normal `type: text` message to
  /// the bot's 1:1 chat with the excerpt IN THE BODY (every bot can read
  /// it) and the additive `ask` structure when it fits 8 KiB. Only the
  /// bot's own direct conversation may carry it.
  Future<void> sendAsk(AskOutgoing ask) {
    if (ask.botId != conversationId) {
      throw ArgumentError.value(ask.botId, 'ask', 'not this conversation');
    }
    return _send(
      ask.body,
      'text',
      extra: {askKey: ?ask.ask},
      outboxOwnsRetry: true,
      askSources: ask.sent,
    );
  }

  /// A tap on [button] under the bot message [botMessage] (contract section
  /// 1, `action`): a normal text message whose body is the label (an old bot
  /// still understands it), quoting that bot message, plus the machine
  /// readable `action`. Independent of the reply the user may be composing.
  Future<void> sendAction(Message botMessage, MessageButton button) => _send(
    button.label,
    'text',
    reply: botMessage,
    extra: {
      'action': ActionRef(messageId: botMessage.id, id: button.id).toJson(),
    },
  );

  /// Whether [message] may be edited by this user here: an own, sent, plain
  /// text message outside business conversations (same limits as
  /// [deleteForEveryone], see there for why business is excluded).
  bool canEdit(Message message, {required bool business}) =>
      message.senderId == myIdentityId &&
      message.type == 'text' &&
      !message.deleted &&
      !business &&
      message.status != 'sending' &&
      message.status != 'failed';

  /// Replaces the text of an own message for every participant by sending a
  /// `type: edit` control message (contract section 1) with the FULL new
  /// body. Mirrors [deleteForEveryone]: a transient local control row rides
  /// the normal outbox (so our other devices get the edit through the same
  /// fan-out), and the local copy changes only after the send succeeded.
  /// Returns false when not allowed, unchanged, or the send failed.
  Future<bool> editMessage(String messageId, String newText) async {
    final text = newText.trim();
    if (text.isEmpty) return false;
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (target == null ||
        target.conversationId != conversationId ||
        !canEdit(target, business: false) ||
        target.body == text) {
      return false;
    }
    // WHY business is refused (fail closed, exactly like delete): business
    // messages are archived for audit and the archiver does not accept an
    // `edit` (it would stay queued for it until the TTL).
    if (!await _outsideBusiness()) return false;
    // An edit of a message with mentions sends them again for the NEW text
    // (an edit replaces them, mentions spec section 2): whoever is still
    // named in it stays mentioned, the others are dropped (an empty list
    // removes the chips everywhere). A message without mentions sends no
    // key, so nothing changes for it on any client.
    final before = await readMentions(_db, conversationId, messageId);
    MessageMentions? mentioned;
    if (before != null) {
      // The stored tokens count too: a contact renamed since the send
      // keeps its unchanged `@OldName` in the edited text.
      final tokens =
          (await _mentionsFor(
            text,
            before.ids,
            known: before.tokens,
          ))?.tokens ??
          const [];
      mentioned = MessageMentions(ids: mentionIdsOf(tokens), tokens: tokens);
    }
    final controlId = _uuid.v4();
    return _holding(controlId, () async {
      final now = DateTime.now();
      await _db.transaction(() async {
        await _db
            .into(_db.messages)
            .insert(
              MessagesCompanion.insert(
                id: controlId,
                conversationId: conversationId,
                senderId: myIdentityId,
                body: Value(text),
                type: const Value('edit'),
                status: const Value('sending'),
                createdAt: now,
              ),
            );
        await _storeExtra(controlId, {
          'editOf': messageId,
          ...?mentioned?.toPayload(),
        });
      });
      await retryMessage(controlId);
      final control = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(controlId))).getSingleOrNull();
      final sent = control?.status == 'sent';
      await _db.transaction(() async {
        if (sent) {
          await (_db.update(
            _db.messages,
          )..where((m) => m.id.equals(messageId))).write(
            MessagesCompanion(
              body: Value(text),
              // The same instant the payload carried as createdAt, so this
              // device orders a later copy of its own edit like everybody else.
              editedAt: Value(control!.createdAt),
            ),
          );
          if (mentioned != null) {
            await writeMentions(_db, conversationId, messageId, mentioned);
          }
        }
        await _dropControl(controlId);
      });
      return sent;
    });
  }

  /// Removes a transient control row with everything that belongs to it.
  Future<void> _dropControl(String controlId) => dropControlRow(_db, controlId);

  /// Whether this conversation is known NOT to be a business one: the local
  /// row says so and, for a group, the server confirms it. Fails CLOSED
  /// (unknown conversation or network error = business). Shared by edit,
  /// delete, reactions and media.
  Future<bool> _outsideBusiness({bool propagateRateLimit = false}) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null || conversation.organizationId != null) {
      return false;
    }
    return conversation.type != 'group' ||
        await _confirmNotBusiness(propagateRateLimit: propagateRateLimit);
  }

  /// Asks the server whether this group is a business group, failing CLOSED
  /// (a network error counts as "business").
  Future<bool> _confirmNotBusiness({bool propagateRateLimit = false}) async {
    // The cached organizationId may simply not be filled in yet. Asked
    // directly instead of through getGroupBusinessInfo: that helper turns a
    // network error into "not business", which here would mean failing OPEN.
    try {
      final response = await _api.transport.get<Map<String, dynamic>>(
        '/groups/$conversationId',
      );
      return !GroupBusinessInfo.fromJson(response.data!).isBusiness;
    } on DioException catch (error) {
      // Reviewed share batches can wait for the next API window. Keep all
      // ordinary callers fail-closed, and never cache business permission.
      if (propagateRateLimit && error.response?.statusCode == 429) rethrow;
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Payload keys of [messageId] that have no `messages` column (mentions,
  /// a button press, the target of an edit). WHY persisted next to the row
  /// and not kept in memory: a first send can fail BEFORE the outbox (and
  /// with it the exact payload) is written, and the retry may come from
  /// another controller or after a restart. Deleted once the outbox holds
  /// the payload.
  Future<void> _storeExtra(String messageId, Map<String, Object?> extra) async {
    if (extra.isEmpty) return;
    await _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: 'extra:$messageId',
            value: jsonEncode(extra),
          ),
        );
  }

  /// [caption] travels inside the attachment body (see [Attachment]).
  Future<void> sendAttachment(
    String name,
    Uint8List bytes, {
    String? caption,
  }) => _send(
    Attachment(name: name, bytes: bytes, caption: caption).encode(),
    'file',
  );

  /// Explicitly reviewed system-share input, independent of the composer's
  /// draft/reply. Only queues locally; the caller invokes retryMessage after
  /// the receipt is durable and the foreground session is checked again.
  Future<void> importSharedMessage({
    required ChatLocalHandoff handoff,
    String? text,
    PickedMedia? file,
    String? caption,
  }) async {
    final identity = myIdentityId;
    void check() {
      handoff.checkSession();
      if (_disposed ||
          myIdentityId != identity ||
          threadRootId != null ||
          !identical(handoff.database, _db)) {
        throw StateError('Share chat session changed');
      }
    }
    final guarded = ChatLocalHandoff(
      database: _db,
      messageId: handoff.messageId,
      checkSession: check,
      commitReceipt: handoff.commitReceipt,
      beforeCommit: handoff.beforeCommit,
    );
    check();
    if (file != null) {
      try {
        await sendMedia(file, caption: caption, localHandoff: guarded);
      } catch (_) {
        // A lock or failed receipt commit rolls back the row. Its imported
        // private copy must not linger, and a retry reuses this reserved id.
        if (await findMessage(handoff.messageId) == null) {
          await media.deleteLocal(MediaService.uploadFolder(handoff.messageId));
        }
        rethrow;
      }
    } else {
      if (text == null || text.trim().isEmpty) {
        throw ArgumentError('Empty shared text');
      }
      await _send(text, 'text', localHandoff: guarded);
    }
  }

  /// Encrypted media transfers (uploads, downloads, local copies); shared
  /// app-wide so a transfer outlives this chat screen.
  final MediaService media;

  /// The UI language, set by the chat screen: the fallback text old clients
  /// show (contract M7) and media reply quotes are written in the sender's
  /// language. English when unset (tests, background sends).
  AppLocalizations? localizations;

  static final _english = lookupAppLocalizations(const Locale('en'));

  /// Sends [source] through the encrypted media path (contract 4.1): the
  /// file is streamed into local media storage while hashing, an optimistic
  /// row of type `media` appears at once, then the upload runs and finally
  /// the `media` object goes out through the normal encrypted pipeline.
  /// This is also the hook the photo preview screen can call for large
  /// files. Throws [MediaTooLarge] before anything is stored.
  /// Returns how the first attempt ended (null: the row vanished), for a
  /// caller that must tell "waits for the automatic resend" from "can
  /// never be sent" (the bug report, review 2 of 1.9.0).
  Future<SendOutcome?> sendMedia(
    PickedMedia source, {
    MediaKind? kind,
    String? caption,
    int? durationMs,
    Uint8List? waveform,
    int? width,
    int? height,
    Uint8List? thumbnail,
    String? mime,
    ChatLocalHandoff? localHandoff,
  }) async {
    if (!isValidMediaName(source.name)) {
      throw ArgumentError('Invalid media name');
    }
    // Fail closed like edit, delete and reactions: a business archive
    // (K01) would record only the fallback text of a media message, and
    // the file itself is gone from the server after the retention.
    if (!await _outsideBusiness(propagateRateLimit: localHandoff != null)) {
      throw const MediaNotAllowed();
    }
    localHandoff?.checkSession();
    final id = localHandoff?.messageId ?? _uuid.v4();
    final folder = MediaService.uploadFolder(id);
    final stored = await media.importForUpload(
      id,
      source.name,
      source.openRead(),
    );
    final keys = newMediaKey();
    final trimmed = caption?.trim();
    // The receiver drops an invalid `media` object to the fallback text,
    // so whatever a picker reports is normalized here (parameters cut,
    // unknown shapes replaced by the type the name suggests).
    final type = normalizeMediaMime(mime ?? source.mimeType, source.name);
    final info = MediaInfo(
      id: '',
      kind: kind ?? mediaKindFor(source.name, mime: type),
      name: source.name,
      mime: type,
      size: stored.size,
      sha256: stored.sha256,
      key: keys.key,
      nonce: keys.nonce,
      durationMs: durationMs,
      width: width,
      height: height,
      thumbnail: thumbnail != null && thumbnail.length <= 24 * 1024
          ? thumbnail
          : null,
      waveform: waveform == null || waveform.isEmpty ? null : waveform,
      caption: trimmed == null || trimmed.isEmpty
          ? null
          : trimmed.length > 4096
          ? trimmed.substring(0, 4096)
          : trimmed,
    );
    if (MediaInfo.tryParse(info.toJson(), draft: true) == null) {
      await media.deleteLocal(folder);
      throw ArgumentError('Invalid media');
    }
    final now = DateTime.now();
    final reply = localHandoff == null ? _replyingTo : null;
    if (reply != null) cancelReply();
    await localHandoff?.beforeCommit?.call();
    await _db.transaction(() async {
      localHandoff?.checkSession();
      await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              conversationId: conversationId,
              senderId: myIdentityId,
              body: Value(info.encode()),
              type: const Value('media'),
              status: const Value('sending'),
              createdAt: now,
              threadRootId: Value(threadRootId),
              replyToId: Value(reply?.id),
              replySenderId: Value(reply?.senderId),
              replyPreview: Value(
                reply == null ? null : replyPreviewOf(reply, localizations),
              ),
            ),
          );
      await _storeUploadState(id, folder: folder);
      await (_db.update(_db.conversations)
            ..where((c) => c.id.equals(conversationId)))
          .write(ConversationsCompanion(lastMessageAt: Value(now)));
      if (localHandoff != null) {
        await localHandoff.commitReceipt();
        localHandoff.checkSession();
      }
    });
    if (localHandoff != null) return null;
    return retryMessage(id);
  }

  /// `mediaup:<messageId>`: where the local copy of an unfinished upload
  /// is and whether it finished (contract 4.1). The id, key and nonce live
  /// in the row body (a draft `media` object) and are updated as the
  /// upload proceeds, so a restart resumes through `GET /media/{id}/upload`.
  Future<void> _storeUploadState(String messageId, {required String folder}) =>
      storeUploadState(_db, messageId, folder: folder);

  /// Cancel on the bubble: stops the upload, withdraws the blob; the row
  /// becomes `failed` (retry starts a new upload, delete removes it).
  void cancelMediaUpload(String messageId) => media.cancelUpload(messageId);

  /// Sends [body] into THIS conversation marked as forwarded. The forward UI
  /// navigates to the target chat first and calls this on that chat's own
  /// controller (a second controller would mark the conversation read).
  Future<void> sendForwarded({required String body, required String type}) =>
      _send(body, type, forwarded: true);

  /// Whether the local user may react to [message] here: a real, sent
  /// bubble that is not a tombstone, outside business conversations (spec
  /// 2026-11-07-message-reactions, decisions).
  bool canReact(Message message, {required bool business}) =>
      !business &&
      !message.deleted &&
      reactableTypes.contains(message.type) &&
      message.status != 'sending' &&
      message.status != 'failed';

  /// Puts [emoji] on [messageId] for everyone in the conversation, WhatsApp
  /// style: one reaction per person, another emoji replaces it, the same
  /// emoji again removes it. Sent as a `type: reaction` control message
  /// through the normal outbox (our other devices get it through the same
  /// fan-out). Applied locally right away; restored if the send fails.
  /// Returns false when not allowed or the send failed.
  Future<bool> react(String messageId, String emoji) async {
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (target == null ||
        target.conversationId != conversationId ||
        !canReact(target, business: false) ||
        !isValidReactionEmoji(emoji)) {
      return false;
    }
    // Fail closed, like edit and delete: the archiver of a business
    // conversation would have to record reactions too (v1: none there).
    if (!await _outsideBusiness()) return false;
    final previous = await reactionOf(_db, messageId, myIdentityId);
    final next = previous?.emoji == emoji ? '' : emoji;
    final controlId = _uuid.v4();
    return _holding(controlId, () async {
      final now = DateTime.now();
      final reactedAt = now.millisecondsSinceEpoch;
      await _db.transaction(() async {
        await applyReaction(
          _db,
          messageId: messageId,
          reactorId: myIdentityId,
          conversationId: conversationId,
          emoji: next,
          reactedAt: reactedAt,
        );
        await _db
            .into(_db.messages)
            .insert(
              MessagesCompanion.insert(
                id: controlId,
                conversationId: conversationId,
                senderId: myIdentityId,
                body: Value(
                  ReactionPayload(targetId: messageId, emoji: next).encode(),
                ),
                type: const Value(reactionType),
                status: const Value('sending'),
                createdAt: now,
              ),
            );
        // WHY createdAt as an extra key: the messages column keeps whole
        // seconds only, and receivers order a person's reactions by it (last
        // writer wins). Extra keys are spread after the defaults, so this
        // millisecond value is what goes on the wire.
        await _storeExtra(controlId, {
          'createdAt': DateTime.fromMillisecondsSinceEpoch(
            reactedAt,
          ).toUtc().toIso8601String(),
        });
      });
      await retryMessage(controlId);
      final control = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(controlId))).getSingleOrNull();
      final sent = control?.status == 'sent';
      await _db.transaction(() async {
        if (!sent) {
          // Restore what was there, unless the user reacted again meanwhile.
          final current = await reactionOf(_db, messageId, myIdentityId);
          if (current != null && current.reactedAt == reactedAt) {
            if (previous == null) {
              await (_db.delete(_db.messageReactions)..where(
                    (r) =>
                        r.messageId.equals(messageId) &
                        r.reactorId.equals(myIdentityId),
                  ))
                  .go();
            } else {
              await _db
                  .into(_db.messageReactions)
                  .insertOnConflictUpdate(previous);
            }
          }
        }
        await _dropControl(controlId);
      });
      return sent;
    });
  }

  /// Whether the local user may pin or unpin [message] here: any member
  /// (spec decision), a real sent bubble or poll, outside business.
  bool canPin(Message message, {required bool business}) =>
      !business &&
      !message.deleted &&
      pinnableTypes.contains(message.type) &&
      message.status != 'sending' &&
      message.status != 'failed';

  /// Pinning [messageId] now would push the oldest pin out (the cap of
  /// [maxPinsPerConversation]); the UI asks first.
  bool pinReplacesOldest(String messageId) =>
      !isPinned(messageId) && pinnedMessages.length >= maxPinsPerConversation;

  /// Pins ([pinned] true) or unpins [messageId] for everyone in the
  /// conversation through a `type: pin` control message. At the cap the
  /// oldest pin is unpinned first (an explicit unpin, so every member ends
  /// with the same three). Applied locally at once, restored if the send
  /// fails. Returns false when not allowed or a send failed.
  Future<bool> setPinned(String messageId, bool pinned) async {
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (target == null ||
        target.conversationId != conversationId ||
        (pinned && !canPin(target, business: false))) {
      return false;
    }
    if (!await _outsideBusiness()) return false;
    if (pinned && pinReplacesOldest(messageId)) {
      final oldest = pinnedMessages.last;
      if (!await _sendPin(oldest.id, false)) return false;
    }
    return _sendPin(messageId, pinned);
  }

  Future<bool> _sendPin(String messageId, bool pinned) async {
    final previous = await pinOf(_db, conversationId, messageId);
    final now = DateTime.now();
    final changedAt = now.millisecondsSinceEpoch;
    return _sendControl(
      type: pinType,
      body: PinPayload(targetId: messageId, pinned: pinned).encode(),
      at: now,
      applyLocally: () => applyPin(
        _db,
        conversationId: conversationId,
        messageId: messageId,
        pinned: pinned,
        pinnedBy: myIdentityId,
        changedAt: changedAt,
      ),
      restore: () async {
        final current = await pinOf(_db, conversationId, messageId);
        if (current == null || current.changedAt != changedAt) return;
        if (previous == null) {
          await (_db.delete(_db.messagePins)..where(
                (p) =>
                    p.conversationId.equals(conversationId) &
                    p.messageId.equals(messageId),
              ))
              .go();
        } else {
          await _db.into(_db.messagePins).insertOnConflictUpdate(previous);
        }
      },
    );
  }

  /// Sends [poll] into this conversation (spec 2026-11-08-chat-extras): a
  /// local row of type `poll` that goes out as `text` + fallback + `poll`.
  /// Returns false in a business conversation (no polls there in v1).
  Future<bool> sendPoll(PollPayload poll) async {
    if (!await _outsideBusiness()) return false;
    final id = _uuid.v4();
    final now = DateTime.now();
    final reply = _replyingTo;
    if (reply != null) cancelReply();
    await _db.transaction(() async {
      await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              conversationId: conversationId,
              senderId: myIdentityId,
              body: Value(poll.encode()),
              type: const Value(pollMessageType),
              status: const Value('sending'),
              createdAt: now,
              threadRootId: Value(threadRootId),
              replyToId: Value(reply?.id),
              replySenderId: Value(reply?.senderId),
              replyPreview: Value(
                reply == null ? null : replyPreviewOf(reply, localizations),
              ),
            ),
          );
      await (_db.update(_db.conversations)
            ..where((c) => c.id.equals(conversationId)))
          .write(ConversationsCompanion(lastMessageAt: Value(now)));
    });
    await retryMessage(id);
    return true;
  }

  /// Whether the local user may vote on the poll [message] now.
  bool canVote(Message message, {required bool business}) =>
      !business &&
      message.type == pollMessageType &&
      !message.deleted &&
      message.status != 'sending' &&
      message.status != 'failed';

  /// Sets the local user's vote on [pollId] to [options] (empty withdraws
  /// it) through a `type: poll-vote` control message. Applied locally at
  /// once, restored if the send fails. Returns false when not allowed or
  /// the send failed.
  Future<bool> vote(String pollId, Iterable<int> options) async {
    final message = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(pollId))).getSingleOrNull();
    final poll = message == null ? null : PollPayload.tryDecode(message.body);
    final payload = PollVotePayload(pollId: pollId, options: options);
    if (message == null ||
        poll == null ||
        message.conversationId != conversationId ||
        !canVote(message, business: false) ||
        !voteFits(poll, payload.options)) {
      return false;
    }
    if (!await _outsideBusiness()) return false;
    final previous = await voteOf(_db, pollId, myIdentityId);
    final now = DateTime.now();
    final votedAt = now.millisecondsSinceEpoch;
    return _sendControl(
      type: pollVoteType,
      body: payload.encode(),
      at: now,
      applyLocally: () => applyVote(
        _db,
        pollId: pollId,
        voterId: myIdentityId,
        conversationId: conversationId,
        options: payload.options,
        votedAt: votedAt,
      ),
      restore: () async {
        final current = await voteOf(_db, pollId, myIdentityId);
        if (current == null || current.votedAt != votedAt) return;
        if (previous == null) {
          await (_db.delete(_db.pollVotes)..where(
                (v) => v.pollId.equals(pollId) & v.voterId.equals(myIdentityId),
              ))
              .go();
        } else {
          await _db.into(_db.pollVotes).insertOnConflictUpdate(previous);
        }
      },
    );
  }

  /// The shared path of pins and votes (like [react]): apply locally, send
  /// a transient control row through the outbox (own devices get it from
  /// the same fan-out), and on failure [restore] the previous state. The
  /// `createdAt` goes out with milliseconds (the column keeps seconds),
  /// because receivers order by it.
  Future<bool> _sendControl({
    required String type,
    required String body,
    required DateTime at,
    required Future<Object?> Function() applyLocally,
    required Future<void> Function() restore,
  }) async {
    final controlId = _uuid.v4();
    return _holding(controlId, () async {
      await _db.transaction(() async {
        await applyLocally();
        await _db
            .into(_db.messages)
            .insert(
              MessagesCompanion.insert(
                id: controlId,
                conversationId: conversationId,
                senderId: myIdentityId,
                body: Value(body),
                type: Value(type),
                status: const Value('sending'),
                createdAt: at,
              ),
            );
        await _storeExtra(controlId, {
          'createdAt': at.toUtc().toIso8601String(),
        });
      });
      await retryMessage(controlId);
      final control = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(controlId))).getSingleOrNull();
      final sent = control?.status == 'sent';
      await _db.transaction(() async {
        if (!sent) await restore();
        await _dropControl(controlId);
      });
      return sent;
    });
  }

  /// Removes the message from this device only. Works for any message,
  /// including tombstones and failed sends (also drops its pending outbox).
  Future<void> deleteForMe(String messageId) async {
    final message = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    await _db.transaction(() async {
      await deleteReactionsOf(_db, messageId);
      await deletePinsOf(_db, messageId);
      await deleteVotesOf(_db, messageId);
      await deleteFormSummaryOf(_db, messageId);
      await (_db.delete(
        _db.messages,
      )..where((m) => m.id.equals(messageId))).go();
      await (_db.delete(_db.backupState)..where(
            (s) => s.key.isIn([
              'outbox:$messageId',
              'extra:$messageId',
              'mediaup:$messageId',
              '$sendFailPrefix$messageId',
              mentionKey(conversationId, messageId),
            ]),
          ))
          .go();
    });
    if (message?.type == 'media') {
      media.cancelUpload(messageId);
      await deleteUnreferencedMedia(_db, media, message!.body, messageId);
    }
  }

  /// Deletes an own, already sent message for every participant by sending a
  /// `delete` control message through the normal encrypted pipeline. Returns
  /// false (and leaves the original untouched) if it is not allowed or the
  /// send failed, so the UI can say so.
  Future<bool> deleteForEveryone(String messageId) async {
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (target == null ||
        target.senderId != myIdentityId ||
        target.conversationId != conversationId ||
        target.deleted ||
        target.type == 'call-event' ||
        target.type == 'delete' ||
        target.status == 'sending' ||
        target.status == 'failed') {
      return false;
    }
    // Fail CLOSED: business messages are archived and must never be
    // retracted.
    if (!await _outsideBusiness()) return false;
    // A local row of type 'delete' reuses the outbox, so a retry resends the
    // SAME ciphertext and the receiver's redelivery marker keeps it idempotent.
    // It deliberately does not touch lastMessageAt.
    final controlId = _uuid.v4();
    return _holding(controlId, () async {
      await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              id: controlId,
              conversationId: conversationId,
              senderId: myIdentityId,
              body: Value(messageId),
              type: const Value('delete'),
              status: const Value('sending'),
              createdAt: DateTime.now(),
            ),
          );
      await retryMessage(controlId);
      final control = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(controlId))).getSingleOrNull();
      final sent = control?.status == 'sent';
      await _db.transaction(() async {
        // Only after a successful send does the original change, exactly like
        // on the receiving side.
        if (sent) await tombstoneMessage(_db, messageId);
        await _dropControl(controlId);
      });
      if (sent && target.type == 'media') {
        await deleteUnreferencedMedia(_db, media, target.body, messageId);
      }
      return sent;
    });
  }

  Future<void> _send(
    String text,
    String type, {
    bool forwarded = false,
    bool outboxOwnsRetry = false,
    Message? reply,
    Map<String, Object?> extra = const {},
    List<AskItem>? askSources,
    MessageMentions? mentions,
    ChatLocalHandoff? localHandoff,
  }) async {
    if (text.trim().isEmpty) return;
    final id = localHandoff?.messageId ?? _uuid.v4();
    final now = DateTime.now();
    final draftReply = reply == null && !forwarded && localHandoff == null
        ? _replyingTo
        : null;
    reply ??= draftReply;
    await localHandoff?.beforeCommit?.call();
    await _db.transaction(() async {
      localHandoff?.checkSession();
      await _storeExtra(id, extra);
      // Kept for the bubble: the outbox payload is gone once delivered.
      if (mentions != null) {
        await writeMentions(_db, conversationId, id, mentions);
      }
      if (askSources != null) {
        // Kept with the row so a delivery retry can recheck the excerpt's
        // sources before it ever leaves the device again.
        await _db
            .into(_db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(
                key: '$askSourcesPrefix$id',
                value: jsonEncode([
                  for (final i in askSources)
                    {'m': i.messageId, 'c': i.conversationId},
                ]),
              ),
            );
      }
      await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              conversationId: conversationId,
              senderId: myIdentityId,
              body: Value(text),
              type: Value(type),
              status: const Value('sending'),
              createdAt: now,
              threadRootId: Value(threadRootId),
              replyToId: Value(reply?.id),
              replySenderId: Value(reply?.senderId),
              replyPreview: Value(
                reply == null ? null : replyPreviewOf(reply, localizations),
              ),
              forwarded: Value(forwarded),
            ),
          );
      await (_db.update(_db.conversations)
            ..where((c) => c.id.equals(conversationId)))
          .write(ConversationsCompanion(lastMessageAt: Value(now)));
      if (localHandoff != null) {
        await localHandoff.commitReceipt();
        localHandoff.checkSession();
      }
    });
    if (localHandoff != null) return;
    if (draftReply != null && identical(draftReply, _replyingTo)) {
      cancelReply();
    }
    if (!outboxOwnsRetry) {
      await retryMessage(id);
      return;
    }
    try {
      await retryMessage(id);
    } catch (_) {
      // The persisted row already owns this disclosure. Surface delivery
      // and the usual retry on its DM bubble without inserting another row.
      await (_db.update(_db.messages)
            ..where((m) => m.id.equals(id) & m.status.equals('sending')))
          .write(const MessagesCompanion(status: Value('failed')));
    }
  }

  /// Told the id of every own message queued or retried here; the app adds
  /// a 1:1 peer as a contact on reply (ContactsController.addPeerOnReply).
  final void Function(String messageId)? onOwnSend;

  /// Sends (again) an own message of THIS conversation through the shared
  /// [MessageSender] (a media row first finishes its upload). A tap on the
  /// bubble is a manual attempt: it always runs and resets the automatic
  /// backoff (R3).
  Future<SendOutcome?> retryMessage(String messageId) async {
    onOwnSend?.call(messageId);
    final message = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (message == null || message.conversationId != conversationId) {
      return null;
    }
    _auditRecipientMissing = false;
    _auditorUnavailable = false;
    _businessConversationRequired = false;
    final outcome = await _sender.send(messageId, localizations: localizations);
    // The hub reports these as a plain-text HubException message; surfacing
    // them distinctly (rather than a generic "failed") is required by KB1:
    // this must never look like an ordinary delivery hiccup.
    final error = outcome.error?.toString() ?? '';
    if (error.contains('audit_recipient_missing')) {
      _auditRecipientMissing = true;
    } else if (error.contains('auditor_unavailable')) {
      _auditorUnavailable = true;
    } else if (error.contains('business_conversation_required')) {
      _businessConversationRequired = true;
    }
    if (outcome.reason == 'fanout_too_many_devices' ||
        error.contains('space_device_limit')) {
      _spaceSendError = 'space_device_limit';
    } else if (error.contains('channel_archived')) {
      _spaceSendError = 'channel_archived';
    }
    if (outcome.error != null && !_disposed) notifyListeners();
    _resend?.attempted(messageId, outcome);
    return outcome;
  }

  /// Runs [flow] on the transient control row [controlId] while holding it,
  /// so the automatic resend never touches a row whose flow still restores
  /// or finishes the local state (R7).
  Future<T> _holding<T>(String controlId, Future<T> Function() flow) async {
    final registry = OutboxRegistry.forDatabase(_db);
    registry.hold(controlId);
    try {
      return await flow();
    } finally {
      registry.release(controlId);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _botRuns.removeListener(_onBotRunsChanged);
    _runFreshnessTimer?.cancel();
    if (_runQueries != null) _signalR.removeListener(_onHubChanged);
    _subscription.cancel();
    _reactionSubscription.cancel();
    _pinSubscription.cancel();
    _voteSubscription.cancel();
    _topicSubscription.cancel();
    _mentionSubscription.cancel();
    _groupChangedSubscription?.cancel();
    _incoming.cancel();
    _sendFailSubscription?.cancel();
    super.dispose();
  }
}
