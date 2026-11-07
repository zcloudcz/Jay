// ---------------------------------------------------------------------------
// GroupCallService.cs - in-memory roster of mesh group calls
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-11-08-group-calls.md.
// One call per group, one call per device. Nothing is persisted: a call is
// as ephemeral as the SignalR connections that carry its signalling, and a
// server restart drops those anyway (same as 1:1 calls). Singleton state in
// one process, like MessengerHub.OnlineDevices: the beta runs one instance.
//
// The server only keeps WHO is in a call so it can (a) tell a newcomer whom
// to offer to, (b) relay signals only between participants and (c) show
// members that a call is running. Media never touch it (full mesh, DTLS-SRTP
// end to end between the phones).
// ---------------------------------------------------------------------------

using CallType.Api.Configuration;
using CallType.Api.Data;
using CallType.Api.Hubs;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

namespace CallType.Api.Services;

/// <summary>Immutable view of one call, safe to use outside the lock.</summary>
public sealed record GroupCallSnapshot(Guid GroupId, Guid CallId, bool Video, Guid StartedBy,
    DateTimeOffset StartedAt, IReadOnlyList<Guid> Participants, int MaxParticipants)
{
    /// <summary>The last participant left: the call no longer exists.</summary>
    public bool Ended => Participants.Count == 0;
}

public enum GroupCallJoinStatus { Joined, NotFound, Full }

/// <summary>
/// Outcome of a start or join; <see cref="Left"/> = calls the device left on
/// the way. <see cref="Rejoined"/>: the device was still in the roster (a
/// reconnect inside the grace), so the others kept their connections to it.
/// </summary>
public sealed record GroupCallJoinResult(GroupCallJoinStatus Status, GroupCallSnapshot? Snapshot, bool Created,
    IReadOnlyList<GroupCallSnapshot> Left, bool Rejoined = false);

public sealed class GroupCallService(IHubContext<MessengerHub> hub, IServiceScopeFactory scopes,
    IOptions<GroupCallOptions> options, TimeProvider time, ILogger<GroupCallService> logger)
{
    /// <summary>Server-to-client method of ring/joined/state/ended (contract section 2).</summary>
    public const string EventName = "GroupCall";

    private sealed class Participant
    {
        public ITimer? Grace;
        public Guid? GraceId;
    }

    private sealed class Call
    {
        public required Guid GroupId;
        public required Guid CallId;
        public required bool Video;
        public required Guid StartedBy;
        public required DateTimeOffset StartedAt;
        public required int Max;
        // Insertion order = join order; the roster is shown in that order.
        public readonly List<Guid> Order = [];
        public readonly Dictionary<Guid, Participant> Participants = [];

        public GroupCallSnapshot Snapshot() =>
            new(GroupId, CallId, Video, StartedBy, StartedAt, Order.ToList(), Max);
    }

    // One lock for all calls: every operation is a few dictionary lookups,
    // and a global order makes "one call per device" trivially consistent.
    private readonly Lock _gate = new();
    private readonly Dictionary<Guid, Call> _calls = [];
    private readonly Dictionary<Guid, Guid> _groupOfDevice = [];

    private GroupCallOptions Options => options.Value;

    /// <summary>
    /// Starts a call in the group, or joins the running one (the existing
    /// kind wins: two people pressing "call" at once end up in one call).
    /// </summary>
    public GroupCallJoinResult StartOrJoin(Guid groupId, Guid device, bool video)
    {
        lock (_gate)
        {
            if (_calls.TryGetValue(groupId, out var running))
                return JoinLocked(running, device);
            var left = LeaveOthersLocked(device, groupId);
            var call = new Call
            {
                GroupId = groupId,
                CallId = Guid.NewGuid(),
                Video = video,
                StartedBy = device,
                StartedAt = time.GetUtcNow(),
                Max = video ? Options.MaxVideoParticipants : Options.MaxAudioParticipants,
            };
            _calls[groupId] = call;
            AddLocked(call, device);
            return new GroupCallJoinResult(GroupCallJoinStatus.Joined, call.Snapshot(), true, left);
        }
    }

    public GroupCallJoinResult Join(Guid groupId, Guid callId, Guid device)
    {
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId)
                return new GroupCallJoinResult(GroupCallJoinStatus.NotFound, null, false, []);
            return JoinLocked(call, device);
        }
    }

    private GroupCallJoinResult JoinLocked(Call call, Guid device)
    {
        if (call.Participants.TryGetValue(device, out var existing))
        {
            // Rejoin (reconnect, app restart): keep the place, stop the grace.
            CancelGrace(existing);
            return new GroupCallJoinResult(GroupCallJoinStatus.Joined, call.Snapshot(), false, [], Rejoined: true);
        }
        if (call.Participants.Count >= call.Max)
            return new GroupCallJoinResult(GroupCallJoinStatus.Full, call.Snapshot(), false, []);
        var left = LeaveOthersLocked(device, call.GroupId);
        AddLocked(call, device);
        return new GroupCallJoinResult(GroupCallJoinStatus.Joined, call.Snapshot(), false, left);
    }

    private void AddLocked(Call call, Guid device)
    {
        call.Participants[device] = new Participant();
        call.Order.Add(device);
        _groupOfDevice[device] = call.GroupId;
    }

    /// <summary>One call per device: joining another group's call leaves the old one.</summary>
    private List<GroupCallSnapshot> LeaveOthersLocked(Guid device, Guid keepGroup)
    {
        if (!_groupOfDevice.TryGetValue(device, out var other) || other == keepGroup) return [];
        return _calls.TryGetValue(other, out var call) ? [RemoveLocked(call, device)] : [];
    }

    private GroupCallSnapshot RemoveLocked(Call call, Guid device)
    {
        if (call.Participants.Remove(device, out var participant)) CancelGrace(participant);
        call.Order.Remove(device);
        if (_groupOfDevice.TryGetValue(device, out var g) && g == call.GroupId) _groupOfDevice.Remove(device);
        if (call.Participants.Count == 0) _calls.Remove(call.GroupId);
        return call.Snapshot();
    }

    private static void CancelGrace(Participant participant)
    {
        participant.Grace?.Dispose();
        participant.Grace = null;
        participant.GraceId = null;
    }

    /// <summary>Removes the device; null when it was not in that call (no-op).</summary>
    public GroupCallSnapshot? Leave(Guid groupId, Guid callId, Guid device)
    {
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId
                || !call.Participants.ContainsKey(device))
                return null;
            return RemoveLocked(call, device);
        }
    }

    /// <summary>Both devices are participants of exactly this call.</summary>
    public bool AreParticipants(Guid groupId, Guid callId, Guid a, Guid b)
    {
        lock (_gate)
            return _calls.TryGetValue(groupId, out var call) && call.CallId == callId
                && call.Participants.ContainsKey(a) && call.Participants.ContainsKey(b);
    }

    public GroupCallSnapshot? Get(Guid groupId)
    {
        lock (_gate)
            return _calls.TryGetValue(groupId, out var call) ? call.Snapshot() : null;
    }

    /// <summary>
    /// The device's last SignalR connection closed. It stays in the roster
    /// for the grace period (G12); a rejoin cancels the removal.
    /// </summary>
    public void OnDisconnected(Guid device)
    {
        lock (_gate)
        {
            if (!_groupOfDevice.TryGetValue(device, out var groupId)
                || !_calls.TryGetValue(groupId, out var call)
                || !call.Participants.TryGetValue(device, out var participant))
                return;
            CancelGrace(participant);
            var graceId = Guid.NewGuid();
            var callId = call.CallId;
            participant.GraceId = graceId;
            participant.Grace = time.CreateTimer(_ => ExpireGrace(groupId, callId, device, graceId), null,
                TimeSpan.FromSeconds(Math.Max(0, Options.ReconnectGraceSeconds)), Timeout.InfiniteTimeSpan);
        }
    }

    private void ExpireGrace(Guid groupId, Guid callId, Guid device, Guid graceId)
    {
        GroupCallSnapshot snapshot;
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId
                || !call.Participants.TryGetValue(device, out var participant) || participant.GraceId != graceId)
                return;
            snapshot = RemoveLocked(call, device);
        }
        // Timer thread: nobody awaits this, so failures are only logged.
        _ = Task.Run(async () =>
        {
            try { await BroadcastAsync(snapshot); }
            catch (Exception ex) { logger.LogWarning(ex, "Group call broadcast after grace failed"); }
        });
    }

    /// <summary>
    /// The device was removed from the group (G4): out of the call at once,
    /// and told so even when it was only being rung, so its ring or banner
    /// disappears. Remaining participants drop their peer connection to it
    /// on the next state.
    /// </summary>
    public async Task RemoveMemberAsync(Guid groupId, Guid device)
    {
        GroupCallSnapshot? before;
        GroupCallSnapshot? after = null;
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call)) return;
            before = call.Snapshot();
            if (call.Participants.ContainsKey(device)) after = RemoveLocked(call, device);
        }
        await SendAsync(device, new { type = "ended", groupId, callId = before.CallId, reason = "removed" });
        if (after is not null) await BroadcastAsync(after);
    }

    /// <summary>
    /// Every running call in one of <paramref name="groupIds"/>, for
    /// RequestGroupCalls (join late, G11).
    /// </summary>
    public List<GroupCallSnapshot> RunningIn(IEnumerable<Guid> groupIds)
    {
        lock (_gate)
            return groupIds.Where(_calls.ContainsKey).Select(g => _calls[g].Snapshot()).ToList();
    }

    /// <summary>The ids of the human (non-bot) members of a group (G6).</summary>
    public async Task<List<Guid>> HumanMembersAsync(Guid groupId)
    {
        using var scope = scopes.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        return await db.GroupMembers.Where(m => m.GroupId == groupId && !m.Device.IsBot)
            .Select(m => m.DeviceId).ToListAsync(CancellationToken.None);
    }

    /// <summary>
    /// "state" to every online human member on a roster change, or "ended"
    /// (reason "empty") when the last participant left.
    /// </summary>
    public async Task BroadcastAsync(GroupCallSnapshot snapshot)
    {
        var members = await HumanMembersAsync(snapshot.GroupId);
        object payload = snapshot.Ended
            ? new { type = "ended", groupId = snapshot.GroupId, callId = snapshot.CallId, reason = "empty" }
            : StateEvent("state", snapshot, snapshot.Participants);
        foreach (var member in members)
            await SendAsync(member, payload);
    }

    /// <summary>Shape of "joined" and "state" (contract section 2).</summary>
    public static object StateEvent(string type, GroupCallSnapshot s, IEnumerable<Guid> participants,
        bool rejoined = false) => new
    {
        type,
        groupId = s.GroupId,
        callId = s.CallId,
        video = s.Video,
        startedBy = s.StartedBy,
        startedAt = s.StartedAt,
        participants = participants.ToList(),
        maxParticipants = s.MaxParticipants,
        rejoined,
    };

    /// <summary>To the device's live connection; offline devices learn on their next RequestGroupCalls.</summary>
    public async Task SendAsync(Guid device, object payload)
    {
        // CancellationToken.None: the change already happened; one hung-up
        // caller must not keep the others from hearing about it.
        if (MessengerHub.TryGetConnection(device, out var connectionId))
            await hub.Clients.Client(connectionId).SendAsync(EventName, payload, CancellationToken.None);
    }
}
