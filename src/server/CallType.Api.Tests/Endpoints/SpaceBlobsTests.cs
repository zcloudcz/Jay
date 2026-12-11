// ---------------------------------------------------------------------------
// SpaceBlobsTests.cs - A18, A19 of arch-spaces-channels.md (S05)
// ---------------------------------------------------------------------------
// Version and epoch conflicts, size limits, the role gate per slot and kind
// (section 2), the canvas gate of arch-canvas-search-ask.md 1.1 for members,
// bots and companions (AC-F4 server part), and AC-A17: no blob write while
// the scope's key waits for a rotation.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text.Json;
using FluentAssertions;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpaceBlobsTests : SpaceTestBase
{
    [Fact]
    public async Task Write_then_read_with_version_and_epoch_checks()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var (hub, events) = await ListenAsync(owner.Token);
        var url = $"/spaces/{space.SpaceId}/blobs/{space.SpaceId}";

        var first = await owner.Http.GetFromJsonAsync<JsonElement>($"{url}/state");
        first.GetProperty("version").GetInt64().Should().Be(1);
        first.GetProperty("keyKind").GetString().Should().Be("s");
        first.GetProperty("authorRole").GetString().Should().Be("owner");
        await ShouldBeErrorAsync(await owner.Http.GetAsync($"{url}/canvas"), HttpStatusCode.NotFound, "no_blob");
        await ShouldBeErrorAsync(await owner.Http.GetAsync($"{url}/other"), HttpStatusCode.BadRequest, "invalid_kind");

        var sealedName = SealedName("Renamed");
        var put = await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 1, 1, sealedName);
        put.StatusCode.Should().Be(HttpStatusCode.OK, await put.Content.ReadAsStringAsync());
        var written = await put.Content.ReadFromJsonAsync<JsonElement>();
        written.GetProperty("version").GetInt64().Should().Be(2);
        written.GetProperty("keyEpoch").GetInt32().Should().Be(1);
        written.GetProperty("updatedBy").GetGuid().Should().Be(owner.Id);
        written.GetProperty("authorRole").GetString().Should().Be("owner");
        var read = await owner.Http.GetFromJsonAsync<JsonElement>($"{url}/state");
        read.GetProperty("ciphertext").GetString().Should().Be(sealedName);
        read.GetProperty("version").GetInt64().Should().Be(2);

        // A writer that missed version 2 gets the current blob to merge with.
        var conflict = await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 1, 1);
        await ShouldBeErrorAsync(conflict, HttpStatusCode.Conflict, "version_conflict");
        var body = await conflict.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("current").GetProperty("version").GetInt64().Should().Be(2);
        body.GetProperty("current").GetProperty("ciphertext").GetString().Should().Be(sealedName);
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 2, 2),
            HttpStatusCode.Conflict, "stale_key_epoch");
        // A first canvas is written at base version 0.
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 1, 1),
            HttpStatusCode.Conflict, "version_conflict");
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);

        var seen = await SettleAsync(events);
        seen.Should().Contain(e => e.GetProperty("reason").GetString() == "state"
            && e.GetProperty("scopeId").GetGuid() == space.SpaceId);
        seen.Should().Contain(e => e.GetProperty("reason").GetString() == "canvas");
        await hub.DisposeAsync();
    }

    [Fact]
    public async Task Size_limits_per_kind()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        string Bytes(int n) => Convert.ToBase64String(RandomNumberGenerator.GetBytes(n));

        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 1, 1,
            Bytes(64 * 1024 + 1)), HttpStatusCode.RequestEntityTooLarge, "blob_too_large");
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 1, 1, Bytes(64 * 1024)))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1,
            Bytes(256 * 1024 + 1)), HttpStatusCode.RequestEntityTooLarge, "blob_too_large");
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1, Bytes(256 * 1024)))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 1, 1,
            Bytes(10)), HttpStatusCode.BadRequest, "invalid_blob");
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 1, 1,
            "not base64 !"), HttpStatusCode.BadRequest, "invalid_blob");
    }

    [Fact]
    public async Task State_role_gate_per_slot()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var member = await DeviceAsync();
        var manager = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var companion = await DeviceAsync();
        var outsider = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { admin, member, manager, bot })
            await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        await LinkAsync(owner.Id, companion.Id);
        var open = await CreateChannelAsync(manager.Http, space.SpaceId, "open", bots: null);
        var priv = await CreateChannelAsync(manager.Http, space.SpaceId, "private", [member.Id]);

        // Space state: owner and admin only; companions never write state.
        await ShouldBeErrorAsync(await PutBlobAsync(member.Http, space.SpaceId, space.SpaceId, "state", 1, 1),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(bot.Http, space.SpaceId, space.SpaceId, "state", 1, 1),
            HttpStatusCode.Forbidden, "not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(companion.Http, space.SpaceId, space.SpaceId, "state", 1, 1),
            HttpStatusCode.Forbidden, "companion_cannot_manage_groups");
        await ShouldBeErrorAsync(await PutBlobAsync(outsider.Http, space.SpaceId, space.SpaceId, "state", 1, 1),
            HttpStatusCode.NotFound, "space_not_found");
        var byAdmin = await (await PutBlobAsync(admin.Http, space.SpaceId, space.SpaceId, "state", 1, 1))
            .Content.ReadFromJsonAsync<JsonElement>();
        byAdmin.GetProperty("authorRole").GetString().Should().Be("admin");

        // Channel state: a channel manager who is a member (owner and admins as managers).
        var opened = await (await PutBlobAsync(manager.Http, space.SpaceId, open, "state", 1, 1))
            .Content.ReadFromJsonAsync<JsonElement>();
        opened.GetProperty("authorRole").GetString().Should().Be("manager");
        await ShouldBeErrorAsync(await PutBlobAsync(member.Http, space.SpaceId, open, "state", 2, 1),
            HttpStatusCode.Forbidden, "not_allowed");
        var byOwner = await (await PutBlobAsync(owner.Http, space.SpaceId, open, "state", 2, 1))
            .Content.ReadFromJsonAsync<JsonElement>();
        byOwner.GetProperty("authorRole").GetString().Should().Be("owner");
        (await BlobRowAsync(space.SpaceId, open, "state"))!.KeyKind.Should().Be("o");

        // Private channel: the owner manages it but is not a member, so it can neither read nor write.
        await ShouldBeErrorAsync(await owner.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{priv}/state"),
            HttpStatusCode.NotFound, "channel_not_found");
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, priv, "state", 1, 1),
            HttpStatusCode.NotFound, "channel_not_found");
        (await member.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{priv}/state")).StatusCode
            .Should().Be(HttpStatusCode.OK);
        var privWrite = await PutBlobAsync(manager.Http, space.SpaceId, priv, "state", 1, 1);
        privWrite.StatusCode.Should().Be(HttpStatusCode.OK, await privWrite.Content.ReadAsStringAsync());
        (await BlobRowAsync(space.SpaceId, priv, "state"))!.KeyKind.Should().Be("p");

        // A bot holds the space key but is refused the blobs of an open channel it was not added to (5.1 note).
        await ShouldBeErrorAsync(await bot.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{open}/state"),
            HttpStatusCode.NotFound, "channel_not_found");
        (await bot.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{space.SpaceId}/state")).StatusCode
            .Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await owner.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{Guid.NewGuid()}/state"),
            HttpStatusCode.NotFound, "channel_not_found");
    }

    [Fact]
    public async Task Canvas_admins_includes_the_channel_manager_for_its_channel_only()
    {
        // AC-F4, owner decision 2026-12-11: canvasEdit = admins includes
        // channel managers (a manager is the admin of its channel).
        var owner = await DeviceAsync();
        var manager = await DeviceAsync();
        var managerCompanion = await DeviceAsync();
        var member = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var space = await CreateSpaceAsync(owner.Http);
        foreach (var d in new[] { manager, member, bot })
            await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
        await LinkAsync(manager.Id, managerCompanion.Id);
        var open = await CreateChannelAsync(manager.Http, space.SpaceId, "open");
        var priv = await CreateChannelAsync(manager.Http, space.SpaceId, "private", [member.Id]);
        var botChannel = await CreateChannelAsync(bot.Http, space.SpaceId, "open");

        foreach (var channel in new[] { open, priv })
        {
            await ShouldBeErrorAsync(await PutBlobAsync(member.Http, space.SpaceId, channel, "canvas", 0, 1),
                HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
            var put = await PutBlobAsync(manager.Http, space.SpaceId, channel, "canvas", 0, 1);
            put.StatusCode.Should().Be(HttpStatusCode.OK, await put.Content.ReadAsStringAsync());
            (await put.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("authorRole").GetString()
                .Should().Be("manager");
            (await BlobRowAsync(space.SpaceId, channel, "canvas"))!.AuthorRole.Should().Be("manager");
        }
        // A companion publishes with its identity's role, here the manager's.
        var byCompanion = await PutBlobAsync(managerCompanion.Http, space.SpaceId, open, "canvas", 1, 1);
        byCompanion.StatusCode.Should().Be(HttpStatusCode.OK, await byCompanion.Content.ReadAsStringAsync());
        var row = await BlobRowAsync(space.SpaceId, open, "canvas");
        (row!.UpdatedBy, row.AuthorRole).Should().Be((managerCompanion.Id, "manager"));

        // Not the space canvas, not another manager's channel.
        await ShouldBeErrorAsync(await PutBlobAsync(manager.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(manager.Http, space.SpaceId, space.DefaultChannelId, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(manager.Http, space.SpaceId, botChannel, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        // A bot that manages a channel still needs botsEditCanvas.
        await ShouldBeErrorAsync(await PutBlobAsync(bot.Http, space.SpaceId, botChannel, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");

        // With canvasEdit = members the manager is still recorded as manager,
        // so its canvas stays valid for readers after a switch back.
        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { canvasEdit = "members" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await PutBlobAsync(manager.Http, space.SpaceId, priv, "canvas", 1, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        (await BlobRowAsync(space.SpaceId, priv, "canvas"))!.AuthorRole.Should().Be("manager");
        (await PutBlobAsync(member.Http, space.SpaceId, priv, "canvas", 2, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        (await BlobRowAsync(space.SpaceId, priv, "canvas"))!.AuthorRole.Should().Be("member");
    }

    [Fact]
    public async Task Canvas_gate_for_members_bots_and_companions()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var bot = await DeviceAsync(isBot: true);
        var ownerCompanion = await DeviceAsync();
        var memberCompanion = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, bot.Id);
        await LinkAsync(owner.Id, ownerCompanion.Id);
        await LinkAsync(member.Id, memberCompanion.Id);
        var channel = space.DefaultChannelId;
        // The bot is added to the default channel only.
        (await owner.Http.PutAsJsonAsync($"/groups/{channel}/members", new { deviceId = bot.Id }))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        // AC-F4: canvasEdit = admins (default) refuses a member.
        await ShouldBeErrorAsync(await PutBlobAsync(member.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(member.Http, space.SpaceId, channel, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(memberCompanion.Http, space.SpaceId, channel, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        await ShouldBeErrorAsync(await PutBlobAsync(bot.Http, space.SpaceId, channel, "canvas", 0, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");

        // A companion publishes as itself with its identity's role.
        var byCompanion = await PutBlobAsync(ownerCompanion.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1);
        byCompanion.StatusCode.Should().Be(HttpStatusCode.OK, await byCompanion.Content.ReadAsStringAsync());
        var row = await BlobRowAsync(space.SpaceId, space.SpaceId, "canvas");
        row!.UpdatedBy.Should().Be(ownerCompanion.Id);
        row.AuthorRole.Should().Be("owner");

        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { canvasEdit = "members" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var byMember = await PutBlobAsync(memberCompanion.Http, space.SpaceId, channel, "canvas", 0, 1);
        byMember.StatusCode.Should().Be(HttpStatusCode.OK, await byMember.Content.ReadAsStringAsync());
        (await BlobRowAsync(space.SpaceId, channel, "canvas"))!.AuthorRole.Should().Be("member");
        // Bots need their own switch, not canvasEdit.
        await ShouldBeErrorAsync(await PutBlobAsync(bot.Http, space.SpaceId, channel, "canvas", 1, 1),
            HttpStatusCode.Forbidden, "canvas_edit_not_allowed");
        (await owner.Http.PatchAsJsonAsync($"/spaces/{space.SpaceId}", new { botsEditCanvas = true }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await PutBlobAsync(bot.Http, space.SpaceId, channel, "canvas", 1, 1)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await BlobRowAsync(space.SpaceId, channel, "canvas"))!.AuthorRole.Should().Be("bot");
        (await PutBlobAsync(bot.Http, space.SpaceId, space.SpaceId, "canvas", 1, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        // The member rule still holds for the bot: not a member of this open channel.
        var other = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        await ShouldBeErrorAsync(await PutBlobAsync(bot.Http, space.SpaceId, other, "canvas", 0, 1),
            HttpStatusCode.NotFound, "channel_not_found");
    }

    [Fact]
    public async Task Writes_are_refused_while_the_scope_key_is_pending()
    {
        var owner = await DeviceAsync();
        var member = await DeviceAsync();
        var leaver = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, member.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, leaver.Id);
        var priv = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [member.Id, leaver.Id]);
        var other = await CreateChannelAsync(owner.Http, space.SpaceId, "private", [member.Id]);

        // Removal from ONE private channel (group endpoint): only that channel waits.
        (await owner.Http.DeleteAsync($"/groups/{priv}/members/{leaver.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, priv, "state", 1, 1),
            HttpStatusCode.Conflict, "rekey_pending");
        (await PutBlobAsync(owner.Http, space.SpaceId, other, "state", 1, 1)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 1, 1)).StatusCode
            .Should().Be(HttpStatusCode.OK);

        // Removal from the space: the space key and every open channel (derived) wait.
        (await owner.Http.DeleteAsync($"/spaces/{space.SpaceId}/members/{leaver.Id}")).StatusCode
            .Should().Be(HttpStatusCode.NoContent);
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 2, 1),
            HttpStatusCode.Conflict, "rekey_pending");
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "canvas", 0, 1),
            HttpStatusCode.Conflict, "rekey_pending");
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, space.DefaultChannelId, "state", 1, 1),
            HttpStatusCode.Conflict, "rekey_pending");
        // Reading continues.
        (await member.Http.GetAsync($"/spaces/{space.SpaceId}/blobs/{space.SpaceId}/state")).StatusCode
            .Should().Be(HttpStatusCode.OK);

        // Only the commit of a rotation clears it.
        await RotateAsync(owner.Http, space.SpaceId, space.SpaceId, 2);
        (await PutBlobAsync(owner.Http, space.SpaceId, space.SpaceId, "state", 3, 2)).StatusCode
            .Should().Be(HttpStatusCode.OK);
        await ShouldBeErrorAsync(await PutBlobAsync(owner.Http, space.SpaceId, priv, "state", 1, 1),
            HttpStatusCode.Conflict, "rekey_pending");
    }

    /// <summary>
    /// Review round 2: after an open to private conversion both epochs can
    /// be 1, so the epoch alone does not say which key sealed a write. The
    /// optional keyKind is checked under the space lock.
    /// </summary>
    [Fact]
    public async Task Write_sealed_under_another_kind_of_key_is_refused_like_a_stale_epoch()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var channel = await CreateChannelAsync(owner.Http, space.SpaceId, "open");
        await RotateAsync(owner.Http, space.SpaceId, channel, 1, "private");
        var state = (await BlobRowAsync(space.SpaceId, channel, "state"))!;
        (state.KeyKind, state.KeyEpoch).Should().Be(("p", 1));

        Task<HttpResponseMessage> PutAsync(string? keyKind) =>
            owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/blobs/{channel}/state",
                new { baseVersion = state.Version, keyEpoch = 1, keyKind, ciphertext = SealedName("renamed") });

        // A writer that still thinks the channel is open (space epoch 1).
        var refused = await PutAsync("o");
        await ShouldBeErrorAsync(refused, HttpStatusCode.Conflict, "stale_key_epoch");
        var body = await refused.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("keyKind").GetString().Should().Be("p");
        (await BlobRowAsync(space.SpaceId, channel, "state"))!.Version.Should().Be(state.Version);

        (await PutAsync("p")).StatusCode.Should().Be(HttpStatusCode.OK);
        // Old clients send no kind: the epoch check alone, as before.
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/blobs/{channel}/state",
            new { baseVersion = state.Version + 1, keyEpoch = 1, ciphertext = SealedName("again") }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
    }
}
