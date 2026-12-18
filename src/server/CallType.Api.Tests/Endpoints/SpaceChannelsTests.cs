// ---------------------------------------------------------------------------
// SpaceChannelsTests.cs - A9-A11, A13 and the old group endpoints on channels (S04)
// ---------------------------------------------------------------------------
// Channel creation (also by a plain member, AC-A19), listing rules for
// private channels, archive and delete, the move of a standalone group
// (AC-A12, including a companion member row), and the group endpoints that
// must not bypass the space role model on a channel (AC-A18).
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
using Npgsql;

namespace CallType.Api.Tests.Endpoints;

public class SpaceChannelsTests : SpaceTestBase
{
    [Fact]
    public async Task Open_channel_takes_every_human_and_the_listed_bots_private_only_the_listed()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var b = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { a, b, bot }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);

        var open = await CreateChannelAsync(a.Http, space.SpaceId, "open", bots: null);
        var openWithBot = await CreateChannelAsync(owner.Http, space.SpaceId, "open", bots: [bot.Id]);
        var priv = await CreateChannelAsync(a.Http, space.SpaceId, "private", [b.Id]);

        (await ChannelMembersAsync(open)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { owner.Id, a.Id, b.Id });
        (await ChannelMembersAsync(openWithBot)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { owner.Id, a.Id, b.Id, bot.Id });
        (await ChannelMembersAsync(priv)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { a.Id, b.Id });
        // Derived roles: creator and the owner manage the open channel, the creator the private one.
        (await ChannelMembersAsync(open)).Where(m => m.Role == "admin").Select(m => m.DeviceId)
            .Should().BeEquivalentTo(new[] { owner.Id, a.Id });
        (await ChannelMembersAsync(priv)).Where(m => m.Role == "admin").Select(m => m.DeviceId).Should().Equal(a.Id);
        var row = (await GroupRowAsync(priv))!;
        row.KeyEpoch.Should().Be(1);
        row.Visibility.Should().Be("private");
        (await GroupRowAsync(open))!.KeyEpoch.Should().Be(0);
        var blob = await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking().SingleAsync(x => x.ScopeId == open));
        blob.AuthorRole.Should().Be("manager", "a plain member writes the channel name as its manager");

        var view = ChannelOf(await GetSpaceAsync(b.Http, space.SpaceId), priv);
        view.GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(1);
        view.GetProperty("key").GetProperty("signerRole").GetString().Should().Be("manager");
    }

    /// <summary>AC-A19 (server part).</summary>
    [Fact]
    public async Task Plain_member_creates_a_named_channel_only_when_allowed_and_a_later_joiner_sees_it()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);

        var byMember = await CreateChannelAsync(member.Http, space.SpaceId, "open");
        var byBot = await CreateChannelAsync(bot.Http, space.SpaceId, "open");
        (await ChannelMembersAsync(byBot)).Single(m => m.DeviceId == bot.Id).Role.Should().Be("admin",
            "a bot creator is the manager of its channel like a human creator");

        var late = await DeviceAsync();
        await AddMemberAsync(owner.Http, space.SpaceId, late.Id);
        var lateView = await GetSpaceAsync(late.Http, space.SpaceId);
        ChannelOf(lateView, byMember).GetProperty("state").GetProperty("version").GetInt64().Should().Be(1);
        ChannelOf(lateView, byMember).GetProperty("isMember").GetBoolean().Should().BeTrue();

        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { membersCanCreateChannels = false }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await PostChannelAsync(member.Http, space.SpaceId, Guid.NewGuid(), "open"),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PostChannelAsync(bot.Http, space.SpaceId, Guid.NewGuid(), "open"),
            HttpStatusCode.Forbidden, "not_allowed");
        (await PostChannelAsync(owner.Http, space.SpaceId, Guid.NewGuid(), "open")).StatusCode.Should().Be(HttpStatusCode.Created);
    }

    [Fact]
    public async Task Create_channel_errors()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var outsider = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var companion = await DeviceAsync();
        await LinkAsync(owner.Id, companion.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var url = $"/spaces/{space.SpaceId}/channels";

        await ShouldBeErrorAsync(await PostChannelAsync(owner.Http, space.SpaceId, Guid.NewGuid(), "private", [outsider.Id]),
            HttpStatusCode.BadRequest, "not_a_space_member");
        await ShouldBeErrorAsync(await PostChannelAsync(owner.Http, space.SpaceId, space.DefaultChannelId, "open"),
            HttpStatusCode.Conflict, "channel_exists");
        await ShouldBeErrorAsync(await PostChannelAsync(owner.Http, space.SpaceId, Guid.NewGuid(), "secret"),
            HttpStatusCode.BadRequest, "invalid_visibility");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, new { groupId = Guid.NewGuid(), visibility = "private", state = SealedName("x") }),
            HttpStatusCode.BadRequest, "invalid_key");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, new { groupId = Guid.NewGuid(), visibility = "open" }),
            HttpStatusCode.BadRequest, "invalid_blob");
        await ShouldBeErrorAsync(await bot.Http.PostAsJsonAsync(url, new { groupId = Guid.NewGuid(), visibility = "open", state = SealedName("x"), botDeviceIds = new[] { bot.Id } }),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PostChannelAsync(outsider.Http, space.SpaceId, Guid.NewGuid(), "open"),
            HttpStatusCode.NotFound, "space_not_found");

        // Open channel while the space key is pending: nothing new under the old key.
        await WithDbAsync(async db => (await db.Spaces.SingleAsync(s => s.SpaceId == space.SpaceId)).RekeyPending = true);
        await ShouldBeErrorAsync(await PostChannelAsync(owner.Http, space.SpaceId, Guid.NewGuid(), "open"),
            HttpStatusCode.Conflict, "rekey_pending");
        (await PostChannelAsync(owner.Http, space.SpaceId, Guid.NewGuid(), "private")).StatusCode.Should().Be(HttpStatusCode.Created);
    }

    /// <summary>
    /// Spec 2026-12-17-any-device-management C1: a companion creates and
    /// moves with its identity's rights, but it seals the state and signs
    /// the key with ITS OWN device key. Clients verify both against the
    /// recorded author, so that must be the companion, never its primary.
    /// </summary>
    [Fact]
    public async Task Channel_created_or_moved_by_a_companion_records_the_signing_device()
    {
        var owner = await DeviceAsync();
        var web = await DeviceAsync();
        var a = await DeviceAsync();
        await LinkAsync(owner.Id, web.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);

        async Task ShouldBeAuthoredByWebAsync(Guid channel)
        {
            (await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking()
                    .SingleAsync(b => b.ScopeId == channel && b.Kind == SpaceBlob.KindState)))
                .UpdatedBy.Should().Be(web.Id);
            (await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking()
                    .SingleAsync(k => k.ScopeId == channel && k.Epoch == 1)))
                .SignerDeviceId.Should().Be(web.Id);
            // Membership and "created by" stay the identity.
            (await QueryDbAsync(db => db.GroupMembers.Where(m => m.GroupId == channel).Select(m => m.DeviceId).ToListAsync()))
                .Should().Contain(owner.Id).And.NotContain(web.Id);
        }

        var created = Guid.NewGuid();
        (await PostChannelAsync(web.Http, space.SpaceId, created, "private", [a.Id]))
            .StatusCode.Should().Be(HttpStatusCode.Created);
        await ShouldBeAuthoredByWebAsync(created);
        (await QueryDbAsync(db => db.Groups.AsNoTracking().SingleAsync(g => g.GroupId == created)))
            .CreatedBy.Should().Be(owner.Id);
        // The API answers the same author to the other members.
        var dto = await a.Http.GetFromJsonAsync<JsonElement>($"/spaces/{space.SpaceId}");
        dto.GetRawText().Should().Contain(web.Id.ToString());

        var group = await CreateGroupAsync(owner.Http, a.Id);
        (await MoveAsync(web.Http, group, space.SpaceId)).StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeAuthoredByWebAsync(group);
    }

    [Fact]
    public async Task Channel_limit_is_fifty_not_archived()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await WithDbAsync(db =>
        {
            for (var i = 0; i < 49; i++)
                db.Groups.Add(new Group { GroupId = Guid.NewGuid(), CreatedBy = owner.Id, CreatedAt = DateTimeOffset.UtcNow, SpaceId = space.SpaceId, Visibility = "private" });
            return Task.CompletedTask;
        });
        await ShouldBeErrorAsync(await PostChannelAsync(owner.Http, space.SpaceId, Guid.NewGuid(), "open"),
            HttpStatusCode.Conflict, "channel_limit");
    }

    [Fact]
    public async Task Archive_delete_and_their_permissions()
    {
        var owner = await DeviceAsync();
        var manager = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, manager.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var channel = await CreateChannelAsync(manager.Http, space.SpaceId, "open");
        var url = $"/spaces/{space.SpaceId}/channels/{channel}";

        await ShouldBeErrorAsync(await member.Http.PatchAsJsonAsync(url, new { archived = true }), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await manager.Http.PatchAsJsonAsync(url, new { }), HttpStatusCode.BadRequest, "invalid_request");
        var archived = await manager.Http.PatchAsJsonAsync(url, new { archived = true });
        archived.StatusCode.Should().Be(HttpStatusCode.OK);
        (await archived.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("archived").GetBoolean().Should().BeTrue();

        // Archived = read only, in every group send path.
        await using var hub = Hub(member.Token);
        await hub.StartAsync();
        var targets = new[] { owner.Id, manager.Id };
        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupFanout", channel, Guid.NewGuid(), targets,
                targets.ToDictionary(t => t, _ => Payload)))
            .Should().ThrowAsync<HubException>().WithMessage("*channel_archived*");
        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupMessage", channel, Guid.NewGuid(),
                targets.ToDictionary(t => t, _ => Payload)))
            .Should().ThrowAsync<HubException>().WithMessage("*channel_archived*");
        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupFanoutSilent", channel, Guid.NewGuid(), targets,
                targets.ToDictionary(t => t, _ => Payload)))
            .Should().ThrowAsync<HubException>().WithMessage("*channel_archived*");

        (await manager.Http.PatchAsJsonAsync(url, new { archived = false })).StatusCode.Should().Be(HttpStatusCode.OK);
        await hub.InvokeAsync("SendReliableGroupFanout", channel, Guid.NewGuid(), targets, targets.ToDictionary(t => t, _ => Payload));

        await ShouldBeErrorAsync(await member.Http.DeleteAsync(url), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/channels/{space.DefaultChannelId}"),
            HttpStatusCode.Conflict, "default_channel");
        await ShouldBeErrorAsync(await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/channels/{Guid.NewGuid()}"),
            HttpStatusCode.NotFound, "channel_not_found");
        (await manager.Http.DeleteAsync(url)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await GroupRowAsync(channel)).Should().BeNull();
        (await QueryDbAsync(db => db.SpaceBlobs.AnyAsync(b => b.ScopeId == channel))).Should().BeFalse();
    }

    [Fact]
    public async Task Owner_manages_a_private_channel_it_is_not_in_but_others_cannot_see_it()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var b = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, b.Id);
        var priv = await CreateChannelAsync(a.Http, space.SpaceId, "private");

        var ownerView = ChannelOf(await GetSpaceAsync(owner.Http, space.SpaceId), priv);
        ownerView.GetProperty("isMember").GetBoolean().Should().BeFalse();
        ownerView.GetProperty("state").ValueKind.Should().Be(JsonValueKind.Null);
        ownerView.GetProperty("key").ValueKind.Should().Be(JsonValueKind.Null);
        ownerView.GetProperty("managers").EnumerateArray().Select(x => x.GetGuid()).Should().Equal(a.Id);
        ListsChannel(await GetSpaceAsync(b.Http, space.SpaceId), priv).Should().BeFalse();
        await ShouldBeErrorAsync(await b.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}/channels/{priv}", new { archived = true }),
            HttpStatusCode.NotFound, "channel_not_found");

        // Owner adds b although it is not a member itself.
        (await owner.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = b.Id })).StatusCode.Should().Be(HttpStatusCode.OK);
        ListsChannel(await GetSpaceAsync(b.Http, space.SpaceId), priv).Should().BeTrue();
    }

    // -----------------------------------------------------------------------
    // Old group endpoints on a channel (AC-A18)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Role_endpoint_answers_derived_role_on_a_channel()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var outsider = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/groups/{space.DefaultChannelId}/members/{member.Id}/role",
            new { role = "admin" }), HttpStatusCode.Conflict, "derived_role");
        (await outsider.Http.PutAsJsonAsync($"/groups/{space.DefaultChannelId}/members/{member.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await ChannelMembersAsync(space.DefaultChannelId)).Single(m => m.DeviceId == member.Id).Role.Should().Be("member");
    }

    [Fact]
    public async Task Role_endpoint_answers_a_hidden_private_channel_like_an_unknown_group()
    {
        var owner = await DeviceAsync();
        var creator = await DeviceAsync();
        var outside = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, creator.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, outside.Id);
        var priv = await CreateChannelAsync(creator.Http, space.SpaceId, "private");
        var url = $"/groups/{priv}/members/{creator.Id}/role";

        // A space member who cannot list it learns nothing (same 404 as a random id).
        (await outside.Http.PutAsJsonAsync(url, new { role = "admin" })).StatusCode.Should().Be(HttpStatusCode.NotFound);
        (await outside.Http.PutAsJsonAsync($"/groups/{Guid.NewGuid()}/members/{creator.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.NotFound);
        // Its members and the owner (who sees it listed) get the derived_role answer.
        await ShouldBeErrorAsync(await creator.Http.PutAsJsonAsync(url, new { role = "admin" }), HttpStatusCode.Conflict, "derived_role");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(url, new { role = "admin" }), HttpStatusCode.Conflict, "derived_role");
    }

    [Fact]
    public async Task Bot_member_cannot_bring_bots_or_members_through_any_route()
    {
        var owner = await DeviceAsync();
        var human = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var otherBot = await DeviceAsync(isBot: true);
        var botCompanion = await DeviceAsync(isBot: true);
        await LinkAsync(otherBot.Id, botCompanion.Id);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { human, bot, otherBot }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);

        // A9: another bot in memberDeviceIds (also named by a companion id) is refused like in botDeviceIds.
        await ShouldBeErrorAsync(await PostChannelAsync(bot.Http, space.SpaceId, Guid.NewGuid(), "private", [otherBot.Id]),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PostChannelAsync(bot.Http, space.SpaceId, Guid.NewGuid(), "private", [botCompanion.Id]),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PostChannelAsync(bot.Http, space.SpaceId, Guid.NewGuid(), "open", [otherBot.Id]),
            HttpStatusCode.Forbidden, "not_allowed");

        // Its own channel with a human is fine; adding later through the old route is not.
        var priv = await CreateChannelAsync(bot.Http, space.SpaceId, "private", [human.Id]);
        (await ChannelMembersAsync(priv)).Single(m => m.DeviceId == bot.Id).Role.Should().Be("admin");
        await ShouldBeErrorAsync(await bot.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = otherBot.Id }),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await bot.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = owner.Id }),
            HttpStatusCode.Forbidden, "not_allowed");
        (await ChannelMembersAsync(priv)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { bot.Id, human.Id });
        // A human manager still adds the bot.
        (await owner.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = otherBot.Id })).StatusCode
            .Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Open_channel_create_checks_the_optional_key_epoch_under_the_lock()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var url = $"/spaces/{space.SpaceId}/channels";
        object Body(string visibility, int? keyEpoch) => new
        {
            groupId = Guid.NewGuid(), visibility, state = SealedName("c"), keyEpoch,
            key = visibility == "private" ? KeyProof() : null
        };

        (await owner.Http.PostAsJsonAsync(url, Body("open", 1))).StatusCode.Should().Be(HttpStatusCode.Created);
        await RotateAsync(owner.Http, space.SpaceId, space.SpaceId, 2);

        var response = await owner.Http.PostAsJsonAsync(url, Body("open", 1));
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "stale_key_epoch");
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("keyEpoch").GetInt32().Should().Be(2);
        (await owner.Http.PostAsJsonAsync(url, Body("open", 2))).StatusCode.Should().Be(HttpStatusCode.Created);
        // Absent = old clients; private channels have their own key and ignore it.
        (await owner.Http.PostAsJsonAsync(url, Body("open", null))).StatusCode.Should().Be(HttpStatusCode.Created);
        (await owner.Http.PostAsJsonAsync(url, Body("private", 1))).StatusCode.Should().Be(HttpStatusCode.Created);
    }

    [Fact]
    public async Task Group_add_and_remove_on_an_open_channel()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var outsider = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var channel = space.DefaultChannelId;

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/groups/{channel}/members", new { deviceId = outsider.Id }),
            HttpStatusCode.Conflict, "not_a_space_member");
        await ShouldBeErrorAsync(await owner.Http.DeleteAsync($"/groups/{channel}/members/{member.Id}"),
            HttpStatusCode.Conflict, "open_channel");
        await ShouldBeErrorAsync(await member.Http.DeleteAsync($"/groups/{channel}/members/{member.Id}"),
            HttpStatusCode.Conflict, "open_channel");
        (await member.Http.PutAsJsonAsync($"/groups/{channel}/members", new { deviceId = bot.Id }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden, "only a manager, the owner or an admin adds a bot");

        (await owner.Http.PutAsJsonAsync($"/groups/{channel}/members", new { deviceId = bot.Id })).StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/groups/{channel}/members", new { deviceId = bot.Id }),
            HttpStatusCode.Conflict, "already_member");
        var version = (await SpaceRowAsync(space.SpaceId)).MemberVersion;
        (await owner.Http.DeleteAsync($"/groups/{channel}/members/{bot.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        var row = await SpaceRowAsync(space.SpaceId);
        row.MemberVersion.Should().Be(version + 1);
        row.RekeyPending.Should().BeFalse("a bot leaving an open channel stays a space member with the space key");
    }

    /// <summary>
    /// Owner report 2026-12-15 (spec 2026-12-15-mentions-and-channel-members
    /// R1 and R2): a bot added to the SPACE is in no channel (decision D11),
    /// so channel messages never reach it and it cannot read the channel's
    /// bot-talk setting. After PUT /groups/{id}/members it is a recipient of
    /// the channel fan-out and reads "reply without mention" like in a group.
    /// </summary>
    [Fact]
    public async Task A_bot_of_the_space_gets_channel_messages_and_bot_talk_only_after_it_is_added_to_the_channel()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var channel = space.DefaultChannelId;
        Task<List<Guid>> QueuedFor(Guid messageId) => QueryDbAsync(db =>
            db.QueuedMessages.Where(m => m.MessageId == messageId).Select(m => m.RecipientId).ToListAsync());

        (await bot.Http.GetAsync($"/groups/{channel}")).StatusCode.Should().Be(HttpStatusCode.Forbidden,
            "the space row alone makes a bot a member of no channel");
        await using var hub = Hub(owner.Token);
        await hub.StartAsync();
        var before = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", channel, before, new[] { member.Id },
            new Dictionary<Guid, string> { [member.Id] = Payload });
        (await QueuedFor(before)).Should().Equal(member.Id);

        await using var botHub = Hub(bot.Token);
        var hints = new List<Guid>();
        botHub.On<JsonElement>("GroupChanged", e => { lock (hints) hints.Add(e.GetProperty("groupId").GetGuid()); });
        await botHub.StartAsync();
        await botHub.InvokeAsync("RequestPendingMessages");

        (await owner.Http.PutAsJsonAsync($"/groups/{channel}/members", new { deviceId = bot.Id }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        // Bot talk on a channel: the channel's managers (here the owner), nobody else.
        (await member.Http.PutAsJsonAsync($"/groups/{channel}/bot-talk", new { mode = "off", replyWithoutMention = true }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        var set = await owner.Http.PutAsJsonAsync($"/groups/{channel}/bot-talk", new { mode = "off", replyWithoutMention = true });
        set.StatusCode.Should().Be(HttpStatusCode.OK, await set.Content.ReadAsStringAsync());

        var seen = await bot.Http.GetFromJsonAsync<JsonElement>($"/groups/{channel}");
        seen.GetProperty("botTalk").GetProperty("replyWithoutMention").GetBoolean().Should().BeTrue();
        seen.GetProperty("space").GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        seen.GetProperty("space").GetProperty("visibility").GetString().Should().Be("open");
        // The bot tells people from bots by this list ("a human member needs no mention").
        var roster = await bot.Http.GetFromJsonAsync<JsonElement>($"/groups/{channel}/members");
        roster.EnumerateArray().Single(m => m.GetProperty("deviceId").GetGuid() == owner.Id)
            .GetProperty("isBot").GetBoolean().Should().BeFalse();
        // The hint that makes a running bot drop its cached setting.
        for (var i = 0; i < 50 && hints.Count < 2; i++) await Task.Delay(100);
        lock (hints) hints.Should().Contain(channel);

        var after = Guid.NewGuid();
        var targets = new[] { member.Id, bot.Id };
        await hub.InvokeAsync("SendReliableGroupFanout", channel, after, targets,
            targets.ToDictionary(id => id, _ => Payload));
        (await QueuedFor(after)).Should().BeEquivalentTo(targets);
    }

    /// <summary>
    /// Spec 2026-12-15-mentions-and-channel-members R2: the creator of a
    /// private channel (a plain space member, its manager) adds people and
    /// bots of the space; so do the owner and admins without being in it.
    /// </summary>
    [Fact]
    public async Task Private_channel_manager_adds_people_and_bots_of_the_space()
    {
        var owner = await DeviceAsync();
        var creator = await DeviceAsync();
        var human = await DeviceAsync();
        var other = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var outsider = await DeviceAsync();
        var companion = await DeviceAsync();
        await LinkAsync(creator.Id, companion.Id);
        var humanWeb = await DeviceAsync();
        await LinkAsync(human.Id, humanWeb.Id);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { creator, human, other, bot }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        var priv = await CreateChannelAsync(creator.Http, space.SpaceId, "private");
        var version = (await SpaceRowAsync(space.SpaceId)).MemberVersion;

        // Named by a linked device: the identity is added, and the answer
        // says which (the caller sends the channel key to that identity).
        var added = await creator.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = humanWeb.Id });
        added.StatusCode.Should().Be(HttpStatusCode.OK);
        (await added.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("deviceId").GetGuid().Should().Be(human.Id);
        (await creator.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = bot.Id }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await ChannelMembersAsync(priv)).Select(m => m.DeviceId)
            .Should().BeEquivalentTo(new[] { creator.Id, human.Id, bot.Id });
        (await SpaceRowAsync(space.SpaceId)).MemberVersion.Should().Be(version + 2);

        // The new member lists the channel with its key record.
        var seen = ChannelOf(await GetSpaceAsync(human.Http, space.SpaceId), priv);
        seen.GetProperty("isMember").GetBoolean().Should().BeTrue();
        seen.GetProperty("key").ValueKind.Should().Be(JsonValueKind.Object);
        ChannelOf(await GetSpaceAsync(bot.Http, space.SpaceId), priv).GetProperty("isMember").GetBoolean().Should().BeTrue();

        (await human.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = other.Id }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden, "a member of the channel is not its manager");
        await ShouldBeErrorAsync(await creator.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = outsider.Id }),
            HttpStatusCode.Conflict, "not_a_space_member");
        await ShouldBeErrorAsync(await creator.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = human.Id }),
            HttpStatusCode.Conflict, "already_member");
        // The owner is not in the channel and still manages its members.
        (await owner.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = other.Id }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        // Removing a bot from a private channel: it held the channel key.
        (await creator.Http.DeleteAsync($"/groups/{priv}/members/{bot.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await GroupRowAsync(priv))!.RekeyPending.Should().BeTrue();
        (await ChannelMembersAsync(priv)).Select(m => m.DeviceId)
            .Should().BeEquivalentTo(new[] { creator.Id, human.Id, other.Id });
    }

    [Fact]
    public async Task Group_remove_on_a_private_channel_sets_pending_and_promotes()
    {
        var owner = await DeviceAsync();
        var creator = await DeviceAsync();
        var other = await DeviceAsync();
        var companion = await DeviceAsync();
        await LinkAsync(other.Id, companion.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, creator.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, other.Id);
        var priv = await CreateChannelAsync(creator.Http, space.SpaceId, "private", [other.Id]);

        (await other.Http.DeleteAsync($"/groups/{priv}/members/{creator.Id}")).StatusCode.Should().Be(HttpStatusCode.Forbidden);

        (await creator.Http.DeleteAsync($"/groups/{priv}/members/{creator.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);

        var group = (await GroupRowAsync(priv))!;
        group.RekeyPending.Should().BeTrue();
        group.CreatedBy.Should().Be(other.Id);
        (await ChannelMembersAsync(priv)).Single().Role.Should().Be("admin");
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeFalse("only the channel key is affected");
    }

    // -----------------------------------------------------------------------
    // A13 move of a standalone group (AC-A12)
    // -----------------------------------------------------------------------

    private static Task<HttpResponseMessage> MoveAsync(HttpClient who, Guid groupId, Guid spaceId) =>
        who.PutAsJsonAsync($"/groups/{groupId}/space", new { spaceId, key = KeyProof(), state = SealedName("moved") });

    private static async Task<Guid> CreateGroupAsync(HttpClient admin, params Guid[] members)
    {
        var response = await admin.PostAsJsonAsync("/groups", new { memberDeviceIds = members });
        response.StatusCode.Should().Be(HttpStatusCode.Created);
        return (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
    }

    [Fact]
    public async Task Move_turns_a_group_into_a_private_channel_with_the_same_members_and_id()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var b = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, b.Id);
        var group = await CreateGroupAsync(a.Http, b.Id, owner.Id);
        // b was promoted to group admin before the move.
        (await a.Http.PutAsJsonAsync($"/groups/{group}/members/{b.Id}/role", new { role = "admin" })).StatusCode.Should().Be(HttpStatusCode.OK);

        var response = await MoveAsync(a.Http, group, space.SpaceId);
        await ShouldBeErrorAsync(response, HttpStatusCode.Forbidden, "not_allowed");
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{a.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        response = await MoveAsync(a.Http, group, space.SpaceId);

        response.StatusCode.Should().Be(HttpStatusCode.OK, await response.Content.ReadAsStringAsync());
        var channel = await response.Content.ReadFromJsonAsync<JsonElement>();
        channel.GetProperty("groupId").GetGuid().Should().Be(group);
        channel.GetProperty("visibility").GetString().Should().Be("private");
        channel.GetProperty("keyEpoch").GetInt32().Should().Be(1);
        var members = await ChannelMembersAsync(group);
        members.Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { a.Id, b.Id, owner.Id });
        members.Single(m => m.DeviceId == b.Id).Role.Should().Be("member", "an old group admin keeps no authority outside the space roles");
        members.Single(m => m.DeviceId == a.Id).Role.Should().Be("admin");
        members.Single(m => m.DeviceId == owner.Id).Role.Should().Be("admin");
        (await a.Http.GetFromJsonAsync<JsonElement>($"/groups/{group}")).GetProperty("space").GetProperty("visibility")
            .GetString().Should().Be("private");

        await ShouldBeErrorAsync(await MoveAsync(a.Http, group, space.SpaceId), HttpStatusCode.Conflict, "already_in_space");
    }

    [Fact]
    public async Task Move_refusals()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var outsider = await DeviceAsync();
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        await LinkAsync(phone.Id, web.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, phone.Id);

        var withOutsider = await CreateGroupAsync(owner.Http, a.Id, outsider.Id);
        var response = await MoveAsync(owner.Http, withOutsider, space.SpaceId);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "members_not_in_space");
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("missing").GetInt32().Should().Be(1);

        // A row written before 1.5.0 may name a companion (POST /groups stored ids as
        // supplied; today it stores the identity), so the old row is seeded directly.
        var withCompanion = await CreateGroupAsync(owner.Http, a.Id);
        await WithDbAsync(async db =>
        {
            db.GroupMembers.Add(new GroupMember { GroupId = withCompanion, DeviceId = web.Id, Role = "member",
                JoinedAt = DateTimeOffset.UtcNow });
            await db.SaveChangesAsync();
        });
        response = await MoveAsync(owner.Http, withCompanion, space.SpaceId);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "non_primary_members");
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("count").GetInt32().Should().Be(1);
        // Remove the companion row and add the identity: the move then works.
        (await owner.Http.DeleteAsync($"/groups/{withCompanion}/members/{web.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await owner.Http.PutAsJsonAsync($"/groups/{withCompanion}/members", new { deviceId = phone.Id })).StatusCode.Should().Be(HttpStatusCode.OK);
        (await MoveAsync(owner.Http, withCompanion, space.SpaceId)).StatusCode.Should().Be(HttpStatusCode.OK);

        var business = await CreateGroupAsync(owner.Http, a.Id);
        await WithDbAsync(async db => (await db.Groups.SingleAsync(g => g.GroupId == business)).OrganizationId = Guid.NewGuid());
        await ShouldBeErrorAsync(await MoveAsync(owner.Http, business, space.SpaceId), HttpStatusCode.Conflict, "business_group");

        var notAdmin = await CreateGroupAsync(a.Http, owner.Id);
        await ShouldBeErrorAsync(await MoveAsync(owner.Http, notAdmin, space.SpaceId), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await MoveAsync(owner.Http, Guid.NewGuid(), space.SpaceId), HttpStatusCode.NotFound, "group_not_found");
        await ShouldBeErrorAsync(await MoveAsync(outsider.Http, withOutsider, space.SpaceId), HttpStatusCode.NotFound, "space_not_found");
        // Nothing of the refused moves was written.
        (await GroupRowAsync(withOutsider))!.SpaceId.Should().BeNull();
        (await QueryDbAsync(db => db.SpaceBlobs.AnyAsync(b => b.ScopeId == withOutsider))).Should().BeFalse();
    }

    /// <summary>
    /// A legacy add that passed the "standalone" classification must not
    /// write after A13 moved the group: the test holds the group row lock
    /// that A13 takes, lets the add queue behind it, moves the group while
    /// holding it and releases. The add must then follow the channel rules
    /// (the target is not a space member), not the standalone ones.
    /// </summary>
    [Fact]
    public async Task Legacy_add_waiting_on_a_move_rechecks_the_space_under_the_lock()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var outsider = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        var group = await CreateGroupAsync(owner.Http, a.Id);
        var connectionString = await QueryDbAsync(db => Task.FromResult(db.Database.GetConnectionString()!));

        await using var conn = new NpgsqlConnection(connectionString);
        await conn.OpenAsync();
        await using var tx = await conn.BeginTransactionAsync();
        await using (var lockCmd = new NpgsqlCommand("""SELECT 1 FROM "Groups" WHERE "GroupId" = @g FOR UPDATE""", conn, tx))
        {
            lockCmd.Parameters.AddWithValue("g", group);
            await lockCmd.ExecuteScalarAsync();
        }

        var add = owner.Http.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = outsider.Id });
        // Poll (no fixed sleep) until the request waits on the row lock.
        var deadline = DateTime.UtcNow.AddSeconds(15);
        while (true)
        {
            await using var probe = new NpgsqlConnection(connectionString);
            await probe.OpenAsync();
            await using var cmd = new NpgsqlCommand(
                "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'",
                probe);
            if ((long)(await cmd.ExecuteScalarAsync())! > 0) break;
            add.IsCompleted.Should().BeFalse("the add must queue behind the group row lock");
            DateTime.UtcNow.Should().BeBefore(deadline);
            await Task.Delay(20);
        }

        // The move as A13 writes it (the members are space members already).
        await using (var move = new NpgsqlCommand(
            """UPDATE "Groups" SET "SpaceId" = @s, "Visibility" = 'private', "KeyEpoch" = 1 WHERE "GroupId" = @g""", conn, tx))
        {
            move.Parameters.AddWithValue("s", space.SpaceId);
            move.Parameters.AddWithValue("g", group);
            await move.ExecuteNonQueryAsync();
        }
        await tx.CommitAsync();

        await ShouldBeErrorAsync(await add, HttpStatusCode.Conflict, "not_a_space_member");
        (await ChannelMembersAsync(group)).Should().NotContain(m => m.DeviceId == outsider.Id);
    }
}
