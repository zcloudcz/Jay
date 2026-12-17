// ---------------------------------------------------------------------------
// SpaceEndpoints.cs - spaces, members, channels, capabilities (A1-A13, A20, A21)
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md
// section 3.2. All routes: auth, rate policy "api", JSON, errors {error, code}.
// 404 space_not_found = unknown, deleted or not a member (no existence oracle).
// Invites, blobs and the staged rekey (A14-A19, S05): SpaceEndpoints.Keys.cs.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using Regex = System.Text.RegularExpressions.Regex;
using GeneratedRegexAttribute = System.Text.RegularExpressions.GeneratedRegexAttribute;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;

namespace CallType.Api.Endpoints;

public static partial class SpaceEndpoints
{
    public static WebApplication MapSpaceEndpoints(this WebApplication app)
    {
        app.MapPost("/spaces", CreateSpace).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/spaces", ListSpaces).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/spaces/{spaceId:guid}", GetSpace).RequireAuthorization().RequireRateLimiting("api");
        app.MapPatch("/spaces/{spaceId:guid}", PatchSpace).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/spaces/{spaceId:guid}", DeleteSpace).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/spaces/{spaceId:guid}/members", AddMember).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/spaces/{spaceId:guid}/members/{deviceId:guid}", RemoveMember).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/spaces/{spaceId:guid}/members/{deviceId:guid}/role", SetRole).RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/spaces/{spaceId:guid}/channels", CreateChannel).RequireAuthorization().RequireRateLimiting("api");
        app.MapPatch("/spaces/{spaceId:guid}/channels/{groupId:guid}", PatchChannel).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/spaces/{spaceId:guid}/channels/{groupId:guid}", DeleteChannel).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/spaces/{spaceId:guid}/default-channel", SetDefaultChannel).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/groups/{groupId:guid}/space", MoveGroup).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/devices/{deviceId:guid}/capabilities", PutCapabilities).RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/devices/capabilities/query", QueryCapabilities).RequireAuthorization().RequireRateLimiting("api");
        MapSpaceKeyEndpoints(app);
        return app;
    }

    /// <summary>
    /// Runs a space operation: a SpaceException becomes its {error, code}
    /// response (the transaction was disposed without a commit, so nothing
    /// was written); on success the collected hub events go out.
    /// </summary>
    private static async Task<IResult> RunAsync(ChannelMutationService channels,
        Func<SpaceChangeBatch, Task<IResult>> action)
    {
        var batch = new SpaceChangeBatch();
        IResult result;
        try { result = await action(batch); }
        catch (SpaceException ex) { return ex.ToResult(); }
        await channels.PublishAsync(batch);
        return result;
    }

    // ----- A1-A5 -----

    private static Task<IResult> CreateSpace(CreateSpaceRequest request, ClaimsPrincipal user, SpaceService spaces,
        ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            var caller = await spaces.CallerAsync(user, ct);
            var created = await spaces.CreateAsync(caller, request, batch, ct);
            return Results.Created($"/spaces/{created.SpaceId}", created);
        });

    private static Task<IResult> ListSpaces(ClaimsPrincipal user, SpaceService spaces, ChannelMutationService channels,
        CancellationToken ct) =>
        RunAsync(channels, async _ => Results.Ok(await spaces.ListAsync(await spaces.CallerAsync(user, ct), ct)));

    private static Task<IResult> GetSpace(Guid spaceId, ClaimsPrincipal user, SpaceService spaces,
        ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ => Results.Ok(await spaces.GetAsync(spaceId, await spaces.CallerAsync(user, ct), ct)));

    private static Task<IResult> PatchSpace(Guid spaceId, PatchSpaceRequest request, ClaimsPrincipal user,
        SpaceService spaces, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async batch => Results.Ok(
            await spaces.PatchSettingsAsync(spaceId, await spaces.CallerAsync(user, ct), request, batch, ct)));

    private static Task<IResult> DeleteSpace(Guid spaceId, ClaimsPrincipal user, SpaceService spaces,
        ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            await spaces.DeleteAsync(spaceId, await spaces.CallerAsync(user, ct), batch, ct);
            return Results.NoContent();
        });

    // ----- A6-A8 -----

    /// <summary>A6: owner or admin adds an identity (a companion id is resolved to its primary).</summary>
    private static Task<IResult> AddMember(Guid spaceId, AddSpaceMemberRequest request, ClaimsPrincipal user,
        SpaceService spaces, ChannelMutationService channels, AppDbContext db, DeviceListService deviceLists,
        CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            var caller = await spaces.CallerAsync(user, ct);
            if (request.DeviceId is not { } requested || requested == Guid.Empty)
                throw new SpaceException(400, "device_not_found");
            var target = await deviceLists.PrimaryOfAsync(requested, ct);
            var isBot = await db.Devices.Where(d => d.DeviceId == target).Select(d => (bool?)d.IsBot)
                .SingleOrDefaultAsync(ct) ?? throw new SpaceException(400, "device_not_found");
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            // Identity fence first (ChannelMutationService.ShareListLockAsync).
            await channels.ShareListLockAsync(ct);
            // Identity lock first (see LockIdentitiesAsync), then the facts
            // read before it are read again: the device may have been
            // linked as a companion or deleted while this request waited.
            await channels.LockIdentitiesAsync([requested, target], ct);
            if (await deviceLists.PrimaryOfAsync(requested, ct) != target
                || !await db.Devices.AnyAsync(d => d.DeviceId == target, ct))
                throw new SpaceException(400, "device_not_found");
            var space = await channels.LockSpaceAsync(spaceId, caller, ct);
            SpaceService.RequireSpaceAdmin(await spaces.RoleOr404Async(spaceId, caller.Identity, ct));
            var member = await channels.AddSpaceMemberAsync(space, target, isBot, caller.Identity, null, batch, ct);
            await tx.CommitAsync(ct);
            return Results.Ok(new SpaceRoleResponse(member.DeviceId, member.Role));
        });

    /// <summary>
    /// A7: leave (self) or removal (owner, or an admin removing a plain
    /// member; an admin cannot remove the owner or another admin).
    /// </summary>
    private static Task<IResult> RemoveMember(Guid spaceId, Guid deviceId, ClaimsPrincipal user, SpaceService spaces,
        ChannelMutationService channels, AppDbContext db, DeviceListService deviceLists, CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            // Identity fence first (DeviceListService.ShareListLockAsync):
            // the target's identity is read inside the transaction that
            // removes it, and no device-list write can move the named
            // device to another identity in between.
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            await deviceLists.ShareListLockAsync(ct);
            var caller = await spaces.CallerAsync(user, ct);
            var target = await deviceLists.PrimaryOfAsync(deviceId, ct);
            var space = await channels.LockSpaceAsync(spaceId, caller, ct);
            var callerRole = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
            if (target != caller.Identity)
            {
                SpaceService.RequireSpaceAdmin(callerRole);
                var targetRole = await channels.SpaceRoleAsync(spaceId, target, ct)
                    ?? throw new SpaceException(404, "not_a_member");
                if (callerRole == SpaceMember.RoleAdmin && targetRole != SpaceMember.RoleMember)
                    throw new SpaceException(403, "not_allowed");
            }
            await channels.RemoveSpaceMemberAsync(space, target, batch, ct);
            await tx.CommitAsync(ct);
            return Results.NoContent();
        });

    private static Task<IResult> SetRole(Guid spaceId, Guid deviceId, SpaceRoleRequest request, ClaimsPrincipal user,
        SpaceService spaces, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async batch => Results.Ok(
            await spaces.SetRoleAsync(spaceId, deviceId, await spaces.CallerAsync(user, ct), request.Role, batch, ct)));

    // ----- A9-A12 -----

    /// <summary>
    /// A9: open = every human member plus the listed bots; private = the
    /// caller plus the listed members. The sealed name blob (and the key
    /// commitment of a private channel) are stored in the same transaction.
    /// </summary>
    private static Task<IResult> CreateChannel(Guid spaceId, CreateSpaceChannelRequest request, ClaimsPrincipal user,
        SpaceService spaces, ChannelMutationService channels, AppDbContext db, DeviceListService deviceLists,
        CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            var caller = await spaces.CallerAsync(user, ct);
            if (request.GroupId is not { } groupId || groupId == Guid.Empty)
                throw new SpaceException(400, "invalid_request");
            if (request.Visibility is not (Group.VisibilityOpen or Group.VisibilityPrivate))
                throw new SpaceException(400, "invalid_visibility");
            var isPrivate = request.Visibility == Group.VisibilityPrivate;
            var state = SpaceService.ParseBlob(request.State, SpaceBlob.KindState);
            (byte[], byte[])? key = isPrivate ? SpaceService.ParseKey(request.Key) : null;
            // A bot member may create a channel, but never adds other bots
            // (section 2). Early answer only: the binding check runs on the
            // resolved identities in ChannelMutationService (memberDeviceIds
            // may name a bot too).
            if (caller.IsBot && (request.BotDeviceIds?.Length ?? 0) > 0)
                throw new SpaceException(403, "not_allowed");
            var listed = (request.MemberDeviceIds ?? []).Concat(request.BotDeviceIds ?? []).Distinct().ToList();
            if (listed.Count > ChannelMutationService.MaxMembers) throw new SpaceException(409, "space_full");
            var primaries = await deviceLists.PrimariesOfManyAsync(listed, ct);
            var identities = listed.Select(id => primaries[id]).Distinct().ToList();

            await using var tx = await db.Database.BeginTransactionAsync(ct);
            // Identity fence first (ChannelMutationService.ShareListLockAsync).
            await channels.ShareListLockAsync(ct);
            var space = await channels.LockSpaceAsync(spaceId, caller, ct);
            var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
            if (!ChannelMutationService.IsSpaceAdmin(role) && !space.MembersCanCreateChannels)
                throw new SpaceException(403, "not_allowed");
            var group = await channels.CreateChannelAsync(space, caller.Identity, caller.Device, role, groupId, request.Visibility,
                identities, state, key, batch, ct, request.KeyEpoch);
            await tx.CommitAsync(ct);
            return Results.Created($"/groups/{group.GroupId}", new CreateSpaceChannelResponse(group.GroupId));
        });

    /// <summary>
    /// The channel of the space for a manage action, or 404. A private
    /// channel the caller may not list answers like a missing one.
    /// </summary>
    private static async Task<(Space Space, Group Group, string Role)> ManagedChannelAsync(Guid spaceId, Guid groupId,
        SpaceCaller caller, SpaceService spaces, ChannelMutationService channels, AppDbContext db, CancellationToken ct)
    {
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var group = await db.Groups.SingleOrDefaultAsync(g => g.GroupId == groupId && g.SpaceId == spaceId, ct)
            ?? throw new SpaceException(404, "channel_not_found");
        var isMember = await db.GroupMembers.AnyAsync(m => m.GroupId == groupId && m.DeviceId == caller.Identity, ct);
        if (group.Visibility == Group.VisibilityPrivate && !isMember && !ChannelMutationService.IsSpaceAdmin(role))
            throw new SpaceException(404, "channel_not_found");
        if (!await channels.CanManageChannelAsync(group, caller.Identity, role, ct))
            throw new SpaceException(403, "not_allowed");
        return (space, group, role);
    }

    private static Task<IResult> PatchChannel(Guid spaceId, Guid groupId, PatchChannelRequest request,
        ClaimsPrincipal user, SpaceService spaces, ChannelMutationService channels, AppDbContext db,
        CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            var caller = await spaces.CallerAsync(user, ct);
            if (request.Archived is not { } archived) throw new SpaceException(400, "invalid_request");
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            // Identity fence first (ChannelMutationService.ShareListLockAsync).
            await channels.ShareListLockAsync(ct);
            var (space, group, _) = await ManagedChannelAsync(spaceId, groupId, caller, spaces, channels, db, ct);
            await channels.SetArchivedAsync(space, group, archived, batch, ct);
            await tx.CommitAsync(ct);
            return Results.Ok(await spaces.ChannelDtoAsync(spaceId, groupId, caller.Identity, ct));
        });

    private static Task<IResult> DeleteChannel(Guid spaceId, Guid groupId, ClaimsPrincipal user, SpaceService spaces,
        ChannelMutationService channels, AppDbContext db, CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            var caller = await spaces.CallerAsync(user, ct);
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            // Identity fence first (ChannelMutationService.ShareListLockAsync).
            await channels.ShareListLockAsync(ct);
            var (space, group, _) = await ManagedChannelAsync(spaceId, groupId, caller, spaces, channels, db, ct);
            await channels.DeleteChannelAsync(space, group, batch, ct);
            await tx.CommitAsync(ct);
            return Results.NoContent();
        });

    private static Task<IResult> SetDefaultChannel(Guid spaceId, DefaultChannelRequest request, ClaimsPrincipal user,
        SpaceService spaces, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            if (request.GroupId is not { } groupId) throw new SpaceException(400, "invalid_request");
            await spaces.SetDefaultChannelAsync(spaceId, await spaces.CallerAsync(user, ct), groupId, batch, ct);
            return Results.Ok(new { spaceId, defaultChannelId = groupId });
        });

    // ----- A13 -----

    /// <summary>
    /// A13: a standalone group becomes a private channel. Caller: admin of
    /// the group (its identity's member row) AND owner or admin of the space.
    /// </summary>
    private static Task<IResult> MoveGroup(Guid groupId, MoveGroupRequest request, ClaimsPrincipal user,
        SpaceService spaces, ChannelMutationService channels, AppDbContext db, CancellationToken ct) =>
        RunAsync(channels, async batch =>
        {
            var caller = await spaces.CallerAsync(user, ct);
            if (request.SpaceId is not { } spaceId) throw new SpaceException(400, "invalid_request");
            var key = SpaceService.ParseKey(request.Key);
            var state = SpaceService.ParseBlob(request.State, SpaceBlob.KindState);
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            // Identity fence first (ChannelMutationService.ShareListLockAsync).
            await channels.ShareListLockAsync(ct);
            var space = await channels.LockSpaceAsync(spaceId, caller, ct);
            var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
            await db.Database.ExecuteSqlInterpolatedAsync(
                $"SELECT 1 FROM \"Groups\" WHERE \"GroupId\" = {groupId} FOR UPDATE", ct);
            var group = await db.Groups.SingleOrDefaultAsync(g => g.GroupId == groupId, ct)
                ?? throw new SpaceException(404, "group_not_found");
            // The group admin is the IDENTITY (any of its devices asks); the
            // device itself also counts for a row from before 1.5.0, which
            // the move then refuses as non_primary_members anyway.
            if (!await db.GroupMembers.AnyAsync(m => m.GroupId == groupId
                    && (m.DeviceId == caller.Identity || m.DeviceId == caller.Device) && m.Role == "admin", ct))
                throw new SpaceException(403, "not_allowed");
            SpaceService.RequireSpaceAdmin(role);
            await channels.MoveGroupIntoSpaceAsync(space, group, caller.Device, role, state, key, batch, ct);
            await tx.CommitAsync(ct);
            return Results.Ok(await spaces.ChannelDtoAsync(spaceId, groupId, caller.Identity, ct));
        });

    // ----- A20, A21 capabilities -----

    [GeneratedRegex("^[a-z0-9_.-]{1,24}$")]
    private static partial Regex CapabilityPattern();

    /// <summary>
    /// A20: self only (a companion publishes its own). The FULL current list,
    /// sent at every app start, so a downgraded app withdraws what it lost.
    /// </summary>
    private static async Task<IResult> PutCapabilities(Guid deviceId, CapabilitiesRequest request, ClaimsPrincipal user,
        AppDbContext db, CancellationToken ct)
    {
        if (AccountEndpoints.CallerDeviceId(user) != deviceId) return Results.Forbid();
        var list = request.Capabilities;
        if (list is null || list.Count > 16 || list.Any(c => c is null || !CapabilityPattern().IsMatch(c)))
            return new SpaceException(400, "invalid_capabilities").ToResult();
        var device = await db.Devices.SingleOrDefaultAsync(d => d.DeviceId == deviceId, ct);
        if (device is null) return Results.NotFound();
        device.Capabilities = list.Distinct().ToList();
        await db.SaveChangesAsync(ct);
        return Results.NoContent();
    }

    /// <summary>
    /// A21: capabilities of up to 256 devices (the fan-out cap). Unknown ids
    /// are omitted; a known device that never published gets []. Senders
    /// cache the answer for at most 10 minutes.
    /// </summary>
    private static async Task<IResult> QueryCapabilities(CapabilitiesQueryRequest request, AppDbContext db,
        CancellationToken ct)
    {
        var ids = request.DeviceIds?.Distinct().ToList();
        if (ids is null || ids.Count > 256)
            return new SpaceException(400, "invalid_request").ToResult();
        var rows = await db.Devices.AsNoTracking().Where(d => ids.Contains(d.DeviceId))
            .Select(d => new { d.DeviceId, d.Capabilities }).ToListAsync(ct);
        return Results.Ok(rows.ToDictionary(r => r.DeviceId.ToString(), r => r.Capabilities ?? []));
    }
}

public record CapabilitiesRequest(List<string>? Capabilities);
public record CapabilitiesQueryRequest(List<Guid>? DeviceIds);
