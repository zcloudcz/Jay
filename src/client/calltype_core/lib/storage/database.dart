import 'package:drift/drift.dart';

import 'migration_failure.dart';
import 'tables.dart';

export 'migration_failure.dart';

part 'database.g.dart';

/// Central Drift database for the CallType client.
///
/// Aggregates all local tables: contacts, conversations, messages,
/// Signal Protocol sessions, and generic key-value backup state.
///
/// WHY the executor is injected: drift itself is pure Dart, only *opening*
/// SQLite is platform-specific. The Flutter app passes the drift_flutter
/// executor (see `openAppDatabase` in the app's core/storage/database.dart),
/// a headless bot passes `NativeDatabase(File(...))`, tests pass
/// `NativeDatabase.memory()`. The bot and the app share one schema and one
/// migration path. SessionManager itself does not know this class: it works
/// on a `ProtocolStore`, implemented over these tables by
/// `DriftProtocolStore` (same rows and keys as before that split). SQLCipher
/// encryption can be layered in the same way: the table definitions stay
/// the same.
@DriftDatabase(
  tables: [
    Contacts,
    Conversations,
    Messages,
    SignalSessions,
    BackupState,
    Channels,
    ChannelPosts,
    BlockedChannels,
    KnownDeviceLists,
    KnownDeviceListMembers,
    MessageReactions,
    MessagePins,
    PollVotes,
    Spaces,
    SpaceMembers,
    SpaceKeys,
    SpaceInvitesLocal,
    SpaceOutbox,
    Threads,
    Canvases,
    CanvasVersions,
  ],
)
class AppDatabase extends _$AppDatabase {
  /// [migrationStepHook] runs before every migration step; tests use it to
  /// inject a failure or to kill the process mid-migration.
  AppDatabase(super.e, {MigrationStepHook? migrationStepHook})
    : _migrationStepHook = migrationStepHook;

  /// Kept as an alias of the default constructor so existing tests that
  /// inject an in-memory executor keep reading naturally.
  AppDatabase.forTesting(super.e) : _migrationStepHook = null;

  final MigrationStepHook? _migrationStepHook;

  /// The schema version of this code. Package S07 of the spaces work owns
  /// the bump to 11; later packages of that work must not bump it.
  static const currentSchemaVersion = 11;

  /// Opens the database behind [executor] and runs any pending migration
  /// NOW, so that a failure is a value instead of an error thrown by the
  /// first query somewhere in the app.
  ///
  /// On failure the database is closed again and a [MigrationFailure] is
  /// returned. The migration runs in one transaction, so the file still
  /// holds the old schema and every old row; nothing here deletes,
  /// recreates or replaces the file, and the caller must not either (it
  /// shows the recovery surface and may call [open] again with a new
  /// executor).
  static Future<AppDatabaseOpenResult> open(
    QueryExecutor executor, {
    MigrationStepHook? migrationStepHook,
  }) async {
    final db = AppDatabase(executor, migrationStepHook: migrationStepHook);
    try {
      // The first statement makes drift open the file and migrate it.
      await db.customSelect('SELECT 1').get();
      return AppDatabaseOpened(db);
    } catch (error, stackTrace) {
      try {
        await db.close();
      } catch (_) {
        // Closing a connection that never opened may fail too; the
        // original error is the one to report.
      }
      if (error is MigrationStepError) {
        return MigrationFailure(
          fromVersion: error.from,
          toVersion: error.to,
          step: error.step,
          errorClass: error.cause.runtimeType.toString(),
          cause: error.cause,
          stackTrace: stackTrace,
        );
      }
      return MigrationFailure(
        fromVersion: null,
        toVersion: currentSchemaVersion,
        step: migrationStepOpen,
        errorClass: error.runtimeType.toString(),
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  int get schemaVersion => currentSchemaVersion;

  /// Schema history:
  ///   1 — contacts, conversations, messages, sessions, backup state
  ///   2 — contacts.is_bot + channels, channel_posts, blocked_channels
  ///       (bots and channels shipped together, hence ONE step)
  ///   3 — conversations.organization_id / organization_name (Jay Business
  ///       mode banner/badge, E05)
  ///   4 — messages.reply_to_id / reply_sender_id / reply_preview /
  ///       forwarded / deleted (reply, forward, delete for everyone)
  ///   5 - known_device_lists / known_device_list_members (multi-device:
  ///       verified signed device lists of contacts and of this identity)
  ///   6 - messages.edited_at / actions_json (agent messaging: edits and
  ///       bot buttons)
  ///   7 - channels.status / suspended_until, channel_posts.by_bot /
  ///       published_here (channel moderation and bot publishers)
  ///   8 - message_reactions (chat reactions)
  ///   9 - message_pins / poll_votes (pinned messages and chat polls)
  ///  10 - contacts.name_changed_at (contact sync between own devices)
  ///  11 - spaces, space_members, space_keys, space_invites_local,
  ///       space_outbox, threads, canvases, canvas_versions; conversations
  ///       space and channel columns; messages.thread_root_id; indexes
  ///       (spaces, threads and canvas, docs/superpowers/specs/2026-12-09-spaces)
  ///
  /// WHY explicit steps instead of destructive recreation: this database
  /// holds the user's only copy of their decrypted history and the ratchet
  /// sessions — losing it on an app update is not acceptable.
  ///
  /// WHY one transaction around all steps (schema 11 on): drift does not
  /// wrap migrations in a transaction and writes the new `user_version`
  /// only after them. A failure or a killed process in the middle would
  /// leave half the steps applied under the OLD version number, and the
  /// next start would fail forever on "duplicate column". Inside one
  /// transaction (SQLite DDL is transactional) either every step and the
  /// new version land, or none does and the file is the old one.
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      // A fresh file (user_version 0). Transactional as well, so a failed
      // create cannot leave a half-built schema that later opens as "v11".
      await transaction(() async {
        await _step(0, migrationStepCreate, m.createAll);
        await _step(0, migrationStepCommit, () async {
          await customStatement('PRAGMA user_version = $schemaVersion');
        });
      });
    },
    onUpgrade: (m, from, to) async {
      if (from > to) {
        // A file written by a newer app version. Its tables may differ in
        // ways this code cannot know; refuse instead of stamping it with the
        // older version.
        throw MigrationStepError(
          from,
          to,
          migrationStepDowngrade,
          StateError('database schema $from is newer than $to'),
        );
      }
      await transaction(() async {
        await _upgrade(m, from);
        await _step(from, migrationStepCommit, () async {
          // WHY here and not left to drift: drift sets the version after
          // this callback, outside the transaction; a kill in between would
          // keep the new tables under the old version.
          await customStatement('PRAGMA user_version = $to');
        });
      });
    },
  );

  /// Runs one migration step; any error leaves the step's name on it.
  Future<void> _step(
    int from,
    String step,
    Future<void> Function() body,
  ) async {
    try {
      await _migrationStepHook?.call(from, step);
      await body();
    } on MigrationStepError {
      rethrow;
    } catch (error) {
      throw MigrationStepError(from, schemaVersion, step, error);
    }
  }

  Future<void> _upgrade(Migrator m, int from) async {
    if (from < 2) {
      await _step(from, migrationStepFor(2), () async {
        await m.addColumn(contacts, contacts.isBot);
        await m.createTable(channels);
        await m.createTable(channelPosts);
        await m.createTable(blockedChannels);
      });
    }
    if (from < 3) {
      await _step(from, migrationStepFor(3), () async {
        await m.addColumn(conversations, conversations.organizationId);
        await m.addColumn(conversations, conversations.organizationName);
      });
    }
    if (from < 4) {
      await _step(from, migrationStepFor(4), () async {
        await m.addColumn(messages, messages.replyToId);
        await m.addColumn(messages, messages.replySenderId);
        await m.addColumn(messages, messages.replyPreview);
        await m.addColumn(messages, messages.forwarded);
        await m.addColumn(messages, messages.deleted);
      });
    }
    if (from < 5) {
      await _step(from, migrationStepFor(5), () async {
        await m.createTable(knownDeviceLists);
        await m.createTable(knownDeviceListMembers);
      });
    }
    if (from < 6) {
      await _step(from, migrationStepFor(6), () async {
        await m.addColumn(messages, messages.editedAt);
        await m.addColumn(messages, messages.actionsJson);
      });
    }
    if (from < 7) {
      await _step(from, migrationStepFor(7), () async {
        // WHY `from >= 2`: below v2 the channel tables were just created by
        // the step above with today's columns, so adding them again would
        // fail with "duplicate column".
        if (from >= 2) {
          await m.addColumn(channels, channels.status);
          await m.addColumn(channels, channels.suspendedUntil);
          await m.addColumn(channelPosts, channelPosts.byBot);
          await m.addColumn(channelPosts, channelPosts.publishedHere);
        }
      });
    }
    if (from < 8) {
      await _step(from, migrationStepFor(8), () async {
        await m.createTable(messageReactions);
      });
    }
    if (from < 9) {
      await _step(from, migrationStepFor(9), () async {
        await m.createTable(messagePins);
        await m.createTable(pollVotes);
      });
    }
    if (from < 10) {
      await _step(from, migrationStepFor(10), () async {
        await m.addColumn(contacts, contacts.nameChangedAt);
      });
    }
    if (from < 11) {
      await _step(from, migrationStepFor(11), () async {
        // Additive only: new tables, nullable or defaulted columns, indexes.
        // No existing row is rewritten; every conversation keeps
        // space_id NULL and shows in Home.
        await m.addColumn(conversations, conversations.spaceId);
        await m.addColumn(conversations, conversations.channelVisibility);
        await m.addColumn(conversations, conversations.channelArchived);
        await m.addColumn(conversations, conversations.channelStateVersion);
        await m.addColumn(conversations, conversations.threadUnreadCount);
        await m.addColumn(messages, messages.threadRootId);
        await m.createTable(spaces);
        await m.createTable(spaceMembers);
        await m.createTable(spaceKeys);
        await m.createTable(spaceInvitesLocal);
        await m.createTable(spaceOutbox);
        await m.createTable(threads);
        await m.createTable(canvases);
        await m.createTable(canvasVersions);
        await m.createIndex(conversationsSpace);
        await m.createIndex(messagesConversationCreated);
        await m.createIndex(messagesConversationThreadCreated);
        await m.createIndex(threadsConversationActivity);
      });
    }
  }
}
