// ---------------------------------------------------------------------------
// Program.cs - Push gateway entry point
// ---------------------------------------------------------------------------
// The party that talks to Apple and Google, separated from the party that
// knows identities (the API server). It opens sealed provider tokens, checks
// them against allowlists and sends generic v2 payloads. Contract:
// docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md section 5.
//
// Logging rule (AC-H8): kind, platform, result and latency only. Never the
// body of /v1/push, a token, the sealed blob, the collapse value, d, the
// call id or a provider URL (the APNs path and the Web Push endpoint ARE
// tokens). Hence: no model binding (it logs exception text), HttpClient
// logging removed, System.Net.Http categories off, HttpClient activities off
// in the csproj, and the senders log exception TYPES only.
// ---------------------------------------------------------------------------

using System.Diagnostics;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Threading.RateLimiting;
using CallType.Push;
using CallType.PushGateway;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.Extensions.Options;

// Same switch as the RuntimeHostConfigurationOption in the csproj, set in
// code too so a host that loads this entry point without the gateway's
// runtimeconfig.json (tests, a custom host) gets it as well.
AppContext.SetSwitch("System.Net.Http.EnableActivityPropagation", false);

var builder = WebApplication.CreateBuilder(args);

builder.WebHost.ConfigureKestrel(k =>
{
    k.Limits.MaxRequestBodySize = GatewayRequest.MaxBodyBytes;
    k.AddServerHeader = false;
});

// Belt and braces next to RemoveAllLoggers below: even a handler added
// later cannot write request URLs through these categories.
builder.Logging.AddFilter("System.Net.Http", LogLevel.None);
builder.Services.ConfigureHttpClientDefaults(b => b.RemoveAllLoggers());

// Options through the DI-resolved IConfiguration, like the API server, so
// tests can add settings after these top-level statements ran.
builder.Services.AddOptions<GatewayOptions>()
    .Configure<IConfiguration>((o, c) => c.GetSection(GatewayOptions.SectionName).Bind(o));
builder.Services.AddOptions<ApnsOptions>()
    .Configure<IConfiguration>((o, c) => c.GetSection(ApnsOptions.SectionName).Bind(o));
builder.Services.AddOptions<WebPushOptions>()
    .Configure<IConfiguration>((o, c) => c.GetSection(WebPushOptions.SectionName).Bind(o));
builder.Services.AddSingleton(TimeProvider.System);

builder.Services.AddHttpClient();
builder.Services.AddHttpClient(FcmSender.HttpClientName, c => c.Timeout = TimeSpan.FromSeconds(10));
// APNs is HTTP/2 only, and Apple wants long-lived connections (same as the API).
builder.Services.AddHttpClient(ApnsSender.HttpClientName, c =>
    {
        c.DefaultRequestVersion = HttpVersion.Version20;
        c.DefaultVersionPolicy = HttpVersionPolicy.RequestVersionExact;
        c.Timeout = TimeSpan.FromSeconds(10);
    })
    .SetHandlerLifetime(TimeSpan.FromMinutes(30));
// Web Push endpoints come from sealed tokens: connect only to public
// addresses (checked on the address really connected to) and never follow
// a redirect, which would bypass the host allowlist.
builder.Services.AddHttpClient(WebPushSender.HttpClientName, c => c.Timeout = TimeSpan.FromSeconds(10))
    .ConfigurePrimaryHttpMessageHandler(() => new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        UseProxy = false,
        ConnectCallback = PublicAddressPolicy.ConnectPublicOnlyAsync,
    });

builder.Services.AddSingleton<FcmTokenProvider>();
builder.Services.AddSingleton<IFcmAccessTokenSource>(sp => sp.GetRequiredService<FcmTokenProvider>());
builder.Services.AddSingleton<FcmSender>();
builder.Services.AddSingleton<ApnsSender>();
builder.Services.AddSingleton<WebPushSender>();
builder.Services.AddSingleton<IHostAddressResolver, DnsHostAddressResolver>();
builder.Services.AddSingleton<PushGatewayService>();
builder.Services.AddSingleton<GatewayAuth>();

// Rate limit per API key. Callers without the key get their own, much
// smaller bucket, so a flood of bad requests cannot starve the API server.
builder.Services.AddRateLimiter(o =>
{
    o.RejectionStatusCode = StatusCodes.Status429TooManyRequests;
    o.AddPolicy("push", ctx =>
    {
        var auth = ctx.RequestServices.GetRequiredService<GatewayAuth>();
        var limit = ctx.RequestServices.GetRequiredService<IOptions<GatewayOptions>>().Value.RateLimitPerMinute;
        var known = auth.IsAuthorized(ctx.Request);
        return RateLimitPartition.GetFixedWindowLimiter(known ? "api-key" : "unknown",
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = known ? Math.Max(1, limit) : 60,
                Window = TimeSpan.FromMinutes(1),
                QueueLimit = 0,
            });
    });
});

var app = builder.Build();

// Resolve once at startup so configuration problems are logged right away.
app.Services.GetRequiredService<PushGatewayService>();
app.Services.GetRequiredService<GatewayAuth>();

app.UseRateLimiter();

app.MapGet("/health", () => Results.Text("ok"));

app.MapPost("/v1/push", async (HttpContext ctx, PushGatewayService gateway, GatewayAuth auth,
        ILogger<PushGatewayService> logger) =>
    {
        if (!auth.IsAuthorized(ctx.Request)) return Results.Json(new { error = "unauthorized" }, statusCode: 401);
        if (!gateway.HasKeys) return Results.Json(new { error = "not_configured" }, statusCode: 503);

        var body = await GatewayHttp.ReadBodyAsync(ctx);
        var request = body is null ? null : GatewayRequest.TryParse(body);
        if (request is null) return Results.Json(new { error = "invalid_request" }, statusCode: 400);

        var started = Stopwatch.GetTimestamp();
        GatewayOutcome outcome;
        try
        {
            outcome = await gateway.SendAsync(request, ctx.RequestAborted);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !ctx.RequestAborted.IsCancellationRequested)
        {
            // Type only: an exception message may contain a provider URL.
            logger.LogError("Push failed with exception {ExceptionType}", ex.GetType().Name);
            outcome = new GatewayOutcome(GatewayResults.Retry, "unknown");
        }
        logger.LogInformation("Push {Kind} {Platform} {Result} in {LatencyMs} ms", request.Kind, outcome.Platform,
            outcome.Result, (long)Stopwatch.GetElapsedTime(started).TotalMilliseconds);
        return Results.Json(new { result = outcome.Result });
    })
    .RequireRateLimiting("push");

app.Run();

/// <summary>Bearer check against Gateway:ApiKey in constant time.</summary>
public sealed class GatewayAuth
{
    private readonly byte[]? _keyHash;

    public GatewayAuth(IOptions<GatewayOptions> options, ILogger<GatewayAuth> logger)
    {
        var key = options.Value.ApiKey;
        if (string.IsNullOrEmpty(key) || key.Length < GatewayOptions.MinApiKeyLength)
        {
            logger.LogError("Gateway:ApiKey is missing or shorter than {Min} characters: every push is answered 401",
                GatewayOptions.MinApiKeyLength);
            return;
        }
        _keyHash = SHA256.HashData(Encoding.UTF8.GetBytes(key));
    }

    public bool IsAuthorized(HttpRequest request)
    {
        if (_keyHash is null) return false;
        var header = request.Headers.Authorization.ToString();
        if (!header.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase)) return false;
        // Hashing first makes the comparison constant time also across
        // different lengths of the presented value.
        var presented = SHA256.HashData(Encoding.UTF8.GetBytes(header["Bearer ".Length..].Trim()));
        return CryptographicOperations.FixedTimeEquals(presented, _keyHash);
    }
}

internal static class GatewayHttp
{
    /// <summary>The raw body, or null when it is too large or cannot be read.</summary>
    public static async Task<byte[]?> ReadBodyAsync(HttpContext ctx)
    {
        if (ctx.Request.ContentLength > GatewayRequest.MaxBodyBytes) return null;
        try
        {
            using var buffer = new MemoryStream();
            var chunk = new byte[4096];
            int read;
            while ((read = await ctx.Request.Body.ReadAsync(chunk, ctx.RequestAborted)) > 0)
            {
                if (buffer.Length + read > GatewayRequest.MaxBodyBytes) return null;
                buffer.Write(chunk, 0, read);
            }
            return buffer.ToArray();
        }
        catch (BadHttpRequestException)
        {
            // Kestrel's body size limit; its message carries no body content,
            // and it is not logged here anyway.
            return null;
        }
    }
}

/// <summary>Entry point marker for WebApplicationFactory in the tests.</summary>
public partial class Program;
