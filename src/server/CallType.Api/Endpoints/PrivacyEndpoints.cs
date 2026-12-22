// ---------------------------------------------------------------------------
// PrivacyEndpoints.cs — GDPR data-subject rights (N09)
// ---------------------------------------------------------------------------
// Three endpoints, all in one file because they share the same subject
// (what the server holds about a device/account) rather than one route group:
//   DELETE /devices/{deviceId}   — forget a device (queued messages, keys,
//                                  memberships, channel activity, push token,
//                                  encrypted media it uploaded).
//   DELETE /accounts/{accountId} — forget an account (proof-of-possession
//                                  required — irreversible), backups and all.
//   GET    /accounts/{accountId}/export — everything the server holds about
//                                  the account, in one JSON document.
//
// Business mode (Audit DB) interaction is deliberately asymmetric with the
// Delivery DB: the Audit DB is append-only history (KB3) and a device id /
// account id in it is a random identifier, not itself personal data, so
// enrollment and membership rows are NEVER deleted here — only checked as a
// precondition. See docs/security/data-subject-rights.md for the reasoning.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using Microsoft.AspNetCore.Mvc;
using Azure.Storage.Blobs;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Npgsql;
using CallType.Api.Configuration;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;
using CallType.Audit.Domain;
using CallType.Audit.Infrastructure;

namespace CallType.Api.Endpoints;

public static class PrivacyEndpoints
{
    private const string BackupContainerName = "backups";

    public static WebApplication MapPrivacyEndpoints(this WebApplication app)
    {
        // Irreversible actions get the stricter "auth" limiter, same reasoning
        // as login/link-device: slow down anyone probing with a stolen JWT.
        app.MapDelete("/devices/{deviceId:guid}", DeleteDevice).RequireAuthorization().RequireRateLimiting("auth");
        app.MapDelete("/accounts/{accountId:guid}", DeleteAccount).RequireAuthorization().RequireRateLimiting("auth");
        app.MapGet("/accounts/{accountId:guid}/export", ExportAccount).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/devices/{deviceId:guid}/export", ExportDevice).RequireAuthorization().RequireRateLimiting("api");
        return app;
    }

    // -----------------------------------------------------------------------
    // DELETE /devices/{deviceId}
    // -----------------------------------------------------------------------
    private static async Task<IResult> DeleteDevice(
        Guid deviceId, bool? includeCompanions, ClaimsPrincipal user, AppDbContext db, BlobServiceClient blobService,
        ILoggerFactory loggerFactory, BusinessModeOptions businessMode, HttpContext http, CancellationToken ct)
    {
        // Only the device itself can delete itself — there is no "account admin
        // deletes a device" flow (that already exists as group/channel member
        // removal, which does not touch the Device row).
        if (AccountEndpoints.CallerDeviceId(user) != deviceId) return Results.Forbid();

        var device = await db.Devices.FirstOrDefaultAsync(d => d.DeviceId == deviceId, ct);
        // Already gone (or never existed) — deleting is idempotent per the brief.
        if (device is null) return Results.NotFound();

        // Go-live S9 / D10: "delete my account" in the app deletes the whole
        // identity, so a PRIMARY may take the companions of its own list
        // along. The list is the one this primary itself uploaded; a companion
        // asking for this gets only itself (it cannot delete its primary).
        // Opt-in by query parameter, so old clients keep today's behaviour.
        //
        // WHY the transaction starts here, with the device-list write lock
        // held EXCLUSIVELY: deleting a device removes its device-list rows
        // (FK cascade), so this request changes "which identity is this
        // device" like PUT device-list does. Group and space mutations hold
        // the same lock shared while they decide by identity
        // (DeviceListService.ShareListLockAsync); with it they see the list
        // either before this deletion or after it, never half of it. Taken
        // before the companion snapshot below, so the snapshot is the list
        // that is deleted.
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        await http.RequestServices.GetRequiredService<DeviceListService>().TakeListLockAsync(ct);
        var deviceIds = new List<Guid> { deviceId };
        if (includeCompanions == true)
            deviceIds.AddRange(await db.DeviceListMembers
                .Where(m => m.PrimaryDeviceId == deviceId)
                .Select(m => m.DeviceId)
                .ToListAsync(ct));
        // Group calls: companions that SURVIVE the deletion of their primary
        // lose their identity with it (the list rows cascade, and the member
        // rows named the primary). One of them may sit in a call; it is
        // reconciled below like the deleted devices. Read here, under the
        // list lock, because the rows are gone afterwards.
        var orphanedCompanions = await db.DeviceListMembers
            .Where(m => deviceIds.Contains(m.PrimaryDeviceId) && !deviceIds.Contains(m.DeviceId))
            .Select(m => m.DeviceId)
            .ToListAsync(ct);

        // A device that is the silent auditor of a business organization must
        // not disappear — every KB1 group in that organization would lose its
        // only archive path with no way to notice. Refuse and let the org
        // owner reassign the auditor first (no such flow exists yet either,
        // which is exactly why this device cannot be removed out from under it).
        // Checked for every device of the call BEFORE anything is deleted.
        if (businessMode.Enabled)
        {
            var auditDb = http.RequestServices.GetRequiredService<AuditDbContext>();
            var isAuditor = await auditDb.Organizations.AnyAsync(
                o => o.AuditorDeviceId != null && deviceIds.Contains(o.AuditorDeviceId.Value), ct);
            if (isAuditor)
                return Results.Conflict(new { error = "Device is the auditor of an organization.", code = "device_is_auditor" });

            // Enrollment rows in the Audit DB are append-only history (legal
            // obligation retention — KB3) and are intentionally NOT touched
            // here. A device id is a random identifier, not personal data on
            // its own, so leaving the enrollment row behind does not defeat
            // the deletion. Only the Delivery-side data below is removed.
        }

        // Spaces (arch-spaces-channels.md 3.1): a sole owner must transfer
        // or delete the space first, like device_is_auditor. Checked for
        // every device of the call BEFORE anything is deleted.
        //
        // WHY the identity locks come before the checks (the transaction
        // was opened above, with the list lock):
        // the owner check and the membership snapshot below must stay true
        // until the device rows are deleted. Space creation, admission and
        // ownership transfer take the same lock for the identity they
        // change, so none of them can commit a new membership (which the FK
        // cascade would drop without the A7 rekey flags) or a new owned
        // space (left without an owner) behind this check.
        var spaces = http.RequestServices.GetRequiredService<SpaceService>();
        var spaceChannels = http.RequestServices.GetRequiredService<ChannelMutationService>();
        await spaceChannels.LockIdentitiesAsync(deviceIds, ct);
        if (await spaces.OwnsAnySpaceAsync(deviceIds, ct))
            return Results.Conflict(new { error = "owner_must_transfer", code = "owner_must_transfer" });

        // Media ids are needed for the post-commit blob deletion below.
        var mediaIds = await db.MediaUploads
            .Where(m => deviceIds.Contains(m.UploaderDeviceId))
            .Select(m => m.Id)
            .ToListAsync(ct);

        var ids = new NpgsqlParameter("@ids", deviceIds.ToArray());

        // Space memberships go with the same rules as leaving (A7: manager
        // promotion, RekeyPending, MemberVersion) instead of the silent FK
        // cascade, which would leave a private channel without a manager and
        // the removed identity's keys unrotated.
        var spaceEvents = new SpaceChangeBatch();
        try { await spaces.LeaveAllSpacesAsync(deviceIds, spaceEvents, ct); }
        catch (SpaceException ex) { return ex.ToResult(); }
        // A deleted COMPANION leaves no space (its identity stays a
        // member), but what it signed there can no longer be verified:
        // those scopes get a pending rotation (see the method). Before the
        // device rows go, in the same transaction.
        await spaceChannels.FlagRekeyForLostSignersAsync(deviceIds, spaceEvents, ct);

        // The leave rules above revoked the identity's invites; the rows
        // themselves name it (CreatedBy has no FK), so they go now instead of
        // after the 30-day purge. Its staged rekeys can never commit.
        await db.SpaceInvites.Where(i => deviceIds.Contains(i.CreatedBy)).ExecuteDeleteAsync(ct);
        await db.SpaceRekeys.Where(r => deviceIds.Contains(r.StartedBy)).ExecuteDeleteAsync(ct);

        // Channel.FollowerCount is denormalized (see the WARNING comment on
        // ChannelFollower in AppDbContext.OnModelCreating) — a plain cascade
        // delete of ChannelFollower rows would leave it too high. Decrement it
        // with one set-based UPDATE (not a per-row loop) BEFORE the cascade
        // removes the ChannelFollower rows it joins against. One row per
        // (channel, device), so a channel followed by two deleted devices
        // drops by two: the UPDATE ... FROM aggregates per channel.
        await db.Database.ExecuteSqlRawAsync(
            """
            UPDATE "Channels" c SET "FollowerCount" = c."FollowerCount" - f.n
            FROM (SELECT "ChannelId", COUNT(*)::int AS n FROM "ChannelFollowers"
                  WHERE "DeviceId" = ANY(@ids) GROUP BY "ChannelId") f
            WHERE f."ChannelId" = c."ChannelId"
            """,
            [ids], ct);

        // QueuedMessage has no FK to Device (RecipientId/SenderId are plain
        // columns, messages must outlive an unrelated device's deletion) so
        // it is not cascaded and must be cleared explicitly in both directions.
        //
        // ONE exception to "what the device sent goes with it" (1.6.0, V2b):
        // a key hand-off the deleted COMPANION queued for another device of
        // its own identity stays until that device collects it. WHY: for a
        // space the companion created while the phone was off, that queued
        // row is the only copy of the space key anywhere. It is not the
        // deleted device's data, it is the surviving identity's. Deleting it
        // left the space unreadable for good (the pending rotation needs the
        // current key). The server cannot read the row, so it is recognized
        // by how it was accepted: through a checked relay (BoundIdentityId
        // set), bound to the identity the sender is a companion of RIGHT NOW
        // (the device rows still exist here and the list lock is held), for
        // a recipient that still is a device of that identity and is not
        // deleted in this call, and not yet collected. Everything else the
        // device sent is deleted as before: messages to other people, keys
        // for other members (they ask another holder), and everything when
        // the whole identity goes (the primary is never a list member, and
        // its companions are recipients of this call). The kept row keeps
        // its expiry and every delivery check (BindingHoldsAsync).
        await db.Database.ExecuteSqlRawAsync(
            """
            DELETE FROM "QueuedMessages" q
            WHERE q."RecipientId" = ANY(@ids)
               OR (q."SenderId" = ANY(@ids) AND NOT (
                    q."BoundIdentityId" IS NOT NULL
                    AND q."AcknowledgedAt" IS NULL
                    AND q."GroupId" IS NULL
                    AND NOT (q."BoundIdentityId" = ANY(@ids))
                    AND EXISTS (SELECT 1 FROM "DeviceListMembers" s
                                WHERE s."DeviceId" = q."SenderId" AND s."PrimaryDeviceId" = q."BoundIdentityId")
                    AND (q."RecipientId" = q."BoundIdentityId"
                         OR EXISTS (SELECT 1 FROM "DeviceListMembers" r
                                    WHERE r."DeviceId" = q."RecipientId"
                                      AND r."PrimaryDeviceId" = q."BoundIdentityId"))))
            """,
            [new NpgsqlParameter("@ids", deviceIds.ToArray())], ct);

        // Go-live S10: reports this device filed stay as moderation records,
        // but the contact e-mail it gave is the one piece that still points
        // at the person, so it goes with the device.
        await db.ChannelReports.Where(r => deviceIds.Contains(r.ReporterDeviceId) && r.ContactEmail != null)
            .ExecuteUpdateAsync(u => u.SetProperty(r => r.ContactEmail, (string?)null), ct);
        await db.UserReports.Where(r => deviceIds.Contains(r.ReporterDeviceId) && r.ContactEmail != null)
            .ExecuteUpdateAsync(u => u.SetProperty(r => r.ContactEmail, (string?)null), ct);

        // Deleting the Device row cascades (DB-level ON DELETE CASCADE, see
        // AppDbContext): OneTimePreKeys, AccountDevices, GroupMembers,
        // ChannelFollowers, ChannelReactions, ChannelPollVotes, ChannelAdmins,
        // ConversationMutes, DeviceLists/Members and UserBlocks (both sides).
        // The push and VoIP tokens are columns of the Device row itself.
        // Groups the device CREATED (Group.CreatedBy) and channels OWNED
        // through its account are untouched — CreatedBy is informational-only
        // (not a FK) and channel ownership comes from OwnerAccountId, not the
        // device, so both survive the device's deletion by design.
        await db.Database.ExecuteSqlRawAsync(
            """DELETE FROM "Devices" WHERE "DeviceId" = ANY(@ids)""",
            [new NpgsqlParameter("@ids", deviceIds.ToArray())], ct);

        // MediaUploads has no FK to Device (rows must be deleted together with
        // their blobs, a cascade cannot do that), so it is cleared explicitly.
        await db.MediaUploads.Where(m => deviceIds.Contains(m.UploaderDeviceId)).ExecuteDeleteAsync(ct);

        await tx.CommitAsync(ct);

        await http.RequestServices.GetRequiredService<ChannelMutationService>().PublishAsync(spaceEvents);
        // Group calls: a deleted device leaves the call it was in at once
        // (its member rows went with it, so it is no longer in the audience),
        // and so does a companion left behind without its primary.
        await http.RequestServices.GetRequiredService<GroupCallService>()
            .ReconcileDevicesAsync(deviceIds.Concat(orphanedCompanions));
        await DeleteMediaBlobsAsync(mediaIds, blobService, loggerFactory, "device", deviceId, ct);
        return Results.NoContent();
    }

    // -----------------------------------------------------------------------
    // DELETE /accounts/{accountId}
    // -----------------------------------------------------------------------
    private static async Task<IResult> DeleteAccount(
        Guid accountId, [FromBody] DeleteAccountRequest request, ClaimsPrincipal user, AppDbContext db,
        BlobServiceClient blobService, ChannelService channels, ILoggerFactory loggerFactory,
        BusinessModeOptions businessMode, HttpContext http, CancellationToken ct)
    {
        if (!await AccountEndpoints.IsLinkedAsync(user, accountId, db, ct)) return Results.Forbid();

        var account = await db.Accounts.FirstOrDefaultAsync(a => a.AccountId == accountId, ct);
        if (account is null) return Results.NotFound();

        // Proof of possession of the account's own auth key — deletion is
        // irreversible, so a stolen JWT alone (which only proves the DEVICE's
        // identity) must not be enough. Same check LinkDevice uses.
        byte[] key;
        try { key = Convert.FromBase64String(request.AuthKey ?? ""); }
        catch (FormatException) { return Results.Forbid(); }
        if (key.Length == 0 || !await AccountEndpoints.VerifyAuthKeyAsync(key, account.AuthKeyHash))
            return Results.Forbid();

        // An organization owner cannot be deleted today — there is no
        // ownership-transfer flow (see Organization.cs), so deleting the
        // owner's account would orphan the organization. Membership rows of
        // OTHER organizations are append-only history and are left alone,
        // same reasoning as the device auditor check above.
        if (businessMode.Enabled)
        {
            var auditDb = http.RequestServices.GetRequiredService<AuditDbContext>();
            var ownsOrg = await auditDb.OrgMembers
                .AnyAsync(m => m.AccountId == accountId && m.Role == OrgRole.Owner && m.RemovedAt == null, ct);
            if (ownsOrg)
                return Results.Conflict(new { error = "Account owns an organization.", code = "account_owns_organization" });
        }

        // Channels owned by this account go through the existing soft-delete
        // path (tombstone + hub ChannelDeleted event) — reusing ChannelService
        // instead of duplicating that logic here. Each call commits on its
        // own; that is fine, these are independent aggregates from the account
        // row deleted in the transaction below.
        var ownedChannels = await db.Channels
            .Where(c => c.OwnerAccountId == accountId && c.DeletedAt == null)
            .ToListAsync(ct);
        foreach (var channel in ownedChannels)
            await channels.DeleteChannelAsync(channel, ct);

        // Backup blob paths are needed AFTER the DB transaction commits (Blob
        // deletion happens post-commit, see below) — capture them first.
        var backupBlobPaths = await db.Backups
            .Where(b => b.AccountId == accountId)
            .Select(b => b.BlobPath)
            .ToListAsync(ct);

        // Encrypted media of every device linked to the account (spec 2.7).
        // Collected BEFORE the transaction: deleting the Account row cascades
        // the AccountDevices links, after that nothing ties the devices to it.
        var linkedDeviceIds = await db.AccountDevices
            .Where(ad => ad.AccountId == accountId)
            .Select(ad => ad.DeviceId)
            .ToListAsync(ct);
        var mediaIds = await db.MediaUploads
            .Where(m => linkedDeviceIds.Contains(m.UploaderDeviceId))
            .Select(m => m.Id)
            .ToListAsync(ct);

        await using (var tx = await db.Database.BeginTransactionAsync(ct))
        {
            await db.MediaUploads.Where(m => mediaIds.Contains(m.Id)).ExecuteDeleteAsync(ct);

            // Devices themselves are NOT deleted — losing account registration
            // just makes them anonymous again, per the brief. Deleting the
            // Account row cascades AccountDevices (the links) and Backups
            // (metadata rows) — both configured OnDelete(Cascade) in AppDbContext.
            await db.Database.ExecuteSqlRawAsync(
                """DELETE FROM "Accounts" WHERE "AccountId" = @accountId""",
                [new NpgsqlParameter("@accountId", accountId)], ct);

            await tx.CommitAsync(ct);
        }

        // Blob deletion runs AFTER the DB commit: if it fails here the account
        // is already gone and cannot be un-deleted to retry cleanly, so a
        // failure leaves an orphaned blob for ops cleanup rather than
        // resurrecting account state to paper over a storage hiccup. It MUST
        // be logged: the blob is an (encrypted) backup of a data subject who
        // asked to be erased, and nothing else would ever point at it again.
        var logger = loggerFactory.CreateLogger("CallType.Api.Privacy");
        var containerClient = blobService.GetBlobContainerClient(BackupContainerName);
        foreach (var blobPath in backupBlobPaths)
        {
            var relativePath = blobPath.StartsWith($"{BackupContainerName}/")
                ? blobPath[($"{BackupContainerName}/".Length)..]
                : blobPath;
            try
            {
                await containerClient.GetBlobClient(relativePath).DeleteIfExistsAsync(cancellationToken: ct);
            }
            catch (Exception ex)
            {
                // Best-effort: the account row is already committed as deleted.
                // The path holds ids only (no e-mail, no content).
                logger.LogError(ex, "Backup blob {BlobPath} of deleted account {AccountId} could not be removed; delete it manually.",
                    relativePath, accountId);
            }
        }

        await DeleteMediaBlobsAsync(mediaIds, blobService, loggerFactory, "account", accountId, ct);
        return Results.NoContent();
    }

    /// <summary>
    /// Post-commit, best-effort deletion of media blobs whose rows are already
    /// gone (same pattern and reasoning as the backup blobs above): a failure
    /// cannot be retried by MediaCleanupService anymore (no row points at the
    /// blob), so it is logged for manual removal. Only random ids are logged.
    /// </summary>
    private static async Task DeleteMediaBlobsAsync(
        List<Guid> mediaIds, BlobServiceClient blobService, ILoggerFactory loggerFactory,
        string subjectKind, Guid subjectId, CancellationToken ct)
    {
        var logger = loggerFactory.CreateLogger("CallType.Api.Privacy");
        foreach (var mediaId in mediaIds)
        {
            try
            {
                await MediaBlobStore.DeleteWithBlocksAsync(MediaBlobStore.GetBlob(blobService, mediaId), ct);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                logger.LogError(ex, "Media blob {MediaId} of deleted {SubjectKind} {SubjectId} could not be removed; delete it manually.",
                    mediaId, subjectKind, subjectId);
            }
        }
    }

    // -----------------------------------------------------------------------
    // GET /accounts/{accountId}/export
    // -----------------------------------------------------------------------
    private static async Task<IResult> ExportAccount(
        Guid accountId, ClaimsPrincipal user, AppDbContext db,
        BusinessModeOptions businessMode, HttpContext http, CancellationToken ct)
    {
        if (!await AccountEndpoints.IsLinkedAsync(user, accountId, db, ct)) return Results.Forbid();

        var account = await db.Accounts.AsNoTracking().FirstOrDefaultAsync(a => a.AccountId == accountId, ct);
        if (account is null) return Results.NotFound();

        var deviceIds = await db.AccountDevices
            .Where(ad => ad.AccountId == accountId)
            .Select(ad => ad.DeviceId)
            .ToListAsync(ct);

        var devices = await db.AccountDevices
            .Where(ad => ad.AccountId == accountId)
            .Join(db.Devices, ad => ad.DeviceId, d => d.DeviceId, (ad, d) => new
            {
                deviceId = d.DeviceId,
                userHandle = d.UserHandle,
                createdAt = d.CreatedAt,
                lastSeenAt = d.LastSeenAt,
                isBot = d.IsBot,
                hasPushToken = d.PushToken != null,
                linkedAt = ad.LinkedAt
            })
            .ToListAsync(ct);

        var backups = await db.Backups
            .Where(b => b.AccountId == accountId)
            .Select(b => new { id = b.Id, blobPath = b.BlobPath, sizeBytes = b.SizeBytes, status = b.Status.ToString(), createdAt = b.CreatedAt })
            .ToListAsync(ct);

        var ownedChannels = await db.Channels
            .Where(c => c.OwnerAccountId == accountId)
            .Select(c => new { channelId = c.ChannelId, handle = c.Handle, name = c.Name, createdAt = c.CreatedAt, deletedAt = c.DeletedAt })
            .ToListAsync(ct);

        object? organizations = null;
        if (businessMode.Enabled)
        {
            var auditDb = http.RequestServices.GetRequiredService<AuditDbContext>();
            var memberships = await auditDb.OrgMembers.AsNoTracking()
                .Where(m => m.AccountId == accountId)
                .Select(m => new { organizationId = m.OrganizationId, role = m.Role.ToString(), addedAt = m.AddedAt, removedAt = m.RemovedAt })
                .ToListAsync(ct);
            var enrollments = await auditDb.OrgEnrollments.AsNoTracking()
                .Where(e => e.AccountId == accountId)
                .Select(e => new { organizationId = e.OrganizationId, deviceId = e.DeviceId, enrolledAt = e.EnrolledAt, revokedAt = e.RevokedAt })
                .ToListAsync(ct);
            organizations = new { memberships, enrollments };
        }

        var scope = await DeviceScopeAsync(deviceIds, db, ct);
        // A dictionary keeps the key order of the previous anonymous object;
        // the go-live keys (groups, mutes, blocks, userReportsFiled) are additive.
        var export = new Dictionary<string, object?>
        {
            ["account"] = new { accountId = account.AccountId, email = account.Email, createdAt = account.CreatedAt },
            ["devices"] = devices,
            ["backups"] = backups,
            ["media"] = scope["media"],
            ["channelsOwned"] = ownedChannels,
        };
        foreach (var (key, value) in scope)
            if (key != "media") export[key] = value;
        export["organizations"] = organizations;
        return Results.Ok(export);
    }

    // -----------------------------------------------------------------------
    // GET /devices/{deviceId}/export (go-live S11)
    // -----------------------------------------------------------------------
    // The access right (GDPR Art. 15) is not reserved for registered users:
    // an anonymous device is a data subject too, so it gets the same
    // device-scope data as the account export, without account and backups.
    private static async Task<IResult> ExportDevice(
        Guid deviceId, ClaimsPrincipal user, AppDbContext db, CancellationToken ct)
    {
        if (AccountEndpoints.CallerDeviceId(user) != deviceId) return Results.Forbid();
        var device = await db.Devices.AsNoTracking()
            .Where(d => d.DeviceId == deviceId)
            .Select(d => new
            {
                deviceId = d.DeviceId,
                userHandle = d.UserHandle,
                displayName = d.DisplayName,
                createdAt = d.CreatedAt,
                lastSeenAt = d.LastSeenAt,
                isBot = d.IsBot,
                hasPushToken = d.PushToken != null,
                pushPlatform = d.PushPlatform,
                pushLocale = d.PushLocale,
                hasVoipPushToken = d.VoipPushToken != null
            })
            .FirstOrDefaultAsync(ct);
        if (device is null) return Results.NotFound();

        var linkedAccounts = await db.AccountDevices.AsNoTracking()
            .Where(ad => ad.DeviceId == deviceId)
            .Select(ad => new { accountId = ad.AccountId, linkedAt = ad.LinkedAt })
            .ToListAsync(ct);

        var export = new Dictionary<string, object?> { ["device"] = device, ["linkedAccounts"] = linkedAccounts };
        foreach (var (key, value) in await DeviceScopeAsync([deviceId], db, ct))
            export[key] = value;
        return Results.Ok(export);
    }

    /// <summary>
    /// What the server holds about a set of devices, shared by both exports.
    /// Message bodies are never included (see the queuedMessages note).
    /// </summary>
    private static async Task<Dictionary<string, object?>> DeviceScopeAsync(
        List<Guid> deviceIds, AppDbContext db, CancellationToken ct)
    {
        // Encrypted media uploaded by the devices: metadata only (the
        // server has no key; the content is ciphertext and short-lived).
        var media = await db.MediaUploads
            .Where(m => deviceIds.Contains(m.UploaderDeviceId))
            .OrderBy(m => m.CreatedAt)
            .Select(m => new { id = m.Id, sizeBytes = m.SizeBytes, status = m.Status, createdAt = m.CreatedAt, expiresAt = m.ExpiresAt })
            .ToListAsync(ct);

        var administeredChannels = await db.ChannelAdmins
            .Where(a => deviceIds.Contains(a.DeviceId))
            .Select(a => new { channelId = a.ChannelId, addedAt = a.AddedAt })
            .ToListAsync(ct);

        var follows = await db.ChannelFollowers
            .Where(f => deviceIds.Contains(f.DeviceId))
            .Select(f => new { channelId = f.ChannelId })
            .ToListAsync(ct);

        // Reports filed BY the subject's own devices: reporter identity is
        // otherwise never exposed by the API, but it is the subject's own data
        // here (GDPR export scope), so it is the one place ReporterDeviceId leaks.
        var reportsFiled = await db.ChannelReports
            .Where(r => deviceIds.Contains(r.ReporterDeviceId))
            .Select(r => new
            {
                reportId = r.Id, channelId = r.ChannelId, postId = r.PostId, reason = r.Reason, createdAt = r.CreatedAt,
                // Moderation fields: what the subject told us (category, contact
                // e-mail, good-faith statement) and the outcome of their report.
                // The operator's decision itself is an operator record, not
                // the reporter's personal data, so only its result is included.
                category = r.Category, contactEmail = r.ContactEmail, goodFaith = r.GoodFaith,
                status = r.Status, resolvedAt = r.ResolvedAt
            })
            .ToListAsync(ct);

        // Multi-device: the signed lists these devices are part of, as a
        // primary or as a companion. The payload is the subject's own data
        // (their device IDs and public keys).
        var deviceLists = await db.DeviceLists
            .Where(l => deviceIds.Contains(l.PrimaryDeviceId) || l.Members.Any(m => deviceIds.Contains(m.DeviceId)))
            .Select(l => new { primaryDeviceId = l.PrimaryDeviceId, version = l.Version, payload = l.Payload, updatedAt = l.UpdatedAt })
            .ToListAsync(ct);

        // Queued message bodies are never exported — they also belong to the
        // conversation peer(s), who have not consented to this export. Only
        // a per-device count, matching the "note" field below.
        var queuedCounts = await db.QueuedMessages
            .Where(m => deviceIds.Contains(m.RecipientId))
            .GroupBy(m => m.RecipientId)
            .Select(g => new { deviceId = g.Key, queuedMessageCount = g.Count() })
            .ToListAsync(ct);

        // Go-live S11. Group names are encrypted (the server cannot read
        // them), so a membership is the group id, role and join time.
        var groups = await db.GroupMembers.AsNoTracking()
            .Where(m => deviceIds.Contains(m.DeviceId))
            .Select(m => new { groupId = m.GroupId, deviceId = m.DeviceId, role = m.Role, joinedAt = m.JoinedAt })
            .ToListAsync(ct);

        var mutes = await db.ConversationMutes.AsNoTracking()
            .Where(m => deviceIds.Contains(m.DeviceId))
            .Select(m => new { deviceId = m.DeviceId, groupId = m.GroupId, peerPrimaryDeviceId = m.PeerPrimaryDeviceId, mode = m.Mode, until = m.Until })
            .ToListAsync(ct);

        // Blocks are per identity: a companion's blocks are its primary's.
        var primaries = (await db.DeviceListMembers.AsNoTracking()
                .Where(m => deviceIds.Contains(m.DeviceId))
                .Select(m => m.PrimaryDeviceId)
                .ToListAsync(ct))
            .Concat(deviceIds).Distinct().ToList();
        var blocks = await db.UserBlocks.AsNoTracking()
            .Where(b => primaries.Contains(b.BlockerPrimaryId))
            .Select(b => new { blockedDeviceId = b.BlockedPrimaryId, createdAt = b.CreatedAt })
            .ToListAsync(ct);

        // The subject's own reports, including the evidence they chose to send.
        var userReports = await db.UserReports.AsNoTracking()
            .Where(r => deviceIds.Contains(r.ReporterDeviceId))
            .OrderBy(r => r.CreatedAt)
            .ToListAsync(ct);

        // Spaces: memberships with role and join provenance, the blob slots
        // and key commitments these devices wrote (ids and times only: the
        // content is end-to-end encrypted and belongs to the whole space),
        // and the published capability tokens.
        var spaceMemberships = await db.SpaceMembers.AsNoTracking()
            .Where(m => primaries.Contains(m.DeviceId))
            .Select(m => new { spaceId = m.SpaceId, deviceId = m.DeviceId, role = m.Role, joinedAt = m.JoinedAt,
                addedBy = m.AddedBy, inviteId = m.InviteId })
            .ToListAsync(ct);
        var spaceBlobsAuthored = await db.SpaceBlobs.AsNoTracking()
            .Where(b => deviceIds.Contains(b.UpdatedBy))
            .Select(b => new { spaceId = b.SpaceId, scopeId = b.ScopeId, kind = b.Kind, version = b.Version,
                authorRole = b.AuthorRole, updatedAt = b.UpdatedAt })
            .ToListAsync(ct);
        var spaceKeysSigned = await db.SpaceKeyEpochs.AsNoTracking()
            .Where(k => deviceIds.Contains(k.SignerDeviceId))
            .Select(k => new { spaceId = k.SpaceId, scopeId = k.ScopeId, epoch = k.Epoch, signerRole = k.SignerRole,
                createdAt = k.CreatedAt })
            .ToListAsync(ct);
        var spacesCreated = await db.Spaces.AsNoTracking()
            .Where(s => primaries.Contains(s.CreatedBy))
            .Select(s => new { spaceId = s.SpaceId, createdAt = s.CreatedAt, deletedAt = s.DeletedAt })
            .ToListAsync(ct);
        // Invite links the identity created (ids, limits and times; never the
        // auth token hash or the wrapped grant, which are key material) and
        // staged rotations it started.
        var spaceInvitesCreated = await db.SpaceInvites.AsNoTracking()
            .Where(i => primaries.Contains(i.CreatedBy))
            .Select(i => new { inviteId = i.InviteId, spaceId = i.SpaceId, createdAt = i.CreatedAt,
                expiresAt = i.ExpiresAt, maxUses = i.MaxUses, uses = i.Uses, revokedAt = i.RevokedAt,
                allowBots = i.AllowBots })
            .ToListAsync(ct);
        var spaceRekeysStarted = await db.SpaceRekeys.AsNoTracking()
            .Where(r => deviceIds.Contains(r.StartedBy))
            .Select(r => new { rekeyId = r.RekeyId, spaceId = r.SpaceId, scopeId = r.ScopeId, epoch = r.Epoch,
                startedAt = r.StartedAt, expiresAt = r.ExpiresAt })
            .ToListAsync(ct);
        var capabilities = await db.Devices.AsNoTracking()
            .Where(d => deviceIds.Contains(d.DeviceId) && d.Capabilities != null)
            .Select(d => new { deviceId = d.DeviceId, capabilities = d.Capabilities })
            .ToListAsync(ct);

        return new Dictionary<string, object?>
        {
            // Status lower-case like the media API ("uploading"/"completed"/"deleted").
            ["media"] = media.Select(m => new { m.id, m.sizeBytes, status = m.status.ToString().ToLowerInvariant(), m.createdAt, m.expiresAt }).ToList(),
            ["channelsAdministered"] = administeredChannels,
            ["channelsFollowed"] = follows,
            ["channelReportsFiled"] = reportsFiled,
            ["deviceLists"] = deviceLists.Select(l => new { l.primaryDeviceId, l.version, payload = Convert.ToBase64String(l.payload), l.updatedAt }).ToList(),
            ["queuedMessages"] = new
            {
                note = "Counts only: message bodies are opaque, end-to-end encrypted and also belong to the sender/recipient peer, so they are never included in an export.",
                perDevice = queuedCounts
            },
            ["groups"] = groups,
            ["mutes"] = mutes,
            ["blocks"] = blocks,
            ["userReportsFiled"] = userReports.Select(r => new
            {
                reportId = r.Id, reportedDeviceId = r.ReportedPrimaryId, reportedHandle = r.ReportedHandle,
                groupId = r.GroupId, category = r.Category, reason = r.Reason,
                messages = System.Text.Json.JsonSerializer.Deserialize<System.Text.Json.JsonElement>(r.EvidenceJson),
                contactEmail = r.ContactEmail, goodFaith = r.GoodFaith, status = r.Status,
                createdAt = r.CreatedAt, resolvedAt = r.ResolvedAt
            }).ToList(),
            ["spaces"] = new
            {
                memberships = spaceMemberships, created = spacesCreated, blobsAuthored = spaceBlobsAuthored,
                keysSigned = spaceKeysSigned, invitesCreated = spaceInvitesCreated,
                rekeysStarted = spaceRekeysStarted
            },
            ["profileAvatars"] = await db.ProfileAvatars.AsNoTracking()
                .Where(p => primaries.Contains(p.IdentityId))
                .Select(p => new { identityId = p.IdentityId, id = p.AvatarId, version = p.Version,
                    size = p.Ciphertext == null ? 0 : p.Ciphertext.Length, updatedAt = p.UpdatedAt })
                .ToListAsync(ct),
            ["capabilities"] = capabilities
        };
    }
}

// ---------------------------------------------------------------------------
// Request DTOs
// ---------------------------------------------------------------------------

public record DeleteAccountRequest(string? AuthKey);
