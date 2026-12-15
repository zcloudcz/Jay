import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Locale;

import 'package:calltype_core/crypto/group_cipher.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/messaging/group_topic.dart' show groupTopicType;
import 'package:calltype_core/messaging/thread.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/organization_api.dart';
import 'package:calltype_core/network/signalr_client.dart'
    show SilentMethodUnsupported;
import 'package:calltype_core/search/message_search.dart'
    show DriftMessageSource, SearchDirectory;
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';

import '../../core/network/signalr_client.dart';
import '../../l10n/app_localizations.dart';
import '../media/media_message.dart';
import '../media/media_service.dart';
import '../threads/thread_outbox.dart';
import '../threads/thread_store.dart' show applyOwnThreadReply, threadRow;
import 'message_inbox_service.dart' show MessageProcessingQueue;
import 'polls.dart';

/// BackupState key prefix of an own message that must NOT be resent
/// automatically (spec 2026-11-09-auto-resend-read-sync, R3/R4):
/// `sendfail:<messageId>` = the reason. The bubble then shows the manual
/// "send again" button. Local only, never backed up.
const sendFailPrefix = 'sendfail:';

/// backup_state prefix of an `ask:` disclosure's confirmed sources (JSON
/// list of `{m: messageId, c: conversationId}`), local only: every send
/// attempt rechecks them (see MessageSender._recheckAskSources).
const askSourcesPrefix = 'asksrc:';

/// Reasons under [sendFailPrefix] that end an `ask:` disclosure for good:
/// a recheck of its sources denied it (see MessageSender._denyAsk). Unlike
/// every other stored reason, these also stop a MANUAL retry.
const askDisclosureFailures = {'ask_source_gone', 'ask_sources_invalid'};

/// backup_state prefix linking a thread reply to the `unarchive` event that
/// must be delivered before it (see MessageSender._reopenThreadFor).
const reopenPrefix = 'reopen:';

/// backup_state key `<prefix><conversationId>:<rootId>` -> the id of the
/// `unarchive` event of that thread that is not delivered yet: every reply
/// into the thread sends it first (see `_reopenThreadFor`).
const reopenThreadPrefix = 'reopenthread:';

/// Reason an OLDER app (up to 1.2.0) stored under [sendFailPrefix] when its
/// 24 h window of automatic resends ended. This app never stores it (there
/// is no window any more, spec 2026-12-15-send-reliability D3); the rows
/// that carry it keep their manual button and get a line saying why.
const sendFailExpired = 'expired';

/// Reason stored when a media message could not go out because its upload
/// is no longer on the server and cannot be made again (see
/// MessageSender._renewExpiredMedia).
const sendFailMediaExpired = 'media_expired';

/// Reason stored when the local file of an upload that still needs it is
/// gone (web after a reload: the session kept it in memory only). The
/// upload can never finish; the user attaches the file again.
const sendFailMediaSourceMissing = 'media_source_missing';

/// Server error codes of a 4xx answer that pass with time although their
/// status says "your request is wrong" (spec 2026-12-15-send-reliability
/// D4): a quota frees itself when older uploads expire (a renewed upload
/// can hit it while the blob it replaces still counts), a key rotation
/// ends with its commit.
const _transientHttpCodes = {
  'media_quota_exceeded',
  'media_storage_full',
  'media_rate_limited',
  'rekey_pending',
  'rekey_in_progress',
};

/// How one send attempt ended.
enum SendStatus {
  /// Delivered to the hub; the row is `sent`.
  sent,

  /// Nothing was attempted: the row is gone, not ours, already sent, or
  /// another attempt for it is running.
  skipped,

  /// Failed for a reason that may go away (network, hub down, timeout, 5xx,
  /// a device list that stayed stale): the row is `failed`, an automatic
  /// resend may follow.
  transient,

  /// Failed for a reason a resend cannot fix: the row is `failed` and
  /// remembered under [sendFailPrefix].
  permanent,
}

class SendOutcome {
  const SendOutcome(this.status, {this.error, this.reason});

  static const sent = SendOutcome(SendStatus.sent);
  static const skipped = SendOutcome(SendStatus.skipped);

  final SendStatus status;

  /// What the attempt threw (hub errors carry their code in the text).
  final Object? error;

  /// The stored reason of a [SendStatus.permanent] failure.
  final String? reason;
}

/// A send that can never succeed as it is (the conversation is gone, this
/// device may not send there, the message itself is invalid).
class PermanentSendError implements Exception {
  const PermanentSendError(this.reason);
  final String reason;

  @override
  String toString() => 'PermanentSendError: $reason';
}

/// Hub error texts (see MessengerHub) after which an automatic resend is
/// pointless: they depend on membership, organization policy or the message
/// itself, never on the network.
const _permanentHubErrors = {
  'audit_recipient_missing': 'audit_recipient_missing',
  'business_conversation_required': 'business_conversation_required',
  'not_a_business_member': 'not_a_business_member',
  'fanout_too_many_devices': 'fanout_too_many_devices',
  'Sender and recipients must be group members': 'not_a_member',
  'Group message exceeds maximum member count': 'too_many_members',
  'Invalid encrypted payload': 'invalid_payload',
  'Conversation must be a device or group UUID': 'invalid_conversation',
  // Spec 2026-12-15-send-reliability D4: a read-only channel stays read
  // only until somebody unarchives it, and a peer that became another
  // identity's companion is no conversation partner any more. Neither
  // passes with time, so the bubble says so instead of "sending".
  'channel_archived': 'channel_archived',
  'recipient_is_not_primary': 'recipient_is_not_primary',
};

/// The hub's answer to a fan-out that carries no payload (MessengerHub
/// .FanoutAsync). A server before spec 2026-12-15-send-reliability B1
/// gives it AFTER its completeness check passed, see
/// [MessageSender._sendToNobody].
const _emptyFanoutRefusal = 'Fan-out payloads must target declared recipients';

/// The reason [error] makes a send permanently impossible, or null when a
/// later attempt may succeed. WHY `auditor_unavailable` is NOT here: the
/// auditor being down is an availability problem (the hub fails closed
/// until it is back), exactly what an automatic resend is for.
String? permanentSendFailure(Object error) {
  if (error is MediaCancelled) return 'media_cancelled';
  if (error is PermanentSendError) return error.reason;
  if (error is DioException) {
    final code = error.response?.statusCode;
    final body = error.response?.data;
    if (body is Map && _transientHttpCodes.contains(body['code'])) return null;
    // 401 is refreshed by the client, 408 and 429 pass with time.
    if (code != null &&
        code >= 400 &&
        code < 500 &&
        code != 401 &&
        code != 408 &&
        code != 429) {
      return 'http_$code';
    }
    return null;
  }
  final text = error.toString();
  for (final MapEntry(:key, :value) in _permanentHubErrors.entries) {
    if (text.contains(key)) return value;
  }
  return null;
}

/// What the chat shows under a message that failed for good (spec
/// 2026-12-15-send-reliability D5), from its stored [reason]; null for a
/// reason that needs no words (the user cancelled the upload himself).
String? sendFailureText(AppLocalizations l10n, String reason) =>
    switch (reason) {
      'media_cancelled' => null,
      // WHY a line here too: the redirect notice with its action is shown
      // by the chat that made the attempt. A background resend that the
      // policy refused has no such chat, and the bubble would be a failed
      // one without a word (the chat screen adds the action next to it).
      'business_conversation_required' =>
        l10n.hubErrorBusinessConversationRequired,
      'not_a_member' ||
      'conversation_missing' ||
      'http_403' ||
      'http_404' => l10n.chatSendFailNotMember,
      'channel_archived' => l10n.spaceArchivedSend,
      'fanout_too_many_devices' => l10n.spaceDeviceLimit,
      'audit_recipient_missing' => l10n.hubErrorAuditRecipientMissing,
      sendFailExpired => l10n.chatSendFailExpired,
      sendFailMediaExpired ||
      sendFailMediaSourceMissing => l10n.chatSendFailMediaExpired,
      _ => l10n.chatSendFailRejected,
    };

/// Which own messages have a send running or are owned by a flow that is
/// still deciding about them, per device database (like
/// [MessageProcessingQueue]). Lets the chat screen, the automatic resend
/// and a manual tap never send the same message twice at once (R5).
class OutboxRegistry {
  static final _registries = Expando<OutboxRegistry>();
  static OutboxRegistry forDatabase(AppDatabase db) =>
      _registries[db] ??= OutboxRegistry();

  final _inFlight = <String>{};
  final _held = <String>{};

  /// A send of [messageId] is running, or a control flow holds it.
  bool busy(String messageId) =>
      _inFlight.contains(messageId) || _held.contains(messageId);

  /// A transient control row (reaction, pin, vote, edit, delete) belongs to
  /// the flow that created it until that flow dropped it: it restores or
  /// finishes the local state itself, so no automatic resend may touch it.
  void hold(String messageId) => _held.add(messageId);
  void release(String messageId) => _held.remove(messageId);
}

/// `mediaup:<messageId>`: where the local copy of an unfinished upload is
/// and whether it finished (media contract 4.1).
Future<void> storeUploadState(
  AppDatabase db,
  String messageId, {
  required String folder,
  bool uploaded = false,
}) => db
    .into(db.backupState)
    .insertOnConflictUpdate(
      BackupStateCompanion.insert(
        key: 'mediaup:$messageId',
        value: jsonEncode({'folder': folder, 'uploaded': uploaded}),
      ),
    );

/// Removes a transient control row with everything that belongs to it.
Future<void> dropControlRow(AppDatabase db, String controlId) async {
  await (db.delete(db.messages)..where((m) => m.id.equals(controlId))).go();
  await (db.delete(db.backupState)..where(
        (s) => s.key.isIn([
          'outbox:$controlId',
          'extra:$controlId',
          '$sendFailPrefix$controlId',
        ]),
      ))
      .go();
}

/// The one send path of own chat messages (spec R9): upload of a media
/// row, encryption into the stored outbox (`outbox:<id>`, resent byte for
/// byte), fan-out with stale repair, the business fallback. Not bound to
/// a conversation or a screen, so the chat screen and the app-wide
/// [ResendService] share it. Stateless apart from its references.
class MessageSender {
  MessageSender({
    required AppDatabase database,
    required SignalRClient signalRClient,
    required SessionManager sessionManager,
    required ApiClient apiClient,
    required DeviceDirectory directory,
    void Function(Set<String> required)? onStale,
    void Function(String deviceId)? onMissingOwnDevice,
    MediaService? media,
    DateTime Function()? clock,
  }) : _db = database,
       _clock = clock ?? DateTime.now,
       _signalR = signalRClient,
       _sessions = sessionManager,
       _api = apiClient,
       _directory = directory,
       _onStale = onStale,
       media = media ?? MediaService.instance,
       _fanout = FanoutSender(
         directory: directory,
         sessions: sessionManager,
         apiClient: apiClient,
         // Only OUR OWN listed companion that vanished is the user's business
         // (it may have deleted itself); a contact's missing device is just
         // skipped. Fire-and-forget: this runs inside the processing queue.
         // Zone.root: the call happens inside the send's db.transaction, and
         // drift binds database work to the transaction of the current zone,
         // which is closed by the time this unawaited write would run.
         onMissingDevice: (deviceId) => Zone.root.run(
           () =>
               unawaited(_reportIfOwn(deviceId, directory, onMissingOwnDevice)),
         ),
       );

  final AppDatabase _db;
  final SignalRClient _signalR;
  final SessionManager _sessions;
  final ApiClient _api;
  final DeviceDirectory _directory;
  final FanoutSender _fanout;
  final MediaService media;
  final DateTime Function() _clock;

  /// A finished upload with less than this left on the server is uploaded
  /// again before its message goes out: the recipient needs time to fetch
  /// it, and a reference to a blob that is gone is a broken bubble.
  static const mediaRenewMargin = Duration(hours: 1);

  /// Told about every `device_list_stale` answer. Must not await anything
  /// that runs in MessageProcessingQueue: it is called from inside it.
  final void Function(Set<String> required)? _onStale;

  /// Rounds of "send; on device_list_stale repair the envelopes and resend".
  /// Bounded: a server that keeps answering stale produces a visible failure,
  /// not a loop.
  static const _maxFanoutRounds = 3;

  static final _english = lookupAppLocalizations(const Locale('en'));

  String get _me => _directory.selfIdentityId;

  static Future<void> _reportIfOwn(
    String deviceId,
    DeviceDirectory directory,
    void Function(String deviceId)? report,
  ) async {
    if (await directory.identityOf(deviceId) == directory.selfIdentityId) {
      report?.call(deviceId);
    }
  }

  /// Sends (again) the own message [messageId]. A media row first finishes
  /// its upload, outside the processing queue (see [_prepareMedia]).
  /// [localizations] writes the fallback text old clients show for media
  /// and polls (English when null). Never throws.
  Future<SendOutcome> send(
    String messageId, {
    AppLocalizations? localizations,
  }) async {
    final registry = OutboxRegistry.forDatabase(_db);
    if (!registry._inFlight.add(messageId)) return SendOutcome.skipped;
    try {
      final prepared = await _prepareMedia(messageId);
      if (prepared != null) return prepared;
      return await _sendQueued(messageId, localizations ?? _english);
    } catch (e) {
      // Only reachable for database errors outside the guarded parts.
      return SendOutcome(SendStatus.transient, error: e);
    } finally {
      registry._inFlight.remove(messageId);
    }
  }

  /// Runs (or resumes) the upload of an own media row before it can be
  /// sent. Deliberately OUTSIDE MessageProcessingQueue: an upload takes
  /// minutes and must not block decrypting incoming messages. Returns null
  /// when the message may be sent now, else how this attempt ended.
  Future<SendOutcome?> _prepareMedia(String messageId) async {
    var message = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    if (message == null || message.type != 'media') return null;
    var state = await _loadUploadState(messageId);
    // No upload state: not an upload of this device that is still waiting
    // (e.g. a forwarded reference to somebody else's media).
    if (state == null) return _forwardedMediaExpired(message);
    if (state['uploaded'] == true) {
      final renewal = await _renewExpiredMedia(message);
      if (renewal == null) return null;
      if (renewal.status != SendStatus.skipped) return renewal;
      // Reset to a draft: the upload below runs like a first one.
      message = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(messageId))).getSingleOrNull();
      state = await _loadUploadState(messageId);
      if (message == null || state == null) return null;
    }
    if (message.senderId != _me ||
        (message.status != 'failed' && message.status != 'sending')) {
      return SendOutcome.skipped;
    }
    if (media.isUploading(messageId)) return SendOutcome.skipped;
    final draft = MediaInfo.tryDecode(message.body);
    final folder = state['folder'];
    if (draft == null || folder is! String) {
      return _failed(messageId, const PermanentSendError('invalid_media'));
    }
    await _status(messageId, 'sending');
    try {
      final done = await media.upload(
        messageId,
        draft,
        folder: folder,
        persist: (info, folder) => _db.transaction(() async {
          await (_db.update(_db.messages)..where((m) => m.id.equals(messageId)))
              .write(MessagesCompanion(body: Value(info.encode())));
          await storeUploadState(_db, messageId, folder: folder);
        }),
      );
      await _db.transaction(() async {
        await (_db.update(_db.messages)..where((m) => m.id.equals(messageId)))
            .write(MessagesCompanion(body: Value(done.encode())));
        await storeUploadState(_db, messageId, folder: done.id, uploaded: true);
      });
      return null;
    } catch (e) {
      // WHY looked at here and not before the upload: an upload whose
      // chunks are all on the server only needs its `complete` call and
      // works without the file. Only an attempt that really failed asks
      // whether the file is still there. A network error says nothing
      // about it and stays transient.
      if (e is! MediaCancelled &&
          e is! DioException &&
          e is! TimeoutException &&
          await _uploadSourceMissing(messageId, draft.name)) {
        return _failed(
          messageId,
          const PermanentSendError(sendFailMediaSourceMissing),
        );
      }
      // A cancel is permanent (the user stopped it), see permanentSendFailure.
      return _failed(messageId, e);
    }
  }

  /// Whether the local file of the unfinished upload of [messageId] is
  /// gone. On web an unfinished upload does not survive a reload (the
  /// session keeps files in memory): opening it then throws on every
  /// attempt, and with no give-up by age (D3) the message would be
  /// "sending" for ever. The folder is read from the stored state: the
  /// upload moves the file when the server assigns the id.
  Future<bool> _uploadSourceMissing(String messageId, String name) async {
    final folder = (await _loadUploadState(messageId))?['folder'];
    if (folder is! String) return true;
    try {
      return !await media.store.exists(folder, name);
    } catch (_) {
      return false;
    }
  }

  /// A media row without an upload state carries somebody else's upload
  /// (a forward). It waits in the outbox like any message (D3), but the
  /// server keeps that blob only for ITS retention: after it, the
  /// reference would be "sent" and a file nobody can open. This device
  /// does not own the upload and must not move the source message's local
  /// copy, so it cannot renew it: the row fails for good and nothing is
  /// sent. No margin here (unlike [mediaRenewMargin]): a forward made
  /// while the file is still there goes out as it always did.
  Future<SendOutcome?> _forwardedMediaExpired(Message message) async {
    if (message.senderId != _me ||
        (message.status != 'failed' && message.status != 'sending')) {
      return null;
    }
    final expiresAt = MediaInfo.tryDecode(message.body)?.expiresAt;
    if (expiresAt == null || expiresAt.isAfter(_clock())) return null;
    return _failed(message.id, const PermanentSendError(sendFailMediaExpired));
  }

  /// A media message whose upload FINISHED but whose send did not (the hub
  /// was down) is retried for as long as it takes (spec
  /// 2026-12-15-send-reliability D8), while the server keeps the blob only
  /// for its retention (72 h by default). Sending the old reference after
  /// that would be "sent" on this side and a file nobody can open on the
  /// other. So an upload that is gone, or nearly ([mediaRenewMargin]), is
  /// made again from the local copy, with a new id and key.
  ///
  /// Returns null when nothing had to be done, [SendOutcome.skipped] when
  /// the row was reset to a draft (the caller uploads it), or the permanent
  /// failure `media_expired` when the upload cannot be made again:
  ///  - the local copy is gone (web after a reload, storage cleared);
  ///  - the envelopes were sealed for a business group or by an old app
  ///    (no stored payload to seal again).
  ///
  /// WHY this does not ask whether the server already got the old
  /// envelopes: the device cannot know. A failed hub call may have been
  /// stored with only its answer lost, and one frame or leg of a fan-out
  /// may be stored while another is not. The renewal keeps the message id
  /// and is right, or no worse than no retry at all, for every recipient
  /// device (D8):
  ///  - the server never got its copy: it gets the renewed reference;
  ///  - the device already fetched the old copy: it has the message, with
  ///    the reference that was alive when it got it, and drops the repeat
  ///    of the id (one bubble);
  ///  - the old copy is stored but not fetched: the server keeps the copy
  ///    it stored FIRST (a same-id resend never replaces ciphertext, a
  ///    server invariant), so that device gets the old reference. That is
  ///    what any media message is for a device offline past the retention
  ///    (encrypted-media spec), with or without this retry.
  /// A NEW message id would fix the last case and break the second: a
  /// device that has the message would show it twice.
  Future<SendOutcome?> _renewExpiredMedia(Message message) async {
    if (message.senderId != _me ||
        (message.status != 'failed' && message.status != 'sending')) {
      return null;
    }
    final info = MediaInfo.tryDecode(message.body);
    final expiresAt = info?.expiresAt;
    if (info == null || info.isDraft || expiresAt == null) return null;
    if (expiresAt.subtract(mediaRenewMargin).isAfter(_clock())) return null;
    final sealed = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals('outbox:${message.id}'))).getSingleOrNull();
    var resealable = true;
    if (sealed != null) {
      try {
        final outbox = jsonDecode(sealed.value) as Map<String, dynamic>;
        resealable = outbox['fanout'] is Map;
      } catch (_) {
        resealable = false;
      }
    }
    if (!resealable || !await media.store.exists(info.id, info.name)) {
      return _failed(
        message.id,
        const PermanentSendError(sendFailMediaExpired),
      );
    }
    await _db.transaction(() async {
      await (_db.update(
        _db.messages,
      )..where((m) => m.id.equals(message.id))).write(
        MessagesCompanion(body: Value(MediaService.freshDraft(info).encode())),
      );
      // The local copy lives in the folder of the old server id.
      await storeUploadState(_db, message.id, folder: info.id);
    });
    return SendOutcome.skipped;
  }

  /// Second half of [_renewExpiredMedia]: the stored outbox still carries
  /// the envelopes of the OLD media reference. They are sealed again for
  /// the same recipients from the same payload, with only its `media`
  /// object replaced. Runs inside MessageProcessingQueue (ratchets).
  ///
  /// WHY this is right although an outbox is otherwise resent byte for
  /// byte: see [_renewExpiredMedia]. A device whose old envelope never
  /// arrives only skips that message key; a device that has the old
  /// envelope drops the new one by its message id. The `done` set of a
  /// split thread fan-out is kept: those devices were pushed once and ride
  /// the silent leg of the renewed send.
  Future<BackupStateData> _resealRenewedMedia(
    Message message,
    BackupStateData stored,
  ) async {
    if (message.type != 'media') return stored;
    final info = MediaInfo.tryDecode(message.body);
    final outbox = jsonDecode(stored.value) as Map<String, dynamic>;
    final fanout = outbox['fanout'];
    if (info == null || info.isDraft || fanout is! Map) return stored;
    final payload = jsonDecode(fanout['payload'] as String);
    if (payload is! Map<String, dynamic>) return stored;
    final old = payload['media'];
    if (old is! Map || old['id'] == info.id) return stored;
    payload['media'] = info.toJson();
    final text = jsonEncode(payload);
    final identityIds = (fanout['identityIds'] as List).cast<String>();
    await _db.transaction(() async {
      final envelopes = await _fanout.encrypt(identityIds, text);
      await (_db.update(
        _db.backupState,
      )..where((s) => s.key.equals(stored.key))).write(
        BackupStateCompanion(
          value: Value(
            jsonEncode({
              ...outbox,
              'envelopes': envelopes,
              'fanout': {...fanout, 'payload': text},
            }),
          ),
        ),
      );
    });
    return (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(stored.key))).getSingle();
  }

  Future<Map<String, dynamic>?> _loadUploadState(String messageId) async {
    final row = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals('mediaup:$messageId'))).getSingleOrNull();
    if (row == null) return null;
    try {
      return jsonDecode(row.value) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// An `ask:` disclosure is checked against its sources when the user
  /// confirms it, but a failed first send leaves it in the outbox. WHY the
  /// recheck on every attempt: by a retry the user may have left a source
  /// channel or deleted a selected message, and the excerpt must then never
  /// reach the bot (arch-canvas-search-ask.md 3.1). An ineligible disclosure
  /// loses its sealed outbox and fails for good (see [_denyAsk]).
  ///
  /// With [remote] false only the local rows are checked (no request): the
  /// last look right before the envelopes are handed to the transport.
  Future<void> _recheckAskSources(
    String messageId, {
    bool remote = true,
  }) async {
    final row =
        await (_db.select(_db.backupState)
              ..where((s) => s.key.equals('$askSourcesPrefix$messageId')))
            .getSingleOrNull();
    if (row == null) return;
    final items = <({String messageId, String conversationId})>[];
    try {
      for (final i in jsonDecode(row.value) as List) {
        final m = i as Map;
        items.add((
          messageId: m['m'] as String,
          conversationId: m['c'] as String,
        ));
      }
    } on Object {
      items.clear();
      await _denyAsk(messageId, 'ask_sources_invalid');
      throw const PermanentSendError('ask_sources_invalid');
    }
    if (items.isEmpty) return;
    final groups = <String>{};
    // The rows and conversations as they are NOW.
    Future<bool> localOk() async {
      final directory = await SearchDirectory.load(_db, selfIdentityId: _me);
      final rows = {
        for (final r in await DriftMessageSource(
          _db,
        ).byIds(items.map((i) => i.messageId)))
          r.id: r,
      };
      groups.clear();
      for (final item in items) {
        final source = rows[item.messageId];
        final conv = directory.conversations[item.conversationId];
        if (source == null ||
            source.deleted ||
            source.conversationId != item.conversationId ||
            conv == null ||
            conv.business ||
            conv.left) {
          return false;
        }
        if (conv.isGroup) groups.add(item.conversationId);
      }
      return true;
    }

    var ok = await localOk();
    if (ok && remote) {
      for (final id in groups.toList()) {
        try {
          // The group endpoint authorizes the caller, so a removal from a
          // private channel whose row is still here answers 403/404.
          await _api.getGroupMemberInfos(id);
        } on DioException catch (e) {
          final status = e.response?.statusCode;
          if (status != 403 && status != 404) rethrow;
          ok = false;
          break;
        }
      }
      // WHY again: the membership requests can take seconds, and the user
      // may delete a selected message or leave a source meanwhile. The
      // snapshot read before them must not authorize the delivery.
      if (ok) ok = await localOk();
    }
    if (ok) return;
    await _denyAsk(messageId, 'ask_source_gone');
    throw const PermanentSendError('ask_source_gone');
  }

  /// Ends a denied `ask:` disclosure: the sealed outbox goes and the denial
  /// is stored as the row's send failure, in ONE transaction.
  ///
  /// WHY the denial is terminal and not just another failed attempt: the
  /// `ask` key lives in `extra:<id>` only until the first sealing, after
  /// that only inside the sealed payload dropped here. The row keeps the
  /// excerpt as its body. Were the row retryable, a user who got the source
  /// channel back and tapped Retry would pass the recheck, and the sender
  /// would build a NEW payload from the body: the excerpt as ordinary bot
  /// input, without the `ask` marker the bot's handling depends on. A
  /// disclosure is confirmed for the sources as they were; after a denial
  /// the user asks again and confirms a fresh excerpt.
  Future<void> _denyAsk(String messageId, String reason) =>
      _db.transaction(() async {
        await _status(messageId, 'failed');
        await (_db.delete(_db.backupState)..where(
              (s) => s.key.isIn(['outbox:$messageId', 'extra:$messageId']),
            ))
            .go();
        await _db
            .into(_db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(
                key: '$sendFailPrefix$messageId',
                value: reason,
              ),
            );
      });

  /// The stored denial of an `ask:` disclosure, or null. Read by every send
  /// attempt (automatic and manual share [_sendLocked]) before anything
  /// else happens to the row.
  Future<String?> _deniedAsk(String messageId) async {
    final reason =
        (await (_db.select(_db.backupState)
                  ..where((s) => s.key.equals('$sendFailPrefix$messageId')))
                .getSingleOrNull())
            ?.value;
    return askDisclosureFailures.contains(reason) ? reason : null;
  }

  Future<Map<String, dynamic>> _loadExtra(String messageId) async {
    final row = await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals('extra:$messageId'))).getSingleOrNull();
    if (row == null) return const {};
    try {
      return jsonDecode(row.value) as Map<String, dynamic>;
    } catch (_) {
      return const {};
    }
  }

  /// Marks the row failed and remembers a permanent reason (a transient
  /// failure clears an old one: a manual retry got further than before).
  Future<SendOutcome> _failed(String messageId, Object error) async {
    final reason = permanentSendFailure(error);
    await _db.transaction(() async {
      await _status(messageId, 'failed');
      if (reason == null) {
        await (_db.delete(
          _db.backupState,
        )..where((s) => s.key.equals('$sendFailPrefix$messageId'))).go();
      } else {
        await _db
            .into(_db.backupState)
            .insertOnConflictUpdate(
              BackupStateCompanion.insert(
                key: '$sendFailPrefix$messageId',
                value: reason,
              ),
            );
      }
    });
    return SendOutcome(
      reason == null ? SendStatus.transient : SendStatus.permanent,
      error: error,
      reason: reason,
    );
  }

  Future<SendOutcome> _sendQueued(String messageId, AppLocalizations l10n) =>
      MessageProcessingQueue.forDatabase(
        _db,
      ).run(() => _sendLocked(messageId, l10n));

  /// Sends the `unarchive` event a reply into an archived thread needs
  /// first (arch-threads.md section 2: replying reopens, for every member).
  /// Null when none was needed or it went out, else the failed outcome.
  /// Runs inside MessageProcessingQueue, so the event is sent directly.
  ///
  /// WHY the event id is kept with the reply ([reopenPrefix]): inserting
  /// the event reopens the thread locally at once, so after a failed event
  /// send a retry of the reply would see an open thread and go out while
  /// recipients still see it archived. The stored dependency makes every
  /// attempt deliver the event first.
  Future<SendOutcome?> _reopenThreadFor(
    Message message,
    AppLocalizations l10n,
  ) async {
    final root = message.threadRootId;
    if (root == null || message.type == threadEventMessageType) return null;
    Future<String?> stateOf(String key) async => (await (_db.select(
      _db.backupState,
    )..where((s) => s.key.equals(key))).getSingleOrNull())?.value;
    // An event that still has to go out (failed or sending); a delivered
    // one, or one gone with a deleted chat, is no dependency any more.
    Future<bool> undelivered(String id) async {
      final event = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(id))).getSingleOrNull();
      return event != null &&
          (event.status == 'failed' || event.status == 'sending');
    }

    // WHY a second key per THREAD: the optimistic unarchive changes the
    // shared thread row, so a second reply sees an open thread. Were the
    // dependency known only to the first reply, the second would skip it
    // and reach members whose thread is still archived. Every reply into
    // the thread waits for the same pending event.
    final threadKey = '$reopenThreadPrefix${message.conversationId}:$root';
    String? eventId;
    for (final key in ['$reopenPrefix${message.id}', threadKey]) {
      final id = await stateOf(key);
      if (id == null) continue;
      if (await undelivered(id)) {
        eventId = id;
        break;
      }
      if (key == threadKey) {
        await (_db.delete(
          _db.backupState,
        )..where((s) => s.key.equals(threadKey))).go();
      }
    }
    final String pendingEvent;
    if (eventId != null) {
      pendingEvent = eventId;
    } else {
      final thread = await threadRow(_db, message.conversationId, root);
      if (thread == null || !thread.archived) return null;
      pendingEvent = await _db.transaction(() async {
        final id = await insertOwnThreadEvent(
          _db,
          conversationId: message.conversationId,
          root: root,
          event: ThreadEvent.unarchive,
          selfIdentityId: _me,
          language: l10n.localeName,
        );
        for (final key in ['$reopenPrefix${message.id}', threadKey]) {
          await _db
              .into(_db.backupState)
              .insertOnConflictUpdate(
                BackupStateCompanion.insert(key: key, value: id),
              );
        }
        return id;
      });
    }
    final registry = OutboxRegistry.forDatabase(_db);
    registry._inFlight.add(pendingEvent);
    try {
      final outcome = await _sendLocked(pendingEvent, l10n);
      if (outcome.status != SendStatus.sent) return outcome;
      await (_db.delete(
        _db.backupState,
      )..where((s) => s.key.equals(threadKey))).go();
      return null;
    } finally {
      registry._inFlight.remove(pendingEvent);
    }
  }

  Future<SendOutcome> _sendLocked(
    String messageId,
    AppLocalizations l10n,
  ) async {
    final message = await (_db.select(
      _db.messages,
    )..where((m) => m.id.equals(messageId))).getSingleOrNull();
    // A row that is `sent` or newer is never resent (R5).
    if (message == null ||
        message.senderId != _me ||
        (message.status != 'failed' && message.status != 'sending')) {
      return SendOutcome.skipped;
    }
    // A denied `ask:` disclosure stays failed whoever retries it, also
    // when its sources are readable again (see _denyAsk). The row is not
    // touched: no `sending` flicker, the stored reason stays.
    final denied = await _deniedAsk(messageId);
    if (denied != null) {
      return SendOutcome(
        SendStatus.permanent,
        error: PermanentSendError(denied),
        reason: denied,
      );
    }
    final conversationId = message.conversationId;
    await _status(messageId, 'sending');
    try {
      await _recheckAskSources(messageId);
      var stored = await (_db.select(
        _db.backupState,
      )..where((s) => s.key.equals('outbox:$messageId'))).getSingleOrNull();
      if (stored == null) {
        final conversation = await (_db.select(
          _db.conversations,
        )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
        if (conversation == null) {
          throw const PermanentSendError('conversation_missing');
        }
        final groupId = conversation.type == 'group' ? conversationId : null;
        // Business conversations stay on the per-member group call from the
        // primary: KB2 auditor rules are defined over member devices and the
        // hub refuses fan-out there. v1 keeps companions out of them.
        final business = conversation.organizationId != null;
        if (business && _directory.isCompanion) {
          throw const PermanentSendError('companion_business');
        }
        final recipients = groupId == null
            ? [conversationId]
            : (await _api.getGroupMembers(
                groupId,
              )).where((id) => id != _me).toList();
        // Spec 2026-12-15-send-reliability B1: a group whose only member
        // is this identity is a normal place to write. It is how every
        // space starts: the owner alone in the default channel (a bot
        // joins the space, not its channels). The fan-out then goes to
        // our own other devices, or to nobody (see _sendToNobody). This
        // used to end as the permanent failure `no_recipients`: "not
        // sent", and sending again failed the same way.
        // Only 1:1 and business conversations need somebody else: a
        // direct chat always has its peer, and a business group always
        // has the auditor (KB2), so "nobody" there is a broken state.
        if (recipients.isEmpty && (groupId == null || business)) {
          throw const PermanentSendError('no_recipients');
        }
        // A reply into an archived thread reopens it first (the event must
        // reach the members before the reply). Its failure fails this
        // attempt too; both rows are retried.
        if (!business) {
          final reopen = await _reopenThreadFor(message, l10n);
          if (reopen != null) {
            return _failed(messageId, reopen.error ?? StateError('reopen'));
          }
        }
        final extra = await _loadExtra(messageId);
        // arch-threads.md section 1: the `thread` key (and the root as the
        // default quote). Business conversations have no threads in v1.
        final threadKeys = business
            ? const <String, Object?>{}
            : await threadPayloadKeys(_db, message, extra: extra);
        // Contract M7: media goes out as `text` with a fallback body for old
        // clients plus the `media` object new clients read.
        final mediaInfo = message.type == 'media'
            ? MediaInfo.tryDecode(message.body)
            : null;
        if (message.type == 'media' &&
            (mediaInfo == null || mediaInfo.isDraft)) {
          throw const PermanentSendError('media_not_uploaded');
        }
        // Spec 2026-11-08-chat-extras: a poll goes out the same way, as
        // `text` with a fallback body plus the `poll` object.
        final poll = message.type == pollMessageType
            ? PollPayload.tryDecode(message.body)
            : null;
        if (message.type == pollMessageType && poll == null) {
          throw const PermanentSendError('invalid_poll');
        }
        final payload = jsonEncode({
          'v': 1,
          'id': messageId,
          'body': mediaInfo != null
              ? mediaFallbackBody(l10n, mediaInfo)
              : poll != null
              ? poll.fallbackText(l10n.pollFallbackUpdate)
              : message.body,
          'type':
              mediaInfo == null &&
                  poll == null &&
                  message.type != threadEventMessageType
              ? message.type
              : 'text',
          if (mediaInfo != null) 'media': mediaInfo.toJson(),
          if (poll != null) pollKey: poll.toJson(),
          'groupId': groupId,
          'groupName': groupId == null ? null : conversation.title,
          'createdAt': message.createdAt.toUtc().toIso8601String(),
          // Multi-device: our OTHER devices get a copy too, and only this
          // says which direct conversation it belongs to (constraint 4).
          if (groupId == null) 'to': conversationId,
          // Additive keys: old clients ignore them and show a normal message.
          if (message.replyToId != null)
            'replyTo': {
              'id': message.replyToId,
              'senderId': message.replySenderId,
              'preview': message.replyPreview ?? '',
            },
          if (message.forwarded) 'forwarded': true,
          ...threadKeys,
          // mentions / action / editOf (agent messaging contract section 1).
          ...extra,
        });
        // Section 4: a thread message is split into a loud leg (devices of
        // the participants and of this message's mentions) and a silent
        // leg; a thread event goes silent to everybody.
        final split = !business && message.threadRootId != null
            ? {
                'loud': await threadLoudIdentities(
                  _db,
                  message,
                  selfIdentityId: _me,
                  mentions: extra['mentions'],
                ),
                'done': const <String>[],
              }
            : null;
        await _db.transaction(() async {
          final Map<String, String> envelopes;
          if (business) {
            final encrypted = await GroupCipher(
              sessionManager: _sessions,
              ensureSession: _ensureSession,
            ).encryptForGroup(groupId!, recipients, payload);
            envelopes = encrypted.map(
              (id, bytes) => MapEntry(id, base64Encode(bytes)),
            );
          } else {
            // One envelope per VERIFIED device of the recipients and of our
            // own identity, from stored lists only (no fetch per message).
            envelopes = await _fanout.encrypt(recipients, payload);
          }
          await _db
              .into(_db.backupState)
              .insert(
                BackupStateCompanion.insert(
                  key: 'outbox:$messageId',
                  // Recipients and the exact payload are kept for a stale
                  // answer: a missing device gets a new envelope while every
                  // existing one is resent byte for byte.
                  value: jsonEncode({
                    'groupId': groupId,
                    'envelopes': envelopes,
                    if (!business)
                      'fanout': {'identityIds': recipients, 'payload': payload},
                    'split': ?split,
                  }),
                ),
              );
          // arch-threads.md section 2: the own copy counts in its thread
          // here like on the other devices (once: the outbox exists now).
          if (!business) await applyOwnThreadReply(_db, message);
          // The payload above now carries the extra keys for every retry.
          await (_db.delete(
            _db.backupState,
          )..where((s) => s.key.equals('extra:$messageId'))).go();
        });
        stored = await (_db.select(
          _db.backupState,
        )..where((s) => s.key.equals('outbox:$messageId'))).getSingle();
      }
      stored = await _resealRenewedMedia(message, stored);
      // Sealing, a thread reopen and a recipient lookup may have awaited
      // since the first check: one more local look before anything leaves.
      await _recheckAskSources(messageId, remote: false);
      final outbox = jsonDecode(stored.value) as Map<String, dynamic>;
      final envelopes = (outbox['envelopes'] as Map<String, dynamic>)
          .cast<String, String>();
      final groupId = outbox['groupId'] as String?;
      // Spec 2026-11-13-group-topics row 5: a topic change is state, not a
      // message, so offline members must not get a "New message" push for
      // it (they pick it up on their next sync).
      final silent = message.type == groupTopicType;
      if (outbox['fanout'] != null) {
        await _sendFanout(messageId, outbox, envelopes, silent: silent);
      } else if (groupId != null) {
        // The whole fan-out in one call (see sendGroupMessage): a business
        // group rejects any call without the auditor's envelope (KB2).
        await _signalR.sendGroupMessage(
          groupId,
          envelopes,
          messageId: messageId,
          silent: silent,
        );
      } else {
        // An outbox written before multi-device (one envelope for the peer):
        // finish it the old way rather than encrypting again.
        await _signalR.sendMessage(
          envelopes.keys.single,
          envelopes.values.single,
          messageId: messageId,
        );
      }
      await _db.transaction(() async {
        await _status(messageId, 'sent');
        await (_db.delete(_db.backupState)..where(
              (s) => s.key.isIn([
                'outbox:$messageId',
                'mediaup:$messageId',
                '$sendFailPrefix$messageId',
                '$askSourcesPrefix$messageId',
                '$reopenPrefix$messageId',
              ]),
            ))
            .go();
      });
      return SendOutcome.sent;
    } catch (e) {
      return _failed(messageId, e);
    }
  }

  /// Sends a fan-out outbox; on `device_list_stale` lets FanoutSender repair
  /// the envelopes (new devices get one, removed devices lose theirs, the
  /// rest stays byte for byte) and persists them before the next round.
  Future<void> _sendFanout(
    String messageId,
    Map<String, dynamic> outbox,
    Map<String, String> envelopes, {
    bool silent = false,
  }) async {
    final groupId = outbox['groupId'] as String?;
    final fanout = outbox['fanout'] as Map<String, dynamic>;
    final payload = fanout['payload'] as String;
    // The latest stored outbox: the stale repair and the split legs both
    // rewrite it, and each write must keep what the other wrote.
    var state = Map<String, dynamic>.of(outbox);
    Future<void> store() =>
        (_db.update(_db.backupState)
              ..where((s) => s.key.equals('outbox:$messageId')))
            .write(BackupStateCompanion(value: Value(jsonEncode(state))));
    final split = groupId == null ? null : state['split'];
    var submissions = 0;
    try {
      await _fanout.deliver(
        envelopes: envelopes,
        identityIds: (fanout['identityIds'] as List).cast<String>(),
        payload: payload,
        maxRounds: _maxFanoutRounds,
        onStale: _onStale,
        send: (current) async {
          // WHY inside the transport callback: a `device_list_stale` answer
          // starts a repair (device-list fetches, new sessions) that can
          // take seconds, and the same `ask:` excerpt is then submitted
          // again. The user may delete a selected message or lose a source
          // channel meanwhile, so EVERY submission looks again right before
          // the hub call (arch-canvas-search-ask.md 3.1). The first one
          // follows the full check of this attempt by moments and stays
          // local; a resubmission asks the server about the channels again.
          // A failed check drops the sealed outbox and aborts the send.
          await _recheckAskSources(messageId, remote: submissions++ > 0);
          // Before the split: its legs skip an empty one, so an empty
          // set would make no call at all and never ask the hub.
          if (groupId != null && current.isEmpty) {
            return _sendToNobody(groupId, messageId);
          }
          return groupId == null
              ? _signalR.sendDirectFanout(
                  (fanout['identityIds'] as List).single as String,
                  current,
                  messageId: messageId,
                  silent: silent,
                )
              : split is Map
              ? _sendSplit(
                  groupId,
                  messageId,
                  current,
                  loudIdentities: (split['loud'] as List)
                      .cast<String>()
                      .toSet(),
                  done: () => ((state['split'] as Map)['done'] as List)
                      .cast<String>()
                      .toSet(),
                  markDone: (devices) async {
                    final s = Map<String, dynamic>.from(state['split'] as Map);
                    s['done'] = {
                      ...(s['done'] as List).cast<String>(),
                      ...devices,
                    }.toList();
                    state = {...state, 'split': s};
                    await store();
                  },
                )
              : _signalR.sendGroupFanout(
                  groupId,
                  current,
                  messageId: messageId,
                  silent: silent,
                );
        },
        // The hub computes `required` from the CURRENT membership, but the
        // stored identityIds are from the first attempt. Without this a
        // member added before a retry stays "unverified" for good and every
        // retry fails. The union keeps removed members out of nothing:
        // reconcile already trims envelopes the hub no longer wants. Same
        // trust as the first send (the member list comes from the server).
        identityIdsFor: groupId == null
            ? null
            : (ids) async => {
                ...ids,
                ...(await _api.getGroupMembers(
                  groupId,
                )).where((id) => id != _me),
              }.toList(),
        // A crash in between only loses envelopes nobody has received;
        // encrypting those again is harmless.
        persist: (current, ids) {
          state = {
            ...state,
            'envelopes': current,
            'fanout': {...fanout, 'identityIds': ids},
          };
          return store();
        },
      );
    } catch (e) {
      if (groupId != null &&
          e.toString().contains('fanout_unsupported_in_business_group')) {
        // One more submission of the same payload: same rule as above.
        await _recheckAskSources(messageId);
        await _sendBusinessFallback(messageId, groupId, payload);
        return;
      }
      rethrow;
    }
  }

  /// A group fan-out without a single envelope: this identity is the only
  /// member and this device knows no other device of its own (spec
  /// 2026-12-15-send-reliability B1).
  ///
  /// WHY the hub is still called: "no other device" is only what THIS
  /// device has verified. A companion linked a moment ago is missing from
  /// the stored list, and only the hub's completeness check can say so
  /// (`device_list_stale`, repaired by the caller like any other send).
  /// Marking the row sent without asking would silently skip that device.
  ///
  /// A server before the fix runs the same check and then rejects the
  /// call because it has no payloads. That refusal therefore means the
  /// same as the new server's ack: the declared (empty) set was complete,
  /// nobody has to get this message. It is taken as sent.
  Future<void> _sendToNobody(String groupId, String messageId) async {
    try {
      await _signalR.sendGroupFanout(groupId, const {}, messageId: messageId);
    } catch (e) {
      if (!e.toString().contains(_emptyFanoutRefusal)) rethrow;
    }
  }

  /// One attempt of a split thread fan-out (arch-threads.md section 4):
  /// the devices of [loudIdentities] in a normal call, every other device
  /// in a silent call, both with the same message id and the same declared
  /// device set (the complete [envelopes]).
  ///
  /// - An empty leg is skipped (the hub rejects a call without payloads).
  /// - The loud leg goes first. A device whose loud leg already SUCCEEDED
  ///   ([done]) moves to the silent leg of every later attempt: its envelope
  ///   is stored on the server (the insert is idempotent per recipient), and
  ///   a second plain call would push it again. A `device_list_stale` on the
  ///   second leg therefore never pushes anybody twice, and a device that
  ///   left the group is simply no longer declared.
  /// - Our own devices are never pushed by the hub, so they ride whichever
  ///   leg exists (the loud one when there is one): no extra call for them.
  /// - A server without the silent twin gets ONE normal fan-out (it cannot
  ///   be told not to push; two plain calls would only cost a call).
  Future<void> _sendSplit(
    String groupId,
    String messageId,
    Map<String, String> envelopes, {
    required Set<String> loudIdentities,
    required Set<String> Function() done,
    required Future<void> Function(Iterable<String> devices) markDone,
  }) async {
    if (_signalR.silentUnsupported) {
      await _signalR.sendGroupFanout(groupId, envelopes, messageId: messageId);
      return;
    }
    final already = done();
    final loud = <String, String>{};
    final quiet = <String, String>{};
    final own = <String, String>{};
    for (final MapEntry(:key, :value) in envelopes.entries) {
      final identity = await _directory.identityOf(key);
      if (identity == _me) {
        own[key] = value;
      } else if (!already.contains(key) && loudIdentities.contains(identity)) {
        loud[key] = value;
      } else {
        quiet[key] = value;
      }
    }
    (loud.isNotEmpty ? loud : quiet).addAll(own);
    final declared = envelopes.keys.toList();
    if (quiet.isNotEmpty) {
      // WHY the silent leg first and without the loud fallback: on a server
      // whose missing `...Silent` method this connection has not discovered
      // yet, sending the loud leg first and then falling back for the quiet
      // one would make two normal fan-outs. Learning it on the quiet leg
      // (nothing queued) lets the whole message go as ONE normal fan-out.
      try {
        await _signalR.sendGroupFanoutPart(
          groupId,
          quiet,
          messageId: messageId,
          declared: declared,
          silent: true,
          fallbackToLoud: loud.isEmpty,
        );
      } on SilentMethodUnsupported {
        await _signalR.sendGroupFanout(
          groupId,
          envelopes,
          messageId: messageId,
        );
        return;
      }
    }
    if (loud.isNotEmpty) {
      await _signalR.sendGroupFanoutPart(
        groupId,
        loud,
        messageId: messageId,
        declared: declared,
      );
      await markDone(loud.keys);
    }
  }

  /// The hub says this group is a business group, but the local cache did
  /// not know yet (it is filled asynchronously when the chat opens). Finish
  /// the SAME send attempt on the business path instead of failing: same
  /// messageId, one envelope per member from the server's member list (the
  /// auditor included, KB2), one sendGroupMessage call. The refused fan-out
  /// call queued nothing, so encrypting again only skips a ratchet step.
  Future<void> _sendBusinessFallback(
    String messageId,
    String groupId,
    String payload,
  ) async {
    // v1: business conversations are primary-only (decision 2).
    if (_directory.isCompanion) {
      throw const PermanentSendError('companion_business');
    }
    // Fills the cached organizationId, so the next send goes straight to the
    // business path (and the banner appears).
    await syncBusinessInfo(groupId);
    final recipients = (await _api.getGroupMembers(
      groupId,
    )).where((id) => id != _me).toList();
    final envelopes = <String, String>{};
    await _db.transaction(() async {
      final encrypted = await GroupCipher(
        sessionManager: _sessions,
        ensureSession: _ensureSession,
      ).encryptForGroup(groupId, recipients, payload);
      envelopes.addAll(
        encrypted.map((id, bytes) => MapEntry(id, base64Encode(bytes))),
      );
      // The outbox becomes a business outbox: a retry after a failed call
      // below resends these exact envelopes through the business branch.
      await (_db.update(
        _db.backupState,
      )..where((s) => s.key.equals('outbox:$messageId'))).write(
        BackupStateCompanion(
          value: Value(
            jsonEncode({'groupId': groupId, 'envelopes': envelopes}),
          ),
        ),
      );
    });
    await _signalR.sendGroupMessage(groupId, envelopes, messageId: messageId);
  }

  /// Backfills the local `organizationId`/`organizationName` cache of the
  /// group [conversationId] from the server, once. Best effort: a network
  /// error leaves it unknown.
  Future<void> syncBusinessInfo(String conversationId) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null ||
        conversation.type != 'group' ||
        conversation.organizationId != null) {
      return;
    }
    try {
      final info = await _api.getGroupBusinessInfo(conversationId);
      if (!info.isBusiness) return;
      await (_db.update(
        _db.conversations,
      )..where((c) => c.id.equals(conversationId))).write(
        ConversationsCompanion(
          organizationId: Value(info.organizationId),
          organizationName: Value(info.organizationName),
        ),
      );
    } catch (_) {
      // Best-effort cache warm-up; the banner simply won't show yet.
    }
  }

  Future<void> _status(String id, String status) =>
      (_db.update(_db.messages)..where((m) => m.id.equals(id)))
          .write(MessagesCompanion(status: Value(status)))
          .then((_) {});

  Future<void> _ensureSession(String recipient) async {
    if (!await _sessions.hasSession(recipient)) {
      await _sessions.initiateSession(
        recipient,
        await _api.getKeyBundle(recipient),
      );
    }
  }
}
