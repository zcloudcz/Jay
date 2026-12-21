// ---------------------------------------------------------------------------
// GroupCallService.cs - in-memory roster of mesh group calls
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-11-08-group-calls.md.
// One call per group, one call per device, one device per identity in a
// call. Nothing is persisted: a call is as ephemeral as the SignalR
// connections that carry its signalling, and a server restart drops those
// anyway (same as 1:1 calls). Singleton state in one process, like
// MessengerHub.OnlineDevices: the beta runs one instance.
//
// The server only keeps WHO is in a call so it can (a) tell a newcomer whom
// to offer to, (b) relay signals only between participants and (c) show
// members that a call is running. Media never touch it (full mesh, DTLS-SRTP
// end to end between the devices).
//
// WHO BELONGS TO A CALL is answered in exactly one place, AudienceAsync.
// Start, join, sync, ring, push, state, ended and the offer relay all use
// it, and every publish evicts roster entries that are no longer in it
// (the roster heals itself). WHY one function: since 1.5.0 a member row is
// an identity and every device of it has its rights, and membership changes
// in many places (groups, channels, spaces, device lists). The first
// version asked the DB in five places with five slightly different rules.
// ---------------------------------------------------------------------------

using CallType.Api.Configuration;
using CallType.Api.Data;
using CallType.Api.Hubs;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

namespace CallType.Api.Services;

/// <summary>A device in a call and the identity (primary device id) it belongs to.</summary>
public sealed record GroupCallParticipant(Guid Device, Guid Identity);

/// <summary>Immutable view of one call, safe to use outside the lock.</summary>
public sealed record GroupCallSnapshot(Guid GroupId, Guid CallId, bool Video, Guid StartedBy,
    Guid StartedByIdentity, DateTimeOffset StartedAt, IReadOnlyList<GroupCallParticipant> Participants,
    int MaxParticipants, long Version)
{
    /// <summary>The last participant left: the call no longer exists.</summary>
    public bool Ended => Participants.Count == 0;
}

/// <summary>
/// The devices that may take part in, be rung for and hear about the calls
/// of one group right now: every device of every non-bot member identity,
/// mapped to its identity. <see cref="Bots"/> are the member rows of bots
/// and the bot devices linked to a human member: they hear nothing of calls
/// and are told "group_call_bot" instead of "not a member".
/// </summary>
public sealed record GroupCallAudience(bool Exists, bool Business, bool Archived,
    IReadOnlyDictionary<Guid, Guid> Devices, IReadOnlySet<Guid> Bots)
{
    public static readonly GroupCallAudience Missing =
        new(false, false, false, new Dictionary<Guid, Guid>(), new HashSet<Guid>());

    /// <summary>A call may exist in this group at all.</summary>
    public bool Callable => Exists && !Business && !Archived;

    /// <summary>The member identities other than <paramref name="identity"/>.</summary>
    public List<Guid> IdentitiesExcept(Guid identity) =>
        Devices.Values.Where(i => i != identity).Distinct().ToList();
}

public enum GroupCallJoinStatus { Joined, NotFound, Full, Elsewhere }

/// <summary>
/// Outcome of a start or join; <see cref="Left"/> = calls the device left on
/// the way. <see cref="Rejoined"/>: the device was still in the roster (a
/// reconnect inside the grace), so the others kept their connections to it.
/// <see cref="Displaced"/>: the seat was taken over from this other
/// connection of the device, which was not known to be gone.
/// <see cref="LeftSeat"/>: the connection the calls in <see cref="Left"/>
/// lived on, when it is another one than the connection that asked.
/// </summary>
public sealed record GroupCallJoinResult(GroupCallJoinStatus Status, GroupCallSnapshot? Snapshot, bool Created,
    IReadOnlyList<GroupCallSnapshot> Left, bool Rejoined = false, string? Displaced = null,
    string? LeftSeat = null);

public sealed class GroupCallService(IHubContext<MessengerHub> hub, IServiceScopeFactory scopes,
    IOptions<GroupCallOptions> options, TimeProvider time, PushNotificationService push,
    ILogger<GroupCallService> logger)
{
    /// <summary>Server-to-client method of ring/joined/state/ended/sync (contract section 2).</summary>
    public const string EventName = "GroupCall";

    /// <summary>
    /// Capability token of an app that understands group calls. Only such
    /// devices are rung or pushed: an older app has no call screen, its
    /// "Incoming call" push would open a chat with nothing to join.
    /// </summary>
    public const string Capability = "gcall1";

    private sealed class Participant
    {
        public required Guid Identity;
        // The SignalR connection that joined (or rejoined) last: the one
        // the call lives on. WHY: a device can have several connections
        // (two browser tabs share a device id, a reconnect overlaps the
        // dying socket). Only the closing of THIS connection starts the
        // grace, and a leave from another connection counts only once
        // this one is gone (see Leave).
        public required string Connection;
        public ITimer? Grace;
        public Guid? GraceId;
    }

    private sealed class Call
    {
        public required Guid GroupId;
        public required Guid CallId;
        public required bool Video;
        public required Guid StartedBy;
        public required Guid StartedByIdentity;
        public required DateTimeOffset StartedAt;
        public required int Max;
        // Grows with every roster change, under the lock. Clients drop an
        // event that is not newer than the last one they applied: the
        // broadcasts of two joins can overtake each other on the wire.
        public long Version;
        // Grows whenever the membership of the group may have changed
        // (every reconcile). A ring that is still handing out pushes reads
        // the audience again when it moved.
        public long MembershipEpoch;
        // Insertion order = join order; the roster is shown in that order.
        public readonly List<Guid> Order = [];
        public readonly Dictionary<Guid, Participant> Participants = [];
        // Pairs of devices with a block between their identities (either
        // way), as the last offer/answer between them found it; ICE
        // candidates follow that answer without a DB query each.
        public readonly Dictionary<(Guid, Guid), bool> Severed = [];

        public GroupCallSnapshot Snapshot() =>
            new(GroupId, CallId, Video, StartedBy, StartedByIdentity, StartedAt,
                Order.Select(d => new GroupCallParticipant(d, Participants[d].Identity)).ToList(), Max, Version);
    }

    // One lock for all calls: every operation is a few dictionary lookups,
    // and a global order makes "one call per device" trivially consistent.
    private readonly Lock _gate = new();
    private readonly Dictionary<Guid, Call> _calls = [];
    private readonly Dictionary<Guid, Guid> _groupOfDevice = [];

    private GroupCallOptions Options => options.Value;

    /// <summary>Above this many other identities a new call rings nobody (banner only).</summary>
    public int MaxRingIdentities => Math.Max(0, Options.MaxRingIdentities);

    // -----------------------------------------------------------------
    // The audience: the one answer to "who belongs to this group's call"
    // -----------------------------------------------------------------

    /// <summary>
    /// Reads the audience of a group. Own DI scope: the service is a
    /// singleton and is also called from timers and background tasks.
    /// CancellationToken.None on purpose: callers act on state that already
    /// changed, a caller that hung up must not leave a roster unreconciled.
    /// </summary>
    public async Task<GroupCallAudience> AudienceAsync(Guid groupId)
    {
        var ct = CancellationToken.None;
        using var scope = scopes.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        var deviceLists = scope.ServiceProvider.GetRequiredService<DeviceListService>();
        var group = await db.Groups.AsNoTracking().Where(g => g.GroupId == groupId)
            .Select(g => new { g.OrganizationId, g.ArchivedAt }).FirstOrDefaultAsync(ct);
        if (group is null) return GroupCallAudience.Missing;
        var rows = await db.GroupMembers.AsNoTracking().Where(m => m.GroupId == groupId)
            .Select(m => new { m.DeviceId, m.Device.IsBot }).ToListAsync(ct);
        var bots = rows.Where(r => r.IsBot).Select(r => r.DeviceId).ToHashSet();
        var humans = rows.Where(r => !r.IsBot).Select(r => r.DeviceId).ToList();
        // A member row is an identity: every device of it belongs. The
        // exception is a row that names a COMPANION: the 1.5.0 migration
        // left such rows where moving them to the identity would push the
        // group over the fan-out cap (MoveCompanionGroupRowsToIdentity),
        // and there the row stays what it was before 1.5.0, that one
        // device. Same rule as the group message path, which requires the
        // devices the rows name: a call must not admit the phone and the
        // other companions of an identity that cannot read the group.
        var rowPrimaries = await deviceLists.PrimariesOfManyAsync(humans, ct);
        var identities = humans.Where(d => rowPrimaries[d] == d).ToHashSet();
        var deviceRows = humans.Where(d => rowPrimaries[d] != d).ToHashSet();
        var devices = await deviceLists.DevicesOfAsync(identities, ct);
        devices.UnionWith(deviceRows);
        var map = await deviceLists.PrimariesOfManyAsync(devices, ct);
        // Bots are excluded per DEVICE, after the expansion: a bot linked
        // as a companion of a human member has no member row of its own,
        // and would otherwise get roster events and a seat.
        var botDevices = await db.Devices.AsNoTracking()
            .Where(d => devices.Contains(d.DeviceId) && d.IsBot).Select(d => d.DeviceId).ToListAsync(ct);
        bots.UnionWith(botDevices);
        // Fail closed: a device whose primary changed between the two reads
        // (a list write in between) is simply not in the audience this time.
        var result = map.Where(p => !bots.Contains(p.Key)
                && (identities.Contains(p.Value) || deviceRows.Contains(p.Key)))
            .ToDictionary(p => p.Key, p => p.Value);
        return new GroupCallAudience(true, group.OrganizationId is not null, group.ArchivedAt is not null,
            result, bots);
    }

    // -----------------------------------------------------------------
    // Roster
    // -----------------------------------------------------------------

    /// <summary>
    /// Starts a call in the group, or joins the running one (the existing
    /// kind wins: two people pressing "call" at once end up in one call).
    /// </summary>
    public GroupCallJoinResult StartOrJoin(Guid groupId, Guid device, Guid identity, bool video, string connection)
    {
        lock (_gate)
        {
            if (_calls.TryGetValue(groupId, out var running))
                return JoinLocked(running, device, identity, connection);
            var left = LeaveOthersLocked(device, groupId, connection, out var leftSeat);
            var call = new Call
            {
                GroupId = groupId,
                CallId = Guid.NewGuid(),
                Video = video,
                StartedBy = device,
                StartedByIdentity = identity,
                StartedAt = time.GetUtcNow(),
                Max = video ? Options.MaxVideoParticipants : Options.MaxAudioParticipants,
            };
            _calls[groupId] = call;
            AddLocked(call, device, identity, connection);
            return new GroupCallJoinResult(GroupCallJoinStatus.Joined, call.Snapshot(), true, left,
                LeftSeat: leftSeat);
        }
    }

    public GroupCallJoinResult Join(Guid groupId, Guid callId, Guid device, Guid identity, string connection)
    {
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId)
                return new GroupCallJoinResult(GroupCallJoinStatus.NotFound, null, false, []);
            return JoinLocked(call, device, identity, connection);
        }
    }

    private GroupCallJoinResult JoinLocked(Call call, Guid device, Guid identity, string connection)
    {
        if (call.Participants.TryGetValue(device, out var existing) && existing.Identity == identity)
        {
            // Rejoin (reconnect, app restart): keep the place, stop the
            // grace. The call now lives on the connection that asked.
            // WHY a take-over and not a refusal when the old connection
            // still looks live: a reconnect overlaps its dying socket (the
            // server sees that close up to a keep-alive later), so the two
            // cannot be told apart here, and refusing would throw people
            // out of calls on every network change. The connection that
            // loses the seat is told to stop its media (Displaced).
            var displaced = existing.Connection != connection && existing.Grace is null
                ? existing.Connection : null;
            CancelGrace(existing);
            existing.Connection = connection;
            return new GroupCallJoinResult(GroupCallJoinStatus.Joined, call.Snapshot(), false, [], Rejoined: true,
                Displaced: displaced);
        }
        // One device per identity: a person is one tile and one seat. The
        // entry to replace is this device under an older identity (it was
        // linked meanwhile) or a sibling whose connection is gone (in its
        // grace): the person moved from a phone that lost its network to
        // the laptop. A sibling that is live keeps the call.
        var replaced = call.Participants
            .Where(p => p.Key == device || p.Value.Identity == identity).Select(p => p.Key).ToList();
        if (replaced.Any(d => d != device && call.Participants[d].Grace is null))
            return new GroupCallJoinResult(GroupCallJoinStatus.Elsewhere, call.Snapshot(), false, []);
        if (call.Participants.Count - replaced.Count >= call.Max)
            return new GroupCallJoinResult(GroupCallJoinStatus.Full, call.Snapshot(), false, []);
        // This device under an older identity, on another connection that
        // was not known to be gone: that tab still captures (same rule as
        // the rejoin above).
        var moved = call.Participants.TryGetValue(device, out var stale) && stale.Connection != connection
            && stale.Grace is null ? stale.Connection : null;
        foreach (var old in replaced) RemoveLocked(call, old, keepEmpty: true);
        var left = LeaveOthersLocked(device, call.GroupId, connection, out var leftSeat);
        AddLocked(call, device, identity, connection);
        return new GroupCallJoinResult(GroupCallJoinStatus.Joined, call.Snapshot(), false, left, Displaced: moved,
            LeftSeat: leftSeat);
    }

    private void AddLocked(Call call, Guid device, Guid identity, string connection)
    {
        call.Participants[device] = new Participant { Identity = identity, Connection = connection };
        call.Order.Add(device);
        call.Version++;
        _groupOfDevice[device] = call.GroupId;
    }

    /// <summary>One call per device: joining another group's call leaves the old one.</summary>
    /// <param name="leftSeat">
    /// The connection the old call lived on, when it is not
    /// <paramref name="connection"/> (the one that asks). WHY: that is
    /// another browser tab of the device (tabs share a device id), it still
    /// captures the microphone and the camera, and when other people stay
    /// in the old call all it would hear is a roster without itself, which
    /// stops nothing. It is told directly ("ended switched"). Also when it
    /// is in its grace: a connection that is really gone does not receive
    /// it, one that only looks gone must still stop.
    /// </param>
    private List<GroupCallSnapshot> LeaveOthersLocked(Guid device, Guid keepGroup, string connection,
        out string? leftSeat)
    {
        leftSeat = null;
        if (!_groupOfDevice.TryGetValue(device, out var other) || other == keepGroup) return [];
        if (!_calls.TryGetValue(other, out var call)) return [];
        if (call.Participants.TryGetValue(device, out var seat) && seat.Connection != connection)
            leftSeat = seat.Connection;
        return [RemoveLocked(call, device)];
    }

    /// <param name="keepEmpty">The caller adds a participant right after, so an empty call must survive.</param>
    private GroupCallSnapshot RemoveLocked(Call call, Guid device, bool keepEmpty = false)
    {
        if (call.Participants.Remove(device, out var participant)) CancelGrace(participant);
        // A device that comes back is asked about again (a block may be gone).
        foreach (var pair in call.Severed.Keys.Where(p => p.Item1 == device || p.Item2 == device).ToList())
            call.Severed.Remove(pair);
        call.Order.Remove(device);
        call.Version++;
        if (_groupOfDevice.TryGetValue(device, out var g) && g == call.GroupId) _groupOfDevice.Remove(device);
        if (call.Participants.Count == 0 && !keepEmpty) _calls.Remove(call.GroupId);
        return call.Snapshot();
    }

    private static void CancelGrace(Participant participant)
    {
        participant.Grace?.Dispose();
        participant.Grace = null;
        participant.GraceId = null;
    }

    /// <summary>
    /// Removes the device; null when it was not in that call (no-op).
    /// A leave from ANOTHER connection of the device than the one the call
    /// lives on is the "I am listed but not in this call" clean-up of an
    /// app that restarted or a page that reloaded. It counts only when
    /// that connection is gone (in its grace). WHY: a second browser tab
    /// of the same device sends exactly the same leave, and it must not
    /// throw the first tab out of its running call. A ghost whose socket
    /// the server has not seen close yet leaves by the grace instead.
    /// </summary>
    public GroupCallSnapshot? Leave(Guid groupId, Guid callId, Guid device, string connection)
    {
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId
                || !call.Participants.TryGetValue(device, out var participant))
                return null;
            if (participant.Connection != connection && participant.Grace is null)
                return null;
            return RemoveLocked(call, device);
        }
    }

    /// <summary>
    /// Both devices are participants of exactly this call; then
    /// <paramref name="targetSeat"/> is the connection the TARGET's call
    /// lives on. WHY signals go there and not to the device's newest
    /// connection: a second browser tab of the same device is a newer
    /// connection with no call in it, and everybody who joined after it was
    /// opened would offer into that tab and never connect to the first one.
    /// </summary>
    public bool TryGetSeat(Guid groupId, Guid callId, Guid sender, Guid target, out string targetSeat)
    {
        lock (_gate)
        {
            if (_calls.TryGetValue(groupId, out var call) && call.CallId == callId
                && call.Participants.ContainsKey(sender) && call.Participants.TryGetValue(target, out var seat))
            {
                targetSeat = seat.Connection;
                return true;
            }
        }
        targetSeat = "";
        return false;
    }

    /// <summary>The connection the device's call lives on, when it is in one.</summary>
    private string? SeatOf(Guid device)
    {
        lock (_gate)
            return _groupOfDevice.TryGetValue(device, out var groupId) && _calls.TryGetValue(groupId, out var call)
                && call.Participants.TryGetValue(device, out var seat) ? seat.Connection : null;
    }

    /// <summary>
    /// <paramref name="blocker"/> just blocked <paramref name="blocked"/>
    /// (identities). In every call both are in, the pair is cut NOW: its
    /// signals are dropped from here on (the record ICE follows, without
    /// waiting for the next session description), and the blocker's device
    /// is told to close its connection to the other ("drop"). WHY only the
    /// blocker's device: closing one end stops the media in both directions,
    /// and the blocked side must see nothing but a connection that failed
    /// (no oracle, same as the dropped signals).
    /// </summary>
    public async Task SeverAsync(Guid blocker, Guid blocked)
    {
        List<(Guid Device, string Seat, object Payload)> drops = [];
        lock (_gate)
        {
            foreach (var call in _calls.Values)
                foreach (var (mine, seat) in call.Participants.Where(p => p.Value.Identity == blocker))
                    foreach (var theirs in call.Participants.Where(p => p.Value.Identity == blocked)
                                 .Select(p => p.Key))
                    {
                        call.Severed[Pair(mine, theirs)] = true;
                        drops.Add((mine, seat.Connection,
                            new { type = "drop", groupId = call.GroupId, callId = call.CallId, deviceId = theirs }));
                    }
        }
        foreach (var (device, seat, payload) in drops)
            await SendAsync(device, payload, seat);
    }

    /// <summary>
    /// <paramref name="device"/> came back to a call it was still listed in
    /// and kept its connected peers. Blocks between its identity and the
    /// other participants are applied as they are NOW: the pairs are cut,
    /// and for those its own identity blocked it gets the "drop" again.
    /// WHY: the "drop" of <see cref="SeverAsync"/> goes to the connection
    /// the call lives on; made while that connection was down (the block
    /// came from another device of the person) it was lost, and the media
    /// between the two ran on for the rest of the call. Only to the
    /// blocker's device, as there (no oracle for the blocked side).
    /// </summary>
    public async Task ReplayBlocksAsync(Guid groupId, Guid callId, Guid device, string connection)
    {
        Guid identity;
        Dictionary<Guid, Guid> others;
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId
                || !call.Participants.TryGetValue(device, out var me))
                return;
            identity = me.Identity;
            others = call.Participants.Where(p => p.Value.Identity != identity)
                .ToDictionary(p => p.Key, p => p.Value.Identity);
        }
        if (others.Count == 0) return;
        var identities = others.Values.Distinct().ToList();
        List<(Guid Blocker, Guid Blocked)> blocks;
        using (var scope = scopes.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            blocks = (await db.UserBlocks.AsNoTracking()
                    .Where(b => (b.BlockerPrimaryId == identity && identities.Contains(b.BlockedPrimaryId))
                        || (b.BlockedPrimaryId == identity && identities.Contains(b.BlockerPrimaryId)))
                    .Select(b => new { b.BlockerPrimaryId, b.BlockedPrimaryId })
                    .ToListAsync(CancellationToken.None))
                .Select(b => (b.BlockerPrimaryId, b.BlockedPrimaryId)).ToList();
        }
        if (blocks.Count == 0) return;
        var mine = blocks.Where(b => b.Blocker == identity).Select(b => b.Blocked).ToHashSet();
        var cut = blocks.Select(b => b.Blocker == identity ? b.Blocked : b.Blocker).ToHashSet();
        List<Guid> drops = [];
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call) || call.CallId != callId
                || !call.Participants.ContainsKey(device))
                return;
            foreach (var (other, otherIdentity) in others)
            {
                if (!cut.Contains(otherIdentity) || !call.Participants.ContainsKey(other)) continue;
                call.Severed[Pair(device, other)] = true;
                if (mine.Contains(otherIdentity)) drops.Add(other);
            }
        }
        foreach (var other in drops)
            await hub.Clients.Client(connection).SendAsync(EventName,
                new { type = "drop", groupId, callId, deviceId = other }, CancellationToken.None);
    }

    private static (Guid, Guid) Pair(Guid a, Guid b) => a.CompareTo(b) < 0 ? (a, b) : (b, a);

    /// <summary>
    /// Whether signals between the two participants are dropped because of
    /// a block (G17), as the last session description between them decided
    /// it; null when nothing was decided yet for this pair.
    /// </summary>
    public bool? Severed(Guid groupId, Guid callId, Guid a, Guid b)
    {
        lock (_gate)
            return _calls.TryGetValue(groupId, out var call) && call.CallId == callId
                && call.Severed.TryGetValue(Pair(a, b), out var severed) ? severed : null;
    }

    public void SetSevered(Guid groupId, Guid callId, Guid a, Guid b, bool severed)
    {
        lock (_gate)
            if (_calls.TryGetValue(groupId, out var call) && call.CallId == callId
                && call.Participants.ContainsKey(a) && call.Participants.ContainsKey(b))
                call.Severed[Pair(a, b)] = severed;
    }

    /// <summary>The call still runs and nobody of <paramref name="identity"/> is in it: an alert still makes sense.</summary>
    private bool StillRinging(GroupCallSnapshot rung, Guid identity, out long membershipEpoch)
    {
        lock (_gate)
        {
            membershipEpoch = _calls.TryGetValue(rung.GroupId, out var call) ? call.MembershipEpoch : 0;
            return call is not null && call.CallId == rung.CallId
                && call.Participants.Values.All(p => p.Identity != identity);
        }
    }

    public GroupCallSnapshot? Get(Guid groupId)
    {
        lock (_gate)
            return _calls.TryGetValue(groupId, out var call) ? call.Snapshot() : null;
    }

    /// <summary>
    /// A SignalR connection of the device closed. When it is the one its
    /// call lives on, the device stays in the roster for the grace period
    /// (G12); a rejoin (from any connection of the device) cancels the
    /// removal. Another connection of the device closing changes nothing:
    /// a second tab that is closed again, or the old socket of a device
    /// that already rejoined on its new one.
    /// </summary>
    public void OnDisconnected(Guid device, string connection)
    {
        lock (_gate)
        {
            if (!_groupOfDevice.TryGetValue(device, out var groupId)
                || !_calls.TryGetValue(groupId, out var call)
                || !call.Participants.TryGetValue(device, out var participant)
                || participant.Connection != connection)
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
        InBackground(() => PublishAsync(snapshot), "Group call broadcast after grace failed");
    }

    /// <summary>Every running call in one of <paramref name="groupIds"/> (RequestGroupCalls).</summary>
    public List<GroupCallSnapshot> RunningIn(IEnumerable<Guid> groupIds)
    {
        lock (_gate)
            return groupIds.Where(_calls.ContainsKey).Select(g => _calls[g].Snapshot()).ToList();
    }

    // -----------------------------------------------------------------
    // Publishing and reconciling
    // -----------------------------------------------------------------

    /// <summary>
    /// "state" to every device of the audience after a roster change, or
    /// "ended" when the last participant left. Reconciles first, so a
    /// participant that lost its membership through a path nobody hooked is
    /// dropped by the next roster event at the latest.
    /// </summary>
    public async Task PublishAsync(GroupCallSnapshot snapshot)
    {
        var audience = await AudienceAsync(snapshot.GroupId);
        await ReconcileAndSendAsync(audience, [], snapshot, changed: true);
    }

    /// <summary>
    /// Membership of the group may have changed (called by every GroupChanged
    /// notification and before every admission and offer): participants that
    /// left the audience are evicted and told "ended"; so are the
    /// <paramref name="former"/> devices outside the audience (they were
    /// just told GroupChanged, e.g. a removed member that was only rung or
    /// showed the banner). Costs nothing when no call runs in the group.
    /// </summary>
    /// <param name="announce">
    /// The MEMBERSHIP changed (every GroupChanged): the current roster goes
    /// to the whole audience even when no participant changed. WHY: somebody
    /// who was just added to the group, the channel or the space (or added
    /// back) has no banner otherwise until the next join or leave; who is
    /// new is not known here, and a repeated state is harmless (version).
    /// Not set by the checks before a join or an offer.
    /// </param>
    public async Task ReconcileAsync(Guid groupId, IEnumerable<Guid> former, bool announce = false)
    {
        GroupCallSnapshot running;
        lock (_gate)
        {
            if (!_calls.TryGetValue(groupId, out var call)) return;
            call.MembershipEpoch++;
            running = call.Snapshot();
        }
        var audience = await AudienceAsync(groupId);
        await ReconcileAndSendAsync(audience, former.ToList(), running, changed: false, announce);
    }

    /// <summary>
    /// Devices were removed from a device list, linked or deleted: the calls
    /// they are in are reconciled against the audience as it is now.
    /// </summary>
    public async Task ReconcileDevicesAsync(IEnumerable<Guid> devices)
    {
        List<Guid> groups;
        lock (_gate)
            groups = devices.Where(_groupOfDevice.ContainsKey).Select(d => _groupOfDevice[d]).Distinct().ToList();
        foreach (var groupId in groups)
            await ReconcileAsync(groupId, []);
    }

    /// <param name="known">The call the caller acts on (its roster event when <paramref name="changed"/>).</param>
    private async Task ReconcileAndSendAsync(GroupCallAudience audience, List<Guid> former,
        GroupCallSnapshot known, bool changed, bool announce = false)
    {
        var groupId = known.GroupId;
        // Evict, under the lock, every participant that is not in the
        // audience under the identity it joined with (everybody when the
        // group is gone, archived or a business group).
        List<Guid> evicted = [];
        // The connection each evicted call lived on: its "ended" must reach
        // THAT one (it holds the microphone and the camera), and after the
        // eviction the roster no longer knows it.
        Dictionary<Guid, string> seats = [];
        GroupCallSnapshot? current = null, closed = null;
        lock (_gate)
        {
            if (_calls.TryGetValue(groupId, out var call))
            {
                evicted = call.Order.Where(d => !audience.Callable
                    || !audience.Devices.TryGetValue(d, out var identity)
                    || identity != call.Participants[d].Identity).ToList();
                foreach (var device in evicted)
                {
                    seats[device] = call.Participants[device].Connection;
                    closed = RemoveLocked(call, device);
                }
                if (_calls.ContainsKey(groupId)) (current, closed) = (call.Snapshot(), null);
            }
        }
        var live = closed ?? current ?? known;
        // Devices outside the audience get no roster any more, only the end
        // of this call: their ring or banner disappears. Bots never hear of
        // calls at all.
        var reason = audience.Callable ? "removed" : "closed";
        foreach (var device in evicted.Concat(former).Distinct().Where(d => !audience.Bots.Contains(d)
                     && (!audience.Callable || !audience.Devices.ContainsKey(d))))
            await SendAsync(device, EndedEvent(groupId, live.CallId, reason, live.Version),
                seats.GetValueOrDefault(device));

        var payloads = new List<object>();
        if (!audience.Callable)
        {
            // Members of an archived or converted group showed a banner too.
            if (closed is not null) payloads.Add(EndedEvent(groupId, closed.CallId, "closed", closed.Version));
        }
        else
        {
            if (changed && known.Ended)
                payloads.Add(EndedEvent(groupId, known.CallId, "empty", known.Version));
            if (closed is not null && !(changed && known.Ended && closed.CallId == known.CallId))
                payloads.Add(EndedEvent(groupId, closed.CallId, "empty", closed.Version));
            // Always the roster as it is NOW, never the caller's older view:
            // with the version this makes late broadcasts harmless.
            if (current is not null
                && (evicted.Count > 0 || announce || (changed && current.CallId == known.CallId)))
                payloads.Add(StateEvent("state", current, current.Participants));
        }
        foreach (var payload in payloads)
            foreach (var device in audience.Devices.Keys)
                await SendAsync(device, payload);
    }

    // -----------------------------------------------------------------
    // Ringing
    // -----------------------------------------------------------------

    /// <summary>
    /// Rings a new call: "ring" to the online devices of the other member
    /// identities, the generic call push to the offline ones. Runs after the
    /// starter got its answer and never fails the start. WHY in the
    /// background: SignalR runs one invocation per connection at a time, and
    /// awaiting a push provider per offline member would stall the starter's
    /// messages for that long (the 1:1 path sends its push after the reply
    /// for the same reason).
    /// </summary>
    public void Ring(GroupCallSnapshot call, GroupCallAudience audience) =>
        InBackground(() => RingAsync(call, audience), "Group call ring failed");

    private async Task RingAsync(GroupCallSnapshot call, GroupCallAudience audience)
    {
        var ct = CancellationToken.None;
        // Never the starter's own other devices: the person is in the call.
        var targets = audience.Devices.Where(p => p.Value != call.StartedByIdentity).Select(p => p.Key).ToList();
        if (targets.Count == 0) return;
        HashSet<Guid> capable, silenced, blockers;
        using (var scope = scopes.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            capable = (await db.Devices.AsNoTracking()
                .Where(d => targets.Contains(d.DeviceId) && d.Capabilities != null
                    && d.Capabilities.Contains(Capability))
                .Select(d => d.DeviceId).ToListAsync(ct)).ToHashSet();
            // A lookup that fails rings nobody (the exception ends this
            // task): an alert we are not sure is wanted is not sent, the
            // banner still shows the call.
            silenced = await scope.ServiceProvider.GetRequiredService<ConversationMuteService>()
                .SilencedAsync(targets, call.StartedBy, call.StartedByIdentity, call.GroupId, ct);
            // No ring to somebody who blocked the starter (same rule as
            // messages: dropped without telling the blocked side).
            blockers = await scope.ServiceProvider.GetRequiredService<UserBlockService>()
                .BlockedRecipientsAsync(call.StartedByIdentity, targets, ct);
        }
        var ring = new
        {
            type = "ring",
            groupId = call.GroupId,
            callId = call.CallId,
            callerId = call.StartedBy,
            callerIdentityId = call.StartedByIdentity,
            video = call.Video,
            startedAt = call.StartedAt,
        };
        var eligible = targets.Where(d => capable.Contains(d) && !silenced.Contains(d) && !blockers.Contains(d))
            .ToList();
        // Online devices first and all at once: a ring is one hub send and
        // must never wait behind a push provider (10 s and more per stalled
        // request would eat the 60 s the ring and the 60 s the starter has).
        var offline = eligible.Where(d => !MessengerHub.TryGetConnection(d, out _)).ToList();
        await Task.WhenAll(eligible.Except(offline).Select(device => Guarded(() => SendAsync(device, ring))));
        // Generic alert, same as a 1:1 call to an offline phone (N5):
        // tapping opens the chat, whose banner offers Join. A few at a time,
        // so one stalled provider request holds up only its own slot, and
        // none once the call is over or the person answered on another
        // device: an alert that is still waiting then is simply not sent.
        // Nor to somebody who left the group, the channel or the space
        // while their alert waited for a slot: the audience this ring
        // started with is read again once the membership may have changed
        // (the epoch every reconcile moves; a new call starts at 0) or it
        // is older than a few seconds (a change through a path nobody hooked).
        var fresh = audience;
        var (seenEpoch, readAt) = (0L, time.GetTimestamp());
        using var freshGate = new SemaphoreSlim(1, 1);
        await Parallel.ForEachAsync(offline, new ParallelOptions { MaxDegreeOfParallelism = Math.Max(1, Options.PushConcurrency) },
            async (device, _) =>
            {
                var identity = audience.Devices[device];
                if (!StillRinging(call, identity, out var epoch)) return;
                await freshGate.WaitAsync(CancellationToken.None);
                try
                {
                    if (epoch != seenEpoch || time.GetElapsedTime(readAt) > TimeSpan.FromSeconds(5))
                    {
                        fresh = await AudienceAsync(call.GroupId);
                        (seenEpoch, readAt) = (epoch, time.GetTimestamp());
                    }
                    if (!fresh.Callable || !fresh.Devices.TryGetValue(device, out var now) || now != identity) return;
                }
                catch (Exception ex)
                {
                    // Not sure the alert is still wanted: not sent.
                    logger.LogWarning(ex, "Group call audience check before a push failed");
                    return;
                }
                finally { freshGate.Release(); }
                await Guarded(() => push.SendPushAsync(device, PushNotification.ForCall(call.GroupId)));
            });

        // One broken target must not cost the others their ring.
        async Task Guarded(Func<Task> send)
        {
            try { await send(); }
            catch (Exception ex) { logger.LogWarning(ex, "Group call ring to one device failed"); }
        }
    }

    private void InBackground(Func<Task> work, string failure) => _ = Task.Run(async () =>
    {
        try { await work(); }
        catch (Exception ex) { logger.LogWarning(ex, "{Failure}", failure); }
    });

    // -----------------------------------------------------------------
    // Wire shapes (contract section 2)
    // -----------------------------------------------------------------

    /// <summary>Shape of "joined", "state" and the entries of "sync".</summary>
    public static object StateEvent(string type, GroupCallSnapshot s, IEnumerable<GroupCallParticipant> participants,
        bool rejoined = false, bool? rang = null) => new
    {
        type,
        groupId = s.GroupId,
        callId = s.CallId,
        version = s.Version,
        video = s.Video,
        startedBy = s.StartedBy,
        startedByIdentityId = s.StartedByIdentity,
        startedAt = s.StartedAt,
        participants = participants.Select(p => new { deviceId = p.Device, identityId = p.Identity }).ToList(),
        maxParticipants = s.MaxParticipants,
        rejoined,
        rang,
    };

    private static object EndedEvent(Guid groupId, Guid callId, string reason, long version) =>
        new { type = "ended", groupId, callId, reason, version };

    /// <summary>
    /// "ended" with reason "moved", to ONE connection: the call goes on and
    /// this device is still in it, but on another of its connections (a
    /// second tab took the seat). The receiver stops its media and keeps
    /// the banner.
    /// </summary>
    public static object MovedEvent(GroupCallSnapshot s) => EndedEvent(s.GroupId, s.CallId, "moved", s.Version);

    /// <summary>
    /// "ended" with reason "switched", to ONE connection: this device left
    /// the call because another of its connections (a second tab) entered a
    /// call of another group. The call may go on for the others; the
    /// receiver stops its media and shows that it left.
    /// </summary>
    public static object SwitchedEvent(GroupCallSnapshot s) =>
        EndedEvent(s.GroupId, s.CallId, "switched", s.Version);

    /// <summary>
    /// To EVERY live connection of the device and to the connection its
    /// call lives on (<paramref name="seat"/> when the caller just removed
    /// it from the roster). WHY all of them: two browser tabs share a
    /// device id. The tab in the call must hear a removal or the end of
    /// the call (it captures), and every other open tab shows the ring and
    /// the banner of the group it displays, whichever was opened last.
    /// Offline devices learn on their next RequestGroupCalls; a connection
    /// that is gone is a no-op.
    /// </summary>
    public async Task SendAsync(Guid device, object payload, string? seat = null)
    {
        var connections = new HashSet<string>(MessengerHub.ConnectionsOf(device));
        if ((seat ?? SeatOf(device)) is { } own) connections.Add(own);
        // CancellationToken.None: the change already happened; one hung-up
        // caller must not keep the others from hearing about it.
        if (connections.Count > 0)
            await hub.Clients.Clients(connections).SendAsync(EventName, payload, CancellationToken.None);
    }
}
