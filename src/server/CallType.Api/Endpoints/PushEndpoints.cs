// ---------------------------------------------------------------------------
// PushEndpoints.cs - Public push configuration for clients
// ---------------------------------------------------------------------------
// GET /push/webpush-key: the browser needs the VAPID public key BEFORE it can
// subscribe (PushManager.subscribe applicationServerKey). Anonymous because
// the key is public by definition and the web app may fetch it before login.
// 404 tells the client Web Push is not configured on this server.
//
// GET /push/gateway-key (arch-private-push.md 4.1): which private push
// gateway key is active. Only an announcement: the app seals only to keys
// PINNED in its build, so a key served here that is not pinned is ignored.
// 404 = no gateway, the client registers the legacy way.
// ---------------------------------------------------------------------------

using CallType.Api.Services;

namespace CallType.Api.Endpoints;

public static class PushEndpoints
{
    public static WebApplication MapPushEndpoints(this WebApplication app)
    {
        app.MapGet("/push/webpush-key", (WebPushSender webPush) => webPush.PublicKey is { } key
                ? Results.Ok(new WebPushKeyResponse(key))
                : Results.NotFound(new { error = "webpush_not_configured" }))
            .AllowAnonymous()
            .RequireRateLimiting("api");
        app.MapGet("/push/gateway-key", (GatewayPushSender gateway) => gateway is { KeyId: { } keyId, PublicKey: { } key }
                ? Results.Ok(new PushGatewayKeyResponse(keyId, key, PushSeal.Platforms))
                : Results.NotFound(new { error = "gateway_not_configured" }))
            .AllowAnonymous()
            .RequireRateLimiting("api");
        return app;
    }
}

public record WebPushKeyResponse(string PublicKey);

public record PushGatewayKeyResponse(string KeyId, string PublicKey, string[] Platforms);
