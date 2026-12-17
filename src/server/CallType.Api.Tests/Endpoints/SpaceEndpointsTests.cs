// ---------------------------------------------------------------------------
// SpaceEndpointsTests.cs - A1-A5 and A12 of arch-spaces-channels.md (S04)
// ---------------------------------------------------------------------------
// Create is atomic (AC-A1: never a space or channel without its name blob),
// reads hide foreign spaces (404, no oracle), settings, delete, default
// channel, and AC-A4: no space or channel name in any server column.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceEndpointsTests : SpaceTestBase
{
    [Fact]
    public async Task Create_stores_space_owner_default_channel_key_and_both_blobs_in_one_go()
    {
        var owner = await DeviceAsync();
        var spaceId = Guid.NewGuid();
        var channelId = Guid.NewGuid();

        var response = await PostSpaceAsync(owner.Http, spaceId, channelId);

        response.StatusCode.Should().Be(HttpStatusCode.Created);
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("spaceId").GetGuid().Should().Be(spaceId);
        body.GetProperty("defaultChannelId").GetGuid().Should().Be(channelId);
        body.GetProperty("keyEpoch").GetInt32().Should().Be(1);
        body.GetProperty("memberVersion").GetInt64().Should().Be(1);

        var space = await GetSpaceAsync(owner.Http, spaceId);
        space.GetProperty("role").GetString().Should().Be("owner");
        space.GetProperty("members").EnumerateArray().Should().ContainSingle();
        var channels = space.GetProperty("channels").EnumerateArray().ToList();
        channels.Should().ContainSingle();
        var channel = channels[0];
        channel.GetProperty("groupId").GetGuid().Should().Be(channelId);
        channel.GetProperty("visibility").GetString().Should().Be("open");
        channel.GetProperty("managers").EnumerateArray().Select(m => m.GetGuid()).Should().Equal(owner.Id);
        channel.GetProperty("state").GetProperty("keyKind").GetString().Should().Be("o");
        channel.GetProperty("state").GetProperty("authorRole").GetString().Should().Be("owner");
        space.GetProperty("blobs").GetProperty("state").GetProperty("keyKind").GetString().Should().Be("s");
        space.GetProperty("blobs").GetProperty("canvas").ValueKind.Should().Be(JsonValueKind.Null);
        space.GetProperty("key").GetProperty("signerRole").GetString().Should().Be("owner");
        space.GetProperty("key").GetProperty("signer").GetGuid().Should().Be(owner.Id);
        space.GetProperty("settings").GetProperty("membersCanCreateChannels").GetBoolean().Should().BeTrue();
        space.GetProperty("settings").GetProperty("canvasEdit").GetString().Should().Be("admins");

        // The default channel is an ordinary group for old apps.
        var group = await owner.Http.GetFromJsonAsync<JsonElement>($"/groups/{channelId}");
        group.GetProperty("space").GetProperty("spaceId").GetGuid().Should().Be(spaceId);
        group.GetProperty("space").GetProperty("visibility").GetString().Should().Be("open");
    }

    [Fact]
    public async Task Create_refusals_leave_no_space_and_no_channel()
    {
        var owner = await DeviceAsync();
        var spaceId = Guid.NewGuid();
        var channelId = Guid.NewGuid();

        // Every refused request: nothing was written (AC-A1, atomic create).
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync("/spaces", new
        {
            spaceId, defaultChannelId = channelId, key = KeyProof(), state = SealedName("x")
        }), HttpStatusCode.BadRequest, "invalid_blob");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync("/spaces", new
        {
            spaceId, defaultChannelId = channelId, state = SealedName("x"), defaultChannelState = SealedName("y")
        }), HttpStatusCode.BadRequest, "invalid_key");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync("/spaces", new
        {
            spaceId, defaultChannelId = channelId, key = new { commitment = "AAAA", signature = "AAAA" },
            state = SealedName("x"), defaultChannelState = SealedName("y")
        }), HttpStatusCode.BadRequest, "invalid_key");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync("/spaces", new
        {
            spaceId, defaultChannelId = channelId, key = KeyProof(),
            state = SealedName("x", padTo: 70 * 1024), defaultChannelState = SealedName("y")
        }), HttpStatusCode.RequestEntityTooLarge, "blob_too_large");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync("/spaces", new
        {
            spaceId, defaultChannelId = spaceId, key = KeyProof(), state = SealedName("x"),
            defaultChannelState = SealedName("y")
        }), HttpStatusCode.BadRequest, "invalid_request");

        (await QueryDbAsync(db => db.Spaces.AnyAsync(s => s.SpaceId == spaceId))).Should().BeFalse();
        (await QueryDbAsync(db => db.Groups.AnyAsync(g => g.GroupId == channelId))).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceBlobs.AnyAsync(b => b.SpaceId == spaceId))).Should().BeFalse();
    }

    [Fact]
    public async Task Every_space_and_channel_row_has_its_state_blob()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private");

        var blobs = await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking()
            .Where(b => b.SpaceId == space.SpaceId && b.Kind == "state").ToListAsync());
        blobs.Select(b => b.ScopeId).Should().BeEquivalentTo(new[] { space.SpaceId, space.DefaultChannelId, open, priv });
        blobs.Single(b => b.ScopeId == priv).KeyKind.Should().Be("p");
        blobs.Single(b => b.ScopeId == open).KeyKind.Should().Be("o");
        var keys = await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking()
            .Where(k => k.SpaceId == space.SpaceId).ToListAsync());
        keys.Select(k => (k.ScopeId, k.Epoch)).Should().BeEquivalentTo(new[] { (space.SpaceId, 1), (priv, 1) });
    }

    [Fact]
    public async Task Create_conflicts_space_exists_channel_exists_and_companion()
    {
        var owner = await DeviceAsync();
        var companion = await DeviceAsync();
        await LinkAsync(owner.Id, companion.Id);
        var space = await CreateSpaceAsync(owner.Http);

        await ShouldBeErrorAsync(await PostSpaceAsync(owner.Http, space.SpaceId, Guid.NewGuid()),
            HttpStatusCode.Conflict, "space_exists");
        await ShouldBeErrorAsync(await PostSpaceAsync(owner.Http, Guid.NewGuid(), space.DefaultChannelId),
            HttpStatusCode.Conflict, "channel_exists");
    }

    [Fact]
    public async Task Owner_limit_is_twenty_spaces()
    {
        var owner = await DeviceAsync();
        await WithDbAsync(db =>
        {
            for (var i = 0; i < 20; i++)
            {
                var id = Guid.NewGuid();
                db.Spaces.Add(new Space { SpaceId = id, CreatedBy = owner.Id, CreatedAt = DateTimeOffset.UtcNow, DefaultChannelId = Guid.NewGuid() });
                db.SpaceMembers.Add(new SpaceMember { SpaceId = id, DeviceId = owner.Id, Role = "owner", JoinedAt = DateTimeOffset.UtcNow });
            }
            return Task.CompletedTask;
        });

        await ShouldBeErrorAsync(await PostSpaceAsync(owner.Http, Guid.NewGuid(), Guid.NewGuid()),
            HttpStatusCode.Conflict, "space_limit");
    }

    [Fact]
    public async Task List_and_get_show_only_the_callers_spaces_also_to_a_companion()
    {
        var owner = await DeviceAsync();
        var companion = await DeviceAsync();
        await LinkAsync(owner.Id, companion.Id);
        var stranger = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);

        var list = await companion.Http.GetFromJsonAsync<JsonElement>("/spaces");
        var row = list.EnumerateArray().Single();
        row.GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        row.GetProperty("role").GetString().Should().Be("owner");
        row.GetProperty("memberCount").GetInt32().Should().Be(1);
        row.GetProperty("stateVersion").GetInt64().Should().Be(1);
        row.GetProperty("defaultChannelId").GetGuid().Should().Be(space.DefaultChannelId);
        (await GetSpaceAsync(companion.Http, space.SpaceId)).GetProperty("deviceCount").GetInt32().Should().Be(2);

        (await stranger.Http.GetFromJsonAsync<JsonElement>("/spaces")).GetArrayLength().Should().Be(0);
        await ShouldBeErrorAsync(await stranger.Http.GetAsync($"/spaces/{space.SpaceId}"),
            HttpStatusCode.NotFound, "space_not_found");
        await ShouldBeErrorAsync(await stranger.Http.GetAsync($"/spaces/{Guid.NewGuid()}"),
            HttpStatusCode.NotFound, "space_not_found");
    }

    [Fact]
    public async Task A_companion_linked_after_the_space_existed_reads_it_at_once()
    {
        // Bug report 2026-12-12 (web linked after the phone had spaces): the
        // server side of it. The identity is resolved per request, so the
        // same token that saw nothing before the link sees the identity's
        // spaces, blobs and channel rosters right after it.
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var web = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [member.Id]);
        var s = $"/spaces/{space.SpaceId}";

        (await web.Http.GetFromJsonAsync<JsonElement>("/spaces")).GetArrayLength().Should().Be(0);
        await ShouldBeErrorAsync(await web.Http.GetAsync(s), HttpStatusCode.NotFound, "space_not_found");
        (await web.Http.PutAsJsonAsync($"/devices/{web.Id}/capabilities", new { capabilities = new[] { "spaces1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);

        // The link as the apps do it, not as rows written into the DB: the
        // test must fail when the real link endpoints stop establishing the
        // membership the spaces API resolves. The web consents over its own
        // hub connection, then the phone PUTs its device list.
        var listUrl = $"/devices/{owner.Id}/device-list";
        var list = new
        {
            payload = Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new
            {
                primaryDeviceId = owner.Id,
                version = 1,
                devices = new[] { new { deviceId = web.Id, identityKey = "a", signingKey = "b", consentSig = "c2ln" } }
            }))),
            signature = Convert.ToBase64String(new byte[64])
        };
        // Without the web's consent the list is refused and nothing changes.
        var refused = await owner.Http.PutAsJsonAsync(listUrl, list);
        refused.StatusCode.Should().Be(HttpStatusCode.Conflict);
        (await refused.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("error").GetString()
            .Should().Be("device_list_consent_missing");
        (await web.Http.GetFromJsonAsync<JsonElement>("/spaces")).GetArrayLength().Should().Be(0);

        var (phoneHub, _) = await ListenAsync(owner.Token);
        var (webHub, _) = await ListenAsync(web.Token);
        await using (phoneHub)
        await using (webHub)
        {
            await webHub.InvokeAsync("LinkConsent", owner.Id, "c2ln");
            (await owner.Http.PutAsJsonAsync(listUrl, list)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        }
        (await web.Http.GetFromJsonAsync<JsonElement>($"/devices/{web.Id}/device-list"))
            .GetProperty("primaryDeviceId").GetGuid().Should().Be(owner.Id);

        var row = (await web.Http.GetFromJsonAsync<JsonElement>("/spaces")).EnumerateArray().Single();
        row.GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        row.GetProperty("role").GetString().Should().Be("owner");
        var detail = await GetSpaceAsync(web.Http, space.SpaceId);
        detail.GetProperty("deviceCount").GetInt32().Should().Be(3);
        detail.GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(1);
        ChannelOf(detail, priv).GetProperty("isMember").GetBoolean().Should().BeTrue();
        ChannelOf(detail, priv).GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(1);
        foreach (var scope in new[] { space.SpaceId, space.DefaultChannelId, priv })
            (await web.Http.GetAsync($"{s}/blobs/{scope}/state")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await web.Http.GetAsync($"/groups/{priv}/members")).StatusCode.Should().Be(HttpStatusCode.OK);

        // The phone finds the new device capable (A21), so it sends it the keys.
        var caps = await (await owner.Http.PostAsJsonAsync("/devices/capabilities/query", new { deviceIds = new[] { web.Id } }))
            .Content.ReadFromJsonAsync<JsonElement>();
        caps.GetProperty(web.Id.ToString()).EnumerateArray().Select(c => c.GetString()).Should().Equal("spaces1");
    }

    [Fact]
    public async Task Settings_are_changed_by_owner_and_admin_only()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var companion = await DeviceAsync();
        await LinkAsync(owner.Id, companion.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);

        var response = await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}",
            new { membersCanCreateChannels = false, canvasEdit = "members", botsEditCanvas = true });
        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var settings = await response.Content.ReadFromJsonAsync<JsonElement>();
        settings.GetProperty("membersCanCreateChannels").GetBoolean().Should().BeFalse();
        settings.GetProperty("membersCanInvite").GetBoolean().Should().BeFalse();
        settings.GetProperty("canvasEdit").GetString().Should().Be("members");
        settings.GetProperty("botsEditCanvas").GetBoolean().Should().BeTrue();
        (await SpaceRowAsync(space.SpaceId)).MembersCanCreateChannels.Should().BeFalse();

        await ShouldBeErrorAsync(await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { canvasEdit = "all" }),
            HttpStatusCode.BadRequest, "invalid_setting");
        await ShouldBeErrorAsync(await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { }),
            HttpStatusCode.BadRequest, "invalid_setting");
        await ShouldBeErrorAsync(await member.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { membersCanInvite = true }),
            HttpStatusCode.Forbidden, "not_allowed");
    }

    [Fact]
    public async Task Delete_by_owner_removes_channels_and_keeps_a_tombstone()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [member.Id]);
        var (memberHub, events) = await ListenAsync(member.Token);
        await using var _ = memberHub;

        await ShouldBeErrorAsync(await member.Http.DeleteAsync($"/spaces/{space.SpaceId}"),
            HttpStatusCode.Forbidden, "not_allowed");
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        (await SpaceRowAsync(space.SpaceId)).DeletedAt.Should().NotBeNull();
        (await GroupRowAsync(space.DefaultChannelId)).Should().BeNull();
        (await GroupRowAsync(priv)).Should().BeNull();
        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.SpaceId == space.SpaceId))).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceBlobs.AnyAsync(b => b.SpaceId == space.SpaceId))).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceKeyEpochs.AnyAsync(b => b.SpaceId == space.SpaceId))).Should().BeFalse();
        (await member.Http.GetFromJsonAsync<JsonElement>("/spaces")).GetArrayLength().Should().Be(0);
        await ShouldBeErrorAsync(await owner.Http.GetAsync($"/spaces/{space.SpaceId}"), HttpStatusCode.NotFound, "space_not_found");
        // The id is never reused.
        await ShouldBeErrorAsync(await PostSpaceAsync(owner.Http, space.SpaceId, Guid.NewGuid()),
            HttpStatusCode.Conflict, "space_exists");
        (await SettleAsync(events)).Should().Contain(e => e.GetProperty("reason").GetString() == "deleted");
    }

    [Fact]
    public async Task Default_channel_must_be_an_open_not_archived_channel_of_the_space()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private");

        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/default-channel", new { groupId = priv }),
            HttpStatusCode.Conflict, "invalid_default_channel");
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/default-channel", new { groupId = Guid.NewGuid() }),
            HttpStatusCode.Conflict, "invalid_default_channel");
        await ShouldBeErrorAsync(await member.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/default-channel", new { groupId = open }),
            HttpStatusCode.Forbidden, "not_allowed");
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/default-channel", new { groupId = open }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await SpaceRowAsync(space.SpaceId)).DefaultChannelId.Should().Be(open);

        // The new default cannot be archived or deleted, the old one now can.
        await ShouldBeErrorAsync(await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}/channels/{open}", new { archived = true }),
            HttpStatusCode.Conflict, "default_channel");
        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}/channels/{space.DefaultChannelId}", new { archived = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/default-channel",
            new { groupId = space.DefaultChannelId }), HttpStatusCode.Conflict, "invalid_default_channel");
    }

    // -----------------------------------------------------------------------
    // AC-A13 (changed 2026-12-17, spec 2026-12-17-any-device-management C1):
    // a companion does whatever its identity may; roles still decide
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Companion_manages_everything_its_identity_may_and_nothing_more()
    {
        var owner = await DeviceAsync();
        var web = await DeviceAsync();
        await LinkAsync(owner.Id, web.Id);
        var member = await DeviceAsync();
        var memberWeb = await DeviceAsync();
        await LinkAsync(member.Id, memberWeb.Id);
        var added = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [member.Id]);
        var standalone = await owner.Http.PostAsJsonAsync("/groups", new { memberDeviceIds = new[] { member.Id } });
        var groupId = (await standalone.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
        var s = $"/spaces/{space.SpaceId}";

        // The roles are untouched: a plain member's companion is a plain member.
        await ShouldBeErrorAsync(await memberWeb.Http.PatchAsJsonAsync(s, new { membersCanInvite = true }),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await memberWeb.Http.DeleteAsync(s), HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await memberWeb.Http.PutAsJsonAsync($"{s}/members", new { deviceId = added.Id }),
            HttpStatusCode.Forbidden, "not_allowed");

        // The owner's companion: every management endpoint, in an order that keeps each call valid.
        var ownSpace = Guid.NewGuid();
        var allowed = new List<(string What, HttpResponseMessage Response)>
        {
            ("create space", await PostSpaceAsync(web.Http, ownSpace, Guid.NewGuid())),
            ("settings", await web.Http.PatchAsJsonAsync(s, new { membersCanInvite = true })),
            ("add member", await web.Http.PutAsJsonAsync($"{s}/members", new { deviceId = added.Id })),
            ("role", await web.Http.PutAsJsonAsync($"{s}/members/{member.Id}/role", new { role = "admin" })),
            ("create channel", await PostChannelAsync(web.Http, space.SpaceId, Guid.NewGuid(), "open")),
            ("default channel", await web.Http.PutAsJsonAsync($"{s}/default-channel", new { groupId = space.DefaultChannelId })),
            ("move group", await web.Http.PutAsJsonAsync($"/groups/{groupId}/space", new { spaceId = space.SpaceId, key = KeyProof(), state = SealedName("x") })),
            ("add bot to channel", await web.Http.PutAsJsonAsync($"/groups/{space.DefaultChannelId}/members", new { deviceId = bot.Id })),
            ("remove channel member", await web.Http.DeleteAsync($"/groups/{priv}/members/{member.Id}")),
            ("archive channel", await web.Http.PatchAsJsonAsync($"{s}/channels/{priv}", new { archived = true })),
            ("delete channel", await web.Http.DeleteAsync($"{s}/channels/{priv}")),
            ("remove member", await web.Http.DeleteAsync($"{s}/members/{added.Id}")),
            ("delete space", await web.Http.DeleteAsync(s)),
        };
        foreach (var (what, response) in allowed)
            response.IsSuccessStatusCode.Should().BeTrue($"{what}: {(int)response.StatusCode} {await response.Content.ReadAsStringAsync()}");

        // Rows name the IDENTITY (the space is the phone's too); the key
        // epoch names the DEVICE that signed it with its own signing key.
        (await QueryDbAsync(db => db.SpaceMembers.AsNoTracking().SingleAsync(m => m.SpaceId == ownSpace)))
            .Should().Match<SpaceMember>(m => m.DeviceId == owner.Id && m.Role == "owner");
        (await SpaceRowAsync(ownSpace)).CreatedBy.Should().Be(owner.Id);
        (await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking().SingleAsync(k => k.SpaceId == ownSpace)))
            .SignerDeviceId.Should().Be(web.Id);
        (await owner.Http.GetFromJsonAsync<JsonElement>("/spaces")).EnumerateArray()
            .Select(x => x.GetProperty("spaceId").GetGuid()).Should().Contain(ownSpace);
        (await GroupRowAsync(priv)).Should().BeNull();
        (await SpaceRowAsync(space.SpaceId)).DeletedAt.Should().NotBeNull();

        // Capabilities stay per device.
        (await web.Http.PutAsJsonAsync($"/devices/{web.Id}/capabilities", new { capabilities = new[] { "spaces1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
    }

    /// <summary>
    /// Review 2: the caller's identity is resolved before the request waits
    /// for the space row lock (or, for a create, the identity lock). A
    /// companion removed from the device list while it waits must not act
    /// as its former primary once the lock is free.
    /// </summary>
    [Fact]
    public async Task Companion_removed_while_its_request_waits_for_the_lock_no_longer_acts_for_the_identity()
    {
        var owner = await DeviceAsync();
        var web = await DeviceAsync();
        await LinkAsync(owner.Id, web.Id);
        var space = await CreateSpaceAsync(owner.Http);

        // Holds [lockSql] in an open transaction, starts the companion's
        // request, waits until Postgres reports it blocked on a lock, removes
        // the companion (committed), then lets the request continue.
        async Task<HttpResponseMessage> RaceAsync(FormattableString lockSql, Func<Task<HttpResponseMessage>> request)
        {
            using var scope = Factory.Services.CreateScope();
            var locker = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await using var tx = await locker.Database.BeginTransactionAsync();
            await locker.Database.ExecuteSqlInterpolatedAsync(lockSql);
            var pending = request();
            var deadline = DateTime.UtcNow.AddSeconds(30);
            while (await QueryDbAsync(db => db.Database.SqlQuery<int>(
                       $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                       .SingleAsync()) == 0)
            {
                pending.IsCompleted.Should().BeFalse("the request must wait for the lock held by the test");
                DateTime.UtcNow.Should().BeBefore(deadline);
                await Task.Delay(20);
            }
            await WithDbAsync(db => db.DeviceListMembers.Where(m => m.DeviceId == web.Id).ExecuteDeleteAsync());
            await tx.CommitAsync();
            return await pending;
        }

        var s = $"/spaces/{space.SpaceId}";
        await ShouldBeErrorAsync(
            await RaceAsync($"SELECT 1 FROM \"Spaces\" WHERE \"SpaceId\" = {space.SpaceId} FOR UPDATE",
                () => web.Http.PatchAsJsonAsync(s, new { membersCanInvite = true })),
            HttpStatusCode.Conflict, "identity_changed");
        (await SpaceRowAsync(space.SpaceId)).MembersCanInvite.Should().BeFalse();
        // The retry resolves the device as what it is now: a stranger.
        await ShouldBeErrorAsync(await web.Http.PatchAsJsonAsync(s, new { membersCanInvite = true }),
            HttpStatusCode.NotFound, "space_not_found");

        // Create waits for the identity lock instead (no space row yet).
        await WithDbAsync(db =>
        {
            db.DeviceListMembers.Add(new DeviceListMember { DeviceId = web.Id, PrimaryDeviceId = owner.Id });
            return Task.CompletedTask;
        });
        var created = Guid.NewGuid();
        var ownerKey = owner.Id.ToString();
        await ShouldBeErrorAsync(
            await RaceAsync($"SELECT pg_advisory_xact_lock(7261209, hashtext({ownerKey}))",
                () => PostSpaceAsync(web.Http, created, Guid.NewGuid())),
            HttpStatusCode.Conflict, "identity_changed");
        (await QueryDbAsync(db => db.Spaces.AnyAsync(x => x.SpaceId == created))).Should().BeFalse();
    }

    // -----------------------------------------------------------------------
    // AC-A4: no space, channel or category name in any column
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Schema_has_no_name_column_in_the_space_tables()
    {
        var columns = await QueryDbAsync(db => db.Database.SqlQuery<string>($"""
            SELECT table_name || '.' || column_name AS "Value" FROM information_schema.columns
             WHERE table_schema = 'public' AND table_name IN ('Spaces', 'SpaceMembers', 'SpaceKeyEpochs', 'SpaceBlobs')
            """).ToListAsync());
        columns.Should().NotBeEmpty();
        columns.Should().NotContain(c => c.Contains("name", StringComparison.OrdinalIgnoreCase)
            || c.Contains("title", StringComparison.OrdinalIgnoreCase)
            || c.Contains("description", StringComparison.OrdinalIgnoreCase)
            || c.Contains("categor", StringComparison.OrdinalIgnoreCase));
    }

    [Fact]
    public async Task A_known_space_and_channel_name_appears_nowhere_in_the_database()
    {
        const string spaceName = "Zlatokop Orchard Unique 7319";
        const string channelName = "Velociraptor Planning 4471";
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var spaceId = Guid.NewGuid();
        (await PostSpaceAsync(owner.Http, spaceId, Guid.NewGuid(), spaceName, channelName))
            .StatusCode.Should().Be(HttpStatusCode.Created);
        await AddMemberAsync(owner.Http, spaceId, member.Id);
        (await PostChannelAsync(owner.Http, spaceId, Guid.NewGuid(), "private", [member.Id], name: channelName))
            .StatusCode.Should().Be(HttpStatusCode.Created);

        // Every text, varchar, json and bytea value of every public table,
        // dumped as text and as raw bytes, searched for the names.
        var dump = await QueryDbAsync(async db =>
        {
            var connection = db.Database.GetDbConnection();
            await connection.OpenAsync();
            var tables = new List<string>();
            await using (var cmd = connection.CreateCommand())
            {
                cmd.CommandText = "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE'";
                await using var reader = await cmd.ExecuteReaderAsync();
                while (await reader.ReadAsync()) tables.Add(reader.GetString(0));
            }
            var text = new StringBuilder();
            foreach (var table in tables)
            {
                await using var cmd = connection.CreateCommand();
                cmd.CommandText = $"SELECT * FROM \"{table}\"";
                await using var reader = await cmd.ExecuteReaderAsync();
                while (await reader.ReadAsync())
                    for (var i = 0; i < reader.FieldCount; i++)
                    {
                        if (await reader.IsDBNullAsync(i)) continue;
                        var value = reader.GetValue(i);
                        text.Append(value is byte[] bytes ? Encoding.UTF8.GetString(bytes) : value.ToString()).Append('\n');
                    }
            }
            return text.ToString();
        });

        dump.Should().Contain(spaceId.ToString());
        dump.Should().NotContain("Zlatokop").And.NotContain("Velociraptor");
    }
}
