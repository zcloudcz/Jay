// ---------------------------------------------------------------------------
// SpaceInvitesTests.cs - A14-A16 of arch-spaces-channels.md (S05)
// ---------------------------------------------------------------------------
// AC-A14: every unusable invite (unknown, wrong token, revoked, expired, used
// up, stale, deleted space) answers the same 404 invite_not_found. Buzz
// regression "invited member has no channels": a join is one transaction
// into the default and every open channel. AC-G9: a bot joins only through
// an invite with allowBots. Stale after a rotation, re-wrap by the creator,
// limits, revocation of a removed member's invites, purge after 30 days.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using CallType.Api.Services;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceInvitesTests : SpaceTestBase
{
    [Fact]
    public async Task Invited_member_joins_into_the_default_and_every_open_channel_in_one_step()
    {
        var owner = await DeviceAsync();
        var joiner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private");
        var invite = await CreateInviteAsync(owner.Http, space.SpaceId, maxUses: 5);
        var (hub, events) = await ListenAsync(owner.Token);

        var preview = await PreviewInviteAsync(joiner.Http, invite);
        preview.StatusCode.Should().Be(HttpStatusCode.OK, await preview.Content.ReadAsStringAsync());
        var shown = await preview.Content.ReadFromJsonAsync<JsonElement>();
        shown.GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        shown.GetProperty("memberCount").GetInt32().Should().Be(1);
        shown.GetProperty("keyEpoch").GetInt32().Should().Be(1);
        shown.GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(1);
        shown.GetProperty("key").GetProperty("signerRole").GetString().Should().Be("owner");
        shown.GetProperty("wrappedKey").GetString().Should().NotBeNullOrEmpty();
        // The joiner opens the space name from this blob with the link's key.
        var stateRow = await BlobRowAsync(space.SpaceId, space.SpaceId, "state");
        shown.GetProperty("state").GetProperty("ciphertext").GetString()
            .Should().Be(Convert.ToBase64String(stateRow!.Ciphertext));
        shown.GetProperty("state").GetProperty("keyKind").GetString().Should().Be("s");
        // Preview is read only.
        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == joiner.Id))).Should().BeFalse();

        var join = await JoinByInviteAsync(joiner.Http, invite);
        join.StatusCode.Should().Be(HttpStatusCode.OK, await join.Content.ReadAsStringAsync());
        var joined = await join.Content.ReadFromJsonAsync<JsonElement>();
        joined.GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        joined.GetProperty("role").GetString().Should().Be("member");
        joined.GetProperty("keyEpoch").GetInt32().Should().Be(1);
        joined.GetProperty("defaultChannelId").GetGuid().Should().Be(space.DefaultChannelId);
        joined.GetProperty("wrappedKey").GetString().Should().Be(shown.GetProperty("wrappedKey").GetString());

        // Buzz regression: the invited member HAS channels.
        (await ChannelMembersAsync(space.DefaultChannelId)).Should().Contain(m => m.DeviceId == joiner.Id);
        (await ChannelMembersAsync(open)).Should().Contain(m => m.DeviceId == joiner.Id);
        (await ChannelMembersAsync(priv)).Should().NotContain(m => m.DeviceId == joiner.Id);
        var seen = await GetSpaceAsync(joiner.Http, space.SpaceId);
        seen.GetProperty("channels").EnumerateArray().Where(c => c.GetProperty("isMember").GetBoolean())
            .Select(c => c.GetProperty("groupId").GetGuid()).Should().BeEquivalentTo(new[] { space.DefaultChannelId, open });
        ChannelOf(seen, open).GetProperty("state").ValueKind.Should().Be(JsonValueKind.Object);

        var row = await QueryDbAsync(db => db.SpaceMembers.AsNoTracking()
            .SingleAsync(m => m.SpaceId == space.SpaceId && m.DeviceId == joiner.Id));
        row.InviteId.Should().Be(invite.InviteId);
        row.AddedBy.Should().BeNull();
        var inviteRow = await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == invite.InviteId));
        inviteRow.Uses.Should().Be(1);
        inviteRow.LastUsedAt.Should().NotBeNull();

        // Already a member: 200 again, no use counted.
        (await JoinByInviteAsync(joiner.Http, invite)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == invite.InviteId)))
            .Uses.Should().Be(1);

        (await SettleAsync(events)).Should().Contain(e => e.GetProperty("reason").GetString() == "members");
        await hub.DisposeAsync();
    }

    [Fact]
    public async Task Every_unusable_invite_answers_the_same_404()
    {
        var owner = await DeviceAsync();
        var first = await DeviceAsync();
        var outsider = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var other = await CreateSpaceAsync(owner.Http);

        var unknown = NewInvite();
        // Created at epoch 1, stale after the rotation; the others at epoch 2.
        var stale = await CreateInviteAsync(owner.Http, space.SpaceId);
        await RotateAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        var good = await CreateInviteAsync(owner.Http, space.SpaceId, keyEpoch: 2);
        var wrongToken = good with { AuthToken = NewInvite().AuthToken };
        var revoked = await CreateInviteAsync(owner.Http, space.SpaceId, keyEpoch: 2);
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/invites/{revoked.InviteId}"))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
        var expired = await CreateInviteAsync(owner.Http, space.SpaceId, keyEpoch: 2);
        await WithDbAsync(async db => (await db.SpaceInvites.SingleAsync(i => i.InviteId == expired.InviteId))
            .ExpiresAt = DateTimeOffset.UtcNow.AddMinutes(-1));
        var usedUp = await CreateInviteAsync(owner.Http, space.SpaceId, keyEpoch: 2, maxUses: 1);
        (await JoinByInviteAsync(first.Http, usedUp)).StatusCode.Should().Be(HttpStatusCode.OK);
        var deleted = await CreateInviteAsync(owner.Http, other.SpaceId);
        (await owner.Http.DeleteAsync($"/spaces/{other.SpaceId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        var malformed = new { inviteId = good.InviteId, authToken = "not base64 !" };

        var cases = new (string Name, object Body)[]
        {
            ("unknown", unknown.Access), ("wrong token", wrongToken.Access), ("malformed token", malformed),
            ("revoked", revoked.Access), ("expired", expired.Access), ("used up", usedUp.Access),
            ("stale", stale.Access), ("deleted space", deleted.Access)
        };
        foreach (var (name, body) in cases)
            foreach (var path in new[] { "/spaces/invites/preview", "/spaces/join" })
            {
                var response = await outsider.Http.PostAsJsonAsync(path, body);
                response.StatusCode.Should().Be(HttpStatusCode.NotFound, $"{name} at {path}");
                (await response.Content.ReadAsStringAsync()).Should()
                    .Be("""{"error":"invite_not_found","code":"invite_not_found"}""", $"{name} at {path}");
            }

        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == outsider.Id))).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == usedUp.InviteId)))
            .Uses.Should().Be(1);
        // Control: the same requester succeeds with the usable invite.
        (await PreviewInviteAsync(outsider.Http, good)).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Invite_goes_stale_at_a_rotation_until_its_creator_rewraps_it()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var joiner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, admin.Id);
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var ownersInvite = await CreateInviteAsync(owner.Http, space.SpaceId);
        var adminsInvite = await CreateInviteAsync(admin.Http, space.SpaceId);

        // The rotator re-wraps its own invite in the commit; the admin's goes stale.
        var newGrant = WrappedGrant();
        await RotateAsync(owner.Http, space.SpaceId, space.SpaceId, 2,
            invites: [new { inviteId = ownersInvite.InviteId, wrappedKey = newGrant },
                new { inviteId = adminsInvite.InviteId, wrappedKey = WrappedGrant() }]);

        var list = await owner.Http.GetFromJsonAsync<JsonElement>($"/spaces/{space.SpaceId}/invites");
        var byId = list.EnumerateArray().ToDictionary(i => i.GetProperty("inviteId").GetGuid());
        byId[ownersInvite.InviteId].GetProperty("stale").GetBoolean().Should().BeFalse();
        byId[ownersInvite.InviteId].GetProperty("keyEpoch").GetInt32().Should().Be(2);
        byId[adminsInvite.InviteId].GetProperty("stale").GetBoolean().Should().BeTrue();
        byId[adminsInvite.InviteId].GetProperty("keyEpoch").GetInt32().Should().Be(1);

        var preview = await (await PreviewInviteAsync(joiner.Http, ownersInvite)).Content.ReadFromJsonAsync<JsonElement>();
        preview.GetProperty("wrappedKey").GetString().Should().Be(newGrant);
        preview.GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(2);
        await ShouldBeErrorAsync(await PreviewInviteAsync(joiner.Http, adminsInvite), HttpStatusCode.NotFound,
            "invite_not_found");

        var url = $"/spaces/{space.SpaceId}/invites/{adminsInvite.InviteId}/key";
        // Only the creator holds the link secret.
        await ShouldBeErrorAsync(await owner.Http.PutAsJsonAsync(url, new { wrappedKey = WrappedGrant(), keyEpoch = 2 }),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await admin.Http.PutAsJsonAsync(url, new { wrappedKey = WrappedGrant(), keyEpoch = 1 }),
            HttpStatusCode.Conflict, "stale_key_epoch");
        await ShouldBeErrorAsync(await admin.Http.PutAsJsonAsync(url, new { wrappedKey = "AAAA", keyEpoch = 2 }),
            HttpStatusCode.BadRequest, "invalid_invite");
        var rewrap = await admin.Http.PutAsJsonAsync(url, new { wrappedKey = WrappedGrant(), keyEpoch = 2 });
        rewrap.StatusCode.Should().Be(HttpStatusCode.OK, await rewrap.Content.ReadAsStringAsync());
        (await rewrap.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("stale").GetBoolean().Should().BeFalse();

        (await JoinByInviteAsync(joiner.Http, adminsInvite)).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Create_rules_and_errors()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var companion = await DeviceAsync();
        var outsider = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        await LinkAsync(owner.Id, companion.Id);

        // membersCanInvite is off by default.
        await ShouldBeErrorAsync(await PostInviteAsync(member.Http, space.SpaceId, NewInvite()),
            HttpStatusCode.Forbidden, "not_allowed");
        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { membersCanInvite = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await PostInviteAsync(member.Http, space.SpaceId, NewInvite())).StatusCode.Should().Be(HttpStatusCode.Created);
        // "No expiry" is for owner and admins; bots never invite; companions never manage.
        await ShouldBeErrorAsync(await PostInviteAsync(member.Http, space.SpaceId, NewInvite(), noExpiry: true),
            HttpStatusCode.Forbidden, "not_allowed");
        (await PostInviteAsync(owner.Http, space.SpaceId, NewInvite(), noExpiry: true))
            .StatusCode.Should().Be(HttpStatusCode.Created);
        await ShouldBeErrorAsync(await PostInviteAsync(bot.Http, space.SpaceId, NewInvite()),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PostInviteAsync(companion.Http, space.SpaceId, NewInvite()),
            HttpStatusCode.Forbidden, "companion_cannot_manage_groups");
        await ShouldBeErrorAsync(await PostInviteAsync(outsider.Http, space.SpaceId, NewInvite()),
            HttpStatusCode.NotFound, "space_not_found");

        var url = $"/spaces/{space.SpaceId}/invites";
        var token = NewInvite().AuthToken;
        object Body(string? hash = null, string? wrapped = null, int? maxUses = null, DateTimeOffset? expiresAt = null,
            int keyEpoch = 1, Guid? id = null) => new
        {
            inviteId = id ?? Guid.NewGuid(), authTokenHash = hash ?? AuthTokenHashOf(token),
            wrappedKey = wrapped ?? WrappedGrant(), keyEpoch, maxUses,
            expiresAt = expiresAt ?? DateTimeOffset.UtcNow.AddDays(1)
        };
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(hash: Convert.ToBase64String(new byte[31]))),
            HttpStatusCode.BadRequest, "invalid_invite");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(wrapped: Convert.ToBase64String(new byte[321]))),
            HttpStatusCode.BadRequest, "invalid_invite");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(maxUses: 0)),
            HttpStatusCode.BadRequest, "invalid_invite");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(maxUses: 1001)),
            HttpStatusCode.BadRequest, "invalid_invite");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(expiresAt: DateTimeOffset.UtcNow.AddDays(31))),
            HttpStatusCode.BadRequest, "invalid_invite");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(expiresAt: DateTimeOffset.UtcNow.AddMinutes(-1))),
            HttpStatusCode.BadRequest, "invalid_invite");
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(keyEpoch: 2)),
            HttpStatusCode.Conflict, "stale_key_epoch");
        var taken = await CreateInviteAsync(owner.Http, space.SpaceId);
        await ShouldBeErrorAsync(await owner.Http.PostAsJsonAsync(url, Body(id: taken.InviteId)),
            HttpStatusCode.Conflict, "invite_exists");

        // 50 alive invites per space; a revoked one frees a place.
        var alive = await QueryDbAsync(db => db.SpaceInvites.CountAsync(i => i.SpaceId == space.SpaceId));
        for (var i = alive; i < 50; i++) await CreateInviteAsync(owner.Http, space.SpaceId);
        await ShouldBeErrorAsync(await PostInviteAsync(owner.Http, space.SpaceId, NewInvite()),
            HttpStatusCode.Conflict, "invite_limit");
        (await owner.Http.DeleteAsync($"{url}/{taken.InviteId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await PostInviteAsync(owner.Http, space.SpaceId, NewInvite())).StatusCode.Should().Be(HttpStatusCode.Created);

        // AC-A17: no invite while the space key waits for a rotation.
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{member.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        await ShouldBeErrorAsync(await PostInviteAsync(owner.Http, space.SpaceId, NewInvite()),
            HttpStatusCode.Conflict, "rekey_pending");
    }

    [Fact]
    public async Task List_and_revoke_follow_the_visibility_rules()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var other = await DeviceAsync();
        var companion = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, other.Id);
        await LinkAsync(member.Id, companion.Id);
        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { membersCanInvite = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var ownersInvite = await CreateInviteAsync(owner.Http, space.SpaceId, allowBots: true);
        var membersInvite = await CreateInviteAsync(member.Http, space.SpaceId);
        var url = $"/spaces/{space.SpaceId}/invites";

        var all = await owner.Http.GetFromJsonAsync<JsonElement>(url);
        all.GetArrayLength().Should().Be(2);
        var row = all.EnumerateArray().Single(i => i.GetProperty("inviteId").GetGuid() == ownersInvite.InviteId);
        row.GetProperty("allowBots").GetBoolean().Should().BeTrue();
        row.GetProperty("createdBy").GetGuid().Should().Be(owner.Id);
        row.GetProperty("uses").GetInt32().Should().Be(0);
        row.GetProperty("revoked").GetBoolean().Should().BeFalse();
        // Key material never leaves the server through the list.
        row.TryGetProperty("wrappedKey", out _).Should().BeFalse();
        row.TryGetProperty("authTokenHash", out _).Should().BeFalse();

        var own = await member.Http.GetFromJsonAsync<JsonElement>(url);
        own.EnumerateArray().Select(i => i.GetProperty("inviteId").GetGuid()).Should().Equal(membersInvite.InviteId);
        (await companion.Http.GetFromJsonAsync<JsonElement>(url)).GetArrayLength().Should().Be(1, "a companion reads");
        (await other.Http.GetFromJsonAsync<JsonElement>(url)).GetArrayLength().Should().Be(0);

        await ShouldBeErrorAsync(await other.Http.DeleteAsync($"{url}/{membersInvite.InviteId}"),
            HttpStatusCode.NotFound, "invite_not_found");
        await ShouldBeErrorAsync(await companion.Http.DeleteAsync($"{url}/{membersInvite.InviteId}"),
            HttpStatusCode.Forbidden, "companion_cannot_manage_groups");
        await ShouldBeErrorAsync(await owner.Http.DeleteAsync($"{url}/{Guid.NewGuid()}"),
            HttpStatusCode.NotFound, "invite_not_found");
        (await owner.Http.DeleteAsync($"{url}/{membersInvite.InviteId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await member.Http.DeleteAsync($"{url}/{membersInvite.InviteId}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent, "revoking twice is idempotent");
        (await member.Http.GetFromJsonAsync<JsonElement>(url))[0].GetProperty("revoked").GetBoolean().Should().BeTrue();
    }

    [Fact]
    public async Task Removal_revokes_the_invites_the_member_created()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var joiner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { membersCanInvite = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var membersInvite = await CreateInviteAsync(member.Http, space.SpaceId);
        var ownersInvite = await CreateInviteAsync(owner.Http, space.SpaceId);

        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{member.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);

        (await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == membersInvite.InviteId)))
            .RevokedAt.Should().NotBeNull();
        (await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == ownersInvite.InviteId)))
            .RevokedAt.Should().BeNull();
        await ShouldBeErrorAsync(await JoinByInviteAsync(joiner.Http, membersInvite), HttpStatusCode.NotFound,
            "invite_not_found");
        // Joining stays possible while RekeyPending: the owner's link carries the current key.
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeTrue();
        (await JoinByInviteAsync(joiner.Http, ownersInvite)).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Bot_joins_only_through_an_invite_that_allows_bots_and_lands_in_the_default_channel()
    {
        var owner = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        var humansOnly = await CreateInviteAsync(owner.Http, space.SpaceId);
        var botsWelcome = await CreateInviteAsync(owner.Http, space.SpaceId, allowBots: true);

        // AC-G9.
        await ShouldBeErrorAsync(await PreviewInviteAsync(bot.Http, humansOnly), HttpStatusCode.Forbidden,
            "bots_not_allowed");
        await ShouldBeErrorAsync(await JoinByInviteAsync(bot.Http, humansOnly), HttpStatusCode.Forbidden,
            "bots_not_allowed");
        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == bot.Id))).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == humansOnly.InviteId)))
            .Uses.Should().Be(0);

        (await JoinByInviteAsync(bot.Http, botsWelcome)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await ChannelMembersAsync(space.DefaultChannelId)).Should().Contain(m => m.DeviceId == bot.Id);
        (await ChannelMembersAsync(open)).Should().NotContain(m => m.DeviceId == bot.Id,
            "bots are added to other channels one by one (D11)");
        var roster = await GetSpaceAsync(owner.Http, space.SpaceId);
        roster.GetProperty("members").EnumerateArray().Single(m => m.GetProperty("deviceId").GetGuid() == bot.Id)
            .GetProperty("isBot").GetBoolean().Should().BeTrue();
    }

    [Fact]
    public async Task Join_is_atomic_under_admission_capacity_and_limits()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var b = await DeviceAsync();
        var big = await DeviceAsync();
        var companion = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        var invite = await CreateInviteAsync(owner.Http, space.SpaceId);
        var version = (await SpaceRowAsync(space.SpaceId)).MemberVersion;

        // AC-A21 at join: b may not talk to a, who is in the default channel.
        await EnrollStrictAsync(a.Id, b.Id);
        await ShouldBeErrorAsync(await JoinByInviteAsync(b.Http, invite), HttpStatusCode.Conflict,
            "business_conversation_required");
        // AC-A22 at join: an identity whose devices would push a channel over 256.
        await AddCompanionRowsAsync(big.Id, 255);
        await ShouldBeErrorAsync(await JoinByInviteAsync(big.Http, invite), HttpStatusCode.Conflict,
            "space_device_limit");
        // A companion never joins by link (management stays on the primary).
        await LinkAsync(owner.Id, companion.Id);
        await ShouldBeErrorAsync(await JoinByInviteAsync(companion.Http, invite), HttpStatusCode.Forbidden,
            "companion_cannot_manage_groups");

        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == b.Id || m.DeviceId == big.Id)))
            .Should().BeFalse();
        (await QueryDbAsync(db => db.GroupMembers.AnyAsync(m => m.DeviceId == b.Id || m.DeviceId == big.Id)))
            .Should().BeFalse();
        (await SpaceRowAsync(space.SpaceId)).MemberVersion.Should().Be(version);
        (await QueryDbAsync(db => db.SpaceInvites.AsNoTracking().SingleAsync(i => i.InviteId == invite.InviteId)))
            .Uses.Should().Be(0);
    }

    [Fact]
    public async Task Join_refuses_a_full_space()
    {
        var owner = await DeviceAsync();
        var joiner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var invite = await CreateInviteAsync(owner.Http, space.SpaceId);
        // 99 more members as bare rows: the API path for each would be slow.
        await WithDbAsync(async db =>
        {
            var now = DateTimeOffset.UtcNow;
            foreach (var id in await AddBareDevicesAsync(db, 99))
                db.SpaceMembers.Add(new Models.SpaceMember { SpaceId = space.SpaceId, DeviceId = id, Role = "member", JoinedAt = now });
        });
        await ShouldBeErrorAsync(await JoinByInviteAsync(joiner.Http, invite), HttpStatusCode.Conflict, "space_full");
    }

    private static async Task<List<Guid>> AddBareDevicesAsync(Data.AppDbContext db, int count)
    {
        var ids = Enumerable.Range(0, count).Select(_ => Guid.NewGuid()).ToList();
        foreach (var id in ids)
            db.Devices.Add(new Models.Device
            {
                DeviceId = id, UserHandle = "CT-" + id.ToString("N")[..9].ToUpperInvariant(), IdentityKey = [1],
                SignedPreKey = [2], DeviceSecretHash = new byte[32], CreatedAt = DateTimeOffset.UtcNow,
                LastSeenAt = DateTimeOffset.UtcNow
            });
        await db.SaveChangesAsync();
        return ids;
    }

    [Fact]
    public async Task Cleanup_purges_dead_invites_30_days_later_and_keeps_live_and_stale_ones()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var oldRevoked = await CreateInviteAsync(owner.Http, space.SpaceId);
        var freshRevoked = await CreateInviteAsync(owner.Http, space.SpaceId);
        var oldExpired = await CreateInviteAsync(owner.Http, space.SpaceId);
        var oldUsedUp = await CreateInviteAsync(owner.Http, space.SpaceId, maxUses: 1);
        var live = await CreateInviteAsync(owner.Http, space.SpaceId);
        var stale = await CreateInviteAsync(owner.Http, space.SpaceId);
        var longAgo = DateTimeOffset.UtcNow.AddDays(-31);
        await WithDbAsync(async db =>
        {
            var rows = await db.SpaceInvites.Where(i => i.SpaceId == space.SpaceId).ToDictionaryAsync(i => i.InviteId);
            rows[oldRevoked.InviteId].RevokedAt = longAgo;
            rows[freshRevoked.InviteId].RevokedAt = DateTimeOffset.UtcNow.AddDays(-1);
            rows[oldExpired.InviteId].ExpiresAt = longAgo;
            rows[oldUsedUp.InviteId].Uses = 1;
            rows[oldUsedUp.InviteId].LastUsedAt = longAgo;
            rows[stale.InviteId].KeyEpoch = 0;
        });

        var cleanup = Factory.Services.GetServices<IHostedService>().OfType<SpaceCleanupService>().Single();
        var purged = await cleanup.RunOnceAsync(CancellationToken.None);

        purged.Invites.Should().Be(3);
        (await QueryDbAsync(db => db.SpaceInvites.Select(i => i.InviteId).ToListAsync()))
            .Should().BeEquivalentTo(new[] { freshRevoked.InviteId, live.InviteId, stale.InviteId });
    }

    [Fact]
    public async Task Preview_and_join_use_the_auth_rate_policy()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var invite = await CreateInviteAsync(owner.Http, space.SpaceId);
        // A host with the production policy shape but a tiny limit: the third
        // attempt from the same address within the minute is refused.
        await using var strict = Factory.WithWebHostBuilder(b => b.UseSetting("RateLimiting:AuthPermitLimit", "2"));
        var client = strict.CreateClient();
        client.DefaultRequestHeaders.Authorization = owner.Http.DefaultRequestHeaders.Authorization;
        var statuses = new List<HttpStatusCode>();
        for (var i = 0; i < 3; i++)
            statuses.Add((await client.PostAsJsonAsync("/spaces/invites/preview", invite.Access)).StatusCode);
        statuses.Should().Contain(HttpStatusCode.TooManyRequests);
    }
}
