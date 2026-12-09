// ---------------------------------------------------------------------------
// SpaceTestBase.cs - helpers shared by the spaces integration tests (S04)
// ---------------------------------------------------------------------------
// Goes through IntegrationTestBase (one shared Postgres + Azurite, a fresh
// template copy per test), never its own containers. The "blobs" sent here
// are real AES-256-GCM ciphertexts of a known name, so the AC-A4 scan can
// prove the name never lands in the database in clear text.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Audit.Domain;
using CallType.Audit.Infrastructure;

namespace CallType.Api.Tests.TestFixtures;

public abstract class SpaceTestBase : IntegrationTestBase
{
    protected sealed record TestDevice(Guid Id, HttpClient Http, string Token);

    protected sealed record TestSpace(Guid SpaceId, Guid DefaultChannelId);

    protected HttpClient As(string token)
    {
        var client = Factory.CreateClient();
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return client;
    }

    protected async Task<TestDevice> DeviceAsync(bool isBot = false)
    {
        var reg = await Client.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([0x01, 0x02, 0x03]),
            signedPreKey = Convert.ToBase64String([0x04, 0x05, 0x06]),
            isBot
        });
        reg.StatusCode.Should().Be(HttpStatusCode.Created);
        var body = await reg.Content.ReadFromJsonAsync<JsonElement>();
        var id = Guid.Parse(body.GetProperty("deviceId").GetString()!);
        var tokenResponse = await Client.PostAsJsonAsync("/auth/token",
            new { deviceId = id, deviceSecret = body.GetProperty("deviceSecret").GetString() });
        var token = (await tokenResponse.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;
        return new TestDevice(id, As(token), token);
    }

    /// <summary>Links companions to a primary directly in the DB (the signed list is the clients' business).</summary>
    protected async Task LinkAsync(Guid primary, params Guid[] companions)
    {
        await WithDbAsync(db =>
        {
            db.DeviceLists.Add(new DeviceList
            {
                PrimaryDeviceId = primary, Version = 1, Payload = [1], Signature = new byte[64],
                UpdatedAt = DateTimeOffset.UtcNow,
                Members = companions.Select(c => new DeviceListMember { DeviceId = c, PrimaryDeviceId = primary }).ToList()
            });
            return Task.CompletedTask;
        });
    }

    /// <summary>Bare device rows (no token) for capacity tests: 256 devices through the API would be slow.</summary>
    protected async Task<List<Guid>> AddCompanionRowsAsync(Guid primary, int count)
    {
        var ids = Enumerable.Range(0, count).Select(_ => Guid.NewGuid()).ToList();
        await WithDbAsync(async db =>
        {
            foreach (var id in ids)
                db.Devices.Add(new Device
                {
                    DeviceId = id, UserHandle = "CT-" + id.ToString("N")[..9].ToUpperInvariant(),
                    IdentityKey = [1], SignedPreKey = [2], DeviceSecretHash = new byte[32],
                    CreatedAt = DateTimeOffset.UtcNow, LastSeenAt = DateTimeOffset.UtcNow
                });
            var list = await db.DeviceLists.Include(l => l.Members).SingleOrDefaultAsync(l => l.PrimaryDeviceId == primary);
            if (list is null)
            {
                list = new DeviceList { PrimaryDeviceId = primary, Version = 1, Payload = [1], Signature = new byte[64], UpdatedAt = DateTimeOffset.UtcNow };
                db.DeviceLists.Add(list);
            }
            foreach (var id in ids)
                list.Members.Add(new DeviceListMember { DeviceId = id, PrimaryDeviceId = primary });
        });
        return ids;
    }

    protected async Task WithDbAsync(Func<AppDbContext, Task> action)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await action(db);
        await db.SaveChangesAsync();
    }

    protected async Task<T> QueryDbAsync<T>(Func<AppDbContext, Task<T>> query)
    {
        using var scope = Factory.Services.CreateScope();
        return await query(scope.ServiceProvider.GetRequiredService<AppDbContext>());
    }

    // ----- sealed blobs and key proofs (opaque to the server) -----

    /// <summary>
    /// A real AES-256-GCM ciphertext (nonce || ct || tag) of a JSON name,
    /// padded to 1 KiB like the client does. The key never leaves the test.
    /// </summary>
    protected static string SealedName(string name, int padTo = 1024)
    {
        var plain = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new { v = 1, name }));
        var padded = new byte[(plain.Length / padTo + 1) * padTo];
        plain.CopyTo(padded, 0);
        var key = RandomNumberGenerator.GetBytes(32);
        var nonce = RandomNumberGenerator.GetBytes(12);
        var cipher = new byte[padded.Length];
        var tag = new byte[16];
        using var aes = new AesGcm(key, 16);
        aes.Encrypt(nonce, padded, cipher, tag);
        return Convert.ToBase64String([.. nonce, .. cipher, .. tag]);
    }

    protected static object KeyProof() => new
    {
        commitment = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32)),
        signature = Convert.ToBase64String(RandomNumberGenerator.GetBytes(64))
    };

    // ----- API shortcuts -----

    protected static Task<HttpResponseMessage> PostSpaceAsync(HttpClient who, Guid spaceId, Guid channelId,
        string spaceName = "Jay development", string channelName = "general") =>
        who.PostAsJsonAsync("/spaces", new
        {
            spaceId, defaultChannelId = channelId, key = KeyProof(),
            state = SealedName(spaceName), defaultChannelState = SealedName(channelName)
        });

    protected static async Task<TestSpace> CreateSpaceAsync(HttpClient owner)
    {
        var space = new TestSpace(Guid.NewGuid(), Guid.NewGuid());
        var response = await PostSpaceAsync(owner, space.SpaceId, space.DefaultChannelId);
        response.StatusCode.Should().Be(HttpStatusCode.Created, await response.Content.ReadAsStringAsync());
        return space;
    }

    protected static async Task AddMemberAsync(HttpClient admin, Guid spaceId, Guid deviceId)
    {
        var response = await admin.PutAsJsonAsync($"/spaces/{spaceId}/members", new { deviceId });
        response.StatusCode.Should().Be(HttpStatusCode.OK, await response.Content.ReadAsStringAsync());
    }

    protected static Task<HttpResponseMessage> PostChannelAsync(HttpClient who, Guid spaceId, Guid groupId,
        string visibility, Guid[]? members = null, Guid[]? bots = null, string name = "channel") =>
        who.PostAsJsonAsync($"/spaces/{spaceId}/channels", new
        {
            groupId, visibility, memberDeviceIds = members, botDeviceIds = bots, state = SealedName(name),
            key = visibility == "private" ? KeyProof() : null
        });

    protected static async Task<Guid> CreateChannelAsync(HttpClient who, Guid spaceId, string visibility,
        Guid[]? members = null, Guid[]? bots = null)
    {
        var groupId = Guid.NewGuid();
        var response = await PostChannelAsync(who, spaceId, groupId, visibility, members, bots);
        response.StatusCode.Should().Be(HttpStatusCode.Created, await response.Content.ReadAsStringAsync());
        return groupId;
    }

    protected static Task<JsonElement> GetSpaceAsync(HttpClient who, Guid spaceId) =>
        who.GetFromJsonAsync<JsonElement>($"/spaces/{spaceId}");

    protected static JsonElement ChannelOf(JsonElement space, Guid groupId) =>
        space.GetProperty("channels").EnumerateArray().Single(c => c.GetProperty("groupId").GetGuid() == groupId);

    protected static bool ListsChannel(JsonElement space, Guid groupId) =>
        space.GetProperty("channels").EnumerateArray().Any(c => c.GetProperty("groupId").GetGuid() == groupId);

    protected static async Task ShouldBeErrorAsync(HttpResponseMessage response, HttpStatusCode status, string code)
    {
        var text = await response.Content.ReadAsStringAsync();
        response.StatusCode.Should().Be(status, text);
        var body = JsonSerializer.Deserialize<JsonElement>(text);
        body.GetProperty("code").GetString().Should().Be(code);
        body.GetProperty("error").GetString().Should().Be(code);
    }

    protected Task<List<GroupMember>> ChannelMembersAsync(Guid groupId) =>
        QueryDbAsync(db => db.GroupMembers.AsNoTracking().Where(m => m.GroupId == groupId).ToListAsync());

    protected Task<Space> SpaceRowAsync(Guid spaceId) =>
        QueryDbAsync(db => db.Spaces.AsNoTracking().SingleAsync(s => s.SpaceId == spaceId));

    protected Task<Group?> GroupRowAsync(Guid groupId) =>
        QueryDbAsync(db => db.Groups.AsNoTracking().SingleOrDefaultAsync(g => g.GroupId == groupId));

    // ----- hub -----

    protected HubConnection Hub(string token) => new HubConnectionBuilder()
        .WithUrl($"{Factory.Server.BaseAddress}hub?access_token={token}",
            o => o.HttpMessageHandlerFactory = _ => Factory.Server.CreateHandler())
        .Build();

    /// <summary>Connected hub that records every SpaceChanged event; the round trip proves registration.</summary>
    protected async Task<(HubConnection Hub, List<JsonElement> Events)> ListenAsync(string token)
    {
        var hub = Hub(token);
        var events = new List<JsonElement>();
        hub.On<JsonElement>("SpaceChanged", e => { lock (events) events.Add(e); });
        await hub.StartAsync();
        await hub.InvokeAsync("RequestPendingMessages");
        return (hub, events);
    }

    /// <summary>Events are sent before the HTTP response returns; a short settle covers the client dispatch.</summary>
    protected static async Task<List<JsonElement>> SettleAsync(List<JsonElement> events)
    {
        await Task.Delay(300);
        lock (events) return events.ToList();
    }

    // ----- business mode policy (admission tests) -----

    /// <summary>Organization with RequireBusinessConversations and the given primary devices enrolled.</summary>
    protected async Task EnrollStrictAsync(params Guid[] devices)
    {
        using var scope = Factory.Services.CreateScope();
        var auditDb = scope.ServiceProvider.GetRequiredService<AuditDbContext>();
        var org = Organization.Create(Guid.NewGuid(), "Acme", Guid.NewGuid(), DateTimeOffset.UtcNow);
        org.SetRequireBusinessConversations(true);
        auditDb.Organizations.Add(org);
        foreach (var device in devices)
            auditDb.OrgEnrollments.Add(OrgEnrollment.Enroll(
                new OrgInvite(Guid.NewGuid(), org.OrganizationId, Guid.NewGuid().ToString(), Guid.NewGuid(),
                    DateTimeOffset.UtcNow, DateTimeOffset.UtcNow.AddDays(1)),
                device, Guid.Empty, DateTimeOffset.UtcNow));
        await auditDb.SaveChangesAsync();
    }

    protected static string Payload => Convert.ToBase64String([0x01, 0x02, 0x03]);

    // ----- S05: invites, blobs, staged rekey -----

    /// <summary>
    /// Invite tests preview and join many times per test; the production
    /// "auth" limit (10 per minute per IP, every test client shares one
    /// address) is pinned separately in SpaceInvitesTests.
    /// </summary>
    protected override void ConfigureTestHost(IWebHostBuilder builder) =>
        builder.UseSetting("RateLimiting:AuthPermitLimit", "10000");

    protected sealed record TestInvite(Guid InviteId, byte[] AuthToken)
    {
        public object Access => new { inviteId = InviteId, authToken = Convert.ToBase64String(AuthToken) };
    }

    /// <summary>Computed here independently of the server, so the domain separator of 5.3 is pinned.</summary>
    protected static string AuthTokenHashOf(byte[] token) => Convert.ToBase64String(
        SHA256.HashData([.. Encoding.UTF8.GetBytes("CallType-SpaceInvite-v1"), 0x00, .. token]));

    /// <summary>nonce(12) + 256-byte padded grant + tag(16), opaque to the server.</summary>
    protected static string WrappedGrant() => Convert.ToBase64String(RandomNumberGenerator.GetBytes(284));

    protected static Task<HttpResponseMessage> PostInviteAsync(HttpClient who, Guid spaceId, TestInvite invite,
        int keyEpoch = 1, int? maxUses = null, bool allowBots = false, DateTimeOffset? expiresAt = null,
        bool noExpiry = false) =>
        who.PostAsJsonAsync($"/spaces/{spaceId}/invites", new
        {
            inviteId = invite.InviteId, authTokenHash = AuthTokenHashOf(invite.AuthToken), wrappedKey = WrappedGrant(),
            keyEpoch, maxUses, allowBots,
            expiresAt = noExpiry ? (DateTimeOffset?)null : expiresAt ?? DateTimeOffset.UtcNow.AddDays(7)
        });

    protected static TestInvite NewInvite() => new(Guid.NewGuid(), RandomNumberGenerator.GetBytes(32));

    protected static async Task<TestInvite> CreateInviteAsync(HttpClient who, Guid spaceId, int keyEpoch = 1,
        int? maxUses = null, bool allowBots = false)
    {
        var invite = NewInvite();
        var response = await PostInviteAsync(who, spaceId, invite, keyEpoch, maxUses, allowBots);
        response.StatusCode.Should().Be(HttpStatusCode.Created, await response.Content.ReadAsStringAsync());
        return invite;
    }

    protected static Task<HttpResponseMessage> PreviewInviteAsync(HttpClient who, TestInvite invite) =>
        who.PostAsJsonAsync("/spaces/invites/preview", invite.Access);

    protected static Task<HttpResponseMessage> JoinByInviteAsync(HttpClient who, TestInvite invite) =>
        who.PostAsJsonAsync("/spaces/join", invite.Access);

    protected static Task<HttpResponseMessage> PutBlobAsync(HttpClient who, Guid spaceId, Guid scopeId, string kind,
        long baseVersion, int keyEpoch, string? ciphertext = null) =>
        who.PutAsJsonAsync($"/spaces/{spaceId}/blobs/{scopeId}/{kind}",
            new { baseVersion, keyEpoch, ciphertext = ciphertext ?? SealedName("edited") });

    protected static Task<HttpResponseMessage> BeginRekeyRawAsync(HttpClient who, Guid spaceId, Guid scopeId, int epoch,
        string? targetVisibility = null, bool withKey = true) =>
        who.PostAsJsonAsync($"/spaces/{spaceId}/rekey",
            new { scopeId, epoch, key = withKey ? KeyProof() : null, targetVisibility });

    protected static async Task<JsonElement> BeginRekeyAsync(HttpClient who, Guid spaceId, Guid scopeId, int epoch,
        string? targetVisibility = null, bool withKey = true)
    {
        var response = await BeginRekeyRawAsync(who, spaceId, scopeId, epoch, targetVisibility, withKey);
        response.StatusCode.Should().Be(HttpStatusCode.Created, await response.Content.ReadAsStringAsync());
        return await response.Content.ReadFromJsonAsync<JsonElement>();
    }

    protected static Task<HttpResponseMessage> StageAsync(HttpClient who, Guid spaceId, JsonElement begun, Guid scopeId,
        string kind, long baseVersion, string? ciphertext = null) =>
        who.PutAsJsonAsync(
            $"/spaces/{spaceId}/rekey/{begun.GetProperty("rekeyId").GetGuid()}/blobs/{scopeId}/{kind}",
            new { baseVersion, ciphertext = ciphertext ?? SealedName("resealed") });

    /// <summary>Stages every slot the begin response lists (optionally all but one).</summary>
    protected static async Task StageAllAsync(HttpClient who, Guid spaceId, JsonElement begun,
        Func<JsonElement, bool>? skip = null)
    {
        foreach (var slot in begun.GetProperty("slots").EnumerateArray())
        {
            if (skip?.Invoke(slot) == true) continue;
            var response = await StageAsync(who, spaceId, begun, slot.GetProperty("scopeId").GetGuid(),
                slot.GetProperty("kind").GetString()!, slot.GetProperty("version").GetInt64());
            response.StatusCode.Should().Be(HttpStatusCode.NoContent, await response.Content.ReadAsStringAsync());
        }
    }

    protected static Task<HttpResponseMessage> CommitRekeyAsync(HttpClient who, Guid spaceId, JsonElement begun,
        long? memberVersion = null, object[]? invites = null) =>
        who.PostAsJsonAsync($"/spaces/{spaceId}/rekey/{begun.GetProperty("rekeyId").GetGuid()}/commit",
            new { memberVersion = memberVersion ?? begun.GetProperty("memberVersion").GetInt64(), invites });

    /// <summary>A whole rotation: begin, stage every slot, commit (200).</summary>
    protected static async Task<JsonElement> RotateAsync(HttpClient who, Guid spaceId, Guid scopeId, int epoch,
        string? targetVisibility = null, object[]? invites = null)
    {
        var begun = await BeginRekeyAsync(who, spaceId, scopeId, epoch, targetVisibility,
            withKey: targetVisibility != "open");
        await StageAllAsync(who, spaceId, begun);
        var response = await CommitRekeyAsync(who, spaceId, begun, invites: invites);
        response.StatusCode.Should().Be(HttpStatusCode.OK, await response.Content.ReadAsStringAsync());
        return await response.Content.ReadFromJsonAsync<JsonElement>();
    }

    protected Task<SpaceBlob?> BlobRowAsync(Guid spaceId, Guid scopeId, string kind) =>
        QueryDbAsync(db => db.SpaceBlobs.AsNoTracking()
            .SingleOrDefaultAsync(b => b.SpaceId == spaceId && b.ScopeId == scopeId && b.Kind == kind));
}
