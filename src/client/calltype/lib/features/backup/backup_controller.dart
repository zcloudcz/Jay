import 'dart:convert';
import '../profile/profile_store.dart';
import '../profile/profile_archive.dart';
import '../media/media_auto_settings.dart';
import 'dart:ui' show Locale;

import 'package:calltype_core/messaging/group_topic.dart' show groupTopicType;
import 'package:calltype_core/messaging/pin.dart' show pinType;
import 'package:calltype_core/messaging/poll.dart';
import '../forms/form_summary.dart';
import 'package:calltype_core/messaging/reaction.dart' show reactionType;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show StringExpressionOperators;
import 'package:flutter/foundation.dart';

import 'package:calltype_core/crypto/backup_crypto.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/backup_api.dart';
import 'backup_import.dart';
import '../bots/bot_delegation_service.dart'
    show botDelegationBackupSection, botDelegationsBackupKey;
import '../chat/message_sender.dart' show askSourcesPrefix;
import '../chat/participant_colors.dart' show participantColorKeyPrefix;
import '../groups/group_topic_store.dart';
import '../spaces/space_backup.dart';
import '../chat/mention_store.dart';
import '../threads/thread_backup.dart';
import 'package:calltype_core/messaging/thread.dart'
    show threadEventMessageType;
import '../threads/thread_log.dart' show ThreadLog;
import 'package:calltype_core/storage/database.dart';
import '../../l10n/l10n.dart';

/// Server-side backup quota, mirrored here purely for display copy (K03
/// defaults in appsettings.json). Not fetched from the server — there is no
/// limits endpoint. ponytail: if these ever diverge from the server config,
/// add a GET that returns them instead of hardcoding a second copy.
const int kBackupMaxFileBytes = 8 * 1024 * 1024;
const int kBackupMaxPerAccount = 3;

/// Tracks the progress of a backup or restore operation.
///
/// The state machine transitions are:
///   idle -> encrypting -> uploading -> done (happy path)
///   idle -> encrypting -> error (encryption failed)
///   idle -> encrypting -> uploading -> error (upload failed)
///   error -> idle (user dismisses or retries)
enum BackupStatus {
  idle,
  encrypting,
  uploading,
  downloading,
  restoring,
  done,
  error,
}

/// Manages client-side encrypted backup creation and restoration.
///
/// Backup flow:
///   1. Serialize messages, contacts, and conversations from local DB
///   2. Derive encryption key from user's passphrase via PBKDF2
///   3. Encrypt the serialized data with AES-256-GCM
///   4. Upload the encrypted blob to the server (which stores it in Azure Blob)
///
/// Restore flow:
///   1. Download encrypted blob from server
///   2. Derive key from passphrase (must be the same passphrase)
///   3. Decrypt and deserialize
///   4. Import records into local DB
///
/// The server never sees plaintext backup content — it only stores and
/// serves opaque encrypted blobs. The encryption key is derived entirely
/// client-side from the user's passphrase, which is never transmitted.
///
/// Security model: even if the server is compromised, backups remain
/// confidential because the key material (passphrase) never leaves the
/// device. The PBKDF2 key derivation with 600k iterations makes brute-
/// force attacks on weak passphrases computationally expensive.
/// Why a backup / restore failed. The controller has no BuildContext, so it
/// reports a code and [backupErrorMessage] turns it into localized text.
enum BackupError {
  emptyPassphrase,
  sessionExpired,
  forbidden,
  limitReached,
  fileTooLarge,
  network,
  requestFailed,
  noBackups,
  invalidFile,
  restoreFailed,
  unknown,
}

/// Carries a [BackupError] out of the restore flow's single try/catch.
class _BackupFailure implements Exception {
  const _BackupFailure(this.code);
  final BackupError code;
}

/// Localized text for [BackupController.error]; null while there is no error.
String? backupErrorMessage(AppLocalizations l10n, BackupController c) =>
    switch (c.error) {
      null => null,
      BackupError.emptyPassphrase => l10n.backupErrorEmptyPassphrase,
      BackupError.sessionExpired => l10n.backupErrorSessionExpired,
      BackupError.forbidden => l10n.backupErrorForbidden,
      BackupError.limitReached => l10n.backupErrorLimitReached(
        kBackupMaxPerAccount,
      ),
      BackupError.fileTooLarge => l10n.backupErrorTooLarge(
        kBackupMaxFileBytes ~/ (1024 * 1024),
      ),
      BackupError.network => l10n.backupErrorNetwork,
      BackupError.requestFailed => l10n.backupErrorRequestFailed(
        c.errorStatusCode ?? 0,
      ),
      BackupError.noBackups => l10n.backupErrorNoBackups,
      BackupError.invalidFile => l10n.backupErrorInvalidFile,
      BackupError.restoreFailed => l10n.backupErrorRestoreFailed,
      BackupError.unknown => l10n.backupErrorUnknown,
    };

class BackupController extends ChangeNotifier {
  BackupController({
    required AppDatabase database,
    required ApiClient apiClient,
    required this.accountId,
  }) : _db = database,
       _apiClient = apiClient;

  final AppDatabase _db;
  final ApiClient _apiClient;

  /// The account ID this backup belongs to. Only registered users can
  /// create cloud backups — anonymous devices have no server-side storage.
  final String accountId;

  BackupStatus _status = BackupStatus.idle;
  BackupError? _error;
  bool _disposed = false;

  /// HTTP status behind [BackupError.requestFailed], shown to the user.
  int? errorStatusCode;

  /// Which operation finished last — the screens pick the success text.
  bool lastOperationWasRestore = false;
  double _progress = 0.0;

  /// Cached list of completed backups for this account, as returned by
  /// GET /backups/{accountId}. Populated by [loadBackups]; the UI calls it
  /// on screen entry and again after a successful delete.
  List<Map<String, dynamic>> backups = [];

  /// Current status of the backup/restore operation.
  BackupStatus get status => _status;

  /// Error code, set when [status] is [BackupStatus.error]; see
  /// [backupErrorMessage] for the user-facing text.
  BackupError? get error => _error;

  /// Progress indicator (0.0 to 1.0) for UI display.
  /// Approximate — encryption and upload phases each contribute 0.5.
  double get progress => _progress;

  /// Creates an encrypted backup of all local data.
  ///
  /// [passphrase] is the user's chosen backup password. It must be provided
  /// again during restore — there is no recovery mechanism if forgotten,
  /// by design (the server cannot help because it never sees the key).
  ///
  /// The backup includes:
  ///   - All contacts (device IDs, handles, display names, identity keys)
  ///   - All conversations (metadata, unread counts)
  ///   - All messages (decrypted text, timestamps, delivery status)
  ///
  /// Signal Protocol session state is NOT backed up because sessions are
  /// ephemeral by design — restoring a backup on a new device starts fresh
  /// sessions with all contacts (re-keying via X3DH).
  Future<void> createBackup(String passphrase) async {
    if (isBusy) return;
    if (passphrase.isEmpty) {
      _error = BackupError.emptyPassphrase;
      _status = BackupStatus.error;
      if (!_disposed) notifyListeners();
      return;
    }

    try {
      _status = BackupStatus.encrypting;
      _progress = 0.0;
      _error = null;
      if (!_disposed) notifyListeners();

      // -- Step 1: Serialize local data to JSON --------------------------------
      final backupData = await buildBackupData(_db);

      final jsonString = jsonEncode(backupData);
      _progress = 0.3;
      if (!_disposed) notifyListeners();

      // -- Step 2: Derive encryption key from passphrase -----------------------
      final salt = BackupCrypto.generateSalt();
      final encryptionKey = await compute(_deriveBackupKey, (passphrase, salt));

      _progress = 0.5;
      if (!_disposed) notifyListeners();

      // -- Step 3: Encrypt with AES-256-GCM ------------------------------------
      // The encrypted payload contains the salt prepended so the restore flow
      // can extract it for key re-derivation. Format:
      //   [16-byte salt][12-byte nonce][ciphertext][16-byte GCM tag]
      final plaintextBytes = Uint8List.fromList(utf8.encode(jsonString));
      final encryptedData = await BackupCrypto.encrypt(
        encryptionKey,
        plaintextBytes,
      );

      // Prepend the salt — the receiver needs it to re-derive the key.
      // The salt is not secret (it's stored in plaintext), but it must
      // be unique per backup to prevent rainbow table attacks.
      final payload = Uint8List.fromList([...salt, ...encryptedData]);

      _status = BackupStatus.uploading;
      _progress = 0.7;
      if (!_disposed) notifyListeners();

      // -- Step 4: Upload to server --------------------------------------------
      // The server's BackupEndpoints.cs stores metadata in PostgreSQL and
      // the encrypted blob in Azure Blob Storage.
      await _apiClient.uploadBackup(accountId, payload);
      lastOperationWasRestore = false;

      _progress = 1.0;
      _status = BackupStatus.done;
      if (!_disposed) notifyListeners();
    } catch (e) {
      // Any failure here (encryption, network, quota) leaves local data
      // untouched — this method never writes to _db, only reads from it.
      _error = _describeError(e);
      _status = BackupStatus.error;
      if (!_disposed) notifyListeners();
    }
  }

  /// Refreshes [backups] from the server. Best-effort — a failure here
  /// (e.g. offline) leaves the previous list displayed rather than clearing it.
  Future<void> loadBackups() async {
    try {
      backups = await _apiClient.listBackups(accountId);
    } catch (_) {
      // Keep whatever was loaded before; the settings screen already shows
      // a way to retry (pull-to-refresh / re-entering the screen).
    }
    if (!_disposed) notifyListeners();
  }

  /// Deletes a backup. The endpoint is idempotent (204 even if already
  /// gone), so this is safe to retry. Refreshes [backups] on success.
  Future<void> deleteBackup(int backupId) async {
    try {
      await _apiClient.deleteBackup(accountId, backupId);
      await loadBackups();
    } catch (e) {
      _error = _describeError(e);
      _status = BackupStatus.error;
      if (!_disposed) notifyListeners();
    }
  }

  /// Classifies transport errors so the UI can show copy a non-technical
  /// user can act on.
  /// Local history is never touched by any of these failures — callers only
  /// reach this after a read-only network call.
  BackupError _describeError(Object e) {
    if (e is DioException) {
      switch (e.response?.statusCode) {
        case 401:
          return BackupError.sessionExpired;
        case 403:
          return BackupError.forbidden;
        case 409:
          return BackupError.limitReached;
        case 413:
          return BackupError.fileTooLarge;
        case null:
          return BackupError.network;
        default:
          errorStatusCode = e.response!.statusCode;
          return BackupError.requestFailed;
      }
    }
    return BackupError.unknown;
  }

  bool get isBusy =>
      _status == BackupStatus.encrypting ||
      _status == BackupStatus.uploading ||
      _status == BackupStatus.downloading ||
      _status == BackupStatus.restoring;

  Future<void> restore(String passphrase) async {
    if (isBusy) return;
    try {
      if (passphrase.isEmpty) {
        throw const _BackupFailure(BackupError.emptyPassphrase);
      }
      _status = BackupStatus.downloading;
      _error = null;
      _progress = 0;
      if (!_disposed) notifyListeners();
      final backups = await _apiClient.listBackups(accountId);
      if (backups.isEmpty) {
        throw const _BackupFailure(BackupError.noBackups);
      }
      final payload = await _apiClient.downloadBackup(
        accountId,
        backups.first['id'] as int,
      );
      if (payload.length < 44) {
        throw const _BackupFailure(BackupError.invalidFile);
      }
      _status = BackupStatus.restoring;
      _progress = 0.5;
      if (!_disposed) notifyListeners();
      final key = await compute(_deriveBackupKey, (
        passphrase,
        Uint8List.sublistView(payload, 0, 16),
      ));
      final plaintext = await BackupCrypto.decrypt(
        key,
        Uint8List.sublistView(payload, 16),
      );
      await importBackup(_db, jsonDecode(utf8.decode(plaintext)));
      lastOperationWasRestore = true;
      _progress = 1;
      _status = BackupStatus.done;
    } catch (e) {
      // importBackup validates the whole payload before writing anything, and
      // wraps its DB writes in a single transaction — a bad passphrase,
      // corrupted blob, or failure partway through never leaves target's
      // local DB partially modified.
      // Anything that is not a transport problem means the payload could not
      // be decrypted or parsed — i.e. wrong passphrase or damaged file.
      _error = e is _BackupFailure
          ? e.code
          : e is DioException
          ? _describeError(e)
          : BackupError.restoreFailed;
      _status = BackupStatus.error;
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Resets the controller state to idle, clearing any error.
  /// Called by the UI when the user dismisses an error or wants to
  /// start a new backup operation.
  void reset() {
    _status = BackupStatus.idle;
    _error = null;
    _progress = 0.0;
    if (!_disposed) notifyListeners();
  }
}

/// The backup JSON (`version: 1`) of [db]: contacts, conversations,
/// messages, reactions, pins, poll votes and participant colors. Shared by the cloud backup and
/// the history transfer between own devices (spec 2026-11-08-contact-sync),
/// which leaves out the messages of conversations [withMessages] rejects
/// (business ones for a companion).
///
/// Signal Protocol session state is NOT included: sessions are ephemeral by
/// design, a restored device starts fresh sessions (re-keying via X3DH).
Future<Map<String, Object?>> buildBackupData(
  AppDatabase db, {
  bool Function(Conversation conversation)? withMessages,
}) async {
  final snapshot = await db.transaction(
    () async => (
      await db.select(db.contacts).get(),
      await db.select(db.conversations).get(),
      // An in-flight reaction, pin or vote send is a local row too; an
      // older app's import rejects those types and would fail the whole
      // restore.
      await (db.select(db.messages)..where(
            (m) => m.type.isNotIn([
              reactionType,
              pinType,
              pollVoteType,
              groupTopicType,
            ]),
          ))
          .get(),
      await db.select(db.messageReactions).get(),
      await db.select(db.messagePins).get(),
      await db.select(db.pollVotes).get(),
      await (db.select(
        db.backupState,
      )..where((s) => s.key.like('$participantColorKeyPrefix%'))).get(),
      await (db.select(
        db.backupState,
      )..where((s) => s.key.like('$groupTopicKeyPrefix%'))).get(),
      await spaceBackupSections(db),
      // Additive (arch-delegation.md section 5): the per-bot delegation
      // records; older apps ignore the key.
      await botDelegationBackupSection(db),
      // The ids of `ask:` disclosures that are not delivered yet (the key
      // is removed when the send succeeds).
      await (db.select(
        db.backupState,
      )..where((s) => s.key.like('$askSourcesPrefix%'))).get(),
    ),
  );
  // WHY pending `ask:` rows are left out: their body is the full excerpt
  // and their status is retryable, but the confirmed-source list and the
  // read-only `ask` marker live only in local send state, which a backup
  // does not carry. Restored, a retry would send the excerpt as ordinary
  // bot input without any source recheck (also on a 1.0.0 importer, which
  // knows neither). The disclosure never left the device, so it is simply
  // not part of the history.
  final pendingAsk = {
    for (final row in snapshot.$11) row.key.substring(askSourcesPrefix.length),
  };
  final contacts = snapshot.$1;
  final conversations = snapshot.$2;
  final keep = withMessages == null
      ? null
      : {
          for (final c in conversations)
            if (withMessages(c)) c.id,
        };
  bool kept(String conversationId) =>
      keep == null || keep.contains(conversationId);
  final messages = [
    for (final m in snapshot.$3)
      if (kept(m.conversationId) &&
          !(pendingAsk.contains(m.id) &&
              (m.status == 'failed' || m.status == 'sending')))
        m,
  ];
  // arch-threads.md section 3: the `threads` section and the `thread` key
  // of each thread message (read after the snapshot; a thread event that
  // arrives in between only misses this file).
  final threadSection = await db.transaction(
    () => threadBackupSection(db, kept),
  );
  // Mentions spec section 3 (read after the snapshot like the threads; a
  // message that arrives in between only misses its chips in this file).
  final keptMessageIds = {for (final m in messages) m.id};
  final mentionSection = [
    for (final row in await allMentions(db))
      if (keptMessageIds.contains(row.messageId))
        {
          'conversationId': row.conversationId,
          'messageId': row.messageId,
          ...row.mentions.toJson(),
        },
  ];
  final logs = <String, ThreadLog>{};
  final threadKeys = {
    for (final m in messages)
      if (m.threadRootId != null) m.id: await threadKeyOfMessage(db, m, logs),
  };
  // Spec 2026-11-08-chat-extras: a poll row goes into the backup the way it
  // goes over the wire, as text with the fallback plus `poll`, so an older
  // app restores it as text instead of failing the restore.
  final fallbackHint = lookupAppLocalizations(
    const Locale('en'),
  ).pollFallbackUpdate;
  return {
    'version': 1,
    profileBackupKey: await buildProfileArchive(db),
    'createdAt': DateTime.now().toUtc().toIso8601String(),
    'contacts': contacts
        .map(
          (c) => {
            'deviceId': c.deviceId,
            'userHandle': c.userHandle,
            'displayName': c.displayName,
            // Identity key stored as base64 for JSON compatibility.
            'identityKey': base64Encode(c.identityKey),
            'verified': c.verified,
            'addedAt': c.addedAt.toIso8601String(),
            // Additive (contact sync): older backups restore with false / 0.
            'isBot': c.isBot,
            'nameChangedAt': c.nameChangedAt,
          },
        )
        .toList(),
    'conversations': conversations
        .map(
          (c) => {
            'id': c.id,
            'type': c.type,
            'title': c.title,
            'lastMessageAt': c.lastMessageAt?.toIso8601String(),
            'unreadCount': c.unreadCount,
            // Additive: a business header keeps its badge without waiting
            // for the server backfill.
            'organizationId': c.organizationId,
            'organizationName': c.organizationName,
            // Additive (spaces S09): the space a channel belongs to.
            ...spaceConversationColumns(c),
          },
        )
        .toList(),
    'messages': [
      for (final m in messages)
        _messageJson(m, fallbackHint, thread: threadKeys[m.id]),
    ],
    // Additive (arch-threads.md section 3); older apps ignore it.
    threadsBackupKey: threadSection,
    // Additive (spec 2026-12-15-mentions-and-channel-members section 3):
    // whom a message mentions and the sender's text for each; older apps
    // ignore it and show the text as sent.
    mentionsBackupKey: mentionSection,
    // Additive (spec 2026-11-07-message-reactions): older backups have no
    // such key and restore without reactions.
    'reactions': [
      for (final r in snapshot.$4)
        if (kept(r.conversationId))
          {
            'messageId': r.messageId,
            'reactorId': r.reactorId,
            'conversationId': r.conversationId,
            'emoji': r.emoji,
            'reactedAt': r.reactedAt,
          },
    ],
    // Additive (spec 2026-11-08-chat-extras), like the reactions.
    'pins': [
      for (final p in snapshot.$5)
        if (kept(p.conversationId))
          {
            'conversationId': p.conversationId,
            'messageId': p.messageId,
            'pinned': p.pinned,
            'pinnedBy': p.pinnedBy,
            'changedAt': p.changedAt,
          },
    ],
    'pollVotes': [
      for (final v in snapshot.$6)
        if (kept(v.conversationId))
          {
            'pollId': v.pollId,
            'voterId': v.voterId,
            'conversationId': v.conversationId,
            'options': decodeVoteOptions(v.options),
            'votedAt': v.votedAt,
          },
    ],
    // Additive (spec 2026-11-09-participant-colors D10): the colors picked
    // for group members, by person key; older backups have no such key.
    // Additive and device-local, including history transfers. No message
    // watcher is attached, so restoring these choices cannot start a scan.
    mediaAutoBackupKey: await mediaAutoBackupSection(db),
    'participantColors': [
      for (final row in snapshot.$7)
        if (int.tryParse(row.value) case final color?)
          {
            'key': row.key.substring(participantColorKeyPrefix.length),
            'color': color,
          },
    ],
    // Additive (spec 2026-11-13-group-topics row 17): the topic of each
    // kept group, so a restore or a newly linked device shows it without
    // waiting for the next change. Older backups have no such key.
    'groupTopics': [
      for (final row in snapshot.$8)
        if (row.key.substring(groupTopicKeyPrefix.length)
            case final conversationId when kept(conversationId))
          if (StoredGroupTopic.parse(row.value) case final topic?)
            {'conversationId': conversationId, ...topic.toJson()},
    ],
    // Additive (arch-spaces-channels.md section 4): `spaces`, `spaceKeys`,
    // `spaceInvites`; older apps ignore them.
    ...snapshot.$9,
    botDelegationsBackupKey: snapshot.$10,
  };
}

Uint8List _deriveBackupKey((String, Uint8List) input) =>
    BackupCrypto.deriveKey(input.$1, input.$2);

/// One `messages` row of the backup. A poll is written as `text` with the
/// fallback body plus the `poll` object (spec 2026-11-08-chat-extras).
Map<String, Object?> _messageJson(
  Message m,
  String pollFallbackHint, {
  Map<String, Object?>? thread,
}) {
  final poll = m.type == pollMessageType ? PollPayload.tryDecode(m.body) : null;
  // Spec 2026-12-08-bot-forms: a form request goes out like on the wire
  // (text + fallback + `form`, it holds no answers); the answer row as text
  // + a fallback line + `formSummary`, which is value-free for a sensitive
  // form by construction (FormSummary.toJson). A row that does not parse
  // is exported as a plain text line, never as its JSON body.
  final form = m.type == formMessageType ? FormRequest.tryDecode(m.body) : null;
  final summary = m.type == formSummaryMessageType
      ? FormSummary.tryDecode(m.body)
      : null;
  final isFormRow =
      m.type == formMessageType || m.type == formSummaryMessageType;
  return {
    'id': m.id,
    'conversationId': m.conversationId,
    'senderId': m.senderId,
    'body': poll != null
        ? poll.fallbackText(pollFallbackHint)
        : isFormRow
        ? (form?.fallbackText() ?? summary?.backupFallback ?? '')
        : m.body,
    // A thread event line travels as text + `thread` (an old app restores
    // the readable line).
    'type': poll == null && !isFormRow && m.type != threadEventMessageType
        ? m.type
        : 'text',
    'thread': ?thread,
    'poll': ?poll?.toJson(),
    'form': ?form?.toJson(),
    'formSummary': ?summary?.toJson(),
    'status': m.status,
    'createdAt': m.createdAt.toIso8601String(),
    'receivedAt': m.receivedAt?.toIso8601String(),
    'replyToId': m.replyToId,
    'replySenderId': m.replySenderId,
    'replyPreview': m.replyPreview,
    'forwarded': m.forwarded,
    'deleted': m.deleted,
    // Agent messaging (contract section 3): carried like the reply fields
    // so a restored bot message keeps its buttons and an edited one its
    // label.
    'editedAt': m.editedAt?.toIso8601String(),
    'actionsJson': m.actionsJson,
  };
}
