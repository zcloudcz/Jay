// ---------------------------------------------------------------------------
// SpaceAdmissionCapacityTests.cs - 3.4 capacity, 3.5 admission (S04)
// ---------------------------------------------------------------------------
// AC-A21: a join or add that would put two identities that may not talk
// (OrgCommunicationPolicy) into one channel is refused as a whole, with no
// row written. AC-A22: an add and a device link that would raise a channel
// above 256 devices answer 409 space_device_limit. AC-A3: a fan-out that
// omits a newly added member's devices fails with device_list_stale.
// Review 11 of 1.5.0, ordinary groups: the same cap (409 group_device_limit)
// at create, add and link; the add decides the business policy for the
// identities, uncached; a device whose group rows moved at its link may be
// left out of a fan-out by an app before 1.5.0 (no `idmove1`).
// Review 12: a link that would bring the identity into a group its
// organization policy forbids is refused; the migration skips a group the
// move would put over the cap.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.SignalR;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Endpoints;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceAdmissionCapacityTests : SpaceTestBase
{
    [Fact]
    public async Task Refused_pair_refuses_the_add_and_leaves_no_row()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var b = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        await EnrollStrictAsync(a.Id, b.Id);
        var version = (await SpaceRowAsync(space.SpaceId)).MemberVersion;

        // b may not talk to a, who is in every open channel: the whole add fails.
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members", new { deviceId = b.Id }),
            HttpStatusCode.Conflict, "business_conversation_required");

        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == b.Id))).Should().BeFalse();
        (await QueryDbAsync(db => db.GroupMembers.AnyAsync(m => m.DeviceId == b.Id))).Should().BeFalse();
        (await SpaceRowAsync(space.SpaceId)).MemberVersion.Should().Be(version);
        _ = open;
    }

    [Fact]
    public async Task Refused_pair_refuses_channel_create_and_group_add_and_a_later_policy_blocks_sends_only()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var c = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, c.Id);
        var withA = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [a.Id]);
        // The organization enrolls both AFTER they joined.
        await EnrollStrictAsync(a.Id, c.Id);

        var groupId = Guid.NewGuid();
        await ShouldBeErrorAsync(await PostChannelAsync(owner.Http, space.SpaceId, groupId, "private", [a.Id, c.Id]),
            HttpStatusCode.Conflict, "business_conversation_required");
        (await GroupRowAsync(groupId)).Should().BeNull();
        (await QueryDbAsync(db => db.SpaceBlobs.AnyAsync(b => b.ScopeId == groupId))).Should().BeFalse();

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/groups/{withA}/members", new { deviceId = c.Id }),
            HttpStatusCode.Conflict, "business_conversation_required");
        (await ChannelMembersAsync(withA)).Should().NotContain(m => m.DeviceId == c.Id);

        // A policy that changed later removes nobody: the hub refuses the affected sends.
        (await ChannelMembersAsync(space.DefaultChannelId)).Select(m => m.DeviceId).Should().Contain(new[] { a.Id, c.Id });
        await using var hub = Hub(a.Token);
        await hub.StartAsync();
        var targets = new[] { owner.Id, c.Id };
        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupFanout", space.DefaultChannelId, Guid.NewGuid(),
                targets, targets.ToDictionary(t => t, _ => Payload)))
            .Should().ThrowAsync<HubException>().WithMessage("*business_conversation_required*");
    }

    [Fact]
    public async Task Add_that_would_exceed_256_devices_in_a_channel_is_refused()
    {
        var owner = await DeviceAsync();
        var newcomer = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        await AddCompanionRowsAsync(owner.Id, 255); // owner identity = 256 devices

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members", new { deviceId = newcomer.Id }),
            HttpStatusCode.Conflict, "space_device_limit");
        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == newcomer.Id))).Should().BeFalse();

        // A bot entering a channel counts too (group endpoint path).
        var response = await owner.Http.PutAsJsonAsync($"/groups/{space.DefaultChannelId}/members", new { deviceId = bot.Id });
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "space_device_limit");
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        // The space row itself is fine for a bot: it enters no channel.
        (await GetSpaceAsync(owner.Http, space.SpaceId)).GetProperty("deviceCount").GetInt32().Should().Be(257);
    }

    [Fact]
    public async Task Device_link_that_would_exceed_256_devices_in_a_channel_is_refused()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddCompanionRowsAsync(owner.Id, 250); // 251 + member 1 = 252
        var companions = new List<Guid>();
        for (var i = 0; i < 5; i++) companions.Add((await DeviceAsync()).Id);
        var cache = Factory.Services.GetRequiredService<IMemoryCache>();
        foreach (var c in companions) cache.Set(DeviceListEndpoints.ConsentKey(c, member.Id), true);

        Task<HttpResponseMessage> PutListAsync(int version, IEnumerable<Guid> devices) =>
            member.Http.PutAsJsonAsync($"/devices/{member.Id}/device-list", new
            {
                payload = Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new
                {
                    primaryDeviceId = member.Id, version, devices = devices.Select(d => new { deviceId = d })
                }))),
                signature = Convert.ToBase64String(new byte[64])
            });

        var refused = await PutListAsync(1, companions);
        await ShouldBeErrorAsync(refused, HttpStatusCode.Conflict, "space_device_limit");
        (await refused.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        (await QueryDbAsync(db => db.DeviceLists.AnyAsync(l => l.PrimaryDeviceId == member.Id))).Should().BeFalse();

        // Four companions fit exactly (251 + 5 = 256).
        (await PutListAsync(1, companions.Take(4))).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await GetSpaceAsync(owner.Http, space.SpaceId)).GetProperty("channels")[0].GetProperty("deviceCount")
            .GetInt32().Should().Be(256);
    }

    /// <summary>AC-A3, with the A6 add (the join by link of S05 uses the same service call).</summary>
    [Fact]
    public async Task Fanout_omitting_a_new_member_fails_stale_and_succeeds_after_refresh()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var newcomer = await DeviceAsync();
        var newcomerWeb = await DeviceAsync();
        await LinkAsync(newcomer.Id, newcomerWeb.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await using var hub = Hub(a.Token);
        await hub.StartAsync();
        var before = new[] { owner.Id };
        await hub.InvokeAsync("SendReliableGroupFanout", space.DefaultChannelId, Guid.NewGuid(), before,
            before.ToDictionary(t => t, _ => Payload));

        await AddMemberAsync(owner.Http, space.SpaceId, newcomer.Id);

        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupFanout", space.DefaultChannelId, Guid.NewGuid(),
                before, before.ToDictionary(t => t, _ => Payload)))
            .Should().ThrowAsync<HubException>().WithMessage("*device_list_stale*");
        var after = new[] { owner.Id, newcomer.Id, newcomerWeb.Id };
        await hub.InvokeAsync("SendReliableGroupFanout", space.DefaultChannelId, Guid.NewGuid(), after,
            after.ToDictionary(t => t, _ => Payload));
    }

    private static Task<HttpResponseMessage> PutDeviceListAsync(TestDevice primary, int version, IEnumerable<Guid> devices) =>
        primary.Http.PutAsJsonAsync($"/devices/{primary.Id}/device-list", new
        {
            payload = Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new
            {
                primaryDeviceId = primary.Id, version, devices = devices.Select(d => new { deviceId = d })
            }))),
            signature = Convert.ToBase64String(new byte[64])
        });

    /// <summary>
    /// Review round 2: a device that is a space member on its own cannot be
    /// linked as a companion (its rows are keyed by its id, its requests
    /// would resolve to the new primary); it leaves first.
    /// </summary>
    [Fact]
    public async Task Device_with_its_own_space_membership_cannot_become_a_companion()
    {
        var owner = await DeviceAsync();
        var primary = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var cache = Factory.Services.GetRequiredService<IMemoryCache>();
        cache.Set(DeviceListEndpoints.ConsentKey(owner.Id, primary.Id), true);

        await ShouldBeErrorAsync(await PutDeviceListAsync(primary, 1, [owner.Id]),
            HttpStatusCode.Conflict, "companion_has_spaces");
        (await QueryDbAsync(db => db.DeviceLists.AnyAsync(l => l.PrimaryDeviceId == primary.Id))).Should().BeFalse();

        // After the space is gone the same link goes through.
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}")).IsSuccessStatusCode.Should().BeTrue();
        (await PutDeviceListAsync(primary, 1, [owner.Id])).StatusCode.Should().Be(HttpStatusCode.NoContent);
    }

    /// <summary>
    /// Review round 2: a FIRST admission and a device link of the same
    /// identity ran under different locks, so each could fit alone and both
    /// commit. With the shared identity lock at most one of them succeeds
    /// when together they exceed 256 devices in the default channel.
    /// </summary>
    [Fact]
    public async Task Concurrent_first_admission_and_device_link_never_exceed_256_together()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddCompanionRowsAsync(owner.Id, 250); // 251 devices in the default channel
        var companions = new List<Guid>();
        for (var i = 0; i < 5; i++) companions.Add((await DeviceAsync()).Id);
        var cache = Factory.Services.GetRequiredService<IMemoryCache>();
        foreach (var c in companions) cache.Set(DeviceListEndpoints.ConsentKey(c, member.Id), true);

        // Alone: the add fits (252), the link fits (no space yet). Together: 257.
        var add = owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members", new { deviceId = member.Id });
        var link = PutDeviceListAsync(member, 1, companions);
        var results = await Task.WhenAll(add, link);

        var added = results[0].IsSuccessStatusCode;
        var linked = results[1].IsSuccessStatusCode;
        (added && linked).Should().BeFalse("the two together exceed the fan-out cap");
        (added || linked).Should().BeTrue();
        if (added) await ShouldBeErrorAsync(results[1], HttpStatusCode.Conflict, "space_device_limit");
        else await ShouldBeErrorAsync(results[0], HttpStatusCode.Conflict, "space_device_limit");
    }

    // ----- review 11 of 1.5.0: ordinary groups -----

    private Task<HttpResponseMessage> PutListAsync(TestDevice primary, int version, params Guid[] companions)
    {
        var cache = Factory.Services.GetRequiredService<IMemoryCache>();
        foreach (var c in companions)
            cache.Set(DeviceListEndpoints.ConsentKey(c, primary.Id), true, TimeSpan.FromMinutes(10));
        return primary.Http.PutAsJsonAsync($"/devices/{primary.Id}/device-list", new
        {
            payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(new
            {
                primaryDeviceId = primary.Id, version, devices = companions.Select(d => new { deviceId = d })
            })),
            signature = Convert.ToBase64String(new byte[64])
        });
    }

    private static async Task<Guid> CreateGroupAsync(TestDevice creator, params Guid[] members)
    {
        var created = await creator.Http.PostAsJsonAsync("/groups", new { memberDeviceIds = members });
        created.StatusCode.Should().Be(HttpStatusCode.Created, await created.Content.ReadAsStringAsync());
        return (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
    }

    [Fact]
    public async Task Group_add_decides_the_business_policy_for_the_identity_not_from_a_decision_cached_before_the_link()
    {
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        var bob = await DeviceAsync();
        // The phone and Bob are employees of a strict organization; the web
        // device is still on its own and may talk to Bob.
        await EnrollStrictAsync(phone.Id, bob.Id);
        var group = await CreateGroupAsync(phone);
        // The allowance from before the link, as the cached check keeps it
        // (keyed by the RAW device pair, Business:PolicyCacheSeconds).
        var (low, high) = web.Id.CompareTo(bob.Id) <= 0 ? (web.Id, bob.Id) : (bob.Id, web.Id);
        Factory.Services.GetRequiredService<IMemoryCache>()
            .Set($"org-comm-policy:{low}:{high}", true, TimeSpan.FromMinutes(10));

        (await PutListAsync(phone, 1, web.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);

        // The web device acts for the phone's identity now.
        await ShouldBeErrorAsync(await web.Http.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = bob.Id }),
            HttpStatusCode.Conflict, "business_conversation_required");
        (await ChannelMembersAsync(group)).Select(m => m.DeviceId).Should().Equal(phone.Id);
        // Creating a group with him is the same decision.
        var created = await web.Http.PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { bob.Id } });
        await ShouldBeErrorAsync(created, HttpStatusCode.Conflict, "business_conversation_required");
    }

    [Fact]
    public async Task Link_add_and_create_that_would_exceed_256_devices_in_an_ordinary_group_are_refused()
    {
        var big = await DeviceAsync();
        var tablet = await DeviceAsync();
        var phone = await DeviceAsync();
        var other = await DeviceAsync();
        var newcomer = await DeviceAsync();
        await AddCompanionRowsAsync(big.Id, 253); // 254 devices
        var group = await CreateGroupAsync(tablet, big.Id); // 255 devices
        var seeded = await AddCompanionRowsAsync(phone.Id, 2); // the phone identity: 3 devices

        // The tablet's row would become the phone identity: 254 + 4 = 258.
        var refused = await PutListAsync(phone, 2, [.. seeded, tablet.Id]);
        await ShouldBeErrorAsync(refused, HttpStatusCode.Conflict, "group_device_limit");
        (await refused.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid().Should().Be(group);
        (await ChannelMembersAsync(group)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { tablet.Id, big.Id });
        (await QueryDbAsync(db => db.DeviceListMembers.AnyAsync(m => m.DeviceId == tablet.Id))).Should().BeFalse();

        // An identity with no other device fits exactly: 254 + 2 = 256.
        (await PutListAsync(other, 1, tablet.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await ChannelMembersAsync(group)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { other.Id, big.Id });

        // One more member is one device too many, by add and by create.
        var add = await other.Http.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = newcomer.Id });
        await ShouldBeErrorAsync(add, HttpStatusCode.Conflict, "group_device_limit");
        (await add.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid().Should().Be(group);
        (await ChannelMembersAsync(group)).Should().HaveCount(2);
        var create = await other.Http.PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { big.Id, newcomer.Id } });
        await ShouldBeErrorAsync(create, HttpStatusCode.Conflict, "group_device_limit");

        // A link of an identity that is ALREADY in the group counts too
        // (no row moves): one more device of `other` is 257.
        var extra = await DeviceAsync();
        await ShouldBeErrorAsync(await PutListAsync(other, 2, tablet.Id, extra.Id),
            HttpStatusCode.Conflict, "group_device_limit");
    }

    // ----- review 12 of 1.5.0 -----

    [Fact]
    public async Task A_link_that_would_bring_the_identity_into_a_group_with_somebody_its_organization_forbids_is_refused()
    {
        var phone = await DeviceAsync();
        var tablet = await DeviceAsync();
        var bob = await DeviceAsync();
        var carol = await DeviceAsync();
        // The phone and Bob are employees of a strict organization. The
        // tablet, on its own, is in a group with Bob and in one with Carol.
        await EnrollStrictAsync(phone.Id, bob.Id);
        var withBob = await CreateGroupAsync(bob, tablet.Id);
        var withCarol = await CreateGroupAsync(tablet, carol.Id);

        // Linked, the tablet's rows would be the phone identity's rows:
        // a group of the phone with Bob, which no other path lets exist.
        var refused = await PutListAsync(phone, 1, tablet.Id);
        await ShouldBeErrorAsync(refused, HttpStatusCode.Conflict, "business_conversation_required");
        (await refused.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid().Should().Be(withBob);
        // Nothing changed, in either group.
        (await ChannelMembersAsync(withBob)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { bob.Id, tablet.Id });
        (await ChannelMembersAsync(withCarol)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { tablet.Id, carol.Id });
        (await QueryDbAsync(db => db.DeviceListMembers.AnyAsync(m => m.DeviceId == tablet.Id))).Should().BeFalse();

        // The way out is the user's: the tablet leaves that group first.
        (await tablet.Http.DeleteAsync($"/groups/{withBob}/members/{tablet.Id}")).IsSuccessStatusCode.Should().BeTrue();
        (await PutListAsync(phone, 1, tablet.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await ChannelMembersAsync(withBob)).Select(m => m.DeviceId).Should().Equal(bob.Id);
        (await ChannelMembersAsync(withCarol)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { phone.Id, carol.Id });
    }

    [Fact]
    public async Task The_migration_leaves_a_group_alone_that_the_move_would_push_over_256_devices()
    {
        var big = await DeviceAsync();
        var tablet = await DeviceAsync();
        var phone = await DeviceAsync();
        var other = await DeviceAsync();
        await AddCompanionRowsAsync(big.Id, 253); // 254 devices
        var full = await CreateGroupAsync(tablet, big.Id); // 255 devices
        var small = await CreateGroupAsync(tablet, other.Id);
        var exact = await CreateGroupAsync(big, other.Id); // 255, nothing to move
        // Stored data of an older server: the tablet is a companion of the
        // phone identity (4 devices) and still holds its own group rows.
        await AddCompanionRowsAsync(phone.Id, 2);
        await WithDbAsync(async db =>
        {
            var list = await db.DeviceLists.Include(l => l.Members).SingleAsync(l => l.PrimaryDeviceId == phone.Id);
            list.Members.Add(new Models.DeviceListMember { DeviceId = tablet.Id, PrimaryDeviceId = phone.Id });
        });

        await WithDbAsync(async db =>
        {
            await db.Database.ExecuteSqlRawAsync(Migrations.MoveCompanionGroupRowsToIdentity.MoveSql);
            // Idempotent, also for the skipped group.
            await db.Database.ExecuteSqlRawAsync(Migrations.MoveCompanionGroupRowsToIdentity.MoveSql);
        });

        // 254 + 4 = 258 after the move: untouched, the row still names the
        // tablet with its role, and sends keep working as before.
        (await ChannelMembersAsync(full)).ToDictionary(m => m.DeviceId, m => m.Role).Should().BeEquivalentTo(
            new Dictionary<Guid, string> { [tablet.Id] = "admin", [big.Id] = "member" });
        // The small group moved like every other row.
        (await ChannelMembersAsync(small)).ToDictionary(m => m.DeviceId, m => m.Role).Should().BeEquivalentTo(
            new Dictionary<Guid, string> { [phone.Id] = "admin", [other.Id] = "member" });
        (await ChannelMembersAsync(exact)).Should().HaveCount(2);
        (await QueryDbAsync(db => db.DeviceListMembers.Where(m => m.DeviceId == tablet.Id)
            .Select(m => m.FormerIdentity).SingleAsync())).Should().BeTrue("a row of it moved");
        (await QueryDbAsync(db => db.Database.SqlQueryRaw<int>(
                "SELECT COUNT(*)::int AS \"Value\" FROM pg_class WHERE relname = '_MoveSkipGroups'").SingleAsync()))
            .Should().Be(0, "the work table is gone");

        await using var hub = Hub(big.Token);
        await hub.StartAsync();
        var targets = (await QueryDbAsync(db => db.DeviceListMembers.Where(m => m.PrimaryDeviceId == big.Id)
            .Select(m => m.DeviceId).ToListAsync())).Append(tablet.Id).ToArray();
        await hub.InvokeAsync("SendReliableGroupFanout", full, Guid.NewGuid(), targets,
            targets.ToDictionary(t => t, _ => Payload));
    }

    [Fact]
    public async Task A_device_whose_group_rows_moved_at_its_link_may_be_left_out_by_an_app_before_1_5_0_only()
    {
        var bob = await DeviceAsync();
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        var tablet = await DeviceAsync();
        // The tablet was used on its own: a group with Bob. Then it is
        // linked to the phone, with a web device that has no history.
        var group = await CreateGroupAsync(bob, tablet.Id);
        (await PutListAsync(phone, 1, tablet.Id, web.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await ChannelMembersAsync(group)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { bob.Id, phone.Id });
        (await QueryDbAsync(db => db.DeviceListMembers.Where(m => m.PrimaryDeviceId == phone.Id)
                .ToDictionaryAsync(m => m.DeviceId, m => m.FormerIdentity)))
            .Should().BeEquivalentTo(new Dictionary<Guid, bool> { [tablet.Id] = true, [web.Id] = false });

        await using var hub = Hub(bob.Token);
        await hub.StartAsync();
        Task SendAsync(HubConnection from, Guid id, params Guid[] targets) => from.InvokeAsync(
            "SendReliableGroupFanout", group, id, targets, targets.ToDictionary(t => t, _ => Payload));
        Task<List<Guid>> QueuedAsync(Guid id) => QueryDbAsync(db => db.QueuedMessages
            .Where(m => m.MessageId == id).Select(m => m.RecipientId).ToListAsync());

        // Bob's app is older than 1.5.0 (no `idmove1`): it has the tablet
        // as a contact and refuses the WHOLE list that names it, so it can
        // verify neither the tablet nor the web device linked with it.
        // The identity is the unit: the primary alone is accepted, and so
        // is any companion it does know.
        var first = Guid.NewGuid();
        await SendAsync(hub, first, phone.Id, web.Id);
        (await QueuedAsync(first)).Should().BeEquivalentTo(new[] { phone.Id, web.Id });
        var primaryOnly = Guid.NewGuid();
        await SendAsync(hub, primaryOnly, phone.Id);
        (await QueuedAsync(primaryOnly)).Should().BeEquivalentTo(new[] { phone.Id });
        // The primary is the identity: never optional.
        await FluentActions.Awaiting(() => SendAsync(hub, Guid.NewGuid(), web.Id))
            .Should().ThrowAsync<HubException>().WithMessage($"*device_list_stale*{phone.Id}*");
        // An identity without a marked device keeps every companion
        // required for the same old app.
        var carol = await DeviceAsync();
        var carolWeb = await DeviceAsync();
        (await PutListAsync(carol, 1, carolWeb.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        var plain = await CreateGroupAsync(bob, carol.Id);
        await FluentActions.Awaiting(() => hub.InvokeAsync("SendReliableGroupFanout", plain, Guid.NewGuid(),
                new[] { carol.Id }, new Dictionary<Guid, string> { [carol.Id] = Payload }))
            .Should().ThrowAsync<HubException>().WithMessage($"*device_list_stale*{carolWeb.Id}*");
        // It may still name the tablet.
        var full = Guid.NewGuid();
        await SendAsync(hub, full, phone.Id, web.Id, tablet.Id);
        (await QueuedAsync(full)).Should().HaveCount(3);

        // The phone's own identity never leaves its own device out.
        await using var own = Hub(phone.Token);
        await own.StartAsync();
        await FluentActions.Awaiting(() => SendAsync(own, Guid.NewGuid(), bob.Id, web.Id))
            .Should().ThrowAsync<HubException>().WithMessage($"*device_list_stale*{tablet.Id}*");

        // Bob updates: a 1.5.0 app verifies the transition and must send
        // to every device.
        (await bob.Http.PutAsJsonAsync($"/devices/{bob.Id}/capabilities", new { capabilities = new[] { "spaces1", "idmove1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
        await FluentActions.Awaiting(() => SendAsync(hub, Guid.NewGuid(), phone.Id, web.Id))
            .Should().ThrowAsync<HubException>().WithMessage($"*device_list_stale*{tablet.Id}*");
        await FluentActions.Awaiting(() => SendAsync(hub, Guid.NewGuid(), phone.Id, tablet.Id))
            .Should().ThrowAsync<HubException>().WithMessage($"*device_list_stale*{web.Id}*");

    }

    [Fact]
    public async Task A_device_unlinked_and_linked_again_stays_optional_for_an_app_before_1_5_0()
    {
        var bob = await DeviceAsync();
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        var tablet = await DeviceAsync();
        var group = await CreateGroupAsync(bob, tablet.Id);
        (await PutListAsync(phone, 1, tablet.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        // Unlinked: the list row and its mark are gone, the group row
        // already names the phone. Linked again: nothing left to move.
        (await PutListAsync(phone, 2)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await PutListAsync(phone, 3, web.Id, tablet.Id)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await ChannelMembersAsync(group)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { bob.Id, phone.Id });
        (await QueryDbAsync(db => db.DeviceListMembers.Where(m => m.PrimaryDeviceId == phone.Id)
                .ToDictionaryAsync(m => m.DeviceId, m => m.FormerIdentity)))
            .Should().BeEquivalentTo(new Dictionary<Guid, bool> { [tablet.Id] = true, [web.Id] = false },
                "the device keeps its history (review 16)");

        // Bob's app is older than 1.5.0 and still has the tablet as a
        // contact: it refuses the list, so the primary alone must do.
        await using var hub = Hub(bob.Token);
        await hub.StartAsync();
        Task SendAsync(Guid id, params Guid[] targets) => hub.InvokeAsync(
            "SendReliableGroupFanout", group, id, targets, targets.ToDictionary(t => t, _ => Payload));
        var sent = Guid.NewGuid();
        await SendAsync(sent, phone.Id);
        (await QueryDbAsync(db => db.QueuedMessages.Where(m => m.MessageId == sent).Select(m => m.RecipientId)
            .ToListAsync())).Should().BeEquivalentTo(new[] { phone.Id });
        // A 1.5.0 app verifies the transition and sends to everybody.
        (await bob.Http.PutAsJsonAsync($"/devices/{bob.Id}/capabilities", new { capabilities = new[] { "idmove1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
        await FluentActions.Awaiting(() => SendAsync(Guid.NewGuid(), phone.Id))
            .Should().ThrowAsync<HubException>().WithMessage("*device_list_stale*");

        // The migration leaves the same mark on the device.
        var old = await DeviceAsync();
        var oldPhone = await DeviceAsync();
        await CreateGroupAsync(old, bob.Id);
        await AddCompanionRowsAsync(oldPhone.Id, 1);
        await WithDbAsync(async db =>
        {
            var list = await db.DeviceLists.Include(l => l.Members).SingleAsync(l => l.PrimaryDeviceId == oldPhone.Id);
            list.Members.Add(new Models.DeviceListMember { DeviceId = old.Id, PrimaryDeviceId = oldPhone.Id });
        });
        await WithDbAsync(db => db.Database.ExecuteSqlRawAsync(Migrations.MoveCompanionGroupRowsToIdentity.MoveSql));
        (await QueryDbAsync(db => db.Devices.Where(d => d.DeviceId == old.Id).Select(d => d.FormerIdentity).SingleAsync()))
            .Should().BeTrue();
    }
}
