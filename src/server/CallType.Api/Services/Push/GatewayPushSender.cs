// ---------------------------------------------------------------------------
// GatewayPushSender.cs - Alerts and rings through the private push gateway
// ---------------------------------------------------------------------------
// Contract: arch-private-push.md sections 4.2 and 5. For a device registered
// with platform "gateway" the API server never holds the provider token, only
// the token sealed to the gateway's key. It posts
//   {sealed, kind, locale, collapse, d, ttl, callId}
// to POST {Push:Gateway:Url}/v1/push. Nothing in that body names the device,
// the identity or the conversation: "d" is encrypted with the device's
// pushKey and "collapse" is an HMAC under the same key (PushData). Only the
// one-time call id of a ring travels in clear (native handlers ring with it
// before they can read the key).
//
// Not an IPushSender / IRingPushSender (deviation from section 4.2, recorded
// in section 4.4 of the spec): those interfaces carry only a token string and
// have no "rejected" result, while a gateway send needs the device's pushKey
// and must tell "rejected" (counted towards clearing) from "retry" (never
// clears). PushNotificationService calls this class directly.
// ---------------------------------------------------------------------------

using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Options;

namespace CallType.Api.Services;

/// <summary>The gateway's answer (section 5), plus <see cref="Disabled"/> for "not called at all".</summary>
public enum GatewayPushResult
{
    Sent,

    /// <summary>The provider says the token is gone: compare-and-clear the channel.</summary>
    Dead,

    /// <summary>Provider 5xx, timeout, any non-200 from the gateway, network error: keep the token.</summary>
    Retry,

    /// <summary>The sealed token does not open or fails a gateway check; three in a row clear it.</summary>
    Rejected,

    /// <summary>The gateway is not configured on this server; nothing was sent.</summary>
    Disabled,
}

public sealed class GatewayPushSender
{
    public const string HttpClientName = "pushgateway";

    /// <summary>Alert TTL sent to the gateway: 28 days, the provider maximum (it caps it per platform anyway).</summary>
    public const int AlertTtlSeconds = 28 * 24 * 3600;

    public const string KindCallRing = "call_ring";
    public const string KindCallCancelled = "call_cancelled";

    /// <summary>Alert kinds the gateway knows; anything else is never sent to it.</summary>
    private static readonly string[] AlertKinds =
        [PushTypes.Message, PushTypes.GroupMessage, PushTypes.IncomingCall, PushTypes.ChannelPost];

    private readonly IHttpClientFactory _httpFactory;
    private readonly PushGatewayOptions _options;
    private readonly ILogger<GatewayPushSender> _logger;
    private readonly byte[]? _publicKey;

    public GatewayPushSender(IHttpClientFactory httpFactory, IOptions<PushGatewayOptions> options,
        ILogger<GatewayPushSender> logger)
    {
        _httpFactory = httpFactory;
        _options = options.Value;
        _logger = logger;
        if (!_options.IsConfigured)
        {
            if (!string.IsNullOrWhiteSpace(_options.Url))
                logger.LogError("Push:Gateway:Url is set but Push:Gateway:ApiKey or Push:Gateway:PublicKey is " +
                                "missing or invalid, the private push gateway is DISABLED");
            else
                logger.LogInformation("Private push gateway disabled (Push:Gateway:Url not set)");
            return;
        }
        _publicKey = _options.PublicKeyBytes();
        KeyId = PushSeal.KeyId(_publicKey);
    }

    public bool IsConfigured => _publicKey is not null;

    /// <summary>Key id of the configured gateway key (16 hex characters), null when off.</summary>
    public string? KeyId { get; }

    /// <summary>The configured public key as base64url without padding, null when off.</summary>
    public string? PublicKey => _publicKey is null ? null : System.Buffers.Text.Base64Url.EncodeToString(_publicKey);

    /// <summary>
    /// Section 7: a ring that hits a transient gateway failure is retried
    /// once after this delay (a missed ring is a missed call; a missed alert
    /// is only a later notification). Settable for tests.
    /// </summary>
    public TimeSpan RingRetryDelay { get; set; } = TimeSpan.FromSeconds(2);

    public Task<GatewayPushResult> SendAlertAsync(string sealedToken, byte[] pushKey, PushNotification notification,
        string? locale, CancellationToken ct)
    {
        if (!IsConfigured) return Task.FromResult(GatewayPushResult.Disabled);
        if (!AlertKinds.Contains(notification.Type)) return Task.FromResult(GatewayPushResult.Disabled);
        var body = new JsonObject
        {
            ["sealed"] = sealedToken,
            ["kind"] = notification.Type,
            ["locale"] = locale,
            ["collapse"] = PushData.Collapse(pushKey, notification.ConversationId),
            ["d"] = PushData.Encrypt(pushKey, notification.Type, notification.ConversationId, null),
            ["ttl"] = AlertTtlSeconds,
        };
        // Background sync (spec 2026-12-19-background-sync): one constant
        // flag so the sealed route is not second class. An older gateway
        // ignores the unknown field and sends the plain alert.
        if (notification.BackgroundSync && notification.IsChatMessage) body["bg"] = true;
        return PostAsync(body, notification.Type, ct);
    }

    /// <summary>
    /// A ring (<see cref="PushTypes.IncomingCall"/> with a call id) or an
    /// Android cancellation (<see cref="PushTypes.CallCancelled"/>). The
    /// caller chooses the route; the gateway refuses a cancel to a VoIP token
    /// anyway (section 5), the route table never sends one.
    /// </summary>
    public async Task<GatewayPushResult> SendRingAsync(string sealedToken, byte[] pushKey,
        PushNotification notification, string? locale, CancellationToken ct)
    {
        if (!IsConfigured) return GatewayPushResult.Disabled;
        if (!IsUuid(notification.CallId)) return GatewayPushResult.Disabled;
        var kind = notification.Type == PushTypes.CallCancelled ? KindCallCancelled : KindCallRing;
        // d keeps the type the existing app handling expects (incoming_call
        // with a call id, or call_cancelled), so a v2 decrypt continues on
        // the v1 code path (section 6.2).
        var body = new JsonObject
        {
            ["sealed"] = sealedToken,
            ["kind"] = kind,
            ["locale"] = locale,
            ["d"] = PushData.Encrypt(pushKey, notification.Type, notification.ConversationId, notification.CallId),
            ["callId"] = notification.CallId,
        };
        var result = await PostAsync(body, kind, ct);
        if (result != GatewayPushResult.Retry || kind != KindCallRing) return result;
        await Task.Delay(RingRetryDelay, ct);
        return await PostAsync(body, kind, ct);
    }

    /// <summary>The gateway accepts only a UUID in the clear call id field (S27 body rules).</summary>
    public static bool IsUuid(string? callId) => callId is not null && Guid.TryParseExact(callId, "D", out _);

    private async Task<GatewayPushResult> PostAsync(JsonObject body, string kind, CancellationToken ct)
    {
        try
        {
            var http = _httpFactory.CreateClient(HttpClientName);
            using var request = new HttpRequestMessage(HttpMethod.Post,
                new Uri(new Uri(_options.Url!.TrimEnd('/') + "/"), "v1/push"))
            {
                Content = new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json"),
            };
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _options.ApiKey);
            using var response = await http.SendAsync(request, ct);
            // Every non-200 (400, 401, 429, 503) is "retry" (S27): only the
            // device's own token may ever be cleared, never because of the
            // gateway's state or a configuration mistake on either side.
            if (response.StatusCode != System.Net.HttpStatusCode.OK)
            {
                _logger.LogWarning("Push gateway answered {Status} for {Kind}", (int)response.StatusCode, kind);
                return GatewayPushResult.Retry;
            }
            using var doc = JsonDocument.Parse(await response.Content.ReadAsStringAsync(ct));
            var result = doc.RootElement.TryGetProperty("result", out var r) && r.ValueKind == JsonValueKind.String
                ? r.GetString()
                : null;
            return result switch
            {
                "sent" => GatewayPushResult.Sent,
                "dead" => GatewayPushResult.Dead,
                "rejected" => GatewayPushResult.Rejected,
                _ => GatewayPushResult.Retry,
            };
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or JsonException
                                       or InvalidOperationException)
        {
            // Exception TYPE only: the body carries the sealed token and d.
            _logger.LogWarning("Push gateway call for {Kind} failed: {Error}", kind, ex.GetType().Name);
            return GatewayPushResult.Retry;
        }
    }
}
