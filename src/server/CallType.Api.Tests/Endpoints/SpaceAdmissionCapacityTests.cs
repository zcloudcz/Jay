// ---------------------------------------------------------------------------
// SpaceAdmissionCapacityTests.cs - 3.4 capacity, 3.5 admission (S04)
// ---------------------------------------------------------------------------
// AC-A21: a join or add that would put two identities that may not talk
// (OrgCommunicationPolicy) into one channel is refused as a whole, with no
// row written. AC-A22: an add and a device link that would raise a channel
// above 256 devices answer 409 space_device_limit. AC-A3: a fan-out that
// omits a newly added member's devices fails with device_list_stale.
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
}
