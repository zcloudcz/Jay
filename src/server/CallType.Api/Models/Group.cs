// ---------------------------------------------------------------------------
// Group.cs — Encrypted group metadata
// ---------------------------------------------------------------------------
// Groups are a server-side construct for fan-out: when a member sends a
// message, the server knows which devices to relay it to. The group name
// is encrypted client-side (NameEncrypted) so the server never learns it.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class Group
{
    public Guid GroupId { get; set; }

    /// <summary>
    /// Group display name encrypted with the group's shared symmetric key.
    /// Null for unnamed groups (e.g. ad-hoc multi-device chats).
    /// The server stores this blob for convenience but cannot decrypt it.
    /// </summary>
    public byte[]? NameEncrypted { get; set; }

    /// <summary>
    /// DeviceId of the device that created the group. Used for audit and
    /// default admin assignment.
    /// </summary>
    public Guid CreatedBy { get; set; }

    public DateTimeOffset CreatedAt { get; set; }

    /// <summary>
    /// Null for anonymous groups (the vast majority — never changes). Set only
    /// for a business group owned by an organization (plan §1); Delivery knows
    /// organizations only by this id — no FK into the separate Audit database
    /// (KB3: the two databases stay independent, different credentials).
    /// </summary>
    public Guid? OrganizationId { get; set; }

    /// <summary>
    /// True for the one distinguished business group per organization used as
    /// its emergency channel (E07, spec 2.3/2.6) — lets EmergencyEndpoints find
    /// "the" emergency group without guessing among an org's other business
    /// groups. Always false for anonymous groups and for ordinary business
    /// groups created via POST /groups/business.
    /// </summary>
    public bool IsEmergencyChannel { get; set; }

    /// <summary>
    /// Whether and how bots in this group may talk to each other
    /// (bot conversations design D1-D4). Plaintext metadata on purpose, like
    /// membership and roles: the bots enforce the rules client-side and must
    /// be able to read them; message content stays E2E. Stored as columns of
    /// the Groups table (owned type), never null.
    /// </summary>
    public GroupBotTalk BotTalk { get; set; } = new();

    /// <summary>
    /// Topic METADATA only (spec 2026-11-13-group-topics row 6): the topic
    /// text is E2E (a "group-topic" control message); the server records
    /// which version an admin set so receivers can refuse a topic from a
    /// non-admin or a stale/forged version. Server-assigned, strictly
    /// increasing (max(stored + 1, now in Unix ms)). Null = never set.
    /// </summary>
    public long? TopicVersion { get; set; }

    /// <summary>Admin device (= identity, companions cannot manage groups) that recorded TopicVersion.</summary>
    public Guid? TopicUpdatedBy { get; set; }

    public DateTimeOffset? TopicUpdatedAt { get; set; }

    // ----- Spaces (arch-spaces-channels.md 3.1). All null/default for a
    // standalone group, so existing groups need no data migration. -----

    /// <summary>Null = standalone group (shown in Home). Set = a channel of that space.</summary>
    public Guid? SpaceId { get; set; }

    /// <summary>"open" (every human space member is a member) or "private"; null for standalone groups.</summary>
    public string? Visibility { get; set; }

    /// <summary>Archived channel: read only, the hub refuses sends with channel_archived.</summary>
    public DateTimeOffset? ArchivedAt { get; set; }

    /// <summary>
    /// Private channel key epoch. Never reset, also across visibility
    /// changes, so an old key can never be confused with a new one.
    /// 0 = the channel never had its own key.
    /// </summary>
    public int KeyEpoch { get; set; }

    /// <summary>Set by a removal from a private channel, cleared only by its rekey commit (S05).</summary>
    public bool RekeyPending { get; set; }

    public DateTimeOffset? RekeyPendingSince { get; set; }

    public const string VisibilityOpen = "open";
    public const string VisibilityPrivate = "private";

    // Navigation property
    public List<GroupMember> Members { get; set; } = [];
}
