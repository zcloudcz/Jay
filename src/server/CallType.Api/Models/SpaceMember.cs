// ---------------------------------------------------------------------------
// SpaceMember.cs - one identity in a space
// ---------------------------------------------------------------------------
// DeviceId is ALWAYS the primary device (the identity): the server resolves a
// companion id before it writes a row. Unlike GroupMember (which stores ids as
// supplied), a companion row here would split one person into two members.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class SpaceMember
{
    public Guid SpaceId { get; set; }

    /// <summary>Primary device id of the member identity.</summary>
    public Guid DeviceId { get; set; }

    /// <summary>"owner" (exactly one), "admin" or "member". Bots are "member", or "owner" of a space they created (D23).</summary>
    public string Role { get; set; } = RoleMember;

    public DateTimeOffset JoinedAt { get; set; }

    /// <summary>Join provenance (owner and admins see it): who added the member, if added directly.</summary>
    public Guid? AddedBy { get; set; }

    /// <summary>Join provenance: the invite used for a link join (S05).</summary>
    public Guid? InviteId { get; set; }

    public const string RoleOwner = "owner";
    public const string RoleAdmin = "admin";
    public const string RoleMember = "member";

    public Space Space { get; set; } = null!;
    public Device Device { get; set; } = null!;
}
