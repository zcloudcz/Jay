// ---------------------------------------------------------------------------
// GatewayOptions.cs - Settings of the push gateway ("Gateway" section)
// ---------------------------------------------------------------------------
// The provider settings are the API server's own keys (Push:FcmServiceAccountJson,
// Push:Apns:*, Push:WebPush:*), so moving a provider from the API to the
// gateway is a copy of settings. Contract: arch-private-push.md section 5.
// ---------------------------------------------------------------------------

namespace CallType.PushGateway;

public sealed class GatewayOptions
{
    public const string SectionName = "Gateway";

    /// <summary>Shortest accepted API key: a guessable key would let anybody push through the gateway.</summary>
    public const int MinApiKeyLength = 32;

    /// <summary>Bearer key the API server sends. Empty or shorter than 32 = every call is 401.</summary>
    public string? ApiKey { get; set; }

    /// <summary>X25519 private key (base64url, 32 bytes) that opens sealed tokens.</summary>
    public string? PrivateKey { get; set; }

    /// <summary>
    /// The key before a rotation, still accepted for opening until devices
    /// re-register; the key id in the sealed blob selects it.
    /// </summary>
    public string? PreviousPrivateKey { get; set; }

    /// <summary>
    /// Allowed <c>platform/app/env</c> tuples, e.g. <c>apns/cz.zcloud.jay/prod</c>,
    /// <c>apns-voip/cz.zcloud.jay/prod</c>, <c>fcm/cz.zcloud.jay/prod</c>,
    /// <c>webpush/app.jaychat.app/prod</c>. Env: <c>Gateway__Apps__0=...</c>.
    /// A sealed token for any other app or environment is not delivered.
    /// </summary>
    public List<string> Apps { get; set; } = [];

    /// <summary>
    /// Host suffixes of the Web Push services subscriptions may point at
    /// (e.g. <c>fcm.googleapis.com</c>, <c>push.services.mozilla.com</c>,
    /// <c>notify.windows.com</c>, <c>push.apple.com</c>). A host matches when it
    /// equals a suffix or ends with "." + suffix.
    /// </summary>
    public List<string> WebPushHosts { get; set; } = [];

    /// <summary>Pushes per minute for the (single) API key; above it 429.</summary>
    public int RateLimitPerMinute { get; set; } = 6000;

    internal bool AllowsApp(string platform, string app, string env)
    {
        var tuple = $"{platform}/{app}/{env}";
        return Apps.Any(a => string.Equals(a.Trim(), tuple, StringComparison.Ordinal));
    }

    internal bool AllowsWebPushHost(string host)
    {
        host = host.TrimEnd('.').ToLowerInvariant();
        foreach (var raw in WebPushHosts)
        {
            var suffix = raw.Trim().TrimStart('.').ToLowerInvariant();
            if (suffix.Length == 0) continue;
            if (host == suffix || host.EndsWith("." + suffix, StringComparison.Ordinal)) return true;
        }
        return false;
    }
}
