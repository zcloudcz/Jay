// ---------------------------------------------------------------------------
// DeviceEndpoints.cs — Device registration and key bundle API
// ---------------------------------------------------------------------------
// These endpoints handle the first step of the X3DH key agreement protocol:
// 1. POST /devices  — A new device joins the network by uploading its key
//    material and receiving a unique human-readable handle.
// 2. GET  /devices/{id}/key-bundle — Another device fetches the key bundle
//    needed to initiate an encrypted session (X3DH handshake).
//
// The server never sees plaintext messages; it only brokers public keys.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Caching.Memory;
using Npgsql;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;

namespace CallType.Api.Endpoints;

public static class DeviceEndpoints
{
    /// <summary>
    /// Registers all device-related routes on the application pipeline.
    /// Called from Program.cs to keep the entry point lean.
    /// </summary>
    public static WebApplication MapDeviceEndpoints(this WebApplication app)
    {
        // Device registration is public — new devices don't have credentials yet.
        app.MapPost("/devices", RegisterDevice).AllowAnonymous().RequireRateLimiting("api");
        // Key bundle fetch requires auth — only registered devices should be able
        // to look up other devices' keys to prevent key-bundle enumeration.
        app.MapGet("/devices/{id:guid}/key-bundle", GetKeyBundle).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/devices/by-handle/{handle}", FindDeviceByHandle).RequireAuthorization().RequireRateLimiting("api");
        // Push token registration: only the device itself (Caller == {id}).
        // Uses PUT because the token is idempotent (setting the same token
        // twice is a no-op); DELETE turns pushes off (logout, setting off).
        app.MapPut("/devices/{id:guid}/push-token", UpdatePushToken).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/devices/{id:guid}/push-token", DeletePushToken).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/devices/{id:guid}/voip-token", UpdateVoipToken).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/devices/{id:guid}/voip-token", DeleteVoipToken).RequireAuthorization().RequireRateLimiting("api");
        // Display name is opt-in metadata the device owner sets for itself — only
        // the authenticated caller matching {id} may change it (see Caller check
        // in UpdateProfile).
        app.MapPut("/devices/{id:guid}/profile", UpdateProfile).RequireAuthorization().RequireRateLimiting("api");
        // Reverse of by-handle: a chat only knows the peer's device id, but a
        // contact row needs the handle. Same fields as by-handle, nothing more.
        app.MapGet("/devices/{id:guid}/profile", GetDeviceProfile).RequireAuthorization().RequireRateLimiting("api");
        // Bot commands: written only by the bot device itself, readable by any
        // authenticated device (the "/" menu of whoever chats with the bot).
        app.MapPut("/devices/{id:guid}/bot-commands", PutBotCommands).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/devices/{id:guid}/bot-commands", GetBotCommands).RequireAuthorization().RequireRateLimiting("api");
        // Bot run options (arch-steering-model.md 2.2): written only by the
        // bot itself, read through the "run" field of GET bot-commands.
        app.MapPut("/devices/{id:guid}/bot-run-options", PutBotRunOptions).RequireAuthorization().RequireRateLimiting("api");
        // Bot inbound policy (bot-access A1): read AND written only by the bot
        // itself, because the owner list is exactly what A2 must not reveal.
        app.MapPut("/devices/{id:guid}/bot-policy", PutBotPolicy).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/devices/{id:guid}/bot-policy", GetBotPolicy).RequireAuthorization().RequireRateLimiting("api");
        // One-time pre-key replenishment (bot-access A6), self only.
        app.MapGet("/devices/{id:guid}/one-time-prekeys/count", GetOneTimePreKeyCount).RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/devices/{id:guid}/one-time-prekeys", AddOneTimePreKeys).RequireAuthorization().RequireRateLimiting("api");
        return app;
    }

    private static Guid Caller(ClaimsPrincipal user) => Guid.TryParse(
        user.FindFirstValue(ClaimTypes.NameIdentifier) ?? user.FindFirstValue("sub"), out var id) ? id : Guid.Empty;

    // -----------------------------------------------------------------------
    // POST /devices — Register a new device
    // -----------------------------------------------------------------------
    private static async Task<IResult> RegisterDevice(
        RegisterDeviceRequest request,
        AppDbContext db,
        CancellationToken ct)
    {
        // --- Validation ---------------------------------------------------
        // Both keys are mandatory for X3DH. Without them no peer can
        // establish an encrypted session with this device.
        if (string.IsNullOrWhiteSpace(request.IdentityKey) ||
            string.IsNullOrWhiteSpace(request.SignedPreKey))
        {
            return Results.BadRequest(new { error = "IdentityKey and SignedPreKey are required." });
        }

        byte[] identityKeyBytes;
        byte[] signedPreKeyBytes;

        try
        {
            identityKeyBytes = Convert.FromBase64String(request.IdentityKey);
            signedPreKeyBytes = Convert.FromBase64String(request.SignedPreKey);
        }
        catch (FormatException)
        {
            return Results.BadRequest(new { error = "IdentityKey and SignedPreKey must be valid base64." });
        }

        // Zero-length keys are technically valid base64 ("") but useless
        // for cryptographic purposes — reject them explicitly.
        if (identityKeyBytes.Length == 0 || signedPreKeyBytes.Length == 0)
        {
            return Results.BadRequest(new { error = "IdentityKey and SignedPreKey must not be empty." });
        }

        byte[]? signingKey = null;
        byte[]? signature = null;
        if (request.SigningKey is not null || request.Signature is not null)
        {
            try
            {
                signingKey = Convert.FromBase64String(request.SigningKey ?? "");
                signature = Convert.FromBase64String(request.Signature ?? "");
            }
            catch (FormatException)
            {
                return Results.BadRequest(new { error = "Signing key and signature must be base64." });
            }
            if (signingKey.Length != 32 || signature.Length != 64 || identityKeyBytes.Length != 32 || signedPreKeyBytes.Length != 32)
                return Results.BadRequest(new { error = "Invalid signed identity bundle lengths." });
        }

        // --- Handle generation --------------------------------------------
        var userHandle = await GenerateUniqueHandle(db, ct);

        // --- Generate device secret -----------------------------------------
        // The device secret is a 32-byte random value returned to the client
        // exactly once (in this response). Only the SHA-256 hash is stored.
        // This is the credential the device uses to obtain JWTs via /auth/token.
        var deviceSecret = RandomNumberGenerator.GetBytes(32);
        var deviceSecretHash = System.Security.Cryptography.SHA256.HashData(deviceSecret);

        // --- Build the Device entity --------------------------------------
        var now = DateTimeOffset.UtcNow;
        var device = new Device
        {
            DeviceId = Guid.NewGuid(),
            UserHandle = userHandle,
            IdentityKey = identityKeyBytes,
            SignedPreKey = signedPreKeyBytes,
            SigningKey = signingKey,
            Signature = signature,
            DeviceSecretHash = deviceSecretHash,
            // Self-declared at registration and never updated afterwards — no
            // endpoint writes this column, so a human contact cannot silently
            // turn into a bot (or hide that it is one) later.
            IsBot = request.IsBot,
            CreatedAt = now,
            LastSeenAt = now
        };

        // --- Store one-time pre-keys if provided --------------------------
        if (request.OneTimePreKeys is { Count: > 0 })
        {
            foreach (var otk in request.OneTimePreKeys)
            {
                if (string.IsNullOrWhiteSpace(otk.PublicKey))
                    return Results.BadRequest(new { error = "OneTimePreKey PublicKey must not be null or empty." });

                byte[] otkBytes;
                try
                {
                    otkBytes = Convert.FromBase64String(otk.PublicKey);
                }
                catch (FormatException)
                {
                    return Results.BadRequest(new { error = $"OneTimePreKey with KeyId {otk.KeyId} has invalid base64." });
                }

                if (otkBytes.Length == 0)
                    return Results.BadRequest(new { error = $"OneTimePreKey with KeyId {otk.KeyId} must not be empty." });

                device.OneTimePreKeys.Add(new OneTimePreKey
                {
                    DeviceId = device.DeviceId,
                    KeyId = otk.KeyId,
                    PublicKey = otkBytes
                });
            }
        }

        db.Devices.Add(device);

        // --- Persist with collision retry (Fix 3: TOCTOU) ----------------
        // The pre-check in GenerateUniqueHandle reduces collisions but a
        // concurrent registration could still insert the same handle between
        // the AnyAsync check and our SaveChanges. Catch the unique-constraint
        // violation and retry with a fresh handle.
        const int maxSaveAttempts = 3;
        for (var saveAttempt = 0; saveAttempt < maxSaveAttempts; saveAttempt++)
        {
            try
            {
                await db.SaveChangesAsync(ct);
                break; // success
            }
            catch (DbUpdateException ex)
                when (ex.InnerException is PostgresException { SqlState: PostgresErrorCodes.UniqueViolation })
            {
                if (saveAttempt == maxSaveAttempts - 1)
                    throw; // exhausted retries — let it bubble up

                // Detach the failed tracker state and regenerate the handle.
                db.ChangeTracker.Clear();

                device.UserHandle = await GenerateUniqueHandle(db, ct);

                db.Devices.Add(device);
            }
        }

        // Return the raw secret as base64. This is the ONLY time the client
        // will ever see the secret — it is not stored on the server.
        return Results.Created(
            $"/devices/{device.DeviceId}",
            new RegisterDeviceResponse(device.DeviceId, device.UserHandle, Convert.ToBase64String(deviceSecret)));
    }

    // -----------------------------------------------------------------------
    // GET /devices/{id}/key-bundle — Fetch key bundle for X3DH handshake
    // -----------------------------------------------------------------------
    // How many one-time pre-keys one caller DEVICE may take from one target
    // device per window (bot-access A6). Beyond that the bundle comes without
    // a one-time key: X3DH still works on the signed pre-key alone, so a
    // legitimate repeat (reinstall, session reset) never fails, while one
    // device can no longer drain a bot's whole pool in a minute through the
    // shared "api" bucket (100 requests/min). Per device, not per identity:
    // every companion of a user needs its own session with the target.
    internal const int OneTimePreKeysPerCallerPerWindow = 5;
    internal static readonly TimeSpan OneTimePreKeyWindow = TimeSpan.FromHours(1);

    private static async Task<IResult> GetKeyBundle(
        Guid id,
        ClaimsPrincipal user,
        AppDbContext db,
        IMemoryCache cache,
        CancellationToken ct)
    {
        // Load device WITHOUT OTKs — the atomic SQL below handles OTK consumption.
        var device = await db.Devices
            .FirstOrDefaultAsync(d => d.DeviceId == id, ct);

        if (device is null)
            return Results.NotFound(new { error = "Device not found." });

        // Atomically consume one OTK using DELETE ... RETURNING so two
        // concurrent requests can never consume the same key. FOR UPDATE
        // SKIP LOCKED ensures waiters grab the next available key instead
        // of blocking or duplicating.
        OneTimePreKeyDto? oneTimePreKeyDto = null;

        // In-memory counter: one App Service instance today; with several
        // instances each would allow its own budget, which still bounds it.
        // Fixed window from the first fetch (absolute expiry, not sliding),
        // so the budget really refills. Counted before consuming, so parallel
        // requests cannot overshoot it.
        var budget = cache.GetOrCreate($"otk-budget:{Caller(user)}:{id}", entry =>
        {
            entry.AbsoluteExpirationRelativeToNow = OneTimePreKeyWindow;
            return new System.Runtime.CompilerServices.StrongBox<int>(0);
        })!;
        if (Interlocked.Increment(ref budget.Value) > OneTimePreKeysPerCallerPerWindow)
            return Results.Ok(BundleOf(device, null));

        var consumed = await db.Database.SqlQueryRaw<OtkResult>(
            """
            DELETE FROM "OneTimePreKeys"
            WHERE "Id" = (
                SELECT "Id" FROM "OneTimePreKeys"
                WHERE "DeviceId" = @deviceId
                ORDER BY "Id"
                LIMIT 1
                FOR UPDATE SKIP LOCKED
            )
            RETURNING "Id", "KeyId", "PublicKey"
            """,
            new NpgsqlParameter("@deviceId", id))
            .ToListAsync(ct);

        if (consumed.Count > 0)
        {
            var otk = consumed[0];
            oneTimePreKeyDto = new OneTimePreKeyDto(otk.KeyId, Convert.ToBase64String(otk.PublicKey));
        }

        return Results.Ok(BundleOf(device, oneTimePreKeyDto));
    }

    private static KeyBundleResponse BundleOf(Device device, OneTimePreKeyDto? oneTimePreKey) => new(
        device.DeviceId,
        Convert.ToBase64String(device.IdentityKey),
        Convert.ToBase64String(device.SignedPreKey),
        oneTimePreKey,
        device.SigningKey is null ? null : Convert.ToBase64String(device.SigningKey),
        device.Signature is null ? null : Convert.ToBase64String(device.Signature),
        device.IsBot,
        device.DisplayName);

    // -----------------------------------------------------------------------
    // One-time pre-key replenishment (bot-access A6)
    // -----------------------------------------------------------------------
    /// <summary>Most one-time pre-keys one POST may add.</summary>
    internal const int MaxOneTimePreKeysPerUpload = 100;

    /// <summary>
    /// Most one-time pre-keys a device may have stored at once: a bounded
    /// row count per device, and twice the registration batch of 100 leaves
    /// room to top up before the pool runs dry.
    /// </summary>
    internal const int MaxStoredOneTimePreKeys = 200;

    private static async Task<IResult> GetOneTimePreKeyCount(Guid id, ClaimsPrincipal user, AppDbContext db,
        CancellationToken ct)
    {
        if (Caller(user) != id)
            return Results.Forbid();
        var count = await db.OneTimePreKeys.CountAsync(k => k.DeviceId == id, ct);
        return Results.Ok(new OneTimePreKeyCountResponse(count));
    }

    private static async Task<IResult> AddOneTimePreKeys(Guid id, AddOneTimePreKeysRequest request,
        ClaimsPrincipal user, AppDbContext db, CancellationToken ct)
    {
        // Only the device itself: these keys must match private keys only it holds.
        if (Caller(user) != id)
            return Results.Forbid();
        var input = request.OneTimePreKeys ?? [];
        if (input.Count is 0 or > MaxOneTimePreKeysPerUpload)
            return PreKeyProblem($"Between 1 and {MaxOneTimePreKeysPerUpload} keys per request.");
        var keys = new List<OneTimePreKey>(input.Count);
        foreach (var otk in input)
        {
            byte[] bytes;
            try { bytes = Convert.FromBase64String(otk?.PublicKey ?? ""); }
            catch (FormatException) { return PreKeyProblem("publicKey must be base64."); }
            if (otk is null || otk.KeyId <= 0 || bytes.Length != 32)
                return PreKeyProblem("Each key needs a positive keyId and a 32-byte publicKey.");
            keys.Add(new OneTimePreKey { DeviceId = id, KeyId = otk.KeyId, PublicKey = bytes });
        }
        var ids = keys.Select(k => k.KeyId).ToList();
        if (ids.Distinct().Count() != ids.Count
            || await db.OneTimePreKeys.AnyAsync(k => k.DeviceId == id && ids.Contains(k.KeyId), ct))
            return Results.Problem(title: "Duplicate key id", statusCode: StatusCodes.Status409Conflict,
                extensions: new Dictionary<string, object?> { ["error"] = "duplicate_key_id" });
        var stored = await db.OneTimePreKeys.CountAsync(k => k.DeviceId == id, ct);
        if (stored + keys.Count > MaxStoredOneTimePreKeys)
            return PreKeyProblem($"At most {MaxStoredOneTimePreKeys} keys may be stored; {stored} are.");
        db.OneTimePreKeys.AddRange(keys);
        await db.SaveChangesAsync(ct);
        return Results.Ok(new OneTimePreKeyCountResponse(stored + keys.Count));
    }

    private static IResult PreKeyProblem(string detail) => Results.Problem(title: "Invalid one-time pre-keys",
        detail: detail, statusCode: StatusCodes.Status400BadRequest,
        extensions: new Dictionary<string, object?> { ["error"] = "invalid_prekeys" });

    // -----------------------------------------------------------------------
    // PUT/GET /devices/{id}/bot-policy (bot-access A1)
    // -----------------------------------------------------------------------
    private static async Task<IResult> PutBotPolicy(Guid id, BotPolicyRequest request, ClaimsPrincipal user,
        AppDbContext db, DeviceListService deviceLists, CancellationToken ct)
    {
        if (Caller(user) != id)
            return Results.Forbid();
        var device = await db.Devices.FirstOrDefaultAsync(d => d.DeviceId == id, ct);
        if (device is null)
            return Results.NotFound(new { error = "Device not found." });
        // A human device must not be able to make itself unreachable for
        // strangers through a bot feature (and IsBot is immutable).
        if (!device.IsBot)
            return NotABot("Only a bot device can publish an inbound policy.");

        var mode = request.Mode?.Trim().ToLowerInvariant();
        if (mode is not (BotInboundPolicy.ModeOpen or BotInboundPolicy.ModeOwners))
            return BotPolicyProblem("invalid_bot_policy", "mode must be \"open\" or \"owners\".");
        var handles = (request.Owners ?? []).Select(h => h?.Trim().ToUpperInvariant() ?? "")
            .Distinct().ToList();
        // The fields below are the spaces extension (arch-delegation.md 6).
        // Old bots never send them, so their body behaves exactly as before.
        var requestedIds = (request.OwnerIds ?? []).Distinct().ToList();
        var spaceIds = (request.SpaceIds ?? []).Distinct().ToList();
        var directSpaceIds = (request.DirectSpaceIds ?? []).Distinct().ToList();
        var groupIds = (request.GroupIds ?? []).Distinct().ToList();
        // Input caps before any query, so a body cannot make the server
        // resolve thousands of ids; the identity cap is checked again below
        // after handles and ids collapse to identities.
        if (handles.Count + requestedIds.Count > BotInboundPolicy.MaxOwners)
            return BotPolicyProblem("invalid_bot_policy", $"At most {BotInboundPolicy.MaxOwners} owners.");
        if (spaceIds.Count > BotInboundPolicy.MaxSpaces || directSpaceIds.Count > BotInboundPolicy.MaxDirectSpaces
            || groupIds.Count > BotInboundPolicy.MaxGroups)
            return BotPolicyProblem("invalid_bot_policy",
                $"At most {BotInboundPolicy.MaxSpaces} spaceIds, {BotInboundPolicy.MaxDirectSpaces} directSpaceIds " +
                $"and {BotInboundPolicy.MaxGroups} groupIds.");

        List<Guid>? ownerIds = null;
        if (mode == BotInboundPolicy.ModeOwners)
        {
            var found = await db.Devices.Where(d => handles.Contains(d.UserHandle))
                .Select(d => new { d.UserHandle, d.DeviceId }).ToListAsync(ct);
            var unknown = handles.Except(found.Select(f => f.UserHandle)).ToList();
            if (unknown.Count > 0)
                return BotPolicyProblem("unknown_owner", $"Unknown handle(s): {string.Join(", ", unknown)}.");
            var knownIds = await db.Devices.Where(d => requestedIds.Contains(d.DeviceId))
                .Select(d => d.DeviceId).ToListAsync(ct);
            var unknownIds = requestedIds.Except(knownIds).ToList();
            if (unknownIds.Count > 0)
                return BotPolicyProblem("unknown_owner", $"Unknown owner id(s): {string.Join(", ", unknownIds)}.");
            // Identities: a handle or id of a companion means its user, and
            // the hub compares against sender and member IDENTITIES.
            var primaries = await deviceLists.PrimariesOfManyAsync(
                found.Select(f => f.DeviceId).Concat(knownIds).Distinct().ToList(), ct);
            ownerIds = primaries.Values.Distinct().ToList();
            if (ownerIds.Count > BotInboundPolicy.MaxOwners)
                return BotPolicyProblem("invalid_bot_policy", $"At most {BotInboundPolicy.MaxOwners} owners.");

            // The bot must be in every space and group it names: a policy
            // cannot be used to probe which spaces or groups exist, and a
            // grant for a space the bot is not in admits nothing anyway.
            // Unknown and deleted ids answer the same not_a_member.
            var botPrimary = await deviceLists.PrimaryOfAsync(id, ct);
            var allSpaces = spaceIds.Union(directSpaceIds).ToList();
            var inSpaces = await db.SpaceMembers.Where(m => m.DeviceId == botPrimary
                    && allSpaces.Contains(m.SpaceId) && m.Space.DeletedAt == null)
                .Select(m => m.SpaceId).ToListAsync(ct);
            var notInSpaces = allSpaces.Except(inSpaces).ToList();
            if (notInSpaces.Count > 0)
                return BotPolicyProblem("not_a_member", $"Not a member of space(s): {string.Join(", ", notInSpaces)}.");
            var inGroups = await db.GroupMembers.Where(m => groupIds.Contains(m.GroupId)
                    && (m.DeviceId == id || m.DeviceId == botPrimary))
                .Select(m => m.GroupId).Distinct().ToListAsync(ct);
            var notInGroups = groupIds.Except(inGroups).ToList();
            if (notInGroups.Count > 0)
                return BotPolicyProblem("not_a_member", $"Not a member of group(s): {string.Join(", ", notInGroups)}.");
        }

        device.BotInboundMode = mode;
        device.BotInboundOwnerIds = ownerIds;
        // Mode "open" admits everybody, so the grant lists would be dead
        // metadata: store them only for "owners", and an empty list as null.
        var owners = mode == BotInboundPolicy.ModeOwners;
        device.BotInboundSpaceIds = owners && spaceIds.Count > 0 ? spaceIds : null;
        device.BotInboundDirectSpaceIds = owners && directSpaceIds.Count > 0 ? directSpaceIds : null;
        device.BotInboundGroupIds = owners && groupIds.Count > 0 ? groupIds : null;
        await db.SaveChangesAsync(ct);
        return Results.Ok(await BotPolicyOf(db, device, ct));
    }

    private static async Task<IResult> GetBotPolicy(Guid id, ClaimsPrincipal user, AppDbContext db,
        CancellationToken ct)
    {
        if (Caller(user) != id)
            return Results.Forbid();
        var device = await db.Devices.AsNoTracking().SingleOrDefaultAsync(d => d.DeviceId == id, ct);
        if (device is null)
            return Results.NotFound(new { error = "Device not found." });
        if (!device.IsBot)
            return NotABot("Only a bot device has an inbound policy.");
        return Results.Ok(await BotPolicyOf(db, device, ct));
    }

    /// <summary>
    /// The policy with owners as their CURRENT handles (identity = primary
    /// device) plus the additive id lists of the spaces extension.
    /// </summary>
    private static async Task<BotPolicyResponse> BotPolicyOf(AppDbContext db, Device device, CancellationToken ct)
    {
        var ownerIds = device.BotInboundOwnerIds;
        if (device.BotInboundMode != BotInboundPolicy.ModeOwners || ownerIds is null)
            return new BotPolicyResponse(BotInboundPolicy.ModeOpen, [], [], [], [], []);
        var handles = await db.Devices.Where(d => ownerIds.Contains(d.DeviceId))
            .OrderBy(d => d.UserHandle).Select(d => d.UserHandle).ToListAsync(ct);
        return new BotPolicyResponse(BotInboundPolicy.ModeOwners, handles, ownerIds,
            device.BotInboundSpaceIds ?? [], device.BotInboundDirectSpaceIds ?? [], device.BotInboundGroupIds ?? []);
    }

    private static IResult NotABot(string detail) => Results.Problem(title: "Not a bot", detail: detail,
        statusCode: StatusCodes.Status403Forbidden,
        extensions: new Dictionary<string, object?> { ["error"] = "not_a_bot" });

    private static IResult BotPolicyProblem(string error, string detail) => Results.Problem(
        title: "Invalid bot policy", detail: detail, statusCode: StatusCodes.Status400BadRequest,
        extensions: new Dictionary<string, object?> { ["error"] = error });

    private static async Task<IResult> FindDeviceByHandle(string handle, AppDbContext db, CancellationToken ct)
    {
        var normalized = handle.Trim().ToUpperInvariant();
        var device = await db.Devices.Where(d => d.UserHandle == normalized)
            // IsBot is included so the client can show the BOT badge BEFORE the
            // user adds the contact (lookup is the first thing the add flow calls).
            .Select(d => new { d.DeviceId, d.UserHandle, d.IsBot, d.DisplayName }).SingleOrDefaultAsync(ct);
        return device is null ? Results.NotFound() : Results.Ok(device);
    }

    // -----------------------------------------------------------------------
    // GET /devices/{id}/profile: public profile of a device by id
    // -----------------------------------------------------------------------
    // Exposes exactly what GET /devices/by-handle/{handle} exposes. Unlike
    // key-bundle it consumes no one-time pre-key, so clients may call it freely.
    private static async Task<IResult> GetDeviceProfile(Guid id, AppDbContext db, CancellationToken ct)
    {
        var device = await db.Devices.Where(d => d.DeviceId == id)
            .Select(d => new { d.DeviceId, d.UserHandle, d.IsBot, d.DisplayName }).SingleOrDefaultAsync(ct);
        return device is null ? Results.NotFound() : Results.Ok(device);
    }

    // -----------------------------------------------------------------------
    // PUT /devices/{id}/profile — Set the device's own display name
    // -----------------------------------------------------------------------
    private static async Task<IResult> UpdateProfile(
        Guid id,
        UpdateProfileRequest request,
        ClaimsPrincipal user,
        AppDbContext db,
        CancellationToken ct)
    {
        // A display name is shown to other people, so only the device itself
        // may set it, never another authenticated caller.
        if (Caller(user) != id)
            return Results.Forbid();

        // WHY the RAW value is checked, before trimming: Trim() also removes
        // line breaks and other control characters at both ends, so a name
        // like "Alice\n" would be accepted although the contract refuses
        // line breaks on write. A client must send a clean name.
        if (request.DisplayName is not null && !IsSingleLineName(request.DisplayName))
            return Results.BadRequest(new
            {
                error = "DisplayName must be one line without control characters.",
                code = "invalid_display_name",
            });

        // Empty string clears the name (falls back to showing the handle), so
        // trim ordinary blanks and treat "" the same as null rather than
        // storing blank.
        var trimmed = request.DisplayName?.Trim();
        if (trimmed is { Length: > 60 })
            return Results.BadRequest(new { error = "DisplayName must be at most 60 characters." });

        var device = await db.Devices.FirstOrDefaultAsync(d => d.DeviceId == id, ct);
        if (device is null)
            return Results.NotFound(new { error = "Device not found." });

        device.DisplayName = string.IsNullOrEmpty(trimmed) ? null : trimmed;
        await db.SaveChangesAsync(ct);

        return Results.NoContent();
    }

    /// <summary>
    /// A profile name is one line of visible text.
    /// </summary>
    /// <remarks>
    /// WHY refused here and not only cleaned by readers: the name is public
    /// metadata that other people's apps and bots show next to messages. A
    /// line break lets it pose as a separate line, and agent bridges put the
    /// name into the text their model reads, where such a line reads like an
    /// instruction (prompt injection). Bots clean names on their side as
    /// well, because rows stored before this rule are not rewritten.
    /// Refused: control characters (C0, DEL, C1: also CR, LF, TAB, NEL), the
    /// Unicode line and paragraph separators, and the bidi override and
    /// isolate controls that reorder what a reader sees.
    /// </remarks>
    internal static bool IsSingleLineName(string name)
    {
        foreach (var c in name)
        {
            if (char.IsControl(c)) return false;
            if (c is '\u2028' or '\u2029') return false;
            if (c is >= '\u202A' and <= '\u202E') return false;
            if (c is >= '\u2066' and <= '\u2069') return false;
        }
        return true;
    }

    // -----------------------------------------------------------------------
    // PUT/GET /devices/{id}/bot-commands - Bot command menu
    // -----------------------------------------------------------------------
    internal const int MaxBotCommands = 50;
    internal const int MaxBotCommandDescription = 100;

    // Same alphabet as Telegram's setMyCommands minus upper case: clients
    // insert "/cmd@HANDLE" into the composer, so the token must survive being
    // typed and matched without case folding or escaping.
    private static readonly Regex BotCommandPattern = new("^[a-z0-9_]{1,32}$", RegexOptions.CultureInvariant);

    // Stored JSON uses the exact wire names, so GET can return it verbatim
    // through the same DTO and the column stays readable in psql.
    private static readonly JsonSerializerOptions BotCommandsJson = new(JsonSerializerDefaults.Web);

    private static async Task<IResult> PutBotCommands(
        Guid id,
        BotCommandsRequest request,
        ClaimsPrincipal user,
        AppDbContext db,
        CancellationToken ct)
    {
        // Commands are shown to everybody who chats with the bot, so only the
        // bot device itself may publish them (like UpdateProfile).
        if (Caller(user) != id)
            return Results.Forbid();

        var device = await db.Devices.FirstOrDefaultAsync(d => d.DeviceId == id, ct);
        if (device is null)
            return Results.NotFound(new { error = "Device not found." });
        // A human device with a command menu would look like a bot to other
        // clients; IsBot is immutable, so this cannot be bypassed later.
        if (!device.IsBot)
            return Results.Problem(title: "Not a bot", detail: "Only a bot device can publish commands.",
                statusCode: StatusCodes.Status403Forbidden,
                extensions: new Dictionary<string, object?> { ["error"] = "not_a_bot" });

        var (commands, problem) = ValidateBotCommands(request.Commands);
        if (problem is not null)
            return Results.Problem(title: "Invalid bot commands", detail: problem,
                statusCode: StatusCodes.Status400BadRequest,
                extensions: new Dictionary<string, object?> { ["error"] = "invalid_bot_commands" });

        // Empty list clears: store null so "never published" and "cleared"
        // look the same to readers and the column carries no empty JSON.
        device.BotCommandsJson = commands.Count == 0 ? null : JsonSerializer.Serialize(commands, BotCommandsJson);
        await db.SaveChangesAsync(ct);
        return Results.Ok(new BotCommandsResponse(commands));
    }

    private static async Task<IResult> GetBotCommands(Guid id, AppDbContext db, CancellationToken ct)
    {
        var device = await db.Devices.AsNoTracking().Where(d => d.DeviceId == id)
            .Select(d => new { d.IsBot, d.BotCommandsJson, d.BotRunOptionsJson }).SingleOrDefaultAsync(ct);
        if (device is null)
            return Results.NotFound(new { error = "Device not found." });
        // A non-bot is answered with an empty list instead of an error: the
        // client asks for every chat partner it suspects is a bot and only
        // needs "no menu", not a reason.
        var commands = device.IsBot && device.BotCommandsJson is not null
            ? JsonSerializer.Deserialize<List<BotCommandDto>>(device.BotCommandsJson, BotCommandsJson) ?? []
            : [];
        // "run" rides on this response (additive) so the app's 10 minute
        // menu cache covers run options with the same single request.
        var run = device.IsBot && device.BotRunOptionsJson is not null
            ? JsonSerializer.Deserialize<BotRunOptionsDto>(device.BotRunOptionsJson, BotCommandsJson)
            : null;
        return Results.Ok(new BotMenuResponse(commands, run));
    }

    // -----------------------------------------------------------------------
    // PUT /devices/{id}/bot-run-options (arch-steering-model.md 2.2)
    // -----------------------------------------------------------------------
    internal const int MaxBotRunModels = 20;
    internal const int MaxBotRunEfforts = 6;
    internal const int MaxBotRunModelLabel = 40;

    // Same patterns as calltype_protocol run_options.dart, so every id the
    // app can pick here also passes the bot's parser of the "run" key.
    private static readonly Regex BotRunModelPattern = new("^[A-Za-z0-9_.:-]{1,64}$", RegexOptions.CultureInvariant);
    private static readonly Regex BotRunEffortPattern = new("^[a-z0-9_-]{1,16}$", RegexOptions.CultureInvariant);
    private static readonly string[] BotRunSteerValues = ["native", "restart", "queue"];
    private static readonly string[] BotRunProcessingValues = ["local", "remote", "unknown"];
    private static readonly string[] BotRunRetentionValues = ["none", "session", "stored", "unknown"];

    private static async Task<IResult> PutBotRunOptions(Guid id, JsonElement body, ClaimsPrincipal user,
        AppDbContext db, CancellationToken ct)
    {
        if (Caller(user) != id)
            return Results.Forbid();
        var device = await db.Devices.FirstOrDefaultAsync(d => d.DeviceId == id, ct);
        if (device is null)
            return Results.NotFound(new { error = "Device not found." });
        if (!device.IsBot)
            return NotABot("Only a bot device can publish run options.");

        var (options, problem) = ParseBotRunOptions(body);
        if (problem is not null)
            return Results.Problem(title: "Invalid bot run options", detail: problem,
                statusCode: StatusCodes.Status400BadRequest,
                extensions: new Dictionary<string, object?> { ["error"] = "invalid_bot_run_options" });

        // A clear stores null, like an empty command list: "never published"
        // and "cleared" look the same to GET (run: null).
        device.BotRunOptionsJson = options is null ? null : JsonSerializer.Serialize(options, BotCommandsJson);
        await db.SaveChangesAsync(ct);
        return Results.Ok(options ?? BotRunOptionsDto.Empty);
    }

    /// <summary>
    /// Validates and normalizes a run options body. Returns (null, null) for
    /// a clear: no models, no efforts, no defaults and none of steer, stop
    /// and data. Parsed by hand from a JsonElement so a wrongly typed field
    /// answers the documented invalid_bot_run_options, not a binding error.
    /// </summary>
    internal static (BotRunOptionsDto? Options, string? Problem) ParseBotRunOptions(JsonElement body)
    {
        if (body.ValueKind != JsonValueKind.Object)
            return (null, "The body must be a JSON object.");

        var models = new List<BotRunModelDto>();
        if (Prop(body, "models") is { } modelsEl)
        {
            if (modelsEl.ValueKind != JsonValueKind.Array)
                return (null, "models must be an array.");
            if (modelsEl.GetArrayLength() > MaxBotRunModels)
                return (null, $"At most {MaxBotRunModels} models.");
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var m in modelsEl.EnumerateArray())
            {
                if (m.ValueKind != JsonValueKind.Object)
                    return (null, "Each model must be an object with id and label.");
                var modelId = Str(m, "id");
                if (modelId is null || !BotRunModelPattern.IsMatch(modelId))
                    return (null, "model id must match ^[A-Za-z0-9_.:-]{1,64}$.");
                if (!seen.Add(modelId))
                    return (null, $"Duplicate model id '{modelId}'.");
                var label = Str(m, "label")?.Trim() ?? "";
                if (label.Length is 0 or > MaxBotRunModelLabel)
                    return (null, $"model label must be 1 to {MaxBotRunModelLabel} characters after trimming.");
                models.Add(new BotRunModelDto(modelId, label));
            }
        }

        var efforts = new List<string>();
        if (Prop(body, "efforts") is { } effortsEl)
        {
            if (effortsEl.ValueKind != JsonValueKind.Array)
                return (null, "efforts must be an array.");
            if (effortsEl.GetArrayLength() > MaxBotRunEfforts)
                return (null, $"At most {MaxBotRunEfforts} efforts.");
            foreach (var e in effortsEl.EnumerateArray())
            {
                var effort = e.ValueKind == JsonValueKind.String ? e.GetString() : null;
                if (effort is null || !BotRunEffortPattern.IsMatch(effort))
                    return (null, "effort must match ^[a-z0-9_-]{1,16}$.");
                if (efforts.Contains(effort))
                    return (null, $"Duplicate effort '{effort}'.");
                efforts.Add(effort);
            }
        }

        if (!OptionalString(body, "defaultModel", out var defaultModel))
            return (null, "defaultModel must be a string.");
        if (defaultModel is not null && models.All(m => m.Id != defaultModel))
            return (null, "defaultModel must be one of the listed models.");
        if (!OptionalString(body, "defaultEffort", out var defaultEffort))
            return (null, "defaultEffort must be a string.");
        if (defaultEffort is not null && !efforts.Contains(defaultEffort))
            return (null, "defaultEffort must be one of the listed efforts.");

        if (!OptionalString(body, "steer", out var steer) || (steer is not null && !BotRunSteerValues.Contains(steer)))
            return (null, "steer must be native, restart or queue.");
        bool? stop = null;
        if (Prop(body, "stop") is { } stopEl)
        {
            if (stopEl.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                return (null, "stop must be a boolean.");
            stop = stopEl.GetBoolean();
        }

        BotRunDataDto? data = null;
        if (Prop(body, "data") is { } dataEl)
        {
            if (dataEl.ValueKind != JsonValueKind.Object)
                return (null, "data must be an object with processing and retention.");
            var processing = Str(dataEl, "processing");
            var retention = Str(dataEl, "retention");
            if (processing is null || !BotRunProcessingValues.Contains(processing))
                return (null, "data.processing must be local, remote or unknown.");
            if (retention is null || !BotRunRetentionValues.Contains(retention))
                return (null, "data.retention must be none, session, stored or unknown.");
            data = new BotRunDataDto(processing, retention);
        }

        if (models.Count == 0 && efforts.Count == 0 && defaultModel is null && defaultEffort is null
            && steer is null && stop is null && data is null)
            return (null, null);
        // WHY these defaults: "queue" and no stop promise nothing the bot
        // might not deliver; a bot that can do more says so explicitly.
        return (new BotRunOptionsDto(models, efforts, defaultModel, defaultEffort, steer ?? "queue", stop ?? false,
            data), null);

        // A JSON null counts as absent, so "defaultModel": null is allowed.
        static JsonElement? Prop(JsonElement obj, string name) =>
            obj.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null ? v : null;
        static string? Str(JsonElement obj, string name) =>
            Prop(obj, name) is { ValueKind: JsonValueKind.String } v ? v.GetString() : null;
        static bool OptionalString(JsonElement obj, string name, out string? value)
        {
            value = null;
            if (Prop(obj, name) is not { } v) return true;
            if (v.ValueKind != JsonValueKind.String) return false;
            value = v.GetString();
            return true;
        }
    }

    /// <summary>
    /// Returns the normalized list (descriptions trimmed) or a human-readable
    /// reason. The whole request is rejected on the first bad entry instead
    /// of silently dropping it, so a bot learns about its mistake at startup.
    /// </summary>
    private static (List<BotCommandDto> Commands, string? Problem) ValidateBotCommands(List<BotCommandDto?>? input)
    {
        if (input is null)
            return ([], "commands is required (an empty list clears).");
        if (input.Count > MaxBotCommands)
            return ([], $"At most {MaxBotCommands} commands are allowed.");

        var result = new List<BotCommandDto>(input.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in input)
        {
            if (entry?.Command is null || !BotCommandPattern.IsMatch(entry.Command))
                return ([], "command must match ^[a-z0-9_]{1,32}$.");
            if (!seen.Add(entry.Command))
                return ([], $"Duplicate command '{entry.Command}'.");
            var description = entry.Description?.Trim() ?? "";
            if (description.Length is 0 or > MaxBotCommandDescription)
                return ([], $"description must be 1 to {MaxBotCommandDescription} characters after trimming.");
            result.Add(new BotCommandDto(entry.Command, description));
        }
        return (result, null);
    }

    // -----------------------------------------------------------------------
    // PUT /devices/{id}/push-token — Register or update push notification token
    // -----------------------------------------------------------------------
    // Two bodies (arch-private-push.md 4.1): the legacy one with a raw token
    // (platform fcm/apns/webpush) and the sealed one (platform "gateway").
    // Each is ONE UPDATE that also clears the other form of this channel, so
    // a raw token never survives next to a sealed one (and vice versa), also
    // when two registrations race.
    private static async Task<IResult> UpdatePushToken(
        Guid id,
        UpdatePushTokenRequest request,
        ClaimsPrincipal user,
        AppDbContext db,
        GatewayPushSender gateway,
        CancellationToken ct)
    {
        // Only the device itself: another device registering ITS token here
        // would redirect this device's (generic, but timed) notifications to
        // a phone the attacker holds, a presence/activity side channel.
        if (Caller(user) != id)
            return Results.Forbid();

        if (request.Platform == PushRegistration.GatewayPlatform)
            return await UpdateSealedPushToken(id, request, db, gateway, ct);

        // Validate per platform up front: a token that cannot work would
        // otherwise fail silently at push time with no useful diagnostic.
        var (token, tokenError) = PushRegistration.ValidateToken(request.Platform, request.Token);
        if (tokenError is not null)
            return PushProblem(tokenError, tokenError == PushRegistration.InvalidPlatform
                ? "Platform must be 'fcm', 'apns', 'webpush' or 'gateway'."
                : "Token is missing, too long or not valid for the platform.");
        var (locale, localeError) = PushRegistration.ValidateLocale(request.Locale);
        if (localeError is not null)
            return PushProblem(localeError, "Locale must be a BCP-47 tag of at most 16 characters.");

        // Call ringing (spec 2026-11-06-call-ringing 1.1): only an FCM app can
        // declare it handles data-only ring pushes. iOS rings through its own
        // VoIP token, and an old app that omits the field must stay on the
        // visible "Incoming call" push it understands.
        var ringCalls = request.Platform == "fcm" && request.RingCalls == true;
        var platform = request.Platform;

        // Overwrite the previous registration: a device has at most one
        // active alert token. The sealed columns of this channel go in the
        // same statement (an app rolled back to a legacy build, or a server
        // whose gateway was switched off, section 4.3). PushKey stays only
        // while the VoIP channel is still sealed and needs it.
        var updated = await db.Devices.Where(d => d.DeviceId == id)
            .ExecuteUpdateAsync(s => s
                .SetProperty(d => d.PushToken, token)
                .SetProperty(d => d.PushPlatform, platform)
                .SetProperty(d => d.PushLocale, locale)
                .SetProperty(d => d.PushRingCalls, ringCalls)
                .SetProperty(d => d.PushProviderClass, (string?)null)
                .SetProperty(d => d.PushGatewayKeyId, (string?)null)
                .SetProperty(d => d.PushKey, d => d.VoipPushSealed != null ? d.PushKey : null), ct);
        return updated == 0 ? Results.NotFound(new { error = "Device not found." }) : Results.NoContent();
    }

    private static async Task<IResult> UpdateSealedPushToken(
        Guid id,
        UpdatePushTokenRequest request,
        AppDbContext db,
        GatewayPushSender gateway,
        CancellationToken ct)
    {
        var providerClass = request.Class;
        if (providerClass is null || !PushRegistration.ProviderClasses.Contains(providerClass))
            return PushProblem(PushRegistration.InvalidClass, "Class must be 'fcm', 'apns' or 'webpush'.");
        // No gateway configured, or a key the server does not announce: the
        // client must register legacy (it got 404 on GET /push/gateway-key)
        // or fetch the active key again.
        if (PushRegistration.ValidateKeyId(request.KeyId, gateway.KeyId) is { } keyError)
            return PushProblem(keyError, "Key id is not the active push gateway key.");
        var (token, tokenError) = PushRegistration.ValidateSealedToken(request.Token,
            PushRegistration.MaxSealedTokenLength, gateway.KeyId);
        if (tokenError is not null)
            return PushProblem(tokenError, "Sealed token is missing, too long, not base64url or not sealed to the key.");
        var (pushKey, pushKeyError) = PushRegistration.ValidatePushKey(request.PushKey);
        if (pushKeyError is not null)
            return PushProblem(pushKeyError, "Push key must be 32 bytes, base64 or base64url.");
        var (locale, localeError) = PushRegistration.ValidateLocale(request.Locale);
        if (localeError is not null)
            return PushProblem(localeError, "Locale must be a BCP-47 tag of at most 16 characters.");

        // Only an Android (FCM) registration rings through the alert channel;
        // iOS rings through its VoIP channel, Web Push never rings.
        var ringCalls = providerClass == "fcm" && request.RingCalls == true;
        var keyId = gateway.KeyId;

        var updated = await db.Devices.Where(d => d.DeviceId == id)
            .ExecuteUpdateAsync(s => s
                .SetProperty(d => d.PushToken, token)
                .SetProperty(d => d.PushPlatform, PushRegistration.GatewayPlatform)
                .SetProperty(d => d.PushProviderClass, providerClass)
                .SetProperty(d => d.PushKey, pushKey)
                .SetProperty(d => d.PushGatewayKeyId, keyId)
                .SetProperty(d => d.PushLocale, locale)
                .SetProperty(d => d.PushRingCalls, ringCalls), ct);
        return updated == 0 ? Results.NotFound(new { error = "Device not found." }) : Results.NoContent();
    }

    // -----------------------------------------------------------------------
    // DELETE /devices/{id}/push-token: stop server pushes to this device
    // -----------------------------------------------------------------------
    private static async Task<IResult> DeletePushToken(
        Guid id,
        ClaimsPrincipal user,
        AppDbContext db,
        CancellationToken ct)
    {
        if (Caller(user) != id)
            return Results.Forbid();

        // Idempotent: clearing an already empty registration is still 204,
        // so a logout that retries never sees an error.
        await db.Devices.Where(d => d.DeviceId == id)
            .ExecuteUpdateAsync(s => s
                .SetProperty(d => d.PushToken, (string?)null)
                .SetProperty(d => d.PushPlatform, (string?)null)
                .SetProperty(d => d.PushLocale, (string?)null)
                .SetProperty(d => d.PushProviderClass, (string?)null)
                .SetProperty(d => d.PushGatewayKeyId, (string?)null)
                // Logout / notifications off must also stop the phone from
                // RINGING, so the ring registration goes with the alert one,
                // sealed or raw. With both channels gone the push key goes too.
                .SetProperty(d => d.PushRingCalls, false)
                .SetProperty(d => d.VoipPushToken, (string?)null)
                .SetProperty(d => d.VoipPushSealed, (string?)null)
                .SetProperty(d => d.VoipGatewayKeyId, (string?)null)
                .SetProperty(d => d.PushKey, (byte[]?)null), ct);
        return Results.NoContent();
    }

    // -----------------------------------------------------------------------
    // PUT /devices/{id}/voip-token: iOS PushKit token for call ringing
    // -----------------------------------------------------------------------
    // Its own route instead of a second field on push-token: iOS delivers the
    // VoIP token through PushKit at a different moment than the alert token,
    // and either may rotate on its own. Legacy body {token} or sealed body
    // {platform:"gateway", token, keyId, pushKey}; each replaces the other
    // form of the VoIP channel in one UPDATE (section 4.1).
    private static async Task<IResult> UpdateVoipToken(
        Guid id,
        UpdateVoipTokenRequest request,
        ClaimsPrincipal user,
        AppDbContext db,
        GatewayPushSender gateway,
        CancellationToken ct)
    {
        // Self only, same reason as push-token: another device's token here
        // would make THIS device's calls ring a phone the attacker holds.
        if (Caller(user) != id)
            return Results.Forbid();

        int updated;
        if (request.Platform == PushRegistration.GatewayPlatform)
        {
            if (PushRegistration.ValidateKeyId(request.KeyId, gateway.KeyId) is { } keyError)
                return PushProblem(keyError, "Key id is not the active push gateway key.");
            var (sealedToken, tokenError) = PushRegistration.ValidateSealedToken(request.Token,
                PushRegistration.MaxSealedVoipLength, gateway.KeyId);
            if (tokenError is not null)
                return PushProblem(tokenError,
                    "Sealed token is missing, too long, not base64url or not sealed to the key.");
            var (pushKey, pushKeyError) = PushRegistration.ValidatePushKey(request.PushKey);
            if (pushKeyError is not null)
                return PushProblem(pushKeyError, "Push key must be 32 bytes, base64 or base64url.");
            var keyId = gateway.KeyId;
            updated = await db.Devices.Where(d => d.DeviceId == id)
                .ExecuteUpdateAsync(s => s
                    .SetProperty(d => d.VoipPushSealed, sealedToken)
                    .SetProperty(d => d.VoipGatewayKeyId, keyId)
                    .SetProperty(d => d.PushKey, pushKey)
                    .SetProperty(d => d.VoipPushToken, (string?)null), ct);
        }
        else if (request.Platform is null or "apns")
        {
            // A VoIP token is an APNs device token: same hex rule, stored lowercase.
            var (token, error) = PushRegistration.ValidateToken("apns", request.Token);
            if (error is not null)
                return PushProblem(PushRegistration.InvalidToken, "Token must be 64 to 200 hex characters.");
            updated = await db.Devices.Where(d => d.DeviceId == id)
                .ExecuteUpdateAsync(s => s
                    .SetProperty(d => d.VoipPushToken, token)
                    .SetProperty(d => d.VoipPushSealed, (string?)null)
                    .SetProperty(d => d.VoipGatewayKeyId, (string?)null)
                    .SetProperty(d => d.PushKey, d => d.PushPlatform == PushRegistration.GatewayPlatform
                        ? d.PushKey
                        : null), ct);
        }
        else
        {
            return PushProblem(PushRegistration.InvalidPlatform, "Platform must be absent, 'apns' or 'gateway'.");
        }
        return updated == 0 ? Results.NotFound(new { error = "Device not found." }) : Results.NoContent();
    }

    // -----------------------------------------------------------------------
    // DELETE /devices/{id}/voip-token: stop ringing this device (idempotent)
    // -----------------------------------------------------------------------
    private static async Task<IResult> DeleteVoipToken(
        Guid id,
        ClaimsPrincipal user,
        AppDbContext db,
        CancellationToken ct)
    {
        if (Caller(user) != id)
            return Results.Forbid();

        // The whole VoIP channel, sealed or raw; the push key only when the
        // alert channel does not still use it.
        await db.Devices.Where(d => d.DeviceId == id)
            .ExecuteUpdateAsync(s => s
                .SetProperty(d => d.VoipPushToken, (string?)null)
                .SetProperty(d => d.VoipPushSealed, (string?)null)
                .SetProperty(d => d.VoipGatewayKeyId, (string?)null)
                .SetProperty(d => d.PushKey, d => d.PushPlatform == PushRegistration.GatewayPlatform
                    ? d.PushKey
                    : null), ct);
        return Results.NoContent();
    }

    private static IResult PushProblem(string error, string detail) =>
        Results.Problem(title: "Invalid push registration", detail: detail,
            statusCode: StatusCodes.Status400BadRequest,
            extensions: new Dictionary<string, object?> { ["error"] = error });

    /// <summary>
    /// Result type for the DELETE ... RETURNING SQL query on OneTimePreKeys.
    /// Must be a class (not a record) with a parameterless constructor for
    /// EF Core's SqlQueryRaw materialization.
    /// </summary>
    private class OtkResult
    {
        public long Id { get; set; }
        public int KeyId { get; set; }
        public byte[] PublicKey { get; set; } = [];
    }

    // -----------------------------------------------------------------------
    // Handle generation
    // -----------------------------------------------------------------------

    /// <summary>
    /// Generates a handle in format CT-XXXX-XXXX using cryptographically
    /// random characters, retrying on the (very unlikely) collision.
    /// </summary>
    /// <remarks>
    /// With 30 possible chars and 8 random positions, there are ~6.5x10^11
    /// combinations — more than enough for the expected device population.
    /// The DB unique index is the final safety net against collisions.
    /// </remarks>
    private static async Task<string> GenerateUniqueHandle(AppDbContext db, CancellationToken ct)
    {
        // Cap retries to avoid infinite loops on pathological edge cases
        // (e.g. handle space exhaustion, which will never happen in practice).
        const int maxAttempts = 10;

        for (var attempt = 0; attempt < maxAttempts; attempt++)
        {
            var handle = HandleGenerator.Generate(HandleGenerator.DevicePrefix);
            var exists = await db.Devices.AnyAsync(d => d.UserHandle == handle, ct);
            if (!exists)
                return handle;
        }

        // If we get here something is seriously wrong.
        throw new InvalidOperationException(
            "Failed to generate a unique user handle after maximum retry attempts.");
    }
}

// ---------------------------------------------------------------------------
// Request / Response DTOs
// ---------------------------------------------------------------------------
// Records give us immutable, value-semantic DTOs with minimal boilerplate.
// System.Text.Json handles serialization via the constructor parameters.
// ---------------------------------------------------------------------------

public record RegisterDeviceRequest(
    string IdentityKey,
    string SignedPreKey,
    List<OneTimePreKeyInput>? OneTimePreKeys,
    string? SigningKey = null,
    string? Signature = null,
    bool IsBot = false);

public record OneTimePreKeyInput(int KeyId, string PublicKey);

public record RegisterDeviceResponse(Guid DeviceId, string UserHandle, string DeviceSecret);

public record KeyBundleResponse(
    Guid DeviceId,
    string IdentityKey,
    string SignedPreKey,
    OneTimePreKeyDto? OneTimePreKey,
    string? SigningKey = null,
    string? Signature = null,
    bool IsBot = false,
    string? DisplayName = null);

public record OneTimePreKeyDto(int KeyId, string PublicKey);

// Nullable so a missing field is a 400 from the validator, not a binder failure.
/// <param name="RingCalls">
/// Android app handles data-only ring pushes (call-ringing spec 1.1). Optional
/// so old apps keep working; ignored for any platform other than "fcm".
/// </param>
/// <summary>
/// Legacy body {platform: fcm|apns|webpush, token, locale?, ringCalls?} or the
/// sealed body {platform: "gateway", class, token, keyId, pushKey, locale?,
/// ringCalls?} of arch-private-push.md 4.1.
/// </summary>
public record UpdatePushTokenRequest(string? Token, string? Platform, string? Locale = null, bool? RingCalls = null,
    string? Class = null, string? KeyId = null, string? PushKey = null);

/// <summary>Legacy {token} (platform absent or "apns") or sealed {platform: "gateway", token, keyId, pushKey}.</summary>
public record UpdateVoipTokenRequest(string? Token, string? Platform = null, string? KeyId = null, string? PushKey = null);

public record UpdateProfileRequest(string? DisplayName);

// Entries are nullable so a JSON null inside the list is a 400
// invalid_bot_commands from our validator, not a binder failure.
public record BotCommandsRequest(List<BotCommandDto?>? Commands);

public record BotCommandDto(string Command, string Description);

public record BotCommandsResponse(List<BotCommandDto> Commands);

// Owners are nullable entries so a JSON null is our 400, not a binder failure.
public record BotPolicyRequest(string? Mode, List<string?>? Owners, List<Guid>? OwnerIds = null,
    List<Guid>? SpaceIds = null, List<Guid>? DirectSpaceIds = null, List<Guid>? GroupIds = null);

public record BotPolicyResponse(string Mode, List<string> Owners, List<Guid> OwnerIds, List<Guid> SpaceIds,
    List<Guid> DirectSpaceIds, List<Guid> GroupIds);

/// <summary>GET /devices/{id}/bot-commands: the menu plus the additive run options (null when none).</summary>
public record BotMenuResponse(List<BotCommandDto> Commands, BotRunOptionsDto? Run);

/// <summary>Advertised run options (arch-steering-model.md 2.2), stored and served verbatim.</summary>
public record BotRunOptionsDto(List<BotRunModelDto> Models, List<string> Efforts, string? DefaultModel,
    string? DefaultEffort, string Steer, bool Stop, BotRunDataDto? Data)
{
    /// <summary>Answer of a clear (nothing stored).</summary>
    public static readonly BotRunOptionsDto Empty = new([], [], null, null, "queue", false, null);
}

public record BotRunModelDto(string Id, string Label);

/// <summary>The operator's own declaration for the ask: disclosure (epic F), not verified by anybody.</summary>
public record BotRunDataDto(string Processing, string Retention);

public record AddOneTimePreKeysRequest(List<OneTimePreKeyInput?>? OneTimePreKeys);

public record OneTimePreKeyCountResponse(int Count);
