using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Tests.TestFixtures;
using FluentAssertions;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using static CallType.Api.Tests.TestFixtures.MediaTestHelpers;

namespace CallType.Api.Tests.Endpoints;

public class ProfileAvatarTests : IntegrationTestBase
{
    private static Task<HttpResponseMessage> Put(HttpClient http, Guid id, long version, int size = 40) =>
        http.PutAsync($"/profile/avatar?id={id}&version={version}", new ByteArrayContent(Bytes(size)));

    [Fact]
    public async Task Persistent_ciphertext_replaces_without_exposing_old_object_and_exports_metadata()
    {
        var owner = await NewDeviceAsync(Factory);
        var viewer = await NewDeviceAsync(Factory);
        var first = Guid.NewGuid();
        (await Put(owner.Http, first, 1)).StatusCode.Should().Be(HttpStatusCode.OK);
        var blob = await viewer.Http.GetAsync($"/avatars/{first}");
        (await blob.Content.ReadAsByteArrayAsync()).Should().Equal(Bytes(40));
        blob.Headers.CacheControl!.NoStore.Should().BeTrue();
        var metadata = await owner.Http.GetFromJsonAsync<JsonElement>("/profile/avatar");
        metadata.GetProperty("version").GetInt64().Should().Be(1);
        metadata.GetProperty("id").GetGuid().Should().Be(first);
        var second = Guid.NewGuid();
        (await Put(owner.Http, second, 2)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await viewer.Http.GetAsync($"/avatars/{first}")).StatusCode.Should().Be(HttpStatusCode.NotFound);
        var export = await owner.Http.GetFromJsonAsync<JsonElement>($"/devices/{owner.DeviceId}/export");
        var row = export.GetProperty("profileAvatars").EnumerateArray().Single();
        row.GetProperty("id").GetGuid().Should().Be(second);
        row.TryGetProperty("ciphertext", out _).Should().BeFalse();
    }

    [Fact]
    public async Task Lower_versions_conflict_exact_retries_recover_and_delete_keeps_a_tombstone()
    {
        var owner = await NewDeviceAsync(Factory);
        var id = Guid.NewGuid();
        (await Put(owner.Http, id, 4)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await Put(owner.Http, id, 4)).StatusCode.Should().Be(HttpStatusCode.OK);
        var conflict = await Put(owner.Http, Guid.NewGuid(), 3);
        conflict.StatusCode.Should().Be(HttpStatusCode.Conflict);
        (await conflict.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("current").GetInt64().Should().Be(4);
        (await owner.Http.DeleteAsync("/profile/avatar?version=5")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await owner.Http.DeleteAsync("/profile/avatar?version=5")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        var metadata = await owner.Http.GetFromJsonAsync<JsonElement>("/profile/avatar");
        metadata.GetProperty("version").GetInt64().Should().Be(5);
        metadata.GetProperty("id").ValueKind.Should().Be(JsonValueKind.Null);
        (await Put(owner.Http, Guid.NewGuid(), 4)).StatusCode.Should().Be(HttpStatusCode.Conflict);
        (await owner.Http.GetAsync($"/avatars/{id}")).StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task Companion_has_equal_edit_rights_and_deleting_it_preserves_primary_photo()
    {
        var owner = await NewDeviceAsync(Factory);
        var companion = await NewDeviceAsync(Factory);
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.DeviceLists.Add(new DeviceList { PrimaryDeviceId = owner.DeviceId, Version = 1,
                UpdatedAt = DateTimeOffset.UtcNow });
            db.DeviceListMembers.Add(new DeviceListMember { DeviceId = companion.DeviceId,
                PrimaryDeviceId = owner.DeviceId });
            await db.SaveChangesAsync();
        }
        var id = Guid.NewGuid();
        (await Put(companion.Http, id, 1)).StatusCode.Should().Be(HttpStatusCode.OK);
        var metadata = await owner.Http.GetFromJsonAsync<JsonElement>("/profile/avatar");
        metadata.GetProperty("id").GetGuid().Should().Be(id);
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Devices.Where(d => d.DeviceId == companion.DeviceId).ExecuteDeleteAsync();
            (await db.ProfileAvatars.SingleAsync()).IdentityId.Should().Be(owner.DeviceId);
            await db.Devices.Where(d => d.DeviceId == owner.DeviceId).ExecuteDeleteAsync();
            (await db.ProfileAvatars.CountAsync()).Should().Be(0);
        }
    }

    [Theory]
    [InlineData(0, HttpStatusCode.BadRequest)]
    [InlineData(29, HttpStatusCode.BadRequest)]
    [InlineData(30, HttpStatusCode.OK)]
    [InlineData(131072, HttpStatusCode.OK)]
    [InlineData(131073, HttpStatusCode.RequestEntityTooLarge)]
    public async Task Encrypted_body_limits_are_exact(int size, HttpStatusCode status)
    {
        var owner = await NewDeviceAsync(Factory);
        (await Put(owner.Http, Guid.NewGuid(), 1, size)).StatusCode.Should().Be(status);
    }

    [Fact]
    public async Task Quota_survives_removal_and_never_prevents_deletion()
    {
        Factory.Services.GetRequiredService<IConfiguration>()["Profile:MaxAvatarChangesPerDay"] = "1";
        var owner = await NewDeviceAsync(Factory);
        (await Put(owner.Http, Guid.NewGuid(), 1)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await Put(owner.Http, Guid.NewGuid(), 2)).StatusCode.Should().Be(HttpStatusCode.TooManyRequests);
        (await owner.Http.DeleteAsync("/profile/avatar?version=3")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await Put(owner.Http, Guid.NewGuid(), 4)).StatusCode.Should().Be(HttpStatusCode.TooManyRequests);
    }

    [Fact]
    public async Task Parallel_companion_writes_commit_at_most_one_distinct_value_of_a_version()
    {
        var owner = await NewDeviceAsync(Factory);
        var responses = await Task.WhenAll(Put(owner.Http, Guid.NewGuid(), 1), Put(owner.Http, Guid.NewGuid(), 1));
        responses.Select(r => r.StatusCode).Should().BeEquivalentTo([HttpStatusCode.OK, HttpStatusCode.Conflict]);
    }

    [Fact]
    public async Task Anonymous_and_bot_writes_are_refused_and_the_model_matches_its_snapshot()
    {
        (await Put(Client, Guid.NewGuid(), 1)).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        var bot = await NewDeviceAsync(Factory);
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await db.Devices.Where(d => d.DeviceId == bot.DeviceId).ExecuteUpdateAsync(s => s.SetProperty(d => d.IsBot, true));
        (await Put(bot.Http, Guid.NewGuid(), 1)).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        db.Database.HasPendingModelChanges().Should().BeFalse();
    }
}
