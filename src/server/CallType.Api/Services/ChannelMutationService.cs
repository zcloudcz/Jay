// ---------------------------------------------------------------------------
// ChannelMutationService.cs - the ONE place that changes a channel group
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 3.2: the space endpoints AND the old group endpoints
// (for a group with SpaceId) call this service, so derived roles, manager
// promotion, MemberVersion, RekeyPending, admission (3.5), device capacity
// (3.4) and hub events (3.3) cannot differ between the two API families
// (review finding CR-03, decision D27).
//
// Every public method expects to run inside a transaction that holds the
// space row lock (LockSpaceAsync) and throws SpaceException on a refusal; the
// caller commits and then calls PublishAsync with the collected batch.
// ---------------------------------------------------------------------------

using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;
using CallType.Api.Endpoints;
using CallType.Api.Hubs;
using CallType.Api.Models;

namespace CallType.Api.Services;

public class ChannelMutationService(AppDbContext db, DeviceListService deviceLists, OrgCommunicationPolicy policy,
    IHubContext<MessengerHub> hub, TimeProvider clock, GroupCallService groupCalls)
{
    // Limits of arch-spaces-channels.md 3.4 (owner question Q4).
    public const int MaxMembers = 100;
    public const int MaxChannels = 50;
    public const int MaxOwnedSpaces = 20;
    public const int MaxJoinedSpaces = 50;

    /// <summary>Same cap as MessengerHub.FanoutAsync (fanout_too_many_devices); enforced where the number grows.</summary>
    public const int MaxDevicesPerChannel = 256;

    // -----------------------------------------------------------------------
    // Locking and roles
    // -----------------------------------------------------------------------

    /// <summary>
    /// Row lock on the space, then the row. Every space and channel mutation
    /// takes it first, so membership, role and capacity checks are never
    /// check-then-act races (two owners transferring at once, two adds that
    /// each fit but not together).
    /// </summary>
    public async Task<Space> LockSpaceAsync(Guid spaceId, CancellationToken ct)
    {
        await db.Database.ExecuteSqlInterpolatedAsync(
            $"SELECT 1 FROM \"Spaces\" WHERE \"SpaceId\" = {spaceId} FOR UPDATE", ct);
        return await db.Spaces.SingleOrDefaultAsync(s => s.SpaceId == spaceId && s.DeletedAt == null, ct)
            ?? throw new SpaceException(404, "space_not_found");
    }

    /// <summary>
    /// The space row lock for a mutation made by <paramref name="caller"/>,
    /// with the caller's identity confirmed again under it.
    ///
    /// WHY: since 1.5.0 a companion acts for its identity, and that identity
    /// is resolved before the request waits for the lock. A device removed
    /// from the device list while it waited would still mutate the space as
    /// its former primary. Read committed shows the removal once the lock is
    /// held, so the check is repeated here: 409 identity_changed, and the
    /// client's retry resolves the device as what it is now.
    ///
    /// The transaction must ALREADY hold the identity fence
    /// (<see cref="ShareListLockAsync"/>, its first statement). The check
    /// below alone only proves the identity at this instant: without the
    /// fence a PUT device-list can remove the device right after it and
    /// run FlagRekeyForLostSignersAsync BEFORE this transaction commits,
    /// so the signer or author this mutation records (key epoch, blob
    /// UpdatedBy) would be a device outside the list with no pending
    /// rotation. Under the fence the list write waits for the commit and
    /// then sees what was recorded.
    /// </summary>
    public async Task<Space> LockSpaceAsync(Guid spaceId, SpaceCaller caller, CancellationToken ct)
    {
        var space = await LockSpaceAsync(spaceId, ct);
        await RequireSameIdentityAsync(caller, ct);
        return space;
    }

    /// <summary>
    /// The identity fence (DeviceListService.ShareListLockAsync) for space
    /// and channel mutations: FIRST statement of the transaction, before
    /// any identity advisory lock or row lock (PUT device-list takes the
    /// list lock first and those afterwards).
    /// </summary>
    public Task ShareListLockAsync(CancellationToken ct) => deviceLists.ShareListLockAsync(ct);

    /// <summary>409 identity_changed unless the caller device still belongs to the identity it was resolved to.</summary>
    public async Task RequireSameIdentityAsync(SpaceCaller caller, CancellationToken ct)
    {
        // Same mapping as DeviceListService.PrimaryOfAsync, read fresh.
        var current = await db.DeviceListMembers.Where(m => m.DeviceId == caller.Device)
            .Select(m => (Guid?)m.PrimaryDeviceId).FirstOrDefaultAsync(ct) ?? caller.Device;
        if (current != caller.Identity) throw new SpaceException(409, "identity_changed");
    }

    /// <summary>
    /// Advisory transaction locks on identities (and devices about to
    /// become one), taken BEFORE any space row lock and always in the same
    /// order, so two callers never wait on each other in a cycle.
    ///
    /// WHY a lock besides the space row: some rules are about ONE IDENTITY
    /// across spaces, where no single space row covers both sides of the
    /// race. Two admissions into different spaces both pass the 50 joined
    /// spaces limit; a device deletion snapshots memberships while an
    /// admission into a space it does not hold yet commits behind it (the
    /// FK cascade then drops the row without the A7 rekey flags); linking a
    /// companion counts channels while a FIRST admission counts the old
    /// device list. Space creation, admission, ownership transfer, device
    /// deletion and device linking all take this lock for the identities
    /// they change, so each sees the other's committed result.
    /// </summary>
    public async Task LockIdentitiesAsync(IEnumerable<Guid> identities, CancellationToken ct)
    {
        foreach (var id in identities.Distinct().Order())
            await db.Database.ExecuteSqlInterpolatedAsync(
                $"SELECT pg_advisory_xact_lock(7261209, hashtext({id.ToString()}))", ct);
    }

    public Task<string?> SpaceRoleAsync(Guid spaceId, Guid identity, CancellationToken ct) =>
        db.SpaceMembers.Where(m => m.SpaceId == spaceId && m.DeviceId == identity)
            .Select(m => m.Role).SingleOrDefaultAsync(ct);

    public static bool IsSpaceAdmin(string? spaceRole) =>
        spaceRole is SpaceMember.RoleOwner or SpaceMember.RoleAdmin;

    /// <summary>
    /// Section 2: group admin (channel manager) = the holder of the creator
    /// role (Group.CreatedBy: the creator, or the member promoted after the
    /// last manager left), plus the space owner and every space admin; all
    /// others are members. A bot never becomes a space admin, so for a bot
    /// only the creator rule applies.
    /// </summary>
    public static string DeriveGroupRole(Guid member, Guid createdBy, string? spaceRole) =>
        member == createdBy || IsSpaceAdmin(spaceRole) ? "admin" : "member";

    /// <summary>Owner, admin, or a manager (group admin row) of this channel.</summary>
    public async Task<bool> CanManageChannelAsync(Group group, Guid identity, string? spaceRole, CancellationToken ct) =>
        IsSpaceAdmin(spaceRole) || await db.GroupMembers.AnyAsync(
            m => m.GroupId == group.GroupId && m.DeviceId == identity && m.Role == "admin", ct);

    /// <summary>Re-derives the materialized group roles of the given channels (all channels of the space when null).</summary>
    public async Task RederiveRolesAsync(Guid spaceId, IReadOnlyCollection<Guid>? groupIds, CancellationToken ct)
    {
        var groups = await db.Groups.Where(g => g.SpaceId == spaceId && (groupIds == null || groupIds.Contains(g.GroupId)))
            .Select(g => new { g.GroupId, g.CreatedBy }).ToListAsync(ct);
        var ids = groups.Select(g => g.GroupId).ToList();
        var roles = await db.SpaceMembers.Where(m => m.SpaceId == spaceId)
            .ToDictionaryAsync(m => m.DeviceId, m => m.Role, ct);
        var rows = await db.GroupMembers.Where(m => ids.Contains(m.GroupId)).ToListAsync(ct);
        foreach (var row in rows)
        {
            var createdBy = groups.First(g => g.GroupId == row.GroupId).CreatedBy;
            row.Role = DeriveGroupRole(row.DeviceId, createdBy, roles.GetValueOrDefault(row.DeviceId));
        }
    }

    // -----------------------------------------------------------------------
    // Admission (3.5) and capacity (3.4)
    // -----------------------------------------------------------------------

    /// <summary>
    /// Every entering identity against every identity already in (or also
    /// entering) the channels it enters. One refused pair refuses the whole
    /// request; nothing has been written yet when this throws.
    /// </summary>
    public async Task EnsureAdmissionAsync(IReadOnlyCollection<Guid> entering, IReadOnlyCollection<Guid> present,
        CancellationToken ct)
    {
        if (await policy.AnyRefusedAsync(entering, present, ct))
            throw new SpaceException(409, "business_conversation_required");
    }

    /// <summary>Number of devices (primary + companions) per identity, in ONE query.</summary>
    public async Task<Dictionary<Guid, int>> DevicesPerIdentityAsync(IReadOnlyCollection<Guid> identities,
        CancellationToken ct)
    {
        var companions = await db.DeviceListMembers.Where(m => identities.Contains(m.PrimaryDeviceId))
            .GroupBy(m => m.PrimaryDeviceId).Select(g => new { g.Key, Count = g.Count() })
            .ToDictionaryAsync(x => x.Key, x => x.Count, ct);
        return identities.Distinct().ToDictionary(id => id, id => 1 + companions.GetValueOrDefault(id));
    }

    /// <summary>
    /// The projected device count of every given channel member set must
    /// stay within the hub's fan-out cap (bots and companions included).
    /// </summary>
    public async Task EnsureCapacityAsync(Guid spaceId, IReadOnlyCollection<IReadOnlyCollection<Guid>> channelMemberSets,
        CancellationToken ct)
    {
        var union = channelMemberSets.SelectMany(s => s).Distinct().ToList();
        if (union.Count == 0) return;
        var devices = await DevicesPerIdentityAsync(union, ct);
        foreach (var set in channelMemberSets)
            if (set.Distinct().Sum(id => devices[id]) > MaxDevicesPerChannel)
                throw new SpaceException(409, "space_device_limit",
                    new Dictionary<string, object?> { ["spaceId"] = spaceId });
    }

    private async Task<Dictionary<Guid, List<Guid>>> MembersOfAsync(IReadOnlyCollection<Guid> groupIds, CancellationToken ct)
    {
        var rows = await db.GroupMembers.Where(m => groupIds.Contains(m.GroupId))
            .Select(m => new { m.GroupId, m.DeviceId }).ToListAsync(ct);
        return groupIds.ToDictionary(id => id,
            id => rows.Where(r => r.GroupId == id).Select(r => r.DeviceId).ToList());
    }

    // -----------------------------------------------------------------------
    // Space membership (A6, A7, S05 join)
    // -----------------------------------------------------------------------

    /// <summary>
    /// Adds an identity to the space and, for a human, to every open channel,
    /// after the admission and capacity checks of EVERY channel it enters.
    /// A bot gets only the space row (decision D11: bots are added per
    /// channel), except a bot that joins by an invite with allowBots: it
    /// lands in the default channel (A16), so it is never a member without
    /// any channel. Used by A6 and by the join by invite (S05).
    /// </summary>
    public async Task<SpaceMember> AddSpaceMemberAsync(Space space, Guid identity, bool isBot, Guid? addedBy,
        Guid? inviteId, SpaceChangeBatch batch, CancellationToken ct, bool botEntersDefaultChannel = false)
    {
        if (await db.SpaceMembers.AnyAsync(m => m.SpaceId == space.SpaceId && m.DeviceId == identity, ct))
            throw new SpaceException(409, "already_member");
        if (await db.SpaceMembers.CountAsync(m => m.SpaceId == space.SpaceId, ct) >= MaxMembers)
            throw new SpaceException(409, "space_full");
        if (await db.SpaceMembers.CountAsync(m => m.DeviceId == identity && m.Space.DeletedAt == null, ct)
            >= MaxJoinedSpaces)
            throw new SpaceException(409, "space_limit");

        var now = clock.GetUtcNow();
        var member = new SpaceMember
        {
            SpaceId = space.SpaceId, DeviceId = identity, Role = SpaceMember.RoleMember, JoinedAt = now,
            AddedBy = addedBy, InviteId = inviteId
        };
        db.SpaceMembers.Add(member);

        var entered = new List<Guid>();
        if (!isBot || botEntersDefaultChannel)
        {
            var open = await db.Groups.Where(g => g.SpaceId == space.SpaceId && g.Visibility == Group.VisibilityOpen
                    && (!isBot || g.GroupId == space.DefaultChannelId))
                .Select(g => new { g.GroupId, g.CreatedBy }).ToListAsync(ct);
            var members = await MembersOfAsync(open.Select(g => g.GroupId).ToList(), ct);
            await EnsureAdmissionAsync([identity], members.Values.SelectMany(m => m).Distinct().ToList(), ct);
            await EnsureCapacityAsync(space.SpaceId,
                members.Values.Select(m => (IReadOnlyCollection<Guid>)m.Append(identity).ToList()).ToList(), ct);
            foreach (var channel in open)
            {
                db.GroupMembers.Add(new GroupMember
                {
                    GroupId = channel.GroupId, DeviceId = identity, JoinedAt = now,
                    Role = DeriveGroupRole(identity, channel.CreatedBy, SpaceMember.RoleMember)
                });
                entered.Add(channel.GroupId);
            }
        }

        space.MemberVersion++;
        await db.SaveChangesAsync(ct);

        batch.Add(await SpaceIdentitiesAsync(space.SpaceId, ct), space.SpaceId, "members");
        batch.GroupsChangedAll(entered);
        return member;
    }

    /// <summary>
    /// A7 (leave or removal) and device deletion: the space row and every
    /// channel membership go in one transaction; bot talk lists are pruned;
    /// a private channel that lost its last manager gets one (or is archived
    /// when no human is left); RekeyPending is set on the space and on every
    /// private channel the identity was in; MemberVersion grows. Invites the
    /// member created are revoked in the same transaction (S05).
    /// </summary>
    public async Task RemoveSpaceMemberAsync(Space space, Guid identity, SpaceChangeBatch batch, CancellationToken ct)
    {
        var member = await db.SpaceMembers.SingleOrDefaultAsync(
            m => m.SpaceId == space.SpaceId && m.DeviceId == identity, ct)
            ?? throw new SpaceException(404, "not_a_member");
        if (member.Role == SpaceMember.RoleOwner)
            throw new SpaceException(409, "owner_must_transfer");

        var channels = await db.Groups
            .Where(g => g.SpaceId == space.SpaceId && g.Members.Any(m => m.DeviceId == identity))
            .ToListAsync(ct);
        var channelIds = channels.Select(g => g.GroupId).ToList();
        // Private channel recipients are captured BEFORE the removal, so the
        // removed identity hears about its channels too.
        var privateRecipients = new Dictionary<Guid, HashSet<Guid>>();
        foreach (var channel in channels.Where(g => g.Visibility == Group.VisibilityPrivate))
            privateRecipients[channel.GroupId] = await PrivateScopeIdentitiesAsync(channel.GroupId, space.SpaceId, ct);

        await db.GroupMembers.Where(m => channelIds.Contains(m.GroupId) && m.DeviceId == identity)
            .ExecuteDeleteAsync(ct);
        await GroupBotTalkPruning.PruneAsync(db, identity, channelIds, ct);
        db.SpaceMembers.Remove(member);
        // 5.3: a link is a bearer capability, so the links the member created
        // die with its membership (other members' links go stale at the
        // rotation that follows and are re-wrapped by their creators).
        DateTimeOffset? revokedAt = clock.GetUtcNow();
        await db.SpaceInvites.Where(i => i.SpaceId == space.SpaceId && i.CreatedBy == identity && i.RevokedAt == null)
            .ExecuteUpdateAsync(u => u.SetProperty(i => i.RevokedAt, revokedAt), ct);
        MarkRekeyPending(space);
        foreach (var channel in channels.Where(g => g.Visibility == Group.VisibilityPrivate))
            MarkRekeyPending(channel);
        await FlagRekeysAfterRemovalAsync(space.SpaceId, [space.SpaceId, .. channelIds], ct);
        space.MemberVersion++;
        await db.SaveChangesAsync(ct);

        foreach (var channel in channels.Where(g => g.Visibility == Group.VisibilityPrivate))
            await EnsureManagerAsync(channel, ct);
        await db.SaveChangesAsync(ct);

        batch.Add(await SpaceIdentitiesAsync(space.SpaceId, ct), space.SpaceId, "members");
        batch.Add([identity], space.SpaceId, "removed");
        foreach (var (groupId, recipients) in privateRecipients)
        {
            recipients.Remove(identity);
            batch.Add(recipients, space.SpaceId, "members", groupId);
        }
        // The removed identity hears GroupChanged only for the channels it was in.
        foreach (var channelId in channelIds) batch.GroupChanged(channelId, [identity]);
    }

    private void MarkRekeyPending(Space space)
    {
        if (space.RekeyPending) return;
        space.RekeyPending = true;
        space.RekeyPendingSince = clock.GetUtcNow();
    }

    private void MarkRekeyPending(Group group)
    {
        if (group.RekeyPending) return;
        group.RekeyPending = true;
        group.RekeyPendingSince = clock.GetUtcNow();
    }

    /// <summary>
    /// A17 / 6.4 flow 4: the next key of a running rotation of these scopes
    /// may already have reached the removed identity (the rotator sends it
    /// to the members it saw after begin). MemberVersion alone cannot tell a
    /// removal from an addition once the rotator re-reads it, so the removal
    /// is recorded on the rekey row itself and its commit is refused for
    /// good; the rotation restarts with a new key.
    /// </summary>
    private Task FlagRekeysAfterRemovalAsync(Guid spaceId, IReadOnlyCollection<Guid> scopeIds, CancellationToken ct) =>
        db.SpaceRekeys.Where(r => r.SpaceId == spaceId && scopeIds.Contains(r.ScopeId) && !r.MemberRemoved)
            .ExecuteUpdateAsync(u => u.SetProperty(r => r.MemberRemoved, true), ct);

    /// <summary>
    /// Devices that stop being verifiable signers (a companion removed from
    /// its identity's device list, a deleted device): every scope whose
    /// CURRENT key commitment one of them signed, or that holds a blob one
    /// of them sealed, gets RekeyPending.
    ///
    /// WHY: since 1.5.0 a companion signs key commitments and blobs with
    /// its own device key (SignerDeviceId, UpdatedBy), and readers resolve
    /// that key through the identity's signed device list. Once the device
    /// is off the list (or gone) nobody without an older pin can resolve
    /// it: a new member cannot verify the current key (invite redemption
    /// fails with key_unverified) and sees the device's blobs as
    /// unknownAuthor, for as long as the epoch lives. The server cannot
    /// keep the old key itself as a trust root (it could swap it), so the
    /// material is replaced instead: the pending rotation that the clients
    /// of an owner, admin or manager run by themselves writes a new
    /// commitment signed by a device that is still listed and re-seals
    /// every slot of the scope under that device's signature (a rotator
    /// re-seals an unknownAuthor blob by its AEAD, arch-spaces-channels.md
    /// 5.2 step 4). Same mechanism as a member leaving, so no new client
    /// flow and no wire change.
    ///
    /// The caller holds the device-list write lock EXCLUSIVELY (PUT
    /// device-list, device deletion), which serializes every caller of
    /// this method and excludes every transaction under the identity
    /// fence; the space rows are locked in id order like LeaveAllSpaces.
    /// A removed identity's own memberships are handled by the leave rules
    /// before this runs; this is for the identities that STAY.
    /// </summary>
    public async Task FlagRekeyForLostSignersAsync(IReadOnlyCollection<Guid> devices, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        if (devices.Count == 0) return;
        var spaceIds = (await db.SpaceKeyEpochs.Where(e => devices.Contains(e.SignerDeviceId))
                .Select(e => e.SpaceId).Distinct().ToListAsync(ct))
            .Union(await db.SpaceBlobs.Where(b => devices.Contains(b.UpdatedBy))
                .Select(b => b.SpaceId).Distinct().ToListAsync(ct))
            .Order().ToArray();
        if (spaceIds.Length == 0) return;
        await db.Database.ExecuteSqlInterpolatedAsync(
            $"SELECT 1 FROM \"Spaces\" WHERE \"SpaceId\" = ANY({spaceIds}) ORDER BY \"SpaceId\" FOR UPDATE", ct);
        // Read again under the row locks: a rotation that committed while
        // this waited has already replaced what the device signed.
        var spaces = await db.Spaces.Where(s => spaceIds.Contains(s.SpaceId) && s.DeletedAt == null).ToListAsync(ct);
        foreach (var space in spaces)
        {
            var signed = await db.SpaceKeyEpochs
                .Where(e => e.SpaceId == space.SpaceId && devices.Contains(e.SignerDeviceId))
                .Select(e => new { e.ScopeId, e.Epoch }).ToListAsync(ct);
            var sealedBlobs = await db.SpaceBlobs
                .Where(b => b.SpaceId == space.SpaceId && devices.Contains(b.UpdatedBy))
                .Select(b => new { b.ScopeId, b.KeyKind }).ToListAsync(ct);
            // The space scope: its own key, and every blob under the space
            // key or a key derived from it (open channels).
            if (!space.RekeyPending
                && (signed.Any(e => e.ScopeId == space.SpaceId && e.Epoch == space.KeyEpoch)
                    || sealedBlobs.Any(b => b.KeyKind != SpaceBlob.KeyKindPrivate)))
            {
                MarkRekeyPending(space);
                batch.Add(await SpaceIdentitiesAsync(space.SpaceId, ct), space.SpaceId, "key");
            }
            // Private channels: each has its own key and its own blobs. An
            // epoch row of a channel that is open now is not in use.
            var privates = await db.Groups
                .Where(g => g.SpaceId == space.SpaceId && g.Visibility == Group.VisibilityPrivate && !g.RekeyPending)
                .ToListAsync(ct);
            foreach (var channel in privates)
            {
                if (!signed.Any(e => e.ScopeId == channel.GroupId && e.Epoch == channel.KeyEpoch)
                    && !sealedBlobs.Any(b => b.ScopeId == channel.GroupId && b.KeyKind == SpaceBlob.KeyKindPrivate))
                    continue;
                MarkRekeyPending(channel);
                batch.Add(await PrivateScopeIdentitiesAsync(channel.GroupId, space.SpaceId, ct),
                    space.SpaceId, "key", channel.GroupId);
            }
        }
        await db.SaveChangesAsync(ct);
    }

    /// <summary>Runs the manager recovery below for every private channel of the space.</summary>
    public async Task EnsureManagersAsync(Guid spaceId, CancellationToken ct)
    {
        var privates = await db.Groups.Where(g => g.SpaceId == spaceId && g.Visibility == Group.VisibilityPrivate)
            .ToListAsync(ct);
        foreach (var group in privates) await EnsureManagerAsync(group, ct);
    }

    /// <summary>
    /// Section 2: a bot member never adds bots, and never adds members to a
    /// channel it already manages. Checked on the RESOLVED identities in the
    /// shared mutation path, so neither memberDeviceIds of A9 nor the legacy
    /// PUT /groups/{id}/members of a bot creator can bypass it.
    /// </summary>
    private async Task EnsureBotMayAddAsync(Guid actor, IReadOnlyCollection<Guid> entering, bool creating,
        CancellationToken ct)
    {
        if (!await db.Devices.AnyAsync(d => d.DeviceId == actor && d.IsBot, ct)) return;
        // Creating a channel, a bot may list humans (its own new channel);
        // any later add, and any other bot, needs a human manager.
        if (!creating || await db.Devices.AnyAsync(d => entering.Contains(d.DeviceId) && d.DeviceId != actor && d.IsBot, ct))
            throw new SpaceException(403, "not_allowed");
    }

    /// <summary>
    /// Section 2 lifecycle: when a PRIVATE channel has no manager left, the
    /// human member with the oldest JoinedAt takes over the creator role (it
    /// moves Group.CreatedBy, which is what the derivation reads). Without
    /// any human member the channel is archived and stays listed to the
    /// owner and admins. A bot is never promoted.
    /// </summary>
    private async Task EnsureManagerAsync(Group group, CancellationToken ct)
    {
        if (group.Visibility != Group.VisibilityPrivate) return;
        var members = await db.GroupMembers.Where(m => m.GroupId == group.GroupId).Include(m => m.Device)
            .ToListAsync(ct);
        if (members.Any(m => m.Role == "admin")) return;
        var heir = members.Where(m => !m.Device.IsBot).OrderBy(m => m.JoinedAt).ThenBy(m => m.DeviceId)
            .FirstOrDefault();
        if (heir is null)
        {
            group.ArchivedAt ??= clock.GetUtcNow();
            return;
        }
        group.CreatedBy = heir.DeviceId;
        heir.Role = "admin";
    }

    // -----------------------------------------------------------------------
    // Channel membership (group endpoints on a channel, A9, A13)
    // -----------------------------------------------------------------------

    /// <summary>
    /// Adds space members to one channel (PUT /groups/{id}/members on a
    /// channel). Roles are derived; admission and capacity are checked first.
    /// </summary>
    public async Task AddChannelMembersAsync(Space space, Group group, Guid actor, IReadOnlyCollection<Guid> identities,
        SpaceChangeBatch batch, CancellationToken ct)
    {
        var current = (await MembersOfAsync([group.GroupId], ct))[group.GroupId];
        var entering = identities.Except(current).ToList();
        if (entering.Count == 0) return;
        await EnsureBotMayAddAsync(actor, entering, creating: false, ct);
        if (current.Count + entering.Count > MaxMembers)
            throw new SpaceException(409, "space_full");
        await EnsureAdmissionAsync(entering, current, ct);
        await EnsureCapacityAsync(space.SpaceId, [current.Concat(entering).ToList()], ct);
        var roles = await db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId && entering.Contains(m.DeviceId))
            .ToDictionaryAsync(m => m.DeviceId, m => m.Role, ct);
        var now = clock.GetUtcNow();
        foreach (var identity in entering)
            db.GroupMembers.Add(new GroupMember
            {
                GroupId = group.GroupId, DeviceId = identity, JoinedAt = now,
                Role = DeriveGroupRole(identity, group.CreatedBy, roles.GetValueOrDefault(identity))
            });
        space.MemberVersion++;
        await db.SaveChangesAsync(ct);
        await AddChannelEventAsync(space.SpaceId, group, "members", batch, ct);
        batch.GroupChanged(group.GroupId);
    }

    /// <summary>
    /// Removes one identity from one channel (DELETE /groups/{id}/members/{id}
    /// on a channel): for a private channel the same effects as A7 for that
    /// channel (manager promotion, Groups.RekeyPending); an open channel only
    /// ever loses bots this way, which needs no rekey (the bot still holds
    /// the space key as a space member, 5.1 note).
    /// </summary>
    public async Task RemoveChannelMemberAsync(Space space, Group group, Guid identity, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        var recipients = group.Visibility == Group.VisibilityPrivate
            ? await PrivateScopeIdentitiesAsync(group.GroupId, space.SpaceId, ct)
            : null;
        await db.GroupMembers.Where(m => m.GroupId == group.GroupId && m.DeviceId == identity).ExecuteDeleteAsync(ct);
        await GroupBotTalkPruning.PruneAsync(db, identity, [group.GroupId], ct);
        if (group.Visibility == Group.VisibilityPrivate) MarkRekeyPending(group);
        await FlagRekeysAfterRemovalAsync(space.SpaceId, [group.GroupId], ct);
        space.MemberVersion++;
        await db.SaveChangesAsync(ct);
        await EnsureManagerAsync(group, ct);
        await db.SaveChangesAsync(ct);

        if (recipients is not null)
            batch.Add(recipients, space.SpaceId, "members", group.GroupId);
        else
            batch.Add(await SpaceIdentitiesAsync(space.SpaceId, ct), space.SpaceId, "channels", group.GroupId);
        batch.GroupChanged(group.GroupId, [identity]);
    }

    // -----------------------------------------------------------------------
    // Channel lifecycle (A9, A10, A11, A13)
    // -----------------------------------------------------------------------

    /// <summary>
    /// A9: creates the group, its members, the channel state blob and (for a
    /// private channel) the key row in the caller's transaction, so a channel
    /// never exists without its name blob (Buzz regression, D25).
    /// </summary>
    /// <param name="creator">The creating IDENTITY (membership, roles).</param>
    /// <param name="authorDevice">
    /// The DEVICE that sealed the state blob and signed the key: recorded as
    /// blob author and key signer, because clients verify both with that
    /// device's own signing key. A companion signs with its own key, so
    /// recording its primary here would make the channel unverifiable for
    /// everybody (same rule as PUT blob and rekey commit).
    /// </param>
    public async Task<Group> CreateChannelAsync(Space space, Guid creator, Guid authorDevice,
        string? creatorSpaceRole,
        Guid groupId, string visibility, IReadOnlyCollection<Guid> listedMembers, byte[] stateCiphertext,
        (byte[] Commitment, byte[] Signature)? key, SpaceChangeBatch batch, CancellationToken ct,
        int? expectedKeyEpoch = null)
    {
        if (await db.Groups.AnyAsync(g => g.GroupId == groupId, ct) || groupId == space.SpaceId)
            throw new SpaceException(409, "channel_exists");
        if (await db.Groups.CountAsync(g => g.SpaceId == space.SpaceId && g.ArchivedAt == null, ct) >= MaxChannels)
            throw new SpaceException(409, "channel_limit");
        var isOpen = visibility == Group.VisibilityOpen;
        if (isOpen && space.RekeyPending)
            throw new SpaceException(409, "rekey_pending");
        // The open channel's state blob is sealed under a key derived from
        // the space key of the epoch the client used. Checked under the space
        // lock, so a rotation that commits meanwhile cannot leave the name
        // sealed under the old epoch while the row claims the new one.
        // Absent (old clients) keeps the previous behavior.
        if (isOpen && expectedKeyEpoch is { } clientEpoch && clientEpoch != space.KeyEpoch)
            throw new SpaceException(409, "stale_key_epoch",
                new Dictionary<string, object?> { ["keyEpoch"] = space.KeyEpoch });

        var spaceMembers = await db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId)
            .Select(m => new { m.DeviceId, m.Role, m.Device.IsBot }).ToListAsync(ct);
        if (listedMembers.Any(id => spaceMembers.All(m => m.DeviceId != id)))
            throw new SpaceException(400, "not_a_space_member");

        // Open = every human member + the creator (also a bot creator) + the
        // listed bots; private = creator + listed members.
        var members = isOpen
            ? spaceMembers.Where(m => !m.IsBot).Select(m => m.DeviceId)
                .Concat(listedMembers.Where(id => spaceMembers.Single(m => m.DeviceId == id).IsBot))
            : listedMembers;
        var all = members.Append(creator).Distinct().ToList();
        if (all.Count > MaxMembers) throw new SpaceException(409, "space_full");
        await EnsureBotMayAddAsync(creator, all, creating: true, ct);

        // Everybody is entering a new channel: every pair is checked.
        await EnsureAdmissionAsync(all, [], ct);
        await EnsureCapacityAsync(space.SpaceId, [all], ct);

        var now = clock.GetUtcNow();
        var group = new Group
        {
            GroupId = groupId, CreatedBy = creator, CreatedAt = now, SpaceId = space.SpaceId,
            Visibility = visibility, KeyEpoch = isOpen ? 0 : 1
        };
        db.Groups.Add(group);
        var roles = spaceMembers.ToDictionary(m => m.DeviceId, m => m.Role);
        foreach (var identity in all)
            db.GroupMembers.Add(new GroupMember
            {
                GroupId = groupId, DeviceId = identity, JoinedAt = now,
                Role = DeriveGroupRole(identity, creator, roles.GetValueOrDefault(identity))
            });

        var authorRole = StateAuthorRole(creatorSpaceRole);
        db.SpaceBlobs.Add(new SpaceBlob
        {
            SpaceId = space.SpaceId, ScopeId = groupId, Kind = SpaceBlob.KindState, Version = 1,
            KeyKind = isOpen ? SpaceBlob.KeyKindOpen : SpaceBlob.KeyKindPrivate,
            KeyEpoch = isOpen ? space.KeyEpoch : 1, UpdatedBy = authorDevice, AuthorRole = authorRole,
            UpdatedAt = now, Ciphertext = stateCiphertext
        });
        if (key is { } k)
            db.SpaceKeyEpochs.Add(new SpaceKeyEpoch
            {
                SpaceId = space.SpaceId, ScopeId = groupId, Epoch = 1, Commitment = k.Commitment,
                Signature = k.Signature, SignerDeviceId = authorDevice, SignerRole = authorRole, CreatedAt = now
            });
        space.MemberVersion++;
        await db.SaveChangesAsync(ct);

        await AddChannelEventAsync(space.SpaceId, group, "channels", batch, ct);
        return group;
    }

    /// <summary>
    /// Role recorded for a state blob or key written by a channel manager:
    /// the space role when it is owner or admin, else "manager" (the values
    /// spaceBlobWriteAllowed / spaceKeySignerRoleAllowed accept).
    /// </summary>
    public static string StateAuthorRole(string? spaceRole) => IsSpaceAdmin(spaceRole) ? spaceRole! : "manager";

    /// <summary>A10: archive or unarchive; the default channel cannot be archived.</summary>
    public async Task SetArchivedAsync(Space space, Group group, bool archived, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        if (archived && group.GroupId == space.DefaultChannelId)
            throw new SpaceException(409, "default_channel");
        if (archived == (group.ArchivedAt is not null)) return;
        if (!archived && await db.Groups.CountAsync(g => g.SpaceId == space.SpaceId && g.ArchivedAt == null, ct)
            >= MaxChannels)
            throw new SpaceException(409, "channel_limit");
        group.ArchivedAt = archived ? clock.GetUtcNow() : null;
        await db.SaveChangesAsync(ct);
        await AddChannelEventAsync(space.SpaceId, group, "channels", batch, ct);
        batch.GroupChanged(group.GroupId);
    }

    /// <summary>A11 (and A5 per channel): the group, its memberships, blobs and key rows.</summary>
    public async Task DeleteChannelAsync(Space space, Group group, SpaceChangeBatch? batch, CancellationToken ct)
    {
        if (batch is not null)
        {
            if (group.GroupId == space.DefaultChannelId)
                throw new SpaceException(409, "default_channel");
            // Captured before the rows are gone.
            await AddChannelEventAsync(space.SpaceId, group, "channels", batch, ct);
            // Old apps and bots only know the group: they hear GroupChanged
            // and find it gone. The rows are deleted below, so the former
            // members ride along as extras.
            batch.GroupChanged(group.GroupId, await db.GroupMembers.Where(m => m.GroupId == group.GroupId)
                .Select(m => m.DeviceId).ToListAsync(ct));
        }
        await db.SpaceBlobs.Where(b => b.SpaceId == space.SpaceId && b.ScopeId == group.GroupId).ExecuteDeleteAsync(ct);
        await db.SpaceKeyEpochs.Where(k => k.SpaceId == space.SpaceId && k.ScopeId == group.GroupId)
            .ExecuteDeleteAsync(ct);
        // Staged rotations of the channel, and the channel's slots staged by
        // a space rotation (its staged blobs cascade with the rekey rows).
        await db.SpaceRekeys.Where(r => r.SpaceId == space.SpaceId && r.ScopeId == group.GroupId).ExecuteDeleteAsync(ct);
        await db.SpaceRekeyBlobs.Where(b => b.ScopeId == group.GroupId && b.Rekey.SpaceId == space.SpaceId)
            .ExecuteDeleteAsync(ct);
        // GroupMembers and ConversationMutes cascade in the database.
        await db.Groups.Where(g => g.GroupId == group.GroupId).ExecuteDeleteAsync(ct);
        space.MemberVersion++;
        await db.SaveChangesAsync(ct);
    }

    /// <summary>
    /// A13: a standalone group becomes a PRIVATE channel with the same
    /// members and id (so the clients' history stays attached). Roles are
    /// re-derived: an old admin that is neither the creator nor a space
    /// owner or admin becomes a member.
    /// </summary>
    public async Task<Group> MoveGroupIntoSpaceAsync(Space space, Group group, Guid authorDevice,
        string? callerSpaceRole,
        byte[] stateCiphertext, (byte[] Commitment, byte[] Signature) key, SpaceChangeBatch batch, CancellationToken ct)
    {
        if (group.OrganizationId is not null) throw new SpaceException(409, "business_group");
        if (group.SpaceId is not null) throw new SpaceException(409, "already_in_space");
        var members = (await MembersOfAsync([group.GroupId], ct))[group.GroupId];
        // Rows written before spaces may name a companion (POST /groups
        // stores ids as supplied); a channel member row must be an identity.
        var primaries = await deviceLists.PrimariesOfManyAsync(members, ct);
        var nonPrimary = members.Count(id => primaries[id] != id);
        if (nonPrimary > 0)
            throw new SpaceException(409, "non_primary_members",
                new Dictionary<string, object?> { ["count"] = nonPrimary });
        var spaceMembers = await db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId)
            .Select(m => m.DeviceId).ToListAsync(ct);
        var missing = members.Count(id => !spaceMembers.Contains(id));
        if (missing > 0)
            throw new SpaceException(409, "members_not_in_space",
                new Dictionary<string, object?> { ["missing"] = missing });
        if (await db.Groups.CountAsync(g => g.SpaceId == space.SpaceId && g.ArchivedAt == null, ct) >= MaxChannels)
            throw new SpaceException(409, "channel_limit");
        await EnsureAdmissionAsync(members, [], ct);
        await EnsureCapacityAsync(space.SpaceId, [members], ct);

        var now = clock.GetUtcNow();
        group.SpaceId = space.SpaceId;
        group.Visibility = Group.VisibilityPrivate;
        group.KeyEpoch = 1;
        var authorRole = StateAuthorRole(callerSpaceRole);
        db.SpaceBlobs.Add(new SpaceBlob
        {
            SpaceId = space.SpaceId, ScopeId = group.GroupId, Kind = SpaceBlob.KindState, Version = 1,
            KeyKind = SpaceBlob.KeyKindPrivate, KeyEpoch = 1, UpdatedBy = authorDevice, AuthorRole = authorRole,
            UpdatedAt = now, Ciphertext = stateCiphertext
        });
        db.SpaceKeyEpochs.Add(new SpaceKeyEpoch
        {
            SpaceId = space.SpaceId, ScopeId = group.GroupId, Epoch = 1, Commitment = key.Commitment,
            // The signing DEVICE, see CreateChannelAsync.
            Signature = key.Signature, SignerDeviceId = authorDevice, SignerRole = authorRole, CreatedAt = now
        });
        space.MemberVersion++;
        await db.SaveChangesAsync(ct);
        await RederiveRolesAsync(space.SpaceId, [group.GroupId], ct);
        await EnsureManagerAsync(group, ct);
        await db.SaveChangesAsync(ct);

        await AddChannelEventAsync(space.SpaceId, group, "channels", batch, ct);
        batch.GroupChanged(group.GroupId);
        return group;
    }

    /// <summary>
    /// Private to open (commit of A17 with targetVisibility "open"): every
    /// human space member enters the channel, after the admission and
    /// capacity checks; one refusal throws and the caller's transaction
    /// writes nothing (6.6). Roles are derived as for any channel.
    /// </summary>
    public async Task<List<Guid>> EnterAllHumansAsync(Space space, Group group, CancellationToken ct)
    {
        var current = (await MembersOfAsync([group.GroupId], ct))[group.GroupId];
        var humans = await db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId && !m.Device.IsBot)
            .Select(m => new { m.DeviceId, m.Role }).ToListAsync(ct);
        var entering = humans.Select(h => h.DeviceId).Except(current).ToList();
        if (entering.Count == 0) return entering;
        await EnsureAdmissionAsync(entering, current, ct);
        await EnsureCapacityAsync(space.SpaceId, [current.Concat(entering).ToList()], ct);
        var now = clock.GetUtcNow();
        foreach (var identity in entering)
            db.GroupMembers.Add(new GroupMember
            {
                GroupId = group.GroupId, DeviceId = identity, JoinedAt = now,
                Role = DeriveGroupRole(identity, group.CreatedBy, humans.Single(h => h.DeviceId == identity).Role)
            });
        return entering;
    }

    // -----------------------------------------------------------------------
    // Event recipients (3.3)
    // -----------------------------------------------------------------------

    public Task<List<Guid>> SpaceIdentitiesAsync(Guid spaceId, CancellationToken ct) =>
        db.SpaceMembers.Where(m => m.SpaceId == spaceId).Select(m => m.DeviceId).ToListAsync(ct);

    /// <summary>
    /// Who may know a private channel id: its members, plus the space owner
    /// and admins (who see it listed). Nobody else ever gets its id in an
    /// event (AC-A23).
    /// </summary>
    public async Task<HashSet<Guid>> PrivateScopeIdentitiesAsync(Guid groupId, Guid spaceId, CancellationToken ct)
    {
        var members = await db.GroupMembers.Where(m => m.GroupId == groupId).Select(m => m.DeviceId).ToListAsync(ct);
        var admins = await db.SpaceMembers
            .Where(m => m.SpaceId == spaceId && (m.Role == SpaceMember.RoleOwner || m.Role == SpaceMember.RoleAdmin))
            .Select(m => m.DeviceId).ToListAsync(ct);
        return members.Concat(admins).ToHashSet();
    }

    /// <summary>An open channel change goes to every member; a private one only to its scope.</summary>
    public async Task AddChannelEventAsync(Guid spaceId, Group group, string reason, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        if (group.Visibility == Group.VisibilityPrivate)
            batch.Add(await PrivateScopeIdentitiesAsync(group.GroupId, spaceId, ct), spaceId, reason, group.GroupId);
        else
            batch.Add(await SpaceIdentitiesAsync(spaceId, ct), spaceId, reason, group.GroupId);
    }

    /// <summary>
    /// Sends the collected events to every connected device (primary and
    /// companions) of the recipient identities. After the commit, with
    /// CancellationToken.None: the change is saved, a caller that hung up
    /// must not stop the others from hearing about it. Offline devices
    /// reconcile from GET /spaces at their next connect.
    /// </summary>
    public async Task PublishAsync(SpaceChangeBatch batch)
    {
        var ct = CancellationToken.None;
        var sent = new HashSet<string>();
        foreach (var e in batch.Events)
        {
            var dedupe = $"{e.SpaceId}|{e.Reason}|{e.ScopeId}|{string.Join(',', e.Identities.Order())}";
            if (!sent.Add(dedupe)) continue;
            var payload = e.ScopeId is { } scope
                ? (object)new { spaceId = e.SpaceId, reason = e.Reason, scopeId = scope }
                : new { spaceId = e.SpaceId, reason = e.Reason };
            foreach (var device in await deviceLists.DevicesOfAsync(e.Identities, ct))
                if (MessengerHub.TryGetConnection(device, out var connectionId))
                    await hub.Clients.Client(connectionId).SendAsync("SpaceChanged", payload, ct);
        }
        foreach (var (groupId, extra) in batch.GroupsChanged)
            await GroupEndpoints.NotifyGroupChangedAsync(groupId, extra, db, deviceLists, hub, groupCalls);
    }
}
