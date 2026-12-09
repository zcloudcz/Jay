// ---------------------------------------------------------------------------
// GatewayRedactionTests.cs - AC-H8: no token, blob or provider URL anywhere
// ---------------------------------------------------------------------------
// Every logger is captured at Trace (including the HttpClient categories
// the gateway switches off), every Activity of every source and every
// metric tag are captured too (the "telemetry channel" a later SDK would
// export). Then pushes run through each platform, through provider
// failures, a provider exception whose message holds the URL, rejected
// tokens, malformed and unauthorized bodies. None of the secrets of the run
// may appear in any of it, nor in the response bodies.
// ---------------------------------------------------------------------------

using System.Collections.Concurrent;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Net;
using System.Net.Http.Json;
using System.Reflection;
using System.Text;
using CallType.Push;
using FluentAssertions;

namespace CallType.PushGateway.Tests;

public sealed class TelemetryCapture : IDisposable
{
    private readonly ActivityListener _activities;
    private readonly MeterListener _meters;

    public TelemetryCapture()
    {
        _activities = new ActivityListener
        {
            ShouldListenTo = _ => true,
            Sample = (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllDataAndRecorded,
            ActivityStopped = a => Entries.Enqueue(
                $"{a.Source.Name} {a.OperationName} {a.DisplayName} " +
                string.Join(" ", a.TagObjects.Select(t => $"{t.Key}={t.Value}")) + " " +
                string.Join(" ", a.Events.Select(e => e.Name))),
        };
        ActivitySource.AddActivityListener(_activities);
        _meters = new MeterListener { InstrumentPublished = (i, l) => l.EnableMeasurementEvents(i) };
        _meters.SetMeasurementEventCallback<double>(Record);
        _meters.SetMeasurementEventCallback<long>(Record);
        _meters.SetMeasurementEventCallback<int>(Record);
        _meters.Start();
    }

    public ConcurrentQueue<string> Entries { get; } = new();

    private void Record<T>(Instrument instrument, T value, ReadOnlySpan<KeyValuePair<string, object?>> tags,
        object? state)
    {
        var text = new StringBuilder(instrument.Meter.Name).Append(' ').Append(instrument.Name);
        foreach (var tag in tags) text.Append(' ').Append(tag.Key).Append('=').Append(tag.Value);
        Entries.Enqueue(text.ToString());
    }

    public void Dispose()
    {
        _activities.Dispose();
        _meters.Dispose();
    }
}

public class GatewayRedactionTests
{
    private sealed class Run
    {
        public List<string> Secrets { get; } = [];
        public List<string> Responses { get; } = [];
    }

    private static async Task PostAsync(GatewayTestHost host, Run run, HttpClient client, object body)
    {
        using var response = await client.PostAsJsonAsync("/v1/push", body);
        run.Responses.Add(await response.Content.ReadAsStringAsync());
    }

    private static object Alert(Run run, string sealedToken, string kind = "message")
    {
        var collapse = GatewayTestHost.NewCollapse();
        var d = GatewayTestHost.NewD();
        run.Secrets.AddRange([sealedToken, collapse, d]);
        return new { @sealed = sealedToken, kind, locale = "en", collapse, d, ttl = 60 };
    }

    private static object Ring(Run run, string sealedToken, string kind = "call_ring")
    {
        var d = GatewayTestHost.NewD();
        var callId = Guid.NewGuid().ToString();
        run.Secrets.AddRange([sealedToken, d, callId]);
        return new { @sealed = sealedToken, kind, d, callId };
    }

    [Fact]
    public async Task No_secret_reaches_logs_telemetry_exceptions_or_responses()
    {
        using var telemetry = new TelemetryCapture();
        using var host = new GatewayTestHost();
        var run = new Run();
        var fcmToken = GatewayTestHost.NewFcmToken();
        var apnsToken = GatewayTestHost.NewApnsToken();
        var voipToken = GatewayTestHost.NewApnsToken();
        var endpoint = "https://web.push.apple.com/QSecretEndpoint" + Guid.NewGuid().ToString("N");
        using var browser = new FakeBrowser(endpoint);
        run.Secrets.AddRange([fcmToken, apnsToken, voipToken, endpoint, new Uri(endpoint).AbsolutePath, host.ApiKey,
            "/3/device/"]);

        // 1. Successful sends on every platform and every ring kind.
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("fcm", fcmToken)));
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("apns", apnsToken), "group_message"));
        await PostAsync(host, run, host.Client,
            Alert(run, host.Seal("webpush", browser.SubscriptionJson, app: GatewayTestHost.WebOrigin)));
        await PostAsync(host, run, host.Client, Ring(run, host.Seal("apns-voip", voipToken)));
        await PostAsync(host, run, host.Client, Ring(run, host.Seal("fcm", fcmToken)));
        await PostAsync(host, run, host.Client, Ring(run, host.Seal("fcm", fcmToken), "call_cancelled"));

        // 2. Provider errors: status codes with bodies that echo the token,
        // and an exception whose message holds the full provider URL.
        host.Provider.Respond = r => new HttpResponseMessage(HttpStatusCode.BadRequest)
        {
            Content = new StringContent("{\"reason\":\"BadTopic\",\"echo\":\"" + r.Uri + " " + r.BodyText.Replace("\"", "'") + "\"}"),
        };
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("apns", apnsToken)));
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("fcm", fcmToken)));
        host.Provider.Respond = r => throw new HttpRequestException("Failed POST " + r.Uri + " body " + r.BodyText);
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("apns", apnsToken)));
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("fcm", fcmToken)));
        await PostAsync(host, run, host.Client,
            Alert(run, host.Seal("webpush", browser.SubscriptionJson, app: GatewayTestHost.WebOrigin)));
        host.Provider.Respond = _ => throw new TaskCanceledException("timeout for " + endpoint);
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("fcm", fcmToken)));

        // 3. Rejected: wrong app, mismatched kind, garbage token, private web push host.
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("fcm", fcmToken, app: "com.other")));
        await PostAsync(host, run, host.Client, Alert(run, host.Seal("apns-voip", voipToken)));
        await PostAsync(host, run, host.Client, Alert(run, "QUFB" + fcmToken.Replace("-", "A")));
        host.Resolver.Answers["web.push.apple.com"] = [IPAddress.Loopback];
        await PostAsync(host, run, host.Client,
            Alert(run, host.Seal("webpush", browser.SubscriptionJson, app: GatewayTestHost.WebOrigin)));

        // 4. Failed requests: malformed bodies that carry secrets, no auth,
        // a wrong key that is itself a secret.
        var malformed = "{\"sealed\":\"" + host.Seal("fcm", fcmToken) + "\",\"kind\":\"bogus\",\"d\":\"" + fcmToken + "\"}";
        run.Secrets.Add(malformed[12..60]);
        using (var response = await host.Client.PostAsync("/v1/push",
                   new StringContent(malformed, Encoding.UTF8, "application/json")))
            run.Responses.Add(await response.Content.ReadAsStringAsync());
        using (var response = await host.Client.PostAsync("/v1/push",
                   new StringContent("{\"sealed\":" + fcmToken, Encoding.UTF8, "application/json")))
            run.Responses.Add(await response.Content.ReadAsStringAsync());
        using (var anonymous = host.Factory.CreateClient())
        {
            var wrongKey = "Wrong" + Guid.NewGuid().ToString("N") + Guid.NewGuid().ToString("N");
            run.Secrets.Add(wrongKey);
            anonymous.DefaultRequestHeaders.Authorization = new("Bearer", wrongKey);
            await PostAsync(host, run, anonymous, Alert(run, host.Seal("fcm", fcmToken)));
        }

        host.Provider.Requests.Should().NotBeEmpty("the providers were really called");
        host.Logs.Entries.Should().Contain(e => e.Message.Contains("Push message fcm sent"),
            "the one allowed log line (kind, platform, result, latency) is written");

        var everything = host.Logs.Entries.Select(e => e.AllText)
            .Concat(telemetry.Entries)
            .Concat(run.Responses)
            .ToList();
        foreach (var secret in run.Secrets.Distinct())
        {
            var leak = everything.FirstOrDefault(text => text.Contains(secret, StringComparison.Ordinal));
            leak.Should().BeNull($"no log, telemetry or response may contain a secret (found in: {leak?[..Math.Min(leak.Length, 200)]})");
        }
        host.Logs.Entries.Where(e => e.Exception is not null).Should()
            .BeEmpty("exceptions are logged by type only, their text may hold URLs");
    }

    [Fact]
    public async Task Gateway_switches_off_http_client_activities()
    {
        using var host = new GatewayTestHost();
        (await host.Client.GetStringAsync("/health")).Should().Be("ok");

        AppContext.TryGetSwitch("System.Net.Http.EnableActivityPropagation", out var enabled).Should().BeTrue();
        enabled.Should().BeFalse("HttpClient activities carry the full provider URL as a tag");
        var csproj = File.ReadAllText(Path.Combine(RepoRoot(), "src", "server", "CallType.PushGateway",
            "CallType.PushGateway.csproj"));
        csproj.Should().Contain("<RuntimeHostConfigurationOption Include=\"System.Net.Http.EnableActivityPropagation\" Value=\"false\" />");
    }

    private static string RepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (!File.Exists(Path.Combine(dir!.FullName, "CallType.sln"))) dir = dir.Parent;
        return dir.FullName;
    }
}

public class GatewayIsolationTests
{
    /// <summary>AC-H8: the gateway process has no database or storage code at all.</summary>
    [Fact]
    public void Gateway_references_no_database_storage_or_api_assembly()
    {
        var seen = new HashSet<string>();
        var queue = new Queue<Assembly>([typeof(PushGatewayService).Assembly]);
        while (queue.Count > 0)
        {
            var assembly = queue.Dequeue();
            foreach (var reference in assembly.GetReferencedAssemblies())
            {
                if (!seen.Add(reference.Name!)) continue;
                if (reference.Name!.StartsWith("CallType", StringComparison.Ordinal))
                    queue.Enqueue(Assembly.Load(reference));
            }
        }

        seen.Should().NotContain(n => n.Contains("Npgsql") || n.Contains("EntityFramework") ||
                                      n.StartsWith("Azure") || n == "CallType.Api" || n == "CallType.Audit" ||
                                      n.Contains("SqlClient") || n.Contains("Sqlite"));
        seen.Should().Contain("CallType.Push");
    }
}

public class PublicAddressPolicyTests
{
    [Theory]
    [InlineData("10.1.2.3", true)]
    [InlineData("172.16.0.1", true)]
    [InlineData("172.31.255.255", true)]
    [InlineData("172.32.0.1", false)]
    [InlineData("192.168.0.1", true)]
    [InlineData("127.0.0.1", true)]
    [InlineData("0.0.0.0", true)]
    [InlineData("169.254.169.254", true)]
    [InlineData("100.64.0.1", true)]
    [InlineData("100.128.0.1", false)]
    [InlineData("224.0.0.1", true)]
    [InlineData("255.255.255.255", true)]
    [InlineData("142.250.74.10", false)]
    [InlineData("17.188.143.0", false)]
    [InlineData("::1", true)]
    [InlineData("::", true)]
    [InlineData("fe80::1", true)]
    [InlineData("fc00::1", true)]
    [InlineData("fd12:3456::1", true)]
    [InlineData("::ffff:10.0.0.1", true)]
    [InlineData("::ffff:142.250.74.10", false)]
    [InlineData("64:ff9b::a00:1", true)]
    [InlineData("2002:a00:1::1", true)]
    [InlineData("ff02::1", true)]
    [InlineData("2a00:1450:4001:80b::200a", false)]
    public void Non_public_addresses_are_recognised(string address, bool nonPublic) =>
        PublicAddressPolicy.IsNonPublic(IPAddress.Parse(address)).Should().Be(nonPublic);

    [Theory]
    [InlineData("fcm.googleapis.com", true)]
    [InlineData("FCM.googleapis.com.", true)]
    [InlineData("updates.push.services.mozilla.com", true)]
    [InlineData("wns2-am3p.notify.windows.com", true)]
    [InlineData("web.push.apple.com", true)]
    [InlineData("evilfcm.googleapis.com", false)]
    [InlineData("fcm.googleapis.com.evil.example", false)]
    [InlineData("push.apple.com.example", false)]
    [InlineData("localhost", false)]
    public void Host_allowlist_matches_whole_labels_only(string host, bool allowed)
    {
        var options = new GatewayOptions
        {
            WebPushHosts = ["fcm.googleapis.com", "push.services.mozilla.com", ".notify.windows.com", "push.apple.com"],
        };

        options.AllowsWebPushHost(host).Should().Be(allowed);
    }

    [Theory]
    [InlineData("apns", "cz.zcloud.jay", "prod", true)]
    [InlineData("apns", "cz.zcloud.jay", "sandbox", false)]
    [InlineData("apns-voip", "cz.zcloud.jay", "prod", false)]
    [InlineData("fcm", "CZ.zcloud.jay", "prod", false)]
    public void App_tuple_must_match_exactly(string platform, string app, string env, bool allowed)
    {
        var options = new GatewayOptions { Apps = ["apns/cz.zcloud.jay/prod", " fcm/cz.zcloud.jay/prod "] };

        options.AllowsApp(platform, app, env).Should().Be(allowed);
    }

    [Theory]
    [InlineData("call_ring", "apns-voip", true)]
    [InlineData("call_ring", "fcm", true)]
    [InlineData("call_ring", "apns", false)]
    [InlineData("call_ring", "webpush", false)]
    [InlineData("call_cancelled", "fcm", true)]
    [InlineData("call_cancelled", "apns-voip", false)]
    [InlineData("message", "apns-voip", false)]
    [InlineData("message", "webpush", true)]
    [InlineData("channel_post", "apns", true)]
    public void Kind_and_platform_agreement(string kind, string platform, bool fits) =>
        PushGatewayService.KindFits(kind, platform).Should().Be(fits);
}
