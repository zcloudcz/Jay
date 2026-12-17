// ---------------------------------------------------------------------------
// SpaceService.cs - space level operations and the read model of the spaces API
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md
// sections 2 and 3.2 (A1-A8, A12, A13 authorization). Every change of a
// CHANNEL goes through ChannelMutationService; this service owns the space
// row itself (create, settings, roles, delete) and builds the DTOs.
// The server never sees names: it stores the sealed blobs it is handed and
// key commitments it cannot open (AC-A4).
// ---------------------------------------------------------------------------

using System.Security.Claims;
using Microsoft.EntityFrameworkCore;
using Npgsql;
using CallType.Api.Data;
using CallType.Api.Endpoints;
using CallType.Api.Models;

namespace CallType.Api.Services;

/// <summary>The authenticated device and the identity (primary) it belongs to.</summary>
public sealed record SpaceCaller(Guid Device, Guid Identity, bool IsBot);

public class SpaceService(AppDbContext db, DeviceListService deviceLists, ChannelMutationService channels,
    TimeProvider clock)
{
    // -----------------------------------------------------------------------
    // Caller, permissions, input parsing
    // -----------------------------------------------------------------------

    public async Task<SpaceCaller> CallerAsync(ClaimsPrincipal user, CancellationToken ct)
    {
        if (AccountEndpoints.CallerDeviceId(user) is not { } device || device == Guid.Empty)
            throw new SpaceException(401, "unauthorized");
        var identity = await deviceLists.PrimaryOfAsync(device, ct);
        var isBot = await db.Devices.Where(d => d.DeviceId == identity).Select(d => d.IsBot).SingleOrDefaultAsync(ct);
        return new SpaceCaller(device, identity, isBot);
    }

    // Q3 (answered 2026-12-17, spec 2026-12-17-any-device-management C1):
    // there is no "primary only" gate any more. Every check below is on
    // caller.Identity and its role, so each linked device of an owner, admin
    // or manager may do what the identity may. caller.Device is recorded
    // only as the AUTHOR of signed things (key epochs, blobs), because the
    // signature is made with that device's own signing key.

    /// <summary>
    /// The caller's role, or 404 for an unknown, deleted or foreign space
    /// (no existence oracle: a non-member cannot tell them apart).
    /// </summary>
    public async Task<string> RoleOr404Async(Guid spaceId, Guid identity, CancellationToken ct) =>
        await db.SpaceMembers.Where(m => m.SpaceId == spaceId && m.DeviceId == identity && m.Space.DeletedAt == null)
            .Select(m => m.Role).SingleOrDefaultAsync(ct)
        ?? throw new SpaceException(404, "space_not_found");

    public static void RequireSpaceAdmin(string role)
    {
        if (!ChannelMutationService.IsSpaceAdmin(role)) throw new SpaceException(403, "not_allowed");
    }

    /// <summary>Sealed blob from base64; the server only checks the size (it cannot open it).</summary>
    public static byte[] ParseBlob(string? base64, string kind)
    {
        byte[] bytes;
        try { bytes = Convert.FromBase64String(base64 ?? ""); }
        catch (FormatException) { throw new SpaceException(400, "invalid_blob"); }
        var limit = kind == SpaceBlob.KindCanvas ? SpaceBlob.MaxCanvasBytes : SpaceBlob.MaxStateBytes;
        if (bytes.Length > limit) throw new SpaceException(413, "blob_too_large");
        if (bytes.Length < SpaceBlob.MinBytes) throw new SpaceException(400, "invalid_blob");
        return bytes;
    }

    /// <summary>Key commitment (32 bytes) and signature (64 bytes, Ed25519), section 5.1.</summary>
    public static (byte[] Commitment, byte[] Signature) ParseKey(KeyProofRequest? key)
    {
        if (key is null) throw new SpaceException(400, "invalid_key");
        try
        {
            var commitment = Convert.FromBase64String(key.Commitment ?? "");
            var signature = Convert.FromBase64String(key.Signature ?? "");
            if (commitment.Length != 32 || signature.Length != 64) throw new SpaceException(400, "invalid_key");
            return (commitment, signature);
        }
        catch (FormatException) { throw new SpaceException(400, "invalid_key"); }
    }

    // -----------------------------------------------------------------------
    // A1 create
    // -----------------------------------------------------------------------

    /// <summary>
    /// A1: space, owner row, open default channel (creator = manager), key
    /// epoch row and BOTH state blobs in one transaction, so a space or
    /// channel never exists without its name blob (AC-A1, Buzz regression
    /// "invited member has no channels").
    /// </summary>
    public async Task<CreateSpaceResponse> CreateAsync(SpaceCaller caller, CreateSpaceRequest request,
        SpaceChangeBatch batch, CancellationToken ct)
    {
        if (request.SpaceId is not { } spaceId || spaceId == Guid.Empty
            || request.DefaultChannelId is not { } channelId || channelId == Guid.Empty || spaceId == channelId)
            throw new SpaceException(400, "invalid_request");
        var key = ParseKey(request.Key);
        var state = ParseBlob(request.State, SpaceBlob.KindState);
        var channelState = ParseBlob(request.DefaultChannelState, SpaceBlob.KindState);

        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        // Serializes creates of one identity so two parallel requests cannot
        // both pass the limit check (the space row lock does not exist yet).
        // The device's own lock too: a link that moves this device under
        // another identity takes it (PUT device-list), like in JoinAsync.
        await channels.LockIdentitiesAsync([caller.Device, caller.Identity], ct);
        // The identity was resolved before the lock: a companion removed
        // while this request waited must not create a space its former
        // primary owns.
        await channels.RequireSameIdentityAsync(caller, ct);
        // A device deletion that held the lock is committed now: without
        // this check the insert below would die on the foreign key.
        if (!await db.Devices.AnyAsync(d => d.DeviceId == caller.Identity, ct))
            throw new SpaceException(401, "unauthorized");
        if (await db.Spaces.AnyAsync(s => s.SpaceId == spaceId, ct))
            throw new SpaceException(409, "space_exists");
        if (await db.Groups.AnyAsync(g => g.GroupId == channelId || g.GroupId == spaceId, ct))
            throw new SpaceException(409, "channel_exists");
        var memberships = await db.SpaceMembers.Where(m => m.DeviceId == caller.Identity && m.Space.DeletedAt == null)
            .Select(m => m.Role).ToListAsync(ct);
        if (memberships.Count(r => r == SpaceMember.RoleOwner) >= ChannelMutationService.MaxOwnedSpaces
            || memberships.Count >= ChannelMutationService.MaxJoinedSpaces)
            throw new SpaceException(409, "space_limit");

        var now = clock.GetUtcNow();
        var space = new Space
        {
            SpaceId = spaceId, CreatedBy = caller.Identity, CreatedAt = now, DefaultChannelId = channelId,
            KeyEpoch = 1, MemberVersion = 1
        };
        db.Spaces.Add(space);
        // D23: the creating identity is the owner, also when it is a bot.
        db.SpaceMembers.Add(new SpaceMember
        {
            SpaceId = spaceId, DeviceId = caller.Identity, Role = SpaceMember.RoleOwner, JoinedAt = now
        });
        db.SpaceKeyEpochs.Add(new SpaceKeyEpoch
        {
            SpaceId = spaceId, ScopeId = spaceId, Epoch = 1, Commitment = key.Commitment, Signature = key.Signature,
            SignerDeviceId = caller.Device, SignerRole = SpaceMember.RoleOwner, CreatedAt = now
        });
        db.SpaceBlobs.Add(new SpaceBlob
        {
            SpaceId = spaceId, ScopeId = spaceId, Kind = SpaceBlob.KindState, Version = 1,
            KeyKind = SpaceBlob.KeyKindSpace, KeyEpoch = 1, UpdatedBy = caller.Device,
            AuthorRole = SpaceMember.RoleOwner, UpdatedAt = now, Ciphertext = state
        });
        db.Groups.Add(new Group
        {
            GroupId = channelId, CreatedBy = caller.Identity, CreatedAt = now, SpaceId = spaceId,
            Visibility = Group.VisibilityOpen,
            Members = [new GroupMember { DeviceId = caller.Identity, Role = "admin", JoinedAt = now }]
        });
        db.SpaceBlobs.Add(new SpaceBlob
        {
            SpaceId = spaceId, ScopeId = channelId, Kind = SpaceBlob.KindState, Version = 1,
            KeyKind = SpaceBlob.KeyKindOpen, KeyEpoch = 1, UpdatedBy = caller.Device,
            AuthorRole = SpaceMember.RoleOwner, UpdatedAt = now, Ciphertext = channelState
        });
        try
        {
            await db.SaveChangesAsync(ct);
            await tx.CommitAsync(ct);
        }
        catch (DbUpdateException ex) when (ex.InnerException is PostgresException { SqlState: PostgresErrorCodes.UniqueViolation })
        {
            throw new SpaceException(409, "space_exists");
        }
        // The creator's companions list the new space at once.
        batch.Add([caller.Identity], spaceId, "members");
        return new CreateSpaceResponse(spaceId, channelId, 1, space.MemberVersion);
    }

    // -----------------------------------------------------------------------
    // A2, A3 reads
    // -----------------------------------------------------------------------

    public async Task<List<SpaceSummaryDto>> ListAsync(SpaceCaller caller, CancellationToken ct)
    {
        var rows = await db.SpaceMembers.Where(m => m.DeviceId == caller.Identity && m.Space.DeletedAt == null)
            .Select(m => new
            {
                m.Space.SpaceId, m.Role, m.Space.KeyEpoch, m.Space.RekeyPending, m.Space.MemberVersion,
                MemberCount = m.Space.Members.Count, m.Space.DefaultChannelId
            }).ToListAsync(ct);
        var ids = rows.Select(r => r.SpaceId).ToList();
        var stateVersions = await db.SpaceBlobs
            .Where(b => ids.Contains(b.SpaceId) && b.ScopeId == b.SpaceId && b.Kind == SpaceBlob.KindState)
            .ToDictionaryAsync(b => b.SpaceId, b => b.Version, ct);
        return rows.Select(r => new SpaceSummaryDto(r.SpaceId, r.Role, r.KeyEpoch, r.RekeyPending, r.MemberVersion,
            r.MemberCount, r.DefaultChannelId, stateVersions.GetValueOrDefault(r.SpaceId))).ToList();
    }

    public async Task<SpaceDto> GetAsync(Guid spaceId, SpaceCaller caller, CancellationToken ct)
    {
        var role = await RoleOr404Async(spaceId, caller.Identity, ct);
        var space = await db.Spaces.AsNoTracking().SingleAsync(s => s.SpaceId == spaceId, ct);
        return await BuildDtoAsync(space, caller.Identity, role, ct);
    }

    /// <summary>
    /// SpaceDto of section 3.2. The roster comes from the server for every
    /// member alike (AC-A9, Buzz bug "bots not visible to all members"). A
    /// private channel is listed to its members and, without state, canvas
    /// and key, to the owner and admins; nobody else learns its id.
    /// </summary>
    public async Task<SpaceDto> BuildDtoAsync(Space space, Guid identity, string role, CancellationToken ct)
    {
        var isAdmin = ChannelMutationService.IsSpaceAdmin(role);
        var members = await db.SpaceMembers.Where(m => m.SpaceId == space.SpaceId)
            .OrderBy(m => m.JoinedAt).ThenBy(m => m.DeviceId)
            .Select(m => new SpaceMemberDto(m.DeviceId, m.Role, m.JoinedAt, m.Device.UserHandle, m.Device.DisplayName,
                m.Device.IsBot, isAdmin ? m.AddedBy : null, isAdmin ? m.InviteId : null))
            .ToListAsync(ct);
        var groups = await db.Groups.AsNoTracking().Where(g => g.SpaceId == space.SpaceId)
            .OrderBy(g => g.CreatedAt).ThenBy(g => g.GroupId).ToListAsync(ct);
        var groupIds = groups.Select(g => g.GroupId).ToList();
        var groupMembers = await db.GroupMembers.Where(m => groupIds.Contains(m.GroupId))
            .Select(m => new { m.GroupId, m.DeviceId, m.Role, m.Device.IsBot }).ToListAsync(ct);
        var blobs = await db.SpaceBlobs.AsNoTracking().Where(b => b.SpaceId == space.SpaceId)
            .Select(b => new { b.ScopeId, b.Kind, b.Version, b.KeyKind, b.KeyEpoch, b.UpdatedBy, b.AuthorRole, b.UpdatedAt })
            .ToListAsync(ct);
        var keys = await db.SpaceKeyEpochs.AsNoTracking().Where(k => k.SpaceId == space.SpaceId).ToListAsync(ct);
        var devices = await channels.DevicesPerIdentityAsync(
            members.Select(m => m.DeviceId).Concat(groupMembers.Select(m => m.DeviceId)).Distinct().ToList(), ct);

        BlobMetaDto? Blob(Guid scope, string kind) => blobs.Where(b => b.ScopeId == scope && b.Kind == kind)
            .Select(b => new BlobMetaDto(b.Version, b.KeyKind, b.KeyEpoch, b.UpdatedBy, b.AuthorRole, b.UpdatedAt))
            .SingleOrDefault();
        KeyDto? Key(Guid scope, int epoch) => keys.Where(k => k.ScopeId == scope && k.Epoch == epoch)
            .Select(k => new KeyDto(k.Epoch, Convert.ToBase64String(k.Commitment), Convert.ToBase64String(k.Signature),
                k.SignerDeviceId, k.SignerRole))
            .SingleOrDefault();

        var channelDtos = new List<ChannelDto>();
        foreach (var g in groups)
        {
            var rows = groupMembers.Where(m => m.GroupId == g.GroupId).ToList();
            var isMember = rows.Any(m => m.DeviceId == identity);
            var isPrivate = g.Visibility == Group.VisibilityPrivate;
            if (isPrivate && !isMember && !isAdmin) continue;
            channelDtos.Add(new ChannelDto(
                g.GroupId, g.Visibility ?? Group.VisibilityPrivate, g.ArchivedAt is not null, isMember, rows.Count,
                rows.Sum(m => devices.GetValueOrDefault(m.DeviceId, 1)), g.KeyEpoch, g.RekeyPending,
                g.RekeyPendingSince,
                isMember && isPrivate ? Key(g.GroupId, g.KeyEpoch) : null,
                g.CreatedBy,
                rows.Where(m => m.Role == "admin").Select(m => m.DeviceId).Order().ToList(),
                rows.Where(m => m.IsBot).Select(m => m.DeviceId).Order().ToList(),
                isMember ? Blob(g.GroupId, SpaceBlob.KindState) : null,
                isMember ? Blob(g.GroupId, SpaceBlob.KindCanvas) : null,
                g.TopicVersion is { } v && g.TopicUpdatedBy is { } by ? new GroupTopicDto(v, by, g.TopicUpdatedAt) : null,
                g.ArchivedAt));
        }

        return new SpaceDto(space.SpaceId, role, space.KeyEpoch, space.RekeyPending, space.RekeyPendingSince,
            space.MemberVersion, members.Sum(m => devices[m.DeviceId]), space.DefaultChannelId,
            Key(space.SpaceId, space.KeyEpoch), SettingsOf(space), members, channelDtos,
            new SpaceBlobsDto(Blob(space.SpaceId, SpaceBlob.KindState), Blob(space.SpaceId, SpaceBlob.KindCanvas)));
    }

    /// <summary>One channel as the caller sees it (A10, A13 responses).</summary>
    public async Task<ChannelDto> ChannelDtoAsync(Guid spaceId, Guid groupId, Guid identity, CancellationToken ct)
    {
        var role = await RoleOr404Async(spaceId, identity, ct);
        var space = await db.Spaces.AsNoTracking().SingleAsync(s => s.SpaceId == spaceId, ct);
        var dto = await BuildDtoAsync(space, identity, role, ct);
        return dto.Channels.Single(c => c.GroupId == groupId);
    }

    public static SpaceSettingsDto SettingsOf(Space s) =>
        new(s.MembersCanCreateChannels, s.MembersCanInvite, s.CanvasEdit, s.BotsEditCanvas);

    // -----------------------------------------------------------------------
    // A4, A5, A8, A12
    // -----------------------------------------------------------------------

    public async Task<SpaceSettingsDto> PatchSettingsAsync(Guid spaceId, SpaceCaller caller, PatchSpaceRequest request,
        SpaceChangeBatch batch, CancellationToken ct)
    {
        if (request.CanvasEdit is not null and not (Space.CanvasEditAdmins or Space.CanvasEditMembers))
            throw new SpaceException(400, "invalid_setting");
        if (request is { MembersCanCreateChannels: null, MembersCanInvite: null, CanvasEdit: null, BotsEditCanvas: null })
            throw new SpaceException(400, "invalid_setting");
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        RequireSpaceAdmin(await RoleOr404Async(spaceId, caller.Identity, ct));
        space.MembersCanCreateChannels = request.MembersCanCreateChannels ?? space.MembersCanCreateChannels;
        space.MembersCanInvite = request.MembersCanInvite ?? space.MembersCanInvite;
        space.CanvasEdit = request.CanvasEdit ?? space.CanvasEdit;
        space.BotsEditCanvas = request.BotsEditCanvas ?? space.BotsEditCanvas;
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
        batch.Add(await channels.SpaceIdentitiesAsync(spaceId, ct), spaceId, "settings", spaceId);
        return SettingsOf(space);
    }

    /// <summary>
    /// A5: soft delete. Channel groups, memberships, blobs and key rows go;
    /// the space row stays as a tombstone so the id is never reused. Every
    /// member at the time of deletion hears reason "deleted".
    /// </summary>
    public async Task DeleteAsync(Guid spaceId, SpaceCaller caller, SpaceChangeBatch batch, CancellationToken ct)
    {
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        if (await RoleOr404Async(spaceId, caller.Identity, ct) != SpaceMember.RoleOwner)
            throw new SpaceException(403, "not_allowed");
        var recipients = await channels.SpaceIdentitiesAsync(spaceId, ct);
        var groups = await db.Groups.Where(g => g.SpaceId == spaceId).ToListAsync(ct);
        foreach (var group in groups)
        {
            // Each channel's OWN former members hear its GroupChanged (the
            // rows are gone when it is sent); a member never learns the id of
            // a private channel it was not in.
            batch.GroupChanged(group.GroupId, await db.GroupMembers.Where(m => m.GroupId == group.GroupId)
                .Select(m => m.DeviceId).ToListAsync(ct));
            await channels.DeleteChannelAsync(space, group, null, ct);
        }
        await db.SpaceMembers.Where(m => m.SpaceId == spaceId).ExecuteDeleteAsync(ct);
        await db.SpaceBlobs.Where(b => b.SpaceId == spaceId).ExecuteDeleteAsync(ct);
        await db.SpaceKeyEpochs.Where(k => k.SpaceId == spaceId).ExecuteDeleteAsync(ct);
        // A5: invites are revoked (the dead rows are purged 30 days later),
        // staged rekeys go at once.
        DateTimeOffset? revokedAt = clock.GetUtcNow();
        await db.SpaceInvites.Where(i => i.SpaceId == spaceId && i.RevokedAt == null)
            .ExecuteUpdateAsync(u => u.SetProperty(i => i.RevokedAt, revokedAt), ct);
        await db.SpaceRekeys.Where(r => r.SpaceId == spaceId).ExecuteDeleteAsync(ct);
        space.DeletedAt = clock.GetUtcNow();
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
        batch.Add(recipients, spaceId, "deleted");
    }

    /// <summary>
    /// A8 under the space row lock: two owners transferring at once cannot
    /// both succeed, because the second one is re-checked under the lock and
    /// is no longer the owner. Group roles are re-derived in every channel.
    /// </summary>
    public async Task<SpaceRoleResponse> SetRoleAsync(Guid spaceId, Guid target, SpaceCaller caller, string? role,
        SpaceChangeBatch batch, CancellationToken ct)
    {
        if (role is not (SpaceMember.RoleOwner or SpaceMember.RoleAdmin or SpaceMember.RoleMember))
            throw new SpaceException(400, "invalid_role");
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first: the target's identity is read once, inside
        // the transaction that changes its role.
        await deviceLists.ShareListLockAsync(ct);
        target = await deviceLists.PrimaryOfAsync(target, ct);
        // A transfer changes how many spaces the target OWNS: serialized
        // with its creates and with its device deletion (identity lock
        // first, then the space row, like every other path).
        if (role == SpaceMember.RoleOwner) await channels.LockIdentitiesAsync([target], ct);
        await channels.LockSpaceAsync(spaceId, caller, ct);
        if (await RoleOr404Async(spaceId, caller.Identity, ct) != SpaceMember.RoleOwner)
            throw new SpaceException(403, "not_allowed");
        var member = await db.SpaceMembers.Include(m => m.Device)
            .SingleOrDefaultAsync(m => m.SpaceId == spaceId && m.DeviceId == target, ct)
            ?? throw new SpaceException(404, "not_a_member");
        if (member.Role == role) return new SpaceRoleResponse(target, role);
        if (member.Device.IsBot) throw new SpaceException(400, "bot_cannot_be_admin");
        if (target == caller.Identity) throw new SpaceException(409, "owner_must_transfer");

        if (role == SpaceMember.RoleOwner)
        {
            // The 20 owned spaces limit of A1 holds for a space received by
            // transfer too, or the limit is one transfer away from useless.
            if (await db.SpaceMembers.CountAsync(m => m.DeviceId == target && m.Role == SpaceMember.RoleOwner
                    && m.Space.DeletedAt == null, ct) >= ChannelMutationService.MaxOwnedSpaces)
                throw new SpaceException(409, "space_limit");
            var owner = await db.SpaceMembers.SingleAsync(m => m.SpaceId == spaceId && m.DeviceId == caller.Identity, ct);
            owner.Role = SpaceMember.RoleAdmin;
        }
        member.Role = role;
        await db.SaveChangesAsync(ct);
        // A demotion keeps the identity a member with its keys: no rekey.
        await channels.RederiveRolesAsync(spaceId, null, ct);
        await db.SaveChangesAsync(ct);
        // A demoted admin may have been the only manager of a private channel
        // it did not create (a group moved in by A13 whose creator had left):
        // the section 2 promotion runs in the same transaction, so no private
        // channel is ever left without a manager.
        await channels.EnsureManagersAsync(spaceId, ct);
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        batch.Add(await channels.SpaceIdentitiesAsync(spaceId, ct), spaceId, "members");
        batch.GroupsChangedAll(await db.Groups.Where(g => g.SpaceId == spaceId).Select(g => g.GroupId)
            .ToListAsync(ct));
        return new SpaceRoleResponse(target, role);
    }

    public async Task SetDefaultChannelAsync(Guid spaceId, SpaceCaller caller, Guid groupId, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        RequireSpaceAdmin(await RoleOr404Async(spaceId, caller.Identity, ct));
        if (!await db.Groups.AnyAsync(g => g.GroupId == groupId && g.SpaceId == spaceId
                && g.Visibility == Group.VisibilityOpen && g.ArchivedAt == null, ct))
            throw new SpaceException(409, "invalid_default_channel");
        space.DefaultChannelId = groupId;
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
        batch.Add(await channels.SpaceIdentitiesAsync(spaceId, ct), spaceId, "settings", spaceId);
    }

    // -----------------------------------------------------------------------
    // Device deletion (GDPR) and device linking capacity
    // -----------------------------------------------------------------------

    /// <summary>
    /// DELETE /devices/{id}: a sole owner must transfer or delete the space
    /// first (409 owner_must_transfer, like device_is_auditor). Checked
    /// before anything is deleted.
    /// </summary>
    /// <remarks>
    /// The caller holds the identity locks of <paramref name="deviceIds"/>
    /// (LockIdentitiesAsync) from before this check until its commit: a
    /// space creation or an ownership transfer to one of them waits, so the
    /// answer cannot go stale before the device rows are deleted.
    /// </remarks>
    public Task<bool> OwnsAnySpaceAsync(IReadOnlyCollection<Guid> deviceIds, CancellationToken ct) =>
        db.SpaceMembers.AnyAsync(m => deviceIds.Contains(m.DeviceId) && m.Role == SpaceMember.RoleOwner
            && m.Space.DeletedAt == null, ct);

    /// <summary>
    /// Runs the leave rules (A7) for every space of the deleted identities,
    /// inside the caller's transaction, before the raw-SQL device delete
    /// would cascade the rows away without manager promotion or rekey flags.
    /// The caller holds the identity locks (see OwnsAnySpaceAsync): every
    /// admission takes the same lock first, so no membership can be inserted
    /// between this snapshot and the device delete.
    /// </summary>
    public async Task LeaveAllSpacesAsync(IReadOnlyCollection<Guid> deviceIds, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        // Ordered by space id like SpaceOverDeviceLimitAsync, so two callers
        // locking several spaces always lock them in the same order.
        var memberships = await db.SpaceMembers.Where(m => deviceIds.Contains(m.DeviceId) && m.Space.DeletedAt == null)
            .OrderBy(m => m.SpaceId).Select(m => new { m.SpaceId, m.DeviceId }).ToListAsync(ct);
        foreach (var m in memberships)
        {
            var space = await channels.LockSpaceAsync(m.SpaceId, ct);
            await channels.RemoveSpaceMemberAsync(space, m.DeviceId, batch, ct);
        }
    }

    /// <summary>
    /// PUT /devices/{primaryId}/device-list: the identity would have
    /// <paramref name="newDeviceCount"/> devices. Returns the first space with
    /// a channel that would exceed the fan-out cap, or null (3.4).
    /// </summary>
    public async Task<Guid?> SpaceOverDeviceLimitAsync(Guid primaryId, int newDeviceCount, CancellationToken ct)
    {
        // Same lock protocol as every channel membership growth: the space
        // rows of the identity are locked (in id order, against deadlocks)
        // inside the caller's transaction before the counts are read. A
        // concurrent member add then either commits before this read or
        // waits for the link to commit and counts the new companions, so
        // the two cannot each fit alone and exceed the cap together.
        // The caller also holds the identity lock of primaryId, which every
        // admission takes first: a FIRST admission (no membership row to
        // find here yet) therefore commits before this read or waits and
        // counts the new device list.
        var spaceIds = await db.SpaceMembers.Where(m => m.DeviceId == primaryId).Select(m => m.SpaceId)
            .ToArrayAsync(ct);
        if (spaceIds.Length > 0)
            await db.Database.ExecuteSqlInterpolatedAsync(
                $"SELECT 1 FROM \"Spaces\" WHERE \"SpaceId\" = ANY({spaceIds}) ORDER BY \"SpaceId\" FOR UPDATE", ct);
        var channelRows = await db.GroupMembers
            .Where(m => m.DeviceId == primaryId && m.Group.SpaceId != null)
            .Select(m => new { m.GroupId, SpaceId = m.Group.SpaceId!.Value }).ToListAsync(ct);
        if (channelRows.Count == 0) return null;
        var groupIds = channelRows.Select(r => r.GroupId).ToList();
        var members = await db.GroupMembers.Where(m => groupIds.Contains(m.GroupId))
            .Select(m => new { m.GroupId, m.DeviceId }).ToListAsync(ct);
        var devices = await channels.DevicesPerIdentityAsync(members.Select(m => m.DeviceId).Distinct().ToList(), ct);
        devices[primaryId] = newDeviceCount;
        foreach (var row in channelRows)
            if (members.Where(m => m.GroupId == row.GroupId).Sum(m => devices[m.DeviceId])
                > ChannelMutationService.MaxDevicesPerChannel)
                return row.SpaceId;
        return null;
    }
}

// ---------------------------------------------------------------------------
// Wire shapes (section 3.2). Binary values are base64.
// ---------------------------------------------------------------------------

public record KeyProofRequest(string? Commitment, string? Signature);
public record CreateSpaceRequest(Guid? SpaceId, Guid? DefaultChannelId, KeyProofRequest? Key, string? State,
    string? DefaultChannelState);
public record CreateSpaceResponse(Guid SpaceId, Guid DefaultChannelId, int KeyEpoch, long MemberVersion);
public record PatchSpaceRequest(bool? MembersCanCreateChannels, bool? MembersCanInvite, string? CanvasEdit,
    bool? BotsEditCanvas);
public record AddSpaceMemberRequest(Guid? DeviceId);
public record SpaceRoleRequest(string? Role);
public record SpaceRoleResponse(Guid DeviceId, string Role);
// KeyEpoch: optional, the space epoch an OPEN channel's state was sealed under
// (409 stale_key_epoch when it moved); absent for old clients, ignored for private.
public record CreateSpaceChannelRequest(Guid? GroupId, string? Visibility, Guid[]? MemberDeviceIds, Guid[]? BotDeviceIds,
    string? State, KeyProofRequest? Key, int? KeyEpoch = null);
public record CreateSpaceChannelResponse(Guid GroupId);
public record PatchChannelRequest(bool? Archived);
public record DefaultChannelRequest(Guid? GroupId);
public record MoveGroupRequest(Guid? SpaceId, KeyProofRequest? Key, string? State);

public record KeyDto(int Epoch, string Commitment, string Signature, Guid Signer, string SignerRole);
public record BlobMetaDto(long Version, string KeyKind, int KeyEpoch, Guid UpdatedBy, string AuthorRole,
    DateTimeOffset UpdatedAt);
public record SpaceSettingsDto(bool MembersCanCreateChannels, bool MembersCanInvite, string CanvasEdit,
    bool BotsEditCanvas);
// AddedBy / InviteId (join provenance) are filled for owner and admins only (README metadata table).
public record SpaceMemberDto(Guid DeviceId, string Role, DateTimeOffset JoinedAt, string UserHandle,
    string? DisplayName, bool IsBot, Guid? AddedBy = null, Guid? InviteId = null);
public record ChannelDto(Guid GroupId, string Visibility, bool Archived, bool IsMember, int MemberCount,
    int DeviceCount, int KeyEpoch, bool RekeyPending, DateTimeOffset? RekeyPendingSince, KeyDto? Key, Guid CreatedBy,
    List<Guid> Managers, List<Guid> BotDeviceIds, BlobMetaDto? State, BlobMetaDto? Canvas, GroupTopicDto? Topic,
    DateTimeOffset? ArchivedAt);
public record SpaceBlobsDto(BlobMetaDto? State, BlobMetaDto? Canvas);
public record SpaceDto(Guid SpaceId, string Role, int KeyEpoch, bool RekeyPending, DateTimeOffset? RekeyPendingSince,
    long MemberVersion, int DeviceCount, Guid DefaultChannelId, KeyDto? Key, SpaceSettingsDto Settings,
    List<SpaceMemberDto> Members, List<ChannelDto> Channels, SpaceBlobsDto Blobs);
public record SpaceSummaryDto(Guid SpaceId, string Role, int KeyEpoch, bool RekeyPending, long MemberVersion,
    int MemberCount, Guid DefaultChannelId, long StateVersion);
