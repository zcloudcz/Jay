// ---------------------------------------------------------------------------
// MessengerHub.GroupCalls.cs - signalling of mesh group calls
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-11-08-group-calls.md.
// Kept apart from the 1:1 call relay on purpose (G8): new method and event
// names, so CallSignal/BusinessCallSignal and every deployed client stay
// exactly as they were, and an old client simply has no handler for
// "GroupCall" / "GroupCallSignal" (SignalR clients log and ignore those).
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

    private sealed record GroupCallMember(Guid DeviceId, bool IsBot);

    /// <summary>
    /// Membership gate shared by start and join (G4-G7). Returns the group's
    /// members. A companion is never a member row, so it fails here too.
    /// </summary>
    private async Task<List<GroupCallMember>> EnsureGroupCallMemberAsync(Guid groupId, Guid caller)
    {
        var rows = await db.GroupMembers.Where(m => m.GroupId == groupId)
            .Select(m => new { m.DeviceId, m.Device.IsBot, m.Group.OrganizationId })
            .ToListAsync(Context.ConnectionAborted);
        var me = rows.FirstOrDefault(r => r.DeviceId == caller)
            ?? throw new HubException("not_a_group_member");
        if (me.OrganizationId is not null)
            throw new HubException("group_call_business_unsupported");
        if (me.IsBot)
            throw new HubException("group_call_bot");
        return rows.Select(r => new GroupCallMember(r.DeviceId, r.IsBot)).ToList();
    }

    /// <summary>P1 (RequireBusinessConversations), same as group messages: caller vs each person.</summary>
    private async Task EnsureGroupCallPolicyAsync(Guid caller, IEnumerable<Guid> others)
    {
        foreach (var other in others.Where(id => id != caller))
            if (!await communicationPolicy.IsAllowedAsync(caller, other, Context.ConnectionAborted))
                throw new HubException("business_conversation_required");
    }

    /// <summary>
    /// Starts a call in a regular group, or joins the one already running.
    /// A new call rings the other human members (G10).
    /// </summary>
    public async Task StartGroupCall(Guid groupId, bool video)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        var members = await EnsureGroupCallMemberAsync(groupId, caller);
        var humans = members.Where(m => !m.IsBot).Select(m => m.DeviceId).ToList();
        await EnsureGroupCallPolicyAsync(caller, humans);

        var result = groupCalls.StartOrJoin(groupId, caller, video);
        await AfterJoinAsync(result, caller);
        if (!result.Created) return;

        var callId = result.Snapshot!.CallId;
        var others = humans.Where(id => id != caller).ToList();
        // One mute query for the whole group, as for group messages. The
        // caller is a human, so only "all" mutes apply.
        HashSet<Guid> silenced;
        try
        {
            silenced = await mutes.SilencedAsync(others, caller, caller, groupId, Context.ConnectionAborted);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            silenced = [];
        }
        foreach (var member in others.Where(id => !silenced.Contains(id)))
        {
            if (OnlineDevices.TryGetValue(member, out var connectionId))
                await Clients.Client(connectionId).SendAsync(GroupCallService.EventName, new
                {
                    type = "ring",
                    groupId,
                    callId,
                    callerId = caller,
                    video = result.Snapshot.Video,
                    startedAt = result.Snapshot.StartedAt,
                }, Context.ConnectionAborted);
            else
                // Generic alert, same as a 1:1 call to an offline phone (N5):
                // tapping opens the group chat, whose banner offers Join.
                await pushService.SendPushAsync(member, PushNotification.ForCall(groupId));
        }
    }

    public async Task JoinGroupCall(Guid groupId, Guid callId)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        await EnsureGroupCallMemberAsync(groupId, caller);
        if (groupCalls.Get(groupId) is { } running && running.CallId == callId)
            await EnsureGroupCallPolicyAsync(caller, running.Participants);
        await AfterJoinAsync(groupCalls.Join(groupId, callId, caller), caller);
    }

    /// <summary>
    /// "joined" to the caller (whom to offer to, G9), then "state" to the
    /// group, then the consequences of leaving another call on the way.
    /// </summary>
    private async Task AfterJoinAsync(GroupCallJoinResult result, Guid caller)
    {
        switch (result.Status)
        {
            case GroupCallJoinStatus.NotFound:
                throw new HubException("group_call_not_found");
            case GroupCallJoinStatus.Full:
                throw new HubException("group_call_full");
        }
        var snapshot = result.Snapshot!;
        await Clients.Caller.SendAsync(GroupCallService.EventName,
            GroupCallService.StateEvent("joined", snapshot, snapshot.Participants.Where(id => id != caller),
                result.Rejoined),
            Context.ConnectionAborted);
        await groupCalls.BroadcastAsync(snapshot);
        foreach (var left in result.Left)
            await groupCalls.BroadcastAsync(left);
    }

    public async Task LeaveGroupCall(Guid groupId, Guid callId)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        if (groupCalls.Leave(groupId, callId, caller) is { } snapshot)
            await groupCalls.BroadcastAsync(snapshot);
    }

    /// <summary>
    /// Relays offer/answer/ICE between two participants of the same call.
    /// The roster is the authority (no DB query per ICE candidate): a member
    /// removed from the group was already removed from the roster (G4).
    /// </summary>
    public async Task GroupCallSignal(Guid groupId, Guid callId, Guid targetDeviceId, string signalType,
        string payload)
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        if (!GroupCallSignalTypes.Contains(signalType ?? "") || string.IsNullOrEmpty(payload)
            || payload.Length > MaxGroupCallPayloadChars || targetDeviceId == caller)
            throw new HubException("invalid_group_call_signal");
        if (!groupCalls.AreParticipants(groupId, callId, caller, targetDeviceId))
            throw new HubException("not_in_group_call");
        // Dropped when the target has no live connection: its peer
        // connection is rebuilt when it rejoins (the newcomer offers again).
        if (OnlineDevices.TryGetValue(targetDeviceId, out var connectionId))
            await Clients.Client(connectionId).SendAsync("GroupCallSignal", new
            {
                groupId,
                callId,
                senderId = caller,
                signalType,
                payload,
            }, Context.ConnectionAborted);
    }

    /// <summary>
    /// Replays the state of every call running in one of the caller's groups
    /// (app start, reconnect, G11). Bots get nothing (G6).
    /// </summary>
    public async Task RequestGroupCalls()
    {
        var caller = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        var groups = await db.GroupMembers
            .Where(m => m.DeviceId == caller && !m.Device.IsBot && m.Group.OrganizationId == null)
            .Select(m => m.GroupId).ToListAsync(Context.ConnectionAborted);
        foreach (var snapshot in groupCalls.RunningIn(groups))
            await Clients.Caller.SendAsync(GroupCallService.EventName,
                GroupCallService.StateEvent("state", snapshot, snapshot.Participants), Context.ConnectionAborted);
    }
}
