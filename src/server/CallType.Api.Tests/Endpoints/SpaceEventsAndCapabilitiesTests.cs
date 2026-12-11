// ---------------------------------------------------------------------------
// SpaceEventsAndCapabilitiesTests.cs - hub SpaceChanged (3.3), A20, A21 (S04)
// ---------------------------------------------------------------------------
// AC-A23: a removed identity's devices get reason "removed"; a member who is
// not in a private channel never gets an event that carries its id.
// AC-A13 (capabilities part): a companion publishes its own capabilities.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.SignalR.Client;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceEventsAndCapabilitiesTests : SpaceTestBase
{
    private static bool HasScope(JsonElement e) => e.TryGetProperty("scopeId", out _);

    private static bool Carries(JsonElement e, Guid id) =>
        e.TryGetProperty("scopeId", out var scope) && scope.ValueKind == JsonValueKind.String && scope.GetGuid() == id;

    [Fact]
    public async Task Events_reach_the_right_identities_and_private_ids_stay_in_their_scope()
    {
        var owner = await DeviceAsync();
        var insider = await DeviceAsync();
        var outsider = await DeviceAsync();
        var outsiderWeb = await DeviceAsync();
        await LinkAsync(outsider.Id, outsiderWeb.Id);
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { insider, outsider, leaver }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);

        var (ownerHub, ownerEvents) = await ListenAsync(owner.Token);
        var (insiderHub, insiderEvents) = await ListenAsync(insider.Token);
        var (outsiderHub, outsiderEvents) = await ListenAsync(outsiderWeb.Token);
        var (leaverHub, leaverEvents) = await ListenAsync(leaver.Token);
        await using var _1 = ownerHub;
        await using var _2 = insiderHub;
        await using var _3 = outsiderHub;
        await using var _4 = leaverHub;

        var priv = await CreateChannelAsync(insider.Http, space.SpaceId, "private", [leaver.Id]);
        var open = await CreateChannelAsync(insider.Http, space.SpaceId, "open");
        (await insider.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}/channels/{priv}", new { archived = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        var owners = await SettleAsync(ownerEvents);
        var insiders = await SettleAsync(insiderEvents);
        var outsiders = await SettleAsync(outsiderEvents);
        var leavers = await SettleAsync(leaverEvents);

        // The owner and admins see private channels listed, so they hear about them.
        owners.Should().Contain(e => Carries(e, priv) && e.GetProperty("reason").GetString() == "channels");
        insiders.Should().Contain(e => Carries(e, priv));
        // A member outside the private channel (here through a companion) never gets its id.
        outsiders.Should().NotContain(e => Carries(e, priv));
        outsiders.Should().Contain(e => Carries(e, open) && e.GetProperty("reason").GetString() == "channels");
        outsiders.Should().Contain(e => e.GetProperty("reason").GetString() == "members");
        // The removed identity gets the tombstone.
        leavers.Should().Contain(e => e.GetProperty("reason").GetString() == "removed"
            && e.GetProperty("spaceId").GetGuid() == space.SpaceId);
        // Every event carries the space id.
        owners.Should().OnlyContain(e => e.GetProperty("spaceId").GetGuid() == space.SpaceId);
        // Space membership events carry no scope id; a private channel's
        // member change carries that channel's id (to its scope only).
        var memberEvents = owners.Where(e => e.GetProperty("reason").GetString() == "members").ToList();
        memberEvents.Should().Contain(e => !HasScope(e));
        memberEvents.Where(HasScope).All(e => Carries(e, priv)).Should().BeTrue();
    }

    /// <summary>
    /// A5: every channel's GroupChanged goes to that channel's OWN former
    /// members, never one merged roster for all of them (which handed every
    /// private channel id of the space to every former member). Ordering on
    /// one hub connection gives the sentinel: a later event in another space
    /// arrives after everything the delete sent, so no fixed wait is needed.
    /// </summary>
    [Fact]
    public async Task Space_delete_sends_each_channel_hint_only_to_its_own_former_members()
    {
        var owner = await DeviceAsync();
        var insider = await DeviceAsync();
        var outsider = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var sentinelSpace = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { insider, outsider }) await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        await AddMemberAsync(owner.Http, sentinelSpace.SpaceId, outsider.Id);
        await AddMemberAsync(owner.Http, sentinelSpace.SpaceId, insider.Id);
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [insider.Id]);

        async Task<(HubConnection Hub, List<JsonElement> Space, List<Guid> Groups)> Listen(string token)
        {
            var (hub, events) = await ListenAsync(token);
            var groups = new List<Guid>();
            hub.On<JsonElement>("GroupChanged", e => { lock (groups) groups.Add(e.GetProperty("groupId").GetGuid()); });
            return (hub, events, groups);
        }
        var (outsiderHub, outsiderSpace, outsiderGroups) = await Listen(outsider.Token);
        var (insiderHub, insiderSpace, insiderGroups) = await Listen(insider.Token);
        await using var _1 = outsiderHub;
        await using var _2 = insiderHub;

        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await owner.Http.PatchAsJsonAsync($"/spaces/{sentinelSpace.SpaceId}", new { membersCanInvite = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await WaitForSentinelAsync(outsiderSpace, sentinelSpace.SpaceId);
        await WaitForSentinelAsync(insiderSpace, sentinelSpace.SpaceId);

        List<Guid> Snapshot(List<Guid> list) { lock (list) return list.ToList(); }
        Snapshot(outsiderGroups).Should().Contain(space.DefaultChannelId).And.NotContain(priv);
        Snapshot(insiderGroups).Should().Contain(new[] { space.DefaultChannelId, priv });
        // SpaceChanged "deleted" reaches every former member and carries no channel id.
        List<JsonElement> Events(List<JsonElement> list) { lock (list) return list.ToList(); }
        Events(outsiderSpace).Should().Contain(e => e.GetProperty("reason").GetString() == "deleted" && !HasScope(e));
        Events(outsiderSpace).Should().NotContain(e => Carries(e, priv));
    }

    private static async Task WaitForSentinelAsync(List<JsonElement> events, Guid spaceId)
    {
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (true)
        {
            lock (events)
                if (events.Any(e => e.GetProperty("spaceId").GetGuid() == spaceId
                        && e.GetProperty("reason").GetString() == "settings"))
                    return;
            DateTime.UtcNow.Should().BeBefore(deadline, "the sentinel event must arrive");
            await Task.Delay(20);
        }
    }

    [Fact]
    public async Task Removed_member_finds_the_space_missing_after_reconnect()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        (await member.Http.GetFromJsonAsync<JsonElement>("/spaces")).GetArrayLength().Should().Be(1);

        // Offline device: no event, the next GET /spaces shows the removal.
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{member.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        (await member.Http.GetFromJsonAsync<JsonElement>("/spaces")).GetArrayLength().Should().Be(0);
    }

    // -----------------------------------------------------------------------
    // A20, A21
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Capabilities_are_published_per_device_and_replaced_as_a_whole()
    {
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        await LinkAsync(phone.Id, web.Id);
        var silent = await DeviceAsync();

        (await phone.Http.PutAsJsonAsync($"/devices/{phone.Id}/capabilities", new { capabilities = new[] { "spaces1", "threads1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await web.Http.PutAsJsonAsync($"/devices/{web.Id}/capabilities", new { capabilities = new[] { "spaces1", "spaces1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent, "a companion publishes its own capabilities");
        var unknown = Guid.NewGuid();

        var response = await silent.Http.PostAsJsonAsync("/devices/capabilities/query",
            new { deviceIds = new[] { phone.Id, web.Id, silent.Id, unknown } });

        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var body = await response.Content.ReadFromJsonAsync<Dictionary<string, string[]>>();
        body![phone.Id.ToString()].Should().Equal("spaces1", "threads1");
        body[web.Id.ToString()].Should().Equal("spaces1");
        body[silent.Id.ToString()].Should().BeEmpty();
        body.Should().NotContainKey(unknown.ToString());

        // A downgraded app republishes a shorter list and withdraws the rest.
        (await phone.Http.PutAsJsonAsync($"/devices/{phone.Id}/capabilities", new { capabilities = Array.Empty<string>() }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
        body = await (await silent.Http.PostAsJsonAsync("/devices/capabilities/query", new { deviceIds = new[] { phone.Id } }))
            .Content.ReadFromJsonAsync<Dictionary<string, string[]>>();
        body![phone.Id.ToString()].Should().BeEmpty();
    }

    [Fact]
    public async Task Capability_errors()
    {
        var device = await DeviceAsync();
        var other = await DeviceAsync();
        var url = $"/devices/{device.Id}/capabilities";

        (await other.Http.PutAsJsonAsync(url, new { capabilities = new[] { "spaces1" } })).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        await ShouldBeErrorAsync(await device.Http.PutAsJsonAsync(url, new { capabilities = new[] { "Spaces1" } }),
            HttpStatusCode.BadRequest, "invalid_capabilities");
        await ShouldBeErrorAsync(await device.Http.PutAsJsonAsync(url, new { capabilities = new[] { new string('a', 25) } }),
            HttpStatusCode.BadRequest, "invalid_capabilities");
        await ShouldBeErrorAsync(await device.Http.PutAsJsonAsync(url, new { capabilities = Enumerable.Range(0, 17).Select(i => $"c{i}") }),
            HttpStatusCode.BadRequest, "invalid_capabilities");
        await ShouldBeErrorAsync(await device.Http.PutAsJsonAsync(url, new { }),
            HttpStatusCode.BadRequest, "invalid_capabilities");
        await ShouldBeErrorAsync(await device.Http.PostAsJsonAsync("/devices/capabilities/query",
            new { deviceIds = Enumerable.Range(0, 257).Select(_ => Guid.NewGuid()) }), HttpStatusCode.BadRequest, "invalid_request");
        (await device.Http.PutAsJsonAsync(url, new { capabilities = new[] { "a.b_c-1", "spaces1" } })).StatusCode.Should().Be(HttpStatusCode.NoContent);
    }
}
