namespace CallType.Api.Models;

// One persistent opaque object per identity, independent of expiring media.
public class ProfileAvatar
{
    public Guid IdentityId { get; set; }
    public Guid? AvatarId { get; set; }
    public long Version { get; set; }
    public byte[]? Ciphertext { get; set; }
    public DateTimeOffset UpdatedAt { get; set; }
    // Successful uploads only; removing bytes never resets this budget.
    public DateTimeOffset ChangeWindowStart { get; set; }
    public int ChangeCount { get; set; }
}
