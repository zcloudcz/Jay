// ---------------------------------------------------------------------------
// GatewayPayloads.cs - What leaves the gateway (private push v2 payloads)
// ---------------------------------------------------------------------------
// Pure builders, golden-tested like PushPayloads. The difference to the v1
// payloads of the API's direct senders: no "type" and no "conversationId"
// in clear. The device decrypts d (AES-GCM under its push key) to learn
// them, and every collapse field carries the per-device collapse value
// instead of the conversation id (spec section 5, AC-H3). The generic text
// still depends on the kind, exactly as today.
// ---------------------------------------------------------------------------

using System.Text.Json.Nodes;
using CallType.Push;

namespace CallType.PushGateway;

public static class GatewayPayloads
{
    /// <summary>Data version the app recognises as "decrypt d" (v1 = legacy clear keys).</summary>
    public const string Version = "2";

    /// <summary>A ring later than the caller's ring timeout would ring for a call that no longer exists.</summary>
    public const int RingTtlSeconds = 60;

    /// <summary>FCM's own maximum (28 days).</summary>
    public const int MaxFcmTtlSeconds = 2_419_200;

    /// <summary>APNs keeps a notification for a limited time anyway; same cap as FCM.</summary>
    public const int MaxApnsTtlSeconds = 2_419_200;

    /// <summary>Today's Web Push TTL: after a day a "new message" is stale, the app syncs on start.</summary>
    public const int MaxWebPushTtlSeconds = 86_400;

    public static JsonObject FcmAlert(string token, GatewayRequest r)
    {
        var android = new JsonObject
        {
            ["priority"] = "high",
            ["collapse_key"] = r.Collapse,
        };
        if (r.Ttl is { } ttl)
            android["ttl"] = $"{Math.Min(ttl, MaxFcmTtlSeconds)}s";
        // Same block as the direct path, proxy DENY for a chat message
        // included: without it Play services may show the notification
        // without starting the app, and the background sync never runs.
        android["notification"] = PushPayloads.AndroidNotification(
            r.Collapse,
            r.Kind,
            chatMessage: r.Kind is GatewayKinds.Message or GatewayKinds.GroupMessage);
        return new JsonObject
        {
            ["message"] = new JsonObject
            {
                ["token"] = token,
                ["notification"] = new JsonObject
                {
                    ["title"] = PushTexts.Title,
                    ["body"] = PushTexts.Body(r.Kind, r.Locale),
                },
                ["android"] = android,
                ["data"] = new JsonObject { ["v"] = Version, ["d"] = r.D },
            },
        };
    }

    /// <summary>
    /// Data-only high-priority ring or cancel (Android): no notification block,
    /// so the app's background handler starts the call UI from the clear
    /// callId even when it cannot read its push key.
    /// </summary>
    public static JsonObject FcmRing(string token, GatewayRequest r) => new()
    {
        ["message"] = new JsonObject
        {
            ["token"] = token,
            ["android"] = new JsonObject
            {
                ["priority"] = "high",
                ["ttl"] = $"{RingTtlSeconds}s",
            },
            ["data"] = RingData(r),
        },
    };

    public static JsonObject ApnsAlert(GatewayRequest r)
    {
        var aps = new JsonObject
        {
            ["alert"] = new JsonObject
            {
                ["title"] = PushTexts.Title,
                ["body"] = PushTexts.Body(r.Kind, r.Locale),
            },
            ["sound"] = "default",
            ["thread-id"] = r.Collapse,
            ["mutable-content"] = 1,
        };
        // Same rule as the direct path (PushPayloads.Apns): only a chat
        // message to an app that syncs in the background.
        if (r.Bg && r.Kind is GatewayKinds.Message or GatewayKinds.GroupMessage)
            aps["content-available"] = 1;
        return new JsonObject
        {
            ["aps"] = aps,
            ["v"] = Version,
            ["d"] = r.D,
        };
    }

    /// <summary>PushKit body: empty aps, the app reports to CallKit from the clear callId.</summary>
    public static JsonObject ApnsVoip(GatewayRequest r)
    {
        var body = new JsonObject { ["aps"] = new JsonObject() };
        foreach (var (key, value) in RingData(r))
            body[key] = value?.DeepClone();
        return body;
    }

    /// <summary>Web Push plaintext (RFC 8291 encrypted by the sender). tag = collapse for the service worker.</summary>
    public static JsonObject WebPush(GatewayRequest r) => new()
    {
        ["title"] = PushTexts.Title,
        ["body"] = PushTexts.Body(r.Kind, r.Locale),
        ["v"] = Version,
        ["d"] = r.D,
        ["tag"] = r.Collapse,
    };

    /// <summary>Ring keys in contract order: v, k, callId, d.</summary>
    private static JsonObject RingData(GatewayRequest r) => new()
    {
        ["v"] = Version,
        ["k"] = r.Kind == GatewayKinds.CallCancelled ? "cancel" : "ring",
        ["callId"] = r.CallId,
        ["d"] = r.D,
    };
}
