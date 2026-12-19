// ---------------------------------------------------------------------------
// MessagePendingEndpointsTests.cs - GET /messages/pending, POST /messages/ack
// ---------------------------------------------------------------------------
// Background sync (spec 2026-12-19-background-sync): the pull endpoints read
// and acknowledge the caller's own queue and nothing else. The properties
// that matter: order and cursor, no foreign rows, identity-bound key rows
// never leave this way, and a fetch does not make the device "online" (the
// next message must still be pushed).
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using CallType.Api.Data;
using CallType.Api.Services;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class MessagePendingEndpointsTests : IntegrationTestBase
{
    private sealed class RecordingPush(IServiceScopeFactory sf,
        IEnumerable<IPushSender> senders, ILogger<PushNotificationService> l) : PushNotificationService(sf, senders, l)
    {
        public readonly System.Collections.Concurrent.ConcurrentBag<Guid> Pushed = new();
        public override Task SendPushAsync(Guid recipientDeviceId, PushNotification notification)
        {
            Pushed.Add(recipientDeviceId);
            return Task.CompletedTask;
        }
    }

    private async Task<(Guid Id, HttpClient Http, string Token)> DeviceAsync()
    {
        var reg = await Client.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([0x01, 0x02, 0x03]),
            signedPreKey = Convert.ToBase64String([0x04, 0x05, 0x06]),
        });
        reg.StatusCode.Should().Be(HttpStatusCode.Created);
        var body = await reg.Content.ReadFromJsonAsync<JsonElement>();
        var id = Guid.Parse(body.GetProperty("deviceId").GetString()!);
        var tokenResponse = await Client.PostAsJsonAsync("/auth/token",
            new { deviceId = id, deviceSecret = body.GetProperty("deviceSecret").GetString() });
        var token = (await tokenResponse.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;
        var http = Factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return (id, http, token);
    }

    private async Task<Guid> EnqueueAsync(Guid recipient, Guid sender, byte[] body, Guid? group = null,
        Guid? boundIdentity = null)
    {
        using var scope = Factory.Services.CreateScope();
        var queue = new MessageQueueService(scope.ServiceProvider.GetRequiredService<AppDbContext>());
        var id = Guid.NewGuid();
        await queue.EnqueueReliableAsync(recipient, sender, id, body, group, boundIdentityId: boundIdentity);
        return id;
    }

    private static async Task<(List<JsonElement> Messages, bool More)> PendingAsync(HttpClient http, string query = "")
    {
        var response = await http.GetAsync("/messages/pending" + query);
        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var json = await response.Content.ReadFromJsonAsync<JsonElement>();
        return (json.GetProperty("messages").EnumerateArray().ToList(), json.GetProperty("more").GetBoolean());
    }

    [Fact]
    public async Task Pending_pages_own_rows_in_order_with_cursor_and_more()
    {
        var me = await DeviceAsync();
        var other = await DeviceAsync();
        var sender = await DeviceAsync();
        var group = Guid.NewGuid();
        var first = await EnqueueAsync(me.Id, sender.Id, [1]);
        var second = await EnqueueAsync(me.Id, sender.Id, [2, 2], group);
        var third = await EnqueueAsync(me.Id, sender.Id, [3, 3, 3]);
        await EnqueueAsync(other.Id, sender.Id, [9]);

        var page1 = await PendingAsync(me.Http, "?limit=2");

        page1.More.Should().BeTrue();
        page1.Messages.Select(m => m.GetProperty("messageId").GetGuid()).Should().Equal(first, second);
        var m2 = page1.Messages[1];
        m2.GetProperty("senderId").GetGuid().Should().Be(sender.Id);
        // No device list: the sender is its own primary (same hint as the hub replay).
        m2.GetProperty("senderPrimaryId").GetGuid().Should().Be(sender.Id);
        m2.GetProperty("groupId").GetGuid().Should().Be(group);
        Convert.FromBase64String(m2.GetProperty("encryptedBody").GetString()!).Should().Equal(2, 2);
        page1.Messages[0].GetProperty("groupId").ValueKind.Should().Be(JsonValueKind.Null);

        var cursor = m2.GetProperty("cursor").GetString();
        var page2 = await PendingAsync(me.Http, $"?after={cursor}&limit=2");
        page2.More.Should().BeFalse();
        page2.Messages.Select(m => m.GetProperty("messageId").GetGuid()).Should().Equal(third);

        // Nothing was consumed: a fetch never removes or acknowledges.
        (await PendingAsync(me.Http)).Messages.Should().HaveCount(3);
    }

    [Fact]
    public async Task Bound_key_rows_never_leave_through_the_pull_endpoint()
    {
        var me = await DeviceAsync();
        var sender = await DeviceAsync();
        var plain = await EnqueueAsync(me.Id, sender.Id, [1]);
        // Bound to the device's own identity, so the hub WOULD deliver it.
        var bound = await EnqueueAsync(me.Id, sender.Id, [7, 7], boundIdentity: me.Id);

        var page = await PendingAsync(me.Http);

        page.More.Should().BeFalse();
        page.Messages.Select(m => m.GetProperty("messageId").GetGuid()).Should().Equal(plain);
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        // Still queued with its ciphertext, for the hub's locked replay.
        (await db.QueuedMessages.AsNoTracking().SingleAsync(m => m.MessageId == bound)).EncryptedBody
            .Should().Equal(7, 7);
    }

    [Fact]
    public async Task Ack_is_scoped_to_the_caller_idempotent_and_empties_the_ciphertext()
    {
        var me = await DeviceAsync();
        var other = await DeviceAsync();
        var sender = await DeviceAsync();
        var mine = await EnqueueAsync(me.Id, sender.Id, [1, 2, 3]);
        var kept = await EnqueueAsync(me.Id, sender.Id, [4]);
        var body = new { items = new[] { new { senderId = sender.Id, messageId = mine } } };

        // Another device cannot acknowledge my message.
        (await other.Http.PostAsJsonAsync("/messages/ack", body)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await PendingAsync(me.Http)).Messages.Should().HaveCount(2);

        (await me.Http.PostAsJsonAsync("/messages/ack", body)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await me.Http.PostAsJsonAsync("/messages/ack", body)).StatusCode.Should().Be(HttpStatusCode.NoContent);

        (await PendingAsync(me.Http)).Messages.Select(m => m.GetProperty("messageId").GetGuid()).Should().Equal(kept);
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        var row = await db.QueuedMessages.AsNoTracking().SingleAsync(m => m.MessageId == mine);
        row.AcknowledgedAt.Should().NotBeNull();
        row.EncryptedBody.Should().BeEmpty();
    }

    [Fact]
    public async Task A_fetch_does_not_make_the_device_online_so_the_next_message_is_still_pushed()
    {
        var me = await DeviceAsync();
        var sender = await DeviceAsync();
        await EnqueueAsync(me.Id, sender.Id, [1]);
        var push = new RecordingPush(
            Factory.Services.GetRequiredService<IServiceScopeFactory>(),
            Factory.Services.GetServices<IPushSender>(),
            Factory.Services.GetRequiredService<ILogger<PushNotificationService>>());
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push)));
        var http = factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", me.Token);
        (await PendingAsync(http)).Messages.Should().ContainSingle();

        await using var hub = new HubConnectionBuilder()
            .WithUrl($"{factory.Server.BaseAddress}hub?access_token={sender.Token}",
                o => o.HttpMessageHandlerFactory = _ => factory.Server.CreateHandler())
            .Build();
        await hub.StartAsync();
        await hub.InvokeAsync("SendReliableMessage", me.Id, Guid.NewGuid(), Convert.ToBase64String([5]));

        push.Pushed.Should().Contain(me.Id);
        (await PendingAsync(http)).Messages.Should().HaveCount(2);
    }

    [Fact]
    public async Task Requests_without_auth_or_with_bad_arguments_are_refused()
    {
        var me = await DeviceAsync();

        (await Client.GetAsync("/messages/pending")).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        (await Client.PostAsJsonAsync("/messages/ack", new { items = Array.Empty<object>() }))
            .StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        (await me.Http.GetAsync("/messages/pending?limit=0")).StatusCode.Should().Be(HttpStatusCode.BadRequest);
        (await me.Http.GetAsync("/messages/pending?limit=51")).StatusCode.Should().Be(HttpStatusCode.BadRequest);
        (await me.Http.GetAsync("/messages/pending?after=abc")).StatusCode.Should().Be(HttpStatusCode.BadRequest);
        (await me.Http.PostAsJsonAsync("/messages/ack", new { items = Array.Empty<object>() }))
            .StatusCode.Should().Be(HttpStatusCode.BadRequest);
        (await me.Http.PostAsJsonAsync("/messages/ack",
                new { items = new[] { new { senderId = Guid.Empty, messageId = Guid.NewGuid() } } }))
            .StatusCode.Should().Be(HttpStatusCode.BadRequest);
    }
}
