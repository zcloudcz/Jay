using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Endpoints;
using CallType.Api.Migrations;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class GroupEndpointsTests : IntegrationTestBase
{
    private async Task<Guid> CreateGroupAsync(params Guid[] members)
    {
        var response = await Client.PostAsJsonAsync("/groups", new { memberDeviceIds = members });
        response.StatusCode.Should().Be(HttpStatusCode.Created);
        return (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
    }

    [Fact]
    public async Task List_groups_discovers_current_identity_memberships_without_history()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var peer = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        var created = await As(phone.Token).PostAsJsonAsync("/groups",
            new { memberDeviceIds = new[] { peer.DeviceId } });
        created.StatusCode.Should().Be(HttpStatusCode.Created);
        var id = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        (await As(phone.Token).GetFromJsonAsync<Guid[]>("/groups")).Should().Equal(id);
        (await As(web.Token).GetFromJsonAsync<Guid[]>("/groups")).Should().Equal(id);
        (await As(peer.Token).GetFromJsonAsync<Guid[]>("/groups")).Should().Equal(id);
        (await As(stranger.Token).GetFromJsonAsync<Guid[]>("/groups")).Should().BeEmpty();
        (await As(phone.Token).DeleteAsync($"/groups/{id}/members/{peer.DeviceId}"))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await As(peer.Token).GetFromJsonAsync<Guid[]>("/groups")).Should().BeEmpty();
        using var anonymous = Factory.CreateClient();
        (await anonymous.GetAsync("/groups")).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
    }

    private HttpClient As(string token)
    {
        var client = Factory.CreateClient();
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return client;
    }

    /// <summary>
    /// Seeded straight into the database, like FanoutHubTests: signatures are
    /// the clients' business, the server only routes by membership.
    /// </summary>
    private async Task LinkAsync(Guid primary, Guid companion)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        db.DeviceLists.Add(new DeviceList
        {
            PrimaryDeviceId = primary, Version = 1, Payload = [1], Signature = new byte[64],
            UpdatedAt = DateTimeOffset.UtcNow,
            Members = [new DeviceListMember { DeviceId = companion, PrimaryDeviceId = primary }]
        });
        await db.SaveChangesAsync();
    }

    // Spec 2026-12-17-any-device-management C1: groups are managed by
    // IDENTITY. Every linked device of an admin is an admin; the member rows
    // stay primary ids, so the whole identity sees the group.

    [Fact]
    public async Task A_companion_of_an_admin_manages_the_group_like_the_primary()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        var otherWeb = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        var strangerWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        await LinkAsync(other.DeviceId, otherWeb.DeviceId);
        await LinkAsync(stranger.DeviceId, strangerWeb.DeviceId);
        var created = await As(phone.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { other.DeviceId } });
        created.StatusCode.Should().Be(HttpStatusCode.Created);
        var group = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();

        var companion = As(web.Token);
        (await companion.GetAsync($"/groups/{group}")).StatusCode.Should().Be(HttpStatusCode.OK);
        async Task<Guid[]> MembersAsync() => (await companion.GetFromJsonAsync<JsonElement>($"/groups/{group}/members"))
            .EnumerateArray().Select(m => m.GetProperty("deviceId").GetGuid()).ToArray();
        (await MembersAsync()).Should().BeEquivalentTo(new[] { phone.DeviceId, other.DeviceId });

        // A plain member's companion is a plain member: the role check stays.
        var memberCompanion = As(otherWeb.Token);
        (await memberCompanion.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = stranger.DeviceId }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await memberCompanion.PutAsJsonAsync($"/groups/{group}/topic", new { }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await memberCompanion.PutAsJsonAsync($"/groups/{group}/bot-talk", new { mode = "all" }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);

        // The admin's companion adds (a companion id means its identity)...
        (await companion.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = strangerWeb.DeviceId }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await MembersAsync()).Should().BeEquivalentTo(new[] { phone.DeviceId, other.DeviceId, stranger.DeviceId });
        (await companion.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = stranger.DeviceId }))
            .StatusCode.Should().Be(HttpStatusCode.Conflict, "the identity is a member already");
        // ...changes roles, bot talk and the topic. "Who" is the identity:
        // receivers accept a topic only from topic.updatedBy's identity.
        (await companion.PutAsJsonAsync($"/groups/{group}/members/{other.DeviceId}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await companion.PutAsJsonAsync($"/groups/{group}/members/{other.DeviceId}/role", new { role = "member" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await companion.PutAsJsonAsync($"/groups/{group}/bot-talk", new { mode = "all" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var topic = await companion.PutAsJsonAsync($"/groups/{group}/topic", new { });
        topic.StatusCode.Should().Be(HttpStatusCode.OK);
        (await topic.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("updatedBy").GetGuid()
            .Should().Be(phone.DeviceId);
        // A role change may name the member by one of its companions too
        // (the row is the identity, like add and remove).
        (await companion.PutAsJsonAsync($"/groups/{group}/members/{strangerWeb.DeviceId}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await companion.GetFromJsonAsync<JsonElement>($"/groups/{group}/members")).EnumerateArray()
            .Single(m => m.GetProperty("deviceId").GetGuid() == stranger.DeviceId)
            .GetProperty("role").GetString().Should().Be("admin");
        (await companion.PutAsJsonAsync($"/groups/{group}/members/{strangerWeb.DeviceId}/role", new { role = "member" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        // ...and removes, also when the member is named by one of its companions.
        (await companion.DeleteAsync($"/groups/{group}/members/{strangerWeb.DeviceId}"))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await companion.DeleteAsync($"/groups/{group}/members/{other.DeviceId}"))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await MembersAsync()).Should().BeEquivalentTo(new[] { phone.DeviceId });

        // A device outside the group still reads nothing.
        (await As(stranger.Token).GetAsync($"/groups/{group}/members"))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task A_companion_creates_a_group_for_its_identity()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        var otherWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        await LinkAsync(other.DeviceId, otherWeb.DeviceId);

        // The other member is named by a companion too: rows are identities.
        var response = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { otherWeb.DeviceId } });

        response.StatusCode.Should().Be(HttpStatusCode.Created, await response.Content.ReadAsStringAsync());
        var group = (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        // The primary lists and manages the group its companion created.
        var members = await As(phone.Token).GetFromJsonAsync<JsonElement>($"/groups/{group}/members");
        members.EnumerateArray().Select(m => (m.GetProperty("deviceId").GetGuid(), m.GetProperty("role").GetString()))
            .Should().BeEquivalentTo(new[] { (phone.DeviceId, "admin"), (other.DeviceId, "member") });
        (await As(phone.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    private async Task<Dictionary<Guid, string>> RolesAsync(Guid group)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return await db.GroupMembers.Where(m => m.GroupId == group).ToDictionaryAsync(m => m.DeviceId, m => m.Role);
    }

    // Review 8 of 1.5.0: only the row of the IDENTITY gives rights. A device
    // that held rows of its own before it was linked hands them to the
    // identity at the link, so there is no second source of rights.
    [Fact]
    public async Task Linking_a_device_moves_its_group_rows_to_the_identity_and_only_the_identity_row_counts()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        async Task<Guid> CreateAsWebAsync(params Guid[] members)
        {
            var created = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = members });
            created.StatusCode.Should().Be(HttpStatusCode.Created);
            return (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        }
        // The web device is an admin on its own; the phone is in no group,
        // or an ordinary member next to it.
        var alone = await CreateAsWebAsync(other.DeviceId);
        var both = await CreateAsWebAsync(phone.DeviceId, other.DeviceId);

        // The real link: consent of the device, then the primary's list.
        Factory.Services.GetRequiredService<IMemoryCache>()
            .Set(DeviceListEndpoints.ConsentKey(web.DeviceId, phone.DeviceId), true, TimeSpan.FromMinutes(10));
        var put = await As(phone.Token).PutAsJsonAsync($"/devices/{phone.DeviceId}/device-list", new
        {
            payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(new
            {
                primaryDeviceId = phone.DeviceId, version = 1, devices = new[] { new { deviceId = web.DeviceId } }
            })),
            signature = Convert.ToBase64String(new byte[64])
        });
        put.StatusCode.Should().Be(HttpStatusCode.NoContent, await put.Content.ReadAsStringAsync());

        // One row per person, and the admin role went with it.
        (await RolesAsync(alone)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [phone.DeviceId] = "admin", [other.DeviceId] = "member" });
        (await RolesAsync(both)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [phone.DeviceId] = "admin", [other.DeviceId] = "member" });
        foreach (var group in new[] { alone, both })
        {
            (await As(web.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);
            (await As(phone.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);
        }

        // The finding: demoting the identity takes the rights of EVERY
        // device of it, also of the one that used to hold the admin row.
        (await As(phone.Token).PutAsJsonAsync($"/groups/{alone}/members/{other.DeviceId}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await As(other.Token).PutAsJsonAsync($"/groups/{alone}/members/{phone.DeviceId}/role", new { role = "member" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await As(web.Token).PutAsJsonAsync($"/groups/{alone}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await As(phone.Token).PutAsJsonAsync($"/groups/{alone}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await As(web.Token).DeleteAsync($"/groups/{alone}/members/{other.DeviceId}")).StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task A_stored_companion_row_gives_no_rights_until_the_migration_moves_it_to_the_identity()
    {
        // Data from before 1.5.0: linked AFTER the device became an admin,
        // by a server that left the row where it was (seeded link).
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var web2 = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        var created = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { other.DeviceId, web2.DeviceId } });
        var group = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        // The identity is an ordinary member of a second group where its
        // companion is the admin, and an admin where the companion is not.
        var created2 = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { phone.DeviceId } });
        var mixed = (await created2.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        var created3 = await As(phone.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { web.DeviceId } });
        var mine = (await created3.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.DeviceLists.Add(new DeviceList
            {
                PrimaryDeviceId = phone.DeviceId, Version = 1, Payload = [1], Signature = new byte[64],
                UpdatedAt = DateTimeOffset.UtcNow,
                Members =
                [
                    new DeviceListMember { DeviceId = web.DeviceId, PrimaryDeviceId = phone.DeviceId },
                    new DeviceListMember { DeviceId = web2.DeviceId, PrimaryDeviceId = phone.DeviceId },
                ]
            });
            // Review 10: both were chosen for bot talk in this group.
            (await db.Groups.SingleAsync(g => g.GroupId == group)).BotTalk.AllowedBotDeviceIds =
                [web2.DeviceId, other.DeviceId];
            await db.SaveChangesAsync();
        }

        // The device's own row no longer authorizes it (it acts for the
        // identity, which holds no row here).
        (await As(web.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await As(web.Token).PutAsJsonAsync($"/groups/{mixed}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.Forbidden);

        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Database.ExecuteSqlRawAsync(MoveCompanionGroupRowsToIdentity.MoveSql);
            // Idempotent.
            await db.Database.ExecuteSqlRawAsync(MoveCompanionGroupRowsToIdentity.MoveSql);
        }
        // Review 11: both companions had rows, both are marked for the hub.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            (await db.DeviceListMembers.Where(m => m.PrimaryDeviceId == phone.DeviceId)
                .ToDictionaryAsync(m => m.DeviceId, m => m.FormerIdentity)).Should().BeEquivalentTo(
                    new Dictionary<Guid, bool> { [web.DeviceId] = true, [web2.DeviceId] = true });
        }
        // Two companion rows of one identity became ONE admin row.
        (await RolesAsync(group)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [phone.DeviceId] = "admin", [other.DeviceId] = "member" });
        (await RolesAsync(mixed)).Should().BeEquivalentTo(new Dictionary<Guid, string> { [phone.DeviceId] = "admin" });
        (await RolesAsync(mine)).Should().BeEquivalentTo(new Dictionary<Guid, string> { [phone.DeviceId] = "admin" });
        (await As(web.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await As(phone.Token).PutAsJsonAsync($"/groups/{mixed}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);

        // Review 10: the moved device is no longer "allowed" for bot talk,
        // like after a live link; the entry of a device that kept its row
        // stays. Unlinked and added again later, it does not get the
        // permission back by itself.
        (await AllowedBotsAsync(group)).Should().Equal(other.DeviceId);
        await UpdateAsync(db => db.DeviceListMembers.Where(m => m.DeviceId == web2.DeviceId).ExecuteDeleteAsync());
        (await As(phone.Token).PutAsJsonAsync($"/groups/{group}/members", new { deviceId = web2.DeviceId }))
            .IsSuccessStatusCode.Should().BeTrue();
        (await RolesAsync(group)).Should().ContainKey(web2.DeviceId);
        (await AllowedBotsAsync(group)).Should().Equal(other.DeviceId);
    }

    private async Task<List<Guid>> AllowedBotsAsync(Guid group)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return (await db.Groups.AsNoTracking().SingleAsync(g => g.GroupId == group)).BotTalk.AllowedBotDeviceIds;
    }

    private async Task<HttpResponseMessage> PutListAsync((Guid DeviceId, string Token, string UserHandle) primary,
        int version, params Guid[] companions)
    {
        foreach (var companion in companions)
            Factory.Services.GetRequiredService<IMemoryCache>()
                .Set(DeviceListEndpoints.ConsentKey(companion, primary.DeviceId), true, TimeSpan.FromMinutes(10));
        return await As(primary.Token).PutAsJsonAsync($"/devices/{primary.DeviceId}/device-list", new
        {
            payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(new
            {
                primaryDeviceId = primary.DeviceId, version,
                devices = companions.Select(c => new { deviceId = c }).ToArray()
            })),
            signature = Convert.ToBase64String(new byte[64])
        });
    }

    private async Task UpdateAsync(Func<AppDbContext, Task> change)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await change(db);
    }

    // Review 9 of 1.5.0: a business group row belongs to the ENROLLED
    // device. Linking that device to an identity the organization never
    // enrolled must not carry membership or the admin role over.
    [Fact]
    public async Task Linking_a_device_leaves_its_business_group_rows_on_the_device()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        var created = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { other.DeviceId } });
        var business = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        var created2 = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { other.DeviceId } });
        var ordinary = (await created2.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        // Seeded: only the column matters to the rule under test.
        await UpdateAsync(db => db.Groups.Where(g => g.GroupId == business)
            .ExecuteUpdateAsync(u => u.SetProperty(g => g.OrganizationId, Guid.NewGuid())));

        var put = await PutListAsync(phone, 1, web.DeviceId);
        put.StatusCode.Should().Be(HttpStatusCode.NoContent, await put.Content.ReadAsStringAsync());

        (await RolesAsync(business)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [web.DeviceId] = "admin", [other.DeviceId] = "member" });
        (await RolesAsync(ordinary)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [phone.DeviceId] = "admin", [other.DeviceId] = "member" });
        // The unenrolled identity manages nothing there, from any device.
        (await As(phone.Token).PutAsJsonAsync($"/groups/{business}/bot-talk", new { mode = "off" }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await As(web.Token).DeleteAsync($"/groups/{business}/members/{other.DeviceId}"))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    // Review 9: the only admin becomes a companion of an identity that
    // cannot be an admin (a bot). The link is refused, nothing changes.
    [Fact]
    public async Task Linking_the_last_admin_to_a_bot_identity_is_refused_until_another_admin_exists()
    {
        var bot = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        await UpdateAsync(db => db.Devices.Where(d => d.DeviceId == bot.DeviceId)
            .ExecuteUpdateAsync(u => u.SetProperty(d => d.IsBot, true)));
        var created = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { other.DeviceId } });
        var group = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        // A second group, where the device is an ordinary member: it must
        // not have been moved by the refused request either.
        var created2 = await As(other.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { web.DeviceId } });
        var second = (await created2.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();

        var refused = await PutListAsync(bot, 1, web.DeviceId);
        refused.StatusCode.Should().Be(HttpStatusCode.Conflict);
        var body = await refused.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("code").GetString().Should().Be("companion_last_admin");
        body.GetProperty("groupId").GetGuid().Should().Be(group);
        (await RolesAsync(group)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [web.DeviceId] = "admin", [other.DeviceId] = "member" });
        (await RolesAsync(second)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [other.DeviceId] = "admin", [web.DeviceId] = "member" });
        (await As(bot.Token).GetAsync($"/devices/{bot.DeviceId}/device-list")).StatusCode.Should().Be(HttpStatusCode.NotFound);
        // Still its own identity, still the admin.
        (await As(web.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);

        // The way out: another admin first.
        (await As(web.Token).PutAsJsonAsync($"/groups/{group}/members/{other.DeviceId}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var put = await PutListAsync(bot, 1, web.DeviceId);
        put.StatusCode.Should().Be(HttpStatusCode.NoContent, await put.Content.ReadAsStringAsync());
        (await RolesAsync(group)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [bot.DeviceId] = "member", [other.DeviceId] = "admin" });
        (await RolesAsync(second)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [other.DeviceId] = "admin", [bot.DeviceId] = "member" });
    }

    // Review 9, stored data: the migration leaves business groups alone
    // and never deletes the last admin row of a group.
    [Fact]
    public async Task The_migration_skips_business_groups_and_keeps_a_last_admin_row_of_a_bot_companion()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var bot = await RegisterAndAuthenticateAsync();
        var botWeb = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        async Task<Guid> CreateAsync(string token, params Guid[] members)
        {
            var created = await As(token).PostAsJsonAsync("/groups", new { memberDeviceIds = members });
            created.StatusCode.Should().Be(HttpStatusCode.Created);
            return (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        }
        var business = await CreateAsync(web.Token, other.DeviceId);
        var soleAdmin = await CreateAsync(botWeb.Token, other.DeviceId);
        var twoAdmins = await CreateAsync(botWeb.Token, other.DeviceId);
        var memberOnly = await CreateAsync(other.Token, botWeb.DeviceId);
        (await As(botWeb.Token).PutAsJsonAsync($"/groups/{twoAdmins}/members/{other.DeviceId}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await UpdateAsync(async db =>
        {
            await db.Groups.Where(g => g.GroupId == business)
                .ExecuteUpdateAsync(u => u.SetProperty(g => g.OrganizationId, Guid.NewGuid()));
            await db.Devices.Where(d => d.DeviceId == bot.DeviceId)
                .ExecuteUpdateAsync(u => u.SetProperty(d => d.IsBot, true));
            foreach (var (primary, companion) in new[] { (phone.DeviceId, web.DeviceId), (bot.DeviceId, botWeb.DeviceId) })
                db.DeviceLists.Add(new DeviceList
                {
                    PrimaryDeviceId = primary, Version = 1, Payload = [1], Signature = new byte[64],
                    UpdatedAt = DateTimeOffset.UtcNow,
                    Members = [new DeviceListMember { DeviceId = companion, PrimaryDeviceId = primary }]
                });
            foreach (var g in await db.Groups.Where(g => g.GroupId == soleAdmin || g.GroupId == twoAdmins
                         || g.GroupId == business).ToListAsync())
                g.BotTalk.AllowedBotDeviceIds = [g.GroupId == business ? web.DeviceId : botWeb.DeviceId];
            await db.SaveChangesAsync();
        });

        await UpdateAsync(async db =>
        {
            await db.Database.ExecuteSqlRawAsync(MoveCompanionGroupRowsToIdentity.MoveSql);
            // Idempotent, also for the kept row.
            await db.Database.ExecuteSqlRawAsync(MoveCompanionGroupRowsToIdentity.MoveSql);
        });

        (await RolesAsync(business)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [web.DeviceId] = "admin", [other.DeviceId] = "member" });
        // No other admin: the row stays, the bot is a member, never admin.
        (await RolesAsync(soleAdmin)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [botWeb.DeviceId] = "admin", [bot.DeviceId] = "member", [other.DeviceId] = "member" });
        // Another admin exists: moved like every row.
        (await RolesAsync(twoAdmins)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [bot.DeviceId] = "member", [other.DeviceId] = "admin" });
        (await RolesAsync(memberOnly)).Should().BeEquivalentTo(new Dictionary<Guid, string>
            { [bot.DeviceId] = "member", [other.DeviceId] = "admin" });
        // Review 10, bot-talk allowlists: an entry goes with its row only.
        (await AllowedBotsAsync(business)).Should().Equal(web.DeviceId);
        (await AllowedBotsAsync(soleAdmin)).Should().Equal(botWeb.DeviceId);
        (await AllowedBotsAsync(twoAdmins)).Should().BeEmpty();
    }

    [Fact]
    public async Task Creation_uses_authenticated_creator_and_adds_initial_members()
    {
        var (memberId, _, _) = await RegisterAndAuthenticateAsync();
        var (creatorId, _, _) = await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync(memberId, memberId);
        var members = await Client.GetFromJsonAsync<JsonElement>($"/groups/{group}/members");
        members.GetArrayLength().Should().Be(2);
        members.EnumerateArray().Single(m => m.GetProperty("role").GetString() == "admin")
            .GetProperty("deviceId").GetGuid().Should().Be(creatorId);
    }

    [Fact]
    public async Task Member_list_includes_public_profile_of_each_member()
    {
        // A bot registers anonymously, exactly like the real bots do.
        var botReg = await Client.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([0x01, 0x02, 0x03]),
            signedPreKey = Convert.ToBase64String([0x04, 0x05, 0x06]),
            isBot = true
        });
        botReg.StatusCode.Should().Be(HttpStatusCode.Created);
        var botBody = await botReg.Content.ReadFromJsonAsync<JsonElement>();
        var botId = Guid.Parse(botBody.GetProperty("deviceId").GetString()!);
        var botHandle = botBody.GetProperty("userHandle").GetString()!;

        // A named member: only the device itself may set its display name.
        var (namedId, _, namedHandle) = await RegisterAndAuthenticateAsync();
        (await Client.PutAsJsonAsync($"/devices/{namedId}/profile", new { displayName = "Alice" }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);

        // The creator (admin) has no display name and is not a bot.
        var (creatorId, _, creatorHandle) = await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync(namedId, botId);

        var members = (await Client.GetFromJsonAsync<JsonElement>($"/groups/{group}/members"))
            .EnumerateArray().ToDictionary(m => m.GetProperty("deviceId").GetGuid());
        members.Count.Should().Be(3);

        members[namedId].GetProperty("userHandle").GetString().Should().Be(namedHandle);
        members[namedId].GetProperty("displayName").GetString().Should().Be("Alice");
        members[namedId].GetProperty("isBot").GetBoolean().Should().BeFalse();

        members[botId].GetProperty("userHandle").GetString().Should().Be(botHandle);
        members[botId].GetProperty("displayName").ValueKind.Should().Be(JsonValueKind.Null);
        members[botId].GetProperty("isBot").GetBoolean().Should().BeTrue();

        members[creatorId].GetProperty("userHandle").GetString().Should().Be(creatorHandle);
        members[creatorId].GetProperty("displayName").ValueKind.Should().Be(JsonValueKind.Null);
        members[creatorId].GetProperty("isBot").GetBoolean().Should().BeFalse();

        // Pre-existing fields are unchanged.
        members[creatorId].GetProperty("role").GetString().Should().Be("admin");
        members[namedId].GetProperty("role").GetString().Should().Be("member");
        members.Values.Select(m => m.GetProperty("joinedAt").GetDateTimeOffset()).Should().HaveCount(3);
    }

    [Fact]
    public async Task Unknown_initial_member_rejects_creation()
    {
        await RegisterAndAuthenticateAsync();
        var response = await Client.PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { Guid.NewGuid() } });
        response.StatusCode.Should().Be(HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task Outsider_cannot_read_or_mutate_membership()
    {
        await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync();
        var (outsider, _, _) = await RegisterAndAuthenticateAsync();
        (await Client.GetAsync($"/groups/{group}/members")).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await Client.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = outsider }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await Client.DeleteAsync($"/groups/{group}/members/{outsider}"))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task Ordinary_member_can_read_but_cannot_add_members()
    {
        var (member, token, _) = await RegisterAndAuthenticateAsync();
        await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync(member);
        Client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        (await Client.GetAsync($"/groups/{group}/members")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await Client.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = Guid.NewGuid() }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task Admin_can_add_and_remove_members_but_not_last_admin()
    {
        var (member, _, _) = await RegisterAndAuthenticateAsync();
        var (admin, _, _) = await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync();
        (await Client.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = member })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await Client.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = member })).StatusCode.Should().Be(HttpStatusCode.Conflict);
        (await Client.DeleteAsync($"/groups/{group}/members/{member}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await Client.DeleteAsync($"/groups/{group}/members/{admin}")).StatusCode.Should().Be(HttpStatusCode.Conflict);
    }

    [Fact]
    public async Task An_ordinary_member_can_leave_but_not_remove_others()
    {
        var (member, memberToken, _) = await RegisterAndAuthenticateAsync();
        var (other, _, _) = await RegisterAndAuthenticateAsync();
        var (admin, _, _) = await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync(member, other);
        var asMember = As(memberToken);

        // Leaving is not an admin action (spec 2026-11-09-delete-chats-contacts D5) ...
        (await asMember.DeleteAsync($"/groups/{group}/members/{other}")).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await asMember.DeleteAsync($"/groups/{group}/members/{member}")).StatusCode.Should().Be(HttpStatusCode.OK);

        var members = await Client.GetFromJsonAsync<JsonElement>($"/groups/{group}/members");
        members.EnumerateArray().Select(m => m.GetProperty("deviceId").GetGuid())
            .Should().BeEquivalentTo(new[] { admin, other });
        // ... and after it the device is an outsider: a repeated leave is refused like any outsider.
        (await asMember.DeleteAsync($"/groups/{group}/members/{member}")).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await asMember.GetAsync($"/groups/{group}/members")).StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task A_companion_leaves_for_its_identity_by_removing_its_primary()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var admin = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        var group = await CreateGroupAsync(phone.DeviceId);

        (await As(web.Token).DeleteAsync($"/groups/{group}/members/{phone.DeviceId}"))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        var members = await Client.GetFromJsonAsync<JsonElement>($"/groups/{group}/members");
        members.EnumerateArray().Select(m => m.GetProperty("deviceId").GetGuid())
            .Should().BeEquivalentTo(new[] { admin.DeviceId });
    }

    [Fact]
    public async Task The_last_admin_cannot_leave_and_gets_a_machine_readable_code()
    {
        var (member, _, _) = await RegisterAndAuthenticateAsync();
        var (admin, _, _) = await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync(member);

        var response = await Client.DeleteAsync($"/groups/{group}/members/{admin}");

        response.StatusCode.Should().Be(HttpStatusCode.Conflict);
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("code").GetString()
            .Should().Be("last_admin");
    }

    [Fact]
    public async Task Leaving_an_unknown_group_returns_not_found()
    {
        var (device, _, _) = await RegisterAndAuthenticateAsync();
        (await Client.DeleteAsync($"/groups/{Guid.NewGuid()}/members/{device}"))
            .StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task Missing_group_returns_not_found()
    {
        var (device, _, _) = await RegisterAndAuthenticateAsync();
        var group = Guid.NewGuid();
        (await Client.GetAsync($"/groups/{group}/members")).StatusCode.Should().Be(HttpStatusCode.NotFound);
        (await Client.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = device })).StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    // ----- identity fence (review 3 of 1.5.0) -----
    // Who a device belongs to is read ONCE per request, in a transaction
    // that holds the device-list write lock shared, so a list write cannot
    // commit between the authorization and the row that is changed.

    /// <summary>
    /// Holds the device-list write lock like an in-flight PUT device-list,
    /// starts [request], waits until Postgres reports it blocked on a lock
    /// (so the test proves the request really waits, it does not rely on
    /// timing), changes the lists inside the lock holder's transaction,
    /// commits and returns the answer.
    /// </summary>
    private async Task<HttpResponseMessage> WhileAListWriteIsInFlightAsync(
        Func<Task<HttpResponseMessage>> request, Func<AppDbContext, Task> listWrite)
    {
        using var scope = Factory.Services.CreateScope();
        var writer = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await using var tx = await writer.Database.BeginTransactionAsync();
        await writer.Database.ExecuteSqlRawAsync("SELECT pg_advisory_xact_lock(7261014)");
        var pending = request();
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (true)
        {
            using var probeScope = Factory.Services.CreateScope();
            var probe = probeScope.ServiceProvider.GetRequiredService<AppDbContext>();
            var waiting = await probe.Database.SqlQuery<int>(
                $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                .SingleAsync();
            if (waiting > 0) break;
            pending.IsCompleted.Should().BeFalse("the request must wait for the device-list write lock");
            DateTime.UtcNow.Should().BeBefore(deadline);
            await Task.Delay(20);
        }
        await listWrite(writer);
        await writer.SaveChangesAsync();
        await tx.CommitAsync();
        return await pending;
    }

    private async Task<Guid[]> MemberIdsAsync(Guid group, string memberToken) =>
        (await As(memberToken).GetFromJsonAsync<JsonElement>($"/groups/{group}/members"))
            .EnumerateArray().Select(m => m.GetProperty("deviceId").GetGuid()).ToArray();

    [Fact]
    public async Task A_companion_that_moves_to_another_member_while_the_leave_waits_removes_nobody()
    {
        // Review 3: A (no admin) names its companion C to leave. Between the
        // "is it mine" check and the row lookup C became B's companion, and
        // B's row was removed with A's authorization.
        var a = await RegisterAndAuthenticateAsync();
        var b = await RegisterAndAuthenticateAsync();
        var c = await RegisterAndAuthenticateAsync();
        var admin = await RegisterAndAuthenticateAsync();
        await LinkAsync(a.DeviceId, c.DeviceId);
        var group = await CreateGroupAsync(a.DeviceId, b.DeviceId, admin.DeviceId);

        var answer = await WhileAListWriteIsInFlightAsync(
            () => As(a.Token).DeleteAsync($"/groups/{group}/members/{c.DeviceId}"),
            async db =>
            {
                await db.DeviceListMembers.Where(m => m.DeviceId == c.DeviceId).ExecuteDeleteAsync();
                db.DeviceLists.Add(new DeviceList
                {
                    PrimaryDeviceId = b.DeviceId, Version = 1, Payload = [1], Signature = new byte[64],
                    UpdatedAt = DateTimeOffset.UtcNow,
                    Members = [new DeviceListMember { DeviceId = c.DeviceId, PrimaryDeviceId = b.DeviceId }]
                });
            });

        // C is B's device now: A is neither leaving nor an admin.
        answer.StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await MemberIdsAsync(group, b.Token)).Should().Contain([a.DeviceId, b.DeviceId]);

        // Without a list write in between, the same request is A leaving.
        var d = await RegisterAndAuthenticateAsync();
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.DeviceListMembers.Add(new DeviceListMember { DeviceId = d.DeviceId, PrimaryDeviceId = a.DeviceId });
            await db.SaveChangesAsync();
        }
        (await As(a.Token).DeleteAsync($"/groups/{group}/members/{d.DeviceId}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await MemberIdsAsync(group, b.Token)).Should().NotContain(a.DeviceId).And.Contain(b.DeviceId);
    }

    [Fact]
    public async Task A_companion_revoked_while_its_request_waits_no_longer_acts_for_the_identity()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var member = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        // The phone is the admin (creator); the default client is a plain member.
        var created = await As(phone.Token).PostAsJsonAsync("/groups",
            new { memberDeviceIds = new[] { member.DeviceId } });
        var group = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        Task Revoke(AppDbContext db) => db.DeviceListMembers.Where(m => m.DeviceId == web.DeviceId).ExecuteDeleteAsync();
        async Task Relink()
        {
            using var scope = Factory.Services.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.DeviceListMembers.Add(new DeviceListMember { DeviceId = web.DeviceId, PrimaryDeviceId = phone.DeviceId });
            await db.SaveChangesAsync();
        }
        var asWeb = As(web.Token);

        // Leaving for the identity.
        (await WhileAListWriteIsInFlightAsync(
            () => asWeb.DeleteAsync($"/groups/{group}/members/{phone.DeviceId}"), Revoke))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        // An admin action, and what it would have recorded.
        await Relink();
        (await WhileAListWriteIsInFlightAsync(
            () => asWeb.PutAsJsonAsync($"/groups/{group}/topic", new { }), Revoke))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        await Relink();
        (await WhileAListWriteIsInFlightAsync(
            () => asWeb.DeleteAsync($"/groups/{group}/members/{member.DeviceId}"), Revoke))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        await Relink();
        (await WhileAListWriteIsInFlightAsync(
            () => asWeb.PutAsJsonAsync($"/groups/{group}/members/{member.DeviceId}/role", new { role = "admin" }), Revoke))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);

        var info = await As(phone.Token).GetFromJsonAsync<JsonElement>($"/groups/{group}");
        (info.TryGetProperty("topic", out var noTopic) && noTopic.ValueKind != JsonValueKind.Null).Should().BeFalse();
        var members = await As(phone.Token).GetFromJsonAsync<JsonElement>($"/groups/{group}/members");
        members.EnumerateArray().Select(m => (m.GetProperty("deviceId").GetGuid(), m.GetProperty("role").GetString()))
            .Should().BeEquivalentTo(new[] { (phone.DeviceId, "admin"), (member.DeviceId, "member") });

        // Linked again and nothing in flight: the companion is the admin, and
        // the topic names the IDENTITY that was authorized.
        await Relink();
        var topic = await asWeb.PutAsJsonAsync($"/groups/{group}/topic", new { });
        topic.StatusCode.Should().Be(HttpStatusCode.OK);
        (await topic.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("updatedBy").GetGuid().Should().Be(phone.DeviceId);
    }

    // ----- review 5 of 1.5.0: admin settings writes take the role lock before the admin check -----

    [Fact]
    public async Task An_admin_demoted_while_its_settings_write_waits_changes_nothing()
    {
        var second = await RegisterAndAuthenticateAsync();
        var group = await CreateGroupAsync(second.DeviceId);
        (await Client.PutAsJsonAsync($"/groups/{group}/members/{second.DeviceId}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var asSecond = As(second.Token);

        // A role change in flight holds the group row; it demotes the
        // caller and commits while the caller's request waits for the row.
        async Task<HttpResponseMessage> WhileDemotedAsync(Func<Task<HttpResponseMessage>> request)
        {
            using var scope = Factory.Services.CreateScope();
            var writer = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await using var tx = await writer.Database.BeginTransactionAsync();
            await writer.Database.ExecuteSqlInterpolatedAsync(
                $"SELECT 1 FROM \"Groups\" WHERE \"GroupId\" = {group} FOR UPDATE");
            var pending = request();
            var deadline = DateTime.UtcNow.AddSeconds(30);
            while (true)
            {
                using var probeScope = Factory.Services.CreateScope();
                var probe = probeScope.ServiceProvider.GetRequiredService<AppDbContext>();
                if (await probe.Database.SqlQuery<int>(
                        $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                        .SingleAsync() > 0) break;
                pending.IsCompleted.Should().BeFalse("the request must wait for the role lock before it is authorized");
                DateTime.UtcNow.Should().BeBefore(deadline);
                await Task.Delay(20);
            }
            await writer.GroupMembers.Where(m => m.GroupId == group && m.DeviceId == second.DeviceId)
                .ExecuteUpdateAsync(u => u.SetProperty(m => m.Role, "member"));
            await tx.CommitAsync();
            return await pending;
        }
        async Task PromoteAsync()
        {
            using var scope = Factory.Services.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.GroupMembers.Where(m => m.GroupId == group && m.DeviceId == second.DeviceId)
                .ExecuteUpdateAsync(u => u.SetProperty(m => m.Role, "admin"));
        }

        (await WhileDemotedAsync(() => asSecond.PutAsJsonAsync($"/groups/{group}/topic", new { })))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        await PromoteAsync();
        (await WhileDemotedAsync(() => asSecond.PutAsJsonAsync($"/groups/{group}/bot-talk", new { mode = "all" })))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);

        var info = await Client.GetFromJsonAsync<JsonElement>($"/groups/{group}");
        (info.TryGetProperty("topic", out var topic) && topic.ValueKind != JsonValueKind.Null).Should().BeFalse();
        info.GetProperty("botTalk").GetProperty("mode").GetString().Should().Be("off");

        // Still an admin and nothing in flight: both go through.
        await PromoteAsync();
        (await asSecond.PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await asSecond.PutAsJsonAsync($"/groups/{group}/bot-talk", new { mode = "all" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
    }
}
