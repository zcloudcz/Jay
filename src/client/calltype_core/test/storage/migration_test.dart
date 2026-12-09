import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Schema v1 exactly as shipped in the beta (the DDL drift generated for the
/// original five tables). Frozen here on purpose: the migration must keep
/// working against what is on users' devices, not against today's tables.
const _schemaV1 = [
  'CREATE TABLE contacts (device_id TEXT NOT NULL, user_handle TEXT NOT NULL, '
      'display_name TEXT NULL, identity_key BLOB NOT NULL, '
      'verified INTEGER NOT NULL DEFAULT 0 CHECK (verified IN (0, 1)), '
      'added_at INTEGER NOT NULL, PRIMARY KEY (device_id))',
  'CREATE TABLE conversations (id TEXT NOT NULL, type TEXT NOT NULL, '
      'title TEXT NULL, last_message_at INTEGER NULL, '
      'unread_count INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (id))',
  "CREATE TABLE messages (id TEXT NOT NULL, conversation_id TEXT NOT NULL, "
      "sender_id TEXT NOT NULL, body TEXT NULL, "
      "type TEXT NOT NULL DEFAULT 'text', attachment_path TEXT NULL, "
      "status TEXT NOT NULL DEFAULT 'sent', created_at INTEGER NOT NULL, "
      "received_at INTEGER NULL, PRIMARY KEY (id))",
  'CREATE TABLE signal_sessions (address TEXT NOT NULL, '
      'session_data BLOB NOT NULL, PRIMARY KEY (address))',
  'CREATE TABLE backup_state ("key" TEXT NOT NULL, value TEXT NOT NULL, '
      'PRIMARY KEY ("key"))',
];

/// Statements that turn today's fresh schema back into schema 10: the tests
/// below derive older schemas from the fresh DDL and then remove what later
/// versions added. Indexes first, SQLite cannot drop an indexed column.
const _dropSchema11 = [
  'DROP INDEX conversations_space',
  'DROP INDEX messages_conversation_created',
  'DROP INDEX messages_conversation_thread_created',
  'DROP INDEX threads_conversation_activity',
  'DROP TABLE spaces',
  'DROP TABLE space_members',
  'DROP TABLE space_keys',
  'DROP TABLE space_invites_local',
  'DROP TABLE space_outbox',
  'DROP TABLE threads',
  'DROP TABLE canvases',
  'DROP TABLE canvas_versions',
  'ALTER TABLE conversations DROP COLUMN space_id',
  'ALTER TABLE conversations DROP COLUMN channel_visibility',
  'ALTER TABLE conversations DROP COLUMN channel_archived',
  'ALTER TABLE conversations DROP COLUMN channel_state_version',
  'ALTER TABLE conversations DROP COLUMN thread_unread_count',
  'ALTER TABLE messages DROP COLUMN thread_root_id',
];

void main() {
  test('v1 -> v4 keeps contacts, messages and sessions and adds bots + '
      'channels + organization + message action columns', () async {
    final db = AppDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          for (final ddl in _schemaV1) {
            raw.execute(ddl);
          }
          raw.execute(
            "INSERT INTO contacts (device_id, user_handle, identity_key, "
            "verified, added_at) VALUES ('bob', 'CT-BOB0-0001', x'0102', 1, "
            "1700000000)",
          );
          raw.execute(
            "INSERT INTO conversations (id, type, unread_count) "
            "VALUES ('bob', 'direct', 3)",
          );
          raw.execute(
            "INSERT INTO messages (id, conversation_id, sender_id, body, "
            "created_at) VALUES ('m1', 'bob', 'bob', 'hello', 1700000001)",
          );
          raw.execute(
            "INSERT INTO signal_sessions (address, session_data) "
            "VALUES ('bob.1', x'AABB')",
          );
          // Tells drift this is an existing v1 database → onUpgrade(1, 2).
          raw.execute('PRAGMA user_version = 1');
        },
      ),
    );
    addTearDown(db.close);

    // Existing data survives, the new column takes its default.
    final contact = await db.select(db.contacts).getSingle();
    expect(contact.userHandle, 'CT-BOB0-0001');
    expect(contact.identityKey, [1, 2]);
    expect(contact.verified, isTrue);
    expect(contact.isBot, isFalse);
    final message = await db.select(db.messages).getSingle();
    expect(message.body, 'hello');
    expect((await db.select(db.conversations).getSingle()).unreadCount, 3);
    expect((await db.select(db.signalSessions).getSingle()).sessionData, [
      0xAA,
      0xBB,
    ]);

    // New tables exist and are usable.
    await db
        .into(db.channels)
        .insert(
          ChannelsCompanion.insert(
            channelId: 'c1',
            handle: 'CH-AAAA-BBBB',
            name: 'News',
          ),
        );
    await db
        .into(db.channelPosts)
        .insert(
          ChannelPostsCompanion.insert(
            postId: 'p1',
            channelId: 'c1',
            kind: 'text',
            createdAt: '2026-09-17T10:00:00.000Z',
          ),
        );
    await db
        .into(db.blockedChannels)
        .insert(
          BlockedChannelsCompanion.insert(
            channelId: 'c2',
            handle: 'CH-CCCC-DDDD',
            name: 'Spam',
            blockedAt: DateTime.now(),
          ),
        );
    expect(await db.select(db.channels).get(), hasLength(1));
    expect(await db.select(db.channelPosts).get(), hasLength(1));
    expect(await db.select(db.blockedChannels).get(), hasLength(1));

    // v3 (Jay Business mode) columns take their null default on an existing
    // (anonymous) conversation.
    final conversation = await db.select(db.conversations).getSingle();
    expect(conversation.organizationId, isNull);
    expect(conversation.organizationName, isNull);

    // v4 (reply / forward / delete for everyone) columns take their defaults
    // on an existing message.
    expect(message.replyToId, isNull);
    expect(message.replyPreview, isNull);
    expect(message.forwarded, isFalse);
    expect(message.deleted, isFalse);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(
      version.read<int>('user_version'),
      AppDatabase.currentSchemaVersion,
    );
  });

  test('a fresh install creates the v2 schema directly', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    expect(await db.select(db.channels).get(), isEmpty);
    expect(await db.select(db.contacts).get(), isEmpty);
  });

  test('v1 -> v5 adds the device list tables and keeps existing rows', () async {
    final db = AppDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          for (final ddl in _schemaV1) {
            raw.execute(ddl);
          }
          raw.execute(
            "INSERT INTO conversations (id, type, unread_count) "
            "VALUES ('bob', 'direct', 3)",
          );
          // Oldest shipped schema: proves the v5 step also runs at the end
          // of the full upgrade chain, not only from v4.
          raw.execute('PRAGMA user_version = 1');
        },
      ),
    );
    addTearDown(db.close);

    expect((await db.select(db.conversations).getSingle()).unreadCount, 3);
    await db.into(db.knownDeviceLists).insert(
      KnownDeviceListsCompanion.insert(
        primaryDeviceId: 'p',
        version: 1,
        payload: 'cGF5',
        signature: 'c2ln',
      ),
    );
    await db.into(db.knownDeviceListMembers).insert(
      KnownDeviceListMembersCompanion.insert(deviceId: 'c', primaryDeviceId: 'p'),
    );
    expect(await db.select(db.knownDeviceListMembers).get(), hasLength(1));
  });

  test(
    'v5 -> v6 adds messages.edited_at + actions_json, rows survive',
    () async {
      // The v5 schema = today's DDL without the two v6 columns. Taken from a
      // fresh database instead of hand-written, so it stays exactly what drift
      // generated for v5 (the earlier columns are unchanged by v6).
      final fresh = AppDatabase(NativeDatabase.memory());
      final ddl = [
        for (final row
            in await fresh
                .customSelect(
                  "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
                  "AND name NOT LIKE 'sqlite_%'",
                )
                .get())
          row.read<String>('sql'),
      ];
      await fresh.close();

      final db = AppDatabase(
        NativeDatabase.memory(
          setup: (raw) {
            for (final statement in [...ddl, ..._dropSchema11]) {
              raw.execute(statement);
            }
            raw.execute('ALTER TABLE messages DROP COLUMN edited_at');
            raw.execute('ALTER TABLE messages DROP COLUMN actions_json');
            // ...and without the later v7 columns.
            raw.execute('ALTER TABLE channels DROP COLUMN status');
            raw.execute('ALTER TABLE channels DROP COLUMN suspended_until');
            raw.execute('ALTER TABLE channel_posts DROP COLUMN by_bot');
            raw.execute('ALTER TABLE channel_posts DROP COLUMN published_here');
            // ...and without the v8 table.
            raw.execute('DROP TABLE message_reactions');
            raw.execute('DROP TABLE message_pins');
            raw.execute('DROP TABLE poll_votes');
            raw.execute('ALTER TABLE contacts DROP COLUMN name_changed_at');
            raw.execute(
              "INSERT INTO messages (id, conversation_id, sender_id, body, "
              "created_at, reply_to_id) VALUES ('m1', 'bob', 'bob', 'hello', "
              "1700000001, 'm0')",
            );
            raw.execute('PRAGMA user_version = 5');
          },
        ),
      );
      addTearDown(db.close);

      final message = await db.select(db.messages).getSingle();
      expect(message.body, 'hello');
      expect(message.replyToId, 'm0');
      expect(message.editedAt, isNull);
      expect(message.actionsJson, isNull);

      final edited = DateTime.utc(2026, 11, 5, 12);
      await (db.update(db.messages)..where((m) => m.id.equals('m1'))).write(
        MessagesCompanion(
          editedAt: Value(edited),
          actionsJson: const Value('[{"id":"a","label":"A"}]'),
        ),
      );
      final updated = await db.select(db.messages).getSingle();
      expect(updated.editedAt!.toUtc(), edited);
      expect(updated.actionsJson, '[{"id":"a","label":"A"}]');
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(
      version.read<int>('user_version'),
      AppDatabase.currentSchemaVersion,
    );
    },
  );

  test(
    'v6 -> v7 adds channel moderation columns with safe defaults',
    () async {
      final fresh = AppDatabase(NativeDatabase.memory());
      final ddl = [
        for (final row
            in await fresh
                .customSelect(
                  "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
                  "AND name NOT LIKE 'sqlite_%'",
                )
                .get())
          row.read<String>('sql'),
      ];
      await fresh.close();

      final db = AppDatabase(
        NativeDatabase.memory(
          setup: (raw) {
            for (final statement in [...ddl, ..._dropSchema11]) {
              raw.execute(statement);
            }
            raw.execute('ALTER TABLE channels DROP COLUMN status');
            raw.execute('ALTER TABLE channels DROP COLUMN suspended_until');
            raw.execute('ALTER TABLE channel_posts DROP COLUMN by_bot');
            raw.execute('ALTER TABLE channel_posts DROP COLUMN published_here');
            raw.execute('DROP TABLE message_reactions');
            raw.execute('DROP TABLE message_pins');
            raw.execute('DROP TABLE poll_votes');
            raw.execute('ALTER TABLE contacts DROP COLUMN name_changed_at');
            raw.execute(
              "INSERT INTO channels (channel_id, handle, name) "
              "VALUES ('c1', 'CH-AAAA-BBBB', 'News')",
            );
            raw.execute(
              "INSERT INTO channel_posts (post_id, channel_id, kind, "
              "created_at) VALUES ('p1', 'c1', 'text', "
              "'2026-11-05T10:00:00.000Z')",
            );
            raw.execute('PRAGMA user_version = 6');
          },
        ),
      );
      addTearDown(db.close);

      final channel = await db.select(db.channels).getSingle();
      expect(channel.status, 'active');
      expect(channel.suspendedUntil, isNull);
      final post = await db.select(db.channelPosts).getSingle();
      expect(post.byBot, isFalse);
      expect(post.publishedHere, isFalse);
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(
      version.read<int>('user_version'),
      AppDatabase.currentSchemaVersion,
    );
    },
  );

  test('v7 -> v8 adds message_reactions, messages survive', () async {
    final fresh = AppDatabase(NativeDatabase.memory());
    final ddl = [
      for (final row
          in await fresh
              .customSelect(
                "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
                "AND name NOT LIKE 'sqlite_%'",
              )
              .get())
        row.read<String>('sql'),
    ];
    await fresh.close();

    final db = AppDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          for (final statement in [...ddl, ..._dropSchema11]) {
            raw.execute(statement);
          }
          raw.execute('DROP TABLE message_reactions');
          raw.execute('DROP TABLE message_pins');
          raw.execute('DROP TABLE poll_votes');
          raw.execute('ALTER TABLE contacts DROP COLUMN name_changed_at');
          raw.execute(
            "INSERT INTO messages (id, conversation_id, sender_id, body, "
            "created_at) VALUES ('m1', 'bob', 'bob', 'hello', 1700000001)",
          );
          raw.execute('PRAGMA user_version = 7');
        },
      ),
    );
    addTearDown(db.close);

    expect((await db.select(db.messages).getSingle()).body, 'hello');
    expect(await db.select(db.messageReactions).get(), isEmpty);
    await db
        .into(db.messageReactions)
        .insert(
          MessageReactionsCompanion.insert(
            messageId: 'm1',
            reactorId: 'alice',
            conversationId: 'bob',
            emoji: '👍',
            reactedAt: 1700000002000,
          ),
        );
    final reaction = await db.select(db.messageReactions).getSingle();
    expect(reaction.emoji, '👍');
    expect(reaction.reactedAt, 1700000002000);
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(
      version.read<int>('user_version'),
      AppDatabase.currentSchemaVersion,
    );
  });

  test('v8 -> v9 adds message_pins and poll_votes, rows survive', () async {
    final fresh = AppDatabase(NativeDatabase.memory());
    final ddl = [
      for (final row
          in await fresh
              .customSelect(
                "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
                "AND name NOT LIKE 'sqlite_%'",
              )
              .get())
        row.read<String>('sql'),
    ];
    await fresh.close();

    final db = AppDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          for (final statement in [...ddl, ..._dropSchema11]) {
            raw.execute(statement);
          }
          raw.execute('DROP TABLE message_pins');
          raw.execute('DROP TABLE poll_votes');
          raw.execute('ALTER TABLE contacts DROP COLUMN name_changed_at');
          raw.execute(
            "INSERT INTO messages (id, conversation_id, sender_id, body, "
            "created_at) VALUES ('m1', 'bob', 'bob', 'hello', 1700000001)",
          );
          raw.execute(
            "INSERT INTO message_reactions (message_id, reactor_id, "
            "conversation_id, emoji, reacted_at) "
            "VALUES ('m1', 'alice', 'bob', 'x', 1)",
          );
          raw.execute('PRAGMA user_version = 8');
        },
      ),
    );
    addTearDown(db.close);

    expect((await db.select(db.messages).getSingle()).body, 'hello');
    expect(await db.select(db.messageReactions).get(), hasLength(1));
    expect(await db.select(db.messagePins).get(), isEmpty);
    expect(await db.select(db.pollVotes).get(), isEmpty);
    await db
        .into(db.messagePins)
        .insert(
          MessagePinsCompanion.insert(
            conversationId: 'bob',
            messageId: 'm1',
            pinned: true,
            pinnedBy: 'alice',
            changedAt: 1700000002000,
          ),
        );
    await db
        .into(db.pollVotes)
        .insert(
          PollVotesCompanion.insert(
            pollId: 'm1',
            voterId: 'alice',
            conversationId: 'bob',
            options: '[0]',
            votedAt: 1700000003000,
          ),
        );
    expect((await db.select(db.messagePins).getSingle()).pinned, isTrue);
    expect((await db.select(db.pollVotes).getSingle()).options, '[0]');
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(
      version.read<int>('user_version'),
      AppDatabase.currentSchemaVersion,
    );
  });

  test('v9 -> v10 adds contacts.name_changed_at, rows keep their names', () async {
    final fresh = AppDatabase(NativeDatabase.memory());
    final ddl = [
      for (final row
          in await fresh
              .customSelect(
                "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL "
                "AND name NOT LIKE 'sqlite_%'",
              )
              .get())
        row.read<String>('sql'),
    ];
    await fresh.close();

    final db = AppDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          for (final statement in [...ddl, ..._dropSchema11]) {
            raw.execute(statement);
          }
          raw.execute('ALTER TABLE contacts DROP COLUMN name_changed_at');
          raw.execute(
            "INSERT INTO contacts (device_id, user_handle, display_name, "
            "identity_key, verified, added_at, is_bot) VALUES ('bob', "
            "'CT-BOB0-0001', 'Bob', x'01', 1, 1700000000, 0)",
          );
          raw.execute('PRAGMA user_version = 9');
        },
      ),
    );
    addTearDown(db.close);

    final contact = await db.select(db.contacts).getSingle();
    expect(contact.displayName, 'Bob');
    expect(contact.verified, isTrue);
    expect(contact.nameChangedAt, 0);
    await db
        .update(db.contacts)
        .write(const ContactsCompanion(nameChangedAt: Value(1762590000123)));
    expect(
      (await db.select(db.contacts).getSingle()).nameChangedAt,
      1762590000123,
    );
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(
      version.read<int>('user_version'),
      AppDatabase.currentSchemaVersion,
    );
  });
}
