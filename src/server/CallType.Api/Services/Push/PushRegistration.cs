// ---------------------------------------------------------------------------
// PushRegistration.cs - Validation of PUT /devices/{id}/push-token bodies
// ---------------------------------------------------------------------------
// Pure function so every platform rule of the contract (section 1.1) is
// unit tested without HTTP. Returns the token in the form it is STORED in:
// APNs hex lowercased, Web Push subscription re-serialized canonically.
// ---------------------------------------------------------------------------

using System.Text.RegularExpressions;

namespace CallType.Api.Services;

public static partial class PushRegistration
{
    public const int MaxTokenLength = 2048;
    public const int MaxLocaleLength = 16;

    public static readonly string[] Platforms = ["fcm", "apns", "webpush"];

    /// <summary>Error codes of the contract, returned as the "error" extension of a 400.</summary>
    public const string InvalidPlatform = "invalid_platform";
    public const string InvalidToken = "invalid_token";
    public const string InvalidLocale = "invalid_locale";

    public static (string? Token, string? Error) ValidateToken(string? platform, string? token)
    {
        if (platform is null || !Platforms.Contains(platform)) return (null, InvalidPlatform);
        if (string.IsNullOrWhiteSpace(token) || token.Length > MaxTokenLength) return (null, InvalidToken);
        switch (platform)
        {
            case "apns":
                // Apple device tokens are 32 bytes today but Apple documents
                // them as variable length, hence 64..200 hex chars instead of 64.
                var hex = token.Trim();
                return ApnsToken().IsMatch(hex) ? (hex.ToLowerInvariant(), null) : (null, InvalidToken);
            case "webpush":
                var subscription = WebPushSubscription.TryParse(token);
                return subscription is null ? (null, InvalidToken) : (subscription.ToJson(), null);
            default:
                // FCM tokens are opaque; only Google can tell whether one is real.
                return (token.Trim(), null);
        }
    }

    /// <summary>Null/blank = no locale (English texts). Loose BCP-47 shape, "_" tolerated.</summary>
    public static (string? Locale, string? Error) ValidateLocale(string? locale)
    {
        if (string.IsNullOrWhiteSpace(locale)) return (null, null);
        var trimmed = locale.Trim();
        return trimmed.Length <= MaxLocaleLength && LocaleShape().IsMatch(trimmed)
            ? (trimmed, null)
            : (null, InvalidLocale);
    }

    [GeneratedRegex("^[0-9a-fA-F]{64,200}$")]
    private static partial Regex ApnsToken();

    // -----------------------------------------------------------------------
    // Sealed registration (arch-private-push.md section 4.1)
    // -----------------------------------------------------------------------

    public const string GatewayPlatform = "gateway";
    public const int MaxSealedTokenLength = PushSeal.MaxSealedLength;

    /// <summary>
    /// Column limit of Devices.VoipPushSealed. A sealed APNs VoIP token is
    /// 8 + 32 + 12 + 512 + 16 bytes = 774 base64url characters.
    /// </summary>
    public const int MaxSealedVoipLength = 1024;

    public static readonly string[] ProviderClasses = ["fcm", "apns", "webpush"];

    public const string InvalidClass = "invalid_class";
    public const string InvalidPushKey = "invalid_push_key";
    public const string UnknownGatewayKey = "unknown_gateway_key";

    // keyId(8) + eph.public(32) + nonce(12) + tag(16): a blob without any
    // ciphertext cannot be a sealed token.
    private const int MinSealedBytes = 8 + 32 + 12 + 16;

    /// <summary>
    /// A sealed token as stored: base64url, at most <paramref name="maxLength"/>
    /// characters, and long enough to hold the seal header. The server cannot
    /// open it (it has no gateway private key), so this is all it can check;
    /// the key id inside must match the one the client named.
    /// </summary>
    public static (string? Token, string? Error) ValidateSealedToken(string? token, int maxLength, string? keyId)
    {
        if (string.IsNullOrWhiteSpace(token)) return (null, InvalidToken);
        var trimmed = token.Trim();
        if (trimmed.Length > maxLength || !Base64UrlShape().IsMatch(trimmed)) return (null, InvalidToken);
        if (PushSeal.DecodeBase64Url(trimmed) is not { Length: >= MinSealedBytes } bytes) return (null, InvalidToken);
        // A blob sealed to another key than the one named in "keyId" would be
        // "rejected" by the gateway on every push; refuse it up front.
        if (keyId is not null && !string.Equals(Convert.ToHexStringLower(bytes.AsSpan(0, PushSeal.KeyIdLength)),
                keyId, StringComparison.Ordinal))
            return (null, InvalidToken);
        return (trimmed, null);
    }

    /// <summary>The 32-byte push key, base64 or base64url, with or without padding.</summary>
    public static (byte[]? Key, string? Error) ValidatePushKey(string? pushKey)
    {
        if (string.IsNullOrWhiteSpace(pushKey)) return (null, InvalidPushKey);
        var normalized = pushKey.Trim().Replace('+', '-').Replace('/', '_');
        return PushSeal.DecodeBase64Url(normalized) is { Length: PushData.KeyLength } key
            ? (key, null)
            : (null, InvalidPushKey);
    }

    /// <summary>The key id must be the configured gateway's; null configured = no gateway = always unknown.</summary>
    public static string? ValidateKeyId(string? keyId, string? configuredKeyId) =>
        configuredKeyId is not null && string.Equals(keyId?.Trim(), configuredKeyId, StringComparison.Ordinal)
            ? null
            : UnknownGatewayKey;

    [GeneratedRegex("^[A-Za-z0-9_-]+={0,2}$")]
    private static partial Regex Base64UrlShape();

    [GeneratedRegex("^[A-Za-z]{2,8}([-_][A-Za-z0-9]{1,8})*$")]
    private static partial Regex LocaleShape();
}
