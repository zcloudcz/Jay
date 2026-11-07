// ---------------------------------------------------------------------------
// GroupCallHubTests.cs - mesh group call signalling (spec 2026-11-08)
// ---------------------------------------------------------------------------
// Real hub over the in-memory test server, real Postgres. Each device gets
// its own HubConnection; GroupCall / GroupCallSignal events are collected
// per connection. Push is recorded through the virtual SendPushAsync seam
// (same as MutePushTests). Every hub connection and HTTP call of one test
// uses ONE factory, because the call roster is a singleton per host.
// ---------------------------------------------------------------------------

using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.SignalR;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Hubs;

public class GroupCallHubTests : IntegrationTestBase
{
    private sealed class RecordingPush(IServiceScopeFactory sf,
        IEnumerable<IPushSender> senders, ILogger<PushNotificationService> l) : PushNotificationService(sf, senders, l)
    {
        public readonly ConcurrentQueue<(Guid Device, PushNotification Push)> Pushed = new();

        public override Task SendPushAsync(Guid recipientDeviceId, PushNotification notification)
        {
            Pushed.Enqueue((recipientDeviceId, notification));
            return Task.CompletedTask;
        }
    }

    private RecordingPush NewPush() => new(
        Factory.Services.GetRequiredService<IServiceScopeFactory>(),
        Factory.Services.GetServices<IPushSender>(),
        Factory.Services.GetRequiredService<ILogger<PushNotificationService>>());

    private sealed record Dev(Guid Id, string Token, HttpClient Http);

    /// <summary>A device's live hub connection plus everything it received.</summary>
    private sealed class Peer : IAsyncDisposable
    {
        public required Dev Dev;
        public required HubConnection Hub;
        public readonly ConcurrentQueue<JsonElement> Calls = new();
        public readonly ConcurrentQueue<JsonElement> Signals = new();

        public Guid Id => Dev.Id;

        public async Task<JsonElement> WaitCallAsync(Func<JsonElement, bool> match, int timeoutMs = 5000)
        {
            var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (DateTime.UtcNow < deadline)
            {
                foreach (var e in Calls)
                    if (match(e)) return e;
                await Task.Delay(25);
            }
            throw new TimeoutException("expected GroupCall event not received");
        }

        public async Task<JsonElement> WaitSignalAsync(int timeoutMs = 5000)
        {
            var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (DateTime.UtcNow < deadline)
            {
                if (Signals.TryPeek(out var e)) return e;
                await Task.Delay(25);
            }
            throw new TimeoutException("expected GroupCallSignal not received");
        }

        public ValueTask DisposeAsync() => Hub.DisposeAsync();
    }

    private static bool Is(JsonElement e, string type) => e.GetProperty("type").GetString() == type;

    private static Guid[] Roster(JsonElement e) =>
        e.GetProperty("participants").EnumerateArray().Select(p => p.GetGuid()).ToArray();

    private static Func<JsonElement, bool> StateWith(params Guid[] ids) =>
        e => Is(e, "state") && Roster(e).OrderBy(x => x).SequenceEqual(ids.OrderBy(x => x));

    private async Task<Dev> DeviceAsync(WebApplicationFactory<Program> factory, bool isBot = false)
    {
        var reg = await Client.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([0x01, 0x02, 0x03]),
            signedPreKey = Convert.ToBase64String([0x04, 0x05, 0x06]),
            isBot
        });
        reg.StatusCode.Should().Be(HttpStatusCode.Created);
        var body = await reg.Content.ReadFromJsonAsync<JsonElement>();
        var id = Guid.Parse(body.GetProperty("deviceId").GetString()!);
        var tokenResponse = await Client.PostAsJsonAsync("/auth/token",
            new { deviceId = id, deviceSecret = body.GetProperty("deviceSecret").GetString() });
        var token = (await tokenResponse.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;
        var http = factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return new Dev(id, token, http);
    }

    private static async Task<Peer> ConnectAsync(WebApplicationFactory<Program> factory, Dev dev)
    {
        var hub = new HubConnectionBuilder()
            .WithUrl($"{factory.Server.BaseAddress}hub?access_token={dev.Token}",
                o => o.HttpMessageHandlerFactory = _ => factory.Server.CreateHandler())
            .Build();
        var peer = new Peer { Dev = dev, Hub = hub };
        hub.On<JsonElement>("GroupCall", e => peer.Calls.Enqueue(e));
        hub.On<JsonElement>("GroupCallSignal", e => peer.Signals.Enqueue(e));
        await hub.StartAsync();
        return peer;
    }

    private static async Task<Guid> GroupAsync(Dev admin, params Guid[] members)
    {
        var created = await admin.Http.PostAsJsonAsync("/groups", new { memberDeviceIds = members });
        created.StatusCode.Should().Be(HttpStatusCode.Created);
        return (await created.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("groupId").GetGuid();
    }

    private static async Task<HubException> Rejects(Func<Task> call)
    {
        var act = async () => await call();
        return (await act.Should().ThrowAsync<HubException>()).Which;
    }

    [Fact]
    public async Task Start_rings_online_humans_pushes_offline_ones_and_skips_bots_muted_members_and_the_caller()
    {
        var push = NewPush();
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push)));
        var a = await DeviceAsync(factory);
        var online = await DeviceAsync(factory);
        var offline = await DeviceAsync(factory);
        var mutedOffline = await DeviceAsync(factory);
        var mutedOnline = await DeviceAsync(factory);
        var bot = await DeviceAsync(factory, isBot: true);
        var group = await GroupAsync(a, online.Id, offline.Id, mutedOffline.Id, mutedOnline.Id, bot.Id);
        foreach (var muted in new[] { mutedOffline, mutedOnline })
            (await muted.Http.PutAsJsonAsync($"/groups/{group}/mute", new { mode = "all" }))
                .StatusCode.Should().Be(HttpStatusCode.NoContent);

        await using var pa = await ConnectAsync(factory, a);
        await using var pOnline = await ConnectAsync(factory, online);
        await using var pMuted = await ConnectAsync(factory, mutedOnline);
        await using var pBot = await ConnectAsync(factory, bot);

        await pa.Hub.InvokeAsync("StartGroupCall", group, true);

        var joined = await pa.WaitCallAsync(e => Is(e, "joined"));
        Roster(joined).Should().BeEmpty("nobody else is in the call yet, so there is nobody to offer to");
        joined.GetProperty("video").GetBoolean().Should().BeTrue();
        joined.GetProperty("maxParticipants").GetInt32().Should().Be(4);
        var callId = joined.GetProperty("callId").GetGuid();
        await pa.WaitCallAsync(StateWith(a.Id));

        var ring = await pOnline.WaitCallAsync(e => Is(e, "ring"));
        ring.GetProperty("callId").GetGuid().Should().Be(callId);
        ring.GetProperty("groupId").GetGuid().Should().Be(group);
        ring.GetProperty("callerId").GetGuid().Should().Be(a.Id);
        ring.GetProperty("video").GetBoolean().Should().BeTrue();
        await pOnline.WaitCallAsync(StateWith(a.Id));
        // A muted member is not rung but still sees the call (join late, G11).
        await pMuted.WaitCallAsync(StateWith(a.Id));

        await Task.Delay(300);
        pMuted.Calls.Should().NotContain(e => Is(e, "ring"));
        pa.Calls.Should().NotContain(e => Is(e, "ring"));
        pBot.Calls.Should().BeEmpty("bots never ring and never see a call (G6)");
        push.Pushed.Select(p => p.Device).Should().Equal(offline.Id);
        push.Pushed.Single().Push.Should().Be(PushNotification.ForCall(group));
        push.Pushed.Single().Push.Type.Should().Be("incoming_call");
    }

    [Fact]
    public async Task Newcomer_learns_whom_to_offer_to_and_signals_flow_only_between_participants()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var stranger = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);
        await using var ps = await ConnectAsync(Factory, stranger);

        await pa.Hub.InvokeAsync("StartGroupCall", group, false);
        var callId = (await pa.WaitCallAsync(e => Is(e, "joined"))).GetProperty("callId").GetGuid();

        // Pressing "call" while a call runs joins it instead of starting a second one.
        await pb.Hub.InvokeAsync("StartGroupCall", group, true);
        var joined = await pb.WaitCallAsync(e => Is(e, "joined"));
        joined.GetProperty("callId").GetGuid().Should().Be(callId);
        joined.GetProperty("video").GetBoolean().Should().BeFalse("the running call's kind wins");
        Roster(joined).Should().Equal(a.Id);
        joined.GetProperty("rejoined").GetBoolean().Should().BeFalse();
        await pa.WaitCallAsync(StateWith(a.Id, b.Id));
        await pc.WaitCallAsync(StateWith(a.Id, b.Id));

        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "v=0 sdp");
        var signal = await pa.WaitSignalAsync();
        signal.GetProperty("senderId").GetGuid().Should().Be(b.Id);
        signal.GetProperty("signalType").GetString().Should().Be("offer");
        signal.GetProperty("payload").GetString().Should().Be("v=0 sdp");
        signal.GetProperty("callId").GetGuid().Should().Be(callId);
        signal.GetProperty("groupId").GetGuid().Should().Be(group);

        // C is a member but not in the call: may neither send nor receive.
        (await Rejects(() => pc.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "x")))
            .Message.Should().Contain("not_in_group_call");
        (await Rejects(() => pa.Hub.InvokeAsync("GroupCallSignal", group, callId, c.Id, "offer", "x")))
            .Message.Should().Contain("not_in_group_call");
        (await Rejects(() => pa.Hub.InvokeAsync("GroupCallSignal", group, Guid.NewGuid(), b.Id, "offer", "x")))
            .Message.Should().Contain("not_in_group_call");
        (await Rejects(() => pa.Hub.InvokeAsync("GroupCallSignal", group, callId, b.Id, "hangup", "x")))
            .Message.Should().Contain("invalid_group_call_signal");
        (await Rejects(() => pa.Hub.InvokeAsync("GroupCallSignal", group, callId, b.Id, "offer",
            new string('x', 64 * 1024 + 1)))).Message.Should().Contain("invalid_group_call_signal");
        // A non-member can neither join nor start.
        (await Rejects(() => ps.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("not_a_group_member");
        (await Rejects(() => ps.Hub.InvokeAsync("StartGroupCall", group, false)))
            .Message.Should().Contain("not_a_group_member");
        await Task.Delay(300);
        ps.Calls.Should().BeEmpty();
        pc.Signals.Should().BeEmpty();
    }

    [Fact]
    public async Task A_full_call_rejects_the_next_participant()
    {
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.UseSetting("GroupCalls:MaxVideoParticipants", "2"));
        var a = await DeviceAsync(factory);
        var b = await DeviceAsync(factory);
        var c = await DeviceAsync(factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        await using var pa = await ConnectAsync(factory, a);
        await using var pb = await ConnectAsync(factory, b);
        await using var pc = await ConnectAsync(factory, c);

        await pa.Hub.InvokeAsync("StartGroupCall", group, true);
        var joined = await pa.WaitCallAsync(e => Is(e, "joined"));
        joined.GetProperty("maxParticipants").GetInt32().Should().Be(2);
        var callId = joined.GetProperty("callId").GetGuid();
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);

        (await Rejects(() => pc.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_full");
        (await Rejects(() => pc.Hub.InvokeAsync("StartGroupCall", group, true)))
            .Message.Should().Contain("group_call_full");
        // A participant rejoining (reconnect) is not counted twice.
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
    }

    [Fact]
    public async Task Last_leave_ends_the_call_and_late_members_can_ask_for_running_calls()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        var otherGroup = await GroupAsync(a, b.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);

        await pa.Hub.InvokeAsync("StartGroupCall", group, false);
        var callId = (await pa.WaitCallAsync(e => Is(e, "joined"))).GetProperty("callId").GetGuid();
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id));

        // C connects late (was offline at the ring) and asks what is running.
        await using (var pc = await ConnectAsync(Factory, c))
        {
            await pc.Hub.InvokeAsync("RequestGroupCalls");
            var state = await pc.WaitCallAsync(e => Is(e, "state"));
            state.GetProperty("callId").GetGuid().Should().Be(callId);
            Roster(state).Should().Equal(a.Id, b.Id);
        }

        await pb.Hub.InvokeAsync("LeaveGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id));
        // Leaving twice is a no-op, not an error.
        await pb.Hub.InvokeAsync("LeaveGroupCall", group, callId);

        // One call per device: A starting a call in another group leaves this
        // one, and being its last participant ends it.
        await pa.Hub.InvokeAsync("StartGroupCall", otherGroup, false);
        var ended = await pb.WaitCallAsync(e => Is(e, "ended") && e.GetProperty("callId").GetGuid() == callId);
        ended.GetProperty("reason").GetString().Should().Be("empty");
        (await Rejects(() => pb.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_not_found");

        var otherCall = (await pa.WaitCallAsync(e => Is(e, "joined") && e.GetProperty("groupId").GetGuid() == otherGroup))
            .GetProperty("callId").GetGuid();
        await pa.Hub.InvokeAsync("LeaveGroupCall", otherGroup, otherCall);
        await pb.WaitCallAsync(e => Is(e, "ended") && e.GetProperty("callId").GetGuid() == otherCall);

        pb.Calls.Clear();
        await pb.Hub.InvokeAsync("RequestGroupCalls");
        await Task.Delay(300);
        pb.Calls.Should().BeEmpty("no call is running any more");
    }

    [Fact]
    public async Task A_member_removed_from_the_group_is_dropped_from_the_call()
    {
        var admin = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(admin, b.Id, c.Id);
        await using var pa = await ConnectAsync(Factory, admin);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);

        await pa.Hub.InvokeAsync("StartGroupCall", group, false);
        var callId = (await pa.WaitCallAsync(e => Is(e, "joined"))).GetProperty("callId").GetGuid();
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(admin.Id, b.Id));

        (await admin.Http.DeleteAsync($"/groups/{group}/members/{b.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        var ended = await pb.WaitCallAsync(e => Is(e, "ended"));
        ended.GetProperty("reason").GetString().Should().Be("removed");
        await pa.WaitCallAsync(StateWith(admin.Id));
        await pc.WaitCallAsync(StateWith(admin.Id));

        (await Rejects(() => pb.Hub.InvokeAsync("GroupCallSignal", group, callId, admin.Id, "offer", "x")))
            .Message.Should().Contain("not_in_group_call");
        (await Rejects(() => pb.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("not_a_group_member");

        // Removing a member who was only rung still clears their ring.
        (await admin.Http.DeleteAsync($"/groups/{group}/members/{c.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await pc.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
        await Task.Delay(300);
        pa.Calls.Should().NotContain(e => Is(e, "ended"), "the admin is still in the call");
    }

    [Fact]
    public async Task Business_groups_bots_and_companions_cannot_start_a_group_call()
    {
        var a = await DeviceAsync(Factory);
        var companion = await DeviceAsync(Factory);
        var bot = await DeviceAsync(Factory, isBot: true);
        var b = await DeviceAsync(Factory);
        var group = await GroupAsync(a, bot.Id, b.Id);
        var business = await GroupAsync(a, b.Id);
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            // Business groups keep BusinessCallSignal (G5); the flag is all the
            // hub looks at, so set it directly instead of enrolling an org.
            var row = await db.Groups.SingleAsync(g => g.GroupId == business);
            row.OrganizationId = Guid.NewGuid();
            db.DeviceLists.Add(new DeviceList
            {
                PrimaryDeviceId = a.Id, Version = 1, Payload = [1], Signature = new byte[64],
                UpdatedAt = DateTimeOffset.UtcNow,
                Members = [new DeviceListMember { DeviceId = companion.Id, PrimaryDeviceId = a.Id }]
            });
            await db.SaveChangesAsync();
        }
        await using var pa = await ConnectAsync(Factory, a);
        await using var pBot = await ConnectAsync(Factory, bot);
        await using var pComp = await ConnectAsync(Factory, companion);

        (await Rejects(() => pa.Hub.InvokeAsync("StartGroupCall", business, false)))
            .Message.Should().Contain("group_call_business_unsupported");
        (await Rejects(() => pBot.Hub.InvokeAsync("StartGroupCall", group, false)))
            .Message.Should().Contain("group_call_bot");
        // v1: calls stay on the primary (G7).
        (await Rejects(() => pComp.Hub.InvokeAsync("StartGroupCall", group, false)))
            .Message.Should().Contain("not_a_group_member");

        await pa.Hub.InvokeAsync("StartGroupCall", group, false);
        var callId = (await pa.WaitCallAsync(e => Is(e, "joined"))).GetProperty("callId").GetGuid();
        (await Rejects(() => pBot.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_bot");
        (await Rejects(() => pComp.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("not_a_group_member");
        await pBot.Hub.InvokeAsync("RequestGroupCalls");
        await pComp.Hub.InvokeAsync("RequestGroupCalls");
        await Task.Delay(300);
        pBot.Calls.Should().BeEmpty();
        pComp.Calls.Should().BeEmpty();
    }

    [Fact]
    public async Task A_dropped_connection_leaves_the_call_after_the_grace_unless_the_device_rejoins()
    {
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.UseSetting("GroupCalls:ReconnectGraceSeconds", "2"));
        var a = await DeviceAsync(factory);
        var b = await DeviceAsync(factory);
        var c = await DeviceAsync(factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        await using var pa = await ConnectAsync(factory, a);

        await pa.Hub.InvokeAsync("StartGroupCall", group, false);
        var callId = (await pa.WaitCallAsync(e => Is(e, "joined"))).GetProperty("callId").GetGuid();
        var pb = await ConnectAsync(factory, b);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        var pc = await ConnectAsync(factory, c);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id, c.Id));

        // B's network blips: a new connection rejoins inside the grace.
        await pb.DisposeAsync();
        await using var pb2 = await ConnectAsync(factory, b);
        await pb2.Hub.InvokeAsync("JoinGroupCall", group, callId);
        var rejoined = await pb2.WaitCallAsync(e => Is(e, "joined"));
        Roster(rejoined).Should().BeEquivalentTo([a.Id, c.Id]);
        rejoined.GetProperty("rejoined").GetBoolean().Should().BeTrue("the others kept their connections to B");
        // C goes away for good.
        await pc.DisposeAsync();

        await pa.WaitCallAsync(StateWith(a.Id, b.Id), timeoutMs: 8000);
        await Task.Delay(2500);
        pa.Calls.Where(e => Is(e, "state")).SkipWhile(e => !StateWith(a.Id, b.Id, c.Id)(e))
            .Should().NotContain(e => !Roster(e).Contains(b.Id),
            "B rejoined inside the grace and must never have left the roster");
    }
}
