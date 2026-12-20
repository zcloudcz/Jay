// ---------------------------------------------------------------------------
// GatewayEndpointTests.cs - POST /v1/push against fake providers
// ---------------------------------------------------------------------------
// Contract: arch-private-push.md section 5. Covers every kind on every
// platform it may reach (AC-H3: no type or conversationId in clear, the
// per-device collapse value in every collapse field), the app tuple
// allowlist and kind/platform agreement (AC-H12), the Web Push host
// allowlist and private address refusal, the dead-token mapping, the API
// key, unopenable tokens and malformed bodies.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using CallType.Push;
using FluentAssertions;

namespace CallType.PushGateway.Tests;

public class GatewayEndpointTests
{
    private const string Uuid = "c0110000-0000-4000-8000-000000000003";

    private static async Task<(HttpStatusCode Status, string? Result)> PostAsync(GatewayTestHost host, object body)
    {
        using var response = await host.Client.PostAsJsonAsync("/v1/push", body);
        var text = await response.Content.ReadAsStringAsync();
        string? result = null;
        if (response.StatusCode == HttpStatusCode.OK)
            result = JsonDocument.Parse(text).RootElement.GetProperty("result").GetString();
        return (response.StatusCode, result);
    }

    private static object Alert(string sealedToken, string kind, string collapse, string d, string? locale = "en",
        int? ttl = null) =>
        new { @sealed = sealedToken, kind, locale, collapse, d, ttl, callId = (string?)null };

    private static object Ring(string sealedToken, string kind, string d, string callId = Uuid) =>
        new { @sealed = sealedToken, kind, locale = "cs", d, callId };

    /// <summary>The AC-H3 core: nothing that names a conversation or a message type leaves in clear.</summary>
    private static void AssertNoClearRouting(string text)
    {
        text.Should().NotContain("conversationId");
        text.Should().NotContain("\"type\"");
    }

    [Theory]
    [InlineData("message", "messages", "New message")]
    [InlineData("group_message", "messages", "New message in a group")]
    [InlineData("incoming_call", "calls", "Incoming call")]
    [InlineData("channel_post", "channels", "New post in a channel")]
    public async Task Fcm_alert_carries_only_d_v2_and_the_collapse_value(string kind, string channel, string body)
    {
        using var host = new GatewayTestHost();
        var token = GatewayTestHost.NewFcmToken();
        var collapse = GatewayTestHost.NewCollapse();
        var d = GatewayTestHost.NewD();

        var (status, result) = await PostAsync(host, Alert(host.Seal("fcm", token), kind, collapse, d, ttl: 600));

        status.Should().Be(HttpStatusCode.OK);
        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        request.Uri.ToString().Should().Be("https://fcm.googleapis.com/v1/projects/test-project/messages:send");
        AssertNoClearRouting(request.BodyText);
        var message = JsonNode.Parse(request.BodyText)!["message"]!;
        message["token"]!.GetValue<string>().Should().Be(token);
        message["notification"]!["body"]!.GetValue<string>().Should().Be(body);
        message["android"]!["collapse_key"]!.GetValue<string>().Should().Be(collapse);
        message["android"]!["notification"]!["tag"]!.GetValue<string>().Should().Be(collapse);
        message["android"]!["notification"]!["channel_id"]!.GetValue<string>().Should().Be(channel);
        message["android"]!["ttl"]!.GetValue<string>().Should().Be("600s");
        // A chat message must start the app (background sync), so Play
        // services may not show it on the app's behalf; others unchanged.
        var proxy = message["android"]!["notification"]!["proxy"]?.GetValue<string>();
        proxy.Should().Be(kind is "message" or "group_message" ? "DENY" : null);
        message["data"]!.ToJsonString().Should().Be($"{{\"v\":\"2\",\"d\":\"{d}\"}}");
    }

    [Theory]
    [InlineData("message")]
    [InlineData("group_message")]
    [InlineData("incoming_call")]
    [InlineData("channel_post")]
    public async Task Apns_alert_uses_the_sealed_app_as_topic_and_collapse_as_thread(string kind)
    {
        using var host = new GatewayTestHost();
        var token = GatewayTestHost.NewApnsToken();
        var collapse = GatewayTestHost.NewCollapse();
        var d = GatewayTestHost.NewD();

        var (_, result) = await PostAsync(host, Alert(host.Seal("apns", token), kind, collapse, d, locale: "cs-CZ"));

        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        request.Uri.ToString().Should().Be($"https://api.push.apple.com/3/device/{token}");
        request.Header("apns-topic").Should().Be(GatewayTestHost.BundleId);
        request.Header("apns-push-type").Should().Be("alert");
        request.Header("apns-collapse-id").Should().Be(collapse);
        request.Header("apns-expiration").Should().BeNull("no ttl was given");
        AssertNoClearRouting(request.BodyText);
        var payload = JsonNode.Parse(request.BodyText)!;
        payload["aps"]!["thread-id"]!.GetValue<string>().Should().Be(collapse);
        payload["aps"]!["alert"]!["body"]!.GetValue<string>().Should().Be(PushTexts.Body(kind, "cs"));
        payload["v"]!.GetValue<string>().Should().Be("2");
        payload["d"]!.GetValue<string>().Should().Be(d);
    }

    [Theory]
    [InlineData("message", true)]
    [InlineData("group_message", true)]
    [InlineData("incoming_call", false)]
    [InlineData("channel_post", false)]
    public async Task Apns_bg_flag_adds_content_available_to_chat_alerts_only(string kind, bool expected)
    {
        // Spec 2026-12-19-background-sync: one constant flag, same rule as the direct path.
        using var host = new GatewayTestHost();
        var body = new
        {
            @sealed = host.Seal("apns", GatewayTestHost.NewApnsToken()), kind, locale = "en",
            collapse = GatewayTestHost.NewCollapse(), d = GatewayTestHost.NewD(), bg = true,
        };

        var (_, result) = await PostAsync(host, body);

        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        request.Header("apns-push-type").Should().Be("alert");
        AssertNoClearRouting(request.BodyText);
        var aps = JsonNode.Parse(request.BodyText)!["aps"]!.AsObject();
        aps.ContainsKey("content-available").Should().Be(expected);
        if (expected) aps["content-available"]!.GetValue<int>().Should().Be(1);
    }

    [Fact]
    public async Task Bg_flag_is_ignored_for_fcm_and_must_be_a_boolean()
    {
        using var host = new GatewayTestHost();
        var fcm = new
        {
            @sealed = host.Seal("fcm", GatewayTestHost.NewFcmToken()), kind = "message", locale = "en",
            collapse = GatewayTestHost.NewCollapse(), d = GatewayTestHost.NewD(), bg = true,
        };
        (await PostAsync(host, fcm)).Item2.Should().Be("sent");
        host.Provider.Requests.Should().ContainSingle().Subject.BodyText.Should().NotContain("content");

        var bad = new
        {
            @sealed = host.Seal("apns", GatewayTestHost.NewApnsToken()), kind = "message", locale = "en",
            collapse = GatewayTestHost.NewCollapse(), d = GatewayTestHost.NewD(), bg = "yes",
        };
        (await PostAsync(host, bad)).Item1.Should().Be(HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task Apns_sandbox_token_goes_to_the_sandbox_host_when_its_tuple_is_allowed()
    {
        using var host = new GatewayTestHost(s => s["Gateway:Apps:4"] = $"apns/{GatewayTestHost.BundleId}/sandbox");
        var token = GatewayTestHost.NewApnsToken();

        var (_, result) = await PostAsync(host, Alert(host.Seal("apns", token, env: "sandbox"), "message",
            GatewayTestHost.NewCollapse(), GatewayTestHost.NewD(), ttl: 3600));

        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        request.Uri.Host.Should().Be("api.sandbox.push.apple.com");
        long.Parse(request.Header("apns-expiration")!).Should()
            .BeCloseTo(DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds(), 60);
    }

    [Theory]
    [InlineData("message", "New message")]
    [InlineData("group_message", "New message in a group")]
    [InlineData("incoming_call", "Incoming call")]
    [InlineData("channel_post", "New post in a channel")]
    public async Task Web_push_body_is_encrypted_v2_with_the_collapse_as_topic(string kind, string text)
    {
        using var host = new GatewayTestHost();
        using var browser = new FakeBrowser("https://fcm.googleapis.com/fcm/send/abc:" + Guid.NewGuid());
        var collapse = GatewayTestHost.NewCollapse();
        var d = GatewayTestHost.NewD();

        var (_, result) = await PostAsync(host, Alert(host.Seal("webpush", browser.SubscriptionJson,
            app: GatewayTestHost.WebOrigin), kind, collapse, d, ttl: 999_999));

        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        request.Uri.ToString().Should().Be(browser.Endpoint);
        request.Header("topic").Should().Be(collapse);
        request.Header("ttl").Should().Be("86400", "Web Push TTL is capped at one day");
        var plaintext = browser.Decrypt(request.Body);
        AssertNoClearRouting(plaintext);
        var payload = JsonNode.Parse(plaintext)!;
        payload["body"]!.GetValue<string>().Should().Be(text);
        payload["v"]!.GetValue<string>().Should().Be("2");
        payload["d"]!.GetValue<string>().Should().Be(d);
        payload["tag"]!.GetValue<string>().Should().Be(collapse);
    }

    [Theory]
    [InlineData("call_ring", "ring")]
    [InlineData("call_cancelled", "cancel")]
    public async Task Fcm_ring_and_cancel_are_data_only_with_the_clear_call_id(string kind, string k)
    {
        using var host = new GatewayTestHost();
        var d = GatewayTestHost.NewD();

        var (_, result) = await PostAsync(host, Ring(host.Seal("fcm", GatewayTestHost.NewFcmToken()), kind, d));

        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        AssertNoClearRouting(request.BodyText);
        var message = JsonNode.Parse(request.BodyText)!["message"]!;
        message["notification"].Should().BeNull("a ring is data-only");
        message["android"]!.ToJsonString().Should().Be("{\"priority\":\"high\",\"ttl\":\"45s\"}");
        message["data"]!.ToJsonString().Should().Be($"{{\"v\":\"2\",\"k\":\"{k}\",\"callId\":\"{Uuid}\",\"d\":\"{d}\"}}");
    }

    [Fact]
    public async Task Voip_ring_goes_to_the_voip_topic_now_or_never()
    {
        using var host = new GatewayTestHost();
        var token = GatewayTestHost.NewApnsToken();
        var d = GatewayTestHost.NewD();

        var (_, result) = await PostAsync(host, Ring(host.Seal("apns-voip", token), "call_ring", d));

        result.Should().Be("sent");
        var request = host.Provider.Requests.Should().ContainSingle().Subject;
        request.Uri.ToString().Should().Be($"https://api.push.apple.com/3/device/{token}");
        request.Header("apns-topic").Should().Be(GatewayTestHost.BundleId + ".voip");
        request.Header("apns-push-type").Should().Be("voip");
        request.Header("apns-expiration").Should().Be("0");
        request.Header("apns-collapse-id").Should().BeNull();
        request.BodyText.Should().Be($"{{\"aps\":{{}},\"v\":\"2\",\"k\":\"ring\",\"callId\":\"{Uuid}\",\"d\":\"{d}\"}}");
    }

    public static TheoryData<string, string> KindPlatformMismatches => new()
    {
        { "call_ring", "apns" },
        { "call_ring", "webpush" },
        { "call_cancelled", "apns-voip" },
        { "call_cancelled", "apns" },
        { "call_cancelled", "webpush" },
        { "message", "apns-voip" },
        { "group_message", "apns-voip" },
        { "incoming_call", "apns-voip" },
        { "channel_post", "apns-voip" },
    };

    [Theory]
    [MemberData(nameof(KindPlatformMismatches))]
    public async Task Kind_that_does_not_fit_the_platform_is_rejected_and_nothing_is_sent(string kind,
        string platform)
    {
        using var host = new GatewayTestHost();
        using var browser = new FakeBrowser("https://fcm.googleapis.com/fcm/send/x");
        var (token, app) = platform switch
        {
            "webpush" => (browser.SubscriptionJson, GatewayTestHost.WebOrigin),
            "fcm" => (GatewayTestHost.NewFcmToken(), GatewayTestHost.BundleId),
            _ => (GatewayTestHost.NewApnsToken(), GatewayTestHost.BundleId),
        };
        var sealedToken = host.Seal(platform, token, app);
        object body = GatewayKinds.IsRing(kind)
            ? Ring(sealedToken, kind, GatewayTestHost.NewD())
            : Alert(sealedToken, kind, GatewayTestHost.NewCollapse(), GatewayTestHost.NewD());

        var (status, result) = await PostAsync(host, body);

        status.Should().Be(HttpStatusCode.OK);
        result.Should().Be("rejected");
        host.Provider.Requests.Should().BeEmpty();
    }

    [Theory]
    [InlineData("apns", "com.example.other", "prod")]
    [InlineData("apns", GatewayTestHost.BundleId, "sandbox")]
    [InlineData("fcm", "com.example.other", "prod")]
    [InlineData("apns-voip", "com.example.other", "prod")]
    [InlineData("webpush", "evil.example", "prod")]
    public async Task Token_for_an_app_tuple_that_is_not_allowlisted_is_rejected(string platform, string app,
        string env)
    {
        using var host = new GatewayTestHost();
        using var browser = new FakeBrowser("https://fcm.googleapis.com/fcm/send/x");
        var token = platform switch
        {
            "webpush" => browser.SubscriptionJson,
            "fcm" => GatewayTestHost.NewFcmToken(),
            _ => GatewayTestHost.NewApnsToken(),
        };
        var kind = platform == "apns-voip" ? "call_ring" : "message";
        var sealedToken = host.Seal(platform, token, app, env);
        object body = kind == "call_ring"
            ? Ring(sealedToken, kind, GatewayTestHost.NewD())
            : Alert(sealedToken, kind, GatewayTestHost.NewCollapse(), GatewayTestHost.NewD());

        var (_, result) = await PostAsync(host, body);

        result.Should().Be("rejected");
        host.Provider.Requests.Should().BeEmpty();
    }

    [Theory]
    [InlineData("https://push.evil.example/send/1", null)]
    [InlineData("https://fcm.googleapis.com.evil.example/send/1", null)]
    [InlineData("https://notfcm.googleapis.com/send/1", null)]
    [InlineData("https://updates.push.services.mozilla.com/wpush/v2/1", "10.0.0.5")]
    [InlineData("https://updates.push.services.mozilla.com/wpush/v2/1", "127.0.0.1")]
    [InlineData("https://updates.push.services.mozilla.com/wpush/v2/1", "169.254.169.254")]
    [InlineData("https://updates.push.services.mozilla.com/wpush/v2/1", "fd00::1")]
    [InlineData("https://updates.push.services.mozilla.com/wpush/v2/1", "::ffff:192.168.1.1")]
    public async Task Web_push_endpoint_outside_the_host_list_or_on_a_private_address_is_rejected(string endpoint,
        string? resolvesTo)
    {
        using var host = new GatewayTestHost();
        using var browser = new FakeBrowser(endpoint);
        if (resolvesTo is not null)
            host.Resolver.Answers[new Uri(endpoint).Host] = [IPAddress.Parse("142.250.74.10"), IPAddress.Parse(resolvesTo)];

        var (_, result) = await PostAsync(host, Alert(host.Seal("webpush", browser.SubscriptionJson,
            app: GatewayTestHost.WebOrigin), "message", GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        result.Should().Be("rejected");
        host.Provider.Requests.Should().BeEmpty();
    }

    [Fact]
    public async Task Web_push_subscription_that_is_not_https_or_not_parseable_is_rejected()
    {
        using var host = new GatewayTestHost();
        using var browser = new FakeBrowser("http://fcm.googleapis.com/fcm/send/x");
        foreach (var token in new[] { browser.SubscriptionJson, "{\"endpoint\":\"https://fcm.googleapis.com/x\"}" })
        {
            var (_, result) = await PostAsync(host, Alert(host.Seal("webpush", token, app: GatewayTestHost.WebOrigin),
                "message", GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));
            result.Should().Be("rejected");
        }
        host.Provider.Requests.Should().BeEmpty();
    }

    [Fact]
    public async Task Apns_token_that_is_not_hex_is_rejected_before_it_can_reach_the_url()
    {
        using var host = new GatewayTestHost();

        var (_, result) = await PostAsync(host, Alert(host.Seal("apns", "../../3/device/" + new string('a', 64)),
            "message", GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        result.Should().Be("rejected");
        host.Provider.Requests.Should().BeEmpty();
    }

    public static TheoryData<string, int, string, string> ProviderAnswers => new()
    {
        { "fcm", 404, "{\"error\":{\"details\":[{\"errorCode\":\"UNREGISTERED\"}]}}", "dead" },
        { "fcm", 404, "{\"error\":{\"status\":\"NOT_FOUND\"}}", "retry" },
        { "fcm", 500, "", "retry" },
        { "fcm", 503, "", "retry" },
        { "apns", 410, "{\"reason\":\"Unregistered\"}", "dead" },
        { "apns", 400, "{\"reason\":\"BadDeviceToken\"}", "dead" },
        { "apns", 400, "{\"reason\":\"Unregistered\"}", "dead" },
        { "apns", 400, "{\"reason\":\"BadTopic\"}", "retry" },
        { "apns", 500, "{\"reason\":\"InternalServerError\"}", "retry" },
        { "apns-voip", 410, "{\"reason\":\"Unregistered\"}", "dead" },
        { "webpush", 404, "", "dead" },
        { "webpush", 410, "", "dead" },
        { "webpush", 500, "", "retry" },
        { "webpush", 429, "", "retry" },
    };

    [Theory]
    [MemberData(nameof(ProviderAnswers))]
    public async Task Provider_answer_is_mapped_to_dead_or_retry(string platform, int status, string body,
        string expected)
    {
        using var host = new GatewayTestHost();
        using var browser = new FakeBrowser("https://web.push.apple.com/QGx" + Guid.NewGuid());
        host.Provider.Respond = _ => new HttpResponseMessage((HttpStatusCode)status)
        {
            Content = new StringContent(body, Encoding.UTF8, "application/json"),
        };
        var (token, app) = platform switch
        {
            "webpush" => (browser.SubscriptionJson, GatewayTestHost.WebOrigin),
            "fcm" => (GatewayTestHost.NewFcmToken(), GatewayTestHost.BundleId),
            _ => (GatewayTestHost.NewApnsToken(), GatewayTestHost.BundleId),
        };
        var sealedToken = host.Seal(platform, token, app);
        object request = platform == "apns-voip"
            ? Ring(sealedToken, "call_ring", GatewayTestHost.NewD())
            : Alert(sealedToken, "message", GatewayTestHost.NewCollapse(), GatewayTestHost.NewD());

        var (_, result) = await PostAsync(host, request);

        result.Should().Be(expected);
        host.Provider.Requests.Should().ContainSingle();
    }

    [Fact]
    public async Task Provider_timeout_or_network_error_is_retry()
    {
        using var host = new GatewayTestHost();
        host.Provider.Respond = _ => throw new HttpRequestException("connection reset");

        var (_, result) = await PostAsync(host, Alert(host.Seal("fcm", GatewayTestHost.NewFcmToken()), "message",
            GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        result.Should().Be("retry");
    }

    [Fact]
    public async Task Provider_not_configured_at_the_gateway_is_retry_never_dead()
    {
        using var host = new GatewayTestHost(s => s["Push:Apns:PrivateKeyP8"] = "");

        var (_, result) = await PostAsync(host, Alert(host.Seal("apns", GatewayTestHost.NewApnsToken()), "message",
            GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        result.Should().Be("retry");
        host.Provider.Requests.Should().BeEmpty();
    }

    [Fact]
    public async Task Token_sealed_to_another_key_or_garbage_is_rejected()
    {
        using var host = new GatewayTestHost();
        var other = PushSealKeyPair.Generate();
        var foreign = PushSeal.Seal(other.PublicKey,
            new PushSealedToken("fcm", GatewayTestHost.NewFcmToken(), "prod", GatewayTestHost.BundleId));
        var tampered = host.Seal("fcm", GatewayTestHost.NewFcmToken()).ToCharArray();
        tampered[200] = tampered[200] == 'A' ? 'B' : 'A';

        foreach (var sealedToken in new[] { foreign, new string(tampered), "AAAA", "not base64 !" })
        {
            var (status, result) = await PostAsync(host, Alert(sealedToken, "message", GatewayTestHost.NewCollapse(),
                GatewayTestHost.NewD()));
            status.Should().Be(HttpStatusCode.OK);
            result.Should().Be("rejected");
        }
        host.Provider.Requests.Should().BeEmpty();
    }

    [Fact]
    public async Task Previous_key_still_opens_tokens_sealed_before_a_rotation()
    {
        var previous = System.Security.Cryptography.RandomNumberGenerator.GetBytes(32);
        using var host = new GatewayTestHost(s =>
            s["Gateway:PreviousPrivateKey"] = System.Buffers.Text.Base64Url.EncodeToString(previous));
        var oldToken = PushSeal.Seal(PushSealKeyPair.FromPrivateKey(previous).PublicKey,
            new PushSealedToken("fcm", GatewayTestHost.NewFcmToken(), "prod", GatewayTestHost.BundleId));

        var (_, result) = await PostAsync(host, Alert(oldToken, "message", GatewayTestHost.NewCollapse(),
            GatewayTestHost.NewD()));

        result.Should().Be("sent");
    }

    [Theory]
    [InlineData(null)]
    [InlineData("Bearer wrong-key-that-is-long-enough-to-be-plausible")]
    [InlineData("Basic Zm9vOmJhcg==")]
    public async Task Missing_or_wrong_api_key_is_401(string? authorization)
    {
        using var host = new GatewayTestHost();
        using var client = host.Factory.CreateClient();
        if (authorization is not null) client.DefaultRequestHeaders.TryAddWithoutValidation("Authorization", authorization);

        using var response = await client.PostAsJsonAsync("/v1/push", Alert(host.Seal("fcm", "t"), "message",
            GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        response.StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        host.Provider.Requests.Should().BeEmpty();
    }

    [Fact]
    public async Task Short_configured_api_key_disables_the_endpoint()
    {
        using var host = new GatewayTestHost(s => s["Gateway:ApiKey"] = "too-short");
        host.Client.DefaultRequestHeaders.Authorization = new("Bearer", "too-short");

        using var response = await host.Client.PostAsJsonAsync("/v1/push", Alert(host.Seal("fcm", "t"), "message",
            GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        response.StatusCode.Should().Be(HttpStatusCode.Unauthorized);
    }

    public static TheoryData<string> BadBodies => new()
    {
        "not json",
        "[]",
        "{\"kind\":\"message\",\"collapse\":\"00000000000000000000000000000000\",\"d\":\"AA\"}",
        "{\"sealed\":\"AA\",\"kind\":\"spam\",\"collapse\":\"00000000000000000000000000000000\",\"d\":\"AA\"}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"d\":\"AA\"}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"collapse\":\"0000\",\"d\":\"AA\"}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"collapse\":\"00000000000000000000000000000000\"}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"collapse\":\"00000000000000000000000000000000\",\"d\":\"A A\"}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"collapse\":\"00000000000000000000000000000000\",\"d\":\"AA\",\"callId\":\"" + Uuid + "\"}",
        "{\"sealed\":\"AA\",\"kind\":\"call_ring\",\"d\":\"AA\"}",
        "{\"sealed\":\"AA\",\"kind\":\"call_ring\",\"d\":\"AA\",\"callId\":\"conversation-91aa\"}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"collapse\":\"00000000000000000000000000000000\",\"d\":\"AA\",\"ttl\":-1}",
        "{\"sealed\":\"AA\",\"kind\":\"message\",\"collapse\":\"00000000000000000000000000000000\",\"d\":\"AA\",\"locale\":\"<script>\"}",
    };

    [Theory]
    [MemberData(nameof(BadBodies))]
    public async Task Body_that_breaks_the_contract_is_400(string body)
    {
        using var host = new GatewayTestHost();

        using var response = await host.Client.PostAsync("/v1/push",
            new StringContent(body, Encoding.UTF8, "application/json"));

        response.StatusCode.Should().Be(HttpStatusCode.BadRequest);
        (await response.Content.ReadAsStringAsync()).Should().Be("{\"error\":\"invalid_request\"}");
    }

    [Fact]
    public async Task Oversized_body_is_400()
    {
        using var host = new GatewayTestHost();
        var body = "{\"sealed\":\"" + new string('A', 20_000) + "\"}";

        using var response = await host.Client.PostAsync("/v1/push",
            new StringContent(body, Encoding.UTF8, "application/json"));

        ((int)response.StatusCode).Should().BeOneOf(400, 413);
    }

    [Fact]
    public async Task Calls_above_the_rate_limit_get_429()
    {
        using var host = new GatewayTestHost(s => s["Gateway:RateLimitPerMinute"] = "2");
        var body = Alert(host.Seal("fcm", GatewayTestHost.NewFcmToken()), "message", GatewayTestHost.NewCollapse(),
            GatewayTestHost.NewD());

        var statuses = new List<HttpStatusCode>();
        for (var i = 0; i < 3; i++)
        {
            using var response = await host.Client.PostAsJsonAsync("/v1/push", body);
            statuses.Add(response.StatusCode);
        }

        statuses.Should().Equal(HttpStatusCode.OK, HttpStatusCode.OK, HttpStatusCode.TooManyRequests);
    }

    [Fact]
    public async Task Without_a_private_key_the_gateway_answers_503()
    {
        using var host = new GatewayTestHost(s => s["Gateway:PrivateKey"] = "");

        using var response = await host.Client.PostAsJsonAsync("/v1/push", Alert("AAAA", "message",
            GatewayTestHost.NewCollapse(), GatewayTestHost.NewD()));

        response.StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
    }

    [Fact]
    public async Task Health_answers_without_auth()
    {
        using var host = new GatewayTestHost();
        using var client = host.Factory.CreateClient();

        (await client.GetStringAsync("/health")).Should().Be("ok");
    }
}
