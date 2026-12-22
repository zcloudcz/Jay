using System.Security.Claims;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Storage;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Configuration;
using CallType.Api.Data;
using CallType.Api.Hubs;
using CallType.Api.Models;
using CallType.Api.Services;
using CallType.Audit.Infrastructure;

namespace CallType.Api.Endpoints;

public static class GroupEndpoints
{
    public static WebApplication MapGroupEndpoints(this WebApplication app)
    {
        app.MapGet("/groups", ListGroups).RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/groups", CreateGroup).RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/groups/business", CreateBusinessGroup).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/groups/{groupId:guid}", GetGroup).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/groups/{groupId:guid}/members", ListMembers).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/groups/{groupId:guid}/members", AddMember).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/groups/{groupId:guid}/members/{deviceId:guid}", RemoveMember).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/groups/{groupId:guid}/bot-talk", PutBotTalk).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/groups/{groupId:guid}/members/{deviceId:guid}/role", PutMemberRole).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/groups/{groupId:guid}/topic", PutTopic).RequireAuthorization().RequireRateLimiting("api");
        return app;
    }

    // -----------------------------------------------------------------------
    // Device cap of an ORDINARY group (review 11 of 1.5.0)
    // -----------------------------------------------------------------------
    // The hub refuses a fan-out to more than 256 devices
    // (fanout_too_many_devices), and a group over it cannot be written to by
    // anybody. Channels of a space enforce the cap where the number grows
    // (arch-spaces-channels.md 3.4); ordinary groups only had the 100 MEMBER
    // limit, so identities with several devices could pass it. Since 1.5.0 a
    // link also moves group rows to the identity, which makes one device
    // count as all devices of that identity. Same rule as for channels now:
    // create, add and link answer 409 `group_device_limit` (+ `groupId` when
    // there is one). Business groups are not counted: they stay on the
    // primary-only send path.

    private static IResult DeviceLimit(Guid? groupId) =>
        Results.Json(new { error = "group_device_limit", code = "group_device_limit", groupId },
            statusCode: StatusCodes.Status409Conflict);

    /// <summary>True when the devices of these member ids exceed the fan-out cap.</summary>
    private static async Task<bool> OverDeviceLimitAsync(HttpContext http, IReadOnlyCollection<Guid> members,
        CancellationToken ct)
    {
        var channels = http.RequestServices.GetRequiredService<ChannelMutationService>();
        return (await channels.DevicesPerIdentityAsync(members, ct)).Values.Sum()
            > ChannelMutationService.MaxDevicesPerChannel;
    }

    /// <summary>
    /// PUT device-list: the first ordinary group that would exceed the cap
    /// once <paramref name="newCompanions"/> are devices of
    /// <paramref name="primaryId"/> (which then has
    /// <paramref name="newDeviceCount"/> devices), or null. Counts the
    /// groups the identity is in AND those whose rows the link moves to it
    /// (DeviceListEndpoints.MoveGroupRowsToIdentityAsync), with the member
    /// sets as they are after the move. The caller holds the list write
    /// lock exclusively and every group mutation takes it shared first, so
    /// no member can be added between this read and the commit.
    /// </summary>
    internal static async Task<Guid?> GroupOverDeviceLimitAfterLinkAsync(AppDbContext db,
        ChannelMutationService channels, Guid primaryId, IReadOnlyCollection<Guid> newCompanions, int newDeviceCount,
        CancellationToken ct)
    {
        var groupIds = await db.GroupMembers
            .Where(m => (m.DeviceId == primaryId || newCompanions.Contains(m.DeviceId))
                && m.Group.SpaceId == null && m.Group.OrganizationId == null)
            .Select(m => m.GroupId).Distinct().ToListAsync(ct);
        if (groupIds.Count == 0) return null;
        var rows = await db.GroupMembers.Where(m => groupIds.Contains(m.GroupId))
            .Select(m => new { m.GroupId, m.DeviceId }).ToListAsync(ct);
        var devices = await channels.DevicesPerIdentityAsync(
            rows.Select(r => r.DeviceId).Append(primaryId).Distinct().ToList(), ct);
        devices[primaryId] = newDeviceCount;
        // Ordered: the same request names the same group every time.
        foreach (var groupId in groupIds.OrderBy(id => id))
        {
            var after = rows.Where(r => r.GroupId == groupId && !newCompanions.Contains(r.DeviceId))
                .Select(r => r.DeviceId).Append(primaryId).Distinct();
            if (after.Sum(id => devices[id]) > ChannelMutationService.MaxDevicesPerChannel) return groupId;
        }
        return null;
    }

    /// <summary>
    /// An ordinary group that linking <paramref name="newCompanions"/> to
    /// <paramref name="primaryId"/> would make the identity a member of
    /// although the organization policy forbids it (review 12), or null.
    ///
    /// WHY: the link moves the member rows of a device to its new
    /// identity (DeviceListEndpoints.MoveGroupRowsToIdentityAsync). The
    /// device was admitted as a standalone identity, which is enrolled
    /// nowhere; its new identity may be enrolled in an organization that
    /// requires business conversations with somebody already in the
    /// group. Creating a group with that person, or being added to one,
    /// is refused for the identity (CreateGroup, AddMember), so the link
    /// must not be a third way in. The sends would be refused by the hub
    /// anyway (its policy check per member), which is exactly why the
    /// membership must not come to exist: the group would be listed and
    /// dead for the identity.
    ///
    /// Only groups where the identity has no row yet: where it has one
    /// it was admitted before, and the move adds nobody. Decided with the
    /// uncached batch rule of space admissions (AnyRefusedAsync: the
    /// entering identity against everyone present), under the list write
    /// lock the caller holds exclusively, so the identities are the ones
    /// the lock holds still; the new list is not saved yet, so the other
    /// members resolve as they are now.
    /// </summary>
    internal static async Task<Guid?> GroupRefusedByPolicyAfterLinkAsync(AppDbContext db,
        OrgCommunicationPolicy policy, Guid primaryId, IReadOnlyCollection<Guid> newCompanions, CancellationToken ct)
    {
        // The same rows the move takes.
        var moving = await db.GroupMembers
            .Where(m => newCompanions.Contains(m.DeviceId) && m.Group.SpaceId == null
                && m.Group.OrganizationId == null && m.Role != "auditor")
            .Select(m => m.GroupId).Distinct().ToListAsync(ct);
        if (moving.Count == 0) return null;
        var already = await db.GroupMembers.Where(m => m.DeviceId == primaryId && moving.Contains(m.GroupId))
            .Select(m => m.GroupId).ToListAsync(ct);
        var entered = moving.Except(already).ToList();
        if (entered.Count == 0) return null;
        var present = (await db.GroupMembers
                .Where(m => entered.Contains(m.GroupId) && !newCompanions.Contains(m.DeviceId))
                .Select(m => new { m.GroupId, m.DeviceId }).ToListAsync(ct))
            .ToLookup(m => m.GroupId, m => m.DeviceId);
        Guid[] entering = [primaryId];
        // One answer for all groups first: the common case is "no", and
        // it must not cost a policy lookup per group of the device.
        if (!await policy.AnyRefusedAsync(entering, present.SelectMany(g => g).Distinct().ToList(), ct)) return null;
        // Ordered: the same request names the same group every time.
        foreach (var groupId in entered.OrderBy(id => id))
            if (await policy.AnyRefusedAsync(entering, present[groupId].ToList(), ct)) return groupId;
        return null;
    }

    private static Guid Caller(ClaimsPrincipal user) => Guid.TryParse(
        user.FindFirstValue(ClaimTypes.NameIdentifier) ?? user.FindFirstValue("sub"), out var id) ? id : Guid.Empty;

    private static async Task<IResult> CreateGroup(CreateGroupRequest request, ClaimsPrincipal user,
        AppDbContext db, HttpContext http, DeviceListService deviceLists, CancellationToken ct)
    {
        if (Caller(user) == Guid.Empty) return Results.Unauthorized();
        // Identity based (owner decision 2026-12-17, spec
        // 2026-12-17-any-device-management C1): any device of an identity
        // creates the group, and the member row is the IDENTITY (primary id).
        // A row for the companion itself would hide the group from the rest
        // of its identity, which is why companions used to be refused here.
        // Under the identity fence: creator and listed members are mapped
        // to their identities by ONE consistent view of the device lists.
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        await deviceLists.ShareListLockAsync(ct);
        var creator = await deviceLists.PrimaryOfAsync(Caller(user), ct);
        var requested = (request.MemberDeviceIds ?? []).Append(creator).Distinct().ToArray();
        if (requested.Length > 100 || requested.Contains(Guid.Empty))
            return Results.BadRequest(new { error = "Groups support up to 100 valid devices." });
        if (await db.Devices.CountAsync(d => requested.Contains(d.DeviceId), ct) != requested.Length)
            return Results.BadRequest(new { error = "Device not found." });
        // Same rule for the listed members: a companion id means its identity.
        var primaries = await deviceLists.PrimariesOfManyAsync(requested, ct);
        var members = requested.Select(id => primaries[id]).Distinct().ToArray();

        // P1: this is an anonymous group — creator vs each new member.
        var communicationPolicy = http.RequestServices.GetRequiredService<OrgCommunicationPolicy>();
        foreach (var member in members.Where(id => id != creator))
            // Uncached: identities resolved under the fence (see AddMember).
            if (!await communicationPolicy.IsAllowedBetweenIdentitiesAsync(creator, member, ct))
                return Results.Json(new { error = "business_conversation_required", code = "business_conversation_required" }, statusCode: 409);
        if (await OverDeviceLimitAsync(http, members, ct))
            return DeviceLimit(null);

        var now = DateTimeOffset.UtcNow;
        var group = new Group { GroupId = Guid.NewGuid(), CreatedBy = creator, CreatedAt = now };
        db.Groups.Add(group);
        db.GroupMembers.AddRange(members.Select(device => new GroupMember {
            GroupId = group.GroupId, DeviceId = device,
            Role = device == creator ? "admin" : "member", JoinedAt = now
        }));
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
        return Results.Created($"/groups/{group.GroupId}", new CreateGroupResponse(group.GroupId));
    }

    /// <summary>
    /// Business group creation (plan §1, KB1): a separate endpoint rather than
    /// an optional field on the existing request, so the anonymous /groups
    /// path (by far the common case) stays untouched and this one can enforce
    /// its own auditor/enrollment rules without an if-branch in the middle of
    /// it. A business 1:1 is the same call with one other member.
    /// </summary>
    private static async Task<IResult> CreateBusinessGroup(CreateBusinessGroupRequest request, ClaimsPrincipal user,
        HttpContext http, BusinessModeOptions businessMode, CancellationToken ct)
    {
        if (!businessMode.Enabled) return Results.Json(new { error = "business_mode_disabled" }, statusCode: 503);
        var creator = Caller(user);
        if (creator == Guid.Empty) return Results.Unauthorized();

        var service = http.RequestServices.GetRequiredService<BusinessGroupService>();
        var result = await service.CreateAsync(request.OrganizationId, creator, request.MemberDeviceIds ?? [], ct);
        if (!result.Success)
            return result.ErrorCode switch
            {
                "auditor_not_configured" => Results.Conflict(new { error = result.ErrorCode }),
                "not_enrolled" => Results.Forbid(),
                "auditor_unavailable" => Results.Json(new { error = result.ErrorCode, code = "auditor_unavailable" }, statusCode: 503),
                _ => Results.BadRequest(new { error = result.ErrorCode })
            };
        return Results.Created($"/groups/{result.GroupId}", new CreateGroupResponse(result.GroupId));
    }

    /// <summary>
    /// [caller] is an exact member id: the IDENTITY for the read-only
    /// endpoints (a companion reads the groups of its primary) or the member
    /// that leaves. Management goes through <see cref="AuthorizeIdentityAsync"/>.
    /// </summary>
    internal static async Task<IResult?> Authorize(Guid groupId, Guid caller,
        AppDbContext db, bool admin, CancellationToken ct)
    {
        if (!await db.Groups.AnyAsync(g => g.GroupId == groupId, ct)) return Results.NotFound();
        var role = await db.GroupMembers.Where(m => m.GroupId == groupId && m.DeviceId == caller)
            .Select(m => m.Role).SingleOrDefaultAsync(ct);
        return role == null || (admin && role != "admin") ? Results.Forbid() : null;
    }

    /// <summary>
    /// The management gate (spec 2026-12-17-any-device-management C1): the
    /// caller DEVICE acts for its identity, so every linked device of an
    /// admin is an admin. The role check itself is unchanged.
    ///
    /// WHY only the identity's row counts (review 8): a row that names the
    /// calling device itself used to authorize too, for a device that was
    /// a member before it was linked. That was a second source of rights
    /// next to the identity: demoting the identity left the device an
    /// admin. Such rows no longer exist: linking moves them to the identity
    /// (DeviceListEndpoints.MoveGroupRowsToIdentityAsync) and the migration
    /// MoveCompanionGroupRowsToIdentity did the same for stored data.
    ///
    /// WHY the identity is a parameter: the caller resolves it ONCE, under
    /// the identity fence (DeviceListService.ShareListLockAsync), and uses
    /// that same value for everything else it decides or records. A lookup
    /// in here would be a second answer to "who is this device".
    /// </summary>
    internal static async Task<IResult?> AuthorizeIdentityAsync(Guid groupId, Guid identity,
        AppDbContext db, bool admin, CancellationToken ct)
    {
        if (!await db.Groups.AnyAsync(g => g.GroupId == groupId, ct)) return Results.NotFound();
        var role = await db.GroupMembers.Where(m => m.GroupId == groupId && m.DeviceId == identity)
            .Select(m => m.Role).SingleOrDefaultAsync(ct);
        return role == null || (admin && role != "admin") ? Results.Forbid() : null;
    }

    /// <summary>Discover current standalone memberships without chat history.</summary>
    private static async Task<IResult> ListGroups(ClaimsPrincipal user, HttpContext http,
        AppDbContext db, DeviceListService deviceLists, CancellationToken ct)
    {
        // Discovery cannot depend on local chat history or a delivered hub event.
        // Return only our identity's standalone memberships, never other rosters.
        var identity = await deviceLists.PrimaryOfAsync(Caller(user), ct);
        var ids = await db.GroupMembers.AsNoTracking()
            .Where(m => m.DeviceId == identity && m.Group.SpaceId == null)
            .Select(m => m.GroupId).Distinct().OrderBy(id => id).ToListAsync(ct);
        http.Response.Headers.CacheControl = "no-store";
        return Results.Ok(ids);
    }

    /// <summary>
    /// GET /groups/{id}: business metadata for the KB1 banner. The client
    /// must show "archived by <organization>" and the auditor tile without a
    /// per-member round trip, so the organization name (which lives in the
    /// audit DB) is resolved here once. Anonymous groups return nulls.
    /// </summary>
    private static async Task<IResult> GetGroup(Guid groupId, ClaimsPrincipal user,
        AppDbContext db, HttpContext http, BusinessModeOptions businessMode, DeviceListService deviceLists,
        ConversationMuteService mutes, CancellationToken ct)
    {
        var caller = Caller(user);
        var denial = await Authorize(groupId, await deviceLists.PrimaryOfAsync(caller, ct), db, false, ct);
        if (denial != null) return denial;
        var group = await db.Groups.AsNoTracking().Where(g => g.GroupId == groupId)
            .Select(g => new { g.OrganizationId, g.BotTalk, g.TopicVersion, g.TopicUpdatedBy, g.TopicUpdatedAt,
                g.SpaceId, g.Visibility, g.ArchivedAt })
            .SingleAsync(ct);
        // Spaces (arch 3.2): additive, null for a standalone group.
        var space = group.SpaceId is { } spaceId
            ? new ChannelSpaceDto(spaceId, group.Visibility ?? Group.VisibilityPrivate, group.ArchivedAt is not null)
            : null;
        var organizationId = group.OrganizationId;
        var botTalk = await BotTalkDtoAsync(groupId, group.BotTalk, db, ct);
        var topic = TopicDto(group.TopicVersion, group.TopicUpdatedBy, group.TopicUpdatedAt);
        // Mutes are per DEVICE: a companion reading its identity's group gets
        // its own mute, not the primary's.
        var myMute = await mutes.GetAsync(caller, groupId, null, ct);
        if (organizationId is null || !businessMode.Enabled)
            return Results.Ok(new GroupInfoDto(groupId, null, null, null, botTalk, myMute, topic, space));
        var auditorDeviceId = await db.GroupMembers
            .Where(m => m.GroupId == groupId && m.Role == "auditor")
            .Select(m => (Guid?)m.DeviceId).SingleOrDefaultAsync(ct);
        var auditDb = http.RequestServices.GetRequiredService<AuditDbContext>();
        var organizationName = await auditDb.Organizations.AsNoTracking()
            .Where(o => o.OrganizationId == organizationId).Select(o => o.Name).SingleOrDefaultAsync(ct);
        return Results.Ok(new GroupInfoDto(groupId, organizationId, organizationName, auditorDeviceId, botTalk, myMute, topic, space));
    }

    /// <summary>
    /// Contract shape of the setting. The allowed list is intersected with
    /// the current bot members on read: RemoveMember prunes it, but a device
    /// deleted through PrivacyEndpoints (raw SQL, cascade) or an enrollment
    /// revocation path may leave a stale id behind, and bots must never see
    /// a non-member as allowed. One query, and only when the list is non-empty.
    /// </summary>
    private static async Task<BotTalkDto> BotTalkDtoAsync(Guid groupId, GroupBotTalk botTalk,
        AppDbContext db, CancellationToken ct)
    {
        var allowed = botTalk.AllowedBotDeviceIds;
        if (allowed.Count > 0)
        {
            var current = await db.GroupMembers
                .Where(m => m.GroupId == groupId && allowed.Contains(m.DeviceId) && m.Device.IsBot)
                .Select(m => m.DeviceId).ToListAsync(ct);
            allowed = allowed.Where(current.Contains).ToList();
        }
        return BotTalkDto.From(botTalk, allowed);
    }

    /// <summary>Null when no topic was ever recorded (the contract's "never set").</summary>
    private static GroupTopicDto? TopicDto(long? version, Guid? updatedBy, DateTimeOffset? updatedAt) =>
        version is { } v && updatedBy is { } by ? new GroupTopicDto(v, by, updatedAt) : null;

    private static IResult InvalidBotTalk(string error, string detail) => Results.Problem(
        title: "Invalid bot talk setting", detail: detail, statusCode: StatusCodes.Status400BadRequest,
        // "error" mirrors the {error} field of the other group endpoints so
        // clients can branch on one machine-readable code everywhere.
        extensions: new Dictionary<string, object?> { ["error"] = error });

    /// <summary>
    /// PUT /groups/{id}/bot-talk - admin only, the exact gate AddMember and
    /// RemoveMember use (404 unknown group, 403 non-member or non-admin;
    /// any device of an admin identity passes). Omitted numbers keep their current value, so a
    /// client that only flips the mode cannot reset the limits by accident.
    /// </summary>
    private static async Task<IResult> PutBotTalk(Guid groupId, BotTalkRequest request, ClaimsPrincipal user,
        AppDbContext db, DeviceListService deviceLists, IHubContext<MessengerHub> hub, GroupCallService groupCalls, TimeProvider clock,
        CancellationToken ct)
    {
        // One resolution under the identity fence: the identity that is
        // authorized is the one recorded as UpdatedBy (it names the
        // identity, like every other "who" of a group). Under the role
        // lock, so the caller is still an admin when the settings change.
        await using var tx = await BeginAdminWriteAsync(groupId, db, deviceLists, ct);
        var caller = await deviceLists.PrimaryOfAsync(Caller(user), ct);
        var denial = await AuthorizeIdentityAsync(groupId, caller, db, true, ct);
        if (denial != null) return denial;

        if (request.Mode is null || !GroupBotTalk.Modes.Contains(request.Mode))
            return InvalidBotTalk("invalid_mode", "mode must be one of: off, all, selected.");
        if (request.MaxBotTurns is { } turns && (turns < GroupBotTalk.MinMaxBotTurns || turns > GroupBotTalk.MaxMaxBotTurns))
            return InvalidBotTalk("invalid_max_bot_turns",
                $"maxBotTurns must be between {GroupBotTalk.MinMaxBotTurns} and {GroupBotTalk.MaxMaxBotTurns}.");
        if (request.PauseMinutes is { } pause && (pause < GroupBotTalk.MinPauseMinutes || pause > GroupBotTalk.MaxPauseMinutes))
            return InvalidBotTalk("invalid_pause_minutes",
                $"pauseMinutes must be between {GroupBotTalk.MinPauseMinutes} and {GroupBotTalk.MaxPauseMinutes}.");

        var ids = (request.AllowedBotDeviceIds ?? []).Distinct().ToList();
        if (ids.Count > 0)
        {
            // ONE query for the whole list. The auditor is excluded explicitly
            // (design: "the auditor member is never a bot participant") even if
            // its device happens to be registered as a bot.
            var validBots = await db.GroupMembers
                .Where(m => m.GroupId == groupId && ids.Contains(m.DeviceId) && m.Role != "auditor" && m.Device.IsBot)
                .Select(m => m.DeviceId).ToListAsync(ct);
            var invalid = ids.Except(validBots).ToList();
            if (invalid.Count > 0)
                return InvalidBotTalk("not_a_bot_member",
                    "allowedBotDeviceIds must be current bot members of the group: " + string.Join(",", invalid));
        }

        var group = await db.Groups.SingleAsync(g => g.GroupId == groupId, ct);
        group.BotTalk.Mode = request.Mode;
        group.BotTalk.AllowedBotDeviceIds = ids;
        group.BotTalk.MaxBotTurns = request.MaxBotTurns ?? group.BotTalk.MaxBotTurns;
        group.BotTalk.PauseMinutes = request.PauseMinutes ?? group.BotTalk.PauseMinutes;
        // Group topics T3/T4 (spec S4): omitted/null keeps the stored value,
        // so an old app that only flips the mode cannot switch them off.
        group.BotTalk.BotsReadAll = request.BotsReadAll ?? group.BotTalk.BotsReadAll;
        group.BotTalk.ReplyWithoutMention = request.ReplyWithoutMention ?? group.BotTalk.ReplyWithoutMention;
        group.BotTalk.UpdatedBy = caller;
        group.BotTalk.UpdatedAt = clock.GetUtcNow();
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        await NotifyGroupChangedAsync(groupId, [], db, deviceLists, hub, groupCalls);
        return Results.Ok(BotTalkDto.From(group.BotTalk, ids));
    }

    private static IResult Error(int status, string code) =>
        // {error, code}: the app reads `code ?? error`, like RemoveMember's last_admin.
        Results.Json(new { error = code, code }, statusCode: status);

    /// <summary>
    /// PUT /groups/{id}/members/{deviceId}/role (spec 2026-11-13-group-topics
    /// S1). Same gate as AddMember (the caller's identity must be an admin).
    /// Bots never become admins: an admin can remove
    /// members and change bot settings, which a bot must never do on its own.
    /// The group row is locked for the check-and-write, so two admins demoting
    /// each other at the same time cannot leave the group without an admin.
    /// </summary>
    private static async Task<IResult> PutMemberRole(Guid groupId, Guid deviceId, MemberRoleRequest request,
        ClaimsPrincipal user, AppDbContext db, DeviceListService deviceLists, IHubContext<MessengerHub> hub, GroupCallService groupCalls,
        CancellationToken ct)
    {
        // Channels (arch 3.2, D27): roles come only from the space role
        // model, so an existing group admin cannot create authority outside
        // it.
        if (await SpaceOfAsync(groupId, db, ct) is { } channelSpace)
            return await DerivedRoleAnswerAsync(channelSpace, groupId, user, db, deviceLists, ct);
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first, then the group row (see ShareListLockAsync).
        await deviceLists.ShareListLockAsync(ct);
        await LockGroupRowAsync(groupId, db, ct);
        // A13 takes the same row lock: re-read under it, or a role change
        // could land in a group that has just become a channel.
        if (await SpaceOfAsync(groupId, db, ct) is { } movedSpace)
            return await DerivedRoleAnswerAsync(movedSpace, groupId, user, db, deviceLists, ct);
        // Caller and target in ONE query, under the fence and the row lock:
        // the caller cannot have been demoted, and neither device can have
        // changed its identity, between this check and the write.
        var (callerIdentity, targetIdentity) = await deviceLists.PrimariesOfAsync(Caller(user), deviceId, ct);
        var denial = await AuthorizeIdentityAsync(groupId, callerIdentity, db, true, ct);
        if (denial != null) return denial;
        if (request.Role is not ("admin" or "member")) return Error(400, "invalid_role");
        // The member row is the identity: a companion id names its primary,
        // like in AddMember and RemoveMember. A row from before 1.5.0 may be
        // the named device itself, so that one is tried first.
        if (!await db.GroupMembers.AnyAsync(m => m.GroupId == groupId && m.DeviceId == deviceId, ct))
            deviceId = targetIdentity;
        var member = await db.GroupMembers.Include(m => m.Device)
            .SingleOrDefaultAsync(m => m.GroupId == groupId && m.DeviceId == deviceId, ct);
        if (member == null) return Error(404, "not_a_member");
        // KB1: the archive member's role is a legal invariant.
        if (member.Role == "auditor") return Error(409, "auditor_immutable");
        if (request.Role == "admin" && member.Device.IsBot) return Error(400, "bot_cannot_be_admin");
        if (member.Role == request.Role)
            return Results.Ok(new MemberRoleDto(deviceId, member.Role));
        if (member.Role == "admin"
            && await db.GroupMembers.CountAsync(m => m.GroupId == groupId && m.Role == "admin", ct) <= 1)
            return Error(409, "last_admin");
        member.Role = request.Role;
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        await NotifyGroupChangedAsync(groupId, [], db, deviceLists, hub, groupCalls);
        return Results.Ok(new MemberRoleDto(deviceId, member.Role));
    }

    /// <summary>
    /// The role route on a channel: 409 derived_role for a space member who
    /// may list the channel; a private channel it may not list answers like
    /// an unknown group (404), so the route is no existence oracle for
    /// private channel ids (same visibility rule as GET /spaces/{id}).
    /// </summary>
    private static async Task<IResult> DerivedRoleAnswerAsync(Guid spaceId, Guid groupId, ClaimsPrincipal user,
        AppDbContext db, DeviceListService deviceLists, CancellationToken ct)
    {
        var identity = await deviceLists.PrimaryOfAsync(Caller(user), ct);
        var role = await db.SpaceMembers
            .Where(m => m.SpaceId == spaceId && m.DeviceId == identity && m.Space.DeletedAt == null)
            .Select(m => m.Role).SingleOrDefaultAsync(ct);
        if (role is null) return Results.Forbid();
        var isPrivate = await db.Groups.AnyAsync(g => g.GroupId == groupId && g.Visibility == Group.VisibilityPrivate, ct);
        if (isPrivate && !ChannelMutationService.IsSpaceAdmin(role)
            && !await db.GroupMembers.AnyAsync(m => m.GroupId == groupId && m.DeviceId == identity, ct))
            return Results.NotFound();
        return Error(409, "derived_role");
    }

    private static Task LockGroupRowAsync(Guid groupId, AppDbContext db, CancellationToken ct) =>
        db.Database.ExecuteSqlInterpolatedAsync($"SELECT 1 FROM \"Groups\" WHERE \"GroupId\" = {groupId} FOR UPDATE", ct);

    /// <summary>
    /// Opens the transaction of an admin-only settings write (bot talk,
    /// topic): the identity fence, then the lock every change of this
    /// group's ROLES takes, BEFORE the caller is authorized.
    ///
    /// WHY: the admin check and the write are two statements. Without the
    /// lock a demotion or removal of the caller could commit between them,
    /// and a former admin's change went through. Role and membership
    /// writes of a standalone group hold the group row lock
    /// (StandaloneLockedAsync, PutMemberRole); those of a channel hold the
    /// row lock of its space (ChannelMutationService.LockSpaceAsync). The
    /// space row comes before the group row, like A13.
    ///
    /// A standalone group can become a channel while this waits for the
    /// group row (A13 holds space, then group). Taking the space lock then
    /// would invert the order, so the transaction starts over; a group
    /// never leaves a space, so that happens at most once.
    /// </summary>
    private static async Task<IDbContextTransaction> BeginAdminWriteAsync(Guid groupId, AppDbContext db,
        DeviceListService deviceLists, CancellationToken ct)
    {
        while (true)
        {
            var tx = await db.Database.BeginTransactionAsync(ct);
            await deviceLists.ShareListLockAsync(ct);
            var spaceId = await SpaceOfAsync(groupId, db, ct);
            if (spaceId is { } space)
                await db.Database.ExecuteSqlInterpolatedAsync(
                    $"SELECT 1 FROM \"Spaces\" WHERE \"SpaceId\" = {space} FOR UPDATE", ct);
            await LockGroupRowAsync(groupId, db, ct);
            if (await SpaceOfAsync(groupId, db, ct) == spaceId) return tx;
            await tx.DisposeAsync();
        }
    }

    /// <summary>
    /// Runs a membership write of a STANDALONE group under the group row
    /// lock that A13 (PUT /groups/{id}/space) also takes, and re-reads
    /// SpaceId under it. Classified before any lock, a request could pass
    /// the standalone checks and then write into a group A13 has just moved
    /// into a space, bypassing the channel rules. Returns null when the
    /// group is a channel: the caller then takes the channel path, which
    /// runs under the space lock (a group never leaves a space again). The
    /// hub hint of the body runs only after the commit.
    ///
    /// The identity fence comes first: the body decides by the identities
    /// of the caller and of the named device, and the group row lock alone
    /// does not keep a device-list write from committing between two of
    /// its lookups.
    /// </summary>
    private static async Task<IResult?> StandaloneLockedAsync(Guid groupId, AppDbContext db,
        DeviceListService deviceLists,
        Func<Task<(IResult Result, Func<Task>? AfterCommit)>> body, CancellationToken ct)
    {
        (IResult Result, Func<Task>? AfterCommit) outcome;
        await using (var tx = await db.Database.BeginTransactionAsync(ct))
        {
            await deviceLists.ShareListLockAsync(ct);
            await LockGroupRowAsync(groupId, db, ct);
            if (await SpaceOfAsync(groupId, db, ct) is not null) return null;
            outcome = await body();
            await tx.CommitAsync(ct);
        }
        if (outcome.AfterCommit is { } after) await after();
        return outcome.Result;
    }

    /// <summary>
    /// PUT /groups/{id}/topic (spec S2): records a new topic VERSION; the
    /// content never reaches the server (no group key exists, row 9). One
    /// atomic UPDATE ... RETURNING, so concurrent admins get distinct,
    /// strictly increasing versions and each answer names its own caller.
    /// Unix ms as the floor keeps versions increasing even if a group row
    /// were ever restored from an older backup.
    /// </summary>
    private static async Task<IResult> PutTopic(Guid groupId, ClaimsPrincipal user, AppDbContext db,
        DeviceListService deviceLists, IHubContext<MessengerHub> hub, GroupCallService groupCalls, TimeProvider clock, CancellationToken ct)
    {
        // WHY the identity: receivers accept the E2E topic only when
        // `updatedBy` equals the authenticated sender IDENTITY (spec
        // 2026-11-13-group-topics row 6), also when a companion set it.
        // Resolved once under the identity fence, so the identity that is
        // authorized is the one that is recorded. Under the role lock, so
        // the caller is still an admin when the version is written.
        await using var tx = await BeginAdminWriteAsync(groupId, db, deviceLists, ct);
        var caller = await deviceLists.PrimaryOfAsync(Caller(user), ct);
        var denial = await AuthorizeIdentityAsync(groupId, caller, db, true, ct);
        if (denial != null) return denial;
        if (await db.Groups.AnyAsync(g => g.GroupId == groupId && g.OrganizationId != null, ct))
            return Error(409, "business_group");

        var now = clock.GetUtcNow();
        var nowMs = now.ToUnixTimeMilliseconds();
        var record = (await db.Database.SqlQuery<GroupTopicDto>($"""
            UPDATE "Groups"
               SET "TopicVersion" = GREATEST(COALESCE("TopicVersion", 0) + 1, {nowMs}),
                   "TopicUpdatedBy" = {caller},
                   "TopicUpdatedAt" = {now}
             WHERE "GroupId" = {groupId}
            RETURNING "TopicVersion" AS "Version", "TopicUpdatedBy" AS "UpdatedBy", "TopicUpdatedAt" AS "UpdatedAt"
            """).ToListAsync(ct)).Single();
        await tx.CommitAsync(ct);

        await NotifyGroupChangedAsync(groupId, [], db, deviceLists, hub, groupCalls);
        return Results.Ok(record);
    }

    /// <summary>
    /// "GroupChanged" hub hint: { groupId }. Carries nothing but the id, so
    /// clients and bots re-read GET /groups/{id} (+ /members) themselves.
    /// There was no such hint before bot conversations; it reuses the
    /// mechanism of the multi-device "DeviceListChanged" event (direct send
    /// to each online device via MessengerHub's connection map; offline
    /// devices re-read on their next start anyway). Sent to every member
    /// device AND their companions, because companions read the groups of
    /// their identity. <paramref name="extra"/> lets RemoveMember reach the
    /// device that was just removed.
    /// </summary>
    internal static async Task NotifyGroupChangedAsync(Guid groupId, IEnumerable<Guid> extra,
        AppDbContext db, DeviceListService deviceLists, IHubContext<MessengerHub> hub, GroupCallService groupCalls)
    {
        // CancellationToken.None: the change is already saved, a client that
        // hung up must not stop the others from hearing about it.
        var members = await db.GroupMembers.Where(m => m.GroupId == groupId)
            .Select(m => m.DeviceId).ToListAsync(CancellationToken.None);
        var devices = await deviceLists.DevicesOfAsync(members.Concat(extra).Distinct().ToList(), CancellationToken.None);
        foreach (var deviceId in devices)
            if (MessengerHub.TryGetConnection(deviceId, out var connectionId))
                await hub.Clients.Client(connectionId).SendAsync("GroupChanged", new { groupId }, CancellationToken.None);
        // Group calls: every membership change of groups, channels and
        // spaces ends in this notification, so this ONE hook keeps a
        // running call's roster in step with the members (a removed person
        // leaves the call, an archived or deleted channel ends it). WHY the
        // service is a required argument: a new call site cannot forget it.
        // The devices just notified include the removed ones (extra), whose
        // ring or banner must go too.
        // announce: somebody just added (a new member of the group, the
        // channel or the space) gets the banner of a call that already runs.
        await groupCalls.ReconcileAsync(groupId, devices, announce: true);
    }

    private static async Task<IResult> ListMembers(Guid groupId, ClaimsPrincipal user,
        AppDbContext db, DeviceListService deviceLists, CancellationToken ct)
    {
        var denial = await Authorize(groupId, await deviceLists.PrimaryOfAsync(Caller(user), ct), db, false, ct);
        if (denial != null) return denial;
        // One JOIN instead of a Devices lookup per member (no N+1). The profile
        // fields are the same ones GET /devices/by-handle/{handle} already shows to
        // any authenticated device, so this reveals no new class of information.
        var members = await db.GroupMembers.Where(m => m.GroupId == groupId)
            .Join(db.Devices, m => m.DeviceId, d => d.DeviceId,
                (m, d) => new GroupMemberDto(m.DeviceId, m.Role, m.JoinedAt, d.UserHandle, d.DisplayName, d.IsBot))
            .ToListAsync(ct);
        return Results.Ok(members);
    }

    private static async Task<IResult> AddMember(Guid groupId, AddGroupMemberRequest request,
        ClaimsPrincipal user, AppDbContext db, HttpContext http, DeviceListService deviceLists,
        IHubContext<MessengerHub> hub, GroupCallService groupCalls, CancellationToken ct)
    {
        var standalone = await StandaloneLockedAsync(groupId, db, deviceLists, async () =>
        {
            // Member rows are identities: a companion id adds its primary.
            // Caller and target come from one query under the fence.
            var (callerIdentity, target) = await deviceLists.PrimariesOfAsync(Caller(user), request.DeviceId, ct);
            var denial = await AuthorizeIdentityAsync(groupId, callerIdentity, db, true, ct);
            if (denial != null) return (denial, null);
            if (!await db.Devices.AnyAsync(d => d.DeviceId == request.DeviceId, ct))
                return (Results.BadRequest(new { error = "Device not found." }), null);
            if (await db.GroupMembers.AnyAsync(m => m.GroupId == groupId
                    && (m.DeviceId == target || m.DeviceId == request.DeviceId), ct))
                return (Results.Conflict(new { error = "Device is already a member." }), null);
            if (await db.GroupMembers.CountAsync(m => m.GroupId == groupId, ct) >= 100)
                return (Results.BadRequest(new { error = "Group is full." }), null);

            // KB1/KB2: a device joining a business group must be enrolled in the
            // same organization, or it would receive content the auditor never
            // sees archived-to it (the fan-out check in the hub only guards the
            // auditor's own presence, not who else is let in).
            var organizationId = await db.Groups.Where(g => g.GroupId == groupId)
                .Select(g => g.OrganizationId).SingleAsync(ct);
            if (organizationId is { } orgId)
            {
                var auditDb = http.RequestServices.GetRequiredService<AuditDbContext>();
                var enrolled = await auditDb.OrgEnrollments.AnyAsync(e =>
                    e.OrganizationId == orgId && e.DeviceId == target && e.RevokedAt == null, ct);
                if (!enrolled) return (Results.Forbid(), null);
            }
            else
            {
                // P1: adding a member to an ANONYMOUS group is one of the paths
                // RequireBusinessConversations covers: adder vs the new member.
                var communicationPolicy = http.RequestServices.GetRequiredService<OrgCommunicationPolicy>();
                // Uncached, over the identities resolved under the fence
                // (review 11): the cached check is keyed by raw device ids,
                // so an answer from before the caller's device was linked
                // would admit somebody the identity's organization forbids.
                if (!await communicationPolicy.IsAllowedBetweenIdentitiesAsync(callerIdentity, target, ct))
                    return (Results.Json(new { error = "business_conversation_required", code = "business_conversation_required" }, statusCode: 409), null);
                // The hub caps a fan-out at 256 devices, companions included.
                var memberIds = await db.GroupMembers.Where(m => m.GroupId == groupId).Select(m => m.DeviceId).ToListAsync(ct);
                if (await OverDeviceLimitAsync(http, [.. memberIds, target], ct))
                    return (DeviceLimit(groupId), null);
            }

            db.GroupMembers.Add(new GroupMember { GroupId = groupId, DeviceId = target,
                Role = "member", JoinedAt = DateTimeOffset.UtcNow });
            await db.SaveChangesAsync(ct);
            // "All bots" includes bots added later (D2): bots must learn about
            // the new member, so membership changes send the same hint.
            return ((IResult)Results.Ok(new { message = "Member added." }),
                () => NotifyGroupChangedAsync(groupId, [], db, deviceLists, hub, groupCalls));
        }, ct);
        if (standalone is not null) return standalone;
        var spaceId = await SpaceOfAsync(groupId, db, ct);
        return await AddChannelMemberAsync(spaceId!.Value, groupId, request.DeviceId, user, http, ct);
    }

    private static async Task<IResult> RemoveMember(Guid groupId, Guid deviceId, ClaimsPrincipal user,
        AppDbContext db, DeviceListService deviceLists, IHubContext<MessengerHub> hub, GroupCallService groupCalls, HttpContext http,
        CancellationToken ct)
    {
        var caller = Caller(user);
        if (caller == Guid.Empty) return Results.Unauthorized();
        // Leaving (spec 2026-11-09-delete-chats-contacts D5): any device of an
        // identity may remove that identity's own member device, admin or
        // not. Membership lives on the primary, so a companion leaves by
        // removing its primary. Everybody else needs the admin gate.
        var standalone = await StandaloneLockedAsync(groupId, db, deviceLists, async () =>
        {
            // ONE resolution of caller and named device, under the identity
            // fence and the group row lock. Everything below (who may do it,
            // which row goes) uses these two values and nothing else.
            //
            // WHY: the leave check and the row to remove used to come from
            // separate lookups. A companion that moved from identity A to B
            // between them passed "A leaves" and then removed B's row
            // (review 3). The fence keeps list writes out of the request,
            // and one query cannot disagree with itself.
            if (!await db.Groups.AnyAsync(g => g.GroupId == groupId, ct)) return (Results.NotFound(), null);
            var (callerIdentity, targetIdentity) = await deviceLists.PrimariesOfAsync(caller, deviceId, ct);
            var rows = await db.GroupMembers
                .Where(m => m.GroupId == groupId && (m.DeviceId == deviceId || m.DeviceId == targetIdentity
                    || m.DeviceId == callerIdentity))
                .ToListAsync(ct);
            // The row is the identity; a row from before 1.5.0 may be the
            // named device itself, so that one is tried first.
            var member = rows.SingleOrDefault(m => m.DeviceId == deviceId)
                ?? rows.SingleOrDefault(m => m.DeviceId == targetIdentity);
            // Only the row of the caller's IDENTITY gives rights (same rule
            // as AuthorizeIdentityAsync).
            var callerIsAdmin = rows.Any(m => m.DeviceId == callerIdentity && m.Role == "admin");
            // Leaving = the named device belongs to the caller's identity.
            var leaving = callerIdentity == targetIdentity;
            // A non-member "leaving" gets the same 403 as any outsider; only
            // an admin learns that the named device is no member (404).
            if (member == null) return (callerIsAdmin ? Results.NotFound() : Results.Forbid(), null);
            if (!leaving && !callerIsAdmin) return (Results.Forbid(), null);
            deviceId = member.DeviceId;
            // KB1: the organization's archive member is a legal invariant, not an
            // ordinary admin decision; it can never be removed via this endpoint.
            if (member.Role == "auditor")
                return (Results.Conflict(new { error = "auditor_immutable" }), null);
            if (member.Role == "admin" && await db.GroupMembers.CountAsync(m => m.GroupId == groupId && m.Role == "admin", ct) <= 1)
                return (Results.Conflict(new { error = "The last administrator cannot be removed.", code = "last_admin" }), null);
            db.GroupMembers.Remove(member);
            // A removed bot must not stay "allowed": if it were re-added later it
            // would silently regain bot talk without the admin ticking it again.
            // Same SaveChanges as the removal, so the two never disagree.
            await GroupBotTalkPruning.PruneAsync(db, deviceId, [groupId], ct);
            await db.SaveChangesAsync(ct);
            return ((IResult)Results.Ok(new { message = "Member removed." }),
                () => NotifyGroupChangedAsync(groupId, [deviceId], db, deviceLists, hub, groupCalls));
        }, ct);
        if (standalone is not null) return standalone;
        var spaceId = await SpaceOfAsync(groupId, db, ct);
        return await RemoveChannelMemberAsync(spaceId!.Value, groupId, deviceId, user, http, ct);
    }

    // -----------------------------------------------------------------------
    // Channels: a group with SpaceId (arch-spaces-channels.md 3.2, "Existing
    // group endpoints on a channel"). Everything goes through
    // ChannelMutationService, so the old and the new API family cannot
    // disagree on roles, MemberVersion, RekeyPending, admission or capacity.
    // -----------------------------------------------------------------------

    private static Task<Guid?> SpaceOfAsync(Guid groupId, AppDbContext db, CancellationToken ct) =>
        db.Groups.Where(g => g.GroupId == groupId).Select(g => g.SpaceId).SingleOrDefaultAsync(ct);

    private static async Task<IResult> RunChannelAsync(HttpContext http,
        Func<SpaceChangeBatch, ChannelMutationService, Task<IResult>> action)
    {
        var channels = http.RequestServices.GetRequiredService<ChannelMutationService>();
        var batch = new SpaceChangeBatch();
        IResult result;
        try { result = await action(batch, channels); }
        catch (SpaceException ex) { return ex.ToResult(); }
        await channels.PublishAsync(batch);
        return result;
    }

    /// <summary>
    /// PUT /groups/{id}/members on a channel: the target must be a space
    /// member; humans of an open channel are members by derivation (409
    /// open_channel); a private channel takes members from its managers,
    /// the owner or an admin; bots are added by the same people.
    /// </summary>
    private static Task<IResult> AddChannelMemberAsync(Guid spaceId, Guid groupId, Guid requested,
        ClaimsPrincipal user, HttpContext http, CancellationToken ct) =>
        RunChannelAsync(http, async (batch, channels) =>
        {
            var spaces = http.RequestServices.GetRequiredService<SpaceService>();
            var db = http.RequestServices.GetRequiredService<AppDbContext>();
            var deviceLists = http.RequestServices.GetRequiredService<DeviceListService>();
            // Identity fence first: the target's identity is read once,
            // inside the transaction that uses it.
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            await deviceLists.ShareListLockAsync(ct);
            var caller = await spaces.CallerAsync(user, ct);
            var target = await deviceLists.PrimaryOfAsync(requested, ct);
            var targetIsBot = await db.Devices.Where(d => d.DeviceId == target).Select(d => (bool?)d.IsBot)
                .SingleOrDefaultAsync(ct) ?? throw new SpaceException(400, "device_not_found");
            var space = await channels.LockSpaceAsync(spaceId, caller, ct);
            // Re-read under the space lock: the channel may have been deleted meanwhile.
            var group = await db.Groups.SingleOrDefaultAsync(g => g.GroupId == groupId && g.SpaceId == spaceId, ct);
            if (group is null) return Results.NotFound();
            var role = await channels.SpaceRoleAsync(spaceId, caller.Identity, ct);
            if (role is null || !await channels.CanManageChannelAsync(group, caller.Identity, role, ct))
                return Results.Forbid();
            if (await channels.SpaceRoleAsync(spaceId, target, ct) is null)
                throw new SpaceException(409, "not_a_space_member");
            if (group.Visibility == Group.VisibilityOpen && !targetIsBot)
                throw new SpaceException(409, "open_channel");
            if (await db.GroupMembers.AnyAsync(m => m.GroupId == groupId && m.DeviceId == target, ct))
                throw new SpaceException(409, "already_member");
            await channels.AddChannelMembersAsync(space, group, caller.Identity, [target], batch, ct);
            await tx.CommitAsync(ct);
            // deviceId: the IDENTITY that was added. The request may name a
            // companion, and the caller sends the channel key to the
            // identity the roster lists (review 15 of 1.5.0); additive.
            return Results.Ok(new { message = "Member added.", deviceId = target });
        });

    /// <summary>
    /// DELETE /groups/{id}/members/{id} on a channel: a human leaves an open
    /// channel only by leaving the space (409 open_channel); a private
    /// channel removal (leave, or by a manager, the owner or an admin) has
    /// the effects of A7 for that channel. A bot can be removed anywhere.
    /// </summary>
    private static Task<IResult> RemoveChannelMemberAsync(Guid spaceId, Guid groupId, Guid deviceId,
        ClaimsPrincipal user, HttpContext http, CancellationToken ct) =>
        RunChannelAsync(http, async (batch, channels) =>
        {
            var spaces = http.RequestServices.GetRequiredService<SpaceService>();
            var db = http.RequestServices.GetRequiredService<AppDbContext>();
            var deviceLists = http.RequestServices.GetRequiredService<DeviceListService>();
            // Identity fence first (see AddChannelMemberAsync).
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            await deviceLists.ShareListLockAsync(ct);
            var caller = await spaces.CallerAsync(user, ct);
            var target = await deviceLists.PrimaryOfAsync(deviceId, ct);
            var space = await channels.LockSpaceAsync(spaceId, caller, ct);
            // Re-read under the space lock: the channel may have been deleted meanwhile.
            var group = await db.Groups.SingleOrDefaultAsync(g => g.GroupId == groupId && g.SpaceId == spaceId, ct);
            if (group is null) return Results.NotFound();
            var role = await channels.SpaceRoleAsync(spaceId, caller.Identity, ct);
            if (role is null) return Results.Forbid();
            var leaving = target == caller.Identity;
            if (!leaving && !await channels.CanManageChannelAsync(group, caller.Identity, role, ct))
                return Results.Forbid();
            var row = await db.GroupMembers.Include(m => m.Device)
                .SingleOrDefaultAsync(m => m.GroupId == groupId && m.DeviceId == target, ct);
            if (row is null) return Results.NotFound();
            if (group.Visibility == Group.VisibilityOpen && !row.Device.IsBot)
                throw new SpaceException(409, "open_channel");
            await channels.RemoveChannelMemberAsync(space, group, target, batch, ct);
            await tx.CommitAsync(ct);
            return Results.Ok(new { message = "Member removed." });
        });
}

public record CreateGroupRequest(Guid[]? MemberDeviceIds);
public record CreateBusinessGroupRequest(Guid OrganizationId, Guid[]? MemberDeviceIds);
public record CreateGroupResponse(Guid GroupId);
public record AddGroupMemberRequest(Guid DeviceId);
// The last three fields are additive (old clients read only deviceId) and let
// clients offer @mentions and show sender names in groups.
public record GroupMemberDto(Guid DeviceId, string Role, DateTimeOffset JoinedAt,
    string UserHandle, string? DisplayName, bool IsBot);
// BotTalk and MyMute are additive (bot conversations contract); old clients ignore them.
public record GroupInfoDto(Guid GroupId, Guid? OrganizationId, string? OrganizationName, Guid? AuditorDeviceId,
    BotTalkDto BotTalk, MuteDto MyMute, GroupTopicDto? Topic = null, ChannelSpaceDto? Space = null);
// Spaces (arch-spaces-channels.md 3.2): set when the group is a channel of a space.
public record ChannelSpaceDto(Guid SpaceId, string Visibility, bool Archived);
// BotsReadAll / ReplyWithoutMention are additive (group topics S3/S4).
public record BotTalkDto(string Mode, List<Guid> AllowedBotDeviceIds, int MaxBotTurns, int PauseMinutes,
    DateTimeOffset? UpdatedAt, bool BotsReadAll = false, bool ReplyWithoutMention = false)
{
    public static BotTalkDto From(GroupBotTalk s, List<Guid> allowed) => new(s.Mode, allowed, s.MaxBotTurns,
        s.PauseMinutes, s.UpdatedAt, s.BotsReadAll, s.ReplyWithoutMention);
}
public record BotTalkRequest(string? Mode, Guid[]? AllowedBotDeviceIds, int? MaxBotTurns, int? PauseMinutes,
    bool? BotsReadAll = null, bool? ReplyWithoutMention = null);
// Group topics (spec 2026-11-13-group-topics S1-S3). The topic body is `{}`
// and ignored: the content is E2E and never sent to the server.
public record MemberRoleRequest(string? Role);
public record MemberRoleDto(Guid DeviceId, string Role);
public record GroupTopicDto(long Version, Guid UpdatedBy, DateTimeOffset? UpdatedAt);
