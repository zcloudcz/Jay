// ---------------------------------------------------------------------------
// GatewayRequest.cs - Body of POST /v1/push, parsed by hand
// ---------------------------------------------------------------------------
// Parsed from the raw bytes instead of through minimal API model binding:
// a binding failure is logged by ASP.NET Core with the exception text, and
// the body carries the sealed token, the collapse value, d and the call id,
// none of which may ever reach a log (spec section 5). Here a bad body is a
// plain 400 with a fixed error code and nothing is logged.
// ---------------------------------------------------------------------------

using System.Text.Json;
using System.Text.RegularExpressions;

namespace CallType.PushGateway;

public static class GatewayKinds
{
    public const string Message = "message";
    public const string GroupMessage = "group_message";
    public const string IncomingCall = "incoming_call";
    public const string ChannelPost = "channel_post";
    public const string CallRing = "call_ring";
    public const string CallCancelled = "call_cancelled";

    public static readonly string[] All = [Message, GroupMessage, IncomingCall, ChannelPost, CallRing, CallCancelled];

    public static bool IsRing(string kind) => kind is CallRing or CallCancelled;
}

public sealed partial record GatewayRequest(string Sealed, string Kind, string? Locale, string? Collapse, string D,
    int? Ttl, string? CallId, bool Bg = false)
{
    /// <summary>Largest accepted body; a real one is about 5 KB (sealed Web Push token).</summary>
    public const int MaxBodyBytes = 16 * 1024;

    public const int MaxD = 1024;

    /// <summary>Never print the fields: records generate a ToString with every value.</summary>
    public override string ToString() => $"GatewayRequest {{ Kind = {Kind} }}";

    /// <summary>The request, or null when the body breaks the contract (400 invalid_request).</summary>
    public static GatewayRequest? TryParse(ReadOnlySpan<byte> body)
    {
        try
        {
            var reader = new Utf8JsonReader(body, new JsonReaderOptions { MaxDepth = 4 });
            using var doc = JsonDocument.ParseValue(ref reader);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;

            var sealedToken = String(root, "sealed");
            var kind = String(root, "kind");
            var d = String(root, "d");
            if (sealedToken is not { Length: > 0 and <= CallType.Push.PushSeal.MaxSealedLength } ||
                kind is null || !GatewayKinds.All.Contains(kind) ||
                d is not { Length: > 0 and <= MaxD } || !Base64UrlShape().IsMatch(d))
                return null;

            if (!OptionalString(root, "locale", out var locale) ||
                (locale is not null && (locale.Length > 16 || !LocaleShape().IsMatch(locale))))
                return null;

            if (!OptionalString(root, "collapse", out var collapse) ||
                (collapse is not null && !CollapseShape().IsMatch(collapse)))
                return null;
            // Alerts collapse per conversation; a ring is its own event and
            // carries no collapse value.
            if (!GatewayKinds.IsRing(kind) && collapse is null) return null;

            if (!OptionalString(root, "callId", out var callId)) return null;
            if (GatewayKinds.IsRing(kind))
            {
                // The one-time call id travels in clear so a native handler can
                // ring without the push key; only a UUID is accepted, so no
                // other identifier can ride along in this field.
                if (callId is null || !Guid.TryParseExact(callId, "D", out _)) return null;
            }
            else if (callId is not null)
            {
                return null;
            }

            int? ttl = null;
            if (root.TryGetProperty("ttl", out var ttlEl) && ttlEl.ValueKind != JsonValueKind.Null)
            {
                if (ttlEl.ValueKind != JsonValueKind.Number || !ttlEl.TryGetInt32(out var t) || t < 0) return null;
                ttl = t;
            }

            // Optional (spec 2026-12-19-background-sync): the app syncs in the
            // background, add content-available to an APNs chat alert. Only a
            // JSON boolean is accepted, so nothing else can ride in the field.
            var bg = false;
            if (root.TryGetProperty("bg", out var bgEl) && bgEl.ValueKind != JsonValueKind.Null)
            {
                if (bgEl.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return null;
                bg = bgEl.GetBoolean();
            }

            return new GatewayRequest(sealedToken, kind, locale, collapse, d, ttl, callId, bg);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static string? String(JsonElement root, string name) =>
        root.TryGetProperty(name, out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : null;

    /// <summary>False when the property exists with a non-string, non-null value.</summary>
    private static bool OptionalString(JsonElement root, string name, out string? value)
    {
        value = null;
        if (!root.TryGetProperty(name, out var e) || e.ValueKind == JsonValueKind.Null) return true;
        if (e.ValueKind != JsonValueKind.String) return false;
        value = e.GetString();
        return true;
    }

    [GeneratedRegex("^[A-Za-z0-9_-]+={0,2}$")]
    private static partial Regex Base64UrlShape();

    [GeneratedRegex("^[0-9a-f]{32}$")]
    private static partial Regex CollapseShape();

    [GeneratedRegex("^[A-Za-z]{2,8}([-_][A-Za-z0-9]{1,8})*$")]
    private static partial Regex LocaleShape();
}
