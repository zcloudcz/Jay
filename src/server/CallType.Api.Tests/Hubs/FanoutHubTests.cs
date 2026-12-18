// ---------------------------------------------------------------------------
// FanoutHubTests.cs - multi-device fan-out and link relay on MessengerHub
// ---------------------------------------------------------------------------
// Device lists are seeded straight into the database: signature checking is
// the clients' job, the hub only routes by the stored membership.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using FluentAssertions;
using Microsoft.AspNetCore.SignalR;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;
using Microsoft.Extensions.Logging;
using CallType.Api.Tests.TestFixtures;
using CallType.Audit.Domain;
using CallType.Audit.Infrastructure;

namespace CallType.Api.Tests.Hubs;

public class FanoutHubTests : IntegrationTestBase
{
    private static readonly string Body = Convert.ToBase64String([1, 2, 3]);

    private HubConnection Hub(string token) => new HubConnectionBuilder()
        .WithUrl($"{Factory.Server.BaseAddress}hub?access_token={token}",
            o => o.HttpMessageHandlerFactory = _ => Factory.Server.CreateHandler())
        .Build();

    private async Task LinkAsync(Guid primary, params Guid[] companions)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        db.DeviceLists.Add(new DeviceList
        {
            PrimaryDeviceId = primary, Version = 1, Payload = [1], Signature = new byte[64],
            UpdatedAt = DateTimeOffset.UtcNow,
            Members = companions.Select(c => new DeviceListMember { DeviceId = c, PrimaryDeviceId = primary }).ToList()
        });
        await db.SaveChangesAsync();
    }

    private async Task<List<Guid>> QueuedForAsync(Guid messageId)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return await db.QueuedMessages.Where(m => m.MessageId == messageId).Select(m => m.RecipientId).ToListAsync();
    }

    private static Dictionary<Guid, string> Payloads(params Guid[] ids) => ids.ToDictionary(id => id, _ => Body);

    [Fact]
    public async Task Direct_fanout_reaches_every_device_of_both_identities()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var bWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        await LinkAsync(bPhone.DeviceId, bWeb.DeviceId);
        await using var hub = Hub(aWeb.Token);
        await hub.StartAsync();

        var messageId = Guid.NewGuid();
        var targets = new[] { bPhone.DeviceId, bWeb.DeviceId, aPhone.DeviceId };
        // Sent from A's COMPANION: its own primary is a required recipient too.
        await hub.InvokeAsync("SendReliableDirectFanout", bPhone.DeviceId, messageId, targets, Payloads(targets));

        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(targets);
    }

    [Fact]
    public async Task Missing_or_extra_device_is_stale_and_names_the_required_set()
    {
        var a = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var bWeb = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        await LinkAsync(bPhone.DeviceId, bWeb.DeviceId);
        await using var hub = Hub(a.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();

        var missing = new[] { bPhone.DeviceId };
        var tooFew = await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", bPhone.DeviceId, messageId, missing, Payloads(missing)))
            .Should().ThrowAsync<HubException>();
        tooFew.Which.Message.Should().Contain("device_list_stale:")
            .And.Contain(bPhone.DeviceId.ToString()).And.Contain(bWeb.DeviceId.ToString());

        var extra = new[] { bPhone.DeviceId, bWeb.DeviceId, stranger.DeviceId };
        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", bPhone.DeviceId, messageId, extra, Payloads(extra)))
            .Should().ThrowAsync<HubException>().WithMessage("*device_list_stale:*");

        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task A_large_send_may_be_split_but_never_leaves_the_declared_set()
    {
        var a = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var bWeb = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        await LinkAsync(bPhone.DeviceId, bWeb.DeviceId);
        await using var hub = Hub(a.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var all = new[] { bPhone.DeviceId, bWeb.DeviceId };

        await hub.InvokeAsync("SendReliableDirectFanout", bPhone.DeviceId, messageId, all, Payloads(bPhone.DeviceId));
        await hub.InvokeAsync("SendReliableDirectFanout", bPhone.DeviceId, messageId, all, Payloads(bWeb.DeviceId));
        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(all);

        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", bPhone.DeviceId, Guid.NewGuid(), all, Payloads(stranger.DeviceId)))
            .Should().ThrowAsync<HubException>();
    }

    [Fact]
    public async Task Recipient_must_be_a_primary()
    {
        var a = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var bWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(bPhone.DeviceId, bWeb.DeviceId);
        await using var hub = Hub(a.Token);
        await hub.StartAsync();
        var all = new[] { bPhone.DeviceId, bWeb.DeviceId };
        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", bWeb.DeviceId, Guid.NewGuid(), all, Payloads(all)))
            .Should().ThrowAsync<HubException>().WithMessage("*recipient_is_not_primary*");
    }

    [Fact]
    public async Task Group_fanout_covers_companions_of_members_and_sender()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var bWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        await LinkAsync(bPhone.DeviceId, bWeb.DeviceId);
        var groupId = Guid.NewGuid();
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.Groups.Add(new Group { GroupId = groupId, CreatedBy = aPhone.DeviceId, CreatedAt = DateTimeOffset.UtcNow });
            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = aPhone.DeviceId, Role = "admin", JoinedAt = DateTimeOffset.UtcNow });
            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = bPhone.DeviceId, Role = "member", JoinedAt = DateTimeOffset.UtcNow });
            await db.SaveChangesAsync();
        }
        await using var hub = Hub(aWeb.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var targets = new[] { aPhone.DeviceId, bPhone.DeviceId, bWeb.DeviceId };

        // A's companion is not a GroupMember row; it sends on behalf of its identity.
        await hub.InvokeAsync("SendReliableGroupFanout", groupId, messageId, targets, Payloads(targets));

        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(targets);
    }

    // -----------------------------------------------------------------------
    // Spec 2026-12-15-send-reliability B1: the sender is the only member
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Only_member_of_a_channel_with_one_device_sends_an_empty_fanout()
    {
        var owner = await RegisterAndAuthenticateAsync();
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        // A fresh space: the owner alone in its channels. A bot added by the
        // owner joins the space only, never a channel (A6).
        var space = await SpaceAsync(owner.DeviceId);
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.SpaceMembers.Add(new SpaceMember
            {
                SpaceId = space.Space, DeviceId = bot.Id, JoinedAt = DateTimeOffset.UtcNow, Role = SpaceMember.RoleMember,
            });
            await db.SaveChangesAsync();
        }
        await using var hub = Hub(owner.Token);
        await hub.StartAsync();
        var none = Array.Empty<Guid>();

        foreach (var channel in new[] { space.Open, space.Private })
        foreach (var method in new[] { "SendReliableGroupFanout", "SendReliableGroupFanoutSilent" })
        {
            var messageId = Guid.NewGuid();
            await hub.InvokeAsync(method, channel, messageId, none, Payloads());
            (await QueuedForAsync(messageId)).Should().BeEmpty();
        }
    }

    [Fact]
    public async Task Ping_answers_and_stores_or_delivers_nothing()
    {
        // Spec C4: the app's liveness probe. A queued message must stay
        // queued and must not be replayed by it.
        var a = await RegisterAndAuthenticateAsync();
        var b = await RegisterAndAuthenticateAsync();
        await using var sender = Hub(a.Token);
        await sender.StartAsync();
        var messageId = Guid.NewGuid();
        await sender.InvokeAsync("SendReliableMessage", b.DeviceId, messageId, Body);

        await using var hub = Hub(b.Token);
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var received = 0;
        hub.On<object>("ReceiveMessage", _ =>
        {
            Interlocked.Increment(ref received);
            first.TrySetResult();
        });
        await hub.StartAsync();
        // The connect itself delivers the pending message once.
        await first.Task.WaitAsync(TimeSpan.FromSeconds(10));

        await hub.InvokeAsync("Ping");
        await hub.InvokeAsync("Ping");
        // Hub invocations of one connection run in order, so anything Ping
        // had triggered would have been sent before this call returned.
        received.Should().Be(1);
        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(new[] { b.DeviceId });
    }

    [Fact]
    public async Task Only_member_with_a_companion_must_still_declare_it()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        var space = await SpaceAsync(phone.DeviceId);
        await using var hub = Hub(phone.Token);
        await hub.StartAsync();

        // The phone does not know its companion yet: the empty send is the
        // question, device_list_stale the answer.
        var messageId = Guid.NewGuid();
        (await hub.Invoking(h => h.InvokeAsync("SendReliableGroupFanout", space.Open, messageId,
                Array.Empty<Guid>(), Payloads()))
            .Should().ThrowAsync<HubException>()).Which.Message.Should().Contain("device_list_stale:" + web.DeviceId);
        (await QueuedForAsync(messageId)).Should().BeEmpty();

        var targets = new[] { web.DeviceId };
        await hub.InvokeAsync("SendReliableGroupFanout", space.Open, messageId, targets, Payloads(targets));
        (await QueuedForAsync(messageId)).Should().Equal(web.DeviceId);

        // The companion writes too: its only target is the phone.
        await using var webHub = Hub(web.Token);
        await webHub.StartAsync();
        var fromWeb = Guid.NewGuid();
        var toPhone = new[] { phone.DeviceId };
        await webHub.InvokeAsync("SendReliableGroupFanout", space.Open, fromWeb, toPhone, Payloads(toPhone));
        (await QueuedForAsync(fromWeb)).Should().Equal(phone.DeviceId);
    }

    [Fact]
    public async Task Empty_fanout_is_accepted_only_when_nobody_is_required()
    {
        var owner = await RegisterAndAuthenticateAsync();
        var member = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        var space = await SpaceAsync(owner.DeviceId, member.DeviceId);
        await using var hub = Hub(owner.Token);
        await hub.StartAsync();

        // Complete declaration, but no payload at all: still an error.
        var messageId = Guid.NewGuid();
        (await hub.Invoking(h => h.InvokeAsync("SendReliableGroupFanout", space.Open, messageId,
                new[] { member.DeviceId }, Payloads()))
            .Should().ThrowAsync<HubException>()).Which.Message.Should().Contain("Fan-out payloads must target declared recipients");
        (await QueuedForAsync(messageId)).Should().BeEmpty();

        // Somebody who is not in the channel gets the membership error, not an ack.
        await using var strangerHub = Hub(stranger.Token);
        await strangerHub.StartAsync();
        (await strangerHub.Invoking(h => h.InvokeAsync("SendReliableGroupFanout", space.Open, Guid.NewGuid(),
                Array.Empty<Guid>(), Payloads()))
            .Should().ThrowAsync<HubException>()).Which.Message.Should().Contain("Sender and recipients must be group members");
    }

    // Organization with RequireBusinessConversations and the given PRIMARY devices
    // enrolled (companions are never enrolled, which is the point of the tests).
    private async Task EnrollAsync(params Guid[] devices)
    {
        using var scope = Factory.Services.CreateScope();
        var auditDb = scope.ServiceProvider.GetRequiredService<AuditDbContext>();
        var org = Organization.Create(Guid.NewGuid(), "Acme", Guid.NewGuid(), DateTimeOffset.UtcNow);
        org.SetRequireBusinessConversations(true);
        auditDb.Organizations.Add(org);
        foreach (var device in devices)
            auditDb.OrgEnrollments.Add(OrgEnrollment.Enroll(
                new OrgInvite(Guid.NewGuid(), org.OrganizationId, Guid.NewGuid().ToString(), Guid.NewGuid(), DateTimeOffset.UtcNow, DateTimeOffset.UtcNow.AddDays(1)),
                device, Guid.Empty, DateTimeOffset.UtcNow));
        await auditDb.SaveChangesAsync();
    }

    [Fact]
    public async Task Companion_of_an_enrolled_employee_cannot_fan_out_around_the_business_policy()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        await EnrollAsync(aPhone.DeviceId, bPhone.DeviceId);
        await using var hub = Hub(aWeb.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var targets = new[] { bPhone.DeviceId, aPhone.DeviceId };

        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", bPhone.DeviceId, messageId, targets, Payloads(targets)))
            .Should().ThrowAsync<HubException>().WithMessage("*business_conversation_required*");

        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task Companion_of_an_enrolled_employee_cannot_use_the_legacy_send_around_the_policy()
    {
        // The bypass being closed: OrgEnrollments holds primaries only, so
        // the old methods saw a companion as an unenrolled outsider.
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        await EnrollAsync(aPhone.DeviceId, bPhone.DeviceId);
        await using var hub = Hub(aWeb.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();

        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableMessage", bPhone.DeviceId, messageId, Body))
            .Should().ThrowAsync<HubException>().WithMessage("*business_conversation_required*");

        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task Group_fanout_is_refused_in_a_business_group()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var groupId = Guid.NewGuid();
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.Groups.Add(new Group { GroupId = groupId, CreatedBy = aPhone.DeviceId, CreatedAt = DateTimeOffset.UtcNow, OrganizationId = Guid.NewGuid() });
            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = aPhone.DeviceId, Role = "admin", JoinedAt = DateTimeOffset.UtcNow });
            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = bPhone.DeviceId, Role = "member", JoinedAt = DateTimeOffset.UtcNow });
            await db.SaveChangesAsync();
        }
        await using var hub = Hub(aPhone.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var targets = new[] { bPhone.DeviceId };

        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableGroupFanout", groupId, messageId, targets, Payloads(targets)))
            .Should().ThrowAsync<HubException>().WithMessage("*fanout_unsupported_in_business_group*");

        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task Companion_whose_primary_is_not_a_group_member_is_rejected()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        var groupId = Guid.NewGuid();
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            db.Groups.Add(new Group { GroupId = groupId, CreatedBy = bPhone.DeviceId, CreatedAt = DateTimeOffset.UtcNow });
            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = bPhone.DeviceId, Role = "admin", JoinedAt = DateTimeOffset.UtcNow });
            await db.SaveChangesAsync();
        }
        await using var hub = Hub(aWeb.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var targets = new[] { bPhone.DeviceId };

        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableGroupFanout", groupId, messageId, targets, Payloads(targets)))
            .Should().ThrowAsync<HubException>().WithMessage("*group members*");

        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task One_invalid_payload_queues_nothing_for_the_other_devices()
    {
        var a = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var bWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(bPhone.DeviceId, bWeb.DeviceId);
        await using var hub = Hub(a.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var all = new[] { bPhone.DeviceId, bWeb.DeviceId };
        var payloads = new Dictionary<Guid, string> { [bPhone.DeviceId] = Body, [bWeb.DeviceId] = "not base64!!" };

        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", bPhone.DeviceId, messageId, all, payloads))
            .Should().ThrowAsync<HubException>();

        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task Link_offer_and_consent_are_relayed_and_an_offline_target_is_reported()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        await using var phoneHub = Hub(phone.Token);
        await using var webHub = Hub(web.Token);
        var offer = new TaskCompletionSource<JsonElement>();
        var consent = new TaskCompletionSource<JsonElement>();
        webHub.On<JsonElement>("LinkOffer", offer.SetResult);
        phoneHub.On<JsonElement>("LinkConsent", consent.SetResult);
        await phoneHub.StartAsync();

        await FluentActions.Awaiting(() => phoneHub.InvokeAsync("LinkOffer", web.DeviceId))
            .Should().ThrowAsync<HubException>().WithMessage("*link_target_offline*");

        await webHub.StartAsync();
        // SignalR runs OnConnectedAsync (which puts the device into the online
        // map) before it dispatches the connection's first invocation, so a
        // completed round trip on the web connection proves it is online.
        // Without it, the offer below could overtake the registration.
        await webHub.InvokeAsync("RequestPendingMessages");
        await phoneHub.InvokeAsync("LinkOffer", web.DeviceId);
        var offered = await offer.Task.WaitAsync(TimeSpan.FromSeconds(5));
        offered.GetProperty("primaryDeviceId").GetGuid().Should().Be(phone.DeviceId);
        // Looked up by the server, so the new device can show whose phone asks.
        offered.GetProperty("userHandle").GetString().Should().Be(phone.UserHandle);

        await webHub.InvokeAsync("LinkConsent", phone.DeviceId, "c2ln");
        var received = await consent.Task.WaitAsync(TimeSpan.FromSeconds(5));
        received.GetProperty("deviceId").GetGuid().Should().Be(web.DeviceId);
        received.GetProperty("consentSig").GetString().Should().Be("c2ln");
        Factory.Services.GetRequiredService<Microsoft.Extensions.Caching.Memory.IMemoryCache>()
            .TryGetValue(CallType.Api.Endpoints.DeviceListEndpoints.ConsentKey(web.DeviceId, phone.DeviceId), out _)
            .Should().BeTrue();
    }

    // Records push targets instead of calling FCM: the smallest seam to
    // observe who the hub tries to wake (SendPushAsync is virtual for this).
    private sealed class RecordingPush(IServiceScopeFactory sf,
        IEnumerable<IPushSender> senders, ILogger<PushNotificationService> l) : PushNotificationService(sf, senders, l)
    {
        public readonly System.Collections.Concurrent.ConcurrentBag<Guid> Pushed = new();
        public override Task SendPushAsync(Guid recipientDeviceId, PushNotification notification) { Pushed.Add(recipientDeviceId); return Task.CompletedTask; }
    }

    [Fact]
    public async Task Fanout_event_carries_senderPrimaryId_live_and_replayed()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        var loner = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);

        // Live: bPhone is connected when the companion aWeb sends.
        await using var bHub = Hub(bPhone.Token);
        var live = new TaskCompletionSource<JsonElement>();
        bHub.On<JsonElement>("ReceiveMessage", e => live.TrySetResult(e));
        await bHub.StartAsync();
        await using var aHub = Hub(aWeb.Token);
        await aHub.StartAsync();
        var m1 = Guid.NewGuid();
        var toB = new[] { bPhone.DeviceId, aPhone.DeviceId };
        await aHub.InvokeAsync("SendReliableDirectFanout", bPhone.DeviceId, m1, toB, Payloads(toB));
        var ev = await live.Task.WaitAsync(TimeSpan.FromSeconds(5));
        ev.GetProperty("senderId").GetGuid().Should().Be(aWeb.DeviceId);
        ev.GetProperty("senderPrimaryId").GetGuid().Should().Be(aPhone.DeviceId);

        // Replayed: a standalone sender writes while the recipient is offline.
        await using var lonerHub = Hub(loner.Token);
        await lonerHub.StartAsync();
        var m2 = Guid.NewGuid();
        var toLoner = new[] { bPhone.DeviceId };
        await bHub.StopAsync();
        await lonerHub.InvokeAsync("SendReliableDirectFanout", bPhone.DeviceId, m2, toLoner, Payloads(toLoner));
        var replay = new TaskCompletionSource<JsonElement>();
        await using var bHub2 = Hub(bPhone.Token);
        bHub2.On<JsonElement>("ReceiveMessage", e =>
        {
            if (e.GetProperty("messageId").GetGuid() == m2) replay.TrySetResult(e);
        });
        await bHub2.StartAsync();
        var replayed = await replay.Task.WaitAsync(TimeSpan.FromSeconds(5));
        replayed.GetProperty("senderPrimaryId").GetGuid().Should().Be(loner.DeviceId);
    }

    [Fact]
    public async Task Fanout_pushes_other_identities_but_not_the_senders_own_devices()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var bPhone = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        var push = new RecordingPush(
            Factory.Services.GetRequiredService<IServiceScopeFactory>(),
            Factory.Services.GetServices<IPushSender>(),
            Factory.Services.GetRequiredService<ILogger<PushNotificationService>>());
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push)));
        await using var hub = new HubConnectionBuilder()
            .WithUrl($"{factory.Server.BaseAddress}hub?access_token={aWeb.Token}",
                o => o.HttpMessageHandlerFactory = _ => factory.Server.CreateHandler())
            .Build();
        await hub.StartAsync();

        // Everyone except the sender is offline, so every copy would be pushed.
        var targets = new[] { bPhone.DeviceId, aPhone.DeviceId };
        await hub.InvokeAsync("SendReliableDirectFanout", bPhone.DeviceId, Guid.NewGuid(), targets, Payloads(targets));

        push.Pushed.Should().BeEquivalentTo(new[] { bPhone.DeviceId });
    }

    // Spec 2026-11-08-contact-sync: contact sync and history transfer are
    // direct fan-outs addressed to the sender's OWN primary. No new hub
    // method; these tests prove the existing one carries them.

    [Fact]
    public async Task Self_addressed_fanout_from_the_primary_reaches_every_companion()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var aWeb2 = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId, aWeb2.DeviceId);
        await using var hub = Hub(aPhone.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var targets = new[] { aWeb.DeviceId, aWeb2.DeviceId };

        await hub.InvokeAsync("SendReliableDirectFanout", aPhone.DeviceId, messageId, targets, Payloads(targets));

        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(targets);
        // The sending device is never a recipient of its own copy.
        var withSelf = new[] { aPhone.DeviceId, aWeb.DeviceId, aWeb2.DeviceId };
        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", aPhone.DeviceId, Guid.NewGuid(), withSelf, Payloads(withSelf)))
            .Should().ThrowAsync<HubException>().WithMessage("*device_list_stale:*");
    }

    [Fact]
    public async Task Self_addressed_fanout_from_a_companion_reaches_the_primary_and_the_other_companions()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var aWeb2 = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId, aWeb2.DeviceId);
        await using var hub = Hub(aWeb.Token);
        await hub.StartAsync();
        var messageId = Guid.NewGuid();
        var targets = new[] { aPhone.DeviceId, aWeb2.DeviceId };

        await hub.InvokeAsync("SendReliableDirectFanout", aPhone.DeviceId, messageId, targets, Payloads(targets));

        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(targets);
        // Leaving out the other companion is stale, like for any recipient.
        var missing = new[] { aPhone.DeviceId };
        await FluentActions.Awaiting(() => hub.InvokeAsync(
            "SendReliableDirectFanout", aPhone.DeviceId, Guid.NewGuid(), missing, Payloads(missing)))
            .Should().ThrowAsync<HubException>().WithMessage("*device_list_stale:*");
    }

    [Fact]
    public async Task Self_addressed_fanout_sends_no_push_to_own_devices()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        var aWeb2 = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId, aWeb2.DeviceId);
        var push = new RecordingPush(
            Factory.Services.GetRequiredService<IServiceScopeFactory>(),
            Factory.Services.GetServices<IPushSender>(),
            Factory.Services.GetRequiredService<ILogger<PushNotificationService>>());
        await using var factory = Factory.WithWebHostBuilder(b =>
            b.ConfigureServices(sv => sv.AddSingleton<PushNotificationService>(push)));
        await using var hub = new HubConnectionBuilder()
            .WithUrl($"{factory.Server.BaseAddress}hub?access_token={aWeb.Token}",
                o => o.HttpMessageHandlerFactory = _ => factory.Server.CreateHandler())
            .Build();
        await hub.StartAsync();
        var messageId = Guid.NewGuid();

        // Both own devices are offline, so a copy for anyone else would be pushed.
        var targets = new[] { aPhone.DeviceId, aWeb2.DeviceId };
        await hub.InvokeAsync("SendReliableDirectFanout", aPhone.DeviceId, messageId, targets, Payloads(targets));

        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(targets);
        push.Pushed.Should().BeEmpty();
    }

    [Fact]
    public async Task Self_addressed_fanout_is_allowed_for_an_enrolled_employee()
    {
        var aPhone = await RegisterAndAuthenticateAsync();
        var aWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(aPhone.DeviceId, aWeb.DeviceId);
        await EnrollAsync(aPhone.DeviceId);

        // From the primary and from the companion: talking to oneself is never
        // a conversation with an outsider, so the business policy allows it.
        await using var phoneHub = Hub(aPhone.Token);
        await phoneHub.StartAsync();
        var fromPhone = Guid.NewGuid();
        await phoneHub.InvokeAsync("SendReliableDirectFanout", aPhone.DeviceId, fromPhone,
            new[] { aWeb.DeviceId }, Payloads(aWeb.DeviceId));
        (await QueuedForAsync(fromPhone)).Should().BeEquivalentTo(new[] { aWeb.DeviceId });

        await using var webHub = Hub(aWeb.Token);
        await webHub.StartAsync();
        var fromWeb = Guid.NewGuid();
        await webHub.InvokeAsync("SendReliableDirectFanout", aPhone.DeviceId, fromWeb,
            new[] { aPhone.DeviceId }, Payloads(aPhone.DeviceId));
        (await QueuedForAsync(fromWeb)).Should().BeEquivalentTo(new[] { aPhone.DeviceId });
    }

    // -----------------------------------------------------------------------
    // Bot inbound policy (spec 2026-11-09-bot-access A2)
    // -----------------------------------------------------------------------

    /// <summary>A bot device with an authenticated client (the caller disposes it).</summary>
    private async Task<(Guid Id, HttpClient Http)> RegisterBotAsync()
    {
        var reg = await Client.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([1, 2, 3]),
            signedPreKey = Convert.ToBase64String([4, 5, 6]),
            isBot = true
        });
        var body = await reg.Content.ReadFromJsonAsync<JsonElement>();
        var id = Guid.Parse(body.GetProperty("deviceId").GetString()!);
        var token = (await (await Client.PostAsJsonAsync("/auth/token",
                new { deviceId = id, deviceSecret = body.GetProperty("deviceSecret").GetString() }))
            .Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;
        var http = Factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return (id, http);
    }

    /// <summary>A bot device with its policy set through the real endpoint.</summary>
    private async Task<Guid> BotAsync(string mode, params string[] owners)
    {
        var (id, http) = await RegisterBotAsync();
        using (http)
            (await http.PutAsJsonAsync($"/devices/{id}/bot-policy", new { mode, owners }))
                .StatusCode.Should().Be(HttpStatusCode.OK);
        return id;
    }

    private async Task<Guid> GroupAsync(params Guid[] members)
    {
        var groupId = Guid.NewGuid();
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        db.Groups.Add(new Group { GroupId = groupId, CreatedBy = members[0], CreatedAt = DateTimeOffset.UtcNow });
        foreach (var m in members)
            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = m, Role = m == members[0] ? "admin" : "member", JoinedAt = DateTimeOffset.UtcNow });
        await db.SaveChangesAsync();
        return groupId;
    }

    private async Task<int> QueuedCountForAsync(Guid recipient)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return await db.QueuedMessages.CountAsync(m => m.RecipientId == recipient);
    }

    [Fact]
    public async Task Owners_bot_gets_1to1_from_an_owner_and_a_companion_of_the_owner_but_not_from_a_stranger()
    {
        var ownerPhone = await RegisterAndAuthenticateAsync();
        var ownerWeb = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        await LinkAsync(ownerPhone.DeviceId, ownerWeb.DeviceId);
        var bot = await BotAsync("owners", ownerPhone.UserHandle);

        await using var phoneHub = Hub(ownerPhone.Token);
        await phoneHub.StartAsync();
        var fromOwner = Guid.NewGuid();
        await phoneHub.InvokeAsync("SendReliableDirectFanout", bot, fromOwner,
            new[] { bot, ownerWeb.DeviceId }, Payloads(bot, ownerWeb.DeviceId));
        (await QueuedForAsync(fromOwner)).Should().BeEquivalentTo(new[] { bot, ownerWeb.DeviceId });

        // The owner's companion speaks for the same identity.
        await using var webHub = Hub(ownerWeb.Token);
        await webHub.StartAsync();
        var fromCompanion = Guid.NewGuid();
        await webHub.InvokeAsync("SendReliableDirectFanout", bot, fromCompanion,
            new[] { bot, ownerPhone.DeviceId }, Payloads(bot, ownerPhone.DeviceId));
        (await QueuedForAsync(fromCompanion)).Should().Contain(bot);

        // A stranger: same ack as success (no exception), nothing stored, on
        // both the fan-out and the legacy single-device path.
        await using var strangerHub = Hub(stranger.Token);
        await strangerHub.StartAsync();
        var fromStranger = Guid.NewGuid();
        await strangerHub.InvokeAsync("SendReliableDirectFanout", bot, fromStranger, new[] { bot }, Payloads(bot));
        var legacy = Guid.NewGuid();
        await strangerHub.InvokeAsync("SendReliableMessage", bot, legacy, Body);
        (await QueuedForAsync(fromStranger)).Should().BeEmpty();
        (await QueuedForAsync(legacy)).Should().BeEmpty();
    }

    [Fact]
    public async Task Owners_bot_gets_group_messages_only_while_an_owner_is_a_member()
    {
        var owner = await RegisterAndAuthenticateAsync();
        var member = await RegisterAndAuthenticateAsync();
        var other = await RegisterAndAuthenticateAsync();
        var bot = await BotAsync("owners", owner.UserHandle);
        var withOwner = await GroupAsync(member.DeviceId, owner.DeviceId, bot);
        var withoutOwner = await GroupAsync(member.DeviceId, other.DeviceId, bot);
        await using var hub = Hub(member.Token);
        await hub.StartAsync();

        // A non-owner member writing into a group WITH an owner reaches the bot.
        var m1 = Guid.NewGuid();
        var t1 = new[] { owner.DeviceId, bot };
        await hub.InvokeAsync("SendReliableGroupFanout", withOwner, m1, t1, Payloads(t1));
        (await QueuedForAsync(m1)).Should().BeEquivalentTo(t1);

        // Without an owner: the other members still get theirs, the bot not.
        var m2 = Guid.NewGuid();
        var t2 = new[] { other.DeviceId, bot };
        await hub.InvokeAsync("SendReliableGroupFanout", withoutOwner, m2, t2, Payloads(t2));
        (await QueuedForAsync(m2)).Should().BeEquivalentTo(new[] { other.DeviceId });

        // Legacy group path, same rule.
        var m3 = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupMessage", withoutOwner, m3, Payloads(t2));
        (await QueuedForAsync(m3)).Should().BeEquivalentTo(new[] { other.DeviceId });

        // Membership is read at send time: the owner leaves, the bot is cut off.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.GroupMembers.Where(m => m.GroupId == withOwner && m.DeviceId == owner.DeviceId).ExecuteDeleteAsync();
        }
        var m4 = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", withOwner, m4, new[] { bot }, Payloads(bot));
        (await QueuedForAsync(m4)).Should().BeEmpty();
    }

    [Fact]
    public async Task Open_bot_and_bot_without_policy_are_reachable_by_anyone()
    {
        var stranger = await RegisterAndAuthenticateAsync();
        var open = await BotAsync("open");
        await using var hub = Hub(stranger.Token);
        await hub.StartAsync();

        var messageId = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableDirectFanout", open, messageId, new[] { open }, Payloads(open));
        (await QueuedForAsync(messageId)).Should().BeEquivalentTo(new[] { open });
        // A human recipient is never filtered, whatever is stored on its row.
        var human = await RegisterAndAuthenticateAsync();
        var legacy = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableMessage", human.DeviceId, legacy, Body);
        (await QueuedCountForAsync(human.DeviceId)).Should().Be(1);
    }
    // -----------------------------------------------------------------------
    // Bot inbound policy, spaces extension (arch-delegation.md section 6)
    // -----------------------------------------------------------------------

    /// <summary>
    /// A space whose members are <paramref name="members"/> (identities),
    /// with one open and one private channel that all of them are in.
    /// Seeded in the database: the space endpoints are S04's tests, here only
    /// the hub's routing by the stored rows matters.
    /// </summary>
    private async Task<(Guid Space, Guid Open, Guid Private)> SpaceAsync(params Guid[] members)
    {
        var spaceId = Guid.NewGuid();
        var open = Guid.NewGuid();
        var priv = Guid.NewGuid();
        var now = DateTimeOffset.UtcNow;
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        db.Spaces.Add(new Space { SpaceId = spaceId, CreatedBy = members[0], CreatedAt = now, DefaultChannelId = open });
        foreach (var m in members)
            db.SpaceMembers.Add(new SpaceMember
            {
                SpaceId = spaceId, DeviceId = m, JoinedAt = now,
                Role = m == members[0] ? SpaceMember.RoleOwner : SpaceMember.RoleMember,
            });
        foreach (var (groupId, visibility) in new[] { (open, Group.VisibilityOpen), (priv, Group.VisibilityPrivate) })
        {
            db.Groups.Add(new Group
            {
                GroupId = groupId, CreatedBy = members[0], CreatedAt = now, SpaceId = spaceId, Visibility = visibility,
            });
            foreach (var m in members)
                db.GroupMembers.Add(new GroupMember
                {
                    GroupId = groupId, DeviceId = m, Role = m == members[0] ? "admin" : "member", JoinedAt = now,
                });
        }
        await db.SaveChangesAsync();
        return (spaceId, open, priv);
    }

    private static async Task SetPolicyAsync((Guid Id, HttpClient Http) bot, object body) =>
        (await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy", body))
            .StatusCode.Should().Be(HttpStatusCode.OK);

    [Fact]
    public async Task Space_grant_admits_open_channels_only_and_a_private_channel_needs_its_own_id()
    {
        var owner = await RegisterAndAuthenticateAsync();
        var member = await RegisterAndAuthenticateAsync();
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        // The owner is NOT in the space: only the space grant can admit.
        var space = await SpaceAsync(member.DeviceId, bot.Id);
        var outside = await GroupAsync(member.DeviceId, bot.Id);
        await SetPolicyAsync(bot, new { mode = "owners", owners = new[] { owner.UserHandle }, spaceIds = new[] { space.Space } });
        await using var hub = Hub(member.Token);
        await hub.StartAsync();

        var inOpen = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", space.Open, inOpen, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(inOpen)).Should().Equal(bot.Id);
        // The legacy group path applies the same rule.
        var legacyOpen = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupMessage", space.Open, legacyOpen, Payloads(bot.Id));
        (await QueuedForAsync(legacyOpen)).Should().Equal(bot.Id);

        // A private channel of the allowed space is dropped silently (same ack).
        var inPrivate = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", space.Private, inPrivate, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(inPrivate)).Should().BeEmpty();
        // So is a group outside the space.
        var inOutside = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", outside, inOutside, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(inOutside)).Should().BeEmpty();
        // A space grant never admits 1:1 (that is directSpaceIds).
        var direct = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableDirectFanout", bot.Id, direct, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(direct)).Should().BeEmpty();

        // The private channel's own id (and the outside group's) admits it.
        await SetPolicyAsync(bot, new
        {
            mode = "owners", owners = new[] { owner.UserHandle }, spaceIds = new[] { space.Space },
            groupIds = new[] { space.Private, outside },
        });
        var privateById = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", space.Private, privateById, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(privateById)).Should().Equal(bot.Id);
        var outsideById = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupMessage", outside, outsideById, Payloads(bot.Id));
        (await QueuedForAsync(outsideById)).Should().Equal(bot.Id);

        // A channel turned private stops being admitted by the space grant.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Groups.Where(g => g.GroupId == space.Open)
                .ExecuteUpdateAsync(u => u.SetProperty(g => g.Visibility, Group.VisibilityPrivate));
        }
        var nowPrivate = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableGroupFanout", space.Open, nowPrivate, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(nowPrivate)).Should().BeEmpty();
    }

    [Fact]
    public async Task Direct_space_grant_admits_1to1_from_current_space_members_only()
    {
        var member = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        var space = await SpaceAsync(member.DeviceId, bot.Id);
        await SetPolicyAsync(bot, new { mode = "owners", directSpaceIds = new[] { space.Space } });
        await using var memberHub = Hub(member.Token);
        await memberHub.StartAsync();
        await using var strangerHub = Hub(stranger.Token);
        await strangerHub.StartAsync();

        var fromMember = Guid.NewGuid();
        await memberHub.InvokeAsync("SendReliableDirectFanout", bot.Id, fromMember, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(fromMember)).Should().Equal(bot.Id);
        var legacy = Guid.NewGuid();
        await memberHub.InvokeAsync("SendReliableMessage", bot.Id, legacy, Body);
        (await QueuedForAsync(legacy)).Should().Equal(bot.Id);

        var fromStranger = Guid.NewGuid();
        await strangerHub.InvokeAsync("SendReliableDirectFanout", bot.Id, fromStranger, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(fromStranger)).Should().BeEmpty();
        // A direct grant admits no group message: the channels need spaceIds.
        var inOpen = Guid.NewGuid();
        await memberHub.InvokeAsync("SendReliableGroupFanout", space.Open, inOpen, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(inOpen)).Should().BeEmpty();

        // Membership is read at send time: removed from the space, cut off.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.SpaceMembers.Where(m => m.SpaceId == space.Space && m.DeviceId == member.DeviceId).ExecuteDeleteAsync();
        }
        var afterRemoval = Guid.NewGuid();
        await memberHub.InvokeAsync("SendReliableDirectFanout", bot.Id, afterRemoval, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(afterRemoval)).Should().BeEmpty();
    }

    [Fact]
    public async Task Direct_space_grant_of_a_deleted_space_admits_nobody()
    {
        var member = await RegisterAndAuthenticateAsync();
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        var space = await SpaceAsync(member.DeviceId, bot.Id);
        await SetPolicyAsync(bot, new { mode = "owners", directSpaceIds = new[] { space.Space } });
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Spaces.Where(s => s.SpaceId == space.Space)
                .ExecuteUpdateAsync(u => u.SetProperty(s => s.DeletedAt, DateTimeOffset.UtcNow));
        }
        await using var hub = Hub(member.Token);
        await hub.StartAsync();

        var messageId = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableDirectFanout", bot.Id, messageId, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(messageId)).Should().BeEmpty();
    }

    [Fact]
    public async Task Owner_ids_admit_the_identity_and_its_companions_but_not_a_stranger()
    {
        var ownerPhone = await RegisterAndAuthenticateAsync();
        var ownerWeb = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        await LinkAsync(ownerPhone.DeviceId, ownerWeb.DeviceId);
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        // Given by the COMPANION id: stored as the identity (primary).
        await SetPolicyAsync(bot, new { mode = "owners", ownerIds = new[] { ownerWeb.DeviceId } });

        await using var phoneHub = Hub(ownerPhone.Token);
        await phoneHub.StartAsync();
        var fromOwner = Guid.NewGuid();
        await phoneHub.InvokeAsync("SendReliableDirectFanout", bot.Id, fromOwner,
            new[] { bot.Id, ownerWeb.DeviceId }, Payloads(bot.Id, ownerWeb.DeviceId));
        (await QueuedForAsync(fromOwner)).Should().Contain(bot.Id);

        await using var strangerHub = Hub(stranger.Token);
        await strangerHub.StartAsync();
        var fromStranger = Guid.NewGuid();
        await strangerHub.InvokeAsync("SendReliableDirectFanout", bot.Id, fromStranger, new[] { bot.Id }, Payloads(bot.Id));
        (await QueuedForAsync(fromStranger)).Should().BeEmpty();
    }

    // ----- own-device relay (spaces 5.4: space keys to own devices) -----

    private const string OwnSend = "SendReliableOwnDeviceMessageSilent";

    /// <summary>The primary uploads a list without the given companions (version 2 after LinkAsync).</summary>
    private async Task RevokeAllAsync((Guid DeviceId, string Token, string UserHandle) primary)
    {
        var http = Factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", primary.Token);
        var put = await http.PutAsJsonAsync($"/devices/{primary.DeviceId}/device-list", new
        {
            payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(
                new { primaryDeviceId = primary.DeviceId, version = 2, devices = Array.Empty<object>() })),
            signature = Convert.ToBase64String(new byte[64])
        });
        put.StatusCode.Should().Be(HttpStatusCode.NoContent);
    }

    private static List<Guid> Received(HubConnection hub)
    {
        var received = new List<Guid>();
        hub.On<JsonElement>("ReceiveMessage", e =>
        {
            lock (received) received.Add(e.GetProperty("messageId").GetGuid());
        });
        return received;
    }

    [Fact]
    public async Task Own_device_send_reaches_a_current_companion_live_and_queued_in_both_directions()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        await using var phoneHub = Hub(phone.Token);
        await phoneHub.StartAsync();

        // Queued: the web is away.
        var queued = Guid.NewGuid();
        await phoneHub.InvokeAsync(OwnSend, web.DeviceId, queued, Body);
        (await QueuedForAsync(queued)).Should().Equal(web.DeviceId);

        // Live: the web is connected; it first gets the queued one.
        await using var webHub = Hub(web.Token);
        var live = new TaskCompletionSource<JsonElement>();
        var liveId = Guid.NewGuid();
        webHub.On<JsonElement>("ReceiveMessage", e =>
        {
            if (e.GetProperty("messageId").GetGuid() == liveId) live.TrySetResult(e);
        });
        await webHub.StartAsync();
        await phoneHub.InvokeAsync(OwnSend, web.DeviceId, liveId, Body);
        var ev = await live.Task.WaitAsync(TimeSpan.FromSeconds(5));
        ev.GetProperty("senderId").GetGuid().Should().Be(phone.DeviceId);
        ev.GetProperty("senderPrimaryId").GetGuid().Should().Be(phone.DeviceId);

        // A companion serves its primary the same way.
        var back = Guid.NewGuid();
        await webHub.InvokeAsync(OwnSend, phone.DeviceId, back, Body);
        (await QueuedForAsync(back)).Should().Equal(phone.DeviceId);
    }

    [Fact]
    public async Task Own_device_send_to_a_revoked_companion_is_refused_and_what_was_queued_for_it_is_gone()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var tablet = await RegisterAndAuthenticateAsync();
        var friend = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId, tablet.DeviceId);
        await using var tabletHub = Hub(tablet.Token);
        await tabletHub.StartAsync();
        await using var friendHub = Hub(friend.Token);
        await friendHub.StartAsync();

        // Accepted while the web was a companion, never read by it (offline).
        var beforeRevocation = Guid.NewGuid();
        await tabletHub.InvokeAsync(OwnSend, web.DeviceId, beforeRevocation, Body);
        // Another identity's 1:1 message to the same device: not ours to drop.
        var fromFriend = Guid.NewGuid();
        await friendHub.InvokeAsync("SendReliableMessageSilent", web.DeviceId, fromFriend, Body);
        (await QueuedForAsync(beforeRevocation)).Should().Equal(web.DeviceId);

        await RevokeAllAsync(phone);

        // The sender still believes the web is its own device (stale list).
        var afterRevocation = Guid.NewGuid();
        await FluentActions.Awaiting(() => tabletHub.InvokeAsync(OwnSend, web.DeviceId, afterRevocation, Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");
        (await QueuedForAsync(afterRevocation)).Should().BeEmpty();
        (await QueuedForAsync(beforeRevocation)).Should().BeEmpty();
        (await QueuedForAsync(fromFriend)).Should().Equal(web.DeviceId);

        // The revoked web connects: only the friend's message arrives.
        await using var webHub = Hub(web.Token);
        var received = Received(webHub);
        await webHub.StartAsync();
        await webHub.InvokeAsync("RequestPendingMessages");
        await webHub.InvokeAsync("RequestPendingMessages");
        lock (received)
        {
            received.Should().Contain(fromFriend);
            received.Should().NotContain([beforeRevocation, afterRevocation]);
        }

        // Revoked devices are not each other's own devices either, in any direction.
        await FluentActions.Awaiting(() => webHub.InvokeAsync(OwnSend, phone.DeviceId, Guid.NewGuid(), Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");
        await FluentActions.Awaiting(() => tabletHub.InvokeAsync(OwnSend, phone.DeviceId, Guid.NewGuid(), Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");
    }

    [Fact]
    public async Task Own_device_send_never_crosses_identities_and_member_key_sends_keep_their_rules()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var bobPhone = await RegisterAndAuthenticateAsync();
        var bobWeb = await RegisterAndAuthenticateAsync();
        var loner = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId);
        await LinkAsync(bobPhone.DeviceId, bobWeb.DeviceId);
        await using var hub = Hub(web.Token);
        await hub.StartAsync();

        foreach (var foreign in new[] { bobPhone.DeviceId, bobWeb.DeviceId, loner.DeviceId, Guid.NewGuid(), web.DeviceId })
        {
            var refused = Guid.NewGuid();
            await FluentActions.Awaiting(() => hub.InvokeAsync(OwnSend, foreign, refused, Body))
                .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");
            (await QueuedForAsync(refused)).Should().BeEmpty();
        }

        // Key messages to OTHER members (a new member, a request answer, a
        // rotation) stay on the plain silent relay, for every device of
        // another identity, linked or not.
        foreach (var member in new[] { bobPhone.DeviceId, bobWeb.DeviceId, loner.DeviceId })
        {
            var toMember = Guid.NewGuid();
            await hub.InvokeAsync("SendReliableMessageSilent", member, toMember, Body);
            (await QueuedForAsync(toMember)).Should().Equal(member);
        }
        // And Bob's own devices serve each other while ours do.
        await using var bobHub = Hub(bobWeb.Token);
        await bobHub.StartAsync();
        var bobsOwn = Guid.NewGuid();
        await bobHub.InvokeAsync(OwnSend, bobPhone.DeviceId, bobsOwn, Body);
        (await QueuedForAsync(bobsOwn)).Should().Equal(bobPhone.DeviceId);
    }

    // ----- review 13 of 1.5.0: the own-device relay names the identity -----

    private const string OwnIdentitySend = "SendReliableOwnIdentityMessageSilent";

    [Fact]
    public async Task Own_identity_send_requires_both_devices_in_the_named_identity()
    {
        // Tablet and web are companions of the phone and hold its keys.
        // Both are removed and linked to Bob while the tablet has a send
        // of the PHONE's key to the web in flight.
        var phone = await RegisterAndAuthenticateAsync();
        var tablet = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var bob = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, tablet.DeviceId, web.DeviceId);
        await using var hub = Hub(tablet.Token);
        await hub.StartAsync();

        var before = Guid.NewGuid();
        await hub.InvokeAsync(OwnIdentitySend, phone.DeviceId, web.DeviceId, before, Body);
        (await QueuedForAsync(before)).Should().Equal(web.DeviceId);
        (await BoundIdentityOfAsync(before)).Should().Be(phone.DeviceId);
        // Its own id is not the identity of a companion.
        await FluentActions.Awaiting(() =>
                hub.InvokeAsync(OwnIdentitySend, tablet.DeviceId, web.DeviceId, Guid.NewGuid(), Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");

        await PutListAsync(phone, 2);
        (await QueuedForAsync(before)).Should().BeEmpty("the revocation takes the queued copy");
        await LinkAsync(bob.DeviceId, tablet.DeviceId, web.DeviceId);

        // One identity again, but not the one the key belongs to.
        var stale = Guid.NewGuid();
        await FluentActions.Awaiting(() => hub.InvokeAsync(OwnIdentitySend, phone.DeviceId, web.DeviceId, stale, Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");
        (await QueuedForAsync(stale)).Should().BeEmpty();
        // The phone itself is no device of the named identity's list for
        // them any more either way: a send TO it is refused as well.
        await FluentActions.Awaiting(() =>
                hub.InvokeAsync(OwnIdentitySend, phone.DeviceId, phone.DeviceId, Guid.NewGuid(), Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_own_device*");

        // Named for the identity they are in now, it passes and is bound to it.
        var current = Guid.NewGuid();
        await hub.InvokeAsync(OwnIdentitySend, bob.DeviceId, web.DeviceId, current, Body);
        (await QueuedForAsync(current)).Should().Equal(web.DeviceId);
        (await BoundIdentityOfAsync(current)).Should().Be(bob.DeviceId);
    }

    // ----- identity-bound relay (spec 2026-12-17-any-device-management: keys for other members) -----

    private const string BoundSend = "SendReliableIdentityDeviceMessageSilent";

    private async Task<Guid?> BoundIdentityOfAsync(Guid messageId)
    {
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return await db.QueuedMessages.Where(m => m.MessageId == messageId).Select(m => m.BoundIdentityId).SingleAsync();
    }

    [Fact]
    public async Task Identity_bound_send_reaches_the_identity_and_its_current_companions_and_nobody_else()
    {
        var alice = await RegisterAndAuthenticateAsync();
        var bobPhone = await RegisterAndAuthenticateAsync();
        var bobWeb = await RegisterAndAuthenticateAsync();
        var loner = await RegisterAndAuthenticateAsync();
        await LinkAsync(bobPhone.DeviceId, bobWeb.DeviceId);
        await using var hub = Hub(alice.Token);
        await hub.StartAsync();

        // Queued for the companion, bound to the identity.
        var toWeb = Guid.NewGuid();
        await hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobWeb.DeviceId, toWeb, Body);
        (await QueuedForAsync(toWeb)).Should().Equal(bobWeb.DeviceId);
        (await BoundIdentityOfAsync(toWeb)).Should().Be(bobPhone.DeviceId);

        // Live to the primary, with the sender's identity like any message.
        await using var bobHub = Hub(bobPhone.Token);
        var live = new TaskCompletionSource<JsonElement>();
        var liveId = Guid.NewGuid();
        bobHub.On<JsonElement>("ReceiveMessage", e =>
        {
            if (e.GetProperty("messageId").GetGuid() == liveId) live.TrySetResult(e);
        });
        await bobHub.StartAsync();
        await hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobPhone.DeviceId, liveId, Body);
        (await live.Task.WaitAsync(TimeSpan.FromSeconds(5))).GetProperty("senderPrimaryId").GetGuid()
            .Should().Be(alice.DeviceId);
        // A single-device identity is its own only device.
        var toLoner = Guid.NewGuid();
        await hub.InvokeAsync(BoundSend, loner.DeviceId, loner.DeviceId, toLoner, Body);
        (await QueuedForAsync(toLoner)).Should().Equal(loner.DeviceId);

        // Everything else is refused and stores nothing: a device of another
        // identity, a companion id used as the identity, an unknown device,
        // the sender itself.
        var unknown = Guid.NewGuid();
        foreach (var (identity, device) in new[]
                 {
                     (bobPhone.DeviceId, loner.DeviceId), (loner.DeviceId, bobWeb.DeviceId),
                     (bobWeb.DeviceId, bobWeb.DeviceId), (bobWeb.DeviceId, bobPhone.DeviceId),
                     (unknown, unknown), (bobPhone.DeviceId, unknown), (alice.DeviceId, alice.DeviceId)
                 })
        {
            var refused = Guid.NewGuid();
            await FluentActions.Awaiting(() => hub.InvokeAsync(BoundSend, identity, device, refused, Body))
                .Should().ThrowAsync<HubException>().WithMessage("*not_identity_device*");
            (await QueuedForAsync(refused)).Should().BeEmpty();
        }
    }

    // Review 8 of 1.5.0: this relay carries space keys, and a bot in mode
    // "owners" needs them from whoever rotates, not only from its owners.
    [Fact]
    public async Task Identity_bound_send_reaches_a_restricted_bot_from_a_space_peer_and_its_1to1_rule_stays()
    {
        var owner = await RegisterAndAuthenticateAsync();
        var admin = await RegisterAndAuthenticateAsync();
        var adminWeb = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        await LinkAsync(admin.DeviceId, adminWeb.DeviceId);
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        // The bot's owner is not in the space; a space grant, no direct grant.
        var space = await SpaceAsync(admin.DeviceId, bot.Id);
        await SetPolicyAsync(bot, new { mode = "owners", owners = new[] { owner.UserHandle }, spaceIds = new[] { space.Space } });
        await using var webHub = Hub(adminWeb.Token);
        await webHub.StartAsync();
        await using var strangerHub = Hub(stranger.Token);
        await strangerHub.StartAsync();

        // A companion of a space member delivers a key message to the bot.
        var key = Guid.NewGuid();
        await webHub.InvokeAsync(BoundSend, bot.Id, bot.Id, key, Body);
        (await QueuedForAsync(key)).Should().Equal(bot.Id);
        (await BoundIdentityOfAsync(key)).Should().Be(bot.Id);

        // The same peer on the ordinary relays: still dropped (same ack).
        var plain = Guid.NewGuid();
        await webHub.InvokeAsync("SendReliableMessageSilent", bot.Id, plain, Body);
        (await QueuedForAsync(plain)).Should().BeEmpty();
        var fanout = Guid.NewGuid();
        await webHub.InvokeAsync("SendReliableDirectFanout", bot.Id, fanout,
            new[] { bot.Id, admin.DeviceId }, Payloads(bot.Id, admin.DeviceId));
        (await QueuedForAsync(fanout)).Should().NotContain(bot.Id);

        // Somebody who shares no space with the bot gets nothing through.
        var fromStranger = Guid.NewGuid();
        await strangerHub.InvokeAsync(BoundSend, bot.Id, bot.Id, fromStranger, Body);
        (await QueuedForAsync(fromStranger)).Should().BeEmpty();

        // Membership is read at send time, and a deleted space admits nobody.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Spaces.Where(s => s.SpaceId == space.Space)
                .ExecuteUpdateAsync(u => u.SetProperty(s => s.DeletedAt, DateTimeOffset.UtcNow));
        }
        var afterDelete = Guid.NewGuid();
        await webHub.InvokeAsync(BoundSend, bot.Id, bot.Id, afterDelete, Body);
        (await QueuedForAsync(afterDelete)).Should().BeEmpty();
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Spaces.Where(s => s.SpaceId == space.Space)
                .ExecuteUpdateAsync(u => u.SetProperty(s => s.DeletedAt, (DateTimeOffset?)null));
            await db.SpaceMembers.Where(m => m.SpaceId == space.Space && m.DeviceId == admin.DeviceId).ExecuteDeleteAsync();
        }
        var afterRemoval = Guid.NewGuid();
        await webHub.InvokeAsync(BoundSend, bot.Id, bot.Id, afterRemoval, Body);
        (await QueuedForAsync(afterRemoval)).Should().BeEmpty();
    }

    [Fact]
    public async Task Identity_bound_send_to_a_revoked_companion_is_refused_and_its_queued_copy_is_never_collected()
    {
        var alice = await RegisterAndAuthenticateAsync();
        var bobPhone = await RegisterAndAuthenticateAsync();
        var bobWeb = await RegisterAndAuthenticateAsync();
        var carolPhone = await RegisterAndAuthenticateAsync();
        var carolWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(bobPhone.DeviceId, bobWeb.DeviceId);
        await LinkAsync(carolPhone.DeviceId, carolWeb.DeviceId);
        await using var hub = Hub(alice.Token);
        await hub.StartAsync();

        // Accepted while the web devices were companions, never read (offline).
        var beforeRevocation = Guid.NewGuid();
        await hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobWeb.DeviceId, beforeRevocation, Body);
        var forCarolWeb = Guid.NewGuid();
        await hub.InvokeAsync(BoundSend, carolPhone.DeviceId, carolWeb.DeviceId, forCarolWeb, Body);
        // An ordinary message to the same device is not bound to anything.
        var plain = Guid.NewGuid();
        await hub.InvokeAsync("SendReliableMessageSilent", bobWeb.DeviceId, plain, Body);

        // Bob revokes through the API: the bound copy goes with the revocation.
        await RevokeAllAsync(bobPhone);
        (await QueuedForAsync(beforeRevocation)).Should().BeEmpty();
        (await QueuedForAsync(plain)).Should().Equal(bobWeb.DeviceId);
        // The sender's stored list still names the web device.
        var afterRevocation = Guid.NewGuid();
        await FluentActions.Awaiting(() => hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobWeb.DeviceId, afterRevocation, Body))
            .Should().ThrowAsync<HubException>().WithMessage("*not_identity_device*");
        (await QueuedForAsync(afterRevocation)).Should().BeEmpty();
        // The primary still gets its copy.
        var toPrimary = Guid.NewGuid();
        await hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobPhone.DeviceId, toPrimary, Body);
        (await QueuedForAsync(toPrimary)).Should().Equal(bobPhone.DeviceId);

        // Carol's web leaves her identity WITHOUT the list endpoint (any other
        // path, e.g. a cascade): the replay itself refuses the bound copy.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.DeviceListMembers.Where(m => m.DeviceId == carolWeb.DeviceId).ExecuteDeleteAsync();
        }
        (await QueuedForAsync(forCarolWeb)).Should().Equal(carolWeb.DeviceId);
        foreach (var (device, kept) in new[] { (bobWeb, (Guid?)plain), (carolWeb, null) })
        {
            await using var revokedHub = Hub(device.Token);
            var received = Received(revokedHub);
            await revokedHub.StartAsync();
            await revokedHub.InvokeAsync("RequestPendingMessages");
            await revokedHub.InvokeAsync("RequestPendingMessages");
            lock (received)
            {
                received.Should().NotContain([beforeRevocation, afterRevocation, forCarolWeb]);
                if (kept is { } id) received.Should().Contain(id);
            }
        }
        (await QueuedForAsync(forCarolWeb)).Should().BeEmpty();
    }

    [Fact]
    public async Task Identity_bound_send_waits_for_a_list_write_in_flight_and_is_refused_by_its_result()
    {
        var alice = await RegisterAndAuthenticateAsync();
        var bobPhone = await RegisterAndAuthenticateAsync();
        var bobWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(bobPhone.DeviceId, bobWeb.DeviceId);
        await using var hub = Hub(alice.Token);
        await hub.StartAsync();

        // An in-flight PUT device-list holds the write lock exclusively.
        using var scope = Factory.Services.CreateScope();
        var writer = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await using var tx = await writer.Database.BeginTransactionAsync();
        await writer.Database.ExecuteSqlRawAsync("SELECT pg_advisory_xact_lock(7261014)");
        var id = Guid.NewGuid();
        var pending = hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobWeb.DeviceId, id, Body);
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (true)
        {
            using var probeScope = Factory.Services.CreateScope();
            var probe = probeScope.ServiceProvider.GetRequiredService<AppDbContext>();
            if (await probe.Database.SqlQuery<int>(
                    $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                    .SingleAsync() > 0) break;
            pending.IsCompleted.Should().BeFalse("the send must wait for the device-list write lock");
            DateTime.UtcNow.Should().BeBefore(deadline);
            await Task.Delay(20);
        }
        // The write removes the companion and commits; only then the send is checked.
        await writer.DeviceListMembers.Where(m => m.DeviceId == bobWeb.DeviceId).ExecuteDeleteAsync();
        await tx.CommitAsync();

        await FluentActions.Awaiting(() => pending)
            .Should().ThrowAsync<HubException>().WithMessage("*not_identity_device*");
        (await QueuedForAsync(id)).Should().BeEmpty();
    }

    // Review 10 of 1.5.0: the business policy is decided for the identities
    // the list lock holds still, not for the ones from before the wait.
    [Fact]
    public async Task Identity_bound_send_applies_the_business_policy_to_the_identities_after_a_link_in_flight()
    {
        var alicePhone = await RegisterAndAuthenticateAsync();
        var aliceWeb = await RegisterAndAuthenticateAsync();
        var bob = await RegisterAndAuthenticateAsync();
        // Alice's phone and Bob are employees; the web device is still a
        // device of its own, an outsider the policy says nothing about.
        await EnrollAsync(alicePhone.DeviceId, bob.DeviceId);
        await using var hub = Hub(aliceWeb.Token);
        await hub.StartAsync();
        var allowed = Guid.NewGuid();
        await hub.InvokeAsync(BoundSend, bob.DeviceId, bob.DeviceId, allowed, Body);
        (await QueuedForAsync(allowed)).Should().Equal(bob.DeviceId);

        // The link of the web device to Alice's phone is in flight.
        using var scope = Factory.Services.CreateScope();
        var writer = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await using var tx = await writer.Database.BeginTransactionAsync();
        await writer.Database.ExecuteSqlRawAsync("SELECT pg_advisory_xact_lock(7261014)");
        var id = Guid.NewGuid();
        var pending = hub.InvokeAsync(BoundSend, bob.DeviceId, bob.DeviceId, id, Body);
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (true)
        {
            using var probeScope = Factory.Services.CreateScope();
            var probe = probeScope.ServiceProvider.GetRequiredService<AppDbContext>();
            if (await probe.Database.SqlQuery<int>(
                    $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                    .SingleAsync() > 0) break;
            pending.IsCompleted.Should().BeFalse("the send must wait for the device-list write lock");
            DateTime.UtcNow.Should().BeBefore(deadline);
            await Task.Delay(20);
        }
        writer.DeviceLists.Add(new DeviceList
        {
            PrimaryDeviceId = alicePhone.DeviceId, Version = 1, Payload = [1], Signature = new byte[64],
            UpdatedAt = DateTimeOffset.UtcNow,
            Members = [new DeviceListMember { DeviceId = aliceWeb.DeviceId, PrimaryDeviceId = alicePhone.DeviceId }]
        });
        await writer.SaveChangesAsync();
        await tx.CommitAsync();

        // The sender is a device of an enrolled employee now.
        await FluentActions.Awaiting(() => pending)
            .Should().ThrowAsync<HubException>().WithMessage("*business_conversation_required*");
        (await QueuedForAsync(id)).Should().BeEmpty();
    }

    // ----- review 5 of 1.5.0: bound copies and sequential or concurrent revocations -----

    private async Task PutListAsync((Guid DeviceId, string Token, string UserHandle) primary, int version,
        params Guid[] companions)
    {
        var http = Factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", primary.Token);
        var put = await http.PutAsJsonAsync($"/devices/{primary.DeviceId}/device-list", new
        {
            payload = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(new
            {
                primaryDeviceId = primary.DeviceId, version,
                devices = companions.Select(c => new { deviceId = c })
            })),
            signature = Convert.ToBase64String(new byte[64])
        });
        put.StatusCode.Should().Be(HttpStatusCode.NoContent, await put.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task Own_device_copy_goes_with_its_recipients_revocation_also_when_the_sender_was_revoked_first()
    {
        // Tablet queues a key (e.g. the identity signing seed) for the
        // offline web. The tablet is revoked, THEN the web: the second
        // revocation no longer finds the sender on the list.
        var phone = await RegisterAndAuthenticateAsync();
        var tablet = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var friend = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, tablet.DeviceId, web.DeviceId);
        var fromTablet = Guid.NewGuid();
        var fromFriend = Guid.NewGuid();
        await using (var tabletHub = Hub(tablet.Token))
        {
            await tabletHub.StartAsync();
            await tabletHub.InvokeAsync(OwnSend, web.DeviceId, fromTablet, Body);
        }
        await using (var friendHub = Hub(friend.Token))
        {
            await friendHub.StartAsync();
            await friendHub.InvokeAsync("SendReliableMessageSilent", web.DeviceId, fromFriend, Body);
        }

        await PutListAsync(phone, 2, web.DeviceId);
        (await QueuedForAsync(fromTablet)).Should().Equal([web.DeviceId], "the web is still an own device");
        await PutListAsync(phone, 3);
        (await QueuedForAsync(fromTablet)).Should().BeEmpty();
        (await QueuedForAsync(fromFriend)).Should().Equal(web.DeviceId);

        await using var webHub = Hub(web.Token);
        var received = Received(webHub);
        await webHub.StartAsync();
        await webHub.InvokeAsync("RequestPendingMessages");
        await webHub.InvokeAsync("RequestPendingMessages");
        lock (received)
        {
            received.Should().Contain(fromFriend);
            received.Should().NotContain(fromTablet);
        }
    }

    [Fact]
    public async Task A_revocation_that_commits_while_the_replay_waits_keeps_every_bound_copy_back()
    {
        var alice = await RegisterAndAuthenticateAsync();
        var bobPhone = await RegisterAndAuthenticateAsync();
        var bobWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(bobPhone.DeviceId, bobWeb.DeviceId);
        var memberKey = Guid.NewGuid();
        var ownKey = Guid.NewGuid();
        var plain = Guid.NewGuid();
        await using (var hub = Hub(alice.Token))
        {
            await hub.StartAsync();
            await hub.InvokeAsync(BoundSend, bobPhone.DeviceId, bobWeb.DeviceId, memberKey, Body);
        }
        await using (var hub = Hub(bobPhone.Token))
        {
            await hub.StartAsync();
            await hub.InvokeAsync(OwnSend, bobWeb.DeviceId, ownKey, Body);
        }
        await using (var hub = Hub(alice.Token))
        {
            await hub.StartAsync();
            await hub.InvokeAsync("SendReliableMessageSilent", bobWeb.DeviceId, plain, Body);
        }

        // An in-flight list write holds the lock exclusively. The web
        // connects: its replay has fetched the batch (the bindings still
        // hold) and now waits for the lock before the first bound copy.
        using var scope = Factory.Services.CreateScope();
        var writer = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        await using var tx = await writer.Database.BeginTransactionAsync();
        await writer.Database.ExecuteSqlRawAsync("SELECT pg_advisory_xact_lock(7261014)");
        await using var webHub = Hub(bobWeb.Token);
        var received = Received(webHub);
        var started = webHub.StartAsync();
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (true)
        {
            using var probeScope = Factory.Services.CreateScope();
            var probe = probeScope.ServiceProvider.GetRequiredService<AppDbContext>();
            if (await probe.Database.SqlQuery<int>(
                    $"SELECT count(*)::int AS \"Value\" FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'")
                    .SingleAsync() > 0) break;
            DateTime.UtcNow.Should().BeBefore(deadline);
            await Task.Delay(20);
        }
        lock (received) received.Should().BeEmpty("the first queued copy is a bound one and waits");
        // The write removes the companion but (unlike PUT device-list)
        // leaves the queued rows: only the check under the lock is left to
        // keep them from the device.
        await writer.DeviceListMembers.Where(m => m.DeviceId == bobWeb.DeviceId).ExecuteDeleteAsync();
        await tx.CommitAsync();

        await started;
        await webHub.InvokeAsync("RequestPendingMessages");
        await webHub.InvokeAsync("RequestPendingMessages");
        lock (received)
        {
            received.Should().Contain(plain, "an ordinary message is not bound to the identity");
            received.Should().NotContain([memberKey, ownKey]);
        }
    }

    // ----- 1.6.0 -----

    private HttpClient HttpFor(string token)
    {
        var http = Factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return http;
    }

    // V2b: the web created a space while the phone was off and queued its
    // key for the phone, then the user deleted the web. That row is the
    // only copy of the key; it must outlive the device that sent it.
    [Fact]
    public async Task Deleting_a_companion_keeps_the_keys_it_queued_for_its_own_identity_and_nothing_else()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var tablet = await RegisterAndAuthenticateAsync();
        var friend = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId, tablet.DeviceId);
        var toPhone = Guid.NewGuid();
        var toTablet = Guid.NewGuid();
        var memberKey = Guid.NewGuid();
        var plainToFriend = Guid.NewGuid();
        var plainToPhone = Guid.NewGuid();
        await using (var webHub = Hub(web.Token))
        {
            await webHub.StartAsync();
            await webHub.InvokeAsync(OwnIdentitySend, phone.DeviceId, phone.DeviceId, toPhone, Body);
            await webHub.InvokeAsync(OwnSend, tablet.DeviceId, toTablet, Body);
            await webHub.InvokeAsync(BoundSend, friend.DeviceId, friend.DeviceId, memberKey, Body);
            await webHub.InvokeAsync("SendReliableMessageSilent", friend.DeviceId, plainToFriend, Body);
            await webHub.InvokeAsync("SendReliableMessageSilent", phone.DeviceId, plainToPhone, Body);
        }
        // What somebody else queued FOR the web goes with it.
        var forWeb = Guid.NewGuid();
        await using (var tabletHub = Hub(tablet.Token))
        {
            await tabletHub.StartAsync();
            await tabletHub.InvokeAsync(OwnIdentitySend, phone.DeviceId, web.DeviceId, forWeb, Body);
        }

        using (var http = HttpFor(web.Token))
            (await http.DeleteAsync($"/devices/{web.DeviceId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);

        (await QueuedForAsync(toPhone)).Should().Equal([phone.DeviceId], "the only copy of a key for the primary stays");
        (await QueuedForAsync(toTablet)).Should().Equal([tablet.DeviceId], "and the one for a sibling companion");
        (await QueuedForAsync(memberKey)).Should().BeEmpty("a key for another member is not the identity's own");
        (await QueuedForAsync(plainToFriend)).Should().BeEmpty();
        (await QueuedForAsync(plainToPhone)).Should().BeEmpty("an unchecked message proves nothing about its purpose");
        (await QueuedForAsync(forWeb)).Should().BeEmpty();

        // The phone still collects it, after the sender is gone.
        await using var phoneHub = Hub(phone.Token);
        var received = Received(phoneHub);
        var got = new TaskCompletionSource();
        phoneHub.On<JsonElement>("ReceiveMessage", e =>
        {
            if (e.GetProperty("messageId").GetGuid() == toPhone) got.TrySetResult();
        });
        await phoneHub.StartAsync();
        await phoneHub.InvokeAsync("RequestPendingMessages");
        await got.Task.WaitAsync(TimeSpan.FromSeconds(10));
        lock (received) received.Should().NotContain([plainToPhone]);
    }

    [Fact]
    public async Task Deleting_the_whole_identity_or_a_recipient_keeps_no_queued_key()
    {
        var phone = await RegisterAndAuthenticateAsync();
        var web = await RegisterAndAuthenticateAsync();
        var tablet = await RegisterAndAuthenticateAsync();
        await LinkAsync(phone.DeviceId, web.DeviceId, tablet.DeviceId);
        var toPhone = Guid.NewGuid();
        var toTablet = Guid.NewGuid();
        var fromPhone = Guid.NewGuid();
        await using (var webHub = Hub(web.Token))
        {
            await webHub.StartAsync();
            await webHub.InvokeAsync(OwnIdentitySend, phone.DeviceId, phone.DeviceId, toPhone, Body);
            await webHub.InvokeAsync(OwnIdentitySend, phone.DeviceId, tablet.DeviceId, toTablet, Body);
        }
        await using (var phoneHub = Hub(phone.Token))
        {
            await phoneHub.StartAsync();
            await phoneHub.InvokeAsync(OwnIdentitySend, phone.DeviceId, tablet.DeviceId, fromPhone, Body);
        }
        // The tablet deletes itself: what waited for it is gone, the web's
        // key for the phone is untouched.
        using (var http = HttpFor(tablet.Token))
            (await http.DeleteAsync($"/devices/{tablet.DeviceId}")).StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await QueuedForAsync(toTablet)).Should().BeEmpty();
        (await QueuedForAsync(fromPhone)).Should().BeEmpty();
        (await QueuedForAsync(toPhone)).Should().Equal(phone.DeviceId);

        // The whole identity: nothing of it stays.
        using (var http = HttpFor(phone.Token))
            (await http.DeleteAsync($"/devices/{phone.DeviceId}?includeCompanions=true"))
                .StatusCode.Should().Be(HttpStatusCode.NoContent);
        (await QueuedForAsync(toPhone)).Should().BeEmpty();
    }

    // V3 (and what V1b relies on): signed delegation updates travel on the
    // identity-bound relay. A bot in mode "owners" must take them from its
    // owners (every device of them) without any shared space, and from
    // nobody the policy does not name.
    [Fact]
    public async Task Identity_bound_send_to_a_restricted_bot_follows_its_inbound_policy()
    {
        var owner = await RegisterAndAuthenticateAsync();
        var ownerWeb = await RegisterAndAuthenticateAsync();
        var grantee = await RegisterAndAuthenticateAsync();
        var directMember = await RegisterAndAuthenticateAsync();
        var stranger = await RegisterAndAuthenticateAsync();
        var strangerWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(owner.DeviceId, ownerWeb.DeviceId);
        await LinkAsync(stranger.DeviceId, strangerWeb.DeviceId);
        var bot = await RegisterBotAsync();
        using var botHttp = bot.Http;
        var direct = await SpaceAsync(directMember.DeviceId, bot.Id);
        await SetPolicyAsync(bot, new
        {
            mode = "owners", owners = new[] { owner.UserHandle }, ownerIds = new[] { grantee.DeviceId },
            directSpaceIds = new[] { direct.Space },
        });

        foreach (var admitted in new[] { owner, ownerWeb, grantee, directMember })
        {
            await using var hub = Hub(admitted.Token);
            await hub.StartAsync();
            var id = Guid.NewGuid();
            await hub.InvokeAsync(BoundSend, bot.Id, bot.Id, id, Body);
            (await QueuedForAsync(id)).Should().Equal([bot.Id], $"{admitted.UserHandle} is named by the policy");
            (await BoundIdentityOfAsync(id)).Should().Be(bot.Id);
        }
        // Not named, no shared space: same ack, nothing stored. Also for a
        // linked device of such an identity.
        foreach (var refused in new[] { stranger, strangerWeb })
        {
            await using var hub = Hub(refused.Token);
            await hub.StartAsync();
            var id = Guid.NewGuid();
            await hub.InvokeAsync(BoundSend, bot.Id, bot.Id, id, Body);
            (await QueuedForAsync(id)).Should().BeEmpty();
        }
        // The direct space admits its CURRENT members only.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.SpaceMembers.Where(m => m.SpaceId == direct.Space && m.DeviceId == directMember.DeviceId)
                .ExecuteDeleteAsync();
        }
        await using (var hub = Hub(directMember.Token))
        {
            await hub.StartAsync();
            var id = Guid.NewGuid();
            await hub.InvokeAsync(BoundSend, bot.Id, bot.Id, id, Body);
            (await QueuedForAsync(id)).Should().BeEmpty();
        }
    }

    [Fact]
    public async Task Identity_bound_send_from_a_blocked_identity_is_dropped_with_the_same_ack()
    {
        var victim = await RegisterAndAuthenticateAsync();
        var troll = await RegisterAndAuthenticateAsync();
        var trollWeb = await RegisterAndAuthenticateAsync();
        await LinkAsync(troll.DeviceId, trollWeb.DeviceId);
        using (var http = HttpFor(victim.Token))
            (await http.PutAsync($"/blocks/{troll.DeviceId}", null)).StatusCode.Should().Be(HttpStatusCode.NoContent);
        foreach (var sender in new[] { troll, trollWeb })
        {
            await using var hub = Hub(sender.Token);
            await hub.StartAsync();
            var id = Guid.NewGuid();
            await hub.InvokeAsync(BoundSend, victim.DeviceId, victim.DeviceId, id, Body);
            (await QueuedForAsync(id)).Should().BeEmpty();
        }
    }
}
