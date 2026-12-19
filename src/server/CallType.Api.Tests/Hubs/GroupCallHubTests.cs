// ---------------------------------------------------------------------------
// GroupCallHubTests.cs - mesh group call signalling (spec 2026-11-08)
// ---------------------------------------------------------------------------
// Real hub over the in-memory test server, real Postgres. Each device gets
// its own HubConnection; GroupCall / GroupCallSignal events are collected
// per connection. Push is recorded through the virtual SendPushAsync seam
// (same as MutePushTests). Every hub connection and HTTP call of one test
// uses ONE factory, because the call roster is a singleton per host.
//
// "Nothing arrives" assertions use a barrier instead of a sleep where one
// exists: RequestGroupCalls answers with a "sync" on the same connection, so
// everything the server sent that device before is already here.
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

        /// <summary>When set, every push waits for it (a slow provider).</summary>
        public TaskCompletionSource? Gate;

        /// <summary>Pushes that reached the provider and found it hanging.</summary>
        public int Waiting => Volatile.Read(ref _waiting);
        private int _waiting;

        public override async Task SendPushAsync(Guid recipientDeviceId, PushNotification notification)
        {
            if (Gate is { } gate)
            {
                Interlocked.Increment(ref _waiting);
                await gate.Task;
            }
            Pushed.Enqueue((recipientDeviceId, notification));
        }
    }

    private RecordingPush NewPush() => new(
        Factory.Services.GetRequiredService<IServiceScopeFactory>(),
        Factory.Services.GetServices<IPushSender>(),
        Factory.Services.GetRequiredService<ILogger<PushNotificationService>>());

    private sealed record Dev(Guid Id, string Token, HttpClient Http);

    // Generous: the suite shares the host with other test runs.
    private const int WaitMs = 20000;

    /// <summary>A device's live hub connection plus everything it received.</summary>
    private sealed class Peer : IAsyncDisposable
    {
        public required Dev Dev;
        public required HubConnection Hub;
        public readonly ConcurrentQueue<JsonElement> Calls = new();
        public readonly ConcurrentQueue<JsonElement> Signals = new();

        public Guid Id => Dev.Id;

        public async Task<JsonElement> WaitCallAsync(Func<JsonElement, bool> match, int timeoutMs = WaitMs)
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

        public async Task<JsonElement> WaitSignalAsync(int timeoutMs = WaitMs)
        {
            var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (DateTime.UtcNow < deadline)
            {
                if (Signals.TryPeek(out var e)) return e;
                await Task.Delay(25);
            }
            throw new TimeoutException("expected GroupCallSignal not received");
        }

        /// <summary>
        /// Barrier: returns the "sync" answer of a fresh RequestGroupCalls.
        /// Everything sent to this connection before it has arrived by then.
        /// </summary>
        public async Task<JsonElement> SyncAsync()
        {
            var before = Calls.Count(e => Is(e, "sync"));
            await Hub.InvokeAsync("RequestGroupCalls");
            var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
            while (DateTime.UtcNow < deadline)
            {
                var syncs = Calls.Where(e => Is(e, "sync")).ToList();
                if (syncs.Count > before) return syncs[^1];
                await Task.Delay(25);
            }
            throw new TimeoutException("expected sync not received");
        }

        public ValueTask DisposeAsync() => Hub.DisposeAsync();
    }

    private static bool Is(JsonElement e, string type) => e.GetProperty("type").GetString() == type;

    /// <summary>The participant DEVICES of a joined/state event, in roster order.</summary>
    private static Guid[] Roster(JsonElement e) =>
        e.GetProperty("participants").EnumerateArray().Select(p => p.GetProperty("deviceId").GetGuid()).ToArray();

    private static Guid[] Identities(JsonElement e) =>
        e.GetProperty("participants").EnumerateArray().Select(p => p.GetProperty("identityId").GetGuid()).ToArray();

    private static long Version(JsonElement e) => e.GetProperty("version").GetInt64();

    private static Func<JsonElement, bool> StateWith(params Guid[] ids) =>
        e => Is(e, "state") && Roster(e).OrderBy(x => x).SequenceEqual(ids.OrderBy(x => x));

    /// <param name="groupCalls">Publishes capability gcall1 (an app that knows group calls).</param>
    private async Task<Dev> DeviceAsync(WebApplicationFactory<Program> factory, bool isBot = false,
        bool groupCalls = true)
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
        if (groupCalls && !isBot)
            (await http.PutAsJsonAsync($"/devices/{id}/capabilities",
                new { capabilities = new[] { GroupCallService.Capability } }))
                .StatusCode.Should().Be(HttpStatusCode.NoContent);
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

    private async Task WithDbAsync(Func<AppDbContext, Task> work)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await work(db);
        await db.SaveChangesAsync();
    }

    /// <summary>Links companions to a primary: the rows the hub reads (the list endpoint has its own tests).</summary>
    private Task LinkAsync(Guid primary, params Guid[] companions) => WithDbAsync(db =>
    {
        db.DeviceLists.Add(new DeviceList
        {
            PrimaryDeviceId = primary, Version = 1, Payload = [1], Signature = new byte[64],
            UpdatedAt = DateTimeOffset.UtcNow,
            Members = companions.Select(c => new DeviceListMember { DeviceId = c, PrimaryDeviceId = primary }).ToList()
        });
        return Task.CompletedTask;
    });

    /// <summary>
    /// A space with one open channel (every member) and one private channel
    /// (only <paramref name="privateMembers"/>). Seeded rows: the space
    /// endpoints have their own tests, here the call path reads the rows.
    /// </summary>
    private async Task<(Guid Space, Guid Open, Guid Private)> SpaceAsync(Guid[] members, Guid[] privateMembers)
    {
        var (spaceId, open, priv, now) = (Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), DateTimeOffset.UtcNow);
        await WithDbAsync(db =>
        {
            db.Spaces.Add(new Space { SpaceId = spaceId, CreatedBy = members[0], CreatedAt = now, DefaultChannelId = open });
            foreach (var m in members)
                db.SpaceMembers.Add(new SpaceMember
                {
                    SpaceId = spaceId, DeviceId = m, JoinedAt = now,
                    Role = m == members[0] ? SpaceMember.RoleOwner : SpaceMember.RoleMember,
                });
            foreach (var (groupId, visibility, who) in new[]
                     {
                         (open, Group.VisibilityOpen, members), (priv, Group.VisibilityPrivate, privateMembers)
                     })
            {
                db.Groups.Add(new Group
                {
                    GroupId = groupId, CreatedBy = who[0], CreatedAt = now, SpaceId = spaceId, Visibility = visibility,
                });
                foreach (var m in who)
                    db.GroupMembers.Add(new GroupMember
                    {
                        GroupId = groupId, DeviceId = m, Role = m == who[0] ? "admin" : "member", JoinedAt = now,
                    });
            }
            return Task.CompletedTask;
        });
        return (spaceId, open, priv);
    }

    private static async Task<Guid> StartAsync(Peer peer, Guid group, bool video = false)
    {
        await peer.Hub.InvokeAsync("StartGroupCall", group, video);
        return (await peer.WaitCallAsync(e => Is(e, "joined") && e.GetProperty("groupId").GetGuid() == group))
            .GetProperty("callId").GetGuid();
    }

    [Fact]
    public async Task Start_rings_online_humans_pushes_offline_ones_and_skips_bots_muted_blocking_old_and_own_devices()
    {
        var push = NewPush();
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push)));
        var a = await DeviceAsync(factory);
        var aWeb = await DeviceAsync(factory);
        var online = await DeviceAsync(factory);
        var onlineWeb = await DeviceAsync(factory);
        var offline = await DeviceAsync(factory);
        var mutedOnline = await DeviceAsync(factory);
        var blocker = await DeviceAsync(factory);
        var oldApp = await DeviceAsync(factory, groupCalls: false);
        var bot = await DeviceAsync(factory, isBot: true);
        await LinkAsync(a.Id, aWeb.Id);
        await LinkAsync(online.Id, onlineWeb.Id);
        var group = await GroupAsync(a, online.Id, offline.Id, mutedOnline.Id, blocker.Id, oldApp.Id, bot.Id);
        (await mutedOnline.Http.PutAsJsonAsync($"/groups/{group}/mute", new { mode = "all" }))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await blocker.Http.PutAsync($"/blocks/{a.Id}", null)).IsSuccessStatusCode.Should().BeTrue();

        await using var pa = await ConnectAsync(factory, a);
        await using var paWeb = await ConnectAsync(factory, aWeb);
        await using var pOnline = await ConnectAsync(factory, online);
        await using var pOnlineWeb = await ConnectAsync(factory, onlineWeb);
        await using var pMuted = await ConnectAsync(factory, mutedOnline);
        await using var pBlocker = await ConnectAsync(factory, blocker);
        await using var pOld = await ConnectAsync(factory, oldApp);
        await using var pBot = await ConnectAsync(factory, bot);

        await pa.Hub.InvokeAsync("StartGroupCall", group, true);

        var joined = await pa.WaitCallAsync(e => Is(e, "joined"));
        Roster(joined).Should().BeEmpty("nobody else is in the call yet, so there is nobody to offer to");
        joined.GetProperty("video").GetBoolean().Should().BeTrue();
        joined.GetProperty("maxParticipants").GetInt32().Should().Be(4);
        joined.GetProperty("rang").GetBoolean().Should().BeTrue();
        var callId = joined.GetProperty("callId").GetGuid();
        var state = await pa.WaitCallAsync(StateWith(a.Id));
        Identities(state).Should().Equal(a.Id);

        // Every device of another member identity rings, the phone and the web.
        foreach (var peer in new[] { pOnline, pOnlineWeb })
        {
            var ring = await peer.WaitCallAsync(e => Is(e, "ring"));
            ring.GetProperty("callId").GetGuid().Should().Be(callId);
            ring.GetProperty("groupId").GetGuid().Should().Be(group);
            ring.GetProperty("callerId").GetGuid().Should().Be(a.Id);
            ring.GetProperty("callerIdentityId").GetGuid().Should().Be(a.Id);
            ring.GetProperty("video").GetBoolean().Should().BeTrue();
            await peer.WaitCallAsync(StateWith(a.Id));
        }
        // Not rung, but they all see the call (banner, join late G11).
        foreach (var peer in new[] { pMuted, pBlocker, pOld, paWeb })
            await peer.WaitCallAsync(StateWith(a.Id));
        // The ring loop runs after the reply; the push to the one offline
        // device that may ring is its last visible effect.
        var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
        while (push.Pushed.IsEmpty && DateTime.UtcNow < deadline) await Task.Delay(25);
        await Task.Delay(500);

        foreach (var peer in new[] { pMuted, pBlocker, pOld, paWeb, pa })
            peer.Calls.Should().NotContain(e => Is(e, "ring"));
        pBot.Calls.Should().BeEmpty("bots never ring and never see a call (G6)");
        push.Pushed.Select(p => p.Device).Should().Equal(offline.Id);
        push.Pushed.Single().Push.Should().Be(PushNotification.ForCall(group));
        push.Pushed.Single().Push.Type.Should().Be("incoming_call");
    }

    [Fact]
    public async Task A_big_group_is_not_rung_and_the_start_does_not_wait_for_pushes()
    {
        var push = NewPush();
        await using var factory = Factory.WithWebHostBuilder(b =>
        {
            b.UseSetting("GroupCalls:MaxRingIdentities", "1");
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push));
        });
        var a = await DeviceAsync(factory);
        var b1 = await DeviceAsync(factory);
        var c = await DeviceAsync(factory);
        var big = await GroupAsync(a, b1.Id, c.Id);
        var small = await GroupAsync(a, c.Id);
        await using var pa = await ConnectAsync(factory, a);
        await using var pb = await ConnectAsync(factory, b1);

        // Two other people with a limit of one: banner only.
        await pa.Hub.InvokeAsync("StartGroupCall", big, false);
        var joined = await pa.WaitCallAsync(e => Is(e, "joined"));
        joined.GetProperty("rang").GetBoolean().Should().BeFalse();
        await pb.WaitCallAsync(StateWith(a.Id));
        await pa.Hub.InvokeAsync("LeaveGroupCall", big, joined.GetProperty("callId").GetGuid());
        await pb.WaitCallAsync(e => Is(e, "ended"));
        (await pb.SyncAsync()).GetProperty("calls").GetArrayLength().Should().Be(0);
        pb.Calls.Should().NotContain(e => Is(e, "ring"));
        push.Pushed.Should().BeEmpty();

        // A push provider that hangs must not hold the starter's connection:
        // the start returns and the next invocation is served.
        push.Gate = new TaskCompletionSource();
        await pa.Hub.InvokeAsync("StartGroupCall", small, false).WaitAsync(TimeSpan.FromMilliseconds(WaitMs));
        await pa.SyncAsync();
        push.Pushed.Should().BeEmpty();
        push.Gate.SetResult();
        var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
        while (push.Pushed.IsEmpty && DateTime.UtcNow < deadline) await Task.Delay(25);
        push.Pushed.Select(p => p.Device).Should().Equal(c.Id);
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

        var callId = await StartAsync(pa, group);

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
        // A non-member can neither join nor start, and sees no call.
        (await Rejects(() => ps.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("not_a_group_member");
        (await Rejects(() => ps.Hub.InvokeAsync("StartGroupCall", group, false)))
            .Message.Should().Contain("not_a_group_member");
        (await ps.SyncAsync()).GetProperty("calls").GetArrayLength().Should().Be(0);
        ps.Calls.Should().OnlyContain(e => Is(e, "sync"));
        await pc.SyncAsync();
        pc.Signals.Should().BeEmpty();
    }

    [Fact]
    public async Task A_blocked_pair_shares_the_call_but_exchanges_no_signal_in_either_direction()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        (await a.Http.PutAsync($"/blocks/{b.Id}", null)).IsSuccessStatusCode.Should().BeTrue();
        await using var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);
        var callId = await StartAsync(pa, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id, c.Id));

        // A blocked B: accepted like a success, never delivered, whoever
        // sends. ICE too (first, before any description decided the pair):
        // a candidate is a network address.
        foreach (var (from, to) in new[] { (pb, a.Id), (pa, b.Id) })
            foreach (var type in new[] { "ice-candidate", "offer", "answer", "ice-candidate" })
                await from.Hub.InvokeAsync("GroupCallSignal", group, callId, to, type, "x");
        // Barrier and proof that the relay itself works: C reaches both.
        await pc.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "ice-candidate", "from-c");
        await pc.Hub.InvokeAsync("GroupCallSignal", group, callId, b.Id, "ice-candidate", "from-c");
        foreach (var p in new[] { pa, pb })
        {
            (await p.WaitSignalAsync()).GetProperty("senderId").GetGuid().Should().Be(c.Id);
            await p.SyncAsync();
            p.Signals.Should().OnlyContain(s => s.GetProperty("senderId").GetGuid() == c.Id);
        }
    }

    [Fact]
    public async Task Somebody_added_during_a_call_gets_its_roster_at_once()
    {
        var admin = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var late = await DeviceAsync(Factory);
        var group = await GroupAsync(admin, b.Id);
        await using var pa = await ConnectAsync(Factory, admin);
        await using var pLate = await ConnectAsync(Factory, late);
        var callId = await StartAsync(pa, group);

        // Nobody joins or leaves: the membership endpoint alone must tell
        // the new member that a call runs (banner with Join).
        (await admin.Http.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = late.Id }))
            .IsSuccessStatusCode.Should().BeTrue();
        var state = await pLate.WaitCallAsync(StateWith(admin.Id));
        state.GetProperty("callId").GetGuid().Should().Be(callId);

        // Removed and added back during the same call: the roster comes
        // again and the join works.
        (await admin.Http.DeleteAsync($"/groups/{group}/members/{late.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        var ended = await pLate.WaitCallAsync(e => Is(e, "ended"));
        ended.GetProperty("reason").GetString().Should().Be("removed");
        var before = pLate.Calls.Count(e => Is(e, "state"));
        (await admin.Http.PutAsJsonAsync($"/groups/{group}/members", new { deviceId = late.Id }))
            .IsSuccessStatusCode.Should().BeTrue();
        await pLate.WaitCallAsync(_ => pLate.Calls.Count(e => Is(e, "state")) > before);
        var again = pLate.Calls.Last(e => Is(e, "state"));
        Roster(again).Should().Equal(admin.Id);
        Version(again).Should().BeGreaterThanOrEqualTo(Version(ended), "the app drops an older roster");
        await pLate.Hub.InvokeAsync("JoinGroupCall", group, callId);
        Roster(await pLate.WaitCallAsync(e => Is(e, "joined"))).Should().Equal(admin.Id);
    }

    [Fact]
    public async Task Hanging_pushes_do_not_delay_the_ring_of_online_members_and_are_dropped_when_the_call_ends()
    {
        var push = NewPush();
        push.Gate = new TaskCompletionSource();
        await using var factory = Factory.WithWebHostBuilder(b =>
        {
            b.UseSetting("GroupCalls:PushConcurrency", "2");
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push));
        });
        var a = await DeviceAsync(factory);
        var online = await DeviceAsync(factory);
        var offline = new List<Dev>();
        // Two more offline devices than pushes run at once (2).
        for (var i = 0; i < 4; i++) offline.Add(await DeviceAsync(factory));
        // The online member is the LAST of the audience.
        var group = await GroupAsync(a, [.. offline.Select(d => d.Id), online.Id]);
        await using var pa = await ConnectAsync(factory, a);
        await using var pOnline = await ConnectAsync(factory, online);

        var callId = await StartAsync(pa, group);
        // Every push provider request hangs; the online member still rings.
        await pOnline.WaitCallAsync(e => Is(e, "ring"));
        var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
        while (push.Waiting < 2 && DateTime.UtcNow < deadline) await Task.Delay(25);
        push.Waiting.Should().Be(2, "bounded: the other two wait for a free slot");

        // The call ends while two alerts have not been handed to a provider.
        await pa.Hub.InvokeAsync("LeaveGroupCall", group, callId);
        await pOnline.WaitCallAsync(e => Is(e, "ended"));
        push.Gate.SetResult();
        while (push.Pushed.Count < 2 && DateTime.UtcNow < deadline) await Task.Delay(25);
        await Task.Delay(500);
        push.Pushed.Should().HaveCount(2, "no alert is sent for a call that is over");
        push.Waiting.Should().Be(2);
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
    public async Task Last_leave_ends_the_call_and_a_sync_replaces_what_a_late_device_knows()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        var otherGroup = await GroupAsync(a, b.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);

        var callId = await StartAsync(pa, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id));

        // C connects late (was offline at the ring) and asks what is running.
        await using (var pc = await ConnectAsync(Factory, c))
        {
            var calls = (await pc.SyncAsync()).GetProperty("calls");
            calls.GetArrayLength().Should().Be(1);
            calls[0].GetProperty("callId").GetGuid().Should().Be(callId);
            calls[0].GetProperty("type").GetString().Should().Be("state");
            Roster(calls[0]).Should().Equal(a.Id, b.Id);
        }

        await pb.Hub.InvokeAsync("LeaveGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id));
        // Leaving twice is a no-op, not an error.
        await pb.Hub.InvokeAsync("LeaveGroupCall", group, callId);

        // One call per device: A starting a call in another group leaves this
        // one, and being its last participant ends it.
        var otherCall = await StartAsync(pa, otherGroup);
        var ended = await pb.WaitCallAsync(e => Is(e, "ended") && e.GetProperty("callId").GetGuid() == callId);
        ended.GetProperty("reason").GetString().Should().Be("empty");
        (await Rejects(() => pb.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_not_found");

        await pa.Hub.InvokeAsync("LeaveGroupCall", otherGroup, otherCall);
        await pb.WaitCallAsync(e => Is(e, "ended") && e.GetProperty("callId").GetGuid() == otherCall);

        // The empty list is sent too: it is what clears a stale banner.
        (await pb.SyncAsync()).GetProperty("calls").GetArrayLength().Should().Be(0);
    }

    [Fact]
    public async Task Versions_grow_and_joins_at_the_same_moment_end_in_one_roster_everywhere()
    {
        var devices = new List<Dev>();
        for (var i = 0; i < 5; i++) devices.Add(await DeviceAsync(Factory));
        var group = await GroupAsync(devices[0], devices.Skip(1).Select(d => d.Id).ToArray());
        var peers = new List<Peer>();
        foreach (var d in devices) peers.Add(await ConnectAsync(Factory, d));
        try
        {
            var callId = await StartAsync(peers[0], group);
            // Everybody answers the ring at once (the normal case).
            await Task.WhenAll(peers.Skip(1).Select(p => p.Hub.InvokeAsync("JoinGroupCall", group, callId)));
            var all = devices.Select(d => d.Id).ToArray();
            foreach (var p in peers)
            {
                var full = await p.WaitCallAsync(StateWith(all));
                await p.SyncAsync();
                var states = p.Calls.Where(e => Is(e, "state")).ToList();
                // Whatever order the broadcasts arrived in, the newest
                // version is the full roster, and a version names one roster.
                Version(full).Should().Be(states.Max(Version));
                states.GroupBy(Version).Should().OnlyContain(g =>
                    g.Select(e => string.Join(",", Roster(e))).Distinct().Count() == 1);
                Version(p.Calls.First(e => Is(e, "joined"))).Should().BeGreaterThan(0);
            }
        }
        finally
        {
            foreach (var p in peers) await p.DisposeAsync();
        }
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

        var callId = await StartAsync(pa, group);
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
        await pa.SyncAsync();
        pa.Calls.Should().NotContain(e => Is(e, "ended"), "the admin is still in the call");
    }

    [Fact]
    public async Task A_membership_change_nobody_hooked_is_healed_by_the_next_offer_and_the_next_join()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var d = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id, d.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);
        await using var pd = await ConnectAsync(Factory, d);
        var callId = await StartAsync(pa, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id, c.Id));

        // The rows vanish behind the server's back (a path without a hook).
        await WithDbAsync(db => db.GroupMembers
            .Where(m => m.GroupId == group && m.DeviceId == b.Id).ExecuteDeleteAsync());
        // No new media path with a device that is no member any more.
        (await Rejects(() => pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "x")))
            .Message.Should().Contain("not_in_group_call");
        (await pb.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
        await pa.WaitCallAsync(StateWith(a.Id, c.Id));

        await WithDbAsync(db => db.GroupMembers
            .Where(m => m.GroupId == group && m.DeviceId == c.Id).ExecuteDeleteAsync());
        // The next join frees the seat before it counts the seats.
        await pd.Hub.InvokeAsync("JoinGroupCall", group, callId);
        Roster(await pd.WaitCallAsync(e => Is(e, "joined"))).Should().Equal(a.Id);
        await pa.WaitCallAsync(StateWith(a.Id, d.Id));
        (await pc.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
    }

    [Fact]
    public async Task Business_groups_and_bots_are_refused_and_any_device_of_a_member_may_call()
    {
        var a = await DeviceAsync(Factory);
        var companion = await DeviceAsync(Factory);
        var bot = await DeviceAsync(Factory, isBot: true);
        var b = await DeviceAsync(Factory);
        var bWeb = await DeviceAsync(Factory);
        var group = await GroupAsync(a, bot.Id, b.Id);
        var business = await GroupAsync(a, b.Id);
        // Business groups keep BusinessCallSignal (G5); the flag is all the
        // hub looks at, so set it directly instead of enrolling an org.
        await WithDbAsync(async db =>
            (await db.Groups.SingleAsync(g => g.GroupId == business)).OrganizationId = Guid.NewGuid());
        await LinkAsync(a.Id, companion.Id);
        await LinkAsync(b.Id, bWeb.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pBot = await ConnectAsync(Factory, bot);
        await using var pComp = await ConnectAsync(Factory, companion);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pbWeb = await ConnectAsync(Factory, bWeb);

        (await Rejects(() => pa.Hub.InvokeAsync("StartGroupCall", business, false)))
            .Message.Should().Contain("group_call_business_unsupported");
        (await Rejects(() => pBot.Hub.InvokeAsync("StartGroupCall", group, false)))
            .Message.Should().Contain("group_call_bot");

        // A linked device (web) starts the call: it is a device of member A.
        var callId = await StartAsync(pComp, group);
        var state = await pComp.WaitCallAsync(StateWith(companion.Id));
        Identities(state).Should().Equal(a.Id);
        // The phone of the same person sees it and is not rung; a second
        // device of one person cannot take a second seat.
        await pa.WaitCallAsync(StateWith(companion.Id));
        (await Rejects(() => pa.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_elsewhere");
        (await Rejects(() => pa.Hub.InvokeAsync("StartGroupCall", group, false)))
            .Message.Should().Contain("group_call_elsewhere");
        (await Rejects(() => pBot.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_bot");

        // Both devices of B ring; B answers on the web, the phone learns it
        // from the state (its own identity is in the roster).
        await pb.WaitCallAsync(e => Is(e, "ring"));
        await pbWeb.WaitCallAsync(e => Is(e, "ring"));
        await pbWeb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        Roster(await pbWeb.WaitCallAsync(e => Is(e, "joined"))).Should().Equal(companion.Id);
        var both = await pb.WaitCallAsync(StateWith(companion.Id, bWeb.Id));
        Identities(both).Should().Equal(a.Id, b.Id);
        var synced = (await pa.SyncAsync()).GetProperty("calls");
        Roster(synced[0]).Should().Equal(companion.Id, bWeb.Id);

        await pBot.Hub.InvokeAsync("RequestGroupCalls");
        await pa.SyncAsync();
        pBot.Calls.Should().BeEmpty();
        pa.Calls.Should().NotContain(e => Is(e, "ring"), "the starter's own devices are never rung");
    }

    [Fact]
    public async Task Channels_follow_their_own_members_an_archived_channel_has_no_calls_and_leaving_the_space_leaves_the_call()
    {
        var owner = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var space = await SpaceAsync([owner.Id, b.Id, c.Id], [b.Id, c.Id]);
        await using var po = await ConnectAsync(Factory, owner);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);

        // Private channel: the space owner is no member of it, so no call,
        // no roster and no ring for the owner.
        var privCall = await StartAsync(pb, space.Private);
        await pc.WaitCallAsync(e => Is(e, "ring") && e.GetProperty("groupId").GetGuid() == space.Private);
        (await Rejects(() => po.Hub.InvokeAsync("JoinGroupCall", space.Private, privCall)))
            .Message.Should().Contain("not_a_group_member");
        (await po.SyncAsync()).GetProperty("calls").GetArrayLength().Should().Be(0);
        po.Calls.Should().OnlyContain(e => Is(e, "sync"));
        await pb.Hub.InvokeAsync("LeaveGroupCall", space.Private, privCall);

        // Open channel: every member of the space.
        var callId = await StartAsync(po, space.Open);
        await pb.Hub.InvokeAsync("JoinGroupCall", space.Open, callId);
        await pc.Hub.InvokeAsync("JoinGroupCall", space.Open, callId);
        await po.WaitCallAsync(StateWith(owner.Id, b.Id, c.Id));

        // C leaves the SPACE: out of the channel, so out of its call.
        (await c.Http.DeleteAsync($"/spaces/{space.Space}/members/{c.Id}")).IsSuccessStatusCode.Should().BeTrue();
        (await pc.WaitCallAsync(e => Is(e, "ended") && e.GetProperty("callId").GetGuid() == callId))
            .GetProperty("reason").GetString().Should().Be("removed");
        await po.WaitCallAsync(StateWith(owner.Id, b.Id));

        // Archived = read only: the running call ends for everybody at the
        // next roster event, and no new one starts.
        await WithDbAsync(async db =>
            (await db.Groups.SingleAsync(g => g.GroupId == space.Open)).ArchivedAt = DateTimeOffset.UtcNow);
        (await Rejects(() => pb.Hub.InvokeAsync("GroupCallSignal", space.Open, callId, owner.Id, "offer", "x")))
            .Message.Should().Contain("not_in_group_call");
        foreach (var p in new[] { po, pb })
            (await p.WaitCallAsync(e => Is(e, "ended") && e.GetProperty("callId").GetGuid() == callId))
                .GetProperty("reason").GetString().Should().Be("closed");
        (await Rejects(() => po.Hub.InvokeAsync("StartGroupCall", space.Open, false)))
            .Message.Should().Contain("channel_archived");
    }

    [Fact]
    public async Task A_dropped_connection_leaves_the_call_after_the_grace_unless_the_device_rejoins()
    {
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.UseSetting("GroupCalls:ReconnectGraceSeconds", "2"));
        var a = await DeviceAsync(factory);
        var b = await DeviceAsync(factory);
        var bWeb = await DeviceAsync(factory);
        var c = await DeviceAsync(factory);
        await LinkAsync(b.Id, bWeb.Id);
        var group = await GroupAsync(a, b.Id, c.Id);
        await using var pa = await ConnectAsync(factory, a);

        var callId = await StartAsync(pa, group);
        var pb = await ConnectAsync(factory, b);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        var pc = await ConnectAsync(factory, c);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        var three = await pa.WaitCallAsync(StateWith(a.Id, b.Id, c.Id));

        // B's network blips: a new connection rejoins inside the grace.
        await pb.DisposeAsync();
        var pb2 = await ConnectAsync(factory, b);
        await pb2.Hub.InvokeAsync("JoinGroupCall", group, callId);
        var rejoined = await pb2.WaitCallAsync(e => Is(e, "joined"));
        Roster(rejoined).Should().BeEquivalentTo([a.Id, c.Id]);
        rejoined.GetProperty("rejoined").GetBoolean().Should().BeTrue("the others kept their connections to B");
        // C goes away for good.
        await pc.DisposeAsync();

        // The state after C's grace ran out (newer than the one with C).
        await pa.WaitCallAsync(e => StateWith(a.Id, b.Id)(e) && Version(e) > Version(three));
        pa.Calls.Where(e => Is(e, "state")).SkipWhile(e => !StateWith(a.Id, b.Id, c.Id)(e))
            .Should().NotContain(e => !Roster(e).Contains(b.Id),
            "B rejoined inside the grace and must never have left the roster");

        // B's phone loses its network for good; B continues on the web
        // inside the grace: the web takes the phone's seat at once.
        await pb2.DisposeAsync();
        await using var pbWeb = await ConnectAsync(factory, bWeb);
        var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
        while (true)
        {
            try
            {
                await pbWeb.Hub.InvokeAsync("JoinGroupCall", group, callId);
                break;
            }
            // The server has not seen the phone's socket close yet.
            catch (HubException e) when (e.Message.Contains("group_call_elsewhere") && DateTime.UtcNow < deadline)
            {
                await Task.Delay(25);
            }
        }
        var taken = await pbWeb.WaitCallAsync(e => Is(e, "joined"));
        taken.GetProperty("rejoined").GetBoolean().Should().BeFalse("a new device: the others must connect to it");
        Roster(taken).Should().Equal(a.Id);
        await pa.WaitCallAsync(StateWith(a.Id, bWeb.Id));
    }

    [Fact]
    public async Task A_second_connection_of_the_device_does_not_end_its_call_and_a_reloaded_page_frees_the_seat()
    {
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.UseSetting("GroupCalls:ReconnectGraceSeconds", "2"));
        var a = await DeviceAsync(factory);
        var b = await DeviceAsync(factory);
        var group = await GroupAsync(a, b.Id);
        var tab1 = await ConnectAsync(factory, a);
        await using var pb = await ConnectAsync(factory, b);
        var callId = await StartAsync(tab1, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pb.WaitCallAsync(StateWith(a.Id, b.Id));

        // A second browser tab of the same device: it finds itself listed
        // in a call it is not in and sends the clean-up leave of a ghost.
        await using var tab2 = await ConnectAsync(factory, a);
        Roster((await tab2.SyncAsync()).GetProperty("calls")[0]).Should().Contain(a.Id);
        await tab2.Hub.InvokeAsync("LeaveGroupCall", group, callId);
        Roster((await pb.SyncAsync()).GetProperty("calls")[0]).Should().BeEquivalentTo([a.Id, b.Id],
            "the first tab is live: its call is not ended from another tab");

        // The first tab is closed (or the page reloaded): the same leave
        // now frees the seat at once, without it the grace does.
        await tab1.DisposeAsync();
        var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
        while (true)
        {
            await tab2.Hub.InvokeAsync("LeaveGroupCall", group, callId);
            if (!Roster((await pb.SyncAsync()).GetProperty("calls")[0]).Contains(a.Id)) break;
            DateTime.UtcNow.Should().BeBefore(deadline, "the closed tab must leave the roster");
            await Task.Delay(25);
        }

        // The tab the call does not live on closing changes nothing.
        await tab2.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pb.WaitCallAsync(e => StateWith(a.Id, b.Id)(e) && Roster(e)[^1] == a.Id);
        var tab3 = await ConnectAsync(factory, a);
        await tab3.DisposeAsync();
        await Task.Delay(TimeSpan.FromSeconds(3));
        Roster((await pb.SyncAsync()).GetProperty("calls")[0]).Should().Contain(a.Id,
            "only the connection the call lives on starts the grace");
    }

    [Fact]
    public async Task Signals_and_a_removal_reach_the_tab_the_call_lives_on_not_the_newest_connection()
    {
        var admin = await DeviceAsync(Factory);
        var a = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(admin, a.Id, c.Id);
        await using var tab1 = await ConnectAsync(Factory, a);
        var callId = await StartAsync(tab1, group);

        // A second tab of the same device is now its newest connection.
        await using var tab2 = await ConnectAsync(Factory, a);
        await tab2.SyncAsync();

        // Somebody joins AFTER it was opened: roster and offer still reach
        // the tab the call is in, and the answer flows back.
        await using var pc = await ConnectAsync(Factory, c);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await tab1.WaitCallAsync(StateWith(a.Id, c.Id));
        await tab2.WaitCallAsync(StateWith(a.Id, c.Id));
        await pc.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "sdp");
        (await tab1.WaitSignalAsync()).GetProperty("senderId").GetGuid().Should().Be(c.Id);
        await tab1.Hub.InvokeAsync("GroupCallSignal", group, callId, c.Id, "answer", "sdp");
        (await pc.WaitSignalAsync()).GetProperty("senderId").GetGuid().Should().Be(a.Id);
        await tab2.SyncAsync();
        tab2.Signals.Should().BeEmpty("the second tab has no call");

        // Removed from the group: the tab that captures hears it.
        (await admin.Http.DeleteAsync($"/groups/{group}/members/{a.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await tab1.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
        (await tab2.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
        await pc.WaitCallAsync(StateWith(c.Id));
    }

    [Fact]
    public async Task A_block_during_a_call_cuts_the_pair_at_once_and_tells_only_the_blocker()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);
        var callId = await StartAsync(pa, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id, c.Id));

        // An established pair: its description found no block, ICE flows.
        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "x");
        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "ice-candidate", "x");
        await pa.SyncAsync();
        pa.Signals.Should().HaveCount(2);

        (await a.Http.PutAsync($"/blocks/{b.Id}", null)).IsSuccessStatusCode.Should().BeTrue();
        var drop = await pa.WaitCallAsync(e => Is(e, "drop"));
        drop.GetProperty("deviceId").GetGuid().Should().Be(b.Id);
        drop.GetProperty("callId").GetGuid().Should().Be(callId);
        drop.GetProperty("groupId").GetGuid().Should().Be(group);

        // Candidates of the old description are no longer relayed, either
        // way, and the blocked side is told nothing.
        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "ice-candidate", "late");
        await pa.Hub.InvokeAsync("GroupCallSignal", group, callId, b.Id, "ice-candidate", "late");
        await pc.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "ice-candidate", "from-c");
        await pc.Hub.InvokeAsync("GroupCallSignal", group, callId, b.Id, "ice-candidate", "from-c");
        await pa.SyncAsync();
        await pb.SyncAsync();
        pa.Signals.Should().HaveCount(3).And.NotContain(s => s.GetProperty("payload").GetString() == "late");
        pb.Signals.Should().OnlyContain(s => s.GetProperty("senderId").GetGuid() == c.Id);
        pb.Calls.Should().NotContain(e => Is(e, "drop"));
        pc.Calls.Should().NotContain(e => Is(e, "drop"));
        Roster((await pc.SyncAsync()).GetProperty("calls")[0]).Should().BeEquivalentTo([a.Id, b.Id, c.Id],
            "both stay in the call");
    }

    [Fact]
    public async Task A_companion_whose_primary_was_deleted_without_it_leaves_the_call()
    {
        var a = await DeviceAsync(Factory);
        var phone = await DeviceAsync(Factory);
        var web = await DeviceAsync(Factory);
        await LinkAsync(phone.Id, web.Id);
        var group = await GroupAsync(a, phone.Id);
        await using var pa = await ConnectAsync(Factory, a);
        await using var pw = await ConnectAsync(Factory, web);
        var callId = await StartAsync(pa, group);
        await pw.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, web.Id));

        (await phone.Http.DeleteAsync($"/devices/{phone.Id}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await pw.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
        await pa.WaitCallAsync(StateWith(a.Id));
    }

    [Fact]
    public async Task A_bot_linked_to_a_member_is_outside_and_a_legacy_companion_row_admits_only_that_device()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var bBot = await DeviceAsync(Factory, isBot: true);
        var c = await DeviceAsync(Factory);
        var cWeb = await DeviceAsync(Factory);
        await LinkAsync(b.Id, bBot.Id);
        await LinkAsync(c.Id, cWeb.Id);
        var group = await GroupAsync(a, b.Id);
        // A row from before 1.5.0 that the migration left alone: it names
        // the companion, not the identity.
        await WithDbAsync(db =>
        {
            db.GroupMembers.Add(new GroupMember { GroupId = group, DeviceId = cWeb.Id, Role = "member" });
            return Task.CompletedTask;
        });
        await using var pa = await ConnectAsync(Factory, a);
        await using var pBot = await ConnectAsync(Factory, bBot);
        await using var pc = await ConnectAsync(Factory, c);
        await using var pcWeb = await ConnectAsync(Factory, cWeb);

        var callId = await StartAsync(pa, group);
        await pcWeb.WaitCallAsync(e => Is(e, "ring"));
        (await Rejects(() => pBot.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("group_call_bot");
        (await Rejects(() => pc.Hub.InvokeAsync("JoinGroupCall", group, callId)))
            .Message.Should().Contain("not_a_group_member");
        (await pc.SyncAsync()).GetProperty("calls").GetArrayLength().Should().Be(0);

        await pcWeb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        var both = await pa.WaitCallAsync(StateWith(a.Id, cWeb.Id));
        Identities(both).Should().Equal(a.Id, c.Id);
        // Barrier: everything sent so far has arrived.
        await pa.SyncAsync();
        await pBot.Hub.InvokeAsync("RequestGroupCalls");
        pBot.Calls.Should().BeEmpty("a bot device of a human member hears nothing of calls");
        pc.Calls.Should().OnlyContain(e => Is(e, "sync"), "the phone is not in the audience of a device row");
    }

    [Fact]
    public async Task A_call_button_in_a_second_tab_moves_the_call_there_and_stops_the_first_tab()
    {
        var admin = await DeviceAsync(Factory);
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var group = await GroupAsync(admin, a.Id, b.Id);
        await using var tab1 = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        var callId = await StartAsync(tab1, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await tab1.WaitCallAsync(StateWith(a.Id, b.Id));

        // The header's call button in a second tab (the banner there has no
        // Join, but the buttons start or join): the seat moves, and the tab
        // that held it is told to stop capturing.
        await using var tab2 = await ConnectAsync(Factory, a);
        await tab2.Hub.InvokeAsync("StartGroupCall", group, true);
        var joined = await tab2.WaitCallAsync(e => Is(e, "joined"));
        joined.GetProperty("rejoined").GetBoolean().Should().BeTrue("the others keep their place for this device");
        joined.GetProperty("callId").GetGuid().Should().Be(callId);
        var moved = await tab1.WaitCallAsync(e => Is(e, "ended"));
        moved.GetProperty("reason").GetString().Should().Be("moved");
        moved.GetProperty("callId").GetGuid().Should().Be(callId);
        await tab2.SyncAsync();
        tab2.Calls.Should().NotContain(e => Is(e, "ended"), "only the tab that lost the seat stops");
        Roster((await pb.SyncAsync()).GetProperty("calls")[0]).Should().BeEquivalentTo([a.Id, b.Id]);
        pb.Calls.Should().NotContain(e => Is(e, "ended"));

        // The same through Join (a third tab), and signals follow the seat.
        await using var tab3 = await ConnectAsync(Factory, a);
        await tab3.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await tab3.WaitCallAsync(e => Is(e, "joined"));
        (await tab2.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("moved");
        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "sdp");
        await tab3.WaitSignalAsync();
        await tab2.SyncAsync();
        tab2.Signals.Should().BeEmpty();

        // A removal reaches the tab that holds the seat now.
        (await admin.Http.DeleteAsync($"/groups/{group}/members/{a.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        (await tab3.WaitCallAsync(e => Is(e, "ended"))).GetProperty("reason").GetString().Should().Be("removed");
    }

    [Fact]
    public async Task A_block_made_while_the_blockers_call_connection_was_down_is_applied_when_it_rejoins()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var group = await GroupAsync(a, b.Id, c.Id);
        var pa = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);
        var callId = await StartAsync(pa, group);
        await pb.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pc.Hub.InvokeAsync("JoinGroupCall", group, callId);
        await pa.WaitCallAsync(StateWith(a.Id, b.Id, c.Id));
        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "offer", "x");
        await pa.WaitSignalAsync();

        // The signalling connection drops (the media between the devices
        // run on), and the person blocks B meanwhile, e.g. on their phone.
        await pa.DisposeAsync();
        (await a.Http.PutAsync($"/blocks/{b.Id}", null)).IsSuccessStatusCode.Should().BeTrue();

        // Back inside the grace: the place is kept, and the cut is told now.
        await using var back = await ConnectAsync(Factory, a);
        await back.Hub.InvokeAsync("JoinGroupCall", group, callId);
        (await back.WaitCallAsync(e => Is(e, "joined"))).GetProperty("rejoined").GetBoolean().Should().BeTrue();
        var drop = await back.WaitCallAsync(e => Is(e, "drop"));
        drop.GetProperty("deviceId").GetGuid().Should().Be(b.Id);
        drop.GetProperty("callId").GetGuid().Should().Be(callId);
        back.Calls.Count(e => Is(e, "drop")).Should().Be(1, "C is not blocked");

        // Nothing flows between the pair, and the blocked side hears nothing.
        await pb.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "ice-candidate", "late");
        await pc.Hub.InvokeAsync("GroupCallSignal", group, callId, a.Id, "ice-candidate", "from-c");
        await back.WaitSignalAsync();
        await back.SyncAsync();
        back.Signals.Should().OnlyContain(s => s.GetProperty("senderId").GetGuid() == c.Id);
        await pb.SyncAsync();
        pb.Calls.Should().NotContain(e => Is(e, "drop"));
    }

    [Fact]
    public async Task Every_open_tab_hears_of_calls_also_the_older_one_after_the_newer_was_closed()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var group = await GroupAsync(b, a.Id);
        await using var pb = await ConnectAsync(Factory, b);
        await using var tab1 = await ConnectAsync(Factory, a);
        var tab2 = await ConnectAsync(Factory, a);

        // Both tabs show the group: both ring and both lose the banner.
        var first = await StartAsync(pb, group);
        await tab1.WaitCallAsync(e => Is(e, "ring"));
        await tab2.WaitCallAsync(e => Is(e, "ring"));
        await pb.Hub.InvokeAsync("LeaveGroupCall", group, first);
        await tab1.WaitCallAsync(e => Is(e, "ended"));
        await tab2.WaitCallAsync(e => Is(e, "ended"));

        // The NEWER tab is closed; the older one is still the device.
        await tab2.DisposeAsync();
        // (Whether the server has seen the close yet does not matter: the
        // older tab is addressed either way.)
        await pb.Hub.InvokeAsync("StartGroupCall", group, false);
        var second = (await pb.WaitCallAsync(e => Is(e, "joined") && e.GetProperty("callId").GetGuid() != first))
            .GetProperty("callId").GetGuid();
        (await tab1.WaitCallAsync(e => Is(e, "ring") && e.GetProperty("callId").GetGuid() == second))
            .GetProperty("groupId").GetGuid().Should().Be(group);
        await tab1.Hub.InvokeAsync("JoinGroupCall", group, second);
        await tab1.WaitCallAsync(StateWith(a.Id, b.Id));
    }

    [Fact]
    public async Task A_push_still_waiting_is_not_sent_to_somebody_who_left_the_group_meanwhile()
    {
        var push = NewPush();
        push.Gate = new TaskCompletionSource();
        await using var factory = Factory.WithWebHostBuilder(b =>
        {
            b.UseSetting("GroupCalls:PushConcurrency", "1");
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push));
        });
        var a = await DeviceAsync(factory);
        var offline = new List<Dev>();
        for (var i = 0; i < 3; i++) offline.Add(await DeviceAsync(factory));
        var group = await GroupAsync(a, [.. offline.Select(d => d.Id)]);
        await using var pa = await ConnectAsync(factory, a);
        await StartAsync(pa, group);
        var deadline = DateTime.UtcNow.AddMilliseconds(WaitMs);
        while (push.Waiting < 1 && DateTime.UtcNow < deadline) await Task.Delay(25);
        push.Waiting.Should().Be(1, "one alert is at the provider, two wait for the slot");

        // Everybody else is removed while those two wait (which of the
        // three is at the provider is not defined, so all are removed).
        foreach (var d in offline)
            (await a.Http.DeleteAsync($"/groups/{group}/members/{d.Id}")).StatusCode.Should().Be(HttpStatusCode.OK);
        push.Gate.SetResult();
        while (push.Pushed.IsEmpty && DateTime.UtcNow < deadline) await Task.Delay(25);
        await Task.Delay(500);
        push.Pushed.Should().HaveCount(1, "an alert that was not yet handed over is not sent to a former member");
    }

    [Fact]
    public async Task A_call_of_another_group_entered_in_a_second_tab_stops_the_tab_of_the_call_it_leaves()
    {
        var a = await DeviceAsync(Factory);
        var b = await DeviceAsync(Factory);
        var c = await DeviceAsync(Factory);
        var first = await GroupAsync(a, b.Id);
        var second = await GroupAsync(a, c.Id);
        var third = await GroupAsync(a, b.Id, c.Id);
        await using var tab1 = await ConnectAsync(Factory, a);
        await using var pb = await ConnectAsync(Factory, b);
        await using var pc = await ConnectAsync(Factory, c);
        var firstCall = await StartAsync(tab1, first);
        await pb.Hub.InvokeAsync("JoinGroupCall", first, firstCall);
        await tab1.WaitCallAsync(StateWith(a.Id, b.Id));
        var secondCall = await StartAsync(pc, second);

        // Join in a second tab of the same browser (same device id): one
        // call per device, so A leaves the first call, which goes on with B.
        // The first tab holds the microphone and must be told; the roster
        // alone (without A) stops nothing there.
        await using var tab2 = await ConnectAsync(Factory, a);
        await tab2.Hub.InvokeAsync("JoinGroupCall", second, secondCall);
        await tab2.WaitCallAsync(e => Is(e, "joined") && e.GetProperty("groupId").GetGuid() == second);
        var switched = await tab1.WaitCallAsync(e => Is(e, "ended"));
        switched.GetProperty("reason").GetString().Should().Be("switched");
        switched.GetProperty("groupId").GetGuid().Should().Be(first);
        switched.GetProperty("callId").GetGuid().Should().Be(firstCall);
        await pb.WaitCallAsync(StateWith(b.Id));
        await tab2.SyncAsync();
        tab2.Calls.Should().NotContain(e => Is(e, "ended"), "only the tab that lost its call stops");
        await pb.SyncAsync();
        pb.Calls.Should().NotContain(e => Is(e, "ended"), "the first call goes on for B");

        // The same when the other tab STARTS a call (first tab, third
        // group): now the second tab is the one that captures.
        await StartAsync(tab1, third);
        var back = await tab2.WaitCallAsync(e => Is(e, "ended"));
        back.GetProperty("reason").GetString().Should().Be("switched");
        back.GetProperty("callId").GetGuid().Should().Be(secondCall);
        await pc.WaitCallAsync(e => StateWith(c.Id)(e) && e.GetProperty("groupId").GetGuid() == second);

        // Switching calls inside ONE tab needs no such event: that tab
        // tore the old call down itself.
        await tab1.Hub.InvokeAsync("JoinGroupCall", first, firstCall);
        await tab1.WaitCallAsync(StateWith(a.Id, b.Id));
        await tab1.SyncAsync();
        tab1.Calls.Where(e => Is(e, "ended") && e.GetProperty("reason").GetString() == "switched")
            .Should().HaveCount(1, "only the event of the first switch, sent while tab 2 joined");
    }
}
