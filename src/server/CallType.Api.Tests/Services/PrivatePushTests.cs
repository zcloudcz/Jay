// ---------------------------------------------------------------------------
// PrivatePushTests.cs - Sealed registration and dispatch through the gateway
// ---------------------------------------------------------------------------
// arch-private-push.md sections 4.1 to 4.3 against the real API and
// PostgreSQL. The gateway is a fake handler behind the "pushgateway" named
// HttpClient; the direct providers (APNs, FCM) are fake too, so every test
// sees exactly which party a push or ring went to. The gateway key pair is
// the one of the shared vectors, so a test can open what the server stored
// with the gateway's PRIVATE key (AC-H1) the way the real gateway would.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Services;

public class PrivatePushTests : IntegrationTestBase
{
    // Gateway key pair of calltype_protocol test/vectors/push_seal_v1.json.
    private const string GatewayPrivate = "szgNePGo-MMl8UALHt0z5S178U7cL3Tze6O7iuV325U";
    private const string GatewayPublic = "RQACm-1oOG23Bdrs4j8aeVcTBPd7mD9pRDf582lujkU";
    private const string GatewayKeyId = "b4c5f7d4caff6d0e";
    private const string GatewayHost = "gw.push.test";
    private const string GatewayApiKey = "test-gateway-bearer-at-least-32-characters";
    private const string CallId = "5b6c7d8e-1f2a-4b3c-9d4e-0a1b2c3d4e5f";

    private static readonly byte[] GatewayPublicBytes = PushSeal.DecodeBase64Url(GatewayPublic)!;
    private static readonly PushSealKeyPair GatewayKeys = PushSealKeyPair.FromPrivateKey(GatewayPrivate);

    private readonly FakePushService _push = new();

    /// <summary>What the fake gateway answers; the direct providers always 200.</summary>
    private Func<RecordedRequest, string> _gatewayResult = _ => "sent";

    public PrivatePushTests()
    {
        _push.Respond = r => r.Request.RequestUri!.Host == GatewayHost
            ? new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("{\"result\":\"" + _gatewayResult(r) + "\"}", Encoding.UTF8,
                    "application/json"),
            }
            : new HttpResponseMessage(HttpStatusCode.OK);
    }

    /// <summary>
    /// The API with APNs and FCM (fake) and, when <paramref name="gateway"/>,
    /// the private push gateway (fake). Factories share the test database, so
    /// switching between them is "the operator changed the settings and
    /// restarted" (section 4.3).
    /// </summary>
    private WebApplicationFactory<Program> PushFactory(bool gateway)
    {
        var (pem, key) = PushKeys.NewApnsKey();
        key.Dispose();
        var settings = new Dictionary<string, string?>
        {
            ["Push:Apns:KeyId"] = "ABC123DEFG",
            ["Push:Apns:PrivateKeyP8"] = pem,
        };
        if (gateway)
        {
            settings["Push:Gateway:Url"] = $"https://{GatewayHost}/";
            settings["Push:Gateway:ApiKey"] = GatewayApiKey;
            settings["Push:Gateway:PublicKey"] = GatewayPublic;
        }
        var factory = Factory.WithWebHostBuilder(b =>
        {
            b.ConfigureAppConfiguration((_, c) => c.AddInMemoryCollection(settings));
            b.ConfigureServices(sv =>
            {
                sv.AddSingleton<IFcmAccessTokenSource>(new FakeFcmTokens());
                foreach (var name in new[] { FcmSender.HttpClientName, ApnsSender.HttpClientName,
                             WebPushSender.HttpClientName, GatewayPushSender.HttpClientName })
                    sv.AddHttpClient(name).ConfigurePrimaryHttpMessageHandler(() => _push.CreateHandler());
            });
        });
        // No real 2 s wait in tests for the one ring retry.
        factory.Services.GetRequiredService<GatewayPushSender>().RingRetryDelay = TimeSpan.Zero;
        return factory;
    }

    private static async Task<(Guid Id, HttpClient Http)> DeviceAsync(WebApplicationFactory<Program> factory)
    {
        var anonymous = factory.CreateClient();
        var reg = await anonymous.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([1, 2, 3]),
            signedPreKey = Convert.ToBase64String([4, 5, 6]),
        });
        reg.StatusCode.Should().Be(HttpStatusCode.Created);
        var body = await reg.Content.ReadFromJsonAsync<JsonElement>();
        var id = body.GetProperty("deviceId").GetGuid();
        var tokenResponse = await anonymous.PostAsJsonAsync("/auth/token",
            new { deviceId = id, deviceSecret = body.GetProperty("deviceSecret").GetString() });
        var token = (await tokenResponse.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;
        anonymous.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return (id, anonymous);
    }

    private static string Seal(string platform, string token, string? publicKey = null) =>
        PushSeal.Seal(publicKey is null ? GatewayPublicBytes : PushSeal.DecodeBase64Url(publicKey)!,
            new PushSealedToken(platform, token, "prod", "cz.zcloud.jay"));

    private static byte[] NewPushKey(byte fill) => Enumerable.Repeat(fill, 32).ToArray();

    private static string B64Url(byte[] bytes) => System.Buffers.Text.Base64Url.EncodeToString(bytes);

    private static Task<HttpResponseMessage> RegisterSealedAsync(HttpClient http, Guid id, string cls,
        string sealedToken, byte[] pushKey, bool? ringCalls = null, string keyId = GatewayKeyId,
        string? locale = null) =>
        http.PutAsJsonAsync($"/devices/{id}/push-token", new
        {
            platform = "gateway",
            @class = cls,
            token = sealedToken,
            keyId,
            pushKey = Convert.ToBase64String(pushKey),
            locale,
            ringCalls,
        });

    private static Task<HttpResponseMessage> RegisterSealedVoipAsync(HttpClient http, Guid id, string sealedToken,
        byte[] pushKey, string keyId = GatewayKeyId) =>
        http.PutAsJsonAsync($"/devices/{id}/voip-token",
            new { platform = "gateway", token = sealedToken, keyId, pushKey = B64Url(pushKey) });

    private static async Task Ok(Task<HttpResponseMessage> response) =>
        (await response).StatusCode.Should().Be(HttpStatusCode.NoContent);

    private async Task<Device> RowAsync(Guid id)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return await db.Devices.AsNoTracking().SingleAsync(d => d.DeviceId == id);
    }

    private static async Task<string?> ErrorCodeAsync(HttpResponseMessage response)
    {
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        return body.TryGetProperty("error", out var e) ? e.GetString() : null;
    }

    private List<RecordedRequest> GatewayCalls =>
        _push.Requests.Where(r => r.Request.RequestUri!.Host == GatewayHost).ToList();

    private List<RecordedRequest> DirectCalls =>
        _push.Requests.Where(r => r.Request.RequestUri!.Host != GatewayHost).ToList();

    private static PushNotificationService Service(WebApplicationFactory<Program> f) =>
        f.Services.GetRequiredService<PushNotificationService>();

    /// <summary>
    /// "Each channel is EITHER legacy OR sealed": no row may hold both forms
    /// of one channel, and PushKey exists exactly while a channel is sealed.
    /// </summary>
    private static void AssertOneKindPerChannel(Device d)
    {
        var alertSealed = d.PushPlatform == "gateway";
        (d.PushProviderClass is not null).Should().Be(alertSealed);
        (d.PushGatewayKeyId is not null).Should().Be(alertSealed);
        (d.VoipPushSealed is not null && d.VoipPushToken is not null).Should().BeFalse();
        (d.VoipGatewayKeyId is not null).Should().Be(d.VoipPushSealed is not null);
        (d.PushKey is not null).Should().Be(alertSealed || d.VoipPushSealed is not null);
    }

    // -----------------------------------------------------------------------
    // GET /push/gateway-key
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Gateway_key_is_404_without_a_gateway_and_announced_with_one()
    {
        using var anonymous = Factory.CreateClient();
        var off = await anonymous.GetAsync("/push/gateway-key");
        off.StatusCode.Should().Be(HttpStatusCode.NotFound);
        (await ErrorCodeAsync(off)).Should().Be("gateway_not_configured");

        await using var factory = PushFactory(gateway: true);
        var on = await factory.CreateClient().GetFromJsonAsync<JsonElement>("/push/gateway-key");
        on.GetProperty("keyId").GetString().Should().Be(GatewayKeyId);
        on.GetProperty("publicKey").GetString().Should().Be(GatewayPublic);
        on.GetProperty("platforms").EnumerateArray().Select(p => p.GetString())
            .Should().Equal("fcm", "apns", "apns-voip", "webpush");
    }

    // -----------------------------------------------------------------------
    // Registration (4.1)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Sealed_registration_errors_have_codes_and_store_nothing()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        var good = Seal("fcm", "fcm-raw-token");
        var otherKey = B64Url(PushSealKeyPair.Generate().PublicKey);

        var cases = new (Task<HttpResponseMessage> Call, string Code)[]
        {
            (RegisterSealedAsync(http, id, "gcm", good, NewPushKey(1)), "invalid_class"),
            (RegisterSealedAsync(http, id, "fcm", good, NewPushKey(1), keyId: "0011223344556677"), "unknown_gateway_key"),
            (RegisterSealedAsync(http, id, "fcm", "not base64url!", NewPushKey(1)), "invalid_token"),
            (RegisterSealedAsync(http, id, "fcm", new string('A', 4097), NewPushKey(1)), "invalid_token"),
            (RegisterSealedAsync(http, id, "fcm", B64Url(new byte[40]), NewPushKey(1)), "invalid_token"),
            // Sealed to another gateway key than the one named: the gateway
            // could never open it.
            (RegisterSealedAsync(http, id, "fcm", Seal("fcm", "t", otherKey), NewPushKey(1)), "invalid_token"),
            (RegisterSealedAsync(http, id, "fcm", good, new byte[16]), "invalid_push_key"),
            (RegisterSealedAsync(http, id, "fcm", good, NewPushKey(1), locale: "not-a-locale-at-all-x"), "invalid_locale"),
            (RegisterSealedVoipAsync(http, id, good, NewPushKey(1), keyId: "0011223344556677"), "unknown_gateway_key"),
            (RegisterSealedVoipAsync(http, id, Seal("webpush", "{}"), NewPushKey(1)), "invalid_token"),
            (RegisterSealedVoipAsync(http, id, Seal("apns-voip", new string('e', 64)), new byte[31]), "invalid_push_key"),
        };
        foreach (var (call, code) in cases)
        {
            var response = await call;
            response.StatusCode.Should().Be(HttpStatusCode.BadRequest, code);
            (await ErrorCodeAsync(response)).Should().Be(code);
        }

        var row = await RowAsync(id);
        row.PushToken.Should().BeNull();
        row.VoipPushSealed.Should().BeNull();
        row.PushKey.Should().BeNull();
    }

    [Fact]
    public async Task Sealed_registration_without_a_gateway_is_unknown_gateway_key()
    {
        var (id, _, _) = await RegisterAndAuthenticateAsync();

        var alert = await RegisterSealedAsync(Client, id, "fcm", Seal("fcm", "t"), NewPushKey(1));
        var voip = await RegisterSealedVoipAsync(Client, id, Seal("apns-voip", new string('e', 64)), NewPushKey(1));

        (await ErrorCodeAsync(alert)).Should().Be("unknown_gateway_key");
        (await ErrorCodeAsync(voip)).Should().Be("unknown_gateway_key");
        (await RowAsync(id)).PushToken.Should().BeNull();
    }

    [Fact]
    public async Task Alert_channel_is_replaced_atomically_in_both_directions()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        const string raw = "fcm-raw-token-AH1";
        await Ok(http.PutAsJsonAsync($"/devices/{id}/push-token",
            new { platform = "fcm", token = raw, ringCalls = true }));

        var sealedToken = Seal("fcm", raw);
        var pushKey = NewPushKey(9);
        await Ok(RegisterSealedAsync(http, id, "fcm", sealedToken, pushKey, ringCalls: true, locale: "cs"));

        var row = await RowAsync(id);
        row.PushToken.Should().Be(sealedToken);
        row.PushPlatform.Should().Be("gateway");
        row.PushProviderClass.Should().Be("fcm");
        row.PushGatewayKeyId.Should().Be(GatewayKeyId);
        row.PushKey.Should().Equal(pushKey);
        row.PushLocale.Should().Be("cs");
        row.PushRingCalls.Should().BeTrue();
        AssertOneKindPerChannel(row);
        // AC-H1: the stored value opens only with the gateway PRIVATE key, and
        // the raw token is in no column of the row.
        PushSeal.Open(row.PushToken!, [GatewayKeys]).Token.Should().Be(raw);
        typeof(Device).GetProperties().Where(p => p.PropertyType == typeof(string))
            .Select(p => (string?)p.GetValue(row)).Should().NotContain(v => v != null && v.Contains(raw));

        // Rollback of the app: a legacy body clears every sealed column.
        await Ok(http.PutAsJsonAsync($"/devices/{id}/push-token", new { platform = "apns", token = new string('a', 64) }));
        row = await RowAsync(id);
        row.PushPlatform.Should().Be("apns");
        row.PushProviderClass.Should().BeNull();
        row.PushGatewayKeyId.Should().BeNull();
        row.PushKey.Should().BeNull("neither channel is sealed any more");
        row.PushRingCalls.Should().BeFalse();
        AssertOneKindPerChannel(row);
    }

    [Fact]
    public async Task Voip_channel_is_independent_and_replaced_atomically_in_both_directions()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        var rawVoip = new string('e', 64);

        // The VoIP token may arrive before any alert registration.
        var sealedVoip = Seal("apns-voip", rawVoip);
        await Ok(RegisterSealedVoipAsync(http, id, sealedVoip, NewPushKey(1)));
        var row = await RowAsync(id);
        row.VoipPushSealed.Should().Be(sealedVoip);
        row.VoipGatewayKeyId.Should().Be(GatewayKeyId);
        row.VoipPushToken.Should().BeNull();
        row.PushToken.Should().BeNull();
        row.PushKey.Should().Equal(NewPushKey(1));
        PushSeal.Open(row.VoipPushSealed!, [GatewayKeys]).Platform.Should().Be("apns-voip");
        AssertOneKindPerChannel(row);

        // A legacy alert registration leaves the sealed VoIP channel and the
        // key it needs alone.
        await Ok(http.PutAsJsonAsync($"/devices/{id}/push-token", new { platform = "apns", token = new string('a', 64) }));
        row = await RowAsync(id);
        row.VoipPushSealed.Should().Be(sealedVoip);
        row.PushKey.Should().Equal(NewPushKey(1));
        AssertOneKindPerChannel(row);

        // PushKit rotation: a new sealed token replaces the old one, last key wins.
        var rotated = Seal("apns-voip", new string('f', 64));
        await Ok(RegisterSealedVoipAsync(http, id, rotated, NewPushKey(2)));
        (await RowAsync(id)).VoipPushSealed.Should().Be(rotated);
        (await RowAsync(id)).PushKey.Should().Equal(NewPushKey(2));

        // Legacy VoIP body (app rolled back): raw token in, sealed columns out.
        await Ok(http.PutAsJsonAsync($"/devices/{id}/voip-token", new { token = rawVoip }));
        row = await RowAsync(id);
        row.VoipPushToken.Should().Be(rawVoip);
        row.VoipPushSealed.Should().BeNull();
        row.VoipGatewayKeyId.Should().BeNull();
        row.PushKey.Should().BeNull();
        AssertOneKindPerChannel(row);

        // And sealed again: the raw VoIP token goes in the same UPDATE.
        await Ok(RegisterSealedVoipAsync(http, id, sealedVoip, NewPushKey(3)));
        row = await RowAsync(id);
        row.VoipPushToken.Should().BeNull();
        AssertOneKindPerChannel(row);
    }

    [Fact]
    public async Task Deleting_a_channel_keeps_the_key_only_for_the_other_sealed_channel()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(http, id, "apns", Seal("apns", new string('a', 64)), NewPushKey(4)));
        await Ok(RegisterSealedVoipAsync(http, id, Seal("apns-voip", new string('e', 64)), NewPushKey(4)));

        (await http.DeleteAsync($"/devices/{id}/voip-token")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        var row = await RowAsync(id);
        row.VoipPushSealed.Should().BeNull();
        row.PushKey.Should().Equal(NewPushKey(4), "the alert channel is still sealed");
        AssertOneKindPerChannel(row);

        await Ok(RegisterSealedVoipAsync(http, id, Seal("apns-voip", new string('e', 64)), NewPushKey(4)));
        (await http.DeleteAsync($"/devices/{id}/push-token")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        row = await RowAsync(id);
        row.PushToken.Should().BeNull();
        row.VoipPushSealed.Should().BeNull("logout stops ringing too, sealed or not");
        row.PushKey.Should().BeNull();
        AssertOneKindPerChannel(row);
    }

    // -----------------------------------------------------------------------
    // Alerts (4.2)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Alert_goes_to_the_gateway_without_any_identifier()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        var (sender, _) = await DeviceAsync(factory);
        const string raw = "fcm-raw-token-AH2";
        var pushKey = NewPushKey(5);
        var sealedToken = Seal("fcm", raw);
        await Ok(RegisterSealedAsync(http, id, "fcm", sealedToken, pushKey, locale: "cs-CZ"));
        var handle = (await RowAsync(id)).UserHandle;

        await Service(factory).SendPushAsync(id, PushNotification.ForMessage(null, sender));

        DirectCalls.Should().BeEmpty("a sealed device is never pushed directly");
        var call = GatewayCalls.Should().ContainSingle().Subject;
        call.Request.Method.Should().Be(HttpMethod.Post);
        call.Request.RequestUri!.AbsolutePath.Should().Be("/v1/push");
        call.Request.Headers.Authorization!.ToString().Should().Be("Bearer " + GatewayApiKey);
        // AC-H2: no device id, identity id, handle, conversation id or raw token.
        foreach (var forbidden in new[] { id.ToString(), sender.ToString(), handle, raw })
            call.BodyText.Should().NotContain(forbidden);
        var body = JsonDocument.Parse(call.BodyText).RootElement;
        body.EnumerateObject().Select(p => p.Name).Should()
            .BeEquivalentTo("sealed", "kind", "locale", "collapse", "d", "ttl");
        body.GetProperty("sealed").GetString().Should().Be(sealedToken);
        body.GetProperty("kind").GetString().Should().Be("message");
        body.GetProperty("locale").GetString().Should().Be("cs-CZ");
        body.GetProperty("ttl").GetInt32().Should().Be(GatewayPushSender.AlertTtlSeconds);
        body.GetProperty("collapse").GetString().Should().Be(PushData.Collapse(pushKey, sender.ToString()));
        PushData.Decrypt(pushKey, body.GetProperty("d").GetString()!)
            .Should().Be("{\"type\":\"message\",\"conversationId\":\"" + sender + "\",\"v\":1}");
    }

    [Fact]
    public async Task Collapse_differs_per_device_and_is_stable_per_conversation()
    {
        await using var factory = PushFactory(gateway: true);
        var (a, httpA) = await DeviceAsync(factory);
        var (b, httpB) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(httpA, a, "apns", Seal("apns", new string('a', 64)), NewPushKey(6)));
        await Ok(RegisterSealedAsync(httpB, b, "webpush", Seal("webpush", "{\"endpoint\":\"https://x\"}"), NewPushKey(7)));
        var group = Guid.NewGuid();
        var notification = PushNotification.ForMessage(group, Guid.NewGuid());

        await Service(factory).SendPushAsync(a, notification);
        await Service(factory).SendPushAsync(a, notification);
        await Service(factory).SendPushAsync(b, notification);

        var collapses = GatewayCalls
            .Select(c => JsonDocument.Parse(c.BodyText).RootElement.GetProperty("collapse").GetString()).ToList();
        collapses.Should().HaveCount(3);
        collapses[0].Should().Be(collapses[1], "one device, one conversation");
        collapses[2].Should().NotBe(collapses[0], "two devices must not be linkable");
        GatewayCalls.Should().OnlyContain(c => !c.BodyText.Contains(group.ToString()));
    }

    [Fact]
    public async Task Legacy_devices_still_use_the_direct_senders_with_the_gateway_on()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(http.PutAsJsonAsync($"/devices/{id}/push-token", new { platform = "fcm", token = "legacy-fcm", ringCalls = true }));

        await Service(factory).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));
        await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(Guid.NewGuid(), CallId));
        await Service(factory).SendCallCancelledPushAsync(id, PushNotification.ForCallCancelled(Guid.NewGuid(), CallId));

        GatewayCalls.Should().BeEmpty();
        DirectCalls.Should().HaveCount(3).And.OnlyContain(c => c.Request.RequestUri!.Host == "fcm.googleapis.com");
        // AC-H6: the legacy payload is unchanged (v1 data in clear).
        DirectCalls[0].BodyText.Should().Contain("\"v\":\"1\"");
    }

    // -----------------------------------------------------------------------
    // Ringing and cancellation (4.2 route table)
    // -----------------------------------------------------------------------

    private static JsonElement Body(RecordedRequest r) => JsonDocument.Parse(r.BodyText).RootElement;

    [Fact]
    public async Task Sealed_voip_rings_through_the_gateway_and_is_never_cancelled()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        // Mixed installation: legacy alert token, sealed VoIP.
        await Ok(http.PutAsJsonAsync($"/devices/{id}/push-token", new { platform = "apns", token = new string('a', 64) }));
        var sealedVoip = Seal("apns-voip", new string('e', 64));
        var pushKey = NewPushKey(8);
        await Ok(RegisterSealedVoipAsync(http, id, sealedVoip, pushKey));
        var conversation = Guid.NewGuid();

        (await Service(factory).CanRingAsync(id, CallId)).Should().BeTrue();
        await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(conversation, CallId));
        await Service(factory).SendCallCancelledPushAsync(id, PushNotification.ForCallCancelled(conversation, CallId));

        DirectCalls.Should().BeEmpty();
        var ring = GatewayCalls.Should().ContainSingle("a cancel never goes to a VoIP registration").Subject;
        var body = Body(ring);
        body.GetProperty("sealed").GetString().Should().Be(sealedVoip);
        body.GetProperty("kind").GetString().Should().Be("call_ring");
        body.GetProperty("callId").GetString().Should().Be(CallId);
        body.TryGetProperty("collapse", out _).Should().BeFalse();
        ring.BodyText.Should().NotContain(conversation.ToString()).And.NotContain(id.ToString());
        PushData.Decrypt(pushKey, body.GetProperty("d").GetString()!).Should()
            .Be("{\"type\":\"incoming_call\",\"conversationId\":\"" + conversation + "\",\"callId\":\"" + CallId +
                "\",\"v\":1}");
    }

    [Fact]
    public async Task Legacy_voip_with_a_sealed_alert_rings_through_apns_directly()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(http, id, "apns", Seal("apns", new string('a', 64)), NewPushKey(1)));
        await Ok(http.PutAsJsonAsync($"/devices/{id}/voip-token", new { token = new string('e', 64) }));

        (await Service(factory).CanRingAsync(id, CallId)).Should().BeTrue();
        await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(Guid.NewGuid(), CallId));
        await Service(factory).SendCallCancelledPushAsync(id, PushNotification.ForCallCancelled(Guid.NewGuid(), CallId));

        GatewayCalls.Should().BeEmpty("a sealed APNs alert token never rings");
        var ring = DirectCalls.Should().ContainSingle().Subject;
        ring.Request.RequestUri!.AbsolutePath.Should().Be($"/3/device/{new string('e', 64)}");
        ring.Header("apns-push-type").Should().Be("voip");
    }

    [Fact]
    public async Task Sealed_fcm_with_ring_calls_rings_and_is_cancelled_through_the_gateway()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        var sealedToken = Seal("fcm", "fcm-ring-token");
        await Ok(RegisterSealedAsync(http, id, "fcm", sealedToken, NewPushKey(2), ringCalls: true));
        var conversation = Guid.NewGuid();

        (await Service(factory).CanRingAsync(id, CallId)).Should().BeTrue();
        // A call id the gateway cannot carry in clear must not claim "ringing".
        (await Service(factory).CanRingAsync(id, "not-a-uuid")).Should().BeFalse();
        await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(conversation, CallId));
        await Service(factory).SendCallCancelledPushAsync(id, PushNotification.ForCallCancelled(conversation, CallId));

        DirectCalls.Should().BeEmpty();
        GatewayCalls.Select(c => Body(c).GetProperty("kind").GetString()).Should().Equal("call_ring", "call_cancelled");
        GatewayCalls.Should().OnlyContain(c => Body(c).GetProperty("sealed").GetString() == sealedToken
                                               && Body(c).GetProperty("callId").GetString() == CallId);
        PushData.Decrypt(NewPushKey(2), Body(GatewayCalls[1]).GetProperty("d").GetString()!)
            .Should().Contain("\"type\":\"call_cancelled\"");
    }

    [Fact]
    public async Task Sealed_registrations_without_a_ring_route_cannot_ring()
    {
        await using var factory = PushFactory(gateway: true);
        var (fcmNoRing, h1) = await DeviceAsync(factory);
        var (webpush, h2) = await DeviceAsync(factory);
        var (apnsOnly, h3) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(h1, fcmNoRing, "fcm", Seal("fcm", "t1"), NewPushKey(1)));
        await Ok(RegisterSealedAsync(h2, webpush, "webpush", Seal("webpush", "{}"), NewPushKey(1), ringCalls: true));
        await Ok(RegisterSealedAsync(h3, apnsOnly, "apns", Seal("apns", new string('a', 64)), NewPushKey(1), ringCalls: true));

        foreach (var id in new[] { fcmNoRing, webpush, apnsOnly })
        {
            (await Service(factory).CanRingAsync(id, CallId)).Should().BeFalse();
            await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(Guid.NewGuid(), CallId));
        }
        _push.Requests.Should().BeEmpty();
        (await RowAsync(webpush)).PushRingCalls.Should().BeFalse("only an FCM registration can ring");
    }

    [Fact]
    public async Task Ring_is_retried_once_on_a_transient_gateway_failure()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedVoipAsync(http, id, Seal("apns-voip", new string('e', 64)), NewPushKey(1)));
        _gatewayResult = _ => "retry";

        await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(Guid.NewGuid(), CallId));
        await Service(factory).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));

        GatewayCalls.Should().HaveCount(2, "one retry for the ring, none for anything else");
        (await RowAsync(id)).VoipPushSealed.Should().NotBeNull("retry never clears");
    }

    [Fact]
    public async Task Ring_through_the_hub_reaches_the_gateway_for_a_sealed_voip_device()
    {
        await using var factory = PushFactory(gateway: true);
        var (callee, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedVoipAsync(http, callee, Seal("apns-voip", new string('e', 64)), NewPushKey(1)));
        var (caller, callerHttp) = await DeviceAsync(factory);
        var token = callerHttp.DefaultRequestHeaders.Authorization!.Parameter;
        await using var hub = new HubConnectionBuilder()
            .WithUrl($"{factory.Server.BaseAddress}hub?access_token={token}",
                o => o.HttpMessageHandlerFactory = _ => factory.Server.CreateHandler())
            .Build();
        var ringing = new TaskCompletionSource<string>();
        hub.On<JsonElement>("CallSignal", s => ringing.TrySetResult(s.GetProperty("signalType").GetString()!));
        await hub.StartAsync();

        await hub.InvokeAsync("CallSignal", callee, "offer",
            "{\"v\":1,\"callId\":\"" + CallId + "\",\"payload\":\"v=0\"}");

        (await ringing.Task.WaitAsync(TimeSpan.FromSeconds(10))).Should().Be("ringing");
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (GatewayCalls.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(50);
        var call = GatewayCalls.Should().ContainSingle().Subject;
        Body(call).GetProperty("kind").GetString().Should().Be("call_ring");
        call.BodyText.Should().NotContain(caller.ToString()).And.NotContain(callee.ToString());
    }

    // -----------------------------------------------------------------------
    // Compare-and-clear (4.2)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Dead_clears_the_alert_channel_but_keeps_the_key_for_a_sealed_voip()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(http, id, "apns", Seal("apns", new string('a', 64)), NewPushKey(1)));
        var sealedVoip = Seal("apns-voip", new string('e', 64));
        await Ok(RegisterSealedVoipAsync(http, id, sealedVoip, NewPushKey(1)));
        _gatewayResult = _ => "dead";

        await Service(factory).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));

        var row = await RowAsync(id);
        row.PushToken.Should().BeNull();
        row.PushPlatform.Should().BeNull();
        row.VoipPushSealed.Should().Be(sealedVoip);
        row.PushKey.Should().Equal(NewPushKey(1));
        AssertOneKindPerChannel(row);

        // A dead VoIP token clears only the VoIP channel, and now the key.
        await Service(factory).SendRingPushAsync(id, PushNotification.ForRing(Guid.NewGuid(), CallId));
        row = await RowAsync(id);
        row.VoipPushSealed.Should().BeNull();
        row.PushKey.Should().BeNull();
        AssertOneKindPerChannel(row);
    }

    [Fact]
    public async Task Dead_answer_for_a_token_replaced_in_flight_does_not_clear_the_new_one()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(http, id, "fcm", Seal("fcm", "old-token"), NewPushKey(1)));
        var replacement = Seal("fcm", "new-token");
        _gatewayResult = _ =>
        {
            // The device re-registers while the gateway is still answering.
            using var scope = factory.Services.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.Devices.Where(d => d.DeviceId == id)
                .ExecuteUpdate(s => s.SetProperty(d => d.PushToken, replacement));
            return "dead";
        };

        await Service(factory).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));

        var row = await RowAsync(id);
        row.PushToken.Should().Be(replacement);
        row.PushPlatform.Should().Be("gateway");
        row.PushKey.Should().NotBeNull();
    }

    [Fact]
    public async Task Three_consecutive_rejected_answers_clear_the_value_two_do_not()
    {
        await using var factory = PushFactory(gateway: true);
        var (id, http) = await DeviceAsync(factory);
        await Ok(RegisterSealedAsync(http, id, "fcm", Seal("fcm", "t"), NewPushKey(1)));
        var service = Service(factory);
        var message = PushNotification.ForMessage(null, Guid.NewGuid());

        _gatewayResult = _ => "rejected";
        await service.SendPushAsync(id, message);
        await service.SendPushAsync(id, message);
        // A success in between restarts the count.
        _gatewayResult = _ => "sent";
        await service.SendPushAsync(id, message);
        _gatewayResult = _ => "rejected";
        await service.SendPushAsync(id, message);
        await service.SendPushAsync(id, message);
        (await RowAsync(id)).PushToken.Should().NotBeNull("only two rejections in a row so far");

        await service.SendPushAsync(id, message);
        var row = await RowAsync(id);
        row.PushToken.Should().BeNull();
        AssertOneKindPerChannel(row);
    }

    // -----------------------------------------------------------------------
    // Disable and rollback (4.3)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Disabling_the_gateway_keeps_sealed_rows_unused_until_the_device_registers_again()
    {
        Guid id;
        HttpClient http;
        var sealedToken = Seal("fcm", "fcm-token");
        await using (var on = PushFactory(gateway: true))
        {
            (id, http) = await DeviceAsync(on);
            await Ok(RegisterSealedAsync(http, id, "fcm", sealedToken, NewPushKey(1), ringCalls: true));
        }

        // Operator empties Push:Gateway:Url and restarts.
        await using (var off = PushFactory(gateway: false))
        {
            var client = off.CreateClient();
            client.DefaultRequestHeaders.Authorization = http.DefaultRequestHeaders.Authorization;
            (await client.GetAsync("/push/gateway-key")).StatusCode.Should().Be(HttpStatusCode.NotFound);
            (await Service(off).CanRingAsync(id, CallId)).Should().BeFalse("never a false 'ringing'");
            await Service(off).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));
            await Service(off).SendRingPushAsync(id, PushNotification.ForRing(Guid.NewGuid(), CallId));
            _push.Requests.Should().BeEmpty();
            (await RowAsync(id)).PushToken.Should().Be(sealedToken, "skipped, not cleared");

            // The client's next start got 404 on the key and registers legacy.
            await Ok(client.PutAsJsonAsync($"/devices/{id}/push-token",
                new { platform = "fcm", token = "fcm-token", ringCalls = true }));
            AssertOneKindPerChannel(await RowAsync(id));
            await Service(off).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));
            DirectCalls.Should().ContainSingle();
        }

        // Gateway on again: the next start seals again.
        await using (var again = PushFactory(gateway: true))
        {
            var client = again.CreateClient();
            client.DefaultRequestHeaders.Authorization = http.DefaultRequestHeaders.Authorization;
            await Ok(RegisterSealedAsync(client, id, "fcm", Seal("fcm", "fcm-token"), NewPushKey(2), ringCalls: true));
            var row = await RowAsync(id);
            row.PushPlatform.Should().Be("gateway");
            AssertOneKindPerChannel(row);
            (await Service(again).CanRingAsync(id, CallId)).Should().BeTrue();
            await Service(again).SendPushAsync(id, PushNotification.ForMessage(null, Guid.NewGuid()));
            GatewayCalls.Should().ContainSingle();
        }
    }

    [Fact]
    public async Task Sealed_voip_without_the_gateway_cannot_ring_and_legacy_voip_takes_over()
    {
        Guid id;
        HttpClient http;
        await using (var on = PushFactory(gateway: true))
        {
            (id, http) = await DeviceAsync(on);
            await Ok(RegisterSealedVoipAsync(http, id, Seal("apns-voip", new string('e', 64)), NewPushKey(1)));
        }

        await using var off = PushFactory(gateway: false);
        (await Service(off).CanRingAsync(id, CallId)).Should().BeFalse();

        var client = off.CreateClient();
        client.DefaultRequestHeaders.Authorization = http.DefaultRequestHeaders.Authorization;
        await Ok(client.PutAsJsonAsync($"/devices/{id}/voip-token", new { token = new string('e', 64) }));
        var row = await RowAsync(id);
        AssertOneKindPerChannel(row);
        (await Service(off).CanRingAsync(id, CallId)).Should().BeTrue();
    }
}
