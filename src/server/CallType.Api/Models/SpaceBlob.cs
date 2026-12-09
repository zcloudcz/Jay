// ---------------------------------------------------------------------------
// SpaceBlob.cs - one end-to-end encrypted slot of a space or channel
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 3.1 and 5.2. Kind "state" holds names, description,
// categories and order; "canvas" the shared document (epic F). The server
// stores the current version only and cannot open it. Everything it sees is
// listed in the metadata table of the spaces README.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class SpaceBlob
{
    public Guid SpaceId { get; set; }

    /// <summary>The space id, or the group id of a channel.</summary>
    public Guid ScopeId { get; set; }

    /// <summary>"state" or "canvas".</summary>
    public string Kind { get; set; } = KindState;

    /// <summary>Starts at 1; every write stores baseVersion + 1 (bound into the AAD).</summary>
    public long Version { get; set; }

    /// <summary>"s" (space key), "o" (open channel, derived) or "p" (private channel key).</summary>
    public string KeyKind { get; set; } = KeyKindSpace;

    public int KeyEpoch { get; set; }

    /// <summary>Author device (a primary for "state", any device of an allowed identity for "canvas").</summary>
    public Guid UpdatedBy { get; set; }

    /// <summary>Role that authorized the write AT THAT TIME: owner, admin, manager, member or bot.</summary>
    public string AuthorRole { get; set; } = string.Empty;

    public DateTimeOffset UpdatedAt { get; set; }

    public byte[] Ciphertext { get; set; } = [];

    public const string KindState = "state";
    public const string KindCanvas = "canvas";
    public const string KeyKindSpace = "s";
    public const string KeyKindOpen = "o";
    public const string KeyKindPrivate = "p";

    /// <summary>Ciphertext limits in bytes (413 above).</summary>
    public const int MaxStateBytes = 64 * 1024;
    public const int MaxCanvasBytes = 256 * 1024;

    /// <summary>nonce(12) + tag(16): anything shorter cannot be a sealed blob.</summary>
    public const int MinBytes = 12 + 16 + 1;
}
