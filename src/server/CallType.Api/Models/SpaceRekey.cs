// ---------------------------------------------------------------------------
// SpaceRekey.cs - a staged, membership-versioned key rotation (A17)
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 6.4 (decision D24). A rotator begins a rekey, stages
// every blob of the scope re-sealed under the new key, then commits in ONE
// transaction under the space row lock. Nothing is visible to other members
// before the commit, so a crash at any step leaves the scope at its old epoch
// with RekeyPending still set. Rows live at most 24 hours.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class SpaceRekey
{
    public Guid RekeyId { get; set; }

    public Guid SpaceId { get; set; }

    /// <summary>The space id (space key) or the group id of a channel.</summary>
    public Guid ScopeId { get; set; }

    /// <summary>
    /// Target epoch: space scope = space epoch + 1; private channel and
    /// open to private = channel epoch + 1; private to open = the current
    /// SPACE epoch (the blobs move to the derived open key, kind "o").
    /// </summary>
    public int Epoch { get; set; }

    /// <summary>Key commitment (32 bytes); null only for a private to open change (no new random key).</summary>
    public byte[]? Commitment { get; set; }

    /// <summary>Ed25519 signature (64 bytes) of the generating device; null with Commitment.</summary>
    public byte[]? Signature { get; set; }

    /// <summary>"open" or "private" for a visibility change, else null.</summary>
    public string? TargetVisibility { get; set; }

    /// <summary>Rotator DEVICE (a primary: rekey is a management action). Only it may stage and commit.</summary>
    public Guid StartedBy { get; set; }

    public DateTimeOffset StartedAt { get; set; }

    public DateTimeOffset ExpiresAt { get; set; }

    /// <summary>
    /// Set when a member of the scope was removed after begin. The next key
    /// may already have reached the removed identity, so this rekey can
    /// never commit (409 membership_changed, removed = true), even when the
    /// caller supplies the latest MemberVersion (6.4 flow 4).
    /// </summary>
    public bool MemberRemoved { get; set; }

    public List<SpaceRekeyBlob> Blobs { get; set; } = [];

    public static readonly TimeSpan Lifetime = TimeSpan.FromHours(24);

    /// <summary>Another caller may begin a rekey of the same scope once the running one is this old.</summary>
    public static readonly TimeSpan TakeoverAfter = TimeSpan.FromMinutes(10);
}

/// <summary>One staged slot: the blob re-sealed under the new key, replaced at commit.</summary>
public class SpaceRekeyBlob
{
    public Guid RekeyId { get; set; }

    public Guid ScopeId { get; set; }

    /// <summary>"state" or "canvas".</summary>
    public string Kind { get; set; } = SpaceBlob.KindState;

    /// <summary>The stored version the rotator re-sealed; the commit stores BaseVersion + 1.</summary>
    public long BaseVersion { get; set; }

    public byte[] Ciphertext { get; set; } = [];

    public DateTimeOffset StagedAt { get; set; }

    public SpaceRekey Rekey { get; set; } = null!;
}
