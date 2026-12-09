// ---------------------------------------------------------------------------
// SpaceInvite.cs - a space invite link (bearer capability)
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 3.1, 3.2 (A14-A16) and 5.3. The link secret lives
// only in the URL fragment and never reaches the server. The server keeps the
// SHA-256 of the auth token derived from it (to admit preview and join) and
// the invite grant wrapped under a key derived from it (opaque here). An
// invite is usable only while KeyEpoch equals the space's current key epoch:
// after a rotation it is "stale" until its creator re-wraps it, so a link
// never hands out a key the removed member also holds.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class SpaceInvite
{
    /// <summary>Client generated (random v4); also the visible part of the link.</summary>
    public Guid InviteId { get; set; }

    public Guid SpaceId { get; set; }

    /// <summary>Identity (primary device) that created the invite. No FK: device deletion revokes and deletes explicitly.</summary>
    public Guid CreatedBy { get; set; }

    public DateTimeOffset CreatedAt { get; set; }

    /// <summary>Null = no expiry (owner and admins only); else at most 30 days after creation.</summary>
    public DateTimeOffset? ExpiresAt { get; set; }

    /// <summary>1..1000 or null (unlimited).</summary>
    public int? MaxUses { get; set; }

    public int Uses { get; set; }

    /// <summary>
    /// Time of the last counted use. Lets the cleanup purge a used-up invite
    /// 30 days after it was used up (the spec's "purged 30 days later").
    /// </summary>
    public DateTimeOffset? LastUsedAt { get; set; }

    public DateTimeOffset? RevokedAt { get; set; }

    /// <summary>A bot device may join through this invite (default false, arch-agent-api.md 3.1 note).</summary>
    public bool AllowBots { get; set; }

    /// <summary>SHA-256("CallType-SpaceInvite-v1" 0x00 authToken), 32 bytes.</summary>
    public byte[] AuthTokenHash { get; set; } = [];

    /// <summary>Invite grant wrapped by the link (opaque, at most 320 bytes).</summary>
    public byte[] WrappedKey { get; set; } = [];

    /// <summary>Space key epoch the grant carries; the invite is usable only at the current epoch.</summary>
    public int KeyEpoch { get; set; }

    public const int MaxWrappedKeyBytes = 320;

    /// <summary>nonce(12) + tag(16) + at least one byte.</summary>
    public const int MinWrappedKeyBytes = 29;

    public const int MaxActivePerSpace = 50;
    public const int MaxUsesLimit = 1000;
    public static readonly TimeSpan MaxLifetime = TimeSpan.FromDays(30);

    /// <summary>Revoked, expired and used-up rows are purged this long after they died.</summary>
    public static readonly TimeSpan PurgeAfter = TimeSpan.FromDays(30);

    /// <summary>Not revoked, not expired, not used up (key epoch not considered).</summary>
    public bool IsAlive(DateTimeOffset now) =>
        RevokedAt is null && (ExpiresAt is null || ExpiresAt > now) && (MaxUses is null || Uses < MaxUses);
}
