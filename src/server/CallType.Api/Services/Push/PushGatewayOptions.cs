// ---------------------------------------------------------------------------
// PushGatewayOptions.cs - API server side of the private push gateway
// ---------------------------------------------------------------------------
// Bound from "Push:Gateway" (env: Push__Gateway__Url, ...). Contract:
// docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md sections 4
// and 4.3. An empty Url switches the whole feature off: GET
// /push/gateway-key answers 404, sealed registrations are refused with
// unknown_gateway_key, and devices that were already sealed are skipped (not
// cleared) until they register again.
// ---------------------------------------------------------------------------

namespace CallType.Api.Services;

public class PushGatewayOptions
{
    public const string SectionName = "Push:Gateway";

    /// <summary>
    /// Shortest accepted bearer, the same rule the gateway applies to
    /// Gateway:ApiKey (it answers 401 to anything shorter).
    /// </summary>
    public const int MinApiKeyLength = 32;

    /// <summary>Base URL of the gateway, e.g. https://push.example.net. Empty = feature off.</summary>
    public string? Url { get; set; }

    /// <summary>Bearer for POST /v1/push; the same value as the gateway's Gateway:ApiKey.</summary>
    public string? ApiKey { get; set; }

    /// <summary>
    /// The gateway's X25519 public key (base64url, 32 bytes). The API server
    /// only announces it and checks key ids against it; it never holds the
    /// private key, so it can never open a sealed token.
    /// </summary>
    public string? PublicKey { get; set; }

    /// <summary>The decoded public key, or null when it is missing or not 32 bytes.</summary>
    public byte[]? PublicKeyBytes() =>
        string.IsNullOrWhiteSpace(PublicKey) ? null
        : PushSeal.DecodeBase64Url(PublicKey.Trim()) is { Length: 32 } key ? key : null;

    /// <summary>
    /// True only when every part is usable. A half configuration (URL without
    /// key) behaves like "off" instead of announcing a gateway the server
    /// cannot call; ProductionConfigurationValidator refuses it at startup.
    /// </summary>
    public bool IsConfigured =>
        Uri.TryCreate(Url, UriKind.Absolute, out _)
        && ApiKey is { Length: >= MinApiKeyLength }
        && PublicKeyBytes() is not null;
}
