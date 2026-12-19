// ---------------------------------------------------------------------------
// MessengerHub.GroupCalls.cs - signalling of mesh group calls
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-11-08-group-calls.md.
// Kept apart from the 1:1 call relay on purpose (G8): new method and event
// names, so CallSignal/BusinessCallSignal and every deployed client stay
// exactly as they were, and an old client simply has no handler for
// "GroupCall" / "GroupCallSignal" (SignalR clients log and ignore those).
//
// Who may do what is decided by GroupCallService.AudienceAsync alone (see
// the header there): any DEVICE of a human member identity, in ordinary
// groups and in channels of a space alike (a channel is a group).
// ---------------------------------------------------------------------------

using CallType.Api.Services;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;

namespace CallType.Api.Hubs;

public partial class MessengerHub
{
    /// <summary>Largest relayed group call payload: an SDP with video is a few KiB.</summary>
    private const int MaxGroupCallPayloadChars = 64 * 1024;

    private static readonly HashSet<string> GroupCallSignalTypes = ["offer", "answer", "ice-candidate"];

    /// <summary>
    /// The gate of start and join. Membership is checked first, so a device
    /// outside the group learns nothing about it (not even that it is
    /// archived or a business group).
    /// </summary>
    private async Task<(GroupCallAudience Audience, Guid Identity)> EnsureGroupCallAudienceAsync(
        Guid groupId, Guid caller)
    {
        var audience = await groupCalls.AudienceAsync(groupId);
        if (audience.Bots.Contains(caller))
            throw new HubException("group_call_bot");
        if (!audience.Exists || !audience.Devices.TryGetValue(caller, out var identity))
            throw new HubException("not_a_group_member");
        if (audience.Business)
            throw new HubException("group_call_business_unsupported");
        // Spaces (arch 3.3): an archived channel is read only, calls included.
        if (audience.Archived)
            throw new HubException("channel_archived");
        return (audience, identity);
    }

    /// <summary>P1 (RequireBusinessConversations), same as group messages: the caller vs each person.</summary>
    private async Task EnsureGroupCallPolicyAsync(Guid identity, IReadOnlyCollection<Guid> others)
    {
        if (await communicationPolicy.AnyRefusedAsync([identity], others, Context.ConnectionAborted))
            throw new HubException("business_conversation_required");
    }

    /// <summary>
    /// Starts a call in a group or channel, or joins the one already
    /// running. A new call rings the other human members (G10).
    /// </summary>
    public async Task StartGroupCall(Guid groupId, bool video)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        var (audience, identity) = await EnsureGroupCallAudienceAsync(groupId, caller);
        var others = audience.IdentitiesExcept(identity);
        // An open channel holds every human of its space. Ringing (and
        // pushing) a hundred people for a six seat call is a storm, so a
        // big group gets the banner only.
        var rings = others.Count <= groupCalls.MaxRingIdentities;
        var running = groupCalls.Get(groupId);
        // Policy against the people the caller will talk to: those in the
        // call, or those about to be rung. Not against a whole big channel
        // (its admission already checked every pair, arch-spaces 3.5).
        await EnsureGroupCallPolicyAsync(identity,
            running?.Participants.Select(p => p.Identity).ToList() ?? (rings ? others : []));
        // A seat held by somebody who is no longer a member is freed first.
        await groupCalls.ReconcileAsync(groupId, []);

        var result = groupCalls.StartOrJoin(groupId, caller, identity, video, Context.ConnectionId);
        await AfterJoinAsync(result, caller, result.Created ? rings : null);
        if (result.Created && rings)
            groupCalls.Ring(result.Snapshot!, audience);
    }

    public async Task JoinGroupCall(Guid groupId, Guid callId)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        var (_, identity) = await EnsureGroupCallAudienceAsync(groupId, caller);
        if (groupCalls.Get(groupId) is { } running && running.CallId == callId)
            await EnsureGroupCallPolicyAsync(identity, running.Participants.Select(p => p.Identity).ToList());
        await groupCalls.ReconcileAsync(groupId, []);
        await AfterJoinAsync(groupCalls.Join(groupId, callId, caller, identity, Context.ConnectionId), caller, null);
    }

    /// <summary>
    /// "joined" to the caller (whom to offer to, G9), then "state" to the
    /// group, then the consequences of leaving another call on the way.
    /// </summary>
    private async Task AfterJoinAsync(GroupCallJoinResult result, Guid caller, bool? rang)
    {
        switch (result.Status)
        {
            case GroupCallJoinStatus.NotFound:
                throw new HubException("group_call_not_found");
            case GroupCallJoinStatus.Full:
                throw new HubException("group_call_full");
            case GroupCallJoinStatus.Elsewhere:
                // Another device of the same person is in this call.
                throw new HubException("group_call_elsewhere");
        }
        var snapshot = result.Snapshot!;
        // The call lived on ANOTHER live connection of this device (a second
        // browser tab pressed a call button): that tab still captures the
        // microphone and the camera and would never hear of a removal again.
        // It is told to stop BEFORE the seat is used from here. A connection
        // that is already dead (a reconnect the server has not seen close
        // yet) simply does not receive it.
        if (result.Displaced is { } displaced)
            await Clients.Client(displaced).SendAsync(GroupCallService.EventName,
                GroupCallService.MovedEvent(snapshot), CancellationToken.None);
        // The same for a call of ANOTHER group this device was in on another
        // connection: joining here took it out of that call (one call per
        // device), and the roster the others get does not stop that tab's
        // microphone. Told first, so both tabs never capture for long.
        if (result.LeftSeat is { } leftSeat)
            foreach (var left in result.Left)
                await Clients.Client(leftSeat).SendAsync(GroupCallService.EventName,
                    GroupCallService.SwitchedEvent(left), CancellationToken.None);
        await Clients.Caller.SendAsync(GroupCallService.EventName,
            GroupCallService.StateEvent("joined", snapshot, snapshot.Participants.Where(p => p.Device != caller),
                result.Rejoined, rang),
            Context.ConnectionAborted);
        // A reconnect kept its connected peers: blocks made while this
        // device was away (its "drop" was lost) are applied now.
        if (result.Rejoined)
            await groupCalls.ReplayBlocksAsync(snapshot.GroupId, snapshot.CallId, caller, Context.ConnectionId);
        await groupCalls.PublishAsync(snapshot);
        foreach (var left in result.Left)
            await groupCalls.PublishAsync(left);
    }

    public async Task LeaveGroupCall(Guid groupId, Guid callId)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        if (groupCalls.Leave(groupId, callId, caller, Context.ConnectionId) is { } snapshot)
            await groupCalls.PublishAsync(snapshot);
    }

    /// <summary>
    /// Relays offer/answer/ICE between two participants of the same call.
    /// The roster is the authority for ICE candidates (membership and the
    /// block decision of the pair's last session description, no DB query
    /// per candidate). An OFFER, the start of a new media path, first
    /// reconciles the roster with the membership, so no new path is ever
    /// set up with a device that left the group, whatever hook was missed.
    /// </summary>
    public async Task GroupCallSignal(Guid groupId, Guid callId, Guid targetDeviceId, string signalType,
        string payload)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        if (!GroupCallSignalTypes.Contains(signalType ?? "") || string.IsNullOrEmpty(payload)
            || payload.Length > MaxGroupCallPayloadChars || targetDeviceId == caller)
            throw new HubException("invalid_group_call_signal");
        if (signalType == "offer")
            await groupCalls.ReconcileAsync(groupId, []);
        if (!groupCalls.TryGetSeat(groupId, callId, caller, targetDeviceId, out var seat))
            throw new HubException("not_in_group_call");
        // Blocks: nothing is relayed between two people when either blocked
        // the other, in BOTH directions and for all three signal types. WHY
        // ICE too: a candidate carries the sender's network addresses, and
        // the blocker's must not reach the person they blocked even though
        // no media can start. Same answer as success (no oracle), both stay
        // in the call.
        if (await GroupCallPairSeveredAsync(groupId, callId, caller, targetDeviceId,
                fresh: signalType != "ice-candidate"))
            return;
        // To the connection the target's call lives on, not to the device's
        // newest one (see TryGetSeat). Lost when that connection is gone
        // (the target is in its grace): its peer connection is rebuilt
        // when it rejoins (it offers again to every pair not connected).
        await Clients.Client(seat).SendAsync("GroupCallSignal", new
        {
            groupId,
            callId,
            senderId = caller,
            signalType,
            payload,
        }, Context.ConnectionAborted);
    }

    /// <summary>
    /// A session description asks the DB (a block may be new or gone) and
    /// records the answer for the pair in the roster; the candidates that
    /// follow it use that record, so ICE costs no query each. A block made
    /// DURING the call sets the record at once (GroupCallService.SeverAsync,
    /// called by PUT /blocks), so the candidates of an established pair stop
    /// without waiting for a new description.
    /// </summary>
    private async Task<bool> GroupCallPairSeveredAsync(Guid groupId, Guid callId, Guid caller, Guid target,
        bool fresh)
    {
        if (!fresh && groupCalls.Severed(groupId, callId, caller, target) is { } known) return known;
        var severed = await userBlocks.IsBlockedEitherWayAsync(caller, target, Context.ConnectionAborted);
        groupCalls.SetSevered(groupId, callId, caller, target, severed);
        return severed;
    }

    /// <summary>
    /// Answers with ONE "sync" event: every call running in a group or
    /// channel of the caller (app start, reconnect, G11). The client
    /// REPLACES what it knew with it, so a call that ended while the device
    /// was offline, or was lost in a server restart, disappears. An empty
    /// list is sent too, for that reason. Bots get nothing (G6).
    /// </summary>
    public async Task RequestGroupCalls()
    {
        var ct = Context.ConnectionAborted;
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        if (await db.Devices.AnyAsync(d => d.DeviceId == caller && d.IsBot, ct)) return;
        var identity = await deviceLists.PrimaryOfAsync(caller, ct);
        // Cheap pre-filter only; the audience below decides.
        var groups = await db.GroupMembers
            .Where(m => m.DeviceId == identity || m.DeviceId == caller)
            .Select(m => m.GroupId).ToListAsync(ct);
        var calls = new List<object>();
        foreach (var snapshot in groupCalls.RunningIn(groups))
        {
            var audience = await groupCalls.AudienceAsync(snapshot.GroupId);
            if (audience.Callable && audience.Devices.ContainsKey(caller))
                calls.Add(GroupCallService.StateEvent("state", snapshot, snapshot.Participants));
        }
        await Clients.Caller.SendAsync(GroupCallService.EventName, new { type = "sync", calls }, ct);
    }
}
