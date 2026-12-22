namespace CallType.Api.Configuration;

public sealed class ProfileOptions
{
    public int MaxAvatarBytes { get; set; } = 131072;
    public int MaxAvatarChangesPerDay { get; set; } = 20;
}
