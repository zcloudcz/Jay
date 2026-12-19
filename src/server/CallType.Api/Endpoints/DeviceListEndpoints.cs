// ---------------------------------------------------------------------------
// DeviceListEndpoints.cs - multi-device: store and serve signed device lists
// ---------------------------------------------------------------------------
// PUT /devices/{primaryId}/device-list - the primary uploads a new version.
// GET /devices/{id}/device-list        - anyone fetches the list an id is in.
//
// The server checks shape and bookkeeping only (who may write, version grows,
// a device is in one list). It does NOT verify the signature: clients do,
// against a key they pinned themselves. A server that lies here can cause
// failed sends, never an extra reader.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using System.Text.Json;
using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Caching.Memory;
using Npgsql;
using CallType.Api.Data;
using CallType.Api.Hubs;
using CallType.Api.Models;
using CallType.Api.Services;

namespace CallType.Api.Endpoints;

public static class DeviceListEndpoints
{
    /// <summary>Mirrors maxCompanionDevices in calltype_core/lib/crypto/device_list.dart.</summary>
    private const int MaxCompanions = 5;

    /// <summary>
    /// Postgres advisory lock that serializes device-list writes (exclusive
    /// in PutDeviceList). The checked relays of the hub
    /// (SendReliableOwnDeviceMessageSilent,
    /// SendReliableIdentityDeviceMessageSilent) take it shared, so a
    /// revocation and a key send can never interleave; so does every group
    /// and space mutation that decides by identity
    /// (DeviceListService.ShareListLockAsync).
    /// </summary>
    internal const long ListWriteLockKey = 7261014;

    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    /// <summary>
    /// Cache key written by MessengerHub.LinkConsent: the companion itself,
    /// authenticated, said "I join this primary". In memory on purpose: the
    /// API is exactly one instance and linking is interactive (minutes).
    /// </summary>
    internal static string ConsentKey(Guid companion, Guid primary) => $"link-consent:{companion}:{primary}";

    public static WebApplication MapDeviceListEndpoints(this WebApplication app)
    {
        app.MapPut("/devices/{primaryId:guid}/device-list", PutDeviceList).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/devices/{id:guid}/device-list", GetDeviceList).RequireAuthorization().RequireRateLimiting("api");
        return app;
    }

    private static IResult Bad(string error) => Results.BadRequest(new { error });
    private static IResult Conflict(string error) => Results.Conflict(new { error });

    private static async Task<IResult> PutDeviceList(
        Guid primaryId, PutDeviceListRequest request, ClaimsPrincipal user,
        AppDbContext db, IHubContext<MessengerHub> hub, IMemoryCache cache, SpaceService spaces,
        ChannelMutationService channels, DeviceListService deviceLists, OrgCommunicationPolicy communicationPolicy,
        GroupCallService groupCalls, CancellationToken ct)
    {
        if (AccountEndpoints.CallerDeviceId(user) != primaryId) return Results.Forbid();

        byte[] payload, signature;
        try
        {
            payload = Convert.FromBase64String(request.Payload ?? "");
            signature = Convert.FromBase64String(request.Signature ?? "");
        }
        catch (FormatException) { return Bad("device_list_malformed"); }
        if (payload.Length == 0 || payload.Length > 8 * 1024 || signature.Length != 64)
            return Bad("device_list_malformed");

        DeviceListPayload? parsed;
        try { parsed = JsonSerializer.Deserialize<DeviceListPayload>(payload, JsonOptions); }
        catch (JsonException) { parsed = null; }
        if (parsed?.Devices is null || parsed.PrimaryDeviceId != primaryId
            // int.MaxValue could never be superseded, the list would be stuck.
            || parsed.Version < 1 || parsed.Version >= int.MaxValue)
            return Bad("device_list_malformed");

        var companions = parsed.Devices.Select(d => d.DeviceId).ToList();
        if (companions.Count > MaxCompanions)
            return Results.UnprocessableEntity(new { error = "device_list_too_large" });
        if (companions.Distinct().Count() != companions.Count || companions.Contains(primaryId))
            return Bad("device_list_malformed");

        // The "one identity per device, in either role" rule below is
        // check-then-act: two concurrent PUTs (P lists C while Q lists P) could
        // both pass the checks and both commit. One global lock serializes all
        // list writes; fine because writes are rare and interactive. The API is
        // a single instance, but the lock lives in Postgres anyway.
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        await db.Database.ExecuteSqlRawAsync($"SELECT pg_advisory_xact_lock({ListWriteLockKey})", ct);

        var existing = await db.DeviceLists.Include(l => l.Members)
            .FirstOrDefaultAsync(l => l.PrimaryDeviceId == primaryId, ct);
        if (existing is not null && parsed.Version <= existing.Version)
            return Conflict("device_list_version_conflict");

        // A device is in at most one identity, in either role.
        if (await db.DeviceListMembers.AnyAsync(m => m.DeviceId == primaryId, ct))
            return Conflict("device_list_member_conflict");
        if (await db.Devices.CountAsync(d => companions.Contains(d.DeviceId), ct) != companions.Count)
            return Conflict("device_list_unknown_device");
        if (await db.DeviceListMembers.AnyAsync(
                m => companions.Contains(m.DeviceId) && m.PrimaryDeviceId != primaryId, ct)
            || await db.DeviceLists.AnyAsync(
                l => companions.Contains(l.PrimaryDeviceId) && l.Members.Any(), ct))
            return Conflict("device_list_member_conflict");

        // The server cannot check signatures, so it asks the device directly:
        // a NEW companion must have consented through its own authenticated
        // hub call (LinkConsent). Without this, anybody could claim a
        // victim's device and break the victim's routing.
        var newCompanions = companions
            .Where(id => existing is null || existing.Members.All(m => m.DeviceId != id)).ToList();
        if (newCompanions.Any(id => !cache.TryGetValue(ConsentKey(id, primaryId), out _)))
            return Conflict("device_list_consent_missing");

        // Spaces: the identity locks of the primary and of every device that
        // becomes a companion, the same ones a space admission takes first
        // (ChannelMutationService.LockIdentitiesAsync), so the two checks
        // below and a concurrent admission see each other's commit.
        await channels.LockIdentitiesAsync(newCompanions.Append(primaryId), ct);
        // A device that is a space member ON ITS OWN cannot become a
        // companion: its space and channel rows are keyed by its id, while
        // every later request of it resolves to the new primary. The owner
        // of a space could then neither transfer nor delete it. It leaves
        // (or transfers) first, like owner_must_transfer on deletion.
        if (newCompanions.Count > 0 && await db.SpaceMembers.AnyAsync(
                m => newCompanions.Contains(m.DeviceId) && m.Space.DeletedAt == null, ct))
            return Results.Json(new { error = "companion_has_spaces", code = "companion_has_spaces" },
                statusCode: StatusCodes.Status409Conflict);

        // Spaces (arch-spaces-channels.md 3.4): the hub caps a channel
        // fan-out at 256 DEVICES, so a new companion must not push a channel
        // of this identity's spaces over it; the cap is enforced where the
        // number grows, never discovered at send time. An old app shows its
        // generic linking error, a new one names the space.
        if (newCompanions.Count > 0
            && await spaces.SpaceOverDeviceLimitAsync(primaryId, 1 + companions.Count, ct) is { } fullSpace)
            return Results.Json(new { error = "space_device_limit", code = "space_device_limit", spaceId = fullSpace },
                statusCode: StatusCodes.Status409Conflict);

        // Old AND new members hear about the change: a removed device must
        // learn it was removed.
        var notify = (existing?.Members.Select(m => m.DeviceId) ?? [])
            .Concat(companions).Append(primaryId).Distinct().ToList();

        // A revoked companion must not collect what its former identity
        // queued for it while it was away: space keys pushed to own devices
        // (arch-spaces-channels.md 5.4) and own copies of 1:1 messages.
        // Deleted in this transaction, under the list write lock, so an
        // own-device send either was delivered before the revocation or is
        // gone with it. Group copies and other identities' messages stay
        // (those senders drop the device when they read the new list).
        var removed = (existing?.Members.Select(m => m.DeviceId) ?? [])
            .Where(id => !companions.Contains(id)).ToList();
        var spaceEvents = new SpaceChangeBatch();
        if (removed.Count > 0)
        {
            var formerOwn = existing!.Members.Select(m => m.DeviceId).Append(primaryId).ToList();
            await db.QueuedMessages
                .Where(m => removed.Contains(m.RecipientId) && formerOwn.Contains(m.SenderId)
                    && m.GroupId == null && m.AcknowledgedAt == null)
                .ExecuteDeleteAsync(ct);
            // Everything sent through a checked relay names the identity it
            // was meant for: space keys from OTHER identities for a member's
            // devices (identity-bound relay) and key messages between own
            // devices (own-device relay: space keys, the identity signing
            // key). Matched by the binding alone, never by the sender: a
            // companion that queued a key and was itself revoked EARLIER is
            // no longer in `formerOwn` above, and its copy must still go
            // when the recipient is revoked.
            await db.QueuedMessages
                .Where(m => removed.Contains(m.RecipientId) && m.BoundIdentityId == primaryId
                    && m.AcknowledgedAt == null)
                .ExecuteDeleteAsync(ct);
            // What a removed companion signed can no longer be verified
            // through this list: the scopes get a pending rotation, which
            // a device that is still listed signs (see the method).
            await channels.FlagRekeyForLostSignersAsync(removed, spaceEvents, ct);
        }

        // Group rows of a device that becomes a companion move to the
        // identity, in this transaction (see the method).
        // Ordinary groups have the same fan-out cap as channels (the check
        // above covers spaces only). Before the move, with the member sets
        // as they will be after it.
        if (newCompanions.Count > 0 && await GroupEndpoints.GroupOverDeviceLimitAfterLinkAsync(
                db, channels, primaryId, newCompanions, 1 + companions.Count, ct) is { } fullGroup)
            return Results.Json(new { error = "group_device_limit", code = "group_device_limit", groupId = fullGroup },
                statusCode: StatusCodes.Status409Conflict);

        // The move makes the IDENTITY a member of the device's groups: an
        // admission, so the rule of every other admission applies
        // (review 12, see the method). Before the move, nothing changed
        // for this answer.
        if (newCompanions.Count > 0 && await GroupEndpoints.GroupRefusedByPolicyAfterLinkAsync(
                db, communicationPolicy, primaryId, newCompanions, ct) is { } forbiddenGroup)
            return Results.Json(new
            {
                error = "business_conversation_required", code = "business_conversation_required",
                groupId = forbiddenGroup,
            }, statusCode: StatusCodes.Status409Conflict);

        var (movedGroups, lastAdminGroup, formerIdentities) =
            await MoveGroupRowsToIdentityAsync(db, primaryId, newCompanions, ct);
        // Nothing was changed for this answer (the method checks first).
        // An old app shows its generic linking error; the way out is the
        // same as for last_admin on leaving: appoint another admin first.
        if (lastAdminGroup is { } stuck)
            return Results.Json(new { error = "companion_last_admin", code = "companion_last_admin", groupId = stuck },
                statusCode: StatusCodes.Status409Conflict);

        // The mark outlives the list row (review 16, see Device.FormerIdentity):
        // kept on the device for the rows that just moved, and read back for
        // a device that is linked AGAIN, when there is nothing left to move.
        // In this transaction: a refused or failed PUT leaves no mark.
        if (formerIdentities.Count > 0)
            await db.Devices.Where(d => formerIdentities.Contains(d.DeviceId) && !d.FormerIdentity)
                .ExecuteUpdateAsync(s => s.SetProperty(d => d.FormerIdentity, true), ct);
        if (newCompanions.Count > 0)
            formerIdentities.UnionWith(await db.Devices
                .Where(d => newCompanions.Contains(d.DeviceId) && d.FormerIdentity)
                .Select(d => d.DeviceId).ToListAsync(ct));

        if (existing is null)
        {
            existing = new DeviceList { PrimaryDeviceId = primaryId };
            db.DeviceLists.Add(existing);
        }
        // Diff instead of clear + re-add: EF cannot track a deleted and an
        // added row with the same key in one SaveChanges.
        existing.Members.RemoveAll(m => !companions.Contains(m.DeviceId));
        foreach (var id in companions.Where(id => existing.Members.All(m => m.DeviceId != id)))
            existing.Members.Add(new DeviceListMember
            {
                DeviceId = id, PrimaryDeviceId = primaryId,
                // Peers of its groups may know it as an identity of its own
                // (see the model): old apps may leave it out of a fan-out.
                FormerIdentity = formerIdentities.Contains(id),
            });
        existing.Version = parsed.Version;
        existing.Payload = payload;
        existing.Signature = signature;
        existing.UpdatedAt = DateTimeOffset.UtcNow;

        try
        {
            await db.SaveChangesAsync(ct);
            await tx.CommitAsync(ct);
        }
        catch (DbUpdateConcurrencyException) { return Conflict("device_list_version_conflict"); }
        catch (DbUpdateException ex)
            when (ex.InnerException is PostgresException { SqlState: PostgresErrorCodes.UniqueViolation } pg)
        {
            // Defensive (the lock should prevent it): a second first-time PUT hits the list's PK.
            return Conflict(pg.ConstraintName == "PK_DeviceLists"
                ? "device_list_version_conflict" : "device_list_member_conflict");
        }
        // A listed companion deleted itself between the check and the save.
        catch (DbUpdateException ex)
            when (ex.InnerException is PostgresException { SqlState: PostgresErrorCodes.ForeignKeyViolation })
        { return Conflict("device_list_unknown_device"); }

        foreach (var id in newCompanions)
            cache.Remove(ConsentKey(id, primaryId));
        await channels.PublishAsync(spaceEvents);
        // The member list of these groups names the identity now.
        foreach (var groupId in movedGroups)
            await GroupEndpoints.NotifyGroupChangedAsync(groupId, [], db, deviceLists, hub, groupCalls);
        // Group calls: a companion that left the list is no device of a
        // member any more and leaves the call it is in; a device that was
        // linked takes part under its new identity from now on.
        await groupCalls.ReconcileDevicesAsync(notify);

        // The list is already saved: a cancelled request must not look like a failed write.
        foreach (var deviceId in notify)
            if (MessengerHub.TryGetConnection(deviceId, out var connectionId))
                await hub.Clients.Client(connectionId).SendAsync("DeviceListChanged",
                    new { primaryDeviceId = primaryId, version = parsed.Version }, CancellationToken.None);

        return Results.NoContent();
    }

    /// <summary>
    /// A device that is linked as a companion may hold member rows of
    /// ordinary groups from its time as an identity of its own. They become
    /// the row of the identity it joins: the identity's row is created when
    /// it has none (as `member`, with the device's join time), it becomes
    /// `admin` when the device was one, and the device's row is deleted.
    /// Returns the groups that changed and the devices whose rows moved
    /// (the caller marks them `FormerIdentity`, review 11, on the list row
    /// and for good on the device, review 16).
    ///
    /// WHY (review 8): groups are managed by IDENTITY since 1.5.0, and a
    /// member row of a companion was a second source of rights next to it.
    /// While the row authorized "that device and only it", an admin device
    /// stayed an admin whatever happened to the role of its identity, and
    /// the member list showed one person twice.
    ///
    /// The move also changes who READS (corrected in review 10): the hub
    /// requires the devices of the listed member ids, and a companion's
    /// own row named that one device only. After the move every device of
    /// the identity is required, the former standalone device among them
    /// as a companion. A peer must therefore be able to verify the new
    /// list even when it knows that device as a contact; the client rule
    /// for that is DeviceDirectory's verified identity transition. An app
    /// before 1.5.0 has no such rule, so the moved device is marked
    /// (`DeviceListMember.FormerIdentity`) and the hub lets a sender that
    /// has not published `idmove1` leave it out (review 11).
    ///
    /// WHY the higher role wins instead of dropping the device's: the link
    /// is the user's own act on both sides (the primary signs the list, the
    /// device consents), so it is one person. Dropping an admin row could
    /// leave a group without any admin, which nothing can repair.
    ///
    /// Not moved: anything in a BUSINESS group (review 9). Membership there
    /// is tied to the enrollment of that exact device in the organization
    /// (GroupEndpoints checks OrgEnrollments by device id, and revoking an
    /// enrollment looks for the rows of that device). Moving the row would
    /// hand membership, and possibly the admin role, to an identity the
    /// organization never enrolled, and the revocation would no longer find
    /// it. The row stays on the device; this also covers every `auditor`
    /// row (KB1), which exists only there, and the filter on the role stays
    /// as a second guard. Channels of a space cannot occur here
    /// (companion_has_spaces above), and are skipped anyway. Nothing is
    /// promoted for a bot (bot_cannot_be_admin).
    ///
    /// Refused, with nothing changed: a link that would leave a group
    /// without any admin (review 9). That happens when the device is the
    /// only admin and its new identity cannot take the role (a bot). The
    /// second value names such a group; the caller answers 409
    /// `companion_last_admin`. WHY refuse instead of keeping the row: a row
    /// of a companion authorizes nobody, so the group would have an admin
    /// on paper and none in fact, and no request could repair it.
    ///
    /// Safe without group row locks: the caller holds the list write lock
    /// exclusively, and every group mutation starts by taking it shared.
    /// </summary>
    internal static async Task<(List<Guid> Moved, Guid? LastAdminGroup, HashSet<Guid> Devices)> MoveGroupRowsToIdentityAsync(
        AppDbContext db, Guid primaryId, IReadOnlyCollection<Guid> newCompanions, CancellationToken ct)
    {
        if (newCompanions.Count == 0) return ([], null, []);
        var rows = await db.GroupMembers
            .Where(m => newCompanions.Contains(m.DeviceId) && m.Group.SpaceId == null
                && m.Group.OrganizationId == null && m.Role != "auditor")
            .ToListAsync(ct);
        if (rows.Count == 0) return ([], null, []);
        var groupIds = rows.Select(r => r.GroupId).Distinct().ToList();
        var own = await db.GroupMembers.Where(m => m.DeviceId == primaryId && groupIds.Contains(m.GroupId))
            .ToDictionaryAsync(m => m.GroupId, ct);
        var primaryIsBot = await db.Devices.Where(d => d.DeviceId == primaryId).Select(d => d.IsBot).SingleAsync(ct);

        // First pass, read only: would a group lose its last admin?
        var adminLost = rows.Where(r => r.Role == "admin").Select(r => r.GroupId).Distinct()
            .Where(g => primaryIsBot && !(own.TryGetValue(g, out var mine) && mine.Role == "admin")).ToList();
        if (adminLost.Count > 0)
        {
            var kept = await db.GroupMembers
                .Where(m => adminLost.Contains(m.GroupId) && m.Role == "admin" && !newCompanions.Contains(m.DeviceId))
                .Select(m => m.GroupId).Distinct().ToListAsync(ct);
            // Ordered: the same request names the same group every time.
            var stuck = adminLost.Except(kept).OrderBy(g => g).ToList();
            if (stuck.Count > 0) return ([], stuck[0], []);
        }

        foreach (var group in rows.GroupBy(r => r.GroupId))
        {
            if (!own.TryGetValue(group.Key, out var mine))
            {
                mine = new GroupMember
                {
                    GroupId = group.Key, DeviceId = primaryId, Role = "member", JoinedAt = group.Min(r => r.JoinedAt),
                };
                db.GroupMembers.Add(mine);
            }
            if (mine.Role == "member" && !primaryIsBot && group.Any(r => r.Role == "admin"))
                mine.Role = "admin";
            db.GroupMembers.RemoveRange(group);
            // The same statement as the removal, like RemoveMember: a bot
            // id must not stay "allowed" in a group it has no row in.
            foreach (var row in group)
                await GroupBotTalkPruning.PruneAsync(db, row.DeviceId, [group.Key], ct);
        }
        return (groupIds, null, rows.Select(r => r.DeviceId).ToHashSet());
    }

    /// <summary>
    /// The list the device is in. With `?own=true`: the list the device
    /// SIGNED as a primary, whatever identity it belongs to now (404 when it
    /// never signed one).
    ///
    /// WHY the second form (review 14 of 1.5.0): a primary that removed its
    /// companions and was then linked to another identity is answered with
    /// that identity's list here. A peer that still stores its old list
    /// (with companions) could never fetch the final empty one, so it
    /// refused the new identity's list for good. The row is kept when the
    /// device becomes a companion (only an empty list may), and a signed
    /// list is public to every authenticated device anyway.
    /// </summary>
    private static async Task<IResult> GetDeviceList(Guid id, bool? own, AppDbContext db, CancellationToken ct)
    {
        var primaryId = own == true
            ? id
            : await db.DeviceListMembers.Where(m => m.DeviceId == id)
                .Select(m => (Guid?)m.PrimaryDeviceId).FirstOrDefaultAsync(ct) ?? id;
        var list = await db.DeviceLists.AsNoTracking().FirstOrDefaultAsync(l => l.PrimaryDeviceId == primaryId, ct);
        return list is null
            ? Results.NotFound()
            : Results.Ok(new DeviceListResponse(list.PrimaryDeviceId, list.Version,
                Convert.ToBase64String(list.Payload), Convert.ToBase64String(list.Signature)));
    }
}

public record PutDeviceListRequest(string? Payload, string? Signature);

public record DeviceListResponse(Guid PrimaryDeviceId, int Version, string Payload, string Signature);

/// <summary>Only the fields the server routes by; the rest of the payload is the clients' business.</summary>
public record DeviceListPayload(Guid PrimaryDeviceId, int Version, List<DeviceListPayloadEntry>? Devices);

public record DeviceListPayloadEntry(Guid DeviceId);
