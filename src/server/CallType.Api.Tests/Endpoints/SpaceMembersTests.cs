// ---------------------------------------------------------------------------
// SpaceMembersTests.cs - A6-A8 of arch-spaces-channels.md (S04)
// ---------------------------------------------------------------------------
// Adding (humans enter every open channel, bots only the space), the bot
// roster every member sees (AC-A9, Buzz bug "bots not visible to all
// members"), removal cascade with manager promotion and RekeyPending
// (AC-A10, AC-A19), role changes and the ownership lock race.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.SignalR;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Models;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceMembersTests : SpaceTestBase
{
    [Fact]
    public async Task Added_human_enters_every_open_channel_and_a_bot_only_the_space()
    {
        var owner = await DeviceAsync();
        var human = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private");
        var before = (await SpaceRowAsync(space.SpaceId)).MemberVersion;

        var response = await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members", new { deviceId = human.Id });
        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("deviceId").GetGuid().Should().Be(human.Id);
        body.GetProperty("role").GetString().Should().Be("member");
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);

        (await ChannelMembersAsync(space.DefaultChannelId)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { owner.Id, human.Id });
        (await ChannelMembersAsync(open)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { owner.Id, human.Id });
        (await ChannelMembersAsync(priv)).Select(m => m.DeviceId).Should().Equal(owner.Id);
        (await ChannelMembersAsync(open)).Single(m => m.DeviceId == human.Id).Role.Should().Be("member");
        (await SpaceRowAsync(space.SpaceId)).MemberVersion.Should().Be(before + 2);

        var seen = await GetSpaceAsync(human.Http, space.SpaceId);
        seen.GetProperty("role").GetString().Should().Be("member");
        ListsChannel(seen, priv).Should().BeFalse("a private channel is listed only to its members, owner and admins");
        ChannelOf(seen, open).GetProperty("isMember").GetBoolean().Should().BeTrue();
        var botView = await GetSpaceAsync(bot.Http, space.SpaceId);
        ChannelOf(botView, open).GetProperty("isMember").GetBoolean().Should().BeFalse();
        ChannelOf(botView, open).GetProperty("state").ValueKind.Should().Be(JsonValueKind.Null);
    }

    [Fact]
    public async Task Add_errors()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var other = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var url = $"/spaces/{space.SpaceId}/members";

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(url, new { deviceId = member.Id }),
            HttpStatusCode.Conflict, "already_member");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(url, new { deviceId = Guid.NewGuid() }),
            HttpStatusCode.BadRequest, "device_not_found");
        await ShouldBeErrorAsync(await member.Http.PutAsJsonAsync(url, new { deviceId = other.Id }),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await other.Http.PutAsJsonAsync(url, new { deviceId = other.Id }),
            HttpStatusCode.NotFound, "space_not_found");
    }

    [Fact]
    public async Task Space_full_at_one_hundred_members()
    {
        var owner = await DeviceAsync();
        var newcomer = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        // 99 more member rows straight in the DB (the API path is covered above).
        await WithDbAsync(db =>
        {
            for (var i = 0; i < 99; i++)
            {
                var id = Guid.NewGuid();
                db.Devices.Add(new Device
                {
                    DeviceId = id, UserHandle = "CT-" + id.ToString("N")[..9].ToUpperInvariant(), IdentityKey = [1],
                    SignedPreKey = [2], DeviceSecretHash = new byte[32], CreatedAt = DateTimeOffset.UtcNow,
                    LastSeenAt = DateTimeOffset.UtcNow
                });
                db.SpaceMembers.Add(new SpaceMember { SpaceId = space.SpaceId, DeviceId = id, Role = "member", JoinedAt = DateTimeOffset.UtcNow });
            }
            return Task.CompletedTask;
        });

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members", new { deviceId = newcomer.Id }),
            HttpStatusCode.Conflict, "space_full");
    }

    [Fact]
    public async Task A_companion_id_is_added_as_its_identity()
    {
        var owner = await DeviceAsync();
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        await LinkAsync(phone.Id, web.Id);
        var space = await CreateSpaceAsync(owner.Http);

        await AddMemberAsync(owner.Http, space.SpaceId, web.Id);

        var rows = await QueryDbAsync(db => db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId).Select(m => m.DeviceId).ToListAsync());
        rows.Should().BeEquivalentTo(new[] { owner.Id, phone.Id });
        (await GetSpaceAsync(web.Http, space.SpaceId)).GetProperty("role").GetString().Should().Be("member");
    }

    /// <summary>AC-A9 and the Buzz regression "bots not visible to all members".</summary>
    [Fact]
    public async Task Every_member_also_a_later_joiner_and_a_companion_gets_the_same_bot_rows()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var aWeb = await DeviceAsync();
        await LinkAsync(a.Id, aWeb.Id);
        var botOne = await DeviceAsync(isBot: true);
        var botTwo = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, botOne.Id);
        var channel = await CreateChannelAsync(owner.Http, space.SpaceId, "open", bots: [botOne.Id]);
        await AddMemberAsync(owner.Http, space.SpaceId, botTwo.Id);
        var late = await DeviceAsync();
        await AddMemberAsync(owner.Http, space.SpaceId, late.Id);

        static string Roster(JsonElement space) => string.Join(";", space.GetProperty("members").EnumerateArray()
            .Where(m => m.GetProperty("isBot").GetBoolean())
            .Select(m => $"{m.GetProperty("deviceId")}|{m.GetProperty("role")}|{m.GetProperty("userHandle")}|{m.GetProperty("joinedAt")}"));
        static string ChannelBots(JsonElement space, Guid channel) =>
            string.Join(",", ChannelOf(space, channel).GetProperty("botDeviceIds").EnumerateArray().Select(b => b.GetGuid()));

        var views = new[]
        {
            await GetSpaceAsync(owner.Http, space.SpaceId), await GetSpaceAsync(a.Http, space.SpaceId),
            await GetSpaceAsync(aWeb.Http, space.SpaceId), await GetSpaceAsync(late.Http, space.SpaceId),
            await GetSpaceAsync(botTwo.Http, space.SpaceId)
        };
        Roster(views[0]).Split(';').Should().HaveCount(2);
        views.Select(Roster).Distinct().Should().ContainSingle();
        views.Select(v => ChannelBots(v, channel)).Distinct().Should().ContainSingle().Which.Should().Be(botOne.Id.ToString());
    }

    /// <summary>AC-A10: removal from the space removes the bot from every channel at once.</summary>
    [Fact]
    public async Task Removed_bot_leaves_every_channel_and_its_next_group_send_is_refused()
    {
        var owner = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var c1 = await CreateChannelAsync(owner.Http, space.SpaceId, "open", bots: [bot.Id]);
        var c2 = await CreateChannelAsync(owner.Http, space.SpaceId, "private", bots: [bot.Id]);
        (await owner.Http.PutAsJsonAsync($"/groups/{c1}/bot-talk", new { mode = "selected", allowedBotDeviceIds = new[] { bot.Id } }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{bot.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        (await ChannelMembersAsync(c1)).Should().NotContain(m => m.DeviceId == bot.Id);
        (await ChannelMembersAsync(c2)).Should().NotContain(m => m.DeviceId == bot.Id);
        (await GroupRowAsync(c1))!.BotTalk.AllowedBotDeviceIds.Should().BeEmpty();
        await using var hub = Hub(bot.Token);
        await hub.StartAsync();
        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupFanout", c1, Guid.NewGuid(),
                new[] { owner.Id }, new Dictionary<Guid, string> { [owner.Id] = Payload }))
            .Should().ThrowAsync<HubException>().WithMessage("*group members*");
    }

    [Fact]
    public async Task Removal_cascades_promotes_a_manager_and_sets_rekey_pending()
    {
        var owner = await DeviceAsync();
        var creator = await DeviceAsync();
        var older = await DeviceAsync();
        var newer = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { creator, older, newer }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        var priv = await CreateChannelAsync(creator.Http, space.SpaceId, "private", [older.Id]);
        (await creator.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = newer.Id })).StatusCode.Should().Be(HttpStatusCode.OK);
        var openByCreator = await CreateChannelAsync(creator.Http, space.SpaceId, "open");
        var version = (await SpaceRowAsync(space.SpaceId)).MemberVersion;

        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{creator.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        var row = await SpaceRowAsync(space.SpaceId);
        row.RekeyPending.Should().BeTrue();
        row.RekeyPendingSince.Should().NotBeNull();
        row.MemberVersion.Should().Be(version + 1);
        var channel = (await GroupRowAsync(priv))!;
        channel.RekeyPending.Should().BeTrue();
        channel.CreatedBy.Should().Be(older.Id, "the human with the oldest JoinedAt takes over");
        var members = await ChannelMembersAsync(priv);
        members.Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { older.Id, newer.Id });
        members.Single(m => m.DeviceId == older.Id).Role.Should().Be("admin");
        members.Single(m => m.DeviceId == newer.Id).Role.Should().Be("member");
        // The open channel keeps its managers (owner) and is not pending itself.
        (await GroupRowAsync(openByCreator))!.RekeyPending.Should().BeFalse();
        (await ChannelMembersAsync(openByCreator)).Should().NotContain(m => m.DeviceId == creator.Id);
        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == creator.Id))).Should().BeFalse();
        await ShouldBeErrorAsync(await creator.Http.GetAsync($"/spaces/{space.SpaceId}"), HttpStatusCode.NotFound, "space_not_found");
    }

    [Fact]
    public async Task Private_channel_without_a_human_is_archived()
    {
        var owner = await DeviceAsync();
        var creator = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, creator.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var priv = await CreateChannelAsync(creator.Http, space.SpaceId, "private");
        (await creator.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = bot.Id })).StatusCode.Should().Be(HttpStatusCode.OK);

        (await creator.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{creator.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        (await GroupRowAsync(priv))!.ArchivedAt.Should().NotBeNull();
        var ownerView = ChannelOf(await GetSpaceAsync(owner.Http, space.SpaceId), priv);
        ownerView.GetProperty("archived").GetBoolean().Should().BeTrue();
        ownerView.GetProperty("isMember").GetBoolean().Should().BeFalse();
        ownerView.GetProperty("state").ValueKind.Should().Be(JsonValueKind.Null);
        ownerView.GetProperty("key").ValueKind.Should().Be(JsonValueKind.Null);
    }

    [Fact]
    public async Task Remove_permissions_and_owner_must_transfer()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var admin2 = await DeviceAsync();
        var member = await DeviceAsync();
        var companion = await DeviceAsync();
        await LinkAsync(member.Id, companion.Id);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { admin, admin2, member }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        foreach (var d in new[] { admin, admin2 })
            (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{d.Id}/role", new { role = "admin" }))
                .StatusCode.Should().Be(HttpStatusCode.OK);
        var url = (Guid id) => $"/spaces/{space.SpaceId}/members/{id}";

        await ShouldBeErrorAsync(await admin.Http.DeleteAsync(url(owner.Id)), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await admin.Http.DeleteAsync(url(admin2.Id)), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await member.Http.DeleteAsync(url(admin.Id)), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await owner.Http.DeleteAsync(url(owner.Id)), HttpStatusCode.Conflict, "owner_must_transfer");
        // A companion has exactly its identity's role: a plain member's companion removes nobody.
        await ShouldBeErrorAsync(await companion.Http.DeleteAsync(url(admin.Id)), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await owner.Http.DeleteAsync(url(Guid.NewGuid())), HttpStatusCode.NotFound, "not_a_member");

        (await admin.Http.DeleteAsync(url(member.Id))).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await admin2.Http.DeleteAsync(url(admin2.Id))).StatusCode.Should().Be(HttpStatusCode.NoContent, "leaving is always allowed");
    }

    [Fact]
    public async Task Role_change_errors()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, admin.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var role = (Guid id) => $"/spaces/{space.SpaceId}/members/{id}/role";
        (await owner.Http.PutAsJsonAsync(role(admin.Id), new { role = "admin" })).StatusCode.Should().Be(HttpStatusCode.OK);

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(role(admin.Id), new { role = "boss" }), HttpStatusCode.BadRequest, "invalid_role");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(role(bot.Id), new { role = "admin" }), HttpStatusCode.BadRequest, "bot_cannot_be_admin");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(role(bot.Id), new { role = "owner" }), HttpStatusCode.BadRequest, "bot_cannot_be_admin");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(role(Guid.NewGuid()), new { role = "admin" }), HttpStatusCode.NotFound, "not_a_member");
        await ShouldBeErrorAsync(await admin.Http.PutAsJsonAsync(role(bot.Id), new { role = "member" }), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(role(owner.Id), new { role = "member" }), HttpStatusCode.Conflict, "owner_must_transfer");
    }

    [Fact]
    public async Task Promotion_and_demotion_rederive_channel_roles_and_demotion_sets_no_rekey()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var role = $"/spaces/{space.SpaceId}/members/{member.Id}/role";

        (await owner.Http.PutAsJsonAsync(role, new { role = "admin" })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await ChannelMembersAsync(space.DefaultChannelId)).Single(m => m.DeviceId == member.Id).Role.Should().Be("admin");

        (await owner.Http.PutAsJsonAsync(role, new { role = "member" })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await ChannelMembersAsync(space.DefaultChannelId)).Single(m => m.DeviceId == member.Id).Role.Should().Be("member");
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeFalse();
    }

    [Fact]
    public async Task Demotion_of_the_only_manager_of_a_private_channel_promotes_a_member()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var member = await DeviceAsync();
        var founder = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, admin.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        // A standalone group whose creator left before the move: after A13 the
        // space admin is its only manager, and not by the creator rule.
        var created = await founder.Http.PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { admin.Id, member.Id } });
        var group = (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        (await founder.Http.PutAsJsonAsync($"/groups/{group}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await founder.Http.DeleteAsync($"/groups/{group}/members/{founder.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await admin.Http.PutAsJsonAsync($"/groups/{group}/space",
            new { spaceId = space.SpaceId, key = KeyProof(), state = SealedName("moved") })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await ChannelMembersAsync(group)).Where(m => m.Role == "admin").Select(m => m.DeviceId)
            .Should().Equal(admin.Id);

        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "member" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        var managers = (await ChannelMembersAsync(group)).Where(m => m.Role == "admin").ToList();
        managers.Should().ContainSingle("a private channel is never left without a manager");
        (await GroupRowAsync(group))!.CreatedBy.Should().Be(managers.Single().DeviceId);
    }

    [Fact]
    public async Task Ownership_transfer_makes_the_caller_admin()
    {
        var owner = await DeviceAsync();
        var heir = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, heir.Id);

        var response = await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{heir.Id}/role", new { role = "owner" });

        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var view = await GetSpaceAsync(heir.Http, space.SpaceId);
        view.GetProperty("role").GetString().Should().Be("owner");
        view.GetProperty("members").EnumerateArray().Single(m => m.GetProperty("deviceId").GetGuid() == owner.Id)
            .GetProperty("role").GetString().Should().Be("admin");
        // The old owner may now leave.
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{owner.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
    }

    [Fact]
    public async Task Two_concurrent_transfers_leave_exactly_one_owner()
    {
        var owner = await DeviceAsync();
        var b = await DeviceAsync();
        var c = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, b.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, c.Id);

        var results = await Task.WhenAll(
            owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{b.Id}/role", new { role = "owner" }),
            owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{c.Id}/role", new { role = "owner" }));

        results.Count(r => r.StatusCode == HttpStatusCode.OK).Should().Be(1);
        results.Count(r => r.StatusCode == HttpStatusCode.Forbidden).Should().Be(1);
        (await QueryDbAsync(db => db.SpaceMembers.CountAsync(m => m.SpaceId == space.SpaceId && m.Role == "owner")))
            .Should().Be(1);
    }

    /// <summary>Review round 2: a transfer must not lift the target over the 20 owned spaces of A1.</summary>
    [Fact]
    public async Task Transfer_to_an_identity_at_the_owned_space_limit_is_refused()
    {
        var owner = await DeviceAsync();
        var heir = await DeviceAsync();
        for (var i = 0; i < CallType.Api.Services.ChannelMutationService.MaxOwnedSpaces; i++) await CreateSpaceAsync(heir.Http);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, heir.Id);

        await ShouldBeErrorAsync(
            await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{heir.Id}/role", new { role = "owner" }),
            HttpStatusCode.Conflict, "space_limit");
        (await QueryDbAsync(db => db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId && m.Role == "owner")
            .Select(m => m.DeviceId).SingleAsync())).Should().Be(owner.Id);
        // Admin is no ownership: still allowed.
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{heir.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
    }
}
