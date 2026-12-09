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
}
