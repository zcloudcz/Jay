// ---------------------------------------------------------------------------
// GatewayTestHost.cs - The gateway in-process with fake providers
// ---------------------------------------------------------------------------
// Only the network is fake: request building, sealing, checks, headers,
// RFC 8291 encryption and response mapping all run for real. Keys (gateway
// X25519, APNs .p8, VAPID, API key) are generated per test, never checked in.
// Every logger is captured at Trace level for the redaction tests.
// ---------------------------------------------------------------------------

using System.Buffers.Text;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using CallType.Push;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace CallType.PushGateway.Tests;

public sealed record ProviderRequest(Uri Uri, Dictionary<string, string> Headers, byte[] Body)
{
    public string BodyText => Encoding.UTF8.GetString(Body);

    public string? Header(string name) => Headers.TryGetValue(name.ToLowerInvariant(), out var v) ? v : null;
}

/// <summary>Stands in for FCM, APNs and every Web Push service; records what the gateway sent.</summary>
public sealed class FakeProvider
{
    public ConcurrentQueue<ProviderRequest> Requests { get; } = new();

    public Func<ProviderRequest, HttpResponseMessage> Respond { get; set; } = _ => new(HttpStatusCode.OK);

    public HttpMessageHandler CreateHandler() => new Handler(this);

    private sealed class Handler(FakeProvider owner) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var headers = new Dictionary<string, string>();
            foreach (var h in request.Headers) headers[h.Key.ToLowerInvariant()] = string.Join(",", h.Value);
            if (request.Content is not null)
                foreach (var h in request.Content.Headers) headers[h.Key.ToLowerInvariant()] = string.Join(",", h.Value);
            var body = request.Content is null ? [] : await request.Content.ReadAsByteArrayAsync(ct);
            var recorded = new ProviderRequest(request.RequestUri!, headers, body);
            owner.Requests.Enqueue(recorded);
            return owner.Respond(recorded);
        }
    }
}

public sealed class FakeFcmTokens : IFcmAccessTokenSource
{
    public bool IsConfigured => true;
    public string? ProjectId => "test-project";
    public Task<string> GetAccessTokenAsync(CancellationToken ct = default) => Task.FromResult("test-access-token");
}

/// <summary>DNS answers chosen by the test; unknown hosts get a public address.</summary>
public sealed class FakeResolver : IHostAddressResolver
{
    public ConcurrentDictionary<string, IPAddress[]> Answers { get; } = new();

    public Task<IPAddress[]> ResolveAsync(string host, CancellationToken ct) =>
        Task.FromResult(Answers.TryGetValue(host, out var a) ? a : [IPAddress.Parse("142.250.74.10")]);
}

public sealed record CapturedLog(string Category, LogLevel Level, string Message, Exception? Exception)
{
    public string AllText => $"{Category} {Message} {Exception}";
}

public sealed class CapturingLoggerProvider : ILoggerProvider
{
    public ConcurrentQueue<CapturedLog> Entries { get; } = new();

    public ILogger CreateLogger(string categoryName) => new Logger(this, categoryName);

    public void Dispose() { }

    private sealed class Logger(CapturingLoggerProvider owner, string category) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull
        {
            // Scopes are part of what a log sink may write (e.g. the request
            // path scope of ASP.NET Core), so they are captured too.
            owner.Entries.Enqueue(new CapturedLog(category, LogLevel.Trace, "scope: " + state, null));
            return null;
        }

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception,
            Func<TState, Exception?, string> formatter)
        {
            // Structured values too: a sink may write them separately.
            var values = state is IEnumerable<KeyValuePair<string, object?>> kv
                ? string.Join(" ", kv.Select(p => $"{p.Key}={p.Value}"))
                : "";
            owner.Entries.Enqueue(new CapturedLog(category, logLevel, formatter(state, exception) + " " + values,
                exception));
        }
    }
}

public sealed class GatewayTestHost : IDisposable
{
    public const string BundleId = "cz.zcloud.jay";
    public const string WebOrigin = "app.jaychat.app";

    private readonly byte[] _privateKey = RandomNumberGenerator.GetBytes(32);
    private readonly ECDsa _apnsKey = ECDsa.Create(ECCurve.NamedCurves.nistP256);

    public GatewayTestHost(Action<Dictionary<string, string?>>? configure = null)
    {
        Key = PushSealKeyPair.FromPrivateKey(_privateKey);
        ApiKey = Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));
        using var vapid = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var vp = vapid.ExportParameters(true);
        Settings = new Dictionary<string, string?>
        {
            ["Gateway:ApiKey"] = ApiKey,
            ["Gateway:PrivateKey"] = Base64Url.EncodeToString(_privateKey),
            ["Gateway:Apps:0"] = $"apns/{BundleId}/prod",
            ["Gateway:Apps:1"] = $"apns-voip/{BundleId}/prod",
            ["Gateway:Apps:2"] = $"fcm/{BundleId}/prod",
            ["Gateway:Apps:3"] = $"webpush/{WebOrigin}/prod",
            ["Gateway:WebPushHosts:0"] = "fcm.googleapis.com",
            ["Gateway:WebPushHosts:1"] = "push.services.mozilla.com",
            ["Gateway:WebPushHosts:2"] = "notify.windows.com",
            ["Gateway:WebPushHosts:3"] = "push.apple.com",
            ["Push:Apns:KeyId"] = "ABC123DEFG",
            ["Push:Apns:PrivateKeyP8"] = _apnsKey.ExportPkcs8PrivateKeyPem(),
            ["Push:WebPush:PublicKey"] = Base64Url.EncodeToString([0x04, .. vp.Q.X!, .. vp.Q.Y!]),
            ["Push:WebPush:PrivateKey"] = Base64Url.EncodeToString(vp.D!),
            // Everything on, also the HttpClient categories the gateway turns
            // off in code: the redaction must hold even then.
            ["Logging:LogLevel:Default"] = "Trace",
            ["Logging:LogLevel:System.Net.Http"] = "Trace",
            ["Logging:LogLevel:Microsoft"] = "Trace",
        };
        configure?.Invoke(Settings);

        Factory = new WebApplicationFactory<Program>().WithWebHostBuilder(b =>
        {
            b.UseEnvironment("Production");
            b.ConfigureAppConfiguration((_, c) => c.AddInMemoryCollection(Settings));
            b.ConfigureLogging(l =>
            {
                l.SetMinimumLevel(LogLevel.Trace);
                l.AddProvider(Logs);
            });
            b.ConfigureTestServices(s =>
            {
                foreach (var name in new[] { FcmSender.HttpClientName, ApnsSender.HttpClientName,
                             WebPushSender.HttpClientName })
                    s.AddHttpClient(name).ConfigurePrimaryHttpMessageHandler(() => Provider.CreateHandler());
                s.AddSingleton<IFcmAccessTokenSource>(new FakeFcmTokens());
                s.AddSingleton<IHostAddressResolver>(Resolver);
            });
        });
        Client = Factory.CreateClient();
        Client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", ApiKey);
    }

    public PushSealKeyPair Key { get; }
    public string ApiKey { get; }
    public Dictionary<string, string?> Settings { get; }
    public FakeProvider Provider { get; } = new();
    public FakeResolver Resolver { get; } = new();
    public CapturingLoggerProvider Logs { get; } = new();
    public WebApplicationFactory<Program> Factory { get; }
    public HttpClient Client { get; }

    public string Seal(string platform, string token, string app = BundleId, string env = "prod") =>
        PushSeal.Seal(Key.PublicKey, new PushSealedToken(platform, token, env, app));

    public static string NewApnsToken() => Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));

    public static string NewFcmToken() => "fcm-" + Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(40));

    public static string NewCollapse() => Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16));

    public static string NewD() => Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(80));

    public void Dispose()
    {
        Client.Dispose();
        Factory.Dispose();
        _apnsKey.Dispose();
    }
}

/// <summary>A browser's side of Web Push: subscription JSON and RFC 8291 decryption.</summary>
public sealed class FakeBrowser : IDisposable
{
    private readonly ECDiffieHellman _key = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
    private readonly byte[] _auth = RandomNumberGenerator.GetBytes(16);

    public FakeBrowser(string endpoint)
    {
        Endpoint = endpoint;
        var p = _key.ExportParameters(false);
        var p256dh = Base64Url.EncodeToString([0x04, .. p.Q.X!, .. p.Q.Y!]);
        SubscriptionJson = "{\"endpoint\":\"" + endpoint + "\",\"expirationTime\":null,\"keys\":{\"p256dh\":\"" +
                           p256dh + "\",\"auth\":\"" + Base64Url.EncodeToString(_auth) + "\"}}";
    }

    public string Endpoint { get; }
    public string SubscriptionJson { get; }

    /// <summary>Receiver side of RFC 8291, independent of the sender code.</summary>
    public string Decrypt(byte[] body)
    {
        var salt = body[..16];
        var idLen = body[20];
        var asPublic = body[21..(21 + idLen)];
        var cipher = body[(21 + idLen)..^16];
        var tag = body[^16..];
        var uaParams = _key.ExportParameters(false);
        byte[] uaPublic = [0x04, .. uaParams.Q.X!, .. uaParams.Q.Y!];
        using var asKey = ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint { X = asPublic[1..33], Y = asPublic[33..65] },
        });
        var secret = _key.DeriveRawSecretAgreement(asKey.PublicKey);
        var prkKey = HMACSHA256.HashData(_auth, secret);
        byte[] keyInfo = [.. "WebPush: info\0"u8, .. uaPublic, .. asPublic, 0x01];
        byte[] cekInfo = [.. "Content-Encoding: aes128gcm\0"u8, 0x01];
        byte[] nonceInfo = [.. "Content-Encoding: nonce\0"u8, 0x01];
        var ikm = HMACSHA256.HashData(prkKey, keyInfo);
        var prk = HMACSHA256.HashData(salt, ikm);
        var cek = HMACSHA256.HashData(prk, cekInfo)[..16];
        var nonce = HMACSHA256.HashData(prk, nonceInfo)[..12];
        var plain = new byte[cipher.Length];
        using (var aes = new AesGcm(cek, 16)) aes.Decrypt(nonce, cipher, tag, plain);
        var end = plain.Length - 1;
        while (plain[end] == 0) end--;
        return Encoding.UTF8.GetString(plain[..end]);
    }

    public void Dispose() => _key.Dispose();
}
