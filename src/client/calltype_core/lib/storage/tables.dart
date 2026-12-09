import 'package:drift/drift.dart';

/// Known contacts — devices we have exchanged identity keys with.
///
/// Each contact is identified by their device UUID (not an account ID)
/// because CallType is anonymous-first: a device IS an identity until
/// the user optionally registers an account. The [identityKey] is the
/// public part of the Signal Protocol identity key pair, stored as raw
/// bytes so it can be fed directly into libsignal without re-encoding.
class Contacts extends Table {
  /// Remote device UUID — primary identity in anonymous mode.
  TextColumn get deviceId => text()();

  /// Human-readable handle (e.g. CT-A1B2-C3D4) for display.
  TextColumn get userHandle => text()();

  /// Optional friendly name set by the local user.
  TextColumn get displayName => text().nullable()();

  /// Signal Protocol identity public key (raw bytes).
  BlobColumn get identityKey => blob()();

  /// Whether the identity key has been verified out-of-band
  /// (e.g. via QR code safety number comparison).
  BoolColumn get verified => boolean().withDefault(const Constant(false))();

  /// When this contact was first added locally.
  DateTimeColumn get addedAt => dateTime()();

  /// Self-declared by the remote device at registration (server `isBot`).
  /// NOT a verification — it only drives the "BOT" badge, the third-party
  /// notice and hiding of call buttons (bots cannot take calls).
  BoolColumn get isBot => boolean().withDefault(const Constant(false))();

  /// When [displayName] was last set by the user on any own device, in ms
  /// since epoch on that device's clock; 0 = never (a profile suggestion or
  /// an old row). Contact sync between own devices is last writer wins by
  /// this value (spec 2026-11-08-contact-sync).
  IntColumn get nameChangedAt => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {deviceId};
}

/// Conversations — both 1:1 (direct) and group chats.
///
/// Conversations act as the top-level grouping for messages. The [type]
/// column distinguishes direct from group so the UI can render them
/// differently (e.g. group avatar vs. single avatar). Using a text enum
/// instead of an int keeps the DB human-readable for debugging.
// WHY (schema 11): the space view lists the channels of one space.
@TableIndex(name: 'conversations_space', columns: {#spaceId})
class Conversations extends Table {
  /// Locally generated UUID.
  TextColumn get id => text()();

  /// 'direct' or 'group' — determines rendering and encryption strategy
  /// (pairwise Double Ratchet vs. Sender Keys).
  TextColumn get type => text()();

  /// Display title — null for direct chats (derived from contact name),
  /// user-defined for groups.
  TextColumn get title => text().nullable()();

  /// Timestamp of the most recent message, used for sorting the chat list.
  DateTimeColumn get lastMessageAt => dateTime().nullable()();

  /// Badge count — reset to 0 when the user opens the conversation.
  IntColumn get unreadCount => integer().withDefault(const Constant(0))();

  /// Business mode (Jay): set once when a group is created under an
  /// organization, or backfilled after fetching `GET /groups/{id}` the first
  /// time an existing business conversation is opened. Null = anonymous —
  /// cached locally rather than re-fetched per row so the chat list can show
  /// the archive badge without an API call per conversation (KB1/E05).
  TextColumn get organizationId => text().nullable()();

  /// Display name of the organization, cached alongside [organizationId] for
  /// the banner/badge — avoids a second lookup just to show a label.
  TextColumn get organizationName => text().nullable()();

  /// Spaces (schema 11, arch-spaces-channels.md section 4): the space this
  /// group conversation is a channel of. Null = a 1:1 chat or a standalone
  /// group, shown in Home. The migration never sets it, so every chat that
  /// existed before spaces stays where it was.
  TextColumn get spaceId => text().nullable()();

  /// Channel visibility `open` or `private`; null outside a space.
  TextColumn get channelVisibility => text().nullable()();

  /// An archived channel is read-only (no new messages from this device).
  BoolColumn get channelArchived =>
      boolean().withDefault(const Constant(false))();

  /// Version of the channel `state` blob applied locally (name, category);
  /// a blob with a lower version is a rollback and is refused.
  IntColumn get channelStateVersion =>
      integer().withDefault(const Constant(0))();

  /// Sum of the unread counts of this conversation's threads. Kept apart
  /// from [unreadCount] so the channel badge can show thread activity
  /// without counting thread replies as channel messages (arch-threads.md
  /// section 4).
  IntColumn get threadUnreadCount => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Individual messages within a conversation.
///
/// Messages are stored locally after decryption. The server never sees
/// plaintext — it only relays opaque blobs. The [status] column tracks
/// delivery state so the UI can show single-check / double-check / clock
/// indicators similar to WhatsApp.
// WHY these two indexes (schema 11): thread views read one thread of one
// conversation in time order, and search narrows by conversation and time
// range (arch-canvas-search-ask.md section 2.2). Before schema 11 every
// query scanned the table, which grows with spaces and threads.
@TableIndex(
  name: 'messages_conversation_created',
  columns: {#conversationId, #createdAt},
)
@TableIndex(
  name: 'messages_conversation_thread_created',
  columns: {#conversationId, #threadRootId, #createdAt},
)
class Messages extends Table {
  /// Globally unique message ID (UUID, generated by sender).
  TextColumn get id => text()();

  /// Foreign key to [Conversations.id].
  TextColumn get conversationId => text()();

  /// Device ID of the sender (may be self for outgoing messages).
  TextColumn get senderId => text()();

  /// Decrypted message body. Null for non-text message types
  /// (e.g. image-only, file attachment).
  TextColumn get body => text().nullable()();

  /// Message content type: 'text', 'image', 'file', 'audio', 'video'.
  /// Defaults to 'text'. Determines how the UI renders the message bubble.
  TextColumn get type => text().withDefault(const Constant('text'))();

  /// Local file path for downloaded/sent attachments. Null for text-only.
  TextColumn get attachmentPath => text().nullable()();

  /// Delivery status: 'sending', 'sent', 'delivered', 'read', 'failed'.
  /// Drives the check-mark indicator in the chat UI.
  TextColumn get status => text().withDefault(const Constant('sent'))();

  /// When the message was created by the sender.
  DateTimeColumn get createdAt => dateTime()();

  /// When we received it locally — null for outgoing messages.
  DateTimeColumn get receivedAt => dateTime().nullable()();

  /// Reply: id of the quoted message. The quote is a COPY ([replyPreview])
  /// because the receiver may never have had, or may have deleted, the
  /// original. Like in WhatsApp the sender controls the quote text.
  TextColumn get replyToId => text().nullable()();

  /// Device id of the quoted message's author (to label the quote).
  TextColumn get replySenderId => text().nullable()();

  /// Quoted text (max 140 chars) or the attachment file name.
  TextColumn get replyPreview => text().nullable()();

  /// True when the message was forwarded from another conversation.
  BoolColumn get forwarded => boolean().withDefault(const Constant(false))();

  /// Tombstone of "deleted for everyone": body and attachment are wiped, the
  /// row stays so the chat shows "This message was deleted".
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();

  /// Sender's `createdAt` of the newest applied `type: edit`; null = never
  /// edited. Stored (not just a flag) because edits may arrive out of order:
  /// only an edit newer than this one is applied, so the last edit wins.
  DateTimeColumn get editedAt => dateTime().nullable()();

  /// Buttons of a bot message: JSON list of `MessageButton`
  /// (`messaging/agent_payload.dart`), null for none. JSON in one column
  /// rather than a table: at most 8 tiny entries, always read and replaced
  /// as a whole (an edit swaps the full set).
  TextColumn get actionsJson => text().nullable()();

  /// Threads (schema 11, arch-threads.md section 3): id of the thread root
  /// message when this message belongs to a thread; null = the main
  /// timeline of the conversation.
  TextColumn get threadRootId => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Persisted Signal Protocol session state.
///
/// Each entry stores the serialized Double Ratchet session for one
/// remote address (device). Stored as an opaque blob because the
/// session structure is owned by libsignal — we just persist and
/// restore it without interpreting the contents.
class SignalSessions extends Table {
  /// Signal Protocol address string (typically "deviceId.deviceIndex").
  TextColumn get address => text()();

  /// Serialized session state from libsignal.
  BlobColumn get sessionData => blob()();

  @override
  Set<Column> get primaryKey => {address};
}

/// Generic key-value store for small pieces of state that don't
/// warrant their own table — e.g. last backup timestamp, schema
/// migration flags, feature toggles.
///
/// NOT for secrets (use [SecureStorage] for those) — this table
/// lives in the unencrypted SQLite database.
class BackupState extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

/// Followed / administered public channels (WhatsApp-Channels style).
///
/// WHY separate tables instead of reusing [Conversations]/[Messages]: a
/// channel is NOT a conversation — its posts are public plaintext that the
/// server can read, so they must never mix with the E2E-encrypted chat
/// history, the chat list or chat backups.
class Channels extends Table {
  TextColumn get channelId => text()();

  /// Public discovery handle (CH-XXXX-XXXX) used in links and QR codes.
  TextColumn get handle => text()();
  TextColumn get name => text()();
  TextColumn get description => text().withDefault(const Constant(''))();

  /// Aggregate only — the server never reveals who the followers are.
  IntColumn get followerCount => integer().withDefault(const Constant(0))();

  /// 'owner' / 'admin' / 'publisher' when this device may publish, null for
  /// a follower.
  TextColumn get role => text().nullable()();

  /// An owner/admin may stop following yet still has to see the channel in
  /// order to manage it, so "listed" and "following" are separate facts.
  BoolColumn get isFollowing => boolean().withDefault(const Constant(true))();

  IntColumn get unreadCount => integer().withDefault(const Constant(0))();

  /// 'active' | 'suspended' (operator moderation). Stored, not only held in
  /// memory, so a suspended feed shows its state also offline / after a
  /// restart instead of a stale "no posts".
  TextColumn get status => text().withDefault(const Constant('active'))();

  /// UTC end of a suspension; null when active or unknown (a 403
  /// `channel_suspended` carries no date).
  DateTimeColumn get suspendedUntil => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {channelId};
}

/// Local cache of channel posts (public plaintext, see [Channels]).
class ChannelPosts extends Table {
  /// Generated by the publishing client; the primary key makes a replayed
  /// hub event or an overlapping sync page a no-op instead of a duplicate.
  TextColumn get postId => text()();
  TextColumn get channelId => text()();

  /// 'text' | 'image' | 'poll'.
  TextColumn get kind => text()();

  /// Text, image caption, or the poll JSON {question, options[], closesAt?}.
  TextColumn get body => text().withDefault(const Constant(''))();
  TextColumn get attachmentBlobPath => text().nullable()();

  /// UTC ISO-8601 string, NOT a drift DateTime: drift stores DateTime with
  /// second precision, but this exact value is sent back to the server as
  /// the `after` / `before` paging cursor. Fixed-width UTC ISO strings also
  /// sort correctly as text.
  TextColumn get createdAt => text()();

  /// JSON object emoji -> count. Only totals exist; who reacted is never
  /// exposed by the API.
  TextColumn get reactions => text().withDefault(const Constant('{}'))();
  TextColumn get myReaction => text().nullable()();

  /// JSON array with the vote count per poll option.
  TextColumn get pollVotes => text().withDefault(const Constant('[]'))();
  IntColumn get myVote => integer().nullable()();

  /// Published by a bot device: the feed labels it (rule K10, design D10).
  BoolColumn get byBot => boolean().withDefault(const Constant(false))();

  /// Published from THIS device. WHY: a publisher may delete only its own
  /// posts, but the post DTO carries no author, so the app remembers what it
  /// published itself to offer "delete" only where the server will allow it.
  BoolColumn get publishedHere =>
      boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {postId};
}

/// Channels the user blocked. Purely client-side (plan §7.5): the server is
/// only told "unfollow". The handle is stored because links and QR codes
/// carry the handle, not the id, and a blocked channel must not be
/// reopenable from a link without unblocking first.
class BlockedChannels extends Table {
  TextColumn get channelId => text()();
  TextColumn get handle => text()();
  TextColumn get name => text()();
  DateTimeColumn get blockedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {channelId};
}

/// Multi-device: the last VERIFIED signed device list of an identity (a
/// contact's, or our own). The row class is `KnownDeviceList` on purpose:
/// `DeviceList` is the parsed list in crypto/device_list.dart.
class KnownDeviceLists extends Table {
  /// The identity: the primary device ID contacts and conversations use.
  TextColumn get primaryDeviceId => text()();

  /// Highest verified version. A list below it is a replay and is rejected.
  IntColumn get version => integer()();

  /// Exact signed bytes (base64) and signature, kept so the entry of a
  /// companion (its keys) can be re-read later without the network.
  TextColumn get payload => text()();
  TextColumn get signature => text()();

  @override
  Set<Column> get primaryKey => {primaryDeviceId};
}

/// Multi-device: device ID -> identity, derived from [KnownDeviceLists].
/// Answers "whose device sent this?" with one indexed lookup per message.
class KnownDeviceListMembers extends Table {
  TextColumn get deviceId => text()();
  TextColumn get primaryDeviceId => text()();

  @override
  Set<Column> get primaryKey => {deviceId};
}

/// Chat reactions (`type: reaction`, spec 2026-11-07-message-reactions.md):
/// the CURRENT reaction of each person on a message. One row per
/// (message, reactor); a new emoji overwrites it.
///
/// WHY a table and not a column on [Messages]: a group message can carry a
/// reaction per member, and a reaction may arrive before its target (another
/// sender's queue), so it must be storable without the message row.
class MessageReactions extends Table {
  /// The reacted-to message ([Messages.id]).
  TextColumn get messageId => text()();

  /// IDENTITY of the reactor (a user's primary device id), like
  /// [Messages.senderId]: all devices of a user share one reaction.
  TextColumn get reactorId => text()();

  /// Conversation the reaction was sent in. Shown only under a message of
  /// the SAME conversation, so a reaction cannot attach to a message
  /// elsewhere by naming its id.
  TextColumn get conversationId => text()();

  /// The emoji; '' = removed. A removal is kept as a row so an older
  /// reaction that arrives late cannot bring it back.
  TextColumn get emoji => text()();

  /// Sender's `createdAt` in milliseconds since epoch: last writer wins.
  /// An int, not a drift DateTime, which keeps only whole seconds.
  IntColumn get reactedAt => integer()();

  @override
  Set<Column> get primaryKey => {messageId, reactorId};
}

/// Pinned messages (`type: pin`, spec 2026-11-08-chat-extras.md): the
/// CURRENT pin state of each message that was ever pinned in a
/// conversation. An unpin is kept as a row ([pinned] false) so an older pin
/// delivered late cannot bring it back.
class MessagePins extends Table {
  /// Conversation the pin was sent in; a pin shows only there.
  TextColumn get conversationId => text()();

  /// The pinned message ([Messages.id]); it may not have arrived yet.
  TextColumn get messageId => text()();

  BoolColumn get pinned => boolean()();

  /// IDENTITY of whoever pinned / unpinned last.
  TextColumn get pinnedBy => text()();

  /// Sender's `createdAt` in milliseconds since epoch: last writer wins.
  IntColumn get changedAt => integer()();

  @override
  Set<Column> get primaryKey => {conversationId, messageId};
}

/// Poll votes (`type: poll-vote`, spec 2026-11-08-chat-extras.md): the
/// CURRENT vote of each person on a poll.
///
/// WHY a table and not a column on [Messages]: a vote may arrive before its
/// poll (another sender's queue), and every member has one.
class PollVotes extends Table {
  /// The poll message ([Messages.id]).
  TextColumn get pollId => text()();

  /// IDENTITY of the voter (a user's primary device id).
  TextColumn get voterId => text()();

  /// Conversation the vote was sent in; counted only for a poll there.
  TextColumn get conversationId => text()();

  /// JSON list of option indexes; '[]' = vote withdrawn (kept as a row so
  /// an older vote that arrives late cannot bring it back).
  TextColumn get options => text()();

  /// Sender's `createdAt` in milliseconds since epoch: last writer wins.
  IntColumn get votedAt => integer()();

  @override
  Set<Column> get primaryKey => {pollId, voterId};
}

/// Spaces the user belongs to (schema 11, arch-spaces-channels.md section
/// 4). The server knows only ids, roles and counters; the name and the
/// channel order live in [stateJson], decrypted from the space `state`
/// blob. A row exists from the moment the server lists the space, also
/// before its key arrived (then [stateJson] is null and the UI shows the
/// space as locked).
class Spaces extends Table {
  TextColumn get id => text()();

  /// The user's role in the space: `owner`, `admin` or `member`.
  TextColumn get role => text()();

  /// Newest space key epoch the server lists (0 = unknown).
  IntColumn get keyEpoch => integer().withDefault(const Constant(0))();

  /// Server flag: a member left or was removed and the space key waits for
  /// a rotation. Blob writes and invites are refused meanwhile.
  BoolColumn get rekeyPending => boolean().withDefault(const Constant(false))();

  /// Server membership counter, compared by the rotation commit.
  IntColumn get memberVersion => integer().withDefault(const Constant(0))();

  TextColumn get defaultChannelId => text().nullable()();

  /// Version of the applied `state` blob; a lower one is refused.
  IntColumn get stateVersion => integer().withDefault(const Constant(0))();

  /// Decrypted `state` content (name, order, categories); null until the
  /// key arrives.
  TextColumn get stateJson => text().nullable()();

  /// Space settings as listed by the server (JSON object), null = defaults.
  TextColumn get settingsJson => text().nullable()();

  /// The user's own manual order of the space list. Local only (and in
  /// backups); never sent to the server, it would be metadata.
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();

  IntColumn get memberCount => integer().withDefault(const Constant(0))();

  DateTimeColumn get joinedAt => dateTime().nullable()();

  /// The space was deleted or this identity was removed: the channel
  /// conversations stay read-only with their history (section 6, step 8).
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Cache of a space's member roster (people and bots), refreshed from
/// `GET /spaces/{id}`. Not exported in backups: the server is the truth.
class SpaceMembers extends Table {
  TextColumn get spaceId => text()();

  /// Primary device id of the member identity.
  TextColumn get deviceId => text()();
  TextColumn get role => text()();
  TextColumn get userHandle => text()();
  TextColumn get displayName => text().nullable()();
  BoolColumn get isBot => boolean().withDefault(const Constant(false))();
  DateTimeColumn get joinedAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {spaceId, deviceId};
}

/// Symmetric keys of a space or of a private channel ([scopeId] = the space
/// id or the channel's group id), one row per epoch and commitment.
///
/// WHY the commitment is part of the key: a rotation that never committed
/// can leave a staged key of the same epoch as the one that won; both must
/// be storable until the server's listing decides (section 5.4).
/// Same database as the ratchet sessions, same protection.
class SpaceKeys extends Table {
  TextColumn get scopeId => text()();
  IntColumn get epoch => integer()();

  /// 32 raw key bytes.
  BlobColumn get key => blob()();

  /// 32 bytes of the key commitment the server lists.
  BlobColumn get commitment => blob()();

  /// `staged`, `current` or `previous`.
  TextColumn get status => text().withDefault(const Constant('staged'))();
  DateTimeColumn get receivedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {scopeId, epoch, commitment};
}

/// Invites this device created: the link secret never reaches the server,
/// so it is kept here to show and copy the link again.
@DataClassName('SpaceInviteLocal')
class SpaceInvitesLocal extends Table {
  TextColumn get inviteId => text()();
  TextColumn get spaceId => text()();

  /// 32 bytes of the link secret (the `#fragment` of the invite link).
  BlobColumn get secret => blob()();
  IntColumn get keyEpoch => integer()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get expiresAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {inviteId};
}

/// Durable steps of space creation, channel creation and key rotation
/// (section 6): each step is written here before its request, so a crash
/// resumes from the row instead of leaving a space without a name or a
/// half rotated key.
@DataClassName('SpaceOutboxEntry')
class SpaceOutbox extends Table {
  /// Client generated id of the operation (the idempotency key).
  TextColumn get id => text()();
  TextColumn get spaceId => text()();

  /// Operation kind, e.g. `create`, `channel-create`, `rotate`.
  TextColumn get kind => text()();

  /// JSON of the operation and its current step.
  TextColumn get payload => text()();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Threads of a conversation (schema 11, arch-threads.md section 3), keyed
/// by the root message. The registers (title, archive) keep the order key
/// of the event applied last, so events that arrive out of order converge.
@TableIndex(
  name: 'threads_conversation_activity',
  columns: {#conversationId, #lastActivityAt},
)
class Threads extends Table {
  TextColumn get conversationId => text()();
  TextColumn get rootId => text()();

  /// May be empty (the UI then shows the root's text).
  TextColumn get title => text().withDefault(const Constant(''))();

  /// Identity id of the starter; null = implicit (a reply before `start`).
  TextColumn get createdBy => text().nullable()();

  /// Display only.
  DateTimeColumn get createdAt => dateTime()();

  /// Message id of the winning `start` event.
  TextColumn get startEventId => text().nullable()();

  /// Order key of the applied `rename` (0 and empty = none).
  IntColumn get titleSeq => integer().withDefault(const Constant(0))();
  TextColumn get titleEventId => text().withDefault(const Constant(''))();

  /// Archive register.
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
  IntColumn get archiveSeq => integer().withDefault(const Constant(0))();
  TextColumn get archiveEventId => text().withDefault(const Constant(''))();

  /// The root is not stored locally and no `start` was seen.
  BoolColumn get provisional => boolean().withDefault(const Constant(false))();

  /// Non-event, non-deleted thread messages.
  IntColumn get replyCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get lastActivityAt => dateTime().nullable()();
  IntColumn get unreadCount => integer().withDefault(const Constant(0))();

  /// `default`, `all` or `none` (local only).
  TextColumn get notify => text().withDefault(const Constant('default'))();

  /// The user wrote in, started or was mentioned in this thread.
  BoolColumn get participating =>
      boolean().withDefault(const Constant(false))();

  /// Highest read `createdAt` in this thread, in ms since epoch. An int,
  /// not a drift DateTime, which keeps only whole seconds.
  IntColumn get readUpTo => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {conversationId, rootId};
}

/// The shared canvas of a space or a channel ([scopeId] = space id or the
/// channel's group id) as last fetched and verified, plus the local draft
/// (arch-canvas-search-ask.md section 1.2). Not exported in backups except
/// the draft: the server blob is the truth.
///
/// Row class `CanvasRow`: drift would derive `Canvase`, and `Canvas` is
/// dart:ui's painting class in the app.
@DataClassName('CanvasRow')
class Canvases extends Table {
  TextColumn get scopeId => text()();
  TextColumn get spaceId => text()();

  /// Blob version of [text]; 0 = never fetched (a draft only).
  IntColumn get version => integer().withDefault(const Constant(0))();
  IntColumn get keyEpoch => integer().withDefault(const Constant(0))();

  /// The canvas text (`CanvasContent.text`). Named `body` because `text`
  /// is the column builder of [Table] and breaks drift's generated schema
  /// helpers.
  TextColumn get body => text().withDefault(const Constant(''))();

  /// Identity id of the editor (display).
  TextColumn get editor => text().withDefault(const Constant(''))();

  /// Editor's clock in ms since epoch (display only).
  IntColumn get editedAt => integer().withDefault(const Constant(0))();
  TextColumn get summary => text().nullable()();

  /// The authenticated author device of the blob.
  TextColumn get authorDeviceId => text().withDefault(const Constant(''))();
  DateTimeColumn get fetchedAt => dateTime().nullable()();
  TextColumn get draftText => text().nullable()();
  IntColumn get draftBaseVersion => integer().nullable()();

  @override
  Set<Column> get primaryKey => {scopeId};
}

/// The newest 10 canvas versions per scope, local only: base of the
/// three-way merge on a publish conflict, and "what changed".
class CanvasVersions extends Table {
  TextColumn get scopeId => text()();
  IntColumn get version => integer()();
  TextColumn get body => text()();
  TextColumn get editor => text().withDefault(const Constant(''))();
  IntColumn get editedAt => integer().withDefault(const Constant(0))();
  TextColumn get summary => text().nullable()();

  @override
  Set<Column> get primaryKey => {scopeId, version};
}
