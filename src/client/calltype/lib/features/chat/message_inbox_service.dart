import 'dart:async';
import 'dart:convert';
import '../profile/profile_inbox.dart';
import '../profile/profile_types.dart';


import 'package:calltype_core/crypto/device_list.dart' show DeviceListException;
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/messaging/agent_payload.dart';
import 'package:calltype_core/messaging/bot_delegation.dart'
    show botDelegationStateType;
import 'package:calltype_core/messaging/chat_deleted.dart';
import 'package:calltype_core/messaging/contact_sync.dart';
import 'package:calltype_core/messaging/group_topic.dart';
import 'package:calltype_core/messaging/history_transfer.dart';
import 'package:calltype_core/messaging/read_state.dart';
import 'package:calltype_core/messaging/run_state.dart';
import 'package:drift/drift.dart';

import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import '../contacts/contact_sync.dart';
import '../forms/form_summary.dart';
import '../groups/group_topic_inbox.dart';
import '../media/media_cleanup.dart';
import '../media/media_message.dart';
import '../media/media_service.dart';
import '../bots/bot_delegation_service.dart';
import '../spaces/space_control_queue.dart';
import '../threads/thread_inbox.dart';
import '../threads/thread_notifications.dart';
import '../threads/thread_roster.dart';
import '../threads/thread_store.dart';
import 'attachment.dart';
import 'bot_runs.dart';
import 'chat_deletion.dart';
import 'mention_store.dart';
import 'pins.dart';
import 'polls.dart';
import 'read_sync.dart';
import 'reactions.dart';

/// One queue per device database protects ratchet updates across chats and inbox.
class MessageProcessingQueue {
  static final _queues = Expando<MessageProcessingQueue>();
  static MessageProcessingQueue forDatabase(AppDatabase db) =>
      _queues[db] ??= MessageProcessingQueue();
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

/// Control messages between the devices of one identity (spec
/// 2026-11-08-contact-sync). Accepted only from an own device.
const ownSyncTypes = {
  contactSyncType,
  contactSyncRequestType,
  historyTransferType,
  historyTransferDoneType,
  readStateType,
  chatDeletedType,
  // Spec 2026-12-08-bot-forms F8: a bot never sends this to the app; it is
  // the answer of OUR other device, so it rides the own-sync gate.
  formResponseType,
};

/// `backup_state` prefix of an own-device control message that waits for
/// its consumer (spec 2026-12-19-background-sync, own-control journal).
/// Local only: never part of a backup or a history transfer.
const ownControlJournalPrefix = 'owncontrol:';

/// A thread whose notification can go (read or deleted on another own
/// device).
typedef ThreadReadElsewhere = ({String conversationId, String root});

/// A conversation (or, with [root], one of its threads) whose newest
/// incoming message was deleted for everyone: a notification of it may
/// still show the deleted text.
typedef PreviewDeleted = ({String conversationId, String? root});

/// What [MessageInboxService.process] did with one delivery.
enum InboxResult {
  /// A message row was stored (and committed).
  stored,

  /// Committed without a row: a control message, or a message dropped for
  /// good (it is acknowledged and never retried).
  handled,

  /// Seen before (row or `control:` marker); only acknowledged again.
  duplicate,

  /// Nothing was committed or the acknowledgement failed; the message
  /// stays queued on the server and comes again.
  failed,
}

class InboxOutcome {
  const InboxOutcome(this.result, {this.message, this.reaction, this.error});

  final InboxResult result;

  /// The stored row of [InboxResult.stored].
  final Message? message;

  /// A reaction this delivery applied (feeds the notification).
  final AppliedReaction? reaction;
  final Object? error;
}

/// Longest quote kept in a `replyTo` preview.
const maxReplyPreview = 140;

/// Turns a stored message into its "deleted for everyone" tombstone. Shared by
/// the receiver (a `delete` control message) and the sender (after the control
/// message was sent) so both sides end in exactly the same state.
///
/// Its reactions, pins and (for a poll) votes go with it: there is nothing
/// left to react to, look at or vote on.
Future<void> tombstoneMessage(AppDatabase db, String messageId) async {
  final before = await (db.select(
    db.messages,
  )..where((m) => m.id.equals(messageId))).getSingleOrNull();
  await deleteReactionsOf(db, messageId);
  await deletePinsOf(db, messageId);
  await deleteVotesOf(db, messageId);
  await deleteFormSummaryOf(db, messageId);
  // Nothing is left to draw a mention in.
  if (before != null) {
    await writeMentions(db, before.conversationId, messageId, null);
  }
  await (db.update(db.messages)..where((m) => m.id.equals(messageId))).write(
    const MessagesCompanion(
      body: Value(null),
      type: Value('text'),
      attachmentPath: Value(null),
      // A deleted bot message must not keep pressable buttons.
      actionsJson: Value(null),
      replyToId: Value(null),
      replySenderId: Value(null),
      replyPreview: Value(null),
      forwarded: Value(false),
      deleted: Value(true),
    ),
  );
  // A deleted thread reply no longer counts in its thread (arch-threads.md
  // section 3); a deleted ROOT keeps its thread (section 2).
  if (before != null) await onThreadMessageTombstoned(db, before);
}

/// Persists incoming messages before acknowledging their server queue entries.
///
/// Multi-device: the hub's `senderId` is the sending DEVICE. [directory]
/// turns it into the identity that `messages.senderId` stores and decides
/// the conversation: a contact's companion lands in the contact's
/// conversation, a copy from one of our own devices in the one named by `to`.
class MessageInboxService {
  MessageInboxService({
    required AppDatabase database,
    required SessionManager sessionManager,
    required Stream<Map<String, dynamic>> incomingMessages,
    required DeviceDirectory Function() directory,
    ApiClient? apiClient,
    Future<void> Function(String senderId, String messageId)? acknowledge,
    MediaService? media,
    this.onMediaStored,
    SpaceControlQueue? spaceControls,
    ThreadRoster? threadRoster,
    BotDelegationStateQueue? botDelegations,
    BotRunStore? botRuns,
  }) : _db = database,
       _botDelegations = botDelegations,
       _botRuns = botRuns ?? BotRunStore.shared,
       _threads = ThreadInbox(database: database, roster: threadRoster),
       _media = media,
       _spaceControls = spaceControls,
       _sessionManager = sessionManager,
       _incoming = incomingMessages,
       _directory = directory,
       _api = apiClient,
       _acknowledge = acknowledge;

  /// Optional foreground-only hook. Absent in background sync instances;
  /// called after commit, never for backup/history imports or duplicates.
  final void Function(Message message)? onMediaStored;

  final AppDatabase _db;
  final SessionManager _sessionManager;
  final Stream<Map<String, dynamic>> _incoming;

  /// A getter, not the directory itself: the app builds the inbox at startup,
  /// before onboarding has given a fresh install its id (DeviceService.open).
  final DeviceDirectory Function() _directory;

  /// Fetches the key bundle of a sender's PRIMARY when its list must be
  /// verified (the primary's pin is the trust anchor).
  final ApiClient? _api;

  final Future<void> Function(String, String)? _acknowledge;

  /// Where a deleted media message's local file is removed; the app-wide
  /// service unless a test injects one.
  final MediaService? _media;

  /// Where `space-key` / `space-key-request` go (arch-spaces-channels.md
  /// 5.4); null = this build handles no spaces and drops them (acked).
  final SpaceControlQueue? _spaceControls;

  /// Where `bot-delegation-state` goes (arch-delegation.md 3.2); null =
  /// this build handles no delegation and drops it (acked).
  final BotDelegationStateQueue? _botDelegations;

  /// Where `bot-run-state` goes (arch-steering-model.md 2.3): the newest
  /// run state per bot and conversation key, in memory.
  final BotRunStore _botRuns;

  /// Receiver rules of threads (arch-threads.md section 2).
  final ThreadInbox _threads;

  /// The local notification decision of a stored thread message (section
  /// 4), null for a main-timeline message.
  ThreadNotificationDecision? threadDecisionOf(String messageId) =>
      _threads.decisionOf(messageId);
  StreamSubscription<Map<String, dynamic>>? _subscription;
  final _persisted = StreamController<Message>.broadcast();
  final _reactions = StreamController<AppliedReaction>.broadcast();
  final _errors = StreamController<Object>.broadcast();
  final _contactsChanged = StreamController<void>.broadcast();
  final _ownControls = StreamController<OwnControlMessage>.broadcast();
  final _readElsewhere = StreamController<String>.broadcast();
  final _threadsReadElsewhere =
      StreamController<ThreadReadElsewhere>.broadcast();
  Stream<Message> get persistedMessages => _persisted.stream;

  /// Conversations another own device has read completely (a `read-state`
  /// brought their unread count to 0, spec 2026-11-09 S5): their
  /// notifications can go. Emitted after the transaction committed.
  Stream<String> get readElsewhere => _readElsewhere.stream;

  /// Threads another own device has read completely (a `read-state` v2)
  /// or whose messages a `chat-deleted` removed. WHY its own stream
  /// (review 3 of 1.8.0): a thread notification has its own tag, so the
  /// conversation's cancel never removed it; the thread's text stayed on
  /// screen after the control was acknowledged. Emitted after the
  /// transaction committed, before [readElsewhere] of the same delivery.
  Stream<ThreadReadElsewhere> get threadsReadElsewhere =>
      _threadsReadElsewhere.stream;

  /// A legitimate delete-for-everyone removed the message a notification
  /// may be showing (review 4 of 1.8.0: the tombstone was stored and the
  /// control acknowledged, but the text stayed in the notification).
  /// Emitted after the transaction committed.
  ///
  /// WHY derived from the database and not from a record of what was
  /// shown: the notification is usually made by one push wake and the
  /// deletion handled by a later one, in a new isolate with no memory. A
  /// notification target shows its NEWEST message, so the rule is: nothing
  /// newer from anybody else in the same timeline.
  Stream<PreviewDeleted> get previewsDeleted => _previewsDeleted.stream;
  final _previewsDeleted = StreamController<PreviewDeleted>.broadcast();

  /// A `contact-sync` from an own device changed contacts or conversation
  /// headers (already written).
  Stream<void> get contactsChanged => _contactsChanged.stream;

  /// Own-device control messages other services act on (a snapshot
  /// request, history transfer). Emitted after the transaction committed.
  Stream<OwnControlMessage> get ownControls => _ownControls.stream;

  /// Reactions of OTHER people (and our other devices) just applied; feeds
  /// the local notification. Never carries a message row: a reaction is
  /// not a message.
  Stream<AppliedReaction> get appliedReactions => _reactions.stream;
  Stream<Object> get errors => _errors.stream;
  Future<void> _pending = Future.value();

  void start() {
    _subscription ??= _incoming.listen((data) {
      _pending = process(data);
    });
  }

  /// THE entry of every inbound delivery (hub stream, background sync):
  /// one decrypt path, always inside the database's processing queue, so a
  /// ratchet step is never taken twice or concurrently with a send.
  ///
  /// [acknowledge] replaces the inbox's own acknowledgement for this
  /// delivery: a message fetched over HTTP while the hub is down is
  /// acknowledged over HTTP too. Never throws; a failure is the outcome.
  Future<InboxOutcome> process(
    Map<String, dynamic> data, {
    Future<void> Function(String senderId, String messageId)? acknowledge,
  }) => MessageProcessingQueue.forDatabase(
    _db,
  ).run(() => _handleIncoming(data, acknowledge ?? _acknowledge));

  /// Hands own-device control messages that no consumer has taken yet to
  /// [ownControls] (spec 2026-12-19-background-sync): a request handled
  /// while nobody listened (a push wake without the app) would otherwise be
  /// gone, because its `control:` marker is committed and it was
  /// acknowledged. Call once the consumers listen. A row is deleted when
  /// it was handed over, like a live one.
  Future<void> replayOwnControls() async {
    if (!_ownControls.hasListener) return;
    final rows = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.like('$ownControlJournalPrefix%'))).get();
    for (final row in rows) {
      try {
        final json = jsonDecode(row.value) as Map<String, dynamic>;
        _ownControls.add(
          OwnControlMessage(
            type: json['type'] as String,
            body: json['body'] as String,
            senderDeviceId: json['senderDeviceId'] as String,
          ),
        );
      } on Object {
        // An unreadable row cannot be retried into sense; drop it.
      }
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.equals(row.key))).go();
    }
  }

  Future<InboxOutcome> _handleIncoming(
    Map<String, dynamic> data,
    Future<void> Function(String, String)? acknowledge,
  ) async {
    try {
      final senderId = data['senderId'] as String?;
      final messageId = data['messageId'] as String?;
      final groupId = data['groupId'] as String?;
      if (senderId == null ||
          senderId.isEmpty ||
          messageId == null ||
          messageId.isEmpty) {
        throw const FormatException('Missing message identity');
      }
      final directory = _directory();
      // A `delete` control message never gets a messages row, so redelivery
      // (ack lost) is recognised by this marker instead of the row below.
      // Replaying it would otherwise fail in the ratchet and stay queued.
      final handled = await (_db.select(
        _db.backupState,
      )..where((s) => s.key.equals('control:$messageId'))).getSingleOrNull();
      if (handled != null) {
        await acknowledge?.call(senderId, messageId);
        return const InboxOutcome(InboxResult.duplicate);
      }
      final existing = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(messageId))).getSingleOrNull();
      if (existing != null) {
        // Rows store the sender's IDENTITY (a companion's message is filed
        // under its primary), but attribution can change between delivery and
        // redelivery (the companion was removed from the list, or the row was
        // filed while the sender was still standalone). Acking is a pure
        // queue operation here, nothing is written, so a changed attribution
        // must not leave the entry stuck on the server forever. Only a
        // redelivery that claims another GROUP stays a conflict.
        if (groupId != null && existing.conversationId != groupId) {
          throw const FormatException('Conflicting message identity');
        }
        await acknowledge?.call(senderId, messageId);
        return const InboxOutcome(InboxResult.duplicate);
      }
      // Constraint 1: a device we never talked to may be a companion of
      // somebody we know. Look it up once, before decrypting, and only then:
      // a known sender has a session, so this costs nothing per message. No
      // contact row is created here (that would mark the device as claimed).
      if (await directory.identityOf(senderId) == senderId.toLowerCase() &&
          !await _sessionManager.hasSession(senderId)) {
        try {
          await directory.refresh(senderId, ensurePinned: _ensureSession);
        } on DeviceListException {
          // The server served a list that does not verify: the sender stays
          // a standalone device, exactly as before multi-device. Attribution
          // is never forced.
        }
        // Any other error (network, 429, 5xx) is transient and propagates
        // BEFORE decrypting: nothing is decrypted, no session or ratchet step
        // exists and nothing is acked, so the message stays queued on the
        // server and is retried on reconnect. Swallowing it would file a
        // companion's messages as a stranger's forever, because later
        // messages already have a session and never refresh again.
      }
      // The server's attribution of the sender is only a HINT. If it names
      // another identity than our verified list does, our list may be stale
      // (an owner removed this companion, maybe a stolen browser): re-read it
      // so the device stops being shown as the owner as soon as it writes.
      // Attribution itself still comes only from the verified list. Same error
      // rule as above: an unverifiable list keeps the local view, anything
      // else rethrows before decrypting so the message stays queued.
      final hint = (data['senderPrimaryId'] as String?)?.toLowerCase();
      if (hint != null &&
          hint.isNotEmpty &&
          hint != await directory.identityOf(senderId)) {
        try {
          await directory.refresh(senderId, ensurePinned: _ensureSession);
        } on DeviceListException {
          // Keep the local view.
        }
      }
      // Membership was authorized by the relay when it accepted the message.
      // Current membership can differ after an offline recipient reconnects.
      Message? inserted;
      AppliedReaction? reacted;
      OwnControlMessage? ownControl;
      String? readConversation;
      final readThreads = <ThreadReadElsewhere>[];
      PreviewDeleted? previewDeleted;
      ChatDeletion? chatDeletion;
      var contactsChanged = false;
      var spaceControlQueued = false;
      var delegationQueued = false;
      BotRunState? runState;
      String? runStateSender;
      await _db.transaction(() async {
        final envelope = utf8.decode(
          base64Decode(data['encryptedBody'] as String),
        );
        final plaintext = await _sessionManager.decryptMessage(
          senderId,
          envelope,
          deferPreKeyCleanup: true,
        );
        // Constraint 2: the keys this device used (pinned by the decrypt
        // above) must be the keys its primary signed into the list. On a
        // mismatch the message is DROPPED: the ratchet step commits with this
        // transaction, so it is not decrypted again, and the caller
        // acknowledges it, but it is never stored or shown.
        try {
          await directory.assertListedKeys(senderId);
        } on DeviceListException {
          return;
        }
        final payload = jsonDecode(plaintext) as Map<String, dynamic>;
        if (payload['v'] != 1 ||
            payload['id'] != messageId ||
            payload['groupId'] != groupId ||
            payload['body'] is! String) {
          throw const FormatException(
            'Encrypted message context does not match delivery',
          );
        }
        var type = payload['type'] as String? ?? 'text';
        // 'delete', 'edit', 'reaction', 'pin' and 'poll-vote' are control
        // messages added after the first release. An OLD client throws here,
        // so the message stays queued on the server for it (accepted: that
        // client keeps showing the original message and never shows a
        // reaction, pin or vote as text).
        if (type != 'text' &&
            type != 'file' &&
            type != 'call-event' &&
            type != 'delete' &&
            type != 'edit' &&
            type != reactionType &&
            type != pinType &&
            type != pollVoteType &&
            type != groupTopicType &&
            type != profileType &&
            type != profileSyncType &&
            !spaceControlTypes.contains(type) &&
            !botDelegationControlTypes.contains(type) &&
            type != botRunStateType &&
            type != botRunQueryType &&
            !ownSyncTypes.contains(type)) {
          throw const FormatException('Unsupported message type');
        }
        var body = payload['body'] as String;
        // Preserve inline images for the bounded renderer, including edits.
        // Contract M7: media arrives as `text` + fallback body + `media`. A
        // valid object becomes a local `media` row (canonical JSON body); an
        // invalid one or a newer version keeps the fallback text, so the
        // message is never dropped and never blocks the inbox.
        if (type == 'text' && payload['media'] != null) {
          final media = MediaInfo.tryParse(payload['media']);
          if (media != null) {
            type = 'media';
            body = media.encode();
          }
        }
        // Spec 2026-11-08-chat-extras: a poll is `text` + fallback body +
        // `poll`, read exactly like media (an invalid object keeps the text).
        // Media wins when a message carries both.
        final fallbackBody = body;
        if (type == 'text' &&
            payload['media'] == null &&
            payload[pollKey] != null) {
          final poll = PollPayload.tryParse(payload[pollKey]);
          if (poll != null) {
            type = pollMessageType;
            body = poll.encode();
          }
        }
        // Spec 2026-12-08-bot-forms F1: a form request is `text` + fallback
        // body + `form`; an invalid object keeps the text. Media and polls
        // win when a message carries several objects.
        FormRequest? form;
        if (type == 'text' &&
            payload['media'] == null &&
            payload[pollKey] == null &&
            payload[formKey] != null) {
          form = FormRequest.tryParse(payload[formKey]);
          if (form != null) {
            type = formMessageType;
            body = form.encode();
          }
        }
        // Who sent it and where it belongs. `to` is honoured only for copies
        // from our own devices (DeviceDirectory.routeInbound): a peer cannot
        // steer a message into another conversation with it.
        final to = payload['to'];
        final InboundRoute route;
        try {
          route = await directory.routeInbound(
            senderDeviceId: senderId,
            groupId: groupId,
            to: to is String ? to : null,
          );
        } on DeviceListException {
          // An own copy without `to` is a bug of our own other device, not an
          // attack, and retrying cannot fix it. Drop it and let the caller
          // ack it instead of re-decrypting it until the server's TTL.
          return;
        }
        final conversationId = route.conversationId;
        if (type == profileType || type == profileSyncType) {
          await applyProfileControl(
            db: _db, type: type, body: body,
            senderIdentity: route.senderIdentityId, own: route.own,
            groupId: groupId,
          );
          await _db.into(_db.backupState).insert(
            BackupStateCompanion.insert(key: 'control:$messageId', value: '1'),
          );
          return;
        }
        // Spec 2026-11-08-contact-sync: only a device of OUR identity may
        // sync; anything else is acked and dropped. Never a row, never
        // unread, remembered by the same `control:` marker.
        if (ownSyncTypes.contains(type)) {
          if (route.own && groupId == null) {
            await _db
                .into(_db.backupState)
                .insertOnConflictUpdate(
                  BackupStateCompanion.insert(
                    key: '$ownSyncSeenPrefix${senderId.toLowerCase()}',
                    value: '1',
                  ),
                );
            if (type == contactSyncType) {
              final sync = ContactSyncPayload.decode(body);
              if (sync != null) {
                contactsChanged = await applyContactSync(_db, sync);
              }
            } else if (type == readStateType) {
              // Spec 2026-11-09-auto-resend-read-sync S3/S4: an unknown
              // conversation or an older state is ignored (still acked).
              final read = ReadStatePayload.decode(body);
              // A `v: 2` state names a thread (arch-threads.md section 4)
              // and never touches the MAIN unread count.
              if (read != null && read.threadRoot != null) {
                if (await applyThreadReadState(
                  _db,
                  read,
                  selfIdentityId: directory.selfIdentityId,
                )) {
                  readThreads.add((
                    conversationId: read.conversationId,
                    root: read.threadRoot!,
                  ));
                }
              } else if (read != null &&
                  await applyReadState(
                    _db,
                    read,
                    selfIdentityId: directory.selfIdentityId,
                  )) {
                readConversation = read.conversationId;
              }
            } else if (type == chatDeletedType) {
              // Spec 2026-11-09-delete-chats-contacts D2: only messages up
              // to `deletedAt` go; an unknown conversation is ignored.
              final deleted = ChatDeletedPayload.decode(body);
              if (deleted != null) {
                chatDeletion = await applyChatDeleted(
                  _db,
                  deleted,
                  selfIdentityId: directory.selfIdentityId,
                );
                // Its notifications can go, like after a read elsewhere.
                if (chatDeletion!.changed) {
                  readConversation = deleted.conversationId;
                  for (final root in chatDeletion!.threadRoots) {
                    readThreads.add((
                      conversationId: deleted.conversationId,
                      root: root,
                    ));
                  }
                }
              }
            } else if (type == formResponseType) {
              // Spec 2026-12-08-bot-forms F8: settles the card here too. An
              // answer that does not fit its request is ignored (acked).
              final answer = FormResponse.tryDecode(body);
              if (answer != null) {
                await applyFormResponse(
                  _db,
                  answer,
                  selfIdentityId: directory.selfIdentityId,
                );
              }
            } else {
              ownControl = OwnControlMessage(
                type: type,
                body: body,
                senderDeviceId: senderId.toLowerCase(),
              );
              // Journal: committed with the `control:` marker below, so
              // the request survives when nobody listens right now (a
              // push wake without the app) and is replayed at the next
              // start ([replayOwnControls]).
              await _db
                  .into(_db.backupState)
                  .insertOnConflictUpdate(
                    BackupStateCompanion.insert(
                      key: '$ownControlJournalPrefix$messageId',
                      value: jsonEncode({
                        'type': type,
                        'body': body,
                        'senderDeviceId': senderId.toLowerCase(),
                      }),
                    ),
                  );
            }
          }
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'control:$messageId',
                  value: '1',
                ),
              );
          return;
        }
        // arch-spaces-channels.md 5.4: a key message is a single-device
        // send (never a group fan-out). It is queued here, in this
        // transaction, and checked by SpaceService after the commit (that
        // check needs the network). No row, no unread, no notification.
        // arch-delegation.md 3.2: a bot's delegation state is a single-device
        // control message, queued here and checked by BotDelegationService
        // after the commit. No row, no unread, no notification.
        // arch-steering-model.md 2.3: a bot's run state is a single-device
        // control message (never a group fan-out): no row, no unread, no
        // notification. It is applied after the commit, attributed to the
        // AUTHENTICATED sender (the store drops a state naming another
        // bot). A query is for bots; one reaching the app is only acked.
        if (type == botRunStateType || type == botRunQueryType) {
          if (type == botRunStateType && groupId == null && !route.own) {
            runState = BotRunState.decode(body);
            runStateSender = route.senderIdentityId;
          }
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'control:$messageId',
                  value: '1',
                ),
              );
          return;
        }
        if (botDelegationControlTypes.contains(type)) {
          final queue = _botDelegations;
          if (queue != null &&
              groupId == null &&
              type == botDelegationStateType) {
            await queue.enqueue(
              messageId: messageId,
              body: body,
              senderDeviceId: senderId,
              senderIdentityId: route.senderIdentityId,
            );
            delegationQueued = true;
          }
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'control:$messageId',
                  value: '1',
                ),
              );
          return;
        }
        if (spaceControlTypes.contains(type)) {
          final queue = _spaceControls;
          if (queue != null && groupId == null) {
            await queue.enqueue(
              messageId: messageId,
              type: type,
              body: body,
              senderDeviceId: senderId,
              senderIdentityId: route.senderIdentityId,
            );
            spaceControlQueued = true;
          }
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'control:$messageId',
                  value: '1',
                ),
              );
          return;
        }
        // Control messages never create a row and never touch unreadCount.
        // Legitimate or not, each is acked and remembered by a `control:`
        // marker, so a redelivery is a no-op.
        if (type == 'delete' ||
            type == 'edit' ||
            type == reactionType ||
            type == pinType ||
            type == pollVoteType ||
            type == groupTopicType) {
          switch (type) {
            case 'delete':
              previewDeleted = await _applyDelete(
                targetId: payload['body'] as String,
                senderId: route.senderIdentityId,
                conversationId: conversationId,
                selfIdentityId: directory.selfIdentityId,
              );
            case 'edit':
              // Contract section 1 of agent messaging.
              await _applyEdit(
                payload: payload,
                senderId: route.senderIdentityId,
                conversationId: conversationId,
              );
            case pinType:
              // Spec 2026-11-08-chat-extras: never moves the chat either.
              await _applyPin(
                payload: payload,
                senderId: route.senderIdentityId,
                conversationId: conversationId,
                groupId: groupId,
              );
            case groupTopicType:
              // Spec 2026-11-13-group-topics: checked against the server's
              // record; a network error there throws (message stays queued).
              await applyGroupTopic(
                _db,
                api: _api,
                payload: payload,
                groupId: groupId,
                conversationId: conversationId,
                senderIdentityId: route.senderIdentityId,
              );
            case pollVoteType:
              await _applyVote(
                payload: payload,
                senderId: route.senderIdentityId,
                conversationId: conversationId,
                groupId: groupId,
              );
            default:
              // Spec 2026-11-07-message-reactions: also never moves the chat.
              reacted = await _applyReaction(
                payload: payload,
                senderId: route.senderIdentityId,
                conversationId: conversationId,
                groupId: groupId,
              );
          }
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'control:$messageId',
                  value: '1',
                ),
              );
          return;
        }
        if (type == 'file') Attachment.decode(payload['body'] as String);
        final now = DateTime.now();
        final createdAt =
            DateTime.tryParse(payload['createdAt'] as String? ?? '') ?? now;
        final conversation = await (_db.select(
          _db.conversations,
        )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
        if (conversation == null) {
          await _db
              .into(_db.conversations)
              .insert(
                ConversationsCompanion.insert(
                  id: conversationId,
                  type: groupId == null ? 'direct' : 'group',
                  title: Value(
                    groupId == null ? null : payload['groupName'] as String?,
                  ),
                ),
              );
        } else if (conversation.type !=
            (groupId == null ? 'direct' : 'group')) {
          throw const FormatException('Conflicting conversation type');
        }
        // No polls in business conversations (v1, like reactions): the
        // archive only has the text, so this device shows the text too.
        if (type == pollMessageType && conversation?.organizationId != null) {
          type = 'text';
          body = fallbackBody;
        }
        // Spec 2026-12-08-bot-forms F5: no forms in business conversations
        // (archived for audit), none from our own devices, and a sensitive
        // one only in a 1:1 chat; the rest keeps the sender's fallback text.
        if (type == formMessageType &&
            (conversation?.organizationId != null ||
                route.own ||
                (form!.sensitive && groupId != null))) {
          type = 'text';
          body = fallbackBody;
        }
        // WHY defensive: replyTo is attacker-controlled JSON; a malformed one
        // must drop the quote, never the message. The preview is the SENDER's
        // claim about what was quoted (same limit as WhatsApp): we cannot
        // verify it against the original, which we may not even have.
        final replyTo = payload['replyTo'];
        String? replyToId, replySenderId, replyPreview;
        if (replyTo is Map &&
            replyTo['id'] is String &&
            replyTo['senderId'] is String &&
            replyTo['preview'] is String) {
          replyToId = replyTo['id'] as String;
          replySenderId = replyTo['senderId'] as String;
          final preview = replyTo['preview'] as String;
          replyPreview = preview.length > maxReplyPreview
              ? preview.substring(0, maxReplyPreview)
              : preview;
        }
        // Threads (arch-threads.md section 2): an event is handled whole
        // here (its system line may be refused), a reply is stored with its
        // root and counted in its thread instead of the main timeline.
        final placement = await _threads.place(
          conversation: (await (_db.select(
            _db.conversations,
          )..where((c) => c.id.equals(conversationId))).getSingle()),
          payload: payload,
          messageId: messageId,
          senderIdentityId: route.senderIdentityId,
          selfIdentityId: directory.selfIdentityId,
          own: route.own,
          wireType: payload['type'] as String? ?? 'text',
          localType: type,
          createdAt: createdAt,
          replyToId: replyToId,
          replyPreview: replyPreview,
        );
        if (placement is ThreadEventHandled) {
          inserted = placement.line;
          if (inserted != null) _threads.rememberEvent(inserted!);
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'control:$messageId',
                  value: '1',
                ),
              );
          return;
        }
        final threadRoot = placement is ThreadReply ? placement.rootId : null;
        await _db
            .into(_db.messages)
            .insert(
              MessagesCompanion.insert(
                id: messageId,
                conversationId: conversationId,
                senderId: route.senderIdentityId,
                body: Value(body),
                type: Value(type),
                // A copy of what our other device sent is OUR message: shown
                // as sent, like on the device that wrote it.
                status: Value(route.own ? 'sent' : 'delivered'),
                createdAt: createdAt,
                receivedAt: Value(route.own ? null : now),
                replyToId: Value(replyToId),
                replySenderId: Value(replySenderId),
                replyPreview: Value(replyPreview),
                forwarded: Value(payload['forwarded'] == true),
                // Stored for every sender; the chat renders them only under
                // a BOT's message (a human's buttons could phish). Invalid
                // entries are dropped by parseActions, never the message.
                actionsJson: Value(
                  type == 'text'
                      ? encodeActionsJson(parseActions(payload['actions']))
                      : null,
                ),
                threadRootId: Value(threadRoot),
              ),
            );
        // Mentions spec section 3: the ids and the sender's tokens are kept
        // next to the row (same transaction), so the chat can draw chips
        // with this viewer's names. Plain text only: other types show a
        // fallback or structured body, never the sender's text.
        if (type == 'text') {
          await writeMentions(
            _db,
            conversationId,
            messageId,
            MessageMentions.fromPayload(payload),
          );
        }
        await (_db.update(
          _db.conversations,
        )..where((c) => c.id.equals(conversationId))).write(
          ConversationsCompanion(
            lastMessageAt: Value(now),
            // A call-event is a log line and an own copy was written by us:
            // neither is something to "read" (H2).
            unreadCount: Value(
              (conversation?.unreadCount ?? 0) +
                  (route.own || type == 'call-event' || threadRoot != null
                      ? 0
                      : 1),
            ),
          ),
        );
        inserted = await (_db.select(
          _db.messages,
        )..where((m) => m.id.equals(messageId))).getSingle();
        if (threadRoot != null) {
          await _threads.afterReply(
            message: inserted!,
            payload: payload,
            own: route.own,
            selfIdentityId: directory.selfIdentityId,
          );
        }
      });
      await _sessionManager.finalizePreKeyCleanup();
      if (inserted != null) _persisted.add(inserted!);
      if (inserted?.type == 'media') {
        // Auto downloads are best effort and must never suppress the ack of
        // this committed row, even if a consumer's callback throws.
        try { onMediaStored?.call(inserted!); } catch (_) {}
      }
      if (reacted != null) _reactions.add(reacted!);
      if (contactsChanged) _contactsChanged.add(null);
      if (ownControl != null && _ownControls.hasListener) {
        _ownControls.add(ownControl!);
        await (_db.delete(
              _db.backupState,
            )..where((s) => s.key.equals('$ownControlJournalPrefix$messageId')))
            .go();
      }
      if (previewDeleted != null) _previewsDeleted.add(previewDeleted!);
      readThreads.forEach(_threadsReadElsewhere.add);
      if (readConversation != null) _readElsewhere.add(readConversation!);
      final removedMedia = chatDeletion?.removedMedia ?? const [];
      if (removedMedia.isNotEmpty) {
        // After the commit: files are not database state (best effort).
        await deleteRemovedMedia(
          _db,
          _media ?? MediaService.instance,
          removedMedia,
        );
      }
      await acknowledge?.call(senderId, messageId);
      if (spaceControlQueued) unawaited(_spaceControls!.drain());
      if (delegationQueued) unawaited(_botDelegations!.drain());
      final state = runState;
      if (state != null) {
        _botRuns.apply(state, senderIdentityId: runStateSender!);
      }
      return InboxOutcome(
        inserted != null ? InboxResult.stored : InboxResult.handled,
        message: inserted,
        reaction: reacted,
      );
    } catch (error) {
      // Leave failures queued on the server; never report corrupt ciphertext as delivered.
      _errors.add(error);
      return InboxOutcome(InboxResult.failed, error: error);
    }
  }

  Future<void> _ensureSession(String deviceId) async {
    final api = _api;
    if (api == null) throw StateError('No API client to fetch a key bundle.');
    if (!await _sessionManager.hasSession(deviceId)) {
      await _sessionManager.initiateSession(
        deviceId,
        await api.getKeyBundle(deviceId),
      );
    }
  }

  /// Tombstones [targetId] if, and only if, the delete is legitimate.
  /// Illegitimate deletes are silently ignored (the caller still acks them so
  /// they leave the server queue). Answers the notification target that
  /// may still show the deleted text (see [previewsDeleted]), else null.
  Future<PreviewDeleted?> _applyDelete({
    required String targetId,
    required String senderId,
    required String conversationId,
    required String selfIdentityId,
  }) async {
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(targetId))).getSingleOrNull();
    if (target == null) return null;
    // SECURITY: the relay authenticates only the sender of THIS control
    // message, so we must check the target is that sender's own message in
    // that same conversation. Without it any contact could erase anybody's
    // messages by guessing or learning an id.
    if (target.conversationId != conversationId ||
        target.senderId != senderId) {
      return null;
    }
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
    // Business conversations are archived for audit; they never support
    // deleting for everyone (the client does not send it either).
    if (conversation == null || conversation.organizationId != null) {
      return null;
    }
    await tombstoneMessage(_db, targetId);
    final root = target.threadRootId;
    // "Newer" = stored later (rowid): that is the order notifications
    // replaced each other in, and timestamps are whole seconds.
    final rowId =
        await (_db.selectOnly(_db.messages)
              ..addColumns([_db.messages.rowId])
              ..where(_db.messages.id.equals(targetId)))
            .map((r) => r.read(_db.messages.rowId))
            .getSingle();
    // Log lines (a call, a device change) never replace a notification.
    final newer =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversationId) &
                    (root == null
                        ? m.threadRootId.isNull()
                        : m.threadRootId.equals(root)) &
                    m.senderId.equals(selfIdentityId).not() &
                    m.deleted.equals(false) &
                    m.type.isNotIn(const ['call-event', 'device-change']) &
                    m.rowId.isBiggerThanValue(rowId ?? 0),
              )
              ..limit(1))
            .get();
    final PreviewDeleted? preview = newer.isEmpty
        ? (conversationId: conversationId, root: root)
        : null;
    if (target.type == 'media') {
      // After the transaction (the caller's), outside its zone: the file
      // is not part of the database state and must not hold it open.
      final media = _media ?? MediaService.instance;
      Zone.root.run(
        () => unawaited(
          Future(
            () => deleteUnreferencedMedia(_db, media, target.body, targetId),
          ),
        ),
      );
    }
    return preview;
  }

  /// Applies a `type: reaction` if it is legitimate and newer than the
  /// stored one; anything else is dropped silently (the caller still acks).
  /// Returns what was applied, for the notification.
  Future<AppliedReaction?> _applyReaction({
    required Map<String, dynamic> payload,
    required String senderId,
    required String conversationId,
    required String? groupId,
  }) async {
    final reaction = ReactionPayload.decode(payload['body']);
    if (reaction == null) return null;
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
    // A reaction never opens a conversation, and business conversations
    // have none in v1 (the archive would need them too).
    if (conversation == null ||
        conversation.organizationId != null ||
        conversation.type != (groupId == null ? 'direct' : 'group')) {
      return null;
    }
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(reaction.targetId))).getSingleOrNull();
    // SECURITY: the reactor is the AUTHENTICATED sender, so nobody can react
    // in someone else's name. The target must live in this very
    // conversation; a target that has not arrived yet is stored anyway and
    // shows only under a message of this conversation (ChatController).
    if (target != null &&
        (target.conversationId != conversationId ||
            target.deleted ||
            !reactableTypes.contains(target.type))) {
      return null;
    }
    final createdAt = DateTime.tryParse(payload['createdAt'] as String? ?? '');
    // Read before applying: only a FIRST reaction of this sender on this
    // message may notify (spec 2026-11-11-bot-ack-reactions N3).
    final previous = await reactionOf(_db, reaction.targetId, senderId);
    final applied = await applyReaction(
      _db,
      messageId: reaction.targetId,
      reactorId: senderId,
      conversationId: conversationId,
      emoji: reaction.emoji,
      reactedAt: (createdAt ?? DateTime.now()).millisecondsSinceEpoch,
    );
    if (!applied) return null;
    // A reaction to a thread reply notifies under that thread's own
    // setting (review 5 of 1.8.0): read here, in the same transaction as
    // the reaction, because the notification service has no database.
    final root = target?.threadRootId;
    final thread = root == null
        ? null
        : await threadRow(_db, conversationId, root);
    return AppliedReaction(
      conversationId: conversationId,
      reactorId: senderId,
      emoji: reaction.emoji,
      target: target,
      replaced: previous != null,
      threadNotify: thread == null
          ? null
          : ThreadNotifyMode.parse(thread.notify),
    );
  }

  /// The conversation a pin or vote may change: known, not business, and of
  /// the kind the delivery claims. Null otherwise (the caller drops it).
  Future<Conversation?> _controlConversation(
    String conversationId,
    String? groupId,
  ) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null ||
        conversation.organizationId != null ||
        conversation.type != (groupId == null ? 'direct' : 'group')) {
      return null;
    }
    return conversation;
  }

  /// Applies a `type: pin` if it is legitimate and newer than the stored
  /// state; anything else is dropped silently (the caller still acks).
  Future<void> _applyPin({
    required Map<String, dynamic> payload,
    required String senderId,
    required String conversationId,
    required String? groupId,
  }) async {
    final pin = PinPayload.decode(payload['body']);
    if (pin == null) return;
    if (await _controlConversation(conversationId, groupId) == null) return;
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(pin.targetId))).getSingleOrNull();
    // Any member may pin (spec decision); the pinner is the AUTHENTICATED
    // sender. A known target must live in this very conversation; an
    // unknown one is stored and shows only once it arrives here.
    if (target != null &&
        (target.conversationId != conversationId ||
            target.deleted ||
            !pinnableTypes.contains(target.type))) {
      return;
    }
    final createdAt = DateTime.tryParse(payload['createdAt'] as String? ?? '');
    await applyPin(
      _db,
      conversationId: conversationId,
      messageId: pin.targetId,
      pinned: pin.pinned,
      pinnedBy: senderId,
      changedAt: (createdAt ?? DateTime.now()).millisecondsSinceEpoch,
    );
  }

  /// Applies a `type: poll-vote` if it is legitimate and newer than the
  /// voter's stored vote; anything else is dropped silently.
  Future<void> _applyVote({
    required Map<String, dynamic> payload,
    required String senderId,
    required String conversationId,
    required String? groupId,
  }) async {
    final vote = PollVotePayload.decode(payload['body']);
    if (vote == null) return;
    if (await _controlConversation(conversationId, groupId) == null) return;
    final poll = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(vote.pollId))).getSingleOrNull();
    // SECURITY: the voter is the AUTHENTICATED sender, so nobody votes in
    // someone else's name; the poll must be in this conversation. A vote
    // for a poll that has not arrived yet is stored and checked when shown.
    if (poll != null) {
      final parsed = poll.type == pollMessageType
          ? PollPayload.tryDecode(poll.body)
          : null;
      if (poll.conversationId != conversationId ||
          poll.deleted ||
          parsed == null ||
          !voteFits(parsed, vote.options)) {
        return;
      }
    }
    final createdAt = DateTime.tryParse(payload['createdAt'] as String? ?? '');
    await applyVote(
      _db,
      pollId: vote.pollId,
      voterId: senderId,
      conversationId: conversationId,
      options: vote.options,
      votedAt: (createdAt ?? DateTime.now()).millisecondsSinceEpoch,
    );
  }

  /// Applies a `type: edit` (contract section 1) if, and only if, it is
  /// legitimate; anything else is dropped silently (the caller still acks).
  Future<void> _applyEdit({
    required Map<String, dynamic> payload,
    required String senderId,
    required String conversationId,
  }) async {
    final targetId = parseEditOf(payload['editOf']);
    if (targetId == null) return;
    final target = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(targetId))).getSingleOrNull();
    if (target == null) return;
    // SECURITY: same reasoning as _applyDelete. The relay authenticates only
    // the sender of THIS message, so the target must be that sender's own
    // message in this very conversation. Only plain text is editable: a file
    // body is an encoded attachment and a tombstone stays deleted.
    if (target.conversationId != conversationId ||
        target.senderId != senderId ||
        target.type != 'text' ||
        target.deleted) {
      return;
    }
    // A missing / unparsable createdAt falls back to "now", like a normal
    // message does; it still loses against a later, correctly dated edit.
    final editedAt =
        DateTime.tryParse(payload['createdAt'] as String? ?? '') ??
        DateTime.now();
    // Out-of-order delivery: progress edits of a bot arrive in any order,
    // the newest one must win. WHY compared at whole seconds and ties
    // applied: drift stores DateTime with second precision, and a bot's final
    // answer can follow its last progress edit within the same second. Both
    // come from one sender over one ordered ratchet, so within a second the
    // arrival order is the sending order; a true duplicate never gets here
    // (the `control:` marker acks it before decrypting).
    final previous = target.editedAt;
    final seconds = DateTime.fromMillisecondsSinceEpoch(
      editedAt.millisecondsSinceEpoch ~/ 1000 * 1000,
      isUtc: true,
    );
    if (previous != null && seconds.isBefore(previous)) return;
    await (_db.update(_db.messages)..where((m) => m.id.equals(targetId))).write(
      MessagesCompanion(
        body: Value(payload['body'] as String),
        editedAt: Value(editedAt),
        // Key present = replace the buttons (an empty list removes them,
        // e.g. after an approval was answered); key absent = keep them.
        actionsJson: payload.containsKey('actions')
            ? Value(encodeActionsJson(parseActions(payload['actions'])))
            : const Value.absent(),
      ),
    );
    // Key present = replace the mentions (an empty list removes them), key
    // absent = keep them, like the buttons (mentions spec section 2).
    if (payload.containsKey('mentions')) {
      await writeMentions(
        _db,
        conversationId,
        targetId,
        MessageMentions.fromPayload(payload),
      );
    }
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    await _pending;
    await _persisted.close();
    await _reactions.close();
    await _errors.close();
    await _contactsChanged.close();
    await _ownControls.close();
    await _previewsDeleted.close();
    await _readElsewhere.close();
    await _threadsReadElsewhere.close();
  }
}
