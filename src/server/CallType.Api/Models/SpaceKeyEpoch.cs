// ---------------------------------------------------------------------------
// SpaceKeyEpoch.cs - commitment to one random space or private channel key
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 5.1 (decision D26). Commitment = HMAC-SHA256 under
// the secret key, so it reveals nothing about the key, yet a receiver can
// check that a key it got from another member is THE key of that scope and
// epoch. The signature is made by the device that generated the key; the
// server only stores it and never verifies it (clients do).
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class SpaceKeyEpoch
{
    public Guid SpaceId { get; set; }

    /// <summary>The space id (space key) or the group id of a private channel.</summary>
    public Guid ScopeId { get; set; }

    public int Epoch { get; set; }

    /// <summary>32 bytes.</summary>
    public byte[] Commitment { get; set; } = [];

    /// <summary>64 bytes, Ed25519.</summary>
    public byte[] Signature { get; set; } = [];

    public Guid SignerDeviceId { get; set; }

    /// <summary>Role the server enforced when the key was stored: "owner", "admin" or "manager".</summary>
    public string SignerRole { get; set; } = string.Empty;

    public DateTimeOffset CreatedAt { get; set; }
}
