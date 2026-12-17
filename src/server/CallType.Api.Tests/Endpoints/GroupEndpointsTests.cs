using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.Extensions.DependencyInjection;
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

    [Fact]
    public async Task A_member_row_from_before_identity_rows_keeps_its_admin_rights()
    {
        // Until 1.5.0 POST /groups stored ids as supplied, and a device could
        // be linked as a companion after it became a group admin.
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        var created = await As(web.Token).PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { other.DeviceId } });
        var group = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        await LinkAsync(phone.DeviceId, web.DeviceId);

        (await As(web.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.OK);
        // Its primary holds no row and gains nothing from the companion's.
        (await As(phone.Token).PutAsJsonAsync($"/groups/{group}/topic", new { })).StatusCode.Should().Be(HttpStatusCode.Forbidden);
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
}
