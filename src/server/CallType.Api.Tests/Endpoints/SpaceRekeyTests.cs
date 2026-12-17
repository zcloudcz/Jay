// ---------------------------------------------------------------------------
// SpaceRekeyTests.cs - A17 staged rekey and the visibility change (S05)
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 6.4 and 6.6. AC-A16 (server part): RekeyPending is
// never cleared while a blob of the scope is under the old epoch; a commit is
// refused when incomplete, after a membership change (add and removal), on a
// version conflict and for the losing rotator; a failure injected in the
// middle of the commit leaves nothing changed. AC-A24 (server part): repeated
// visibility changes keep the channel key epoch growing and move the blobs to
// the key kind of the current visibility.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Npgsql;
using CallType.Api.Data;
using CallType.Api.Services;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceRekeyTests : SpaceTestBase
{
    [Fact]
    public async Task Space_rotation_after_a_removal_replaces_every_slot_in_one_commit()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, leaver.Id);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [member.Id]);
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeTrue();
        var (hub, events) = await ListenAsync(member.Token);

        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        begun.GetProperty("memberVersion").GetInt64().Should().Be((await SpaceRowAsync(space.SpaceId)).MemberVersion);
        begun.GetProperty("expiresAt").GetDateTimeOffset().Should().BeCloseTo(DateTimeOffset.UtcNow.AddHours(24),
            TimeSpan.FromMinutes(1));
        // Space state + canvas and every OPEN channel's blobs; never a private channel.
        begun.GetProperty("slots").EnumerateArray()
            .Select(s => (s.GetProperty("scopeId").GetGuid(), s.GetProperty("kind").GetString()))
            .Should().BeEquivalentTo(new[]
            {
                (space.SpaceId, "state"), (space.SpaceId, "canvas"), (space.DefaultChannelId, "state"), (open, "state")
            });

        await StageAllAsync(owner.Http, space.SpaceId, begun);
        // Staged, not committed: nothing visible moved and the flag stays.
        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(1);
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeTrue();
        (await BlobRowAsync(space.SpaceId, open, "state"))!.KeyEpoch.Should().Be(1);

        var commit = await CommitRekeyAsync(owner.Http, space.SpaceId, begun);
        commit.StatusCode.Should().Be(HttpStatusCode.OK, await commit.Content.ReadAsStringAsync());
        var done = await commit.Content.ReadFromJsonAsync<JsonElement>();
        done.GetProperty("scopeId").GetGuid().Should().Be(space.SpaceId);
        done.GetProperty("epoch").GetInt32().Should().Be(2);

        var row = await SpaceRowAsync(space.SpaceId);
        row.KeyEpoch.Should().Be(2);
        row.RekeyPending.Should().BeFalse();
        row.RekeyPendingSince.Should().BeNull();
        // No blob of the scope is left under the old epoch (no lazy re-seal).
        var blobs = await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking().Where(b => b.SpaceId == space.SpaceId).ToListAsync());
        foreach (var blob in blobs.Where(b => b.ScopeId != priv))
        {
            blob.KeyEpoch.Should().Be(2);
            blob.UpdatedBy.Should().Be(owner.Id);
            blob.AuthorRole.Should().Be("owner");
            blob.KeyKind.Should().Be(blob.ScopeId == space.SpaceId ? "s" : "o");
        }
        blobs.Single(b => b.ScopeId == space.SpaceId && b.Kind == "canvas").Version.Should().Be(2);
        blobs.Single(b => b.ScopeId == priv).KeyKind.Should().Be("p", "a private channel has its own key");
        (await QueryDbAsync(db => db.SpaceRekeys.AnyAsync())).Should().BeFalse("staged rows go at commit");
        (await QueryDbAsync(db => db.SpaceRekeyBlobs.AnyAsync())).Should().BeFalse();

        var dto = await GetSpaceAsync(member.Http, space.SpaceId);
        dto.GetProperty("keyEpoch").GetInt32().Should().Be(2);
        dto.GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(2);
        dto.GetProperty("key").GetProperty("signer").GetGuid().Should().Be(owner.Id);
        (await SettleAsync(events)).Should().Contain(e => e.GetProperty("reason").GetString() == "key"
            && e.GetProperty("scopeId").GetGuid() == space.SpaceId);
        await hub.DisposeAsync();

        // The removed member gets nothing of the new scope.
        await ShouldBeErrorAsync(await leaver.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{space.SpaceId}/state"),
            HttpStatusCode.NotFound, "space_not_found");
    }

    [Fact]
    public async Task Companion_of_the_owner_rotates_the_space_key_and_signs_as_itself()
    {
        // Spec 2026-12-17-any-device-management C1: the identity's role
        // authorizes, the DEVICE is recorded as signer (clients verify the
        // signature with that device's key from the signed device list).
        var owner = await DeviceAsync();
        var web = await DeviceAsync();
        var member = await DeviceAsync();
        var memberWeb = await DeviceAsync();
        await LinkAsync(owner.Id, web.Id);
        await LinkAsync(member.Id, memberWeb.Id);
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);

        await ShouldBeErrorAsync(await BeginRekeyRawAsync(memberWeb.Http, space.SpaceId, space.SpaceId, 2),
            HttpStatusCode.Forbidden, "not_allowed");
        var begun = await BeginRekeyAsync(web.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(web.Http, space.SpaceId, begun);
        var commit = await CommitRekeyAsync(web.Http, space.SpaceId, begun);
        commit.StatusCode.Should().Be(HttpStatusCode.OK, await commit.Content.ReadAsStringAsync());

        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(2);
        var key = (await GetSpaceAsync(member.Http, space.SpaceId)).GetProperty("key");
        key.GetProperty("signer").GetGuid().Should().Be(web.Id);
        key.GetProperty("signerRole").GetString().Should().Be("owner");
        var state = await BlobRowAsync(space.SpaceId, space.SpaceId, "state");
        (state!.UpdatedBy, state.AuthorRole, state.KeyEpoch).Should().Be((web.Id, "owner", 2));
    }

    /// <summary>
    /// Review 6: a rekey commit records the caller DEVICE as signer. The
    /// identity check under the space row lock only proves the identity at
    /// that instant: a PUT device-list could remove the companion right
    /// after it and look for what the device signed BEFORE the commit was
    /// visible, leaving a signer outside the list with no pending rotation.
    /// Under the identity fence the two are ordered: either the commit is
    /// visible to the removal (flagged, see the lost-signer test), or the
    /// removal is visible to the commit (refused, this test). Same for a
    /// blob write, which records the author device.
    /// </summary>
    [Fact]
    public async Task A_commit_and_a_blob_write_of_a_companion_wait_for_a_device_list_write_in_flight()
    {
        var owner = await DeviceAsync();
        var web = await DeviceAsync();
        await LinkAsync(owner.Id, web.Id);
        var space = await CreateSpaceAsync(owner.Http);
        var begun = await BeginRekeyAsync(web.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(web.Http, space.SpaceId, begun);

        // Holds the device-list write lock like PUT device-list, starts the
        // companion's request, waits until Postgres reports it blocked,
        // removes the companion in the lock holder's transaction, commits.
        async Task<HttpResponseMessage> DuringListWriteAsync(Func<Task<HttpResponseMessage>> request)
        {
            using var scope = Factory.Services.CreateScope();
            var writer = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await using var tx = await writer.Database.BeginTransactionAsync();
            await scope.ServiceProvider.GetRequiredService<DeviceListService>().TakeListLockAsync(default);
            var pending = request();
            var deadline = DateTime.UtcNow.AddSeconds(30);
            while (await QueryDbAsync(db => db.Database.SqlQuery<int>(
                       $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                       .SingleAsync()) == 0)
            {
                pending.IsCompleted.Should().BeFalse("the request must wait for the list write");
                DateTime.UtcNow.Should().BeBefore(deadline);
                await Task.Delay(20);
            }
            await writer.DeviceListMembers.Where(m => m.DeviceId == web.Id).ExecuteDeleteAsync();
            await tx.CommitAsync();
            return await pending;
        }

        await ShouldBeErrorAsync(await DuringListWriteAsync(() => CommitRekeyAsync(web.Http, space.SpaceId, begun)),
            HttpStatusCode.Conflict, "identity_changed");
        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(1);
        (await QueryDbAsync(db => db.SpaceKeyEpochs.AnyAsync(e => e.SignerDeviceId == web.Id))).Should().BeFalse();

        await WithDbAsync(db =>
        {
            db.DeviceListMembers.Add(new CallType.Api.Models.DeviceListMember { DeviceId = web.Id, PrimaryDeviceId = owner.Id });
            return Task.CompletedTask;
        });
        await ShouldBeErrorAsync(
            await DuringListWriteAsync(() => PutBlobAsync(web.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1)),
            HttpStatusCode.Conflict, "identity_changed");
        (await QueryDbAsync(db => db.SpaceBlobs.AnyAsync(b => b.UpdatedBy == web.Id))).Should().BeFalse();
    }

    [Fact]
    public async Task Begin_errors()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var companion = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await LinkAsync(owner.Id, companion.Id);
        var open = await CreateChannelAsync(owner.Http, space.SpaceId, "open");

        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, space.SpaceId, 3),
            HttpStatusCode.Conflict, "stale_key_epoch");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, space.SpaceId, 1),
            HttpStatusCode.Conflict, "stale_key_epoch");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(member.Http, space.SpaceId, space.SpaceId, 2),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, space.SpaceId, 2, withKey: false),
            HttpStatusCode.BadRequest, "invalid_key");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, space.SpaceId, 2, "private"),
            HttpStatusCode.BadRequest, "invalid_visibility");
        // An open channel has no key of its own; the default channel stays open.
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, open, 1),
            HttpStatusCode.BadRequest, "invalid_request");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, open, 1, "open"),
            HttpStatusCode.BadRequest, "invalid_visibility");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, space.DefaultChannelId, 1, "private"),
            HttpStatusCode.Conflict, "default_channel");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, Guid.NewGuid(), 1),
            HttpStatusCode.NotFound, "channel_not_found");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, Guid.NewGuid(), space.SpaceId, 2),
            HttpStatusCode.NotFound, "space_not_found");
    }

    [Fact]
    public async Task Incomplete_commit_is_refused_and_names_the_missing_slots()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(owner.Http, space.SpaceId, begun,
            skip: s => s.GetProperty("scopeId").GetGuid() == space.DefaultChannelId);

        var response = await CommitRekeyAsync(owner.Http, space.SpaceId, begun);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "rekey_incomplete");
        var missing = (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("missing");
        missing.EnumerateArray().Select(m => m.GetProperty("scopeId").GetGuid()).Should().Equal(space.DefaultChannelId);
        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(1);

        // A slot created after begin (a first canvas) must be staged too.
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        response = await CommitRekeyAsync(owner.Http, space.SpaceId, begun);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "rekey_incomplete");
        (await StageAsync(owner.Http, space.SpaceId, begun, space.SpaceId, "canvas", 1)).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        (await CommitRekeyAsync(owner.Http, space.SpaceId, begun)).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Membership_change_since_begin_refuses_the_commit_for_an_add_and_for_a_removal()
    {
        var owner = await DeviceAsync();
        var newcomer = await DeviceAsync();
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, leaver.Id);

        // Addition: the rotator sends K' to the new devices and commits again with the new value.
        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        await AddMemberAsync(owner.Http, space.SpaceId, newcomer.Id);
        var response = await CommitRekeyAsync(owner.Http, space.SpaceId, begun);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "membership_changed");
        var current = (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("memberVersion").GetInt64();
        current.Should().Be((await SpaceRowAsync(space.SpaceId)).MemberVersion);
        (await CommitRekeyAsync(owner.Http, space.SpaceId, begun, memberVersion: current)).StatusCode
            .Should().Be(HttpStatusCode.OK);

        // Removal: K' reached the removed identity; the server refuses the old value and the client starts over.
        begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 3);
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        await ShouldBeErrorAsync(await CommitRekeyAsync(owner.Http, space.SpaceId, begun), HttpStatusCode.Conflict,
            "membership_changed");
        var row = await SpaceRowAsync(space.SpaceId);
        row.KeyEpoch.Should().Be(2);
        row.RekeyPending.Should().BeTrue();
        // Beginning again (same device) replaces the attempt; a fresh key commits.
        await RotateAsync(owner.Http, space.SpaceId, space.SpaceId, 3);
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceRekeys.CountAsync())).Should().Be(0);
    }

    [Fact]
    public async Task Version_conflict_at_stage_and_at_commit()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(owner.Http, space.SpaceId, begun);

        // A voluntary rotation does not block writes; a write after staging wins the slot.
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 1, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        var response = await CommitRekeyAsync(owner.Http, space.SpaceId, begun);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "version_conflict");
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("scopeId").GetGuid().Should().Be(space.SpaceId);
        body.GetProperty("kind").GetString().Should().Be("state");
        body.GetProperty("current").GetProperty("version").GetInt64().Should().Be(2);
        await ShouldBeErrorAsync(await StageAsync(owner.Http, space.SpaceId, begun, space.SpaceId, "state", 1),
            HttpStatusCode.Conflict, "version_conflict");
        await ShouldBeErrorAsync(await StageAsync(owner.Http, space.SpaceId, begun, Guid.NewGuid(), "state", 1),
            HttpStatusCode.BadRequest, "invalid_slot");

        (await StageAsync(owner.Http, space.SpaceId, begun, space.SpaceId, "state", 2)).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        (await CommitRekeyAsync(owner.Http, space.SpaceId, begun)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await BlobRowAsync(space.SpaceId, space.SpaceId, "state"))!.Version.Should().Be(3);
    }

    [Fact]
    public async Task Two_rotators_one_waits_then_takes_over_and_exactly_one_commit_wins()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, admin.Id);
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        var first = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(admin.Http, space.SpaceId, space.SpaceId, 2),
            HttpStatusCode.Conflict, "rekey_in_progress");
        // The first rotator went quiet for over 10 minutes: another admin may begin.
        await WithDbAsync(async db => (await db.SpaceRekeys.SingleAsync()).StartedAt = DateTimeOffset.UtcNow.AddMinutes(-11));
        var second = await BeginRekeyAsync(admin.Http, space.SpaceId, space.SpaceId, 2);
        // A rotator cannot touch another device's rekey.
        await ShouldBeErrorAsync(await CommitRekeyAsync(admin.Http, space.SpaceId, first), HttpStatusCode.NotFound,
            "rekey_not_found");

        await StageAllAsync(owner.Http, space.SpaceId, first);
        await StageAllAsync(admin.Http, space.SpaceId, second);
        (await CommitRekeyAsync(owner.Http, space.SpaceId, first)).StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await CommitRekeyAsync(admin.Http, space.SpaceId, second), HttpStatusCode.Conflict,
            "stale_key_epoch");
        var keys = await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking()
            .Where(k => k.ScopeId == space.SpaceId && k.Epoch == 2).ToListAsync());
        keys.Should().ContainSingle().Which.SignerDeviceId.Should().Be(owner.Id);
    }

    [Fact]
    public async Task Expired_rekey_cannot_stage_or_commit_and_is_purged()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        await WithDbAsync(async db => (await db.SpaceRekeys.SingleAsync()).ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(-1));

        await ShouldBeErrorAsync(await StageAsync(owner.Http, space.SpaceId, begun, space.SpaceId, "state", 1),
            HttpStatusCode.NotFound, "rekey_not_found");
        await ShouldBeErrorAsync(await CommitRekeyAsync(owner.Http, space.SpaceId, begun), HttpStatusCode.NotFound,
            "rekey_not_found");
        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(1);

        var cleanup = Factory.Services.GetServices<IHostedService>().OfType<SpaceCleanupService>().Single();
        (await cleanup.RunOnceAsync(CancellationToken.None)).Rekeys.Should().Be(1);
        (await QueryDbAsync(db => db.SpaceRekeyBlobs.AnyAsync())).Should().BeFalse();
        // An expired attempt of another device no longer blocks a new begin.
        (await BeginRekeyRawAsync(owner.Http, space.SpaceId, space.SpaceId, 2)).StatusCode
            .Should().Be(HttpStatusCode.Created);
    }

    [Fact]
    public async Task Failure_injected_mid_commit_leaves_nothing_changed()
    {
        var owner = await DeviceAsync();
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, leaver.Id);
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        var before = await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking().Where(b => b.SpaceId == space.SpaceId)
            .OrderBy(b => b.ScopeId).ThenBy(b => b.Kind).Select(b => new { b.ScopeId, b.Kind, b.Version, b.KeyEpoch })
            .ToListAsync());

        // The key epoch row is written in the same SaveChanges as the blob
        // replacements and the epoch move: a trigger makes that statement fail.
        await ExecAsync("""
            CREATE FUNCTION s05_fail() RETURNS trigger AS $$ BEGIN RAISE EXCEPTION 's05 injected'; END $$ LANGUAGE plpgsql;
            CREATE TRIGGER s05_fail BEFORE INSERT ON "SpaceKeyEpochs" FOR EACH ROW EXECUTE FUNCTION s05_fail();
            """);
        // The test host either rethrows the server exception or answers 500
        // with the developer exception text; both name the injected failure.
        string outcome;
        try
        {
            var response = await CommitRekeyAsync(owner.Http, space.SpaceId, begun);
            outcome = $"{(int)response.StatusCode} {await response.Content.ReadAsStringAsync()}";
        }
        catch (Exception ex) { outcome = ex.ToString(); }
        outcome.Should().Contain("s05 injected");

        var row = await SpaceRowAsync(space.SpaceId);
        row.KeyEpoch.Should().Be(1);
        row.RekeyPending.Should().BeTrue("the flag is cleared only together with every blob");
        (await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking().Where(b => b.SpaceId == space.SpaceId)
            .OrderBy(b => b.ScopeId).ThenBy(b => b.Kind).Select(b => new { b.ScopeId, b.Kind, b.Version, b.KeyEpoch })
            .ToListAsync())).Should().BeEquivalentTo(before, o => o.WithStrictOrdering());
        (await QueryDbAsync(db => db.SpaceRekeyBlobs.CountAsync())).Should().Be(before.Count, "the staged rows survive");

        // The same device resumes from its outbox and completes.
        await ExecAsync("""DROP TRIGGER s05_fail ON "SpaceKeyEpochs"; DROP FUNCTION s05_fail();""");
        (await CommitRekeyAsync(owner.Http, space.SpaceId, begun)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeFalse();
    }

    private async Task ExecAsync(string sql)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await db.Database.ExecuteSqlRawAsync(sql);
    }

    [Fact]
    public async Task Private_channel_rotation_after_a_removal()
    {
        var owner = await DeviceAsync();
        var manager = await DeviceAsync();
        var member = await DeviceAsync();
        var leaver = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { manager, member, leaver, bot })
            await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        var priv = await CreateChannelAsync(manager.Http, space.SpaceId, "private", [member.Id, leaver.Id],
            bots: [bot.Id]);
        (await manager.Http.DeleteAsync($"/groups/{priv}/members/{leaver.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await GroupRowAsync(priv))!.RekeyPending.Should().BeTrue();

        // A plain member, a bot and the owner outside the channel may not rotate it.
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(member.Http, space.SpaceId, priv, 2),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(bot.Http, space.SpaceId, priv, 2),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, priv, 2),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(leaver.Http, space.SpaceId, priv, 2),
            HttpStatusCode.NotFound, "channel_not_found");

        var begun = await BeginRekeyAsync(manager.Http, space.SpaceId, priv, 2);
        begun.GetProperty("slots").EnumerateArray().Select(s => s.GetProperty("scopeId").GetGuid())
            .Should().Equal(priv);
        await StageAllAsync(manager.Http, space.SpaceId, begun);
        (await CommitRekeyAsync(manager.Http, space.SpaceId, begun)).StatusCode.Should().Be(HttpStatusCode.OK);

        var group = await GroupRowAsync(priv);
        group!.KeyEpoch.Should().Be(2);
        group.RekeyPending.Should().BeFalse();
        var blob = await BlobRowAsync(space.SpaceId, priv, "state");
        blob!.KeyKind.Should().Be("p");
        blob.KeyEpoch.Should().Be(2);
        blob.AuthorRole.Should().Be("manager");
        (await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking().SingleAsync(k => k.ScopeId == priv && k.Epoch == 2)))
            .SignerRole.Should().Be("manager");
        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(1, "the space key is a different scope");
        (await member.Http.GetFromJsonAsync<JsonElement>($"/spaces/{space.SpaceId}"))
            .GetProperty("channels").EnumerateArray().Single(c => c.GetProperty("groupId").GetGuid() == priv)
            .GetProperty("key").GetProperty("epoch").GetInt32().Should().Be(2);
    }

    [Fact]
    public async Task Visibility_changes_both_ways_and_repeated_keep_the_epoch_growing()
    {
        var owner = await DeviceAsync();
        var manager = await DeviceAsync();
        var other = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { manager, other, bot })
            await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        var channel = await CreateChannelAsync(manager.Http, space.SpaceId, "open", bots: [bot.Id]);
        // canvasEdit admins: the channel manager is an admin of its channel
        // (AC-F4), another member is not.
        (await PutBlobAsync(other.Http, space.SpaceId, channel, "canvas", 0, 1)).StatusCode
            .Should().Be(HttpStatusCode.Forbidden, "canvasEdit admins");
        (await PutBlobAsync(manager.Http, space.SpaceId, channel, "canvas", 0, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        (await BlobRowAsync(space.SpaceId, channel, "canvas"))!.AuthorRole.Should().Be("manager");
        (await PutBlobAsync(owner.Http, space.SpaceId, channel, "canvas", 1, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        var members = (await ChannelMembersAsync(channel)).Select(m => m.DeviceId).ToList();
        members.Should().BeEquivalentTo(new[] { owner.Id, manager.Id, other.Id, bot.Id });

        // open -> private: first own key (epoch 1); the members stay.
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(other.Http, space.SpaceId, channel, 1, "private"),
            HttpStatusCode.Forbidden, "not_allowed");
        var begun = await BeginRekeyAsync(manager.Http, space.SpaceId, channel, 1, "private");
        begun.GetProperty("slots").GetArrayLength().Should().Be(2);
        await StageAllAsync(manager.Http, space.SpaceId, begun);
        (await CommitRekeyAsync(manager.Http, space.SpaceId, begun)).StatusCode.Should().Be(HttpStatusCode.OK);
        var group = await GroupRowAsync(channel);
        group!.Visibility.Should().Be("private");
        group.KeyEpoch.Should().Be(1);
        (await ChannelMembersAsync(channel)).Select(m => m.DeviceId).Should().BeEquivalentTo(members);
        foreach (var kind in new[] { "state", "canvas" })
        {
            var blob = await BlobRowAsync(space.SpaceId, channel, kind);
            (blob!.KeyKind, blob.KeyEpoch).Should().Be(("p", 1));
        }
        // A canvas re-sealed by a plain manager is recorded as the manager's write.
        (await BlobRowAsync(space.SpaceId, channel, "canvas"))!.AuthorRole.Should().Be("manager");

        // A member who joins now does not enter it.
        var later = await DeviceAsync();
        await AddMemberAsync(owner.Http, space.SpaceId, later.Id);
        (await ChannelMembersAsync(channel)).Should().NotContain(m => m.DeviceId == later.Id);

        // private -> open: blobs move to the derived key (kind o, SPACE epoch),
        // every human member enters, the channel epoch is kept (never reset).
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(manager.Http, space.SpaceId, channel, 2, "open", withKey: false),
            HttpStatusCode.Conflict, "stale_key_epoch");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(manager.Http, space.SpaceId, channel, 1, "open"),
            HttpStatusCode.BadRequest, "invalid_key");
        var (hub, events) = await ListenAsync(later.Token);
        await RotateAsync(manager.Http, space.SpaceId, channel, 1, "open");
        group = await GroupRowAsync(channel);
        group!.Visibility.Should().Be("open");
        group.KeyEpoch.Should().Be(1);
        (await ChannelMembersAsync(channel)).Should().Contain(m => m.DeviceId == later.Id);
        (await BlobRowAsync(space.SpaceId, channel, "state"))!.KeyKind.Should().Be("o");
        (await SettleAsync(events)).Should().Contain(e => e.GetProperty("reason").GetString() == "channels"
            && e.GetProperty("scopeId").GetGuid() == channel);
        await hub.DisposeAsync();

        // open -> private again: the next epoch is 2, never 1 again.
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(manager.Http, space.SpaceId, channel, 1, "private"),
            HttpStatusCode.Conflict, "stale_key_epoch");
        await RotateAsync(manager.Http, space.SpaceId, channel, 2, "private");
        group = await GroupRowAsync(channel);
        (group!.Visibility, group.KeyEpoch).Should().Be(("private", 2));
        var state = await BlobRowAsync(space.SpaceId, channel, "state");
        (state!.KeyKind, state.KeyEpoch).Should().Be(("p", 2));
        (await QueryDbAsync(db => db.SpaceKeyEpochs.Where(k => k.ScopeId == channel).Select(k => k.Epoch)
            .OrderBy(e => e).ToListAsync())).Should().Equal(1, 2);
        // Converting to what it already is, is refused.
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(manager.Http, space.SpaceId, channel, 3, "private"),
            HttpStatusCode.BadRequest, "invalid_visibility");
    }

    [Fact]
    public async Task Private_to_open_is_refused_atomically_and_while_the_space_key_is_pending()
    {
        var owner = await DeviceAsync();
        var a = await DeviceAsync();
        var b = await DeviceAsync();
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, a.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, b.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, leaver.Id);
        var channel = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [a.Id]);
        // The organization enrolls a and b later: they may not share a new channel.
        await EnrollStrictAsync(a.Id, b.Id);

        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, channel, 1, "open", withKey: false);
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        await ShouldBeErrorAsync(await CommitRekeyAsync(owner.Http, space.SpaceId, begun), HttpStatusCode.Conflict,
            "business_conversation_required");
        var group = await GroupRowAsync(channel);
        group!.Visibility.Should().Be("private");
        (await ChannelMembersAsync(channel)).Select(m => m.DeviceId).Should().BeEquivalentTo(new[] { owner.Id, a.Id });
        (await BlobRowAsync(space.SpaceId, channel, "state"))!.KeyKind.Should().Be("p");

        // While the space key is pending, staging under the derived key would use a key the removed member holds.
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        await ShouldBeErrorAsync(await CommitRekeyAsync(owner.Http, space.SpaceId, begun,
                memberVersion: (await SpaceRowAsync(space.SpaceId)).MemberVersion),
            HttpStatusCode.Conflict, "rekey_pending");
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, channel, 1, "open", withKey: false),
            HttpStatusCode.Conflict, "rekey_pending");
    }

    [Fact]
    public async Task Removal_since_begin_refuses_the_commit_even_with_the_latest_member_version()
    {
        var owner = await DeviceAsync();
        var manager = await DeviceAsync();
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, manager.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, leaver.Id);
        var priv = await CreateChannelAsync(manager.Http, space.SpaceId, "private", [leaver.Id]);

        // Space scope: K' went to the leaver before it was removed.
        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        var latest = (await SpaceRowAsync(space.SpaceId)).MemberVersion;
        var response = await CommitRekeyAsync(owner.Http, space.SpaceId, begun, memberVersion: latest);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "membership_changed");
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("removed").GetBoolean().Should().BeTrue();
        body.GetProperty("memberVersion").GetInt64().Should().Be(latest);
        // Retrying with the value from the error changes nothing: the key is burnt.
        await ShouldBeErrorAsync(await CommitRekeyAsync(owner.Http, space.SpaceId, begun, memberVersion: latest),
            HttpStatusCode.Conflict, "membership_changed");
        (await SpaceRowAsync(space.SpaceId)).KeyEpoch.Should().Be(1);
        // A fresh begin (new key) commits.
        await RotateAsync(owner.Http, space.SpaceId, space.SpaceId, 2);

        // Private channel scope: a removal from the channel burns its rekey too.
        var other = await DeviceAsync();
        await AddMemberAsync(owner.Http, space.SpaceId, other.Id);
        (await manager.Http.PutAsJsonAsync($"/groups/{priv}/members", new { deviceId = other.Id })).StatusCode
            .Should().Be(HttpStatusCode.OK);
        var epoch = (await GroupRowAsync(priv))!.KeyEpoch + 1;
        begun = await BeginRekeyAsync(manager.Http, space.SpaceId, priv, epoch);
        await StageAllAsync(manager.Http, space.SpaceId, begun);
        (await manager.Http.DeleteAsync($"/groups/{priv}/members/{other.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        latest = (await SpaceRowAsync(space.SpaceId)).MemberVersion;
        response = await CommitRekeyAsync(manager.Http, space.SpaceId, begun, memberVersion: latest);
        await ShouldBeErrorAsync(response, HttpStatusCode.Conflict, "membership_changed");
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("removed").GetBoolean().Should().BeTrue();
        (await GroupRowAsync(priv))!.RekeyPending.Should().BeTrue();
    }

    [Fact]
    public async Task Open_to_private_is_refused_at_commit_when_the_channel_became_the_default()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, admin.Id);
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var channel = await CreateChannelAsync(owner.Http, space.SpaceId, "open");

        var begun = await BeginRekeyAsync(owner.Http, space.SpaceId, channel, 1, "private");
        await StageAllAsync(owner.Http, space.SpaceId, begun);
        (await admin.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/default-channel", new { groupId = channel }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        await ShouldBeErrorAsync(await CommitRekeyAsync(owner.Http, space.SpaceId, begun,
            memberVersion: (await SpaceRowAsync(space.SpaceId)).MemberVersion), HttpStatusCode.Conflict, "default_channel");
        (await GroupRowAsync(channel))!.Visibility.Should().Be("open");
        (await BlobRowAsync(space.SpaceId, channel, "state"))!.KeyKind.Should().Be("o");
    }

    [Fact]
    public async Task Former_manager_cannot_stage_with_an_old_rekey_nor_read_the_current_blob()
    {
        var owner = await DeviceAsync();
        var manager = await DeviceAsync();
        var other = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, manager.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, other.Id);
        var priv = await CreateChannelAsync(manager.Http, space.SpaceId, "private", [other.Id]);
        var begun = await BeginRekeyAsync(manager.Http, space.SpaceId, priv, 2);

        // The owner removes the manager from the channel; it stays a space member.
        (await owner.Http.DeleteAsync($"/groups/{priv}/members/{manager.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);

        // A wrong baseVersion used to answer version_conflict WITH the current blob.
        var response = await StageAsync(manager.Http, space.SpaceId, begun, priv, "state", 99);
        await ShouldBeErrorAsync(response, HttpStatusCode.NotFound, "channel_not_found");
        (await response.Content.ReadAsStringAsync()).Should().NotContain("ciphertext");
    }

    /// <summary>
    /// Review round 2: a space member outside a private channel got 400
    /// invalid_visibility for it and 404 for an unknown id, which told the
    /// two apart. Visibility is decided before the target is validated.
    /// </summary>
    [Fact]
    public async Task Begin_on_a_private_channel_the_caller_is_not_in_answers_like_an_unknown_id()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private");

        foreach (var target in new string?[] { "private", "open", "bogus", null })
            await ShouldBeErrorAsync(await BeginRekeyRawAsync(member.Http, space.SpaceId, priv, 2, target),
                HttpStatusCode.NotFound, "channel_not_found");
        // The owner (a member of it) still gets the validation answer.
        await ShouldBeErrorAsync(await BeginRekeyRawAsync(owner.Http, space.SpaceId, priv, 2, "private"),
            HttpStatusCode.BadRequest, "invalid_visibility");
    }

    // ----- review 5 of 1.5.0: what a companion signed outlives its place on the device list -----

    [Fact]
    public async Task Scopes_signed_or_sealed_by_a_companion_that_is_removed_or_deleted_get_a_pending_rotation()
    {
        var phone = await DeviceAsync();
        var web = await DeviceAsync();
        var desktop = await DeviceAsync();
        await LinkAsync(phone.Id, web.Id, desktop.Id);
        var space = await CreateSpaceAsync(phone.Http);
        // The web signs the key and seals the name of one private channel,
        // the desktop seals the name of an open channel (space scope).
        var byWeb = await CreateChannelAsync(web.Http, space.SpaceId, "private");
        var byPhone = await CreateChannelAsync(phone.Http, space.SpaceId, "private");
        var openByDesktop = await CreateChannelAsync(desktop.Http, space.SpaceId, "open");
        (await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking().SingleAsync(e => e.ScopeId == byWeb)))
            .SignerDeviceId.Should().Be(web.Id);
        (await BlobRowAsync(space.SpaceId, openByDesktop, "state"))!.UpdatedBy.Should().Be(desktop.Id);
        var (hub, events) = await ListenAsync(phone.Token);
        await using var _ = hub;

        // The phone removes the web from its list.
        var put = await phone.Http.PutAsJsonAsync($"/devices/{phone.Id}/device-list", new
        {
            payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(new
            {
                primaryDeviceId = phone.Id, version = 2, devices = new[] { new { deviceId = desktop.Id } }
            })),
            signature = Convert.ToBase64String(new byte[64])
        });
        put.StatusCode.Should().Be(HttpStatusCode.NoContent, await put.Content.ReadAsStringAsync());
        (await GroupRowAsync(byWeb))!.RekeyPending.Should().BeTrue("its key and name were signed by the removed web");
        (await GroupRowAsync(byPhone))!.RekeyPending.Should().BeFalse();
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeFalse("nothing of the space scope is the web's");
        (await SettleAsync(events)).Should().Contain(e => e.GetProperty("reason").GetString() == "key"
            && e.GetProperty("scopeId").GetGuid() == byWeb);

        // The desktop deletes itself: its identity stays a member.
        (await desktop.Http.DeleteAsync($"/devices/{desktop.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeTrue("an open channel name was sealed by the deleted desktop");
        (await GroupRowAsync(byPhone))!.RekeyPending.Should().BeFalse();

        // The pending rotations of a device that is still listed replace
        // everything the two signed.
        await RotateAsync(phone.Http, space.SpaceId, space.SpaceId, 2);
        await RotateAsync(phone.Http, space.SpaceId, byWeb, 2);
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeFalse();
        (await GroupRowAsync(byWeb))!.RekeyPending.Should().BeFalse();
        var gone = new[] { web.Id, desktop.Id };
        (await QueryDbAsync(db => db.SpaceBlobs.AsNoTracking()
            .CountAsync(b => b.SpaceId == space.SpaceId && gone.Contains(b.UpdatedBy)))).Should().Be(0);
        (await QueryDbAsync(db => db.SpaceKeyEpochs.AsNoTracking().SingleAsync(e => e.ScopeId == byWeb && e.Epoch == 2)))
            .SignerDeviceId.Should().Be(phone.Id);
    }
}
