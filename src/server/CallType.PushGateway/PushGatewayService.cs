// ---------------------------------------------------------------------------
// PushGatewayService.cs - One push: open, check, send, map the result
// ---------------------------------------------------------------------------
// Stateless on purpose (spec section 5): no database, no cache keyed by a
// token or anything else, so a leak of the gateway yields nothing about
// identities and nothing outlives a request. Order: open the sealed token,
// run every check, and only then talk to a provider; any failure before
// sending is "rejected" and nothing leaves the gateway.
// ---------------------------------------------------------------------------

using System.Text.RegularExpressions;
using CallType.Push;
using Microsoft.Extensions.Options;

namespace CallType.PushGateway;

public static class GatewayResults
{
    public const string Sent = "sent";
    public const string Dead = "dead";
    public const string Retry = "retry";
    public const string Rejected = "rejected";
}

/// <summary>Outcome of one push plus the platform, for the one log line.</summary>
public sealed record GatewayOutcome(string Result, string Platform);

public sealed partial class PushGatewayService
{
    private readonly IReadOnlyList<PushSealKeyPair> _keys;
    private readonly GatewayOptions _options;
    private readonly FcmSender _fcm;
    private readonly ApnsSender _apns;
    private readonly WebPushSender _webPush;
    private readonly IHostAddressResolver _resolver;
    private readonly TimeProvider _clock;

    public PushGatewayService(IOptions<GatewayOptions> options, FcmSender fcm, ApnsSender apns,
        WebPushSender webPush, IHostAddressResolver resolver, TimeProvider clock, ILogger<PushGatewayService> logger)
    {
        _options = options.Value;
        _fcm = fcm;
        _apns = apns;
        _webPush = webPush;
        _resolver = resolver;
        _clock = clock;
        var keys = new List<PushSealKeyPair>();
        foreach (var (name, value) in new[]
                 {
                     ("Gateway:PrivateKey", _options.PrivateKey),
                     ("Gateway:PreviousPrivateKey", _options.PreviousPrivateKey),
                 })
        {
            if (string.IsNullOrWhiteSpace(value)) continue;
            try
            {
                keys.Add(PushSealKeyPair.FromPrivateKey(value.Trim()));
            }
            catch (PushSealException)
            {
                logger.LogError("{Setting} is not a base64url X25519 key, it is ignored", name);
            }
        }
        _keys = keys;
        if (keys.Count == 0)
            logger.LogError("Gateway:PrivateKey is not set: every push is answered 503");
        else
            logger.LogInformation("Push gateway opens sealed tokens with key ids {KeyIds}",
                string.Join(",", keys.Select(k => k.KeyId)));
        if (_options.Apps.Count == 0)
            logger.LogWarning("Gateway:Apps is empty: every push is rejected");
    }

    public bool HasKeys => _keys.Count > 0;

    public async Task<GatewayOutcome> SendAsync(GatewayRequest request, CancellationToken ct)
    {
        PushSealedToken token;
        try
        {
            token = PushSeal.Open(request.Sealed, _keys);
        }
        catch (PushSealException)
        {
            return new GatewayOutcome(GatewayResults.Rejected, "unknown");
        }

        var platform = token.Platform;
        if (!_options.AllowsApp(platform, token.App, token.Environment) || !KindFits(request.Kind, platform))
            return new GatewayOutcome(GatewayResults.Rejected, platform);

        var result = platform switch
        {
            "fcm" => await SendFcmAsync(token, request, ct),
            "apns" or "apns-voip" => await SendApnsAsync(token, request, ct),
            "webpush" => await SendWebPushAsync(token, request, ct),
            _ => (PushSendResult?)null,
        };
        return new GatewayOutcome(Map(result), platform);
    }

    /// <summary>
    /// call_ring only to a VoIP or FCM registration, call_cancelled only to
    /// FCM (iOS must report every VoIP push to CallKit as a NEW call, so a
    /// cancel there would ring), every alert kind never to a VoIP token.
    /// </summary>
    internal static bool KindFits(string kind, string platform) => kind switch
    {
        GatewayKinds.CallRing => platform is "apns-voip" or "fcm",
        GatewayKinds.CallCancelled => platform == "fcm",
        _ => platform is "fcm" or "apns" or "webpush",
    };

    /// <summary>
    /// null = refused by a check before sending (rejected). A provider that
    /// is not configured here, and every provider failure that is not a dead
    /// token, is "retry": the API server must never clear a token because of
    /// the gateway's own state.
    /// </summary>
    private static string Map(PushSendResult? result) => result switch
    {
        null => GatewayResults.Rejected,
        PushSendResult.Sent => GatewayResults.Sent,
        PushSendResult.TokenInvalid => GatewayResults.Dead,
        _ => GatewayResults.Retry,
    };

    private Task<PushSendResult?> SendFcmAsync(PushSealedToken token, GatewayRequest r, CancellationToken ct)
    {
        if (token.Token.Length > 4096) return Task.FromResult<PushSendResult?>(null);
        var payload = GatewayKinds.IsRing(r.Kind)
            ? GatewayPayloads.FcmRing(token.Token, r)
            : GatewayPayloads.FcmAlert(token.Token, r);
        return Nullable(_fcm.SendPreparedAsync(payload, ct));
    }

    private Task<PushSendResult?> SendApnsAsync(PushSealedToken token, GatewayRequest r, CancellationToken ct)
    {
        var hex = token.Token.Trim().ToLowerInvariant();
        // The token becomes the URL path: refuse anything but hex here, so a
        // sealed value can never steer the request elsewhere.
        if (!ApnsToken().IsMatch(hex)) return Task.FromResult<PushSendResult?>(null);
        var sandbox = token.Environment == "sandbox";
        if (token.Platform == "apns-voip")
            return Nullable(_apns.SendPreparedAsync(hex, GatewayPayloads.ApnsVoip(r),
                new ApnsDelivery("voip", token.App + ".voip", CollapseId: null, DateTimeOffset.UnixEpoch, sandbox), ct));
        DateTimeOffset? expiration = r.Ttl is { } ttl
            ? _clock.GetUtcNow().AddSeconds(Math.Min(ttl, GatewayPayloads.MaxApnsTtlSeconds))
            : null;
        return Nullable(_apns.SendPreparedAsync(hex, GatewayPayloads.ApnsAlert(r),
            new ApnsDelivery("alert", token.App, r.Collapse, expiration, sandbox), ct));
    }

    private async Task<PushSendResult?> SendWebPushAsync(PushSealedToken token, GatewayRequest r,
        CancellationToken ct)
    {
        var subscription = WebPushSubscription.TryParse(token.Token);
        if (subscription is null) return null;
        var host = new Uri(subscription.Endpoint).IdnHost;
        if (!_options.AllowsWebPushHost(host)) return null;
        try
        {
            var addresses = await _resolver.ResolveAsync(host, ct);
            if (addresses.Length == 0 || addresses.Any(PublicAddressPolicy.IsNonPublic)) return null;
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
        {
            // DNS trouble is transient; never let it clear a subscription.
            return PushSendResult.Failed;
        }
        var ttl = Math.Min(r.Ttl ?? GatewayPayloads.MaxWebPushTtlSeconds, GatewayPayloads.MaxWebPushTtlSeconds);
        return await _webPush.SendPreparedAsync(subscription.ToJson(), GatewayPayloads.WebPush(r), r.Collapse!, ttl,
            ct);
    }

    private static async Task<PushSendResult?> Nullable(Task<PushSendResult> task) => await task;

    [GeneratedRegex("^[0-9a-f]{64,200}$")]
    private static partial Regex ApnsToken();
}
