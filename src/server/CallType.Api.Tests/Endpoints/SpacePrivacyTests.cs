// ---------------------------------------------------------------------------
// SpacePrivacyTests.cs - GDPR paths for the space tables (S04)
// ---------------------------------------------------------------------------
// DELETE /devices/{id}: a space owner must transfer first; a member device
// leaves with the A7 rules (manager promotion, RekeyPending), not with a
// silent FK cascade. Exports list memberships, authored blobs, signed keys
// and capabilities (ids and times only: the content is E2E).
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class SpacePrivacyTests : SpaceTestBase
{
    [Fact]
    public async Task Owner_device_cannot_be_deleted_before_a_transfer()
    {
        var owner = await DeviceAsync();
        var heir = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, heir.Id);

        await ShouldBeErrorAsync(await owner.Http.DeleteAsync($"/devices/{owner.Id}"), HttpStatusCode.Conflict, "owner_must_transfer");
        (await QueryDbAsync(db => db.Devices.AnyAsync(d => d.DeviceId == owner.Id))).Should().BeTrue();

        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{heir.Id}/role", new { role = "owner" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        (await owner.Http.DeleteAsync($"/devices/{owner.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        var view = await GetSpaceAsync(heir.Http, space.SpaceId);
        view.GetProperty("members").GetArrayLength().Should().Be(1);
        view.GetProperty("rekeyPending").GetBoolean().Should().BeTrue();
    }

    [Fact]
    public async Task Deleted_member_device_leaves_with_promotion_and_rekey()
    {
        var owner = await DeviceAsync();
        var creator = await DeviceAsync();
        var other = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, creator.Id);
        await AddMemberAsync(owner.Http, space.SpaceId, other.Id);
        var priv = await CreateChannelAsync(creator.Http, space.SpaceId, "private", [other.Id]);

        (await creator.Http.DeleteAsync($"/devices/{creator.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        var group = (await GroupRowAsync(priv))!;
        group.CreatedBy.Should().Be(other.Id);
        group.RekeyPending.Should().BeTrue();
        (await ChannelMembersAsync(priv)).Single().Role.Should().Be("admin");
        (await SpaceRowAsync(space.SpaceId)).RekeyPending.Should().BeTrue();
        (await QueryDbAsync(db => db.SpaceMembers.AnyAsync(m => m.DeviceId == creator.Id))).Should().BeFalse();
    }

    [Fact]
    public async Task Device_export_lists_space_data_without_content()
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        (await owner.Http.PutAsJsonAsync($"/devices/{owner.Id}/capabilities", new { capabilities = new[] { "spaces1" } }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);

        var export = await owner.Http.GetFromJsonAsync<JsonElement>($"/devices/{owner.Id}/export");

        var spaces = export.GetProperty("spaces");
        var membership = spaces.GetProperty("memberships").EnumerateArray().Single();
        membership.GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        membership.GetProperty("role").GetString().Should().Be("owner");
        spaces.GetProperty("created").EnumerateArray().Single().GetProperty("spaceId").GetGuid().Should().Be(space.SpaceId);
        spaces.GetProperty("blobsAuthored").GetArrayLength().Should().Be(2);
        spaces.GetProperty("blobsAuthored")[0].TryGetProperty("ciphertext", out _).Should().BeFalse();
        spaces.GetProperty("keysSigned").GetArrayLength().Should().Be(1);
        export.GetProperty("capabilities")[0].GetProperty("capabilities")[0].GetString().Should().Be("spaces1");
    }

    [Fact]
    public async Task Device_deletion_and_export_cover_invites_and_staged_rekeys()
    {
        var owner = await DeviceAsync();
        var admin = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        await AddMemberAsync(owner.Http, space.SpaceId, admin.Id);
        (await owner.Http.PutAsJsonAsync($"/spaces/{space.SpaceId}/members/{admin.Id}/role", new { role = "admin" }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        var invite = await CreateInviteAsync(admin.Http, space.SpaceId, maxUses: 3);
        await BeginRekeyAsync(admin.Http, space.SpaceId, space.SpaceId, 2);

        var export = await admin.Http.GetFromJsonAsync<JsonElement>($"/devices/{admin.Id}/export");
        var spaces = export.GetProperty("spaces");
        var row = spaces.GetProperty("invitesCreated").EnumerateArray().Single();
        row.GetProperty("inviteId").GetGuid().Should().Be(invite.InviteId);
        row.GetProperty("maxUses").GetInt32().Should().Be(3);
        // Key material is never exported.
        row.TryGetProperty("wrappedKey", out _).Should().BeFalse();
        row.TryGetProperty("authTokenHash", out _).Should().BeFalse();
        spaces.GetProperty("rekeysStarted").EnumerateArray().Single().GetProperty("epoch").GetInt32().Should().Be(2);

        (await admin.Http.DeleteAsync($"/devices/{admin.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await QueryDbAsync(db => db.SpaceInvites.AnyAsync())).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceRekeys.AnyAsync())).Should().BeFalse();
        (await QueryDbAsync(db => db.SpaceRekeyBlobs.AnyAsync())).Should().BeFalse();
    }
}
