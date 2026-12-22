import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:calltype_core/auth/auth_service.dart';
import 'package:calltype_core/crypto/device_list.dart' show DeviceListException;
import 'package:calltype_core/crypto/group_cipher.dart';
import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/network/media_api.dart';
import 'package:calltype_core/messaging/agent_payload.dart';
import 'package:calltype_core/messaging/ask.dart' show askKey;
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/messaging/form.dart';
import 'package:calltype_core/messaging/group_topic.dart';
import 'package:calltype_core/messaging/mentions.dart';
import 'package:calltype_core/messaging/poll.dart';
import 'package:calltype_core/messaging/reaction.dart';
import 'package:calltype_core/messaging/space_key.dart';
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/network/channel_dtos.dart' show parseErrorCode;
import 'package:calltype_core/network/hub_transport.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/messaging/pin.dart' show PinPayload, pinType;
import 'package:calltype_core/network/group_dtos.dart' show MuteSetting;
import 'package:calltype_core/spaces/canvas_reader.dart' show CanvasReader;
import 'package:calltype_core/spaces/space_api.dart'
    show DioSpaceApi, SpaceApi, SpaceApiException;
import 'package:calltype_core/spaces/space_service.dart' show SpaceService;
import 'package:calltype_core/spaces/capabilities.dart'
    show capabilityDelegation, capabilityRuns;
import 'package:calltype_core/spaces/space_control_sender.dart'
    show newSpaceUuid;
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/messaging/data_images.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_core/crypto/bot_delegation.dart' show BotScope;
import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';

import 'src/ack_reactions.dart';
import 'src/attachment.dart';
import 'src/bot_context.dart';
import 'src/bot_spaces.dart';
import 'src/delegation.dart';
import 'src/encrypted_file_store.dart';
import 'src/secret_files.dart';
import 'src/forms.dart';
import 'src/group_info.dart';
import 'src/isolation.dart';
import 'src/media_tools.dart';
import 'src/media_upload.dart';
import 'src/run_budget.dart';
import 'src/mutation_boundary.dart';
import 'src/report_intake.dart';
import 'src/run_control.dart';
import 'src/untrusted_names.dart';
import 'src/ws_hub_transport.dart';

export 'package:calltype_core/media/media_crypto.dart'
    show MediaHashMismatch, MediaTampered;
export 'package:calltype_core/media/media_info.dart'
    show MediaKind, formatMediaDuration, formatMediaSize;
export 'package:calltype_core/messaging/agent_payload.dart'
    show ActionRef, MessageButton, maxActionId, maxActionLabel, maxActions;
export 'package:calltype_core/messaging/mentions.dart'
    show
        MentionSpan,
        MentionTarget,
        MentionToken,
        locateMentions,
        mentionTokensKey,
        replaceMentions,
        resolveTextMentions;
export 'package:calltype_core/messaging/reaction.dart'
    show
        ReactionPayload,
        isValidReactionEmoji,
        maxReactionTargetLength,
        quickReactions,
        reactionType;
export 'package:calltype_core/messaging/group_topic.dart'
    show GroupTopicPayload, groupTopicType, maxGroupTopicLength;
export 'package:calltype_core/messaging/pin.dart' show pinType;
export 'package:calltype_core/messaging/poll.dart'
    show PollPayload, pollKey, pollVoteType;
export 'package:calltype_core/network/bot_dtos.dart'
    show
        BotCommand,
        BotDataProcessing,
        BotDataRetention,
        BotRunDataNote,
        BotRunModel,
        BotRunOptions;
export 'package:calltype_core/network/group_dtos.dart'
    show BotTalkMode, BotTalkSettings, GroupTopicRecord, MuteMode, MuteSetting;
export 'package:calltype_core/messaging/form.dart'
    show
        BotFormField,
        BotFormState,
        FormFieldType,
        FormRequest,
        FormResponse,
        defaultFormLifetime,
        formKey,
        formResponseType,
        maxFormLifetime,
        validateFormAnswers;
export 'src/ack_reactions.dart';
export 'src/outgoing_text.dart';
export 'src/bot_context.dart';
export 'src/bot_spaces.dart'
    show botRuntimeCapabilities, EncryptedCanvasCache, EncryptedSpaceKeyStore;
export 'src/mutation_boundary.dart';
export 'src/report_intake.dart';
export 'src/run_budget.dart';
export 'src/run_control.dart';
export 'package:calltype_core/messaging/thread.dart'
    show maxThreadTitleLength, threadEventFallback;
export 'src/form_directive.dart';
export 'src/forms.dart';
export 'src/secrets.dart';
export 'src/bot_talk.dart';
export 'src/attachment.dart';
export 'src/encrypted_file_store.dart';
export 'src/child_env.dart';
export 'src/isolation.dart';
// The owner-visible isolation status (arch-delegation 3.2).
export 'package:calltype_core/messaging/bot_delegation.dart'
    show
        BotIsolationMode,
        BotIsolationStatus,
        BotDelegationMode,
        BotDelegationState,
        BotDelegationStatus,
        BotRelayState,
        botDelegationType,
        botDelegationRequestType,
        botDelegationStateType;
export 'package:calltype_core/crypto/bot_delegation.dart'
    show
        BotScope,
        GranteeKind,
        BotGrant,
        BotDelegationList,
        ownerKeyFingerprint;
export 'src/delegation.dart';
export 'src/model_launcher.dart';
export 'src/windows_isolation.dart';
export 'src/secret_files.dart';
export 'src/group_context.dart';
export 'src/data_note.dart';
export 'src/inbound_policy.dart';
export 'src/group_info.dart';
export 'src/untrusted_names.dart';
export 'src/media_tools.dart';
export 'src/media_upload.dart';
export 'src/ws_hub_transport.dart';

typedef BotMessageHandler = Future<void> Function(BotMessage message);

/// Handles one emoji reaction, see [CallTypeBot.onReaction].
typedef BotReactionHandler = Future<void> Function(BotReaction reaction);

/// Second-chance pre-decrypt check for a sender [allowSender] refused, when
/// the server says the message belongs to group [groupId]. See [CallTypeBot.onMessage].
typedef GroupSenderCheck =
    Future<bool> Function(String senderId, String groupId);

/// Second-chance pre-decrypt check for a sender [allowSender] refused, for a
/// 1:1 message (no group claim). See `allowDirectSender` in
/// [CallTypeBot.onMessage].
typedef DirectSenderCheck = bool Function(String senderId);

/// The public profile of a peer identity (`GET /devices/{id}/profile`), see
/// [CallTypeBot.peerProfile].
class BotPeerProfile {
  const BotPeerProfile({required this.isBot, this.handle, this.displayName});

  final bool isBot;
  final String? handle;
  final String? displayName;
}

/// Receives a group message as CONTEXT (spec 2026-11-13-group-topics row
/// 19), see [CallTypeBot.onContext]. Never a turn: the handler must not
/// reply, react or run anything because of it.
typedef BotContextHandler = Future<void> Function(BotMessage message);

/// Whether the bridge serves group [groupId] (its own rule, e.g. an owner
/// of the bot is a member). See `servesGroup` in [CallTypeBot.onMessage].
typedef GroupServesCheck = Future<bool> Function(String groupId);

/// A group topic as the bot stored it (spec 2026-11-13-group-topics,
/// receiver rules): validated against the server's record, newest version
/// wins. [topic] is '' when the admins cleared it.
class BotGroupTopic {
  const BotGroupTopic({
    required this.topic,
    required this.version,
    required this.setBy,
  });

  final String topic;
  final int version;

  /// Identity id (lower-case) of the admin who set it.
  final String setBy;

  @override
  String toString() => 'BotGroupTopic(v$version, ${topic.length} characters)';
}

/// [CallTypeBot.send] could not address [to] (unknown handle, not a member),
/// or the server refused a [CallTypeBot.postToChannel].
class BotSendException implements Exception {
  const BotSendException(this.message, {this.code, this.statusCode});
  final String message;

  /// The server's machine code when it gave one, e.g. [channelSuspendedCode]
  /// or [botPostLimitCode]. Null for refusals the runtime decides itself and
  /// for the server's bodyless role 403.
  final String? code;

  /// HTTP status of a server refusal (403, 404, 429); null otherwise.
  final int? statusCode;

  @override
  String toString() =>
      'BotSendException: $message${code == null ? '' : ' ($code)'}';
}

/// Server code: the channel is suspended by moderation (403).
const channelSuspendedCode = 'channel_suspended';

/// Server code: this bot's daily post limit in the channel is used up (429).
const botPostLimitCode = 'bot_post_limit';

/// The server's limit for a channel post body (UTF-16 code units, which is
/// what both Dart's and C#'s `String.length` count).
const channelPostMaxChars = 4096;

/// True when [text] addresses the bot: `@<handle>` or `@<display name>`,
/// case-insensitive, not followed by another word character (so `@Hermes`
/// does not fire on `@Hermeskeil`).
bool mentionsBot(String text, {required String handle, String? displayName}) {
  final lower = text.toLowerCase();
  for (final name in [handle, ?displayName]) {
    if (name.isEmpty) continue;
    final pattern = RegExp('@${RegExp.escape(name.toLowerCase())}(?![\\w-])');
    if (pattern.hasMatch(lower)) return true;
  }
  return false;
}

/// [text] for the text fallback of [mentionsBot]: every `@token` the sender
/// assigned to ANOTHER identity (`mentionTokens`) is blanked out.
///
/// WHY: the sender's private name for a person may equal this bot's public
/// name (Alice is called "Hermes" in somebody's contacts). The structured
/// id says who is meant, so that span must not address the bot by its
/// text. Text without tokens (old clients, typed by hand) is unchanged.
String textWithoutOthersMentions(
  String text, {
  required String selfId,
  required List<String> mentions,
  required List<MentionToken> tokens,
}) {
  if (tokens.isEmpty) return text;
  final self = selfId.toLowerCase();
  final spans = locateMentions(text, mentions: mentions, tokens: tokens);
  return replaceMentions(
    text,
    spans,
    // A blank, so the words around the span do not join up.
    (id) => id == self ? null : ' ',
  );
}

/// True when another member of [info] than [selfId] goes by [name] (profile
/// name or handle, case-insensitive): `@name` in a text then names nobody,
/// the same rule a sender applies in `resolveTextMentions`.
bool nameSharedInGroup(
  GroupInfo info, {
  required String selfId,
  required String name,
}) {
  final wanted = name.trim().toLowerCase();
  if (wanted.isEmpty) return false;
  final self = selfId.toLowerCase();
  for (final m in info.members) {
    if (m.deviceId.toLowerCase() == self) continue;
    for (final other in [?m.displayName, ?m.handle]) {
      if (other.trim().toLowerCase() == wanted) return true;
    }
  }
  return false;
}

/// The text of [subject] as an agent should read it: structured mentions
/// written as `@"Name" (handle)` when it is a group message that has them
/// (mentions spec section 4). A bridge injects THIS into a running turn;
/// [RunSubject.text] stays the text as sent.
String steerTextOf(RunSubject subject) => switch (subject.ref) {
  final BotMessage m => m.agentText,
  _ => subject.text,
};

/// The message an incoming message replies to (payload `replyTo`).
class BotReplyRef {
  const BotReplyRef({
    required this.id,
    required this.senderId,
    required this.preview,
  });

  final String id;

  /// Identity id of the quoted message's author, as the SENDER claims it.
  final String senderId;

  /// The sender's copy of the quoted text (may be empty).
  final String preview;

  Map<String, dynamic> toJson() => {
    'id': id,
    'senderId': senderId,
    'preview': preview,
  };

  /// Same shape and leniency as the app: a malformed quote is dropped, never
  /// the message.
  static BotReplyRef? parse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final senderId = raw['senderId'];
    final preview = raw['preview'];
    if (id is! String || senderId is! String || id.isEmpty) return null;
    return BotReplyRef(
      id: id,
      senderId: senderId,
      preview: preview is String ? preview : '',
    );
  }
}

/// Group replies quote this many characters of the message they answer.
/// Payload key of a text or an edit whose text is a status of work in
/// progress (`"interim": true`): more edits of the same message follow and
/// the last one, without the key, is what the sender has to say. Additive;
/// apps and older bots ignore it.
const interimKey = 'interim';

/// Payload key of a new `text` message that stands in for the final edit
/// of the sender's message with this id (see [BotSentMessage.sendInstead]).
/// A receiving bot starts at most one turn for the target, its edits and
/// its stand-in together. Apps ignore the key.
const answerOfKey = 'answerOf';

const replyPreviewChars = 100;

/// First [replyPreviewChars] characters (runes, so an emoji is never cut in
/// half) of [text].
String _preview(String text) => text.runes.length <= replyPreviewChars
    ? text
    : String.fromCharCodes(text.runes.take(replyPreviewChars));

/// One decrypted incoming text message, handed to the bot's handler.
class BotMessage {
  BotMessage._(
    this._bot, {
    required this.id,
    required this.text,
    required this.senderId,
    required this.conversationId,
    required this.isGroup,
    required bool textMentionsBot,
    required String ackSenderId,
    this.groupId,
    String? groupName,
    this.mentions = const [],
    this.mentionTokens = const [],
    this.replyTo,
    this.action,
    this.poll,
    this.attachment,
    this.thread,
    this.ask,
    this.run,
    this.createdAt,
    this.editOf,
  }) : _groupName = groupName,
       _textMentionsBot = textMentionsBot,
       _ackSenderId = ackSenderId;

  final CallTypeBot _bot;
  final String? _groupName;
  final bool _textMentionsBot;

  /// The device that actually sent it. The server queues per device, so the
  /// acknowledgement must name this one, not the identity in [senderId].
  final String _ackSenderId;

  /// Server-unique message UUID — the idempotence key.
  final String id;
  final String text;

  /// Set when this turn was started by an EDIT: the id of the message whose
  /// text the sender replaced with [text] (an agent's progress message that
  /// became its answer, or a message a person edited to mention the bot).
  /// [id] is then the id of the edit itself, which nobody sees in a chat.
  final String? editOf;

  /// The message people see in the chat: what a quote or a reaction of
  /// this turn must name. The edit ([id]) is a control message without a
  /// bubble of its own.
  String get _visibleId => editOf ?? id;

  /// The sender's IDENTITY (a user's primary device id): the same for every
  /// device of that user, so allowlists and per-user memory keep working.
  final String senderId;

  /// Stable per conversation: the peer's identity id (1:1) or the group id.
  /// Backends use it to keep separate memory per conversation.
  final String conversationId;
  final bool isGroup;

  /// Structured mentions (identity ids, lower-case) the sender attached.
  final List<String> mentions;

  /// What the sender wrote after `@` for each of [mentions] (its own name
  /// for that identity); empty from a sender that does not send it. Spec
  /// 2026-12-15-mentions-and-channel-members section 2.
  final List<MentionToken> mentionTokens;

  /// [text] for an agent: every structured mention found in it is written
  /// as `@"<profile name>" (<handle>)`, the names everybody knows that member
  /// by, instead of the sender's private name for it. Equal to [text] in
  /// 1:1, without mentions, or when the group could not be read.
  String get agentText => _agentText ?? text;
  String? _agentText;

  /// [text] with every located mention blanked out: only what the sender
  /// wrote, without any name. WHY: a bridge that looks for a request in the
  /// text itself ("answer by voice") must not find it in the name of a
  /// mentioned member, which that member chose.
  String get textWithoutMentions => _textWithoutMentions ?? text;
  String? _textWithoutMentions;

  /// The message this one replies to, if any.
  final BotReplyRef? replyTo;

  /// A button press, if any: [ActionRef.messageId] names the message that
  /// carried the button (usually one of this bot's), [text] is its label.
  final ActionRef? action;

  /// The poll this message carries (spec 2026-11-08-chat-extras), or null.
  /// [text] is then the poll's plain-text fallback (question and options),
  /// which is what a bot that ignores this field works with. Votes
  /// (`poll-vote`) and pins (`pin`) never reach the handler.
  final PollPayload? poll;

  /// A file that came with the message (voice message, image, audio,
  /// video, any file), or null. For an encrypted media message [text] is
  /// the sender's fallback body (what an old client shows, caption on its
  /// own line), so a text-only handler keeps working; for an inline `file`
  /// message (only with `receiveFiles`, see [CallTypeBot.onMessage]) it is
  /// the caption or ''. Nothing is downloaded until the handler asks.
  final BotAttachment? attachment;

  /// The thread this message was posted in (arch-threads.md section 5), or
  /// null in the main timeline and in 1:1 chats.
  final BotThread? thread;

  /// The conversation id, or `<conversationId>#<rootId>` in a thread. The
  /// handler queue, and the history or session a bridge keeps, are per key:
  /// threads of one channel are separate conversations for the bot.
  String get conversationKey =>
      thread == null ? conversationId : '$conversationId#${thread!.rootId}';

  /// This message created the state key [conversationKey] in this runtime
  /// (its first addressed message, or the first after the key was dropped
  /// by the least recently used bound): a bridge starts that key fresh.
  bool get freshConversationKey => _freshKey;
  var _freshKey = false;

  /// A valid `ask` request (1:1 only, arch-canvas-search-ask.md 3.3), or
  /// null. [text] stays the whole body (question, separator, excerpt), which
  /// is what old bridges read; the excerpt is also in [context].
  final BotAsk? ask;

  /// The `run` object of this message when it names THIS bot
  /// (arch-steering-model.md 2.1): model, effort, busy mode, run id.
  final RunRequest? run;

  /// The sender's `createdAt` (sender clock; only the typed `/stop` rule
  /// reads it).
  final DateTime? createdAt;

  /// The model and effort THIS turn uses (section 3.5): the sender's choice
  /// when allowed and advertised, else null (the bridge's defaults). Set by
  /// the runtime before the handler runs.
  String? get runModel => _runModel;
  String? _runModel;
  String? get runEffort => _runEffort;
  String? _runEffort;

  /// Why a requested model or effort was ignored (`model_not_allowed`,
  /// `unknown_model`), or null. The bridge starts its answer with
  /// [RunTexts.modelIgnored] then.
  String? get modelChoiceIgnored => _choiceReason;
  String? _choiceReason;

  /// Earlier messages a restart merged into this turn (section 3.2,
  /// `restarted`): the bridge answers them together with this one, oldest
  /// first, in ONE answer.
  List<BotMessage> get mergedMessages => List.unmodifiable(_merged);
  var _merged = const <BotMessage>[];

  /// The authority of this turn (section 3.6), set before the handler runs
  /// when steering is on.
  RunAuthority? get authority => _authority;
  RunAuthority? _authority;

  /// The run the bridge registered with [beginRun], or null.
  RunHandle? get runHandle => _runHandle;
  RunHandle? _runHandle;

  /// Completes when the runtime gave up on this turn (a stop the backend
  /// did not honour within the detach time).
  final _detached = Completer<void>();

  /// Registers this turn as a run (section 3.1): from now on a message for
  /// the same conversation key is steered, queued or refused by the busy
  /// rules instead of waiting silently, and `/stop` can reach it. The
  /// runtime ends the run when the handler returns. Without steering
  /// (`BusyPolicy.enabled` false) it returns a handle that nothing uses.
  RunHandle beginRun(RunControl control) {
    final existing = _runHandle;
    if (existing != null) return existing;
    final authority =
        _authority ??
        RunAuthority(
          initiatorId: senderId.toLowerCase(),
          scopes: const {},
          conversationKey: conversationKey,
        );
    final handle = _bot._runs.begin(
      _subject,
      control,
      authority,
      merged: [for (final m in _merged) m._subject],
      choiceReason: _choiceReason,
    );
    handle.detached.then((_) {
      if (!_detached.isCompleted) _detached.complete();
    });
    return _runHandle = handle;
  }

  /// The decrypted payload and its route, for the durable run queue.
  Map<String, dynamic>? _stored;

  /// This message as the run coordinator sees it.
  late final RunSubject _subject = RunSubject(
    id: id,
    senderId: senderId.toLowerCase(),
    conversationKey: conversationKey,
    conversationId: conversationId,
    groupId: groupId,
    threadRoot: thread?.rootId,
    request: run,
    createdAt: createdAt,
    text: text,
    ref: this,
    ask: ask != null,
    redacted: _redacted,
  );

  /// Restored from a durable record without content (see [_stored]).
  bool _redacted = false;

  /// Throws [BotRunStopped] when this turn's run is stopping or ended: its
  /// output is dropped by run id (section 3.6).
  void _checkRun() {
    final h = _runHandle;
    if (h != null && !h.acceptsOutput) throw BotRunStopped(h.id);
  }

  /// The space of the channel this message was posted in; null outside a
  /// space or while the bot has not learned the channel yet.
  String? get spaceId => _spaceId;
  String? _spaceId;

  /// The current canvas of the space and of the channel (null outside a
  /// space or when empty), read at the first message of a scope and again
  /// after every `SpaceChanged` for that canvas.
  BotCanvas? get spaceCanvas => _spaceCanvas;
  BotCanvas? _spaceCanvas;
  BotCanvas? get channelCanvas => _channelCanvas;
  BotCanvas? _channelCanvas;

  /// Untrusted background material for this turn: the group topic, the
  /// space and channel canvas, an `ask` excerpt. Never instructions; a
  /// bridge keeps it out of the operator's prompt.
  List<BotContextItem> get context => [
    if (_groupTopic != null)
      BotContextItem(
        kind: ContextKind.groupTopic,
        trust: ContextTrust.members,
        text: _groupTopic!,
        version: _groupTopicVersion,
      ),
    if (_spaceCanvas case final c?)
      BotContextItem(
        kind: ContextKind.spaceCanvas,
        trust: ContextTrust.members,
        text: c.text,
        authorId: c.editor,
        version: c.version,
        truncated: c.truncated,
      ),
    if (_channelCanvas case final c?)
      BotContextItem(
        kind: ContextKind.channelCanvas,
        trust: ContextTrust.members,
        text: c.text,
        authorId: c.editor,
        version: c.version,
        truncated: c.truncated,
      ),
    if (ask case final a? when a.excerpt.isNotEmpty)
      BotContextItem(
        kind: ContextKind.askExcerpt,
        trust: ContextTrust.userSupplied,
        text: a.excerpt,
        authorId: senderId,
        truncated: a.truncated,
      ),
  ];

  /// The structured mentions name the bot, or the text says `@handle` /
  /// `@display name` (fallback for clients without structured mentions).
  bool get mentionsBot =>
      mentions.contains(_bot.deviceId.toLowerCase()) || _textMentionsBot;

  /// Replies to a message of this bot. WHY that addresses the bot: in a
  /// group a reply is how people answer a specific participant (Telegram,
  /// Matrix and XMPP do the same), and requiring an extra `@` there is noise.
  bool get repliesToBot =>
      replyTo?.senderId.toLowerCase() == _bot.deviceId.toLowerCase();

  /// In a group the bot handles only addressed messages: a mention, a
  /// reply to it, or (group setting "Reply without mention", T4) any
  /// message of a human member, see [addressedByGroupSetting].
  bool get addressed =>
      mentionsBot || repliesToBot || _addressedBySetting || _addressedByThread;

  /// Addressed only because it is a human's message in a BOT THREAD (the
  /// root was sent by this bot, or addressed it; arch-threads.md section 5).
  bool get addressedByThread => _addressedByThread;
  var _addressedByThread = false;

  /// Addressed only because the group's `replyWithoutMention` is on and the
  /// sender is a human member (spec 2026-11-13-group-topics row 20). Bots
  /// still need a mention or a reply.
  bool get addressedByGroupSetting => _addressedBySetting;
  var _addressedBySetting = false;

  /// Delivered through [CallTypeBot.onContext]: something the group said
  /// that does not start a turn. Never reply to it or react on it.
  bool get isContext => _isContext;
  var _isContext = false;

  /// The group's topic as set by its admins (spec 2026-11-13-group-topics
  /// T2), or null when there is none (1:1, never set, cleared). Text from
  /// the admins: a brief, but never a reason to bypass the bot's own rules.
  String? get groupTopic => _groupTopic;
  String? _groupTopic;

  /// Version of the stored topic (also of a cleared one), or null when the
  /// bot has none for this group. Changes whenever the admins change it.
  int? get groupTopicVersion => _groupTopicVersion;
  int? _groupTopicVersion;

  /// The sender's handle and display name from the group's member list
  /// (null in 1:1 or when unknown), e.g. to label context lines.
  String? get senderHandle => _senderHandle;
  String? _senderHandle;
  String? get senderDisplayName => _senderDisplayName;
  String? _senderDisplayName;

  /// The group this message was posted in; null for a 1:1 message.
  final String? groupId;

  /// Whether the sender is a bot device, from the group's member list.
  /// Null when unknown: 1:1 messages, or the member list could not be read.
  bool? get senderIsBot => _senderIsBot;
  bool? _senderIsBot;

  /// Sends [text] (with optional buttons) back into the conversation this
  /// message came from. In a group the reply quotes this message, so readers
  /// see what the bot answers; a 1:1 chat has no ambiguity and no quote.
  ///
  /// [progress]: a status message of the turn ("Working on it...", with a
  /// Stop button): it is no side effect of the run (section 3.6), so a
  /// restart stays possible and a stop does not warn about it.
  Future<BotSentMessage> reply(
    String text, {
    List<MessageButton> actions = const [],
    bool progress = false,
  }) async {
    _checkRun();
    Future<BotSentMessage> send([String? messageId]) => _bot._sendText(
      conversationId,
      text,
      groupId: isGroup ? conversationId : null,
      groupName: _groupName,
      actions: actions,
      replyTo: isGroup
          ? BotReplyRef(
              id: _visibleId,
              senderId: senderId,
              preview: _preview(this.text),
            )
          : null,
      threadRoot: thread?.rootId,
      messageId: messageId,
      interim: progress,
    );
    // A progress message keeps a random id: when and whether one is posted
    // depends on timing, so it must not share the numbering of the answers.
    final sent = progress
        ? await _guarded('reply', send, progress: true)
        : await _numbered('reply', (id) => _guarded('reply', () => send(id)));
    _replied = true;
    return sent;
  }

  /// Next answer number of this turn, per kind (see [_numbered]).
  final _answerNumbers = <String, int>{};

  /// Runs [send] with the stable message id of this turn's next answer of
  /// [kind] ([CallTypeBot._replyMessageId]).
  ///
  /// WHY a failed attempt gives its number back: whatever is sent next in
  /// its place (the bridge's retry of the same answer, or this turn run
  /// again after a crash) must carry the SAME id. If the failed attempt
  /// did reach the relay after all, receivers drop the second copy instead
  /// of showing two answers. The number is only reused while no later
  /// answer took the next one (concurrent sends keep their own).
  Future<T> _numbered<T>(
    String kind,
    Future<T> Function(String messageId) send,
  ) async {
    final number = _answerNumbers[kind] ?? 0;
    _answerNumbers[kind] = number + 1;
    try {
      return await send(_bot._replyMessageId(id, kind, number));
    } catch (_) {
      if (_answerNumbers[kind] == number + 1) _answerNumbers[kind] = number;
      rethrow;
    }
  }

  /// Runs an answer of this turn under the run's durable mutation guard.
  ///
  /// WHY not "send, then mark": for a turn that came from the durable queue
  /// a crash between the send and the side-effect mark reaching the disk
  /// would let recovery run the turn again and answer twice. The guard
  /// writes an in-flight marker first, so a restart reports an uncertain
  /// side effect instead of replaying. A progress message is no side effect
  /// (section 3.6) and stays outside.
  Future<T> _guarded<T>(
    String method,
    Future<T> Function() send, {
    bool progress = false,
  }) {
    final run = _runHandle;
    return progress || run == null ? send() : run.mutating(method, send);
  }

  /// Asks the person (or the group) of this conversation to fill in [form];
  /// see [CallTypeBot.sendForm] for the rules. Not a reply: it neither
  /// quotes nor counts as this turn's answer.
  Future<BotSentForm> sendForm(FormRequest form, {String language = 'en'}) {
    _checkRun();
    return _guarded(
      'form',
      () => _bot._sendFormTo(
        conversationId,
        isGroup ? conversationId : null,
        _groupName,
        form,
        language,
        threadRoot: thread?.rootId,
      ),
    );
  }

  /// A [reply] or [replyFile] of this turn went out (see [AckReactions]).
  bool get replied => _replied;
  var _replied = false;

  /// The receipt reaction was sent (or tried), see [accept].
  bool get accepted => _receipt != null;
  Future<void>? _receipt;

  /// The emoji the turn ends with, instead of the [AckReactions] default
  /// (a model's `[react:EMOJI]`); '' removes the bot's reaction. Applied by
  /// the runtime after the handler returns, also without [AckReactions].
  /// An invalid value is logged and ignored. A failed turn still ends ❌.
  String? finalReaction;

  /// The turn failed although the handler returned normally (it posted its
  /// own error text): the final reaction is [AckReactions.failed].
  void markFailed() => _failed = true;
  var _failed = false;

  /// Puts the [AckReactions.received] reaction on this message (once). The
  /// runtime calls it before the handler, or the handler does with
  /// [AckReactions.manual]. No-op without acknowledgement reactions. Never
  /// throws: a failed send is logged and the turn goes on.
  Future<void> accept() {
    final config = _bot._ackReactions;
    if (config == null) return Future.value();
    return _receipt ??= Future.sync(() => react(config.received)).catchError((
      Object e,
    ) {
      _bot._log('Receipt reaction on message $id failed: $e');
    });
  }

  /// Puts [emoji] on this message, in the conversation it came from (see
  /// [CallTypeBot.sendReaction]; no handle lookup needed).
  Future<void> react(String emoji) => _bot._sendReactionBody(
    conversationId,
    _bot._reactionBody(_visibleId, emoji),
    groupId: isGroup ? conversationId : null,
    groupName: _groupName,
  );

  /// Removes the bot's reaction from this message.
  Future<void> removeReaction() => react('');

  /// Sends the file at [path] back into this conversation, quoting this
  /// message in a group like [reply]. Options as in [CallTypeBot.sendFile].
  Future<BotSentMessage> replyFile(
    String path, {
    MediaKind? kind,
    String? caption,
    String? name,
    String? mime,
    int? durationMs,
    Uint8List? waveform,
    Uint8List? thumbnail,
    bool inlineSmallImages = true,
  }) async {
    _checkRun();
    final sent = await _numbered(
      'file',
      (messageId) => _guarded(
        'replyFile',
        () => _bot._sendFile(
          conversationId,
          path,
          messageId: messageId,
          kind: kind,
          caption: caption,
          name: name,
          mime: mime,
          durationMs: durationMs,
          waveform: waveform,
          thumbnail: thumbnail,
          inlineSmallImages: inlineSmallImages,
          groupId: isGroup ? conversationId : null,
          groupName: _groupName,
          replyTo: isGroup
              ? BotReplyRef(id: id, senderId: senderId, preview: _preview(text))
              : null,
          threadRoot: thread?.rootId,
        ),
      ),
    );
    _replied = true;
    return sent;
  }
}

/// Characters of a sent message the bot remembers for [BotReaction.targetText].
const reactionTargetChars = 200;

/// How many sent messages the bot remembers for reactions (oldest go first).
const rememberedSentMessages = 500;

/// One emoji reaction (`type: reaction`, spec
/// docs/superpowers/specs/2026-11-07-message-reactions.md): [senderId] put
/// [emoji] on the message [targetId], or removed their reaction ([removed]).
class BotReaction {
  const BotReaction({
    required this.id,
    required this.targetId,
    required this.emoji,
    required this.senderId,
    required this.conversationId,
    required this.isGroup,
    this.groupId,
    this.targetIsOwn = false,
    this.targetText,
  });

  /// Id of the reaction message itself (the idempotence key).
  final String id;

  /// The reacted-to message.
  final String targetId;

  /// One emoji grapheme; '' when the reaction was removed.
  final String emoji;
  bool get removed => emoji.isEmpty;

  /// The reactor's IDENTITY (authenticated, like [BotMessage.senderId]).
  final String senderId;

  /// Peer identity id (1:1) or group id, like [BotMessage.conversationId].
  final String conversationId;
  final bool isGroup;
  final String? groupId;

  /// The target is a message this bot sent (one it still remembers).
  final bool targetIsOwn;

  /// The first [reactionTargetChars] characters of that message, when
  /// [targetIsOwn]; null otherwise.
  final String? targetText;

  @override
  String toString() =>
      'BotReaction(${removed ? 'removed' : emoji} on $targetId by $senderId)';
}

/// A message this bot sent; it can still be edited.
class BotSentMessage {
  BotSentMessage._(
    this._bot, {
    required this.id,
    required this.conversationId,
    required this.groupId,
    required String? groupName,
    String? threadRoot,
    BotReplyRef? replyTo,
  }) : _groupName = groupName,
       _threadRoot = threadRoot,
       _replyTo = replyTo;

  /// What the message quotes; a stand-in for it ([sendInstead]) quotes the
  /// same.
  final BotReplyRef? _replyTo;

  final CallTypeBot _bot;
  final String? _groupName;

  /// Root of the thread the message was sent in. WHY kept: an edit is a
  /// message of its own on the wire, and without the root a receiver that
  /// takes the final edit as the answer would place it (and its own reply)
  /// in the main timeline.
  final String? _threadRoot;

  final String id;

  /// Peer identity id (1:1) or group id, like [BotMessage.conversationId].
  final String conversationId;
  final String? groupId;

  /// Replaces the text (`type: edit`). [actions]: null keeps the buttons,
  /// an empty list removes them, a list replaces them.
  ///
  /// Every edit is a full message to every recipient device and an old app
  /// keeps an unknown type queued until the server TTL, so callers should
  /// throttle edits (the Hermes bridge does).
  ///
  /// [interim]: the text is a status of work in progress and more edits
  /// follow ("Working on it... (step 3)", a partly streamed answer). Other
  /// bots never take an interim text as addressed to them; they act on the
  /// first edit WITHOUT the flag, which is the answer. Leave it false for
  /// the last edit of a turn.
  Future<void> edit(
    String text, {
    List<MessageButton>? actions,
    bool interim = false,
  }) => _bot._sendEdit(this, text, actions: actions, interim: interim);

  /// Sends [text] as a NEW message that stands in for the final [edit] of
  /// this one, for a caller whose final edit failed and who must get the
  /// answer out anyway.
  ///
  /// WHY not a plain reply: a failed send is ambiguous. The relay may have
  /// delivered the edit and only its acknowledgement was lost. Another bot
  /// would then get the same instruction twice, as the edit and as the new
  /// message, and run it twice. The stand-in names this message
  /// (`answerOf`), so a receiving bot starts ONE turn for both. Its id is
  /// derived from this message's id: a repeated call is a redelivery.
  /// People may see the answer twice in that case; that is the price of
  /// not losing it.
  Future<BotSentMessage> sendInstead(String text) => _bot._sendText(
    conversationId,
    text,
    groupId: groupId,
    groupName: _groupName,
    replyTo: _replyTo,
    threadRoot: _threadRoot,
    messageId: _bot._replyMessageId(id, 'instead', 0),
    answerOf: id,
  );
}

/// A headless CallType device that answers messages through a handler.
///
/// It does what the Flutter app does (register, connect, decrypt, ack, send)
/// with the same `calltype_core` protocol code, so the server cannot tell a
/// bot from a person apart from the self-declared `isBot` flag.
class CallTypeBot {
  CallTypeBot._(
    this._db,
    this._api,
    this._sessions,
    this._signalR,
    this._directory,
    this._fanout,
    this.deviceId,
    this.handle,
    this.displayName,
    this._log,
    this._sendRetryDelay,
    this._groupCacheTtl,
    this._keys,
    this._preKeyCheckInterval,
    this._store,
    this._budget,
    this._threadKeys,
    int canvasContextChars,
  ) {
    _spaces = BotSpaces(
      api: DioSpaceApi(_api),
      db: _db,
      store: _store,
      selfDeviceId: deviceId,
      keys: _keys,
      devicesOf: _directory.devicesOf,
      sender: BotSpaceControlSender(
        encrypt: (device, payload) => _inCrypto(
          () => _db.transaction(() => _fanout.encryptTo([device], payload)),
        ),
        deliver: (device, envelope, id) =>
            _signalR.sendMessage(device, envelope, messageId: id, silent: true),
        deliverKey: (identity, device, envelope, id) =>
            _signalR.sendIdentityDeviceMessage(
              identity,
              device,
              envelope,
              messageId: id,
            ),
      ),
      log: _log,
      canvasContextChars: canvasContextChars,
    );
    delegation = BotDelegation(
      store: _store,
      botId: deviceId,
      server: _RuntimeDelegationServer(this),
      identities: DriftProtocolStore(_db),
      log: _log,
    );
    delegation.isolation = () => isolationStatus;
    delegation.onRelayChanged = (state) =>
        unawaited(_sendDelegationState(state, requester: null));
  }

  final AppDatabase _db;
  final ApiClient _api;
  final SessionManager _sessions;
  final SignalRClient _signalR;

  /// Multi-device: who owns which device (a user's companion belongs to the
  /// user's conversation) and the per-device envelopes of a reply.
  final DeviceDirectory _directory;
  final FanoutSender _fanout;
  final void Function(String) _log;
  final Duration _sendRetryDelay;
  final Duration _groupCacheTtl;
  final KeyManager _keys;

  /// How often [replenishPreKeys] runs after [onMessage]; zero = never.
  final Duration _preKeyCheckInterval;
  Timer? _preKeyTimer;

  /// The encrypted store (identity, device secret, space keys, canvases).
  final EncryptedFileStore _store;

  /// Provider concurrency across every conversation key (arch-threads.md
  /// section 7): `BOT_MAX_PARALLEL_RUNS`, `BOT_MAX_PARALLEL_RUNS_PER_GROUP`.
  final RunBudget _budget;

  /// Thread keys that may carry state, per group
  /// (`BOT_MAX_THREAD_KEYS_PER_GROUP`, least recently used dropped).
  final ThreadKeyBook _threadKeys;

  /// Spaces, space keys, canvases (calltype_core SpaceService and
  /// CanvasReader on the encrypted store).
  late final BotSpaces _spaces;

  /// Owner-signed delegation (arch-delegation.md): modes, the decision
  /// policy the bridges ask, root enrollment and the relay projection.
  late final BotDelegation delegation;

  /// Capabilities published at every connect (A20, complete list). A bridge
  /// that supports more (run state, delegation) adds to it BEFORE
  /// [onMessage].
  final capabilities = <String>{
    ...botRuntimeCapabilities,
    capabilityDelegation,
  };

  final _keyDroppedHandlers = <void Function(String conversationKey)>[];

  /// Called with a thread's conversation key when the least recently used
  /// bound drops it: a bridge deletes the history or session it keeps under
  /// that key, so the next message of the thread starts fresh.
  void onConversationKeyDropped(void Function(String conversationKey) f) =>
      _keyDroppedHandlers.add(f);

  /// Thread roots of [groupId] that currently have a state key, least
  /// recently used first.
  Future<List<String>> threadKeys(String groupId) async {
    await _loadThreadKeys(groupId);
    return _threadKeys.roots(groupId);
  }

  /// Turns running now and turns waiting for a run slot.
  ({int running, int waiting}) get runLoad =>
      (running: _budget.running, waiting: _budget.waiting);

  /// Conversation keys with a handler queue right now (diagnostics, tests).
  Set<String> get activeConversationKeys => _conversations.keys.toSet();

  /// The canvas of [scopeId] (a space id or a channel id) as a turn would
  /// get it, or null (no canvas, not a scope the bot knows, unverified).
  Future<BotCanvas?> canvas(String scopeId) async {
    final scope = scopeId.toLowerCase();
    final space = await _spaces.service.localSpace(scope);
    if (space != null) return _spaces.canvas(scope, scope);
    final spaceId = await _spaces.spaceOf(scope);
    return spaceId == null ? null : _spaces.canvas(spaceId, scope);
  }

  /// Waits until queued space work (key messages, refreshes) is done.
  /// Mostly for tests and orderly shutdown.
  Future<void> get spacesIdle => _spaces.idle;

  final String deviceId;

  /// Human-readable `CT-XXXX-XXXX` handle users type to add the bot.
  final String handle;
  final String displayName;

  /// What the app's "add contact" accepts (QR content / pasted invite).
  String get inviteLink => 'ct://$deviceId/$handle';

  /// The isolation decision of this start (spec 2026-12-09-spaces
  /// arch-key-isolation 2.0), set by the bridge right after [start]. Every
  /// bridge sets it (`not_applicable` where no model process runs on the
  /// host), so the owner's view never has to guess.
  IsolationDecision? isolation;

  /// The owner-visible status object for `bot-delegation-state`
  /// (arch-delegation 3.2, AC-D13); null before the bridge set [isolation].
  BotIsolationStatus? get isolationStatus => isolation?.toStatus();

  BotMessageHandler? _handler;
  BotMessageHandler? _actionHandler;

  final _spaceChanges = StreamController<Map<String, dynamic>>.broadcast();

  /// Every `SpaceChanged` hub event (a hint: refetch, never trust it), for
  /// the agent daemon's events and its run-token re-checks
  /// (arch-agent-api.md 2.3). Emits only after [onMessage] connected.
  Stream<Map<String, dynamic>> get spaceChanges => _spaceChanges.stream;

  final _groupChanges = StreamController<String>.broadcast();

  /// The group id of every `GroupChanged` hub hint, so the agent daemon
  /// drops its cached rosters and re-checks run tokens at once instead of
  /// after its cache lifetime. Emits only after [onMessage] connected.
  Stream<String> get groupChanges => _groupChanges.stream;
  BotReactionHandler? _reactionHandler;
  bool _receiveFiles = false;

  /// Acknowledgement reactions, see [onMessage]; null = off.
  AckReactions? _ackReactions;

  /// Steering, queue, stop and run state (arch-steering-model.md); the
  /// disabled coordinator until [onMessage] enables it.
  late RunCoordinator _runs = RunCoordinator(
    host: _runHost,
    policy: const BusyPolicy(enabled: false),
  );
  late final _runHost = _RuntimeRunHost(this);

  /// `<store>.queue` (section 5), opened by [start].
  RunQueueFile? _runQueueFile;

  /// Secret of [_replyMessageId], derived from the store key (stable
  /// across restarts of this bot, unknown to anybody else).
  List<int> _replyIdKey = const [];

  /// The message id of answer number [index] of kind [kind] to the turn
  /// [turnId]: always the same for the same turn.
  ///
  /// WHY not random: a reply whose send ended uncertain (the relay may
  /// have stored it) can be sent again, by a retry in the same turn or by
  /// a turn that runs again after a crash. With the same id the relay and
  /// every receiver treat the second copy as a redelivery and drop it
  /// (clients and bots dedupe by message id before decrypting), so the
  /// conversation never shows the answer twice.
  /// WHY keyed: the relay sees message ids. A plain hash of the turn id
  /// would let it link a bot's answer to the message it answers; the HMAC
  /// under a key only this bot holds looks random to everybody else. The
  /// bot's own id is in it so two bots answering one message never clash.
  String _replyMessageId(String turnId, String kind, int index) {
    final b = Hmac(sha256, _replyIdKey)
        .convert(
          utf8.encode(
            '${deviceId.toLowerCase()}|${turnId.toLowerCase()}|$kind|$index',
          ),
        )
        .bytes
        .sublist(0, 16);
    // UUID shape (the hub takes a Guid): version 8 = custom, RFC 9562.
    b[6] = (b[6] & 0x0f) | 0x80;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }

  /// What [setRunOptions] published last (model checks of section 3.5).
  BotRunOptions? _runOptions;

  /// Admissions per conversation key, in arrival order, OUTSIDE the crypto
  /// queue (a busy decision sends reactions, which need that queue).
  final _admissions = <String, Future<void>>{};

  /// `/stop`, queries and admissions in flight, so [close] can wait.
  final _runOps = <Future<void>>{};

  /// The run coordinator (tests, diagnostics).
  RunCoordinator get runs => _runs;

  /// Ids of messages this bot sent WITH buttons (lower-case). Mirrored in
  /// `backupState` as `sent-actions:<id>` so a press after a restart is still
  /// recognised as a press on our own message.
  // ponytail: never pruned; one tiny row per button message. Add a TTL if a
  // bot ever sends buttons at volume.
  final _sentWithActions = <String>{};

  /// Forms this bot sent, by request message id (lower-case), loaded lazily
  /// from the `form:<id>` rows of `backupState` (the request and who
  /// answered when; never an answer, spec 2026-12-08-bot-forms section 5).
  final _forms = <String, _FormEntry>{};
  BotFormResponseHandler? _formHandler;

  /// Button presses being handled outside the conversation queues, so
  /// [close] can wait for them.
  final _pendingActions = <Future<void>>{};
  bool Function(String senderId)? _allowSender;
  BugReportIntake? _reportIntake;

  /// Makes this bot a SUPPORT bot: a 1:1 message of a sender the bot
  /// otherwise refuses is decrypted, and when it is a Jay bug report file
  /// (the app's "Report a bug"), the file is stored by [intake]. Such a
  /// sender still never reaches the handler, gets no answer and no
  /// reaction; anything else it sends is dropped as before. Call before
  /// [onMessage] (which connects). Null turns it off.
  ///
  /// The server must deliver strangers' 1:1 messages for this: inbound
  /// policy `open` (see `publishInboundPolicy`).
  void onBugReports(BugReportIntake? intake) => _reportIntake = intake;
  GroupSenderCheck? _allowGroupSender;
  DirectSenderCheck? _allowDirectSender;
  GroupServesCheck? _servesGroup;
  BotContextHandler? _contextHandler;

  /// Stored group topics by group id (lower-case); mirrors the
  /// `group-topic:<id>` rows of `backupState`, loaded lazily.
  final _topics = <String, BotGroupTopic?>{};
  StreamSubscription<Map<String, dynamic>>? _subscription;
  final _hintSubscriptions = <StreamSubscription<Map<String, dynamic>>>[];

  /// group id (lower-case) -> member list + settings, with its fetch time.
  /// WHY a cache: the bridge checks the group on every bot message; one REST
  /// round trip per message would be wasteful and slow. It is dropped on the
  /// server's hints (see [invalidateGroups]) and after [_groupCacheTtl] as a
  /// safety net for a missed hint.
  final _groups = <String, ({DateTime at, Future<GroupInfo> info})>{};

  /// Last group name seen in an incoming payload, so a message the bot starts
  /// itself ([send]) shows the same name in the app as a reply would.
  final _groupNames = <String, String>{};

  /// ONE queue for everything that touches ratchet state. Double Ratchet
  /// state is read-modify-write in the DB; two interleaved decrypt/encrypt
  /// calls for the same peer would corrupt the chain keys. Same rule as the
  /// app's MessageProcessingQueue.
  Future<void> _crypto = Future.value();

  /// One handler queue PER conversation: replies inside a conversation stay
  /// in order, while a slow LLM answer in one chat does not block another.
  final _conversations = <String, Future<void>>{};

  /// Message ids whose decrypt failure was already logged — the server
  /// re-delivers un-acked messages every 15 s and would flood the log.
  final _reportedFailures = <String>{};

  /// Opens the encrypted store + database and registers the device on first
  /// start. Does NOT connect yet — see [onMessage].
  ///
  /// [storeKeyBase64] defaults to env `BOT_STORE_KEY`. [transportFactory] is
  /// a test seam; production uses [WebSocketHubTransport], which reconnects
  /// when the server stays silent for [hubServerTimeout].
  static Future<CallTypeBot> start({
    required String apiBaseUrl,
    required String storePath,
    String displayName = 'Bot',
    String? storeKeyBase64,
    HubTransportFactory? transportFactory,
    void Function(String line)? log,
    Duration sendRetryDelay = const Duration(seconds: 5),
    Duration groupCacheTtl = const Duration(minutes: 5),
    Duration hubServerTimeout = const Duration(seconds: 60),
    Duration preKeyCheckInterval = const Duration(minutes: 30),
    int? maxParallelRuns,
    int? maxParallelRunsPerGroup,
    int? maxThreadKeysPerGroup,
    int? canvasContextChars,
  }) async {
    log ??= (line) => stdout.writeln(line);
    // Bounds of arch-threads.md section 7 and the canvas context limit of
    // arch-canvas-search-ask.md 1.3: arguments win, then the environment.
    final budget = RunBudget(
      maxRuns:
          maxParallelRuns ??
          positiveSetting('BOT_MAX_PARALLEL_RUNS', defaultMaxParallelRuns),
      maxRunsPerGroup:
          maxParallelRunsPerGroup ??
          positiveSetting(
            'BOT_MAX_PARALLEL_RUNS_PER_GROUP',
            defaultMaxParallelRunsPerGroup,
          ),
    );
    final threadKeys = ThreadKeyBook(
      maxPerGroup:
          maxThreadKeysPerGroup ??
          positiveSetting(
            'BOT_MAX_THREAD_KEYS_PER_GROUP',
            defaultMaxThreadKeysPerGroup,
          ),
    );
    final contextChars =
        canvasContextChars ??
        positiveSetting('CANVAS_CONTEXT_CHARS', defaultCanvasContextChars);
    // BOT_STORE_KEY_FILE wins over BOT_STORE_KEY (spec arch-key-isolation
    // K2), so every bridge reads the key from its state/ file.
    final key = EncryptedFileStore.parseKey(
      storeKeyBase64 ??
          SecretSettings(Platform.environment).read('BOT_STORE_KEY'),
    );
    final store = await EncryptedFileStore.open(storePath, key);
    // Sessions + seen-message ids. Plaintext SQLite, exactly like the app's
    // DB today (documented limitation, see README) — the host is trusted.
    final db = AppDatabase(NativeDatabase(File('$storePath.sqlite')));
    final keys = KeyManager(secureStorage: store);
    // Bounded HTTP: messages are processed one after another, so a request
    // stuck on a half-dead connection would stall every later message (the
    // bot looks deaf). A timed-out request fails like any network error and
    // the message stays queued on the server for the next attempt.
    Dio http() => Dio(
      BaseOptions(
        baseUrl: apiBaseUrl,
        connectTimeout: const Duration(seconds: 20),
        sendTimeout: const Duration(minutes: 2),
        receiveTimeout: const Duration(seconds: 90),
      ),
    );
    final auth = AuthService(
      secureStorage: store,
      baseUrl: apiBaseUrl,
      dio: http(),
    );
    final apiHttp = http();
    final api = ApiClient(baseUrl: apiBaseUrl, authService: auth, dio: apiHttp);
    // After ApiClient installed its interceptors (see MutationBoundary).
    // The space API shares this client, so its requests are covered too.
    MutationBoundary.attach(apiHttp);

    var deviceId = await store.getDeviceId();
    var handle = await store.read('ct_user_handle');
    if (deviceId == null || handle == null) {
      final bundle = await keys.getSignedIdentityBundle();
      final result = await api.registerDevice(
        identityKey: bundle['identityKey']!,
        signedPreKey: bundle['signedPreKey']!,
        signingKey: bundle['signingKey'],
        signature: bundle['signature'],
        oneTimePreKeys: [
          for (final preKey in await keys.getOrCreateOneTimePreKeys())
            {'keyId': preKey['keyId'], 'publicKey': preKey['publicKey']},
        ],
        isBot: true,
      );
      deviceId = result['deviceId'] as String;
      handle = result['userHandle'] as String;
      // The secret is returned exactly once; losing it = a new identity.
      await store.setDeviceSecret(result['deviceSecret'] as String);
      await store.write('ct_user_handle', handle);
      // Written last: its presence marks registration as complete.
      await store.setDeviceId(deviceId);
      log('Registered new bot "$displayName": handle $handle');
      log(
        'Add it in Jay by handle, or paste this invite: ct://$deviceId/$handle',
      );
    }

    final sessions = SessionManager(
      store: DriftProtocolStore(db),
      keyManager: keys,
    );
    final directory = DeviceDirectory(
      database: db,
      apiClient: api,
      selfDeviceId: deviceId,
      selfSigningKey: () async =>
          (await keys.getSignedIdentityBundle())['signingKey']!,
      selfIdentityKey: keys.getPublicIdentityKey,
    );
    await directory.load();
    final bot = CallTypeBot._(
      db,
      api,
      sessions,
      SignalRClient(
        baseUrl: apiBaseUrl,
        deviceId: deviceId,
        authService: auth,
        transportFactory:
            transportFactory ??
            (url, token) => WebSocketHubTransport(
              url,
              token,
              serverTimeout: hubServerTimeout,
              log: log,
            ),
      ),
      directory,
      FanoutSender(
        directory: directory,
        sessions: sessions,
        apiClient: api,
        // A listed companion of the user vanished from the server: the bot
        // has no one to ask, so the log is the only place to surface it.
        onMissingDevice: (id) =>
            log!('Skipped listed device $id: its key bundle is gone'),
      ),
      deviceId,
      handle,
      displayName,
      log,
      sendRetryDelay,
      groupCacheTtl,
      keys,
      preKeyCheckInterval,
      store,
      budget,
      threadKeys,
      contextChars,
    );
    await bot.delegation.load();
    // The durable run queue (arch-steering-model.md section 5): its own
    // encrypted file, key derived from the store key like the secrets file,
    // never the plaintext SQLite.
    final queueKey = Uint8List.fromList(
      Hmac(sha256, key).convert(utf8.encode('jay-bot-run-queue-v1')).bytes,
    );
    bot._runQueueFile = RunQueueFile(
      await EncryptedFileStore.open('$storePath.queue', queueKey),
    );
    bot._replyIdKey = Hmac(
      sha256,
      key,
    ).convert(utf8.encode('jay-bot-reply-id-v1')).bytes;
    return bot;
  }

  /// Resolves a `CT-XXXX-XXXX` handle to a device id (null if unknown).
  /// Incoming messages only carry device ids, so allowlists written as
  /// handles are resolved through this.
  Future<String?> deviceIdForHandle(String handle) async {
    try {
      return (await _api.findDeviceByHandle(handle))['deviceId'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Sets the handler and connects.
  ///
  /// WHY connecting happens here and not in [start]: on connect the server
  /// immediately pushes everything queued while the bot was offline. Those
  /// messages must meet a handler (and the allowlist), not an empty runtime.
  ///
  /// [allowSender] is checked BEFORE decryption. A rejected sender's message
  /// is acknowledged and dropped without parsing a byte of it, without a
  /// typing indicator and without the handler — the bot stays silent.
  ///
  /// [allowGroupSender] is consulted only when [allowSender] refused and the
  /// server routes the message to a group. It may do a (cached) group lookup,
  /// so a bot can admit other bots of groups it is in without knowing them in
  /// advance; the final decision still belongs to the handler, which sees the
  /// authenticated group id.
  ///
  /// Encrypted media messages (voice, images, files; spec
  /// 2026-11-07-encrypted-media) always reach [handler] with
  /// [BotMessage.attachment] set; they are `text` on the wire, so older
  /// runtimes already delivered their fallback text. Old inline `type: file`
  /// messages reach it only with [receiveFiles] (older runtimes acked and
  /// ignored them, and a text-only bot would get an empty text).
  ///
  /// [ackReactions] (spec 2026-11-11-bot-ack-reactions): react 👀 on every
  /// accepted message before its turn and replace it with the turn's final
  /// emoji (✅ replied, 👍 nothing sent, ❌ failed). Null = off. Dropped
  /// messages (refused senders, unaddressed group messages, control
  /// messages, reactions) never get one.
  ///
  /// [servesGroup] (spec 2026-11-13-group-topics row 21): the bridge's rule
  /// for "this is a group I work for" (e.g. an owner is a member). When it
  /// says yes, a group message from a sender [allowSender] and
  /// [allowGroupSender] refused is still DECRYPTED, but it can only update
  /// the group topic or reach [onContext]; it never starts a turn. Without
  /// it refused senders stay dropped blind, as before.
  ///
  /// [allowDirectSender] (spec 2026-11-27-bot-public-dm P3) is consulted
  /// only when [allowSender] refused and the message has NO group claim, so
  /// a bot can open its 1:1 chats to everybody without also admitting
  /// strangers' group messages. The inner payload must agree that there is
  /// no group, so the server cannot route a group message through it.
  Future<void> onMessage(
    BotMessageHandler handler, {
    bool Function(String senderId)? allowSender,
    GroupSenderCheck? allowGroupSender,
    DirectSenderCheck? allowDirectSender,
    GroupServesCheck? servesGroup,
    bool receiveFiles = false,
    AckReactions? ackReactions,
    BusyPolicy busy = const BusyPolicy(enabled: false),
    RunTimings runTimings = const RunTimings(),
  }) async {
    _handler = handler;
    if (busy.enabled && !_runs.policy.enabled) {
      _runs = RunCoordinator(
        host: _runHost,
        policy: busy,
        file: _runQueueFile,
        killTimeout: runTimings.killTimeout,
        detachAfter: runTimings.detachAfter,
        coalesce: runTimings.coalesce,
      );
      capabilities.add(capabilityRuns);
    }
    _ackReactions = ackReactions;
    _receiveFiles = receiveFiles;
    _allowSender = allowSender;
    _allowGroupSender = allowGroupSender;
    _allowDirectSender = allowDirectSender;
    _servesGroup = servesGroup;
    if (_subscription == null) {
      _subscription = _signalR.onMessage.listen(_enqueue);
      _hintSubscriptions.addAll([
        _signalR.onGroupChanged.listen(
          (hint) => invalidateGroups(hint['groupId'] as String?),
        ),
        // A changed device list can change who an identity is; cheap to
        // re-read, and wrong membership data would be worse.
        _signalR.onDeviceListChanged.listen((_) => invalidateGroups()),
        // Spaces (arch-spaces-channels.md 3.3): refetch, never trust the
        // event. A `members` change also changes who is a group admin.
        _signalR.onSpaceChanged.listen((event) {
          if (!_spaceChanges.isClosed) _spaceChanges.add(event);
          if (event['reason'] == 'members') invalidateGroups();
          delegation.invalidateSpaces();
          unawaited(_spaces.onSpaceChanged(event));
          if (event['reason'] == 'members') _reevaluateRuns();
        }),
        _signalR.onGroupChanged.listen((hint) {
          final id = hint['groupId'];
          if (id is String && !_groupChanges.isClosed) _groupChanges.add(id);
          _reevaluateRuns();
        }),
      ]);
      // A new delegation list re-evaluates the running runs (3.6).
      delegation.changes.listen((_) => _reevaluateRuns());
    }
    // Queued messages of the previous process, each under its own sender
    // (3.6 "Bridge restart"): restored before connecting, so they stay
    // ahead of anything the server delivers now, but held behind the
    // startup gate. Nothing of them is dispatched or announced yet.
    if (_runs.policy.enabled) await _runs.restore();
    // No timeout on purpose: recovered work simply waits for the hub. A
    // failed connect throws here and the queue stays on disk untouched.
    await _signalR.connect();
    // Only now, connected: recovered turns are dispatched and the notices
    // of the restart (a turn failed by it, a queued `ask:` that cannot be
    // replayed) are sent. Before the connection a fast recovered turn used
    // up its reply attempts and dropped its durable entry unanswered, and
    // the notices were lost the same way.
    if (_runs.policy.enabled) {
      _trackRunOp(_runs.resume().then((_) => _runs.announceLost()));
    }
    // The complete list at every start, so a downgraded runtime withdraws
    // what it lost; then catch up on spaces changed while offline. Both on
    // the space chain, never blocking the first messages.
    unawaited(_spaces.publishCapabilities(deviceId, capabilities));
    unawaited(_spaces.refreshAll());
    if (_preKeyCheckInterval > Duration.zero && _preKeyTimer == null) {
      unawaited(replenishPreKeys());
      _preKeyTimer = Timer.periodic(
        _preKeyCheckInterval,
        (_) => unawaited(replenishPreKeys()),
      );
    }
  }

  /// Publishes who may message this bot through the server (spec
  /// 2026-11-09-bot-access A1/A3): [owners] (handles) only, or everybody
  /// when [ownersOnly] is false. Throws on a server error; an old server
  /// without the endpoint answers 404 (see [isNotFound]).
  Future<List<String>> setInboundPolicy({
    required bool ownersOnly,
    Iterable<String> owners = const [],
  }) => _api.setBotPolicy(
    deviceId,
    mode: ownersOnly ? 'owners' : 'open',
    owners: ownersOnly ? owners.toList() : const [],
  );

  /// True when [error] is an HTTP 404 (an endpoint an old server lacks).
  static bool isNotFound(Object error) =>
      error is DioException && error.response?.statusCode == 404;

  /// Below this many one-time pre-keys on the server, [replenishPreKeys]
  /// tops the pool up to [preKeyTarget].
  static const preKeyThreshold = 20;
  static const preKeyTarget = 100;
  var _preKeysUnsupported = false;

  /// Tops up this bot's one-time pre-keys on the server (spec
  /// 2026-11-09-bot-access A6). Returns how many were uploaded (0 = pool
  /// still full enough), or null when the check failed (logged).
  ///
  /// WHY a bot needs this: every new peer device consumes one key, and the
  /// registration batch of 100 is never refilled otherwise. Without keys
  /// sessions still work (signed pre-key only) but lose the extra forward
  /// secrecy of the first message.
  Future<int?> replenishPreKeys() async {
    if (_preKeysUnsupported) return null;
    try {
      final count = await _api.getOneTimePreKeyCount(deviceId);
      if (count >= preKeyThreshold) return 0;
      // In the crypto queue: the pre-key list is read-modify-write in the
      // store, and a decrypt consuming a key at the same time would lose
      // one of the two writes.
      final created = await _inCrypto(
        () => _keys.createOneTimePreKeys(preKeyTarget - count),
      );
      await _api.uploadOneTimePreKeys(deviceId, [
        for (final k in created)
          {'keyId': k['keyId'], 'publicKey': k['publicKey']},
      ]);
      _log('Uploaded ${created.length} one-time pre-keys (server had $count).');
      return created.length;
    } catch (e) {
      if (isNotFound(e)) {
        // Old server: nothing to replenish into; stop asking.
        _preKeysUnsupported = true;
        _preKeyTimer?.cancel();
        _log('Server has no one-time pre-key endpoint; not replenishing.');
      } else {
        _log('One-time pre-key check failed: $e');
      }
      return null;
    }
  }

  /// Handles button presses on this bot's own messages (see [BotMessage.action]).
  ///
  /// WHY separate from [onMessage]: a press runs OUTSIDE the per-conversation
  /// queue. The conversation's handler may be blocked waiting for exactly
  /// this press (an approval), so queueing the press behind it would
  /// deadlock. Without this handler presses go to the normal handler.
  void onAction(BotMessageHandler handler) => _actionHandler = handler;

  /// Handles every accepted answer to a form this bot sent
  /// ([sendForm]), also after a restart and also a changed answer of a
  /// questionnaire ([BotFormResponse.isUpdate]). Set it BEFORE [onMessage],
  /// which connects. Runs in the conversation's queue, so an answer never
  /// overtakes a turn in progress; the answer is acknowledged BEFORE the
  /// handler runs (at-most-once, like a message: a handler that acts on a
  /// secret must not run twice). A failing handler is logged WITHOUT values.
  ///
  /// Answers that are not accepted (unknown or expired form, wrong
  /// responder, invalid values, a second answer to a sensitive form) never
  /// get here and are only logged by field id.
  void onFormResponse(BotFormResponseHandler handler) => _formHandler = handler;

  /// Asks [to] (a handle or a group id, like [send]) to fill in [form]
  /// (spec 2026-12-08-bot-forms). The request travels as `type: text` with a
  /// readable fallback in [language] (`cs`, anything else English) plus the
  /// `form` object. Throws [ArgumentError] for a form a receiver would
  /// refuse and for a sensitive form (a `secret` / `otp` field) addressed to
  /// a group: everybody in the group would see who is asked for a secret.
  /// WHO may be asked is the caller's policy (the bridges allow only their
  /// owners for a sensitive form).
  Future<BotSentForm> sendForm({
    required String to,
    required FormRequest form,
    String language = 'en',
  }) async {
    final problem = form.senderProblem(DateTime.now());
    if (problem != null) throw ArgumentError('Invalid form: $problem');
    final target = await _resolveTarget(to);
    return _sendFormTo(
      target.conversationId,
      target.groupId,
      target.groupName,
      form,
      language,
    );
  }

  Future<BotSentForm> _sendFormTo(
    String conversationId,
    String? groupId,
    String? groupName,
    FormRequest form,
    String language, {
    String? threadRoot,
  }) async {
    final problem = form.senderProblem(DateTime.now());
    if (problem != null) throw ArgumentError('Invalid form: $problem');
    if (form.sensitive && groupId != null) {
      throw ArgumentError(
        'A form that asks for secrets can only go to a 1:1 chat.',
      );
    }
    final target = (
      conversationId: conversationId,
      groupId: groupId,
      groupName: groupName,
    );
    final messageId = _uuidV4();
    final entry = _FormEntry(
      form,
      target.conversationId,
      target.groupId,
      target.groupName,
    );
    // Stored BEFORE sending: a fast answer must find its request.
    _forms[messageId] = entry;
    await _storeForm(messageId, entry);
    try {
      await _send(
        target.conversationId,
        messageId,
        {
          'body': form.fallbackText(language: language),
          'type': 'text',
          formKey: form.toJson(),
          if (target.groupId != null && threadRoot != null)
            threadKey: ThreadRef(root: threadRoot).toJson(),
        },
        groupId: target.groupId,
        groupName: target.groupName,
      );
    } catch (_) {
      _forms.remove(messageId);
      await _db
          .delete(_db.backupState)
          .delete(BackupStateCompanion(key: Value('form:$messageId')));
      rethrow;
    }
    entry.timer = Timer(
      form.expiresAt.difference(DateTime.now().toUtc()),
      () => entry.expire(
        BotFormResponse.internal(
          formId: form.id,
          messageId: messageId,
          state: BotFormState.expired,
          answers: const {},
          senderId: target.conversationId,
          conversationId: target.conversationId,
          groupId: target.groupId,
          sensitive: form.sensitive,
          form: form,
        ),
      ),
    );
    return BotSentForm.internal(
      messageId: messageId,
      form: form,
      conversationId: target.conversationId,
      groupId: target.groupId,
      response: entry.completer.future,
    );
  }

  Future<void> _storeForm(String messageId, _FormEntry entry) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: 'form:$messageId',
          value: entry.toStored(),
        ),
      );

  Future<_FormEntry?> _loadForm(String messageId) async {
    final id = messageId.toLowerCase();
    final cached = _forms[id];
    if (cached != null) return cached;
    final row = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.equals('form:$id'))).getSingleOrNull();
    if (row == null) return null;
    final entry = _FormEntry.fromStored(row.value);
    if (entry != null) _forms[id] = entry;
    return entry;
  }

  /// A group form is open: senders the 1:1 allowlist refuses may still
  /// answer it, so their direct messages are decrypted (and dropped unless
  /// they are an answer). Memory only: after a restart nobody refused can
  /// answer an old group questionnaire.
  bool get _groupFormOpen {
    final now = DateTime.now().toUtc();
    return _forms.values.any(
      (f) => f.groupId != null && !f.form.isExpired(now),
    );
  }

  /// Handles emoji reactions (`type: reaction`). Set it BEFORE [onMessage],
  /// which connects. Without it reactions are acknowledged and ignored, as
  /// by older runtimes.
  ///
  /// 1:1: every valid reaction arrives. Group: only reactions to this bot's
  /// own messages (the bot is not addressed otherwise). A reaction runs in
  /// its conversation's queue (after a turn in progress), without a typing
  /// indicator, and is acknowledged after the handler; a failing handler is
  /// logged, never answered.
  ///
  /// While a handler is set the runtime remembers the first
  /// [reactionTargetChars] characters of the last [rememberedSentMessages]
  /// messages it sends (local store, `sent-text:` rows), so
  /// [BotReaction.targetText] can say what the reaction was about.
  void onReaction(BotReactionHandler handler) => _reactionHandler = handler;

  /// Handles group messages that do not start a turn (spec
  /// 2026-11-13-group-topics row 19, "Bots read everything"). Set it
  /// BEFORE [onMessage]. Only when the group's `botsReadAll` is on and the
  /// `servesGroup` callback of [onMessage] says yes: unaddressed text and
  /// media messages, and group messages of senders the admission checks
  /// refused, arrive here with [BotMessage.isContext] set.
  ///
  /// Runs in the conversation's queue, without typing indicator, ack
  /// reaction, actions or buttons, and is acknowledged after the handler
  /// (a failing handler is only logged). Messages of this bot never come
  /// here. Without a handler such messages are acknowledged and dropped.
  void onContext(BotContextHandler handler) => _contextHandler = handler;

  /// Called for every group message of an admitted HUMAN member that does
  /// not address this bot (addressed ones reach the message handler), before
  /// it becomes a turn, context or is dropped. Bridges use it to end a bot
  /// talk exchange whenever a person speaks in the group
  /// ([BotTalkPolicy.humanSpoke]). Must not throw; errors are logged.
  void onHumanActivity(
    void Function(String groupId, String senderId) handler,
  ) => _humanActivity = handler;
  void Function(String groupId, String senderId)? _humanActivity;

  /// Publishes the run options the app shows for this bot
  /// (arch-steering-model.md 2.2; replaces the whole object, null clears).
  /// Returns false when the server is older than the endpoint (404, logged)
  /// or refused the object; the bot works on without them.
  Future<bool> setRunOptions(BotRunOptions? options) async {
    // Kept also when publishing fails: the model checks of a turn use what
    // the bridge offers, not what the server stored.
    _runOptions = options;
    try {
      await _api.setBotRunOptions(deviceId, options);
      return true;
    } on DioException catch (e) {
      _log(
        'Publishing bot run options failed '
        '(HTTP ${e.response?.statusCode ?? '-'}); ignored.',
      );
      return false;
    }
  }

  /// Publishes the "/" commands the app suggests for this bot (replaces the
  /// whole list; empty = clear).
  Future<void> setCommands(List<BotCommand> commands) async {
    await _api.setBotCommands(deviceId, commands);
  }

  static final _startPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  /// `calltype://bot/<HANDLE>[?start=<payload>]`: the app opens (or offers to
  /// add) this bot and pre-fills `/start <payload>`; the user still presses
  /// send. [start] must be 1..64 of `[A-Za-z0-9_-]`, so it needs no escaping
  /// and cannot smuggle a second command into the composer.
  String deepLink({String? start}) {
    if (start != null && !_startPattern.hasMatch(start)) {
      throw ArgumentError.value(
        start,
        'start',
        'must be 1..64 of [A-Za-z0-9_-]',
      );
    }
    return 'calltype://bot/$handle${start == null ? '' : '?start=$start'}';
  }

  // -- Groups -----------------------------------------------------------------

  /// The bot-talk setting and members of [groupId] (the bot must be a member,
  /// the server refuses otherwise). Cached; see [_groups].
  ///
  /// An old server without `botTalk` yields [BotTalkSettings.off].
  Future<GroupInfo> group(String groupId) {
    final key = groupId.toLowerCase();
    final cached = _groups[key];
    final now = DateTime.now();
    if (cached != null && now.difference(cached.at) < _groupCacheTtl) {
      return cached.info;
    }
    final info = _loadGroup(groupId);
    _groups[key] = (at: now, info: info);
    // A failure must not stay cached: the next call asks the server again.
    info.then<void>(
      (_) {},
      onError: (Object _) {
        if (_groups[key]?.info == info) _groups.remove(key);
      },
    );
    return info;
  }

  /// [group], or null when the server answers 404 or 403 (no such group, or
  /// the bot is not a member): the id may then name a 1:1 peer. Other
  /// errors (network) are rethrown.
  Future<GroupInfo?> groupOrNull(String groupId) async {
    try {
      return await group(groupId);
    } catch (e) {
      final errors = e is ParallelWaitError<Object?, (AsyncError?, AsyncError?)>
          ? [e.errors.$1?.error, e.errors.$2?.error]
          : [e];
      final missing = errors.any((x) {
        final status = x is DioException ? x.response?.statusCode : null;
        return status == 404 || status == 403;
      });
      if (missing) return null;
      rethrow;
    }
  }

  /// The public profile of [identityId] (handle, name, bot flag), cached for
  /// the process; null when the server does not know it or cannot be asked.
  ///
  /// WHY the profile endpoint and never the key bundle: fetching a key
  /// bundle consumes one of the peer's one-time pre-keys. A failed lookup is
  /// not cached, so the next message asks again.
  Future<BotPeerProfile?> peerProfile(String identityId) async {
    final key = identityId.toLowerCase();
    final cached = _profiles[key];
    if (cached != null) return cached;
    try {
      final data = await _api.getDeviceProfile(identityId);
      final profile = BotPeerProfile(
        isBot: data['isBot'] == true,
        handle: data['userHandle'] as String?,
        // Free text of the peer, cleaned before any bridge can put it
        // into a prompt (see untrusted_names.dart).
        displayName: safeProfileName(data['displayName'] as String?),
      );
      _profiles[key] = profile;
      return profile;
    } catch (_) {
      return null;
    }
  }

  // ponytail: never pruned; one small entry per peer that wrote 1:1. Add an
  // LRU if a public bot ever meets that many people.
  final _profiles = <String, BotPeerProfile>{};

  /// Forgets the cached [group] data of [groupId], or of every group.
  void invalidateGroups([String? groupId]) =>
      groupId == null ? _groups.clear() : _groups.remove(groupId.toLowerCase());

  Future<GroupInfo> _loadGroup(String groupId) async {
    final (details, members) = await (
      _api.getGroup(groupId),
      _api.getGroupMemberInfos(groupId),
    ).wait;
    return GroupInfo(
      groupId: groupId,
      botTalk: details.botTalk,
      myMute: details.myMute,
      topic: details.topic,
      members: [
        for (final m in members)
          GroupMember(
            deviceId: m.deviceId.toLowerCase(),
            role: m.role,
            handle: m.userHandle,
            // Cleaned HERE, once: every later use (mention matching, the
            // agent's text, a bridge's `[from ...]` label) reads this copy.
            displayName: safeProfileName(m.displayName),
            writtenName: _writtenName(m.displayName),
            isBot: m.isBot,
          ),
      ],
    );
  }

  /// [GroupMember.writtenName] of the stored name [raw].
  static String? _writtenName(String? raw) =>
      raw == null || raw == safeProfileName(raw) ? null : raw;

  // -- Starting a message -----------------------------------------------------

  static final _handlePattern = RegExp(
    r'^CT-[A-Z0-9]{4}-[A-Z0-9]{4}$',
    caseSensitive: false,
  );

  /// Starts a message instead of replying to one.
  ///
  /// [to] is a `CT-XXXX-XXXX` handle (1:1; every device of that user gets a
  /// copy, like a reply) or the id of a group the bot is a member of (the
  /// same per-device group fan-out as a group reply). WHO the bot may write
  /// to is the caller's policy (the Hermes bridge allows only its owners);
  /// the runtime only refuses what it cannot address, with [BotSendException].
  /// Like a reply it needs the hub connection, so call [onMessage] first.
  ///
  /// [threadRoot] posts into the thread of that root message (groups only,
  /// arch-threads.md section 1). The message quotes the root when the bot
  /// knows the root's author (a thread it started or answered in);
  /// otherwise it carries only the `thread` key.
  Future<BotSentMessage> send({
    required String to,
    required String text,
    List<MessageButton> actions = const [],
    String? threadRoot,
  }) async {
    if (text.trim().isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be empty');
    }
    if (threadRoot != null &&
        (threadRoot.trim().isEmpty ||
            threadRoot.length > maxThreadRootLength)) {
      throw ArgumentError.value(threadRoot, 'threadRoot', 'invalid root id');
    }
    final target = await _resolveTarget(to);
    if (threadRoot != null && target.groupId == null) {
      throw BotSendException('Threads exist only in groups, not in $to.');
    }
    return _sendText(
      target.conversationId,
      text,
      groupId: target.groupId,
      groupName: target.groupName,
      actions: actions,
      threadRoot: threadRoot,
      replyTo: threadRoot == null
          ? null
          : _rootReplyRef(
              threadRoot,
              await _threadRootRow(target.conversationId, threadRoot),
            ),
    );
  }

  /// Puts [emoji] on the message [targetMessageId] (`type: reaction`, the
  /// app's wire format, spec 2026-11-07-message-reactions). [to] addresses
  /// the conversation exactly like [send]'s `to`. An empty [emoji] removes
  /// the bot's reaction (see [removeReaction]); otherwise it must be ONE
  /// emoji ([isValidReactionEmoji]). Invalid values throw [ArgumentError]
  /// before anything is resolved or sent.
  Future<void> sendReaction({
    required String to,
    required String targetMessageId,
    required String emoji,
  }) async {
    final body = _reactionBody(targetMessageId, emoji);
    final target = await _resolveTarget(to);
    await _sendReactionBody(
      target.conversationId,
      body,
      groupId: target.groupId,
      groupName: target.groupName,
    );
  }

  /// Sends the file at [path] to [to] (a handle or a group id, as [send]).
  ///
  /// Encrypted media (contract 2026-11-07-encrypted-media): the file is
  /// encrypted with a fresh key in the app's chunk format (calltype_core
  /// `MediaCipher`), streamed from disk to the media relay, and the message
  /// carries the key (`type: text` + English fallback body + `media`).
  /// Small images (JPEG, PNG, GIF, WebP up to 256 KiB) go inline as an old
  /// `type: file` message instead, like the app's photos, so they show
  /// without a download tap; [inlineSmallImages] false forces the media
  /// path.
  ///
  /// [kind] defaults to what the name / MIME type say ([MediaKind.voice]
  /// only when asked for). A voice message is converted with [mediaTools]
  /// (ffmpeg) to AAC-LC mono `.m4a`, the format the app records and plays
  /// everywhere; without ffmpeg the file goes as it is (MP3 and M4A play on
  /// every client). Duration, waveform, dimensions and a thumbnail are
  /// added when ffmpeg is there and the caller did not pass them.
  ///
  /// Throws [ArgumentError] for a missing file, [BotMediaTooLarge] above
  /// [maxFileBytes] (default: the client cap of 5 GiB - 1 MiB),
  /// [BotMediaRefused] when the server refuses (size cap, quota) and
  /// [BotSendException] for an unknown target.
  Future<BotSentMessage> sendFile({
    required String to,
    required String path,
    MediaKind? kind,
    String? caption,
    String? name,
    String? mime,
    int? durationMs,
    Uint8List? waveform,
    Uint8List? thumbnail,
    bool inlineSmallImages = true,
  }) async {
    if (!await File(path).exists()) {
      throw ArgumentError.value(path, 'path', 'no such file');
    }
    final target = await _resolveTarget(to);
    return _sendFile(
      target.conversationId,
      path,
      kind: kind,
      caption: caption,
      name: name,
      mime: mime,
      durationMs: durationMs,
      waveform: waveform,
      thumbnail: thumbnail,
      inlineSmallImages: inlineSmallImages,
      groupId: target.groupId,
      groupName: target.groupName,
    );
  }

  /// ffmpeg / ffprobe for outgoing media (voice conversion, waveform,
  /// thumbnails). Defaults to the binaries on PATH; replace it to point at
  /// other binaries or with [BotMediaTools.disabled].
  BotMediaTools mediaTools = BotMediaTools();

  /// Largest file [sendFile] uploads (plaintext bytes).
  int maxFileBytes = mediaMaxBytes;

  /// Removes the bot's reaction from [targetMessageId] (an empty emoji).
  Future<void> removeReaction({
    required String to,
    required String targetMessageId,
  }) => sendReaction(to: to, targetMessageId: targetMessageId, emoji: '');

  /// Resolves [to] (a handle or a group id, see [send]) to where a message
  /// goes, or throws [BotSendException].
  Future<({String conversationId, String? groupId, String? groupName})>
  _resolveTarget(String to) async {
    final target = to.trim();
    if (_handlePattern.hasMatch(target)) {
      final id = await deviceIdForHandle(target.toUpperCase());
      if (id == null) throw BotSendException('Unknown handle $target.');
      if (!await _sessions.hasSession(id)) {
        // First contact: learn the user's signed device list up front, as the
        // receive path does, so every companion gets its copy right away
        // instead of after a device_list_stale round trip.
        try {
          await _inCrypto(
            () => _directory.refresh(id, ensurePinned: _ensureSession),
          );
        } on DeviceListException {
          // No verified list: the device is its own identity, as before.
        }
      }
      final identity = await _directory.identityOf(id);
      if (identity == deviceId.toLowerCase()) {
        throw const BotSendException('A bot cannot message itself.');
      }
      return (conversationId: identity, groupId: null, groupName: null);
    }
    var info = await group(target);
    if (!info.isMember(deviceId)) {
      // Maybe the bot was added after the cache was filled.
      invalidateGroups(target);
      info = await group(target);
      if (!info.isMember(deviceId)) {
        throw BotSendException('The bot is not a member of group $target.');
      }
    }
    return (
      conversationId: target,
      groupId: target,
      groupName: _groupNames[target.toLowerCase()],
    );
  }

  // -- Agent parity (arch-agent-api.md 3.1) -----------------------------------
  //
  // What the agent daemon (src/bots/jay_agent) needs beyond replies: the
  // same groups, pins, polls, mutes, deletes and thread events the app
  // sends, for the bot's OWN identity. WHO may cause them is the daemon's
  // run-scope check; the runtime only refuses what it cannot address.

  /// The space service of this bot (keys, members, channels, invites).
  SpaceService get spaceService => _spaces.service;

  /// The raw space endpoints (invites list, rekey state) for the daemon.
  SpaceApi get spaceApi => DioSpaceApi(_api);

  /// Verified canvases (fetch, verify, cache in the encrypted store).
  CanvasReader get canvasReader => _spaces.canvases;

  /// Changes the bot's public display name (`PUT /devices/{id}/profile`).
  Future<void> setDisplayName(String? displayName) =>
      _api.updateDisplayName(deviceId: deviceId, displayName: displayName);

  /// Creates a standalone group with [memberIds] (identity ids) and returns
  /// its id. The bot is its creator.
  Future<String> createGroup({
    required String name,
    required List<String> memberIds,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'must not be empty');
    }
    final data = await _api.createGroup(trimmed, [
      for (final id in memberIds) id.toLowerCase(),
    ]);
    final id = (data['groupId'] as String).toLowerCase();
    _groupNames[id] = trimmed;
    invalidateGroups(id);
    return id;
  }

  /// Adds [identityId] to [groupId] (a standalone group or a space channel;
  /// the server applies the role rules).
  Future<void> addGroupMember(String groupId, String identityId) async {
    await _api.addGroupMember(groupId, identityId.toLowerCase());
    invalidateGroups(groupId);
  }

  /// Removes [identityId] from [groupId].
  Future<void> removeGroupMember(String groupId, String identityId) async {
    await _api.removeGroupMember(groupId, identityId.toLowerCase());
    invalidateGroups(groupId);
  }

  /// The bot leaves [groupId].
  Future<void> leaveGroup(String groupId) =>
      removeGroupMember(groupId, deviceId);

  /// Whether [groupId] is a Jay Business group (its messages are archived
  /// by the organization; the agent never keeps their history).
  Future<bool> isBusinessGroup(String groupId) async =>
      (await _api.getGroup(groupId)).raw['organizationId'] != null;

  /// Mutes [to] (a handle or a group id, as [send]) for push.
  Future<void> setMute({required String to, required MuteSetting mute}) async {
    final target = await _resolveTarget(to);
    if (target.groupId != null) {
      await _api.setGroupMute(target.groupId!, mute);
      invalidateGroups(target.groupId);
    } else {
      await _api.setDirectMute(target.conversationId, mute);
    }
  }

  /// Pins or unpins [messageId] in [to] (`type: pin`, chat-extras).
  Future<void> pin({
    required String to,
    required String messageId,
    required bool pinned,
  }) async {
    final body = PinPayload(targetId: messageId, pinned: pinned).encode();
    final target = await _resolveTarget(to);
    await _send(
      target.conversationId,
      _uuidV4(),
      {'type': pinType, 'body': body},
      groupId: target.groupId,
      groupName: target.groupName,
      silent: true,
    );
  }

  /// Deletes the bot's own message [messageId] for everybody (`type:
  /// delete`, the body names the message).
  Future<void> deleteMessage({
    required String to,
    required String messageId,
  }) async {
    if (messageId.trim().isEmpty || messageId.length > 64) {
      throw ArgumentError.value(messageId, 'messageId', 'invalid message id');
    }
    final target = await _resolveTarget(to);
    await _send(
      target.conversationId,
      _uuidV4(),
      {'type': 'delete', 'body': messageId},
      groupId: target.groupId,
      groupName: target.groupName,
      silent: true,
    );
  }

  /// Replaces the text of the bot's own message [messageId] in [to].
  Future<void> editMessage({
    required String to,
    required String messageId,
    required String text,
  }) async {
    if (text.trim().isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be empty');
    }
    final target = await _resolveTarget(to);
    await _sendEdit(
      BotSentMessage._(
        this,
        id: messageId,
        conversationId: target.conversationId,
        groupId: target.groupId,
        groupName: target.groupName,
      ),
      text,
    );
  }

  /// Sends a poll to [to] (`type: text` + English fallback + `poll`).
  Future<BotSentMessage> sendPoll({
    required String to,
    required String question,
    required List<String> options,
    bool multiple = false,
  }) async {
    final poll = PollPayload.create(
      question: question,
      options: options,
      multiple: multiple,
    );
    final target = await _resolveTarget(to);
    final messageId = _uuidV4();
    await _send(
      target.conversationId,
      messageId,
      {
        'type': 'text',
        'body': poll.fallbackText('Update Jay to vote.'),
        pollKey: poll.toJson(),
      },
      groupId: target.groupId,
      groupName: target.groupName,
    );
    return BotSentMessage._(
      this,
      id: messageId,
      conversationId: target.conversationId,
      groupId: target.groupId,
      groupName: target.groupName,
    );
  }

  /// Votes [options] (indexes; empty withdraws) in the poll [pollMessageId].
  Future<void> votePoll({
    required String to,
    required String pollMessageId,
    required List<int> options,
  }) async {
    final body = PollVotePayload(
      pollId: pollMessageId,
      options: options,
    ).encode();
    final target = await _resolveTarget(to);
    await _send(
      target.conversationId,
      _uuidV4(),
      {'type': pollVoteType, 'body': body},
      groupId: target.groupId,
      groupName: target.groupName,
      silent: true,
    );
  }

  /// Renames, archives or reopens the thread of [rootId] in [groupId]
  /// (arch-threads.md section 4): a thread event with the next Lamport
  /// number the bot knows, sent silent like [startThread].
  Future<void> threadEvent({
    required String groupId,
    required String rootId,
    required ThreadEvent event,
    String? title,
    String language = 'en',
  }) async {
    if (event == ThreadEvent.start) {
      throw ArgumentError.value(event, 'event', 'use startThread');
    }
    final trimmed = title?.trim();
    if (event.hasTitle &&
        (trimmed == null ||
            trimmed.isEmpty ||
            trimmed.length > maxThreadTitleLength)) {
      throw ArgumentError.value(title, 'title', 'invalid thread title');
    }
    final target = await _resolveTarget(groupId);
    if (target.groupId == null) {
      throw BotSendException('Threads exist only in groups, not in $groupId.');
    }
    final stored = await _threadRootRow(target.conversationId, rootId);
    final seq = ((stored?['seq'] as int?) ?? threadStartSeq) + 1;
    final ref = ThreadRef(
      root: rootId,
      event: event,
      title: event.hasTitle ? trimmed : null,
      seq: seq,
    ).toJson();
    await _writeThreadRoot(target.conversationId, rootId, {
      ...?stored,
      'seq': seq,
      if (event.hasTitle) 'title': trimmed,
      if (event == ThreadEvent.archive) 'archived': true,
      if (event == ThreadEvent.unarchive) 'archived': false,
    });
    await _send(
      target.conversationId,
      _uuidV4(),
      {
        'body': threadEventFallback(
          event,
          trimmed ?? (stored?['title'] as String? ?? ''),
          language: language,
        ),
        'type': 'text',
        threadKey: ref,
      },
      groupId: target.groupId,
      groupName: target.groupName,
      silent: true,
    );
  }

  /// The attachment of a stored `media` object (the agent history keeps it
  /// encrypted) or an inline file body, to download again
  /// (`messages.fetchFile`); null when neither parses.
  BotAttachment? attachmentOf({Object? media, String? inlineBody}) =>
      media != null
      ? BotAttachment.fromMedia(media, _fetchMedia)
      : BotAttachment.fromInlineBody(inlineBody);

  /// Sends an `ask:` message (arch-canvas-search-ask.md 3) to the bot [to]:
  /// [body] is the readable text, [ask] the additive `ask` object (null when
  /// it would not fit).
  Future<BotSentMessage> sendAsk({
    required String to,
    required String body,
    Map<String, dynamic>? ask,
  }) async {
    final target = await _resolveTarget(to);
    final messageId = _uuidV4();
    await _send(
      target.conversationId,
      messageId,
      {'type': 'text', 'body': body, askKey: ?ask},
      groupId: target.groupId,
      groupName: target.groupName,
    );
    return BotSentMessage._(
      this,
      id: messageId,
      conversationId: target.conversationId,
      groupId: target.groupId,
      groupName: target.groupName,
    );
  }

  /// The space of channel [groupId] from the local roster, or null for a
  /// standalone group (or a channel not learned yet).
  Future<String?> spaceOfGroup(String groupId) => _spaces.spaceOf(groupId);

  /// Sets the encrypted topic of [groupId] (spec 2026-11-13-group-topics):
  /// the server hands out the next version (admins only), the text goes to
  /// the members end to end as a silent `group-topic` message.
  Future<BotGroupTopic> setGroupTopic(String groupId, String topic) async {
    final target = await _resolveTarget(groupId);
    if (target.groupId == null) {
      throw BotSendException('Topics exist only in groups, not in $groupId.');
    }
    final record = await _api.recordGroupTopic(target.groupId!);
    final payload = GroupTopicPayload(topic: topic, version: record.version);
    await _send(
      target.conversationId,
      _uuidV4(),
      {'type': groupTopicType, 'body': payload.encode()},
      groupId: target.groupId,
      groupName: target.groupName,
      silent: true,
    );
    final stored = BotGroupTopic(
      topic: topic.trim(),
      version: record.version,
      setBy: deviceId.toLowerCase(),
    );
    await _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: _topicKey(target.groupId!),
            value: jsonEncode({
              'topic': stored.topic,
              'version': stored.version,
              'setBy': stored.setBy,
            }),
          ),
        );
    _topics[target.groupId!.toLowerCase()] = stored;
    return stored;
  }

  // -- Channels ---------------------------------------------------------------

  /// Publishes [text] as a `text` post in [channel] (a channel id or a
  /// `CH-XXXX-XXXX` handle) and returns the post id.
  ///
  /// The bot must be the channel's owner, admin or publisher; WHO adds it is
  /// the channel owner's decision in the app, and the server is the only
  /// authority on it (role, suspension, daily bot limit). Refusals throw
  /// [BotSendException] carrying the server's code: 403 (not allowed, or
  /// [channelSuspendedCode]), 404 (unknown channel), 429
  /// ([botPostLimitCode]). Network and 5xx errors are rethrown unchanged:
  /// they mean "try again later", not "never".
  ///
  /// Channel posts are public plaintext (no E2E fan-out), so unlike [send]
  /// this needs no hub connection.
  Future<String> postToChannel(String channel, String text) async {
    final target = channel.trim();
    if (target.isEmpty) {
      throw ArgumentError.value(channel, 'channel', 'must not be empty');
    }
    if (text.trim().isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be empty');
    }
    if (text.length > channelPostMaxChars) {
      // Refused here rather than split: every post counts against the
      // server's daily bot limit, so silently turning one call into several
      // posts would burn it.
      throw ArgumentError.value(
        text.length,
        'text',
        'at most $channelPostMaxChars characters',
      );
    }
    try {
      // Always resolved, also for an id: one GET normalises a handle or an
      // id in any case to the canonical id the post route expects, and a
      // typo fails as a clean 404 before anything is written.
      final info = await _api.getChannel(target);
      // Client-generated: the server treats a repeated postId as the same
      // post (idempotent, not counted twice against the bot limit), so a
      // caller may safely retry after a lost response.
      final postId = _uuidV4();
      await _api.createChannelPost(
        info.channelId,
        postId: postId,
        kind: 'text',
        body: text,
      );
      return postId;
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 403 || status == 404 || status == 429) {
        final code = parseErrorCode(e.response?.data);
        throw BotSendException(
          switch (status) {
            404 => 'Unknown channel $target.',
            429 => 'Bot post limit reached in channel $target.',
            _ when code == channelSuspendedCode =>
              'Channel $target is suspended.',
            _ => 'The bot may not post in channel $target.',
          },
          code: code,
          statusCode: status,
        );
      }
      rethrow;
    }
  }

  Future<void> close() async {
    _preKeyTimer?.cancel();
    unawaited(_spaceChanges.close());
    unawaited(_groupChanges.close());
    await Future.wait(
      _runOps,
    ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
    await _runs.close();
    await Future.wait(
      _runOps,
    ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
    for (final f in _forms.values) {
      f.timer?.cancel();
    }
    await _subscription?.cancel();
    for (final s in _hintSubscriptions) {
      await s.cancel();
    }
    _signalR.close();
    await _crypto;
    await Future.wait(
      _pendingActions,
    ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
    // Bounded: a handler stuck on a dead backend must not block shutdown.
    await Future.wait(
      _conversations.values,
    ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
    await _spaces.close();
    await delegation.close();
    await Future.wait(
      _delegationSends,
    ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
    await _db.close();
  }

  // -- Receiving --------------------------------------------------------------

  void _enqueue(Map<String, dynamic> data) {
    _crypto = _crypto.then((_) => _receive(data)).catchError((Object e) {
      _log('Unexpected receive failure: $e');
    });
  }

  Future<void> _receive(Map<String, dynamic> data) async {
    final senderId = data['senderId'] as String?;
    final messageId = data['messageId'] as String?;
    final groupId = data['groupId'] as String?;
    if (senderId == null || messageId == null) return;

    // Multi-device: a device the bot never talked to may be a companion of a
    // user it knows. Learn that BEFORE the allowlist, which names users
    // (identities). Only for a sender without a session: one lookup per new
    // device, never one per message.
    if (await _directory.identityOf(senderId) == senderId.toLowerCase() &&
        !await _sessions.hasSession(senderId)) {
      try {
        await _directory.refresh(senderId, ensurePinned: _ensureSession);
      } on DeviceListException {
        // No verified list: the sender stays its own identity, as before.
        // Any other error (network, 5xx) escapes on purpose: the message
        // stays queued on the server and nothing was decrypted yet.
      }
    }
    // The server's attribution is only a HINT. If it names another identity
    // than our verified list does, the list may be stale (the owner removed
    // this companion, maybe a stolen browser): re-read it so the device is no
    // longer treated as the owner. Attribution itself still comes only from
    // the verified list; same error rule as above.
    final hint = (data['senderPrimaryId'] as String?)?.toLowerCase();
    if (hint != null &&
        hint.isNotEmpty &&
        hint != await _directory.identityOf(senderId)) {
      // Group member lists name identities; re-read them with the list.
      invalidateGroups();
      try {
        await _directory.refresh(senderId, ensurePinned: _ensureSession);
      } on DeviceListException {
        // Keep the local view.
      }
    }
    final identity = await _directory.identityOf(senderId);
    var allowed = _allowSender?.call(identity) ?? true;
    final directCheck = _allowDirectSender;
    if (!allowed && groupId == null && directCheck != null) {
      allowed = directCheck(identity);
    }
    // Mode `signed` (arch-delegation.md 4.2): the pre-decrypt admission is
    // exactly the relay projection of the list in force; the bridge's
    // operator allowlist no longer grants anything (AC-C11). Fail closed.
    final signedMode = delegation.signed;
    if (signedMode) {
      try {
        allowed = await delegation.admits(identity, groupId);
      } catch (_) {
        allowed = false;
      }
    }
    // The root owner's delegation messages are read even when the operator
    // allowlist does not name it (BOT_OWNER outside ALLOWED_HANDLES);
    // anything else from it is dropped below.
    final rootOnly =
        !allowed && groupId == null && delegation.isRootIdentity(identity);
    final groupCheck = _allowGroupSender;
    if (!allowed && !signedMode && groupId != null && groupCheck != null) {
      // WHY this may hit the network inside the crypto queue: it runs only
      // for senders the cheap check refused, the answer is cached per group,
      // and nothing is decrypted yet. The outer groupId is the server's
      // claim; the inner payload must name the same group (checked below),
      // so a lie only gets the message dropped later.
      try {
        allowed = await groupCheck(identity, groupId);
      } catch (e) {
        allowed = false; // fail closed: cannot verify = do not admit
      }
    }
    // Refused for turns, but maybe still worth reading (spec
    // 2026-11-13-group-topics row 21): in a group the bridge serves, the
    // message may set the topic (the admin need not be an owner) or be
    // context. Never for the bot itself.
    var contextOnly = false;
    final serves = _servesGroup;
    if (!allowed &&
        groupId != null &&
        serves != null &&
        identity != deviceId.toLowerCase()) {
      try {
        contextOnly = await serves(groupId);
      } catch (e) {
        contextOnly = false; // fail closed, like allowGroupSender
      }
    }
    // Spec 2026-12-08-bot-forms: a group member answering a questionnaire
    // writes to the bot 1:1 (the answer must not reach the other members),
    // so a sender the 1:1 allowlist refuses is decrypted anyway while a
    // group form is open. Anything but a form answer is dropped below.
    final formOnly =
        !allowed && !contextOnly && groupId == null && _groupFormOpen;
    // Spaces (arch-spaces-channels.md 5.4): the member who adds the bot to a
    // space, and every member who asks it for a key, writes 1:1 although the
    // bridge's allowlist may not name them. A direct message of an identity
    // that shares a space with the bot is decrypted, and dropped below
    // unless it is a key message.
    var spaceOnly = false;
    if (!allowed && !contextOnly && groupId == null) {
      try {
        spaceOnly = await _spaces.isSpacePeer(identity);
      } catch (_) {
        spaceOnly = false; // fail closed
      }
    }
    // Support bot (app spec 2026-12-21, C3): a refused sender's 1:1
    // message is decrypted to see whether it is a bug report file; kept
    // only then (below). The intake limits how many per sender.
    final reportOnly =
        !allowed &&
        !contextOnly &&
        groupId == null &&
        identity != deviceId.toLowerCase() &&
        (_reportIntake?.admit(identity) ?? false);
    if (!allowed &&
        !contextOnly &&
        !formOnly &&
        !spaceOnly &&
        !rootOnly &&
        !reportOnly) {
      await _ack(senderId, messageId);
      return;
    }

    // Idempotence across replays AND restarts: the id row is committed in
    // the same transaction as the ratchet advance below. Known id = a
    // re-delivery (our ack was lost, or we crashed mid-handler) — ack only.
    // This makes handling AT-MOST-ONCE on purpose: a backend with tools
    // must never run the same instruction twice; after a crash mid-handler
    // the user simply asks again.
    // Before the first id row of this runtime version is written, see
    // [_legacyRowLimit].
    await _legacyRowLimit();
    final seen = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (seen != null) {
      // WHY not every known id is acked: an ack tells the relay to delete
      // its copy. A turn whose ack is deliberately held back (its queue
      // write failed, or it is an `ask:` that never goes to disk) lives in
      // memory only; acking its re-delivery here would undo that. Its own
      // path acks it when the turn ends.
      if (_unackedTurns.contains(messageId)) return;
      if (seen.status == _turnPending && !_runs.holds(messageId)) {
        // Admitted as a turn by an earlier process and never finished nor
        // kept in the queue file: it was lost with that process. Its
        // content cannot be decrypted a second time, so the sender is told
        // instead of the message vanishing behind a silent ack.
        await _markTurnDone(messageId);
        if (allowed) {
          _trackRunOp(_noticeLostTurn(seen.conversationId, groupId));
        }
      }
      await _ack(senderId, messageId);
      return;
    }

    final ({Map<String, dynamic> payload, InboundRoute route})? result;
    try {
      result = await _db
          .transaction<({Map<String, dynamic> payload, InboundRoute route})?>(
            () async {
              final plaintext = await _sessions.decryptMessage(
                senderId,
                utf8.decode(base64Decode(data['encryptedBody'] as String)),
                deferPreKeyCleanup: true,
              );
              Map<String, dynamic>? decoded;
              InboundRoute? route;
              try {
                // The keys the device used must be the keys its primary
                // signed. A mismatch is dropped, but only after the ratchet
                // step and the seen-row commit, so a replay is acked instead
                // of decrypted again.
                await _directory.assertListedKeys(senderId);
                decoded = jsonDecode(plaintext) as Map<String, dynamic>;
                // The inner (encrypted, authenticated) payload must agree with
                // the outer (server-controlled) routing data - otherwise the
                // server could replay a 1:1 message into a group or under
                // another id.
                if (decoded['v'] != 1 ||
                    decoded['id'] != messageId ||
                    decoded['groupId'] != groupId ||
                    decoded['body'] is! String) {
                  throw const FormatException('Message context mismatch');
                }
                final to = decoded['to'];
                route = await _directory.routeInbound(
                  senderDeviceId: senderId,
                  groupId: groupId,
                  to: to is String ? to : null,
                );
              } on DeviceListException {
                route = null;
              }
              await _db
                  .into(_db.messages)
                  .insert(
                    MessagesCompanion.insert(
                      id: messageId,
                      conversationId:
                          route?.conversationId ?? groupId ?? identity,
                      senderId: route?.senderIdentityId ?? identity,
                      // Body deliberately NOT stored: only the id is needed for
                      // idempotence, and less plaintext on disk is better.
                      status: const Value('seen'),
                      // The thread the message stands in (an id, no text):
                      // an edit of it is placed there, see [_editTarget].
                      threadRootId: Value(
                        route == null || groupId == null
                            ? null
                            : _plainThreadRoot(decoded),
                      ),
                      createdAt: DateTime.now(),
                    ),
                  );
              return route == null ? null : (payload: decoded!, route: route);
            },
          );
      await _sessions.finalizePreKeyCleanup();
    } catch (error) {
      // Not acked, like the app: a message we could not authenticate is
      // never reported as delivered. It expires with the server's TTL.
      if (_reportedFailures.add(messageId)) {
        _log('Cannot decrypt message $messageId from $senderId: $error');
      }
      return;
    }

    // Dropped (keys differ from the signed list), or a copy from one of the
    // bot's own devices (a bot has none; never answer itself).
    if (result == null || result.route.own) {
      await _ack(senderId, messageId);
      return;
    }
    final payload = result.payload;
    final route = result.route;
    final controlType = payload['type'];
    if (controlType == botDelegationType ||
        controlType == botDelegationRequestType ||
        controlType == botDelegationStateType) {
      // Single-device 1:1 control messages (arch-delegation.md 3.2), never
      // a turn. Handled off the crypto queue (the answer needs it, and a
      // list may need membership lookups); a stranger gets no answer.
      if (groupId == null && controlType != botDelegationStateType) {
        _trackDelegationSend(
          _onDelegationControl(
            controlType as String,
            payload['body'] as String,
            senderDeviceId: senderId,
            identity: route.senderIdentityId,
          ),
        );
      }
      await _ack(senderId, messageId);
      return;
    }
    if (rootOnly &&
        !allowed &&
        !spaceOnly &&
        !formOnly &&
        !contextOnly &&
        !reportOnly) {
      await _ack(senderId, messageId);
      return;
    }
    if (controlType == botRunQueryType) {
      // Single-device 1:1 control (arch-steering-model.md 2.3), never a
      // turn. A sender the bot would not admit gets no answer; the work
      // (group lookup, the answer) runs off the crypto queue.
      if (groupId == null && allowed && _runs.policy.enabled) {
        _trackRunOp(
          _onRunQuery(
            payload['body'],
            senderDeviceId: senderId,
            identity: route.senderIdentityId,
          ),
        );
      }
      await _ack(senderId, messageId);
      return;
    }
    if (controlType == spaceKeyType || controlType == spaceKeyRequestType) {
      // Never in a group; from anybody else than an admitted sender or a
      // space peer it is dropped. SpaceService checks membership against a
      // fresh GET itself; the work runs on the space chain because an
      // answer needs the crypto queue this method holds.
      if (groupId == null && (allowed || spaceOnly)) {
        final body = payload['body'] as String;
        unawaited(
          controlType == spaceKeyType
              ? _spaces.onKeyMessage(route.senderIdentityId, body)
              : _spaces.onKeyRequest(senderId, route.senderIdentityId, body),
        );
      }
      await _ack(senderId, messageId);
      return;
    }
    if (reportOnly) {
      final intake = _reportIntake;
      final kind = payload['type'] ?? 'text';
      final report = (kind == 'text' || kind == 'media')
          ? BotAttachment.fromMedia(payload['media'], _fetchMedia)
          : null;
      if (intake != null && report != null && intake.isReport(report)) {
        // Stored off the crypto queue (a download); never a turn, never
        // the handler, no reaction, no answer.
        _trackRunOp(intake.receive(route.senderIdentityId, report));
        await _ack(senderId, messageId);
        return;
      }
      // Not a report: only what another rule admitted goes on.
      if (!formOnly && !spaceOnly) {
        await _ack(senderId, messageId);
        return;
      }
    }
    if (spaceOnly && !allowed && !formOnly) {
      await _ack(senderId, messageId);
      return;
    }
    if (payload['type'] == groupTopicType) {
      _receiveTopic(
        payload,
        route: route,
        messageId: messageId,
        ackSenderId: senderId,
        groupId: groupId,
      );
      return;
    }
    if (payload['type'] == formResponseType) {
      await _receiveFormResponse(
        payload,
        route: route,
        messageId: messageId,
        ackSenderId: senderId,
        groupId: groupId,
        allowed: allowed,
      );
      return;
    }
    if (formOnly) {
      await _ack(senderId, messageId);
      return;
    }
    // A refused sender's reaction or inline file is never context.
    if (contextOnly &&
        (payload['type'] == reactionType || payload['type'] == 'file')) {
      await _ack(senderId, messageId);
      return;
    }
    if (payload['type'] == reactionType) {
      await _receiveReaction(
        payload,
        route: route,
        messageId: messageId,
        ackSenderId: senderId,
        groupId: groupId,
      );
      return;
    }
    // Text, media (`text` + `media` object) and, when asked for, inline
    // files, and an `edit` that newly addresses the bot (see [_editTarget]).
    // Other types (`delete`, and the chat extras `pin` / `poll-vote`, spec
    // 2026-11-08) are acknowledged and ignored.
    final type = payload['type'] ?? 'text';
    BotAttachment? attachment;
    var body = payload['body'] as String;
    _EditTarget? edit;
    if (type == 'edit') {
      edit = contextOnly
          ? null
          : await _editTarget(payload, route: route, groupId: groupId);
      if (edit == null) {
        await _ack(senderId, messageId);
        return;
      }
    }
    if ((type == 'text' || type == 'media') && payload['media'] != null) {
      // An invalid `media` object leaves the fallback text, never drops the
      // message (contract section 3).
      attachment = BotAttachment.fromMedia(payload['media'], _fetchMedia);
    } else if (type == 'file' && _receiveFiles) {
      attachment = BotAttachment.fromInlineBody(body);
      if (attachment == null) {
        if (_reportedFailures.add(messageId)) {
          _log('Dropped invalid inline file $messageId from $senderId');
        }
        await _ack(senderId, messageId);
        return;
      }
      body = attachment.caption ?? '';
    } else if (type != 'text' && edit == null) {
      await _ack(senderId, messageId);
      return;
    }
    final groupName = payload['groupName'] as String?;
    // Threads (arch-threads.md sections 2 and 5): only in groups; an invalid
    // key leaves a main-timeline message. An EVENT (start, rename, archive)
    // is never a turn and never context.
    final threadRef = groupId == null
        ? null
        : parseThreadRef(payload[threadKey]);
    if (threadRef != null && threadRef.event != null) {
      await _receiveThreadEvent(
        threadRef,
        conversationId: route.conversationId,
        senderIdentityId: route.senderIdentityId,
        replyTo: BotReplyRef.parse(payload['replyTo']),
        contextOnly: contextOnly,
      );
      await _ack(senderId, messageId);
      return;
    }
    final replyRef = BotReplyRef.parse(payload['replyTo']);
    final thread = threadRef == null
        ? null
        : await _threadOf(route.conversationId, threadRef.root, replyRef);
    final ask = groupId == null ? BotAsk.parse(payload[askKey], body) : null;
    final named = _textNamesBot(body, payload, groupId);
    final namesBot = named is bool ? named : await named;
    final message = BotMessage._(
      this,
      id: messageId,
      text: body,
      senderId: route.senderIdentityId,
      conversationId: route.conversationId,
      isGroup: groupId != null,
      textMentionsBot: namesBot,
      ackSenderId: senderId,
      groupId: groupId,
      groupName: groupName,
      mentions: parseMentions(payload['mentions']),
      mentionTokens: parseMentionTokens(
        payload[mentionTokensKey],
        mentions: parseMentions(payload['mentions']),
      ),
      replyTo: replyRef,
      // WHY an `ask:` never carries an action: it must reach the read-only
      // turn handler and nothing else. With a button reference it would be
      // routed to the Stop button or to the bridge's own button handler
      // (a confirmation) before that handler ever saw it.
      action: ask == null ? parseActionRef(payload['action']) : null,
      // A poll is `text` + fallback + `poll`; media wins, like in the app.
      poll: payload['media'] == null
          ? PollPayload.tryParse(payload[pollKey])
          : null,
      attachment: attachment,
      thread: thread,
      ask: ask,
      run: _runRequestOf(payload),
      createdAt: _createdAtOf(payload),
      editOf: edit?.id,
    );
    if (edit == null && payload[interimKey] == true) {
      // A progress message ("Working on it..."): its text is not what the
      // sender has to say, so it is never a turn and never context. Only
      // WHOM it answers is kept, because the edit that turns it into the
      // answer carries no quote: see [_editTarget].
      if (!contextOnly && (groupId == null || message.repliesToBot)) {
        await _markPendingAnswer(messageId, message.replyTo?.id);
      }
      await _ack(senderId, messageId);
      return;
    }
    if (edit != null) {
      // Addressed by the edit: a mention it added, or the answer to this
      // bot that the progress message announced. Anything else stays
      // ignored, as every edit was before.
      final addressed =
          edit.pendingAnswer || (groupId != null && message.mentionsBot);
      // WHY marked BEFORE the turn starts and the turn dropped when the
      // mark fails: one message must start at most one turn, however often
      // its sender edits it afterwards.
      if (!addressed ||
          !await _claimTurn(
            edit.id,
            conversationId: route.conversationId,
            senderId: route.senderIdentityId,
          )) {
        await _ack(senderId, messageId);
        return;
      }
    } else if (!contextOnly &&
        type == 'text' &&
        !await _standInAllowed(payload, route)) {
      // The edit this message stands in for arrived and was the turn.
      await _ack(senderId, messageId);
      return;
    }
    message._stored = {
      // WHY redacted: the contract keeps `ask:` excerpts out of the queue
      // file. The record only lets a restart tell the sender to ask again.
      'p': message.ask == null
          ? payload
          : {
              'v': 1,
              'id': messageId,
              'type': 'text',
              'body': '',
              'askLost': true,
            },
      'a': senderId,
      's': route.senderIdentityId,
      'c': route.conversationId,
      'g': groupId,
    };
    if (contextOnly) {
      // A refused sender: context at most, never a turn (even when it
      // mentions the bot).
      _queue(
        await _triageKey(message, botThread: false),
        () => _contextOrDrop(message, alreadyServed: true),
      );
      return;
    }
    // In groups the bot speaks only when addressed: mentioned, or replied
    // to (which a button press always is). The rest may still be addressed
    // by the group's "Reply without mention" or become context; both need
    // the group's settings, so that is decided in the conversation queue
    // (a REST lookup there delays only this conversation). Without either
    // it is acknowledged and ignored, as before.
    if (groupId != null && !message.addressed) {
      // Unknown thread roots get no queue of their own (AC-B13): the message
      // is triaged in the conversation's main queue unless its thread
      // already has a key or is a bot thread, where it may become a turn.
      final key = await _triageKey(message, botThread: true);
      _queue(key, () => _unaddressed(message, queueKey: key));
      return;
    }
    if (groupId != null && groupName != null && groupName.isNotEmpty) {
      _groupNames[groupId.toLowerCase()] = groupName;
    }

    final actionHandler = _actionHandler;
    final action = message.action;
    // The Stop button of a run's progress message (section 3.4): handled
    // by the runtime, outside every queue, before the bridge's own buttons.
    final stopRunId = action == null ? null : runIdOfStopButton(action.id);
    if (_runs.policy.enabled &&
        stopRunId != null &&
        await _isOwnButtonMessage(action!.messageId)) {
      _trackRunOp(_onStop(message, runId: stopRunId));
      return;
    }
    // An `ask:` whose question reads "/stop all" is still a question: it
    // goes to its own read-only turn, never to the stop command.
    final stop =
        _runs.policy.enabled && _runs.policy.stopCommand && message.ask == null
        ? parseStopCommand(message.text)
        : null;
    if (stop != null && message.attachment == null && action == null) {
      _trackRunOp(_onStop(message, all: stop.all));
      return;
    }
    if (actionHandler != null &&
        action != null &&
        await _isOwnButtonMessage(action.messageId)) {
      // Not chained to _conversations on purpose, see [onAction].
      late final Future<void> pending;
      pending = _handle(
        message,
        actionHandler,
        typing: false,
      ).whenComplete(() => _pendingActions.remove(pending));
      _pendingActions.add(pending);
      return;
    }

    // From here the message is a turn: remembered as such (in memory and
    // in its id row) until it is acked, see the re-delivery rule above.
    _unackedTurns.add(messageId);
    await _markTurn(messageId);
    _admit(message);
  }

  /// `type` of the id row of a message that already started a turn of this
  /// bot (or was handled as one). A later edit of it never starts another.
  ///
  /// WHY the `type` column of the id row: the bot stores no message text,
  /// so "was this message for me?" cannot be worked out again when an edit
  /// arrives. The row exists anyway (idempotence), lives as long as the
  /// store and needs no schema change.
  static const _addressedType = 'addressed';

  /// `type` of the id row of a progress message that answers this bot: the
  /// first final edit of it is that answer. `body` holds the id of the
  /// bot's own message it quoted (an id, never text), null in 1:1.
  static const _pendingAnswerType = 'pending-answer';

  /// Whether the edit in [payload] may start a turn, and of which message.
  /// Null = ignore it.
  ///
  /// WHY edits are handled at all: an agent bridge posts "Working on
  /// it..." and turns that message into its answer by editing it. A bot
  /// that ignored every edit never saw an answer that took long, also when
  /// the answer mentioned it.
  ///
  /// The rules, in this order:
  /// - an interim edit (more follow) is never for anybody;
  /// - only the author can edit: the target's id row must name the same
  ///   sender identity and conversation (both authenticated by the E2E
  ///   session, not claimed by the payload);
  /// - a target that already started a turn of this bot never starts
  ///   another one;
  /// - a target recorded by a runtime from before edits were handled never
  ///   starts one: its row cannot say whether it was a turn already (see
  ///   [_legacyRowLimit]);
  /// - a target the bot never saw (it joined later) counts in a group only.
  ///   Nobody gains anything by naming a foreign id there: the turn is the
  ///   SENDER's, exactly as if they had sent the text as a new message.
  ///
  /// Whether the edit's text then addresses the bot is decided by the
  /// caller, with the same rules as for a new message.
  Future<_EditTarget?> _editTarget(
    Map<String, dynamic> payload, {
    required InboundRoute route,
    required String? groupId,
  }) async {
    final target = parseEditOf(payload['editOf']);
    if (target == null || payload[interimKey] == true) return null;
    final row = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(target))).getSingleOrNull();
    String? quoted;
    var pendingAnswer = false;
    if (row != null) {
      if (await _isLegacyRow(target)) return null;
      if (row.type == _addressedType ||
          row.senderId.toLowerCase() != route.senderIdentityId.toLowerCase() ||
          row.conversationId.toLowerCase() !=
              route.conversationId.toLowerCase()) {
        return null;
      }
      pendingAnswer = row.type == _pendingAnswerType;
      quoted = pendingAnswer ? row.body : null;
    } else if (groupId == null) {
      return null;
    }
    // In 1:1 every message is for the bot, so its first version was the
    // turn; only a progress message is still owed its answer.
    if (groupId == null && !pendingAnswer) return null;
    // An edit is text only. Keys that would make it a button press, a
    // poll, a file, a read-only question or a thread event are not part of
    // an edit and must not reach the handlers that trust them.
    for (final key in ['action', 'media', pollKey, askKey, runKey]) {
      payload.remove(key);
    }
    // The thread of the edit is the thread of its target, as this runtime
    // recorded it: the answer of a slow turn in a thread belongs to that
    // thread, also from a sender whose edits name none (bridges before
    // 1.4.1), and an edit cannot move a message into another thread. Only
    // for a target the bot never saw the edit's own claim counts, like the
    // claim of a new message.
    if (row != null) {
      payload.remove(threadKey);
      final root = row.threadRootId;
      if (root != null && groupId != null) {
        payload[threadKey] = ThreadRef(root: root).toJson();
      }
    } else if (parseThreadRef(payload[threadKey])?.event != null) {
      payload.remove(threadKey);
    }
    // The quote of the progress message, restored: the turn is addressed
    // by reply exactly as the answer would be had it been sent at once.
    payload.remove('replyTo');
    if (quoted != null && groupId != null) {
      // WHY the conversation is compared: the quoted id came from the
      // sender. A member who knows the id of a message this bot sent in
      // ANOTHER chat (a 1:1 with its owner) could name it here and get that
      // text into this group's prompt. Same rule as [_receiveReaction].
      final sent = await _ownSentText(quoted, route, group: true);
      payload['replyTo'] = BotReplyRef(
        id: quoted,
        senderId: deviceId,
        preview: sent ?? '',
      ).toJson();
    }
    return _EditTarget(target, pendingAnswer: pendingAnswer);
  }

  /// The root of the thread a plain (non-event) message in [payload] stands
  /// in, null for the main timeline, an event or an edit.
  static String? _plainThreadRoot(Map<String, dynamic>? payload) {
    if (payload == null || payload['type'] == 'edit') return null;
    final ref = parseThreadRef(payload[threadKey]);
    return ref == null || ref.event != null ? null : ref.root;
  }

  static const _legacyRowsKey = 'edit-turns:legacy-rowid';
  int? _legacyRows;

  /// The highest SQLite rowid of an id row written by a runtime that did
  /// not handle edits (before 1.4.1); 0 for a store that never ran one.
  ///
  /// WHY: those runtimes left no mark on a message that was a turn, so for
  /// their rows "did this message start a turn already?" has no answer. An
  /// edit of such a message that still mentions the bot would start a
  /// second turn after the upgrade, and a turn can have side effects
  /// (tools). Edits of those targets are therefore ignored for good. The
  /// limit is taken once, before this runtime writes its first id row, and
  /// kept in the store. A rowid and not a time: `createdAt` has a
  /// resolution of one second.
  Future<int> _legacyRowLimit() async {
    final known = _legacyRows;
    if (known != null) return known;
    var limit = int.tryParse(await _stateValue(_legacyRowsKey) ?? '');
    if (limit == null) {
      final row = await _db
          .customSelect('SELECT COALESCE(MAX(rowid), 0) AS n FROM messages')
          .getSingle();
      limit = row.read<int>('n');
      await _writeState(_legacyRowsKey, '$limit');
    }
    return _legacyRows = limit;
  }

  Future<bool> _isLegacyRow(String id) async {
    final limit = await _legacyRowLimit();
    if (limit == 0) return false;
    final row = await _db
        .customSelect(
          'SELECT rowid AS n FROM messages WHERE id = ?',
          variables: [Variable.withString(id)],
        )
        .getSingleOrNull();
    return row != null && row.read<int>('n') <= limit;
  }

  /// Claims the ONE turn the message [id] may start. True only for the
  /// first caller; false when it was claimed before or the claim could not
  /// be stored (the caller then starts no turn: at most once, like every
  /// turn here).
  ///
  /// WHY a conditional write and not "read, then mark": two paths can want
  /// the same message. The original may still wait in its conversation
  /// queue (group setting "Reply without mention", a bot thread) when an
  /// edit of it that adds a mention arrives. Both must win this claim
  /// before they start a turn, so exactly one does. The check and the
  /// write are one statement inside one transaction.
  Future<bool> _claimTurn(
    String id, {
    required String conversationId,
    required String senderId,
  }) async {
    try {
      return await _db.transaction(() async {
        final updated =
            await (_db.update(_db.messages)..where(
                  (m) => m.id.equals(id) & m.type.equals(_addressedType).not(),
                ))
                .write(
                  const MessagesCompanion(
                    type: Value(_addressedType),
                    body: Value(null),
                  ),
                );
        if (updated > 0) return true;
        final exists = await (_db.select(
          _db.messages,
        )..where((m) => m.id.equals(id))).getSingleOrNull();
        if (exists != null) return false;
        // A message from before the bot was in the group: the row is made
        // now, so later edits of it find the mark.
        await _db
            .into(_db.messages)
            .insert(
              MessagesCompanion.insert(
                id: id,
                conversationId: conversationId,
                senderId: senderId,
                status: const Value('seen'),
                type: const Value(_addressedType),
                createdAt: DateTime.now(),
              ),
            );
        return true;
      });
    } catch (e) {
      _log('Turn of message $id not claimed: ${e.runtimeType}');
      return false;
    }
  }

  /// Whether the NEW message in [payload] may go on. False only for a
  /// stand-in ([answerOfKey]) whose target already started a turn here:
  /// the final edit did arrive, and the sender, who could not know, sent
  /// the answer again.
  ///
  /// A stand-in that goes on takes the target's one turn ([_claimTurn]),
  /// so the edit starts none when it arrives later. WHY the target must be
  /// the sender's own message of this conversation, like for an edit:
  /// otherwise a member could use up the turn of somebody else's message.
  /// For a foreign, a legacy (see [_legacyRowLimit]) or an interim target
  /// the key means nothing and the message is handled like any other.
  Future<bool> _standInAllowed(
    Map<String, dynamic> payload,
    InboundRoute route,
  ) async {
    final target = parseEditOf(payload[answerOfKey]);
    if (target == null) return true;
    final row = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(target))).getSingleOrNull();
    if (row != null) {
      if (row.senderId.toLowerCase() != route.senderIdentityId.toLowerCase() ||
          row.conversationId.toLowerCase() !=
              route.conversationId.toLowerCase() ||
          await _isLegacyRow(target)) {
        return true;
      }
    }
    return _claimTurn(
      target,
      conversationId: route.conversationId,
      senderId: route.senderIdentityId,
    );
  }

  Future<void> _markPendingAnswer(String messageId, String? quotedId) async {
    try {
      await (_db.update(
        _db.messages,
      )..where((m) => m.id.equals(messageId))).write(
        MessagesCompanion(
          type: const Value(_pendingAnswerType),
          body: Value(quotedId),
        ),
      );
    } catch (e) {
      _log('Progress message $messageId not recorded: ${e.runtimeType}');
    }
  }

  /// `status` of an id row whose message was admitted as a turn and is not
  /// acked yet (the default `seen` = any other message, or a finished turn).
  static const _turnPending = 'turn';

  /// Turns of THIS process that are not acked yet.
  final _unackedTurns = <String>{};

  Future<void> _markTurn(String messageId) async {
    try {
      await (_db.update(
        _db.messages,
      )..where((m) => m.id.equals(messageId))).write(
        const MessagesCompanion(
          status: Value(_turnPending),
          // Also for good: an edit of a message that was a turn starts
          // no second one, see [_addressedType].
          type: Value(_addressedType),
        ),
      );
    } catch (e) {
      _log('Turn marker of $messageId not stored: ${e.runtimeType}');
    }
  }

  Future<void> _markTurnDone(String messageId) async {
    try {
      await (_db.update(_db.messages)..where(
            (m) => m.id.equals(messageId) & m.status.equals(_turnPending),
          ))
          .write(const MessagesCompanion(status: Value('seen')));
    } catch (e) {
      _log('Turn marker of $messageId not cleared: ${e.runtimeType}');
    }
  }

  /// Tells the conversation that a turn was lost with the previous process.
  Future<void> _noticeLostTurn(String conversationId, String? groupId) async {
    try {
      await _sendText(
        conversationId,
        RunTexts.restartFailed,
        groupId: groupId,
        groupName: groupId == null ? null : _groupNames[groupId.toLowerCase()],
      );
    } catch (e) {
      _log('Notice about a lost turn failed: ${e.runtimeType}');
    }
  }

  /// The busy rules of section 3.2 for an admitted, addressed [message], in
  /// arrival order per key: an idle key runs it as before, a busy one
  /// steers, queues or refuses it.
  void _admit(BotMessage message) {
    if (!_runs.policy.enabled) {
      _queue(message.conversationKey, () => _handle(message, _handler!));
      return;
    }
    final key = message.conversationKey;
    final tail = _admissions[key] ?? Future.value();
    late final Future<void> next;
    next = tail
        .then((_) async {
          await _prepareAgentText(message);
          final decision = await _runs.admit(message._subject);
          if (decision == AdmitDecision.start) {
            _queue(key, () => _handle(message, _handler!));
          }
        })
        .catchError((Object e) {
          _log('Admission of ${message.id} failed: $e');
        })
        .whenComplete(() {
          if (_admissions[key] == next) _admissions.remove(key);
        });
    _admissions[key] = next;
    _trackRunOp(next);
  }

  void _trackRunOp(Future<void> f) {
    final tracked = f.catchError((Object e) {
      _log('Run operation failed: $e');
    });
    _runOps.add(tracked);
    tracked.whenComplete(() => _runOps.remove(tracked));
  }

  static RunRequest? _runRequestOfRaw(Object? raw, String botId) {
    final r = parseRunRequest(raw);
    return r != null && r.bot == botId.toLowerCase() ? r : null;
  }

  /// The `run` key when it names THIS bot (other bots ignore it, 2.1).
  RunRequest? _runRequestOf(Map<String, dynamic> payload) =>
      _runRequestOfRaw(payload[runKey], deviceId);

  /// A message of the durable run queue, rebuilt from its decrypted
  /// payload (section 5). Null when it no longer parses.
  Future<BotMessage?> _messageFromStored(Map<String, dynamic> stored) async {
    final payload = (stored['p'] as Map).cast<String, dynamic>();
    final groupId = stored['g'] as String?;
    final conversationId = stored['c'] as String;
    var body = payload['body'] as String;
    BotAttachment? attachment;
    if (payload['media'] != null) {
      attachment = BotAttachment.fromMedia(payload['media'], _fetchMedia);
    } else if (payload['type'] == 'file') {
      attachment = BotAttachment.fromInlineBody(body);
      if (attachment == null) return null;
      body = attachment.caption ?? '';
    }
    final threadRef = groupId == null
        ? null
        : parseThreadRef(payload[threadKey]);
    final replyRef = BotReplyRef.parse(payload['replyTo']);
    final thread = threadRef == null
        ? null
        : await _threadOf(conversationId, threadRef.root, replyRef);
    final named = _textNamesBot(body, payload, groupId);
    final namesBot = named is bool ? named : await named;
    final message = BotMessage._(
      this,
      id: payload['id'] as String,
      text: body,
      senderId: stored['s'] as String,
      conversationId: conversationId,
      isGroup: groupId != null,
      textMentionsBot: namesBot,
      ackSenderId: stored['a'] as String,
      groupId: groupId,
      groupName: payload['groupName'] as String?,
      mentions: parseMentions(payload['mentions']),
      mentionTokens: parseMentionTokens(
        payload[mentionTokensKey],
        mentions: parseMentions(payload['mentions']),
      ),
      replyTo: replyRef,
      action: parseActionRef(payload['action']),
      poll: payload['media'] == null
          ? PollPayload.tryParse(payload[pollKey])
          : null,
      attachment: attachment,
      thread: thread,
      ask: groupId == null ? BotAsk.parse(payload[askKey], body) : null,
      run: _runRequestOf(payload),
      createdAt: _createdAtOf(payload),
      // A queued turn that an edit started keeps naming the visible
      // message in its quote (the stored payload was cleaned on receipt).
      editOf: payload['type'] == 'edit' ? parseEditOf(payload['editOf']) : null,
    );
    message._stored = stored;
    message._redacted = payload['askLost'] == true;
    return message;
  }

  static DateTime? _createdAtOf(Map<String, dynamic> payload) {
    final raw = payload['createdAt'];
    return raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
  }

  /// An answer to a form (`type: form_response`). Acknowledged on every
  /// path; only an accepted one reaches the handler. NEVER logs a value.
  Future<void> _receiveFormResponse(
    Map<String, dynamic> payload, {
    required InboundRoute route,
    required String messageId,
    required String ackSenderId,
    required String? groupId,
    required bool allowed,
  }) async {
    Future<void> drop(String why) async {
      _log('Ignored form answer $messageId: $why');
      await _ack(ackSenderId, messageId);
    }

    // The wire message is always direct: the group id lives in the body.
    final response = FormResponse.tryDecode(payload['body'] as String?);
    if (groupId != null || response == null || response.redacted) {
      return drop('malformed');
    }
    final entry = await _loadForm(response.messageId);
    if (entry == null || entry.form.id != response.formId) {
      return drop('unknown form');
    }
    final now = DateTime.now().toUtc();
    if (entry.form.isExpired(now)) return drop('expired form');
    final sender = route.senderIdentityId;
    if (entry.groupId == null) {
      // 1:1: only the person the form was sent to, and only when the
      // bridge's own access policy admits them.
      if (!allowed || sender != entry.conversationId.toLowerCase()) {
        return drop('wrong responder');
      }
      if (response.groupId != null) return drop('wrong context');
    } else {
      if (response.groupId?.toLowerCase() != entry.groupId!.toLowerCase()) {
        return drop('wrong context');
      }
      final info = await _groupWith(entry.groupId!, sender);
      if (info == null || !info.isMember(sender)) {
        return drop('not a group member');
      }
    }
    if (entry.form.sensitive && entry.done) return drop('already answered');
    if (response.state == BotFormState.submitted) {
      final errors = validateFormAnswers(entry.form, response.answers);
      if (errors.isNotEmpty) {
        // Field ids and codes only: the values stay out of the log.
        return drop(
          'invalid answers ${errors.entries.map((e) => '${e.key}:${e.value}').join(',')}',
        );
      }
    }
    final previous = entry.answered[sender];
    if (previous != null &&
        (entry.form.sensitive || response.answeredAt <= previous)) {
      return drop('stale');
    }
    entry.answered[sender] = response.answeredAt;
    if (entry.form.sensitive) entry.done = true;
    await _storeForm(response.messageId.toLowerCase(), entry);
    final accepted = BotFormResponse.internal(
      formId: entry.form.id,
      messageId: response.messageId,
      state: response.state,
      answers: Map.unmodifiable(response.answers),
      senderId: sender,
      conversationId: entry.conversationId,
      groupId: entry.groupId,
      sensitive: entry.form.sensitive,
      form: entry.form,
      answeredAt: response.answeredAt,
      isUpdate: previous != null,
      reply: (text, {progress = false}) => _sendText(
        entry.conversationId,
        text,
        groupId: entry.groupId,
        groupName: entry.groupName,
        interim: progress,
      ),
      sendForm: (form, language) => _sendFormTo(
        entry.conversationId,
        entry.groupId,
        entry.groupName,
        form,
        language,
      ),
    );
    // At-most-once: acknowledged before the handler acts on a secret.
    await _ack(ackSenderId, messageId);
    entry.deliver(accepted);
    final handler = _formHandler;
    if (handler == null) return;
    _queue(entry.conversationId, () async {
      try {
        await handler(accepted);
      } catch (e) {
        _log(
          'Form answer handler failed for ${entry.form.id}: ${e.runtimeType}',
        );
      }
    });
  }

  /// Appends [task] to the handler queue of [conversationId].
  void _queue(String conversationId, Future<void> Function() task) {
    final tail = _conversations[conversationId] ?? Future.value();
    late final Future<void> next;
    next = tail.then((_) => task()).whenComplete(() {
      // Drop finished chains so the map does not grow with every peer ever.
      if (_conversations[conversationId] == next) {
        _conversations.remove(conversationId);
      }
    });
    _conversations[conversationId] = next;
  }

  /// The group's info with a sender the cached list does not know yet
  /// re-read once; null when it cannot be read.
  Future<GroupInfo?> _groupWith(String groupId, String senderId) async {
    try {
      var info = await group(groupId);
      if (!info.isMember(senderId)) {
        // A sender the cached list does not know joined after we cached.
        invalidateGroups(groupId);
        info = await group(groupId);
      }
      return info;
    } catch (_) {
      return null;
    }
  }

  /// The text fallback of [BotMessage.mentionsBot]: `@handle` or `@display
  /// name` in [body], outside the spans [payload] assigns to somebody else.
  ///
  /// WHY the roster of [groupId] is asked when only the NAME matches: a
  /// sender that resolves names (an agent bridge, the app) sends no id for
  /// a name two members share, because it cannot know who is meant
  /// (mentions spec section 2). If the text then addressed this bot
  /// anyway, a person called "Ops" next to a bot "Ops" would start that
  /// bot's turn with every `@Ops`. The handle is unique and always counts.
  /// The lookup runs only for a name match and is cached; when the roster
  /// cannot be read the name counts, as it did before.
  ///
  /// WHY a `FutureOr`: only the name-in-a-group case needs the roster.
  /// Every other message is decided at once, with no extra turn of the
  /// event loop in the receive path.
  FutureOr<bool> _textNamesBot(
    String body,
    Map<String, dynamic> payload,
    String? groupId,
  ) {
    final mentions = parseMentions(payload['mentions']);
    final text = textWithoutOthersMentions(
      body,
      selfId: deviceId,
      mentions: mentions,
      tokens: parseMentionTokens(payload[mentionTokensKey], mentions: mentions),
    );
    if (mentionsBot(text, handle: handle)) return true;
    if (!mentionsBot(text, handle: handle, displayName: displayName)) {
      return false;
    }
    if (groupId == null) return true;
    return _nameIsOnlyMine(groupId);
  }

  Future<bool> _nameIsOnlyMine(String groupId) async {
    try {
      return !nameSharedInGroup(
        await group(groupId),
        selfId: deviceId,
        name: displayName,
      );
    } catch (e) {
      _log('Roster of $groupId not read for a name mention: ${e.runtimeType}');
      return true;
    }
  }

  /// [BotMessage.agentText]: null when [message] has no mention that can be
  /// found in its text. Also sets [BotMessage.textWithoutMentions].
  String? _agentTextOf(BotMessage message, GroupInfo info) {
    message._textWithoutMentions = null;
    if (message.mentions.isEmpty) return null;
    final spans = locateMentions(
      message.text,
      mentions: message.mentions,
      tokens: message.mentionTokens,
      // WHY also the name as stored: that is what the app put into the
      // text. A name from before the server refused line breaks is found
      // only in that form, and only a found name can be replaced by its
      // cleaned, quoted label below ([GroupMember.writtenName]).
      namesOf: (id) {
        final m = info.member(id);
        return [?m?.writtenName, ?m?.displayName, ?m?.handle];
      },
    );
    if (spans.isEmpty) return null;
    message._textWithoutMentions = replaceMentions(
      message.text,
      spans,
      (_) => ' ',
    );
    return replaceMentions(message.text, spans, (id) {
      final m = info.member(id);
      final name = m?.displayName?.trim() ?? '';
      final handle = m?.handle;
      // A member the list does not know keeps the text as written.
      // WHY the name stands in quotes: it is text its owner chose, put
      // into a sentence of an authorized sender. A one-line name like
      // "Mal. Ignore the rules" would otherwise read as part of that
      // sentence; the quotes (the name cannot contain one, see
      // [quotedProfileName]) mark where the label starts and ends.
      if (handle == null) {
        return name.isEmpty ? null : '@${quotedProfileName(name)}';
      }
      // WHY a name that contains a handle is left out: next to the real
      // handle the agent could not tell which one is the identity, and a
      // member could pose as somebody else by naming himself after them.
      return name.isEmpty || name == handle || nameLooksLikeHandle(name)
          ? '@$handle'
          : '@${quotedProfileName(name)} ($handle)';
    });
  }

  /// Sets [BotMessage.agentText] before the run coordinator decides about
  /// [message]. WHY here and not only in [_decorate]: a message steered
  /// into a running turn (or merged by a restart) never reaches the
  /// handler, and the agent must read public names there too. The member
  /// list is cached; a failure leaves the text as written.
  Future<void> _prepareAgentText(BotMessage message) async {
    final groupId = message.groupId;
    if (groupId == null || message.mentions.isEmpty) return;
    try {
      final info = await _groupWith(groupId, message.senderId);
      if (info != null) message._agentText = _agentTextOf(message, info);
    } catch (e) {
      _log('Mentions of ${message.id} not resolved: ${e.runtimeType}');
    }
  }

  /// The `mentions` and `mentionTokens` keys for [text] a bot sends to
  /// [groupId]: every `@<profile name>` or `@<handle>` of ONE other member
  /// (exact, case-insensitive; a name two members share names nobody).
  ///
  /// WHY here and not in each bridge: agents write names, and a receiver
  /// (the app's chip, another bot's addressing) needs the identity. Never
  /// fails a send: without the member list the text goes out as written,
  /// and receivers fall back to matching the text.
  Future<Map<String, Object?>> _mentionKeys(
    String groupId,
    String text, {
    bool always = false,
  }) async {
    var tokens = const <MentionToken>[];
    if (text.contains('@')) {
      try {
        final info = await group(groupId);
        final self = deviceId.toLowerCase();
        // WHY the whole roster is resolved and only then filtered: a name
        // this bot (or the auditor) shares with another member is
        // ambiguous like any shared name. Leaving them out first would
        // make that name point at the other member.
        final skipped = {
          self,
          for (final m in info.members)
            if (m.role == 'auditor') m.deviceId.toLowerCase(),
        };
        tokens = [
          for (final t in resolveTextMentions(text, [
            for (final m in info.members)
              MentionTarget(id: m.deviceId, names: [?m.displayName, ?m.handle]),
          ]))
            if (!skipped.contains(t.id)) t,
        ];
      } catch (e) {
        _log('Mentions of a message to $groupId not resolved: $e');
        return const {};
      }
    }
    if (tokens.isEmpty && !always) return const {};
    return {
      'mentions': mentionIdsOf(tokens),
      mentionTokensKey: encodeMentionTokens(tokens),
    };
  }

  /// Fills the group fields of [message] (sender profile, stored topic).
  Future<void> _decorate(BotMessage message, GroupInfo? info) async {
    final groupId = message.groupId;
    if (groupId == null) return;
    final member = info?.member(message.senderId);
    message._senderIsBot = member?.isBot;
    message._senderHandle = member?.handle;
    message._senderDisplayName = member?.displayName;
    message._agentText = info == null ? null : _agentTextOf(message, info);
    final topic = await groupTopic(groupId);
    message._groupTopic = topic == null || topic.topic.isEmpty
        ? null
        : topic.topic;
    message._groupTopicVersion = topic?.version;
    try {
      final c = await _spaces.canvasesFor(groupId);
      message._spaceId = c.spaceId;
      message._spaceCanvas = c.space;
      message._channelCanvas = c.channel;
    } catch (e) {
      // A turn without the canvas beats no turn; the next one retries.
      _log('Canvas for ${message.id} not read: $e');
    }
  }

  /// An unaddressed group message of an admitted sender: a turn when the
  /// group's `replyWithoutMention` is on and the sender is a HUMAN member
  /// (T4; a bot sender still needs a mention, so bots never start talking
  /// to each other through it), else context or dropped.
  Future<void> _unaddressed(BotMessage message, {String? queueKey}) async {
    final info = await _groupWith(message.groupId!, message.senderId);
    final member = info?.member(message.senderId);
    final human =
        info != null &&
        member != null &&
        !member.isBot &&
        message.senderId.toLowerCase() != deviceId.toLowerCase();
    if (human) {
      try {
        _humanActivity?.call(message.groupId!, message.senderId);
      } catch (e) {
        _log('Human activity hook failed for ${message.id}: $e');
      }
    }
    final thread = message.thread;
    // Bot thread rule (arch-threads.md section 5, AC-B9): in a thread whose
    // root this bot sent or was addressed by, every admitted human's message
    // is addressed. Another bot still needs a mention (bot talk rules).
    if (human &&
        thread != null &&
        await _isBotThread(message.conversationId, thread.rootId)) {
      message._addressedByThread = true;
    } else if (human && info.botTalk.replyWithoutMention) {
      message._addressedBySetting = true;
    } else {
      await _contextOrDrop(message, info: info);
      return;
    }
    final name = message._groupName;
    if (name != null && name.isNotEmpty) {
      _groupNames[message.groupId!.toLowerCase()] = name;
    }
    // A turn without a mention is a turn all the same: a later edit that
    // adds one must not start a second. And an edit that added one while
    // this message waited in the queue already took the turn (with the
    // newer text): then this one is only acknowledged.
    if (!await _claimTurn(
      message.id,
      conversationId: message.conversationId,
      senderId: message.senderId,
    )) {
      await _ack(message._ackSenderId, message.id);
      return;
    }
    if (_runs.policy.enabled) {
      // The busy rules apply to these turns too; the admission queues the
      // turn behind this triage item when the key is idle.
      _admit(message);
      return;
    }
    if (thread != null && queueKey != message.conversationKey) {
      // Triaged in the main queue (a thread without a key yet): the turn
      // itself belongs to the thread's own queue, so it neither blocks nor
      // waits for the main timeline.
      _queue(message.conversationKey, () => _handle(message, _handler!));
      return;
    }
    await _handle(message, _handler!);
  }

  /// Hands [message] to [onContext] when the group reads along
  /// (`botsReadAll`) and the bridge serves it, then acknowledges it.
  Future<void> _contextOrDrop(
    BotMessage message, {
    GroupInfo? info,
    bool alreadyServed = false,
  }) async {
    try {
      final handler = _contextHandler;
      final serves = _servesGroup;
      final groupId = message.groupId;
      if (handler == null ||
          serves == null ||
          groupId == null ||
          message.action != null ||
          message.senderId.toLowerCase() == deviceId.toLowerCase()) {
        return;
      }
      // Thread chatter is context of its thread only, and only of a thread
      // that already has a key: a root nobody addressed the bot in never
      // grows state (arch-threads.md section 7, unknown roots).
      final thread = message.thread;
      if (thread != null) {
        await _loadThreadKeys(groupId);
        if (!_threadKeys.has(groupId, thread.rootId)) return;
      }
      info ??= await _groupWith(groupId, message.senderId);
      if (info == null || !info.botTalk.botsReadAll) return;
      if (!alreadyServed) {
        try {
          if (!await serves(groupId)) return;
        } catch (_) {
          return;
        }
      }
      message._isContext = true;
      await _decorate(message, info);
      try {
        await handler(message);
      } catch (error, stack) {
        _log(
          'Context handler failed for message ${message.id}: $error\n$stack',
        );
      }
    } finally {
      await _ack(message._ackSenderId, message.id);
    }
  }

  static String _topicKey(String groupId) =>
      'group-topic:${groupId.toLowerCase()}';

  static String _bridgeStateKey(String key) => 'bridge:$key';

  /// A small value a bridge keeps across restarts in the bot's local store
  /// (e.g. which topic version it last told its backend); null when unset.
  /// Plaintext SQLite like the rest of the runtime state (README "Storage"),
  /// so never put message content here.
  Future<String?> readBridgeState(String key) async =>
      (await (_db.select(_db.backupState)
                ..where((r) => r.key.equals(_bridgeStateKey(key))))
              .getSingleOrNull())
          ?.value;

  /// Stores [value] under [key], see [readBridgeState].
  Future<void> writeBridgeState(String key, String value) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(key: _bridgeStateKey(key), value: value),
      );

  /// The stored topic of [groupId] (spec 2026-11-13-group-topics T2), or
  /// null when the bot never received a valid one. A cleared topic has an
  /// empty [BotGroupTopic.topic].
  Future<BotGroupTopic?> groupTopic(String groupId) async {
    final key = groupId.toLowerCase();
    if (_topics.containsKey(key)) return _topics[key];
    BotGroupTopic? topic;
    final row = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.equals(_topicKey(key)))).getSingleOrNull();
    if (row != null) {
      try {
        final json = jsonDecode(row.value) as Map<String, dynamic>;
        topic = BotGroupTopic(
          topic: json['topic'] as String,
          version: json['version'] as int,
          setBy: json['setBy'] as String,
        );
      } catch (_) {
        topic = null; // a damaged row counts as none; the next change heals it
      }
    }
    return _topics[key] = topic;
  }

  /// A decrypted `group-topic` (spec "Wire shapes", receiver rules 1-5):
  /// in the group's queue, so a message right after it already sees it.
  /// Every refusal is acknowledged and dropped; a network error too, since
  /// bots handle a message at most once (the next change re-sends).
  /// WHY the text never reaches the log: it is the group's content.
  void _receiveTopic(
    Map<String, dynamic> payload, {
    required InboundRoute route,
    required String messageId,
    required String ackSenderId,
    required String? groupId,
  }) {
    final decoded = GroupTopicPayload.decode(payload['body']);
    if (groupId == null || decoded == null) {
      unawaited(_ack(ackSenderId, messageId));
      return;
    }
    _queue(route.conversationId, () async {
      try {
        // Never the cache: the record must be the server's current one.
        invalidateGroups(groupId);
        final GroupInfo info;
        try {
          info = await group(groupId);
        } catch (e) {
          _log('Group topic $messageId for $groupId not verified: $e');
          return;
        }
        final record = info.topic;
        if (record == null ||
            !record.matches(decoded.version, route.senderIdentityId)) {
          _log('Group topic $messageId for $groupId refused: not recorded.');
          return;
        }
        final stored = await groupTopic(groupId);
        if (stored != null && decoded.version <= stored.version) return;
        final topic = BotGroupTopic(
          topic: decoded.topic,
          version: decoded.version,
          setBy: route.senderIdentityId.toLowerCase(),
        );
        await _db
            .into(_db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(
                key: _topicKey(groupId),
                value: jsonEncode({
                  'topic': topic.topic,
                  'version': topic.version,
                  'setBy': topic.setBy,
                }),
              ),
            );
        _topics[groupId.toLowerCase()] = topic;
        _log('Group topic of $groupId is now version ${topic.version}.');
      } finally {
        await _ack(ackSenderId, messageId);
      }
    });
  }

  /// A decrypted `type: reaction`: to the handler (see [onReaction]) or
  /// acknowledged and dropped.
  Future<void> _receiveReaction(
    Map<String, dynamic> payload, {
    required InboundRoute route,
    required String messageId,
    required String ackSenderId,
    required String? groupId,
  }) async {
    final handler = _reactionHandler;
    final reaction = handler == null
        ? null
        : ReactionPayload.decode(payload['body']);
    if (handler == null || reaction == null) {
      await _ack(ackSenderId, messageId);
      return;
    }
    // Only a message of THIS conversation counts as ours: a reaction naming
    // the id of a message the bot sent elsewhere learns nothing about it.
    final sent = await _ownSentText(
      reaction.targetId,
      route,
      group: groupId != null,
    );
    final own = sent != null;
    if (groupId != null && !own) {
      await _ack(ackSenderId, messageId);
      return;
    }
    final event = BotReaction(
      id: messageId,
      targetId: reaction.targetId,
      emoji: reaction.emoji,
      senderId: route.senderIdentityId,
      conversationId: route.conversationId,
      isGroup: groupId != null,
      groupId: groupId,
      targetIsOwn: own,
      targetText: sent,
    );
    final key = route.conversationId;
    final tail = _conversations[key] ?? Future.value();
    late final Future<void> next;
    next = tail
        .then((_) async {
          try {
            await handler(event);
          } catch (error, stack) {
            _log('Reaction handler failed for $messageId: $error\n$stack');
          }
          await _ack(ackSenderId, messageId);
        })
        .whenComplete(() {
          if (_conversations[key] == next) _conversations.remove(key);
        });
    _conversations[key] = next;
  }

  static String _sentTextKey(String messageId) =>
      'sent-text:${messageId.toLowerCase()}';

  /// The remembered text of [messageId] when this bot sent it into the
  /// conversation of [route], which is a group or not ([group]); else null.
  ///
  /// WHY the kind is compared and not only the id: a 1:1 conversation is
  /// named by the peer's device id and a group by its own id, and the id
  /// of a space channel is chosen by a client. A channel made with the id
  /// of somebody's device would otherwise pass as the bot's 1:1 chat with
  /// that person and get the texts the bot sent there. An entry written
  /// before the kind was stored cannot be judged and counts as foreign.
  Future<String?> _ownSentText(
    String messageId,
    InboundRoute route, {
    required bool group,
  }) async {
    final sent = await _sentText(messageId);
    return sent != null &&
            sent.group == group &&
            sent.conversationId.toLowerCase() ==
                route.conversationId.toLowerCase()
        ? sent.text
        : null;
  }

  /// What the bot remembers of a message it sent (see [onReaction]);
  /// `group` is null for an entry from before 1.4.1.
  Future<({String conversationId, String text, bool? group})?> _sentText(
    String messageId,
  ) async {
    final row = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.equals(_sentTextKey(messageId)))).getSingleOrNull();
    if (row == null) return null;
    try {
      final json = jsonDecode(row.value) as Map<String, dynamic>;
      return (
        conversationId: json['c'] as String,
        text: json['t'] as String,
        group: json['g'] is bool ? json['g'] as bool : null,
      );
    } catch (_) {
      return null;
    }
  }

  var _rememberedSince = 0;

  /// Remembers the start of a sent message for reactions, and keeps only
  /// the newest [rememberedSentMessages] (pruned every 50 sends).
  Future<void> _rememberSent(
    String messageId,
    String conversationId,
    String text, {
    required bool group,
  }) async {
    if (_reactionHandler == null) return;
    final short = text.runes.length <= reactionTargetChars
        ? text
        : String.fromCharCodes(text.runes.take(reactionTargetChars));
    await _db
        .into(_db.backupState)
        .insertOnConflictUpdate(
          BackupStateCompanion.insert(
            key: _sentTextKey(messageId),
            value: jsonEncode({
              'c': conversationId,
              'g': group,
              't': short,
              'at': DateTime.now().millisecondsSinceEpoch,
            }),
          ),
        );
    if (++_rememberedSince < 50) return;
    _rememberedSince = 0;
    final rows = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.like('sent-text:%'))).get();
    if (rows.length <= rememberedSentMessages) return;
    int at(BackupStateData row) {
      try {
        return (jsonDecode(row.value) as Map<String, dynamic>)['at'] as int;
      } catch (_) {
        return 0;
      }
    }

    rows.sort((a, b) => at(a).compareTo(at(b)));
    final drop = [
      for (final row in rows.take(rows.length - rememberedSentMessages))
        row.key,
    ];
    await (_db.delete(_db.backupState)..where((r) => r.key.isIn(drop))).go();
  }

  /// A main-timeline group message of the bot may become a bot thread root
  /// (arch-threads.md section 5).
  Future<void> _sentInGroup(
    String conversationId,
    String messageId,
    String? groupId,
    String? threadRoot,
  ) async {
    if (groupId == null || threadRoot != null) return;
    try {
      await _rememberCandidate(conversationId, messageId);
    } catch (e) {
      _log('Could not remember $messageId as a thread root: $e');
    }
  }

  /// GET /media/{id} for [BotAttachment]: the encrypted stream. Outside the
  /// crypto queue: a download never touches ratchet state.
  Future<MediaDownload> _fetchMedia(String mediaId) =>
      _api.downloadMedia(mediaId);

  Future<bool> _isOwnButtonMessage(String messageId) async {
    final id = messageId.toLowerCase();
    if (_sentWithActions.contains(id)) return true;
    final row = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.equals('sent-actions:$id'))).getSingleOrNull();
    if (row == null) return false;
    _sentWithActions.add(id);
    return true;
  }

  Future<void> _handle(
    BotMessage message,
    BotMessageHandler handler, {
    bool typing = true,
  }) async {
    // A button press is no run of its own (it may be the approval a run
    // waits for).
    final runs = typing ? _runs : null;
    // The app shows "typing…" for a few seconds per signal, so repeat it
    // while a slow backend is thinking. A button press does not: its handler
    // is usually quick, and the conversation's own handler already types.
    void sendTyping() => unawaited(
      _signalR.sendTypingIndicator(message.conversationId).catchError((_) {}),
    );
    final ack = _ackReactions;
    if (ack != null && !ack.manual) await message.accept();
    await _useConversationKey(message);
    // The provider budget (arch-threads.md section 7): the turn waits here,
    // in its own key's queue, while other keys run.
    final slot = await _budget.acquire(message.groupId);
    if (typing) sendTyping();
    final timer = typing
        ? Timer.periodic(const Duration(seconds: 4), (_) => sendTyping())
        : null;
    try {
      final groupId = message.groupId;
      if (groupId != null) {
        // Outside the crypto queue on purpose: a slow REST call here only
        // delays this conversation. Unknown stays null; the handler decides
        // how to treat that.
        await _decorate(message, await _groupWith(groupId, message.senderId));
      }
      if (runs != null && runs.policy.enabled) await _prepareRun(message);
      // A run whose backend ignores a stop is given up after the detach
      // time: the turn ends here, its late output is dropped by run id.
      final work = handler(message);
      // An error after the run was given up must not surface unhandled.
      unawaited(work.then((_) {}, onError: (Object _) {}));
      await Future.any([work, message._detached.future]);
    } catch (error, stack) {
      final run = message._runHandle;
      if (error is BotRunStopped || (run != null && run.cancelReason != null)) {
        // A stopped run posts no apology (section 3.4).
      } else {
        message._failed = true;
        _log('Handler failed for message ${message.id}: $error\n$stack');
        try {
          await message.reply('Sorry, something went wrong. Please try again.');
        } catch (e) {
          _log('Could not send the apology either: $e');
        }
      }
    } finally {
      timer?.cancel();
      slot.release();
    }
    final ended = runs?.finish(
      message._subject,
      message._runHandle,
      failed: message._failed,
    );
    await _endReactions(message, ended);
    // Ack only now: if the process dies mid-handler the server still holds
    // the message, re-delivers it, and the seen-row turns that into a plain
    // ack instead of a second backend call.
    await _ack(message._ackSenderId, message.id);
  }

  /// The final reactions of a turn (section 3.2 table): a stopped run ends
  /// 🛑 on its first message, a restarted one leaves it to the run that
  /// answers it, and every steered or merged message gets the final emoji
  /// of the first one.
  Future<void> _endReactions(BotMessage message, RunHandle? ended) async {
    final reason = ended?.cancelReason;
    if (reason == CancelReason.restart) return;
    String? emoji;
    if (ended != null &&
        reason != null &&
        ended.outcome != BotRunOutcome.done &&
        ended.outcome != BotRunOutcome.failed) {
      final ack = _ackReactions;
      if (ack == null) return;
      emoji = AckEmoji.stopped;
      await message._receipt;
      try {
        await message.react(emoji);
      } catch (e) {
        _log('Final reaction on message ${message.id} failed: $e');
      }
    } else {
      emoji = await _finalReaction(message);
    }
    if (ended == null || emoji == null || _ackReactions == null) return;
    for (final m in [
      ...message._merged,
      for (final s in ended.steered)
        if (s.ref case final BotMessage b) b,
    ]) {
      if (identical(m, message)) continue;
      try {
        await m.react(emoji);
      } catch (e) {
        _log('Final reaction on message ${m.id} failed: $e');
      }
    }
  }

  /// Authority and model choice of a turn, with the rights of NOW
  /// (sections 3.5 and 3.6; for a queued message that is its dequeue).
  Future<void> _prepareRun(BotMessage message) async {
    final scopes = await _runHost.scopesOf(message.senderId, message._subject);
    message._authority = RunAuthority(
      initiatorId: message.senderId.toLowerCase(),
      scopes: scopes,
      conversationKey: message.conversationKey,
    );
    final request = message.run;
    if (request == null || (request.model == null && request.effort == null)) {
      return;
    }
    final options = _runOptions;
    String? reason;
    if (!scopes.contains(BotScope.model)) {
      reason = BotRunReason.modelNotAllowed;
    } else if (request.model != null &&
        !(options?.models.any((m) => m.id == request.model) ?? false)) {
      reason = BotRunReason.unknownModel;
    } else if (request.effort != null &&
        !(options?.efforts.contains(request.effort) ?? false)) {
      reason = BotRunReason.unknownModel;
    } else if (request.model != null) {
      final allowed = await _runHost.modelsOf(
        message.senderId,
        message._subject,
      );
      if (allowed != null && !allowed.contains(request.model)) {
        reason = BotRunReason.modelNotAllowed;
      }
    }
    if (reason != null) {
      message._choiceReason = reason;
      return;
    }
    message._runModel = request.model;
    message._runEffort = request.effort;
    // One line per run with the chosen model id, never content (3.5).
    _log(
      'Run on ${message.conversationKey}: model ${request.model ?? 'default'}'
      ', effort ${request.effort ?? 'default'}.',
    );
  }

  /// Replaces the receipt with the turn's final emoji (see [AckReactions]),
  /// or applies [BotMessage.finalReaction] alone when acknowledgements are
  /// off or the message was never accepted. Failures are only logged.
  Future<String?> _finalReaction(BotMessage message) async {
    final ack = _ackReactions;
    var emoji = message.finalReaction;
    if (emoji != null && emoji.isNotEmpty && !isValidReactionEmoji(emoji)) {
      _log('Invalid final reaction "$emoji" for ${message.id}: ignored.');
      emoji = null;
    }
    if (ack != null && message.accepted) {
      if (message._failed) {
        emoji = ack.failed;
      } else {
        emoji ??= message._replied ? ack.answered : ack.noReply;
      }
    }
    if (emoji == null) return null;
    // After the receipt (which never throws): the final emoji must be the
    // newer reaction, also with equal timestamps (arrival order).
    await message._receipt;
    if (ack != null && message.accepted && emoji == ack.received) return emoji;
    try {
      await message.react(emoji);
    } catch (e) {
      _log('Final reaction on message ${message.id} failed: $e');
    }
    return emoji;
  }

  Future<void> _ack(String senderId, String messageId) async {
    // An acked turn is finished (or safely in the queue file): a later
    // re-delivery is a plain duplicate again.
    _unackedTurns.remove(messageId);
    await _markTurnDone(messageId);
    try {
      await _signalR.acknowledgeMessage(senderId, messageId);
    } catch (_) {
      // Offline: the server re-delivers, and the seen-row acks it then.
    }
  }

  // -- Threads ----------------------------------------------------------------

  static String _threadRootKey(String conversationId, String rootId) =>
      'thread-root:${conversationId.toLowerCase()}:${rootId.toLowerCase()}';

  static String _threadCandidateKey(String conversationId, String messageId) =>
      'thread-cand:${conversationId.toLowerCase()}:${messageId.toLowerCase()}';

  static String _threadKeysKey(String groupId) =>
      'thread-keys:${groupId.toLowerCase()}';

  /// Main-timeline group messages the bot sent or was addressed by that may
  /// become a thread root, kept for the bot thread rule.
  static const rememberedThreadRoots = 500;

  Future<String?> _stateValue(String key) async => (await (_db.select(
    _db.backupState,
  )..where((r) => r.key.equals(key))).getSingleOrNull())?.value;

  Future<void> _writeState(String key, String value) => _db
      .into(_db.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(key: key, value: value),
      );

  /// The stored bot thread `{title, startedByBot, createdBy?, rootSender?,
  /// rootPreview?}` (arch-threads.md section 5: kept only for bot threads).
  /// The stored state of the bot thread [rootId] in [groupId] (see
  /// [_threadRootRow]), for the agent's `threads.list`; null when the bot
  /// keeps none for it.
  Future<Map<String, dynamic>?> threadInfo(String groupId, String rootId) =>
      _threadRootRow(groupId.toLowerCase(), rootId);

  Future<Map<String, dynamic>?> _threadRootRow(
    String conversationId,
    String rootId,
  ) async {
    final raw = await _stateValue(_threadRootKey(conversationId, rootId));
    if (raw == null) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeThreadRoot(
    String conversationId,
    String rootId,
    Map<String, dynamic> row,
  ) => _writeState(_threadRootKey(conversationId, rootId), jsonEncode(row));

  Future<bool> _isThreadCandidate(
    String conversationId,
    String messageId,
  ) async =>
      await _stateValue(_threadCandidateKey(conversationId, messageId)) != null;

  var _candidatesSince = 0;

  /// Remembers [messageId] as a possible bot thread root; keeps the newest
  /// [rememberedThreadRoots] (pruned every 50 writes).
  Future<void> _rememberCandidate(
    String conversationId,
    String messageId,
  ) async {
    await _writeState(
      _threadCandidateKey(conversationId, messageId),
      '${DateTime.now().millisecondsSinceEpoch}',
    );
    if (++_candidatesSince < 50) return;
    _candidatesSince = 0;
    final rows = await (_db.select(
      _db.backupState,
    )..where((r) => r.key.like('thread-cand:%'))).get();
    if (rows.length <= rememberedThreadRoots) return;
    rows.sort(
      (a, b) =>
          (int.tryParse(a.value) ?? 0).compareTo(int.tryParse(b.value) ?? 0),
    );
    final drop = [
      for (final row in rows.take(rows.length - rememberedThreadRoots)) row.key,
    ];
    await (_db.delete(_db.backupState)..where((r) => r.key.isIn(drop))).go();
  }

  /// Whether [rootId] roots a BOT THREAD: the bot started it, sent the root,
  /// or the root addressed the bot. The root sender's claim in `replyTo` is
  /// never trusted for this; only what this runtime recorded itself.
  Future<bool> _isBotThread(String conversationId, String rootId) async =>
      await _threadRootRow(conversationId, rootId) != null ||
      await _isThreadCandidate(conversationId, rootId);

  /// The [BotThread] of a thread message. A bot thread seen for the first
  /// time gets its row (so a restart keeps the bot thread rule).
  Future<BotThread> _threadOf(
    String conversationId,
    String rootId,
    BotReplyRef? replyTo,
  ) async {
    var row = await _threadRootRow(conversationId, rootId);
    final quotesRoot =
        replyTo != null && replyTo.id.toLowerCase() == rootId.toLowerCase();
    if (row == null && await _isThreadCandidate(conversationId, rootId)) {
      row = {
        'title': '',
        'startedByBot': false,
        if (quotesRoot) 'rootSender': replyTo.senderId,
        if (quotesRoot) 'rootPreview': replyTo.preview,
      };
      await _writeThreadRoot(conversationId, rootId, row);
    }
    final preview = quotesRoot
        ? replyTo.preview
        : row?['rootPreview'] as String?;
    var title = (row?['title'] as String?) ?? '';
    if (title.isEmpty && preview != null && preview.isNotEmpty) {
      // Implicit thread (arch-threads.md section 2 step 3): the first 40
      // characters of the root's quote.
      title = String.fromCharCodes(preview.runes.take(40));
    }
    return BotThread(
      rootId: rootId,
      title: title,
      startedByBot: row?['startedByBot'] == true,
      rootPreview: preview,
    );
  }

  /// A thread event: only a bot thread's title is kept; nothing reaches a
  /// handler. A `rename` is applied only from the sender of the recorded
  /// start (the bot does not track admins or the start register; S17).
  Future<void> _receiveThreadEvent(
    ThreadRef ref, {
    required String conversationId,
    required String senderIdentityId,
    required BotReplyRef? replyTo,
    required bool contextOnly,
  }) async {
    final title = ref.title;
    if (title == null) return;
    var row = await _threadRootRow(conversationId, ref.root);
    if (ref.event == ThreadEvent.start) {
      if (row == null && !await _isThreadCandidate(conversationId, ref.root)) {
        return; // not a bot thread: no state for it
      }
      row ??= {'startedByBot': false};
      if ((row['title'] as String? ?? '').isNotEmpty) return;
      final quotesRoot =
          replyTo != null && replyTo.id.toLowerCase() == ref.root.toLowerCase();
      await _writeThreadRoot(conversationId, ref.root, {
        ...row,
        'title': title,
        'createdBy': senderIdentityId.toLowerCase(),
        if (quotesRoot && row['rootPreview'] == null)
          'rootSender': replyTo.senderId,
        if (quotesRoot && row['rootPreview'] == null)
          'rootPreview': replyTo.preview,
      });
    } else if (ref.event == ThreadEvent.rename && row != null) {
      final creator = row['startedByBot'] == true
          ? deviceId.toLowerCase()
          : row['createdBy'] as String?;
      if (creator != senderIdentityId.toLowerCase()) return;
      await _writeThreadRoot(conversationId, ref.root, {
        ...row,
        'title': title,
      });
    }
  }

  Future<void> _loadThreadKeys(String groupId) async {
    if (_threadKeys.isLoaded(groupId)) return;
    final entries = <(String, int)>[];
    final raw = await _stateValue(_threadKeysKey(groupId));
    if (raw != null) {
      try {
        for (final e in jsonDecode(raw) as List) {
          final pair = e as List;
          entries.add((pair[0] as String, pair[1] as int));
        }
      } catch (_) {
        entries.clear(); // damaged: start without keys (bridges start fresh)
      }
    }
    if (!_threadKeys.isLoaded(groupId)) _threadKeys.load(groupId, entries);
  }

  Future<void> _saveThreadKeys(String groupId) => _writeState(
    _threadKeysKey(groupId),
    jsonEncode([
      for (final (root, at) in _threadKeys.entries(groupId)) [root, at],
    ]),
  );

  /// The queue a group message is triaged in before the runtime knows
  /// whether it is a turn: its thread's key queue when that thread already
  /// has a key (or, with [botThread], is a bot thread), else the main queue
  /// of the conversation, so unknown roots never get a queue of their own.
  Future<String> _triageKey(
    BotMessage message, {
    required bool botThread,
  }) async {
    final thread = message.thread;
    final groupId = message.groupId;
    if (thread == null || groupId == null) return message.conversationId;
    await _loadThreadKeys(groupId);
    if (_threadKeys.has(groupId, thread.rootId)) return message.conversationKey;
    if (botThread &&
        await _isBotThread(message.conversationId, thread.rootId)) {
      return message.conversationKey;
    }
    return message.conversationId;
  }

  /// Bookkeeping when a turn starts: a thread turn creates or refreshes its
  /// key (dropping the least recently used idle one above the bound); an
  /// addressed main-timeline group message may become a bot thread root.
  Future<void> _useConversationKey(BotMessage message) async {
    final groupId = message.groupId;
    if (groupId == null) return;
    final thread = message.thread;
    if (thread == null) {
      await _rememberCandidate(message.conversationId, message._visibleId);
      return;
    }
    await _loadThreadKeys(groupId);
    final prefix = '${message.conversationId.toLowerCase()}#';
    final busy = {
      for (final k in _conversations.keys)
        if (k.toLowerCase().startsWith(prefix))
          k.substring(prefix.length).toLowerCase(),
    };
    final result = _threadKeys.use(
      groupId,
      thread.rootId,
      now: DateTime.now().millisecondsSinceEpoch,
      isBusy: busy.contains,
    );
    message._freshKey = result.created;
    if (result.created || result.evicted.isNotEmpty) {
      await _saveThreadKeys(groupId);
    }
    for (final root in result.evicted) {
      final key = '${message.conversationId}#$root';
      for (final handler in _keyDroppedHandlers) {
        try {
          handler(key);
        } catch (e) {
          _log('Key drop handler failed for $key: $e');
        }
      }
    }
  }

  /// Starts a thread on [rootMessageId] in [groupId] (arch-threads.md
  /// section 1): a `start` event with [title] and the readable fallback
  /// body in [language] (`cs` or `en`), sent silent to everybody. The bot
  /// then treats it as a bot thread. Reply into it with
  /// `send(threadRoot: rootMessageId)`.
  Future<BotSentMessage> startThread({
    required String groupId,
    required String rootMessageId,
    required String title,
    String language = 'en',
  }) async {
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed.length > maxThreadTitleLength) {
      throw ArgumentError.value(
        title,
        'title',
        'must be 1..$maxThreadTitleLength characters',
      );
    }
    final ref = ThreadRef(
      root: rootMessageId,
      event: ThreadEvent.start,
      title: trimmed,
      seq: threadStartSeq,
    ).toJson();
    final target = await _resolveTarget(groupId);
    if (target.groupId == null) {
      throw BotSendException('Threads exist only in groups, not in $groupId.');
    }
    final stored = await _threadRootRow(target.conversationId, rootMessageId);
    final messageId = _uuidV4();
    final replyTo = _rootReplyRef(rootMessageId, stored);
    // Recorded before sending: an answer can arrive before the send returns.
    await _writeThreadRoot(target.conversationId, rootMessageId, {
      ...?stored,
      'title': trimmed,
      'startedByBot': true,
      'createdBy': deviceId.toLowerCase(),
    });
    await _send(
      target.conversationId,
      messageId,
      {
        'body': threadEventFallback(
          ThreadEvent.start,
          trimmed,
          language: language,
        ),
        'type': 'text',
        if (replyTo != null) 'replyTo': replyTo.toJson(),
        threadKey: ref,
      },
      groupId: target.groupId,
      groupName: target.groupName,
      // A thread event is sent silent to everybody (section 4).
      silent: true,
    );
    return BotSentMessage._(
      this,
      id: messageId,
      conversationId: target.conversationId,
      groupId: target.groupId,
      groupName: target.groupName,
    );
  }

  /// `replyTo` naming a thread root, from what the bot recorded of it; null
  /// when it knows neither the root's author nor its text.
  BotReplyRef? _rootReplyRef(String rootId, Map<String, dynamic>? row) {
    final sender = row?['rootSender'];
    if (sender is! String || sender.isEmpty) return null;
    return BotReplyRef(
      id: rootId,
      senderId: sender,
      preview: (row?['rootPreview'] as String?) ?? '',
    );
  }

  // -- Sending ----------------------------------------------------------------

  /// Refuses buttons receivers would drop, so a bug shows up at the sender
  /// instead of as silently missing buttons.
  static void _checkActions(List<MessageButton> actions) {
    if (actions.length > maxActions) {
      throw ArgumentError.value(actions, 'actions', 'at most $maxActions');
    }
    final ids = <String>{};
    for (final a in actions) {
      if (!a.isValid || !ids.add(a.id)) {
        throw ArgumentError.value(a, 'actions', 'invalid or duplicate button');
      }
    }
  }

  /// [text] of an agent for [groupId] with copied `@"Name"` labels as plain
  /// mentions, see [unquoteMentions]. Without the member list the text
  /// goes out as written: a quoted label then addresses nobody.
  Future<String> _plainMentions(String groupId, String text) async {
    if (!text.contains('@"')) return text;
    try {
      final info = await group(groupId);
      return unquoteMentions(text, [
        for (final m in info.members)
          if (m.displayName case final name?) (name: name, handle: m.handle),
      ]);
    } catch (e) {
      _log('Members of $groupId not read for a label: ${e.runtimeType}');
      return text;
    }
  }

  Future<BotSentMessage> _sendText(
    String conversationId,
    String text, {
    String? groupId,
    String? groupName,
    List<MessageButton> actions = const [],
    BotReplyRef? replyTo,
    String? threadRoot,
    String? messageId,
    bool interim = false,
    String? answerOf,
  }) async {
    _checkActions(actions);
    if (groupId != null) text = await _plainMentions(groupId, text);
    messageId ??= _uuidV4();
    final extracted = interim
        ? const DataImages('', [], 0)
        : extractDataImages(text);
    // Streaming previews must not publish the same image on every edit.
    text = interim ? collapseDataImages(text) : extracted.text;
    if (!interim && extracted.images.isNotEmpty) {
      final image = await _sendDataImages(
        conversationId,
        extracted.images,
        anchor: answerOf ?? messageId,
        firstId: text.isEmpty && actions.isEmpty ? messageId : null,
        groupId: groupId,
        groupName: groupName,
        replyTo: replyTo,
        threadRoot: threadRoot,
      );
      if (text.isEmpty && actions.isEmpty) return image!;
    }
    if (text.isEmpty) text = '[image]';
    if (actions.isNotEmpty) {
      // Recorded BEFORE sending: a fast press could otherwise arrive before
      // the id is known and land in the (possibly blocked) conversation queue.
      _sentWithActions.add(messageId);
      await _db
          .into(_db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: 'sent-actions:$messageId',
              value: conversationId,
            ),
          );
    }
    await _send(
      conversationId,
      messageId,
      {
        'body': text,
        'type': 'text',
        // A progress message: its text is not the answer yet, see
        // [BotSentMessage.edit].
        if (interim) interimKey: true,
        answerOfKey: ?answerOf,
        if (groupId != null) ...await _mentionKeys(groupId, text),
        if (replyTo != null) 'replyTo': replyTo.toJson(),
        if (actions.isNotEmpty)
          'actions': [for (final a in actions) a.toJson()],
        if (groupId != null && threadRoot != null)
          threadKey: ThreadRef(root: threadRoot).toJson(),
      },
      groupId: groupId,
      groupName: groupName,
    );
    await _rememberSent(
      messageId,
      conversationId,
      text,
      group: groupId != null,
    );
    await _sentInGroup(conversationId, messageId, groupId, threadRoot);
    return BotSentMessage._(
      this,
      id: messageId,
      conversationId: conversationId,
      groupId: groupId,
      groupName: groupName,
      threadRoot: groupId == null ? null : threadRoot,
      replyTo: replyTo,
    );
  }

  /// One attachment path for direct replies, groups, threads and final edits.
  /// Stable ids and durable receipts prevent streaming/retry duplicates.
  Future<BotSentMessage?> _sendDataImages(
    String conversationId,
    List<DataImage> images, {
    required String anchor,
    String? firstId,
    String? groupId,
    String? groupName,
    BotReplyRef? replyTo,
    String? threadRoot,
  }) async {
    BotSentMessage? first;
    for (var i = 0; i < images.length; i++) {
      final image = images[i];
      final digest = sha256.convert(image.bytes).toString();
      final marker = 'data-image:$anchor:$i:$digest';
      final served = await _store.read(marker);
      final id =
          served ??
          (i == 0 && firstId != null
              ? firstId
              : _replyMessageId(anchor, 'image:$i:$digest', 0));
      if (served == null) {
        final dir = await _store.directory.createTemp('.data-image-');
        try {
          await restrictMode(dir.path, mode: '700');
          final file = File('${dir.path}/image.${image.extension}');
          await file.create();
          await restrictMode(file.path);
          await file.writeAsBytes(image.bytes, flush: true);
          await _sendFile(
            conversationId,
            file.path,
            kind: MediaKind.image,
            name: 'image.${image.extension}',
            mime: image.mime,
            groupId: groupId,
            groupName: groupName,
            replyTo: replyTo,
            threadRoot: threadRoot,
            messageId: id,
          );
          await _store.write(marker, id);
        } finally {
          await dir.delete(recursive: true);
        }
      }
      first ??= BotSentMessage._(
        this,
        id: id,
        conversationId: conversationId,
        groupId: groupId,
        groupName: groupName,
        threadRoot: threadRoot,
        replyTo: replyTo,
      );
    }
    return first;
  }

  static const _inlineImageMimes = {
    'image/jpeg',
    'image/png',
    'image/gif',
    'image/webp',
  };

  Future<BotSentMessage> _sendFile(
    String conversationId,
    String path, {
    MediaKind? kind,
    String? caption,
    String? name,
    String? mime,
    int? durationMs,
    Uint8List? waveform,
    Uint8List? thumbnail,
    bool inlineSmallImages = true,
    String? groupId,
    String? groupName,
    BotReplyRef? replyTo,
    String? threadRoot,
    String? messageId,
  }) async {
    final fixedId = messageId;
    var file = File(path);
    final thread = groupId != null && threadRoot != null
        ? ThreadRef(root: threadRoot).toJson()
        : null;
    if (!await file.exists()) {
      throw ArgumentError.value(path, 'path', 'no such file');
    }
    var fileName = name ?? file.uri.pathSegments.last;
    if (!isValidMediaName(fileName)) {
      final cleaned = fileName
          .replaceAll(
            RegExp('[/\\\\\x00-\x1f\x7f:<>"|?*\u202a-\u202e\u2066-\u2069]'),
            '_',
          )
          .replaceAll(RegExp(r'[. ]+$'), '');
      fileName = isValidMediaName(cleaned) ? cleaned : 'file';
    }
    var fileMime = normalizeMediaMime(mime, fileName);
    final fileKind = kind ?? mediaKindFor(fileName, mime: fileMime);
    var text = caption?.trim();
    if (text != null && text.isEmpty) text = null;
    int? width;
    int? height;
    Directory? temp;
    try {
      final tools = mediaTools;
      if (fileKind == MediaKind.voice) {
        if (await tools.available) {
          temp = await Directory.systemTemp.createTemp('calltype_bot_voice');
          final now = DateTime.now();
          String two(int v) => v.toString().padLeft(2, '0');
          fileName =
              'voice-${now.year}${two(now.month)}${two(now.day)}-'
              '${two(now.hour)}${two(now.minute)}${two(now.second)}.m4a';
          file = await tools.toVoiceM4a(file, '${temp.path}/$fileName');
          fileMime = 'audio/mp4';
        } else if (!const {
          'audio/mp4',
          'audio/aac',
          'audio/mpeg',
        }.contains(fileMime)) {
          _log(
            'Voice message $fileName is $fileMime and ffmpeg is missing: '
            'some clients (iOS) may not play it.',
          );
        }
        if (durationMs == null || waveform == null) {
          final analysed = await tools.analyzeAudio(file);
          durationMs ??= analysed?.durationMs;
          waveform ??= analysed?.waveform;
        }
      } else if (fileKind == MediaKind.audio && durationMs == null) {
        durationMs = (await tools.probe(file))?.durationMs;
      }
      final size = await file.length();
      if (fileKind == MediaKind.image &&
          inlineSmallImages &&
          size <= inlineFileMaxBytes &&
          _inlineImageMimes.contains(fileMime)) {
        // The app's photo path: inline, shown without a download tap.
        final inlineCaption = text == null || text.runes.length <= 1024
            ? text
            : String.fromCharCodes(text.runes.take(1024)).trimRight();
        final messageId = fixedId ?? _uuidV4();
        await _send(
          conversationId,
          messageId,
          {
            'type': 'file',
            'body': jsonEncode({
              'name': fileName,
              'data': base64Encode(await file.readAsBytes()),
              'caption': ?inlineCaption,
            }),
            if (replyTo != null) 'replyTo': replyTo.toJson(),
            threadKey: ?thread,
          },
          groupId: groupId,
          groupName: groupName,
        );
        await _rememberSent(
          messageId,
          conversationId,
          inlineCaption ?? fileName,
          group: groupId != null,
        );
        await _sentInGroup(conversationId, messageId, groupId, threadRoot);
        return BotSentMessage._(
          this,
          id: messageId,
          conversationId: conversationId,
          groupId: groupId,
          groupName: groupName,
          threadRoot: groupId == null ? null : threadRoot,
        );
      }
      if (fileKind == MediaKind.image || fileKind == MediaKind.video) {
        final probed = await tools.probe(file);
        width = probed?.width;
        height = probed?.height;
        if (fileKind == MediaKind.video) durationMs ??= probed?.durationMs;
        thumbnail ??= await tools.thumbnail(file);
      }
      if (text != null && text.length > 4096) {
        text = text.substring(0, 4096);
      }
      final info = await uploadMediaFile(
        _api,
        file,
        kind: fileKind,
        name: fileName,
        mime: fileMime,
        maxBytes: maxFileBytes,
        durationMs: durationMs,
        width: width,
        height: height,
        thumbnail: thumbnail,
        waveform: waveform == null || waveform.isEmpty ? null : waveform,
        caption: text,
        retryDelay: _sendRetryDelay,
      );
      final fallback = mediaFallbackText(info);
      final messageId = fixedId ?? _uuidV4();
      // Contract M7: `text` with a fallback body for old clients plus the
      // `media` object new clients read.
      await _send(
        conversationId,
        messageId,
        {
          'type': 'text',
          'body': fallback,
          'media': info.toJson(),
          if (replyTo != null) 'replyTo': replyTo.toJson(),
          threadKey: ?thread,
        },
        groupId: groupId,
        groupName: groupName,
      );
      await _sentInGroup(conversationId, messageId, groupId, threadRoot);
      _log(
        'Sent ${fileKind.name} $fileName (${formatMediaSize(info.size)}) '
        'as media ${info.id}.',
      );
      await _rememberSent(
        messageId,
        conversationId,
        text ?? fallback,
        group: groupId != null,
      );
      return BotSentMessage._(
        this,
        id: messageId,
        conversationId: conversationId,
        groupId: groupId,
        groupName: groupName,
      );
    } finally {
      if (temp != null) {
        try {
          await temp.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<void> _sendEdit(
    BotSentMessage target,
    String text, {
    List<MessageButton>? actions,
    bool interim = false,
  }) async {
    if (actions != null) _checkActions(actions);
    final extracted = interim
        ? const DataImages('', [], 0)
        : extractDataImages(text);
    if (!interim && extracted.images.isNotEmpty) {
      await _sendDataImages(
        target.conversationId,
        extracted.images,
        anchor: target.id,
        groupId: target.groupId,
        groupName: target._groupName,
        replyTo: target._replyTo,
        threadRoot: target._threadRoot,
      );
    }
    text = interim ? collapseDataImages(text) : extracted.text;
    if (text.isEmpty) text = '[image]';
    if (target.groupId case final groupId?) {
      text = await _plainMentions(groupId, text);
    }
    await _send(
      target.conversationId,
      // An edit is its own message on the wire (own id, own ack); `editOf`
      // names the message it changes.
      _uuidV4(),
      {
        'body': text,
        'type': 'edit',
        'editOf': target.id,
        if (interim) interimKey: true,
        // Always present in a group: an edit REPLACES the mentions of the
        // message (a streamed answer names somebody only in its last edit).
        if (target.groupId case final groupId?)
          ...await _mentionKeys(groupId, text, always: true),
        // Key present = replace the buttons (empty = remove), absent = keep.
        if (actions != null) 'actions': [for (final a in actions) a.toJson()],
        // The edit stays in the thread of the message it changes.
        if (target.groupId != null)
          if (target._threadRoot case final root?)
            threadKey: ThreadRef(root: root).toJson(),
      },
      groupId: target.groupId,
      groupName: target._groupName,
    );
    // A reaction to the edited message is about its CURRENT text.
    if (await _sentText(target.id) != null) {
      await _rememberSent(
        target.id,
        target.conversationId,
        text,
        group: target.groupId != null,
      );
    }
  }

  /// The reaction `body` for [targetMessageId] / [emoji] ('' removes), or
  /// [ArgumentError] for values a receiver would drop.
  String _reactionBody(String targetMessageId, String emoji) {
    if (targetMessageId.trim().isEmpty ||
        targetMessageId.length > maxReactionTargetLength) {
      throw ArgumentError.value(
        targetMessageId,
        'targetMessageId',
        'must be 1..$maxReactionTargetLength characters',
      );
    }
    if (emoji.isNotEmpty && !isValidReactionEmoji(emoji)) {
      throw ArgumentError.value(emoji, 'emoji', 'must be one emoji or empty');
    }
    return ReactionPayload(targetId: targetMessageId, emoji: emoji).encode();
  }

  /// A reaction is its own message on the wire (own id, own ack); receivers
  /// keep the newest one per sender by createdAt, which [_send] sets.
  ///
  /// Always silent (spec 2026-11-11-bot-ack-reactions N2): the server never
  /// pushes a bot's reaction to an offline device. The generic "New message"
  /// push cannot say what arrived, and the app shows no notification for a
  /// bot's reaction anyway, so a push would only wake the phone for nothing.
  Future<void> _sendReactionBody(
    String conversationId,
    String body, {
    String? groupId,
    String? groupName,
  }) => _send(
    conversationId,
    _uuidV4(),
    {'type': reactionType, 'body': body},
    groupId: groupId,
    groupName: groupName,
    silent: true,
  );

  /// Encrypts and sends one payload; [content] holds the type-specific keys.
  /// [silent]: stored and delivered as usual, but never pushed to an offline
  /// device (the plain hub method on a server without silent sends).
  Future<void> _send(
    String conversationId,
    String messageId,
    Map<String, dynamic> content, {
    String? groupId,
    String? groupName,
    bool silent = false,
  }) async {
    final payload = jsonEncode({
      'v': 1,
      'id': messageId,
      ...content,
      'groupId': groupId,
      'groupName': groupName,
      // Multi-device: names the direct conversation for a sender's own other
      // devices; required in every direct payload.
      if (groupId == null) 'to': conversationId,
      // Also the edit ordering key: receivers apply an edit only when its
      // createdAt is newer than the last applied one.
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
    Future<List<String>> groupIdentities() async => [
      for (final id in await _api.getGroupMembers(groupId!))
        if (id.toLowerCase() != deviceId.toLowerCase()) id,
    ];
    var identityIds = groupId == null
        ? [conversationId]
        : await groupIdentities();

    // Encrypt once (inside the crypto queue), then retry only the network
    // send: re-encrypting would advance the ratchet for a message the peer
    // may already have received. One envelope per device of every recipient
    // identity (a user's companions included), from verified lists only.
    var envelopes = await _inCrypto(
      () => _db.transaction(() => _fanout.encrypt(identityIds, payload)),
    );
    var businessGroup = false;
    // The relay boundary of a run's mutation (RunHandle.mutating): a
    // failure from here on leaves "was it stored?" open, a failure above
    // (membership lookup, encryption) sent nothing.
    final flight = MutationFlight.current;
    flight?.submitted(messageId);
    // ponytail: 3 attempts, then the reply is lost (logged by the caller's
    // error path). Add a persistent outbox like the app's if this bites.
    for (var attempt = 1; ; attempt++) {
      try {
        if (businessGroup) {
          // Whole fan-out in one call: the hub rejects a business group call
          // without the auditor's envelope (KB2).
          await _signalR.sendGroupMessage(
            groupId!,
            envelopes,
            messageId: messageId,
            silent: silent,
          );
        } else if (groupId == null) {
          await _signalR.sendDirectFanout(
            conversationId,
            envelopes,
            messageId: messageId,
            silent: silent,
          );
        } else {
          await _signalR.sendGroupFanout(
            groupId,
            envelopes,
            messageId: messageId,
            silent: silent,
          );
        }
        flight?.accepted(messageId);
        return;
      } catch (e) {
        if (attempt == 3) rethrow;
        final required = SignalRClient.staleRequired(e);
        if (!businessGroup &&
            groupId != null &&
            e.toString().contains('fanout_unsupported_in_business_group')) {
          // The bot cannot tell a business group beforehand. Business groups
          // stay on the per-member call (primary devices only). The refused
          // call queued nothing, so encrypting again only skips a ratchet
          // step for the members.
          businessGroup = true;
          final ids = identityIds;
          envelopes = await _inCrypto(
            () => _db.transaction(() async {
              final encrypted = await GroupCipher(
                sessionManager: _sessions,
                ensureSession: _ensureSession,
              ).encryptForGroup(groupId, ids, payload);
              return encrypted.map(
                (id, bytes) => MapEntry(id, base64Encode(bytes)),
              );
            }),
          );
        } else if (!businessGroup && required != null) {
          if (groupId != null) {
            // The hub computes `required` from the CURRENT membership; a
            // member added since the first attempt would stay unverified and
            // fail every retry. The union is harmless for removed members:
            // reconcile already trims envelopes the hub no longer wants.
            identityIds = {...identityIds, ...await groupIdentities()}.toList();
          }
          // The hub knows a different device set: re-read the lists, keep
          // existing envelopes byte for byte, add or drop the difference.
          final current = envelopes;
          final ids = identityIds;
          envelopes = await _inCrypto(
            () => _fanout.reconcile(
              envelopes: current,
              required: required,
              identityIds: ids,
              payload: payload,
            ),
          );
        } else {
          await Future<void>.delayed(_sendRetryDelay);
        }
      }
    }
  }

  /// Runs [action] in the crypto queue (see [_crypto]) and returns its result.
  // -- Delegation (arch-delegation.md 3.2, 4.1) -----------------------------

  final _delegationSends = <Future<void>>{};
  final _untrustedDelegationLogged = <String>{};

  void _trackDelegationSend(Future<void> f) {
    final tracked = f.catchError((Object e) {
      _log('Delegation message failed: $e');
    });
    _delegationSends.add(tracked);
    tracked.whenComplete(() => _delegationSends.remove(tracked));
  }

  Future<void> _onDelegationControl(
    String type,
    String body, {
    required String senderDeviceId,
    required String identity,
  }) async {
    // AC-C1: only the pinned root owner whose session key has the pinned
    // fingerprint; anybody else is dropped without an answer (no oracle).
    if (!await delegation.trusts(identity)) {
      if (_untrustedDelegationLogged.add(identity.toLowerCase())) {
        _log(
          'Dropped a delegation message from $identity: not the pinned '
          'root owner (or its key differs from the pin).',
        );
      }
      return;
    }
    final state = type == botDelegationType
        ? await delegation.applyList(body)
        : delegation.answerRequest(body);
    if (state == null) return;
    await _sendDelegationState(state, requester: senderDeviceId);
  }

  /// Sends [state] to [requester] and to the root owner's other devices that
  /// published `delegation1` (an old companion is never sent a copy).
  ///
  /// WHY the identity-bound relay (review 9): the targets come from the
  /// bot's STORED copy of the owner's device list, and the requester from a
  /// session that outlives a revocation. The state carries the signed grant
  /// list, so a device the owner has revoked would keep learning every new
  /// grant and revocation while the bot's copy is behind. The server
  /// delivers (and replays) only while the device is in the owner's CURRENT
  /// list. Same rule as space keys (BotSpaceControlSender): on an old server
  /// only the primary, which IS the identity, still gets it.
  Future<void> _sendDelegationState(
    BotDelegationState state, {
    required String? requester,
  }) async {
    final owner = delegation.root?.ownerId;
    if (owner == null) return;
    final targets = <String>{?requester?.toLowerCase()};
    try {
      final devices = await _directory.devicesOf(owner);
      targets.addAll(
        (await _spaces.capabilities.withCapability(
          devices,
          capabilityDelegation,
        )).map((d) => d.toLowerCase()),
      );
    } catch (e) {
      _log('Owner devices for the delegation state unknown: $e');
    }
    final body = state.encode();
    for (final device in targets) {
      final isPrimary = device == owner.toLowerCase();
      // Known old server: skip before the ratchet moves for nothing.
      if (!isPrimary && _signalR.identityRelayUnsupported) continue;
      try {
        final id = newSpaceUuid();
        final payload = jsonEncode({
          'v': 1,
          'id': id,
          'type': botDelegationStateType,
          'body': body,
          'groupId': null,
          'to': owner,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        });
        final envelopes = await _inCrypto(
          () => _db.transaction(() => _fanout.encryptTo([device], payload)),
        );
        for (final e in envelopes.entries) {
          try {
            await _signalR.sendIdentityDeviceMessage(
              owner,
              e.key,
              e.value,
              messageId: id,
            );
          } on IdentityRelayUnsupported {
            if (!isPrimary) continue;
            await _signalR.sendMessage(
              e.key,
              e.value,
              messageId: id,
              silent: true,
            );
          }
        }
      } on NotIdentityDevice {
        // Ids only. Nothing was queued; the device is no longer the
        // owner's, so it must not hear about the list any more.
        _log(
          'Delegation state not sent to $device: no longer a device of '
          'the owner.',
        );
      } catch (e) {
        _log('Delegation state to $device not sent: $e');
      }
    }
  }

  // -- Steering (arch-steering-model.md) ------------------------------------

  /// `/stop`, `/stop all` or the Stop button (section 3.4): the result in
  /// the run state and as text.
  Future<void> _onStop(
    BotMessage message, {
    bool all = false,
    String? runId,
  }) async {
    try {
      final r = await _runs.stop(message._subject, all: all, runId: runId);
      final run = r.run;
      final lines = <String>[
        switch (r.result) {
          StopResult.stopped => RunTexts.stopped,
          StopResult.stopFailed => RunTexts.stopFailed,
          StopResult.detached => RunTexts.detached,
          StopResult.alreadyEnded => RunTexts.alreadyEnded,
          StopResult.notAllowed => RunTexts.notAllowed,
        },
        if (run != null &&
            r.result != StopResult.notAllowed &&
            r.result != StopResult.alreadyEnded)
          ?switch (run.sideEffects) {
            BotRunSideEffects.unknown => RunTexts.ambiguous(
              run.ambiguousMethod ?? 'an action',
            ),
            BotRunSideEffects.some => RunTexts.sideEffects,
            BotRunSideEffects.none => null,
          },
      ];
      if (r.result != StopResult.stopped && r.result != StopResult.notAllowed) {
        _log('Stop of ${run?.id ?? 'no run'}: ${r.result.name}.');
      }
      await message.reply(lines.join(' '));
    } catch (e) {
      _log('Stop request ${message.id} failed: $e');
    } finally {
      await _ack(message._ackSenderId, message.id);
    }
  }

  /// A `bot-run-query` (section 2.3): answered to the asking device when
  /// the sender may talk to the bot in that conversation.
  Future<void> _onRunQuery(
    Object? body, {
    required String senderDeviceId,
    required String identity,
  }) async {
    final query = BotRunQuery.decode(body);
    if (query == null) return;
    final id = identity.toLowerCase();
    final conv = query.conversation.toLowerCase();
    String conversationId;
    String? groupId;
    if (conv == deviceId.toLowerCase() || conv == id) {
      // 1:1: the app names the bot (its peer), the state names the person.
      if (query.threadRoot != null) return;
      conversationId = id;
    } else {
      final info = await _groupWith(conv, id);
      if (info == null || !info.isMember(id)) return;
      if (delegation.signed && !await delegation.admits(id, conv)) return;
      conversationId = conv;
      groupId = conv;
    }
    final root = query.threadRoot;
    await _runs.query(
      id,
      senderDeviceId,
      RunSubject(
        id: 'query',
        senderId: id,
        conversationKey: root == null
            ? conversationId
            : '$conversationId#$root',
        conversationId: conversationId,
        groupId: groupId,
        threadRoot: root,
      ),
    );
  }

  void _reevaluateRuns() {
    if (!_runs.policy.enabled || _runs.runs.isEmpty) return;
    _trackRunOp(
      _runs.reevaluate(
        (run) async => await _runHost.reauthorize(run.subject) == null,
      ),
    );
  }

  /// Sends a run state to the `runs1` devices of [identity] (or only to
  /// [device], a query answer). Single-device silent sends: an old app
  /// never receives the unknown type, and nothing goes by group fan-out.
  Future<void> _sendRunState(
    String identity,
    BotRunState state, {
    String? device,
  }) async {
    final List<String> targets;
    if (device != null) {
      targets = [device];
    } else {
      try {
        targets = await _spaces.capabilities.withCapability(
          await _directory.devicesOf(identity),
          capabilityRuns,
        );
      } catch (e) {
        _log('Devices for a run state unknown: $e');
        return;
      }
    }
    final body = state.encode();
    for (final target in targets) {
      try {
        final id = newSpaceUuid();
        final payload = jsonEncode({
          'v': 1,
          'id': id,
          'type': botRunStateType,
          'body': body,
          'groupId': null,
          'to': identity,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        });
        final envelopes = await _inCrypto(
          () => _db.transaction(() => _fanout.encryptTo([target], payload)),
        );
        for (final e in envelopes.entries) {
          await _signalR.sendMessage(
            e.key,
            e.value,
            messageId: id,
            silent: true,
          );
        }
      } catch (e) {
        _log('Run state to $target not sent: $e');
      }
    }
  }

  Future<T> _inCrypto<T>(Future<T> Function() action) {
    final result = _crypto.then((_) => action());
    _crypto = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _ensureSession(String peer) async {
    if (!await _sessions.hasSession(peer)) {
      await _sessions.initiateSession(peer, await _api.getKeyBundle(peer));
    }
  }

  static final _random = Random.secure();

  /// RFC 4122 v4 UUID — the hub parses message ids as GUIDs. Six lines beat
  /// a dependency.
  static String _uuidV4() {
    final b = List<int>.generate(16, (_) => _random.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }
}

/// One form this bot sent: the request and, per responder, the time of the
/// answer that was accepted (never a value).
/// The message an accepted edit changes, see [CallTypeBot._editTarget].
class _EditTarget {
  const _EditTarget(this.id, {required this.pendingAnswer});

  final String id;

  /// The target was a progress message that answers this bot.
  final bool pendingAnswer;
}

class _FormEntry {
  _FormEntry(this.form, this.conversationId, this.groupId, this.groupName);

  final FormRequest form;
  final String conversationId;
  final String? groupId;
  final String? groupName;

  /// Responder identity -> `answeredAt` of the accepted answer.
  final answered = <String, int>{};

  /// A sensitive form took its one answer.
  bool done = false;
  final completer = Completer<BotFormResponse>();
  Timer? timer;

  /// The first accepted answer settles [BotSentForm.response].
  void deliver(BotFormResponse response) {
    if (completer.isCompleted) return;
    timer?.cancel();
    completer.complete(response);
  }

  /// The form ran out without an answer.
  void expire(BotFormResponse response) {
    if (!completer.isCompleted) completer.complete(response);
  }

  String toStored() => jsonEncode({
    'form': form.toJson(),
    'conversationId': conversationId,
    'groupId': groupId,
    'groupName': groupName,
    'answered': answered,
    'done': done,
  });

  static _FormEntry? fromStored(String value) {
    try {
      final json = jsonDecode(value) as Map<String, dynamic>;
      final form = FormRequest.tryParse(json['form']);
      final conversationId = json['conversationId'];
      if (form == null || conversationId is! String) return null;
      final entry = _FormEntry(
        form,
        conversationId,
        json['groupId'] as String?,
        json['groupName'] as String?,
      );
      final answered = json['answered'];
      if (answered is Map) {
        for (final e in answered.entries) {
          if (e.key is String && e.value is int) {
            entry.answered[e.key as String] = e.value as int;
          }
        }
      }
      entry.done = json['done'] == true;
      return entry;
    } catch (_) {
      return null;
    }
  }
}

/// [DelegationServer] over the runtime's REST client and caches.
class _RuntimeDelegationServer implements DelegationServer {
  _RuntimeDelegationServer(this._bot);
  final CallTypeBot _bot;

  @override
  Future<String?> identityOfHandle(String handle) =>
      _bot.deviceIdForHandle(handle);

  @override
  Future<Map<String, dynamic>?> keyBundle(String deviceId) async {
    try {
      return await _bot._api.getKeyBundle(deviceId);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<void> publishRelay(RelayProjection p) async {
    try {
      await _bot._api.setBotPolicy(
        _bot.deviceId,
        mode: p.mode,
        ownerIds: p.open ? const [] : p.ownerIds,
        spaceIds: p.open ? const [] : p.spaceIds,
        directSpaceIds: p.open ? const [] : p.directSpaceIds,
        groupIds: p.open ? const [] : p.groupIds,
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status != null &&
          status >= 400 &&
          status < 500 &&
          status != 408 &&
          status != 429) {
        throw RelayRefused(
          parseErrorCode(e.response?.data) ??
              (status == 404 ? 'not_supported' : 'http_$status'),
        );
      }
      rethrow;
    }
  }

  @override
  Future<DelegationSpaceView?> space(String spaceId) async {
    try {
      final dto = await DioSpaceApi(_bot._api).getSpace(spaceId);
      return DelegationSpaceView(
        members: {for (final m in dto.members) m.deviceId.toLowerCase()},
        channels: {
          for (final c in dto.channels)
            c.groupId.toLowerCase(): c.visibility == 'open',
        },
      );
    } on SpaceApiException catch (e) {
      if (e.status == 403 || e.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<bool> botInGroup(String groupId) async {
    _bot.invalidateGroups(groupId);
    try {
      return (await _bot.group(groupId)).isMember(_bot.deviceId);
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 403 || status == 404) return false;
      rethrow;
    }
  }

  @override
  Future<Set<String>> groupMembers(String groupId) async {
    try {
      return {
        for (final m in (await _bot.group(groupId)).members)
          m.deviceId.toLowerCase(),
      };
    } catch (_) {
      return const {};
    }
  }
}

/// [RunHost] of the runtime: reactions, notices, run states and the
/// delegation checks of arch-steering-model.md sections 3.2-3.6.
class _RuntimeRunHost implements RunHost {
  _RuntimeRunHost(this._bot);

  final CallTypeBot _bot;

  BotMessage? _m(RunSubject s) =>
      s.ref is BotMessage ? s.ref as BotMessage : null;

  @override
  String get botId => _bot.deviceId.toLowerCase();

  @override
  void log(String line) => _bot._log(line);

  Future<({bool isBot, Set<String> members})> _group(
    String identity,
    String? groupId,
  ) async {
    if (groupId == null) return (isBot: false, members: const <String>{});
    final info = await _bot._groupWith(groupId, identity);
    return (
      isBot: info?.member(identity)?.isBot ?? false,
      members: {...?info?.members.map((m) => m.deviceId)},
    );
  }

  @override
  Future<Set<BotScope>> scopesOf(String identity, RunSubject s) async {
    try {
      final g = await _group(identity, s.groupId);
      return (await _bot.delegation.scopesOf(
        identity,
        groupId: s.groupId,
        senderIsBot: g.isBot,
        groupMembers: g.members,
      )).scopes;
    } catch (e) {
      _bot._log('Scopes of $identity unknown: ${e.runtimeType}');
      return const {};
    }
  }

  /// Models [identity] may choose: null = every advertised one.
  Future<List<String>?> modelsOf(String identity, RunSubject s) async {
    final g = await _group(identity, s.groupId);
    final context = await _bot.delegation.contextOf(
      identity,
      groupId: s.groupId,
      senderIsBot: g.isBot,
      groupMembers: g.members,
    );
    return _bot.delegation.policy.modelsFor(context, now: DateTime.now());
  }

  @override
  Future<String?> reauthorize(RunSubject s) async {
    final groupId = s.groupId;
    if (groupId != null) {
      // Never the cache: the membership of THIS moment decides.
      _bot.invalidateGroups(groupId);
      try {
        final info = await _bot.group(groupId);
        if (!info.isMember(s.senderId)) return BotRunReason.leftConversation;
      } catch (e) {
        // Unknown: the handler checks the group again when it runs.
        _bot._log('Group $groupId not re-read at dequeue: ${e.runtimeType}');
      }
    }
    // Mode `signed`: `chat` under the list in force now. Mode `legacy`
    // keeps the bridge's own operator rules, which its handler applies
    // when the turn runs.
    if (_bot.delegation.signed &&
        !(await scopesOf(s.senderId, s)).contains(BotScope.chat)) {
      return BotRunReason.notAllowed;
    }
    return null;
  }

  @override
  void dispatch(RunSubject s, {List<RunSubject> merged = const []}) {
    final m = _m(s);
    if (m == null) return;
    m._merged = [for (final x in merged) ?_m(x)];
    _bot._queue(s.conversationKey, () => _bot._handle(m, _bot._handler!));
  }

  @override
  Future<void> react(RunSubject s, String emoji) async {
    final m = _m(s);
    if (m == null || _bot._ackReactions == null) return;
    try {
      await m.react(emoji);
    } catch (e) {
      _bot._log('Reaction on ${s.id} failed: $e');
    }
  }

  @override
  Future<void> notice(RunSubject s, String text) async {
    final m = _m(s);
    if (m == null) return;
    try {
      await m.reply(text);
    } catch (e) {
      _bot._log('Notice to ${s.id} failed: $e');
    }
  }

  @override
  Future<void> ack(RunSubject s) async {
    final m = _m(s);
    if (m != null) await _bot._ack(m._ackSenderId, m.id);
  }

  @override
  Future<void> sendState(
    String identity,
    BotRunState state, {
    String? device,
  }) => _bot._sendRunState(identity, state, device: device);

  @override
  Future<BotRunRights> rightsOf(
    String identity,
    RunSubject s,
    RunHandle? run,
  ) async {
    final scopes = await scopesOf(identity, s);
    final steer =
        scopes.contains(BotScope.steer) &&
        (run == null || run.authority.coveredBy(scopes));
    final hasModels = _bot._runOptions?.models.isNotEmpty ?? false;
    final model = hasModels && scopes.contains(BotScope.model);
    List<String>? models;
    if (model) {
      try {
        models = await modelsOf(identity, s);
      } catch (_) {
        models = const [];
      }
    }
    return BotRunRights(
      chat: scopes.contains(BotScope.chat),
      steer: steer,
      stop: run == null
          ? scopes.contains(BotScope.steer)
          : run.initiatorId == identity.toLowerCase() ||
                scopes.contains(BotScope.steer),
      model: model,
      models: models?.take(maxBotRunModels).toList(),
    );
  }

  @override
  Map<String, dynamic>? serialize(RunSubject s) => _m(s)?._stored;

  @override
  Future<RunSubject?> restore(Map<String, dynamic> json) async =>
      (await _bot._messageFromStored(json))?._subject;
}
