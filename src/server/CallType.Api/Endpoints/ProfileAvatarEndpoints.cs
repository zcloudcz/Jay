using System.Security.Claims;
using CallType.Api.Configuration;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Services;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;
using Npgsql;

namespace CallType.Api.Endpoints;

public static class ProfileAvatarEndpoints
{
    public static WebApplication MapProfileAvatarEndpoints(this WebApplication app)
    {
        app.MapGet("/profile/avatar", GetOwn).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/profile/avatar", Put).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/profile/avatar", Delete).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/avatars/{id:guid}", Download).RequireAuthorization().RequireRateLimiting("media");
        return app;
    }

    private static IResult Error(int status, string code, long? current = null) =>
        Results.Json(new { code, current }, statusCode: status);

    private static async Task<IResult> GetOwn(ClaimsPrincipal user, AppDbContext db,
        DeviceListService lists, HttpResponse response, CancellationToken ct)
    {
        if (AccountEndpoints.CallerDeviceId(user) is not { } caller) return Results.Unauthorized();
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        await lists.ShareListLockAsync(ct);
        var owner = await lists.PrimaryOfAsync(caller, ct);
        if (!await db.Devices.AnyAsync(d => d.DeviceId == caller, ct)) return Results.Unauthorized();
        var row = await db.ProfileAvatars.AsNoTracking().SingleOrDefaultAsync(p => p.IdentityId == owner, ct);
        response.Headers.CacheControl = "no-store";
        // Version zero bootstraps CAS. A tombstone is metadata, not a 404:
        // companions must not resurrect a removed photo from an old backup.
        return Results.Ok(new { id = row?.AvatarId, version = row?.Version ?? 0,
            size = row?.Ciphertext?.Length ?? 0, updatedAt = row?.UpdatedAt });
    }

    private static async Task<IResult> Put(Guid id, long version, HttpRequest request,
        ClaimsPrincipal user, AppDbContext db, DeviceListService lists,
        IOptions<ProfileOptions> options, TimeProvider clock, CancellationToken ct)
    {
        var limits = options.Value;
        if (id == Guid.Empty || version <= 0 || version > 9007199254740991)
            return Error(400, "invalid_avatar");
        var cap = Math.Clamp(limits.MaxAvatarBytes, 30, 131072);
        if (request.ContentLength > cap) return Error(413, "avatar_too_large");
        // Count actual bytes too: chunked clients cannot bypass the cap.
        using var buffer = new MemoryStream();
        var chunk = new byte[8192];
        while (true)
        {
            var read = await request.Body.ReadAsync(chunk.AsMemory(0, Math.Min(chunk.Length, cap + 1 - (int)buffer.Length)), ct);
            if (read == 0) break;
            buffer.Write(chunk, 0, read);
            if (buffer.Length > cap) return Error(413, "avatar_too_large");
        }
        if (buffer.Length < 30) return Error(400, "invalid_avatar");
        return await Write(id, version, buffer.ToArray(), user, db, lists, limits, clock, ct);
    }

    private static Task<IResult> Delete(long version, ClaimsPrincipal user, AppDbContext db,
        DeviceListService lists, IOptions<ProfileOptions> options, TimeProvider clock, CancellationToken ct) =>
        Write(null, version, null, user, db, lists, options.Value, clock, ct);

    private static async Task<IResult> Write(Guid? id, long version, byte[]? bytes,
        ClaimsPrincipal user, AppDbContext db, DeviceListService lists,
        ProfileOptions limits, TimeProvider clock, CancellationToken ct)
    {
        if (AccountEndpoints.CallerDeviceId(user) is not { } caller) return Results.Unauthorized();
        if (version <= 0 || version > 9007199254740991) return Error(400, "invalid_avatar");
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Same lock order as list mutation: resolve the caller while its
        // current identity cannot change, then serialize writers by owner.
        await lists.ShareListLockAsync(ct);
        var owner = await lists.PrimaryOfAsync(caller, ct);
        var device = await db.Devices.AsNoTracking().SingleOrDefaultAsync(d => d.DeviceId == caller, ct);
        if (device == null) return Results.Unauthorized();
        if (device.IsBot) return Error(403, "not_allowed");
        await db.Database.SqlQueryRaw<Guid>(
            """SELECT "DeviceId" AS "Value" FROM "Devices" WHERE "DeviceId" = @owner FOR UPDATE""",
            new NpgsqlParameter("owner", owner)).ToListAsync(ct);
        var row = await db.ProfileAvatars.SingleOrDefaultAsync(p => p.IdentityId == owner, ct);
        // An exact retransmission recovers a lost successful response. It
        // does not spend quota or overwrite a concurrent companion's edit.
        if (row?.Version == version && row.AvatarId == id &&
            ((bytes == null && row.Ciphertext == null) ||
             (bytes != null && row.Ciphertext != null && bytes.SequenceEqual(row.Ciphertext))))
            return bytes == null ? Results.NoContent() : Results.Ok(new { id, version });
        if (row != null && version <= row.Version) return Error(409, "stale_version", row.Version);
        if (id != null && await db.ProfileAvatars.AnyAsync(p => p.AvatarId == id, ct))
            return Error(409, "avatar_exists");
        var now = clock.GetUtcNow();
        if (row == null)
        {
            row = new ProfileAvatar { IdentityId = owner, ChangeWindowStart = now };
            db.ProfileAvatars.Add(row);
        }
        if (bytes != null)
        {
            if (row.ChangeWindowStart <= now.AddDays(-1))
            {
                row.ChangeWindowStart = now;
                row.ChangeCount = 0;
            }
            if (row.ChangeCount >= Math.Max(0, limits.MaxAvatarChangesPerDay))
                return Error(429, "avatar_rate_limited");
            row.ChangeCount++;
        }
        row.Version = version;
        row.AvatarId = id;
        row.Ciphertext = bytes;
        row.UpdatedAt = now;
        try
        {
            await db.SaveChangesAsync(ct);
            await tx.CommitAsync(ct);
        }
        catch (DbUpdateException e) when (e.InnerException is PostgresException { SqlState: "23505" })
        {
            return Error(409, "avatar_exists");
        }
        return bytes == null ? Results.NoContent() : Results.Ok(new { id, version });
    }

    private static async Task<IResult> Download(Guid id, AppDbContext db, HttpResponse response, CancellationToken ct)
    {
        var bytes = await db.ProfileAvatars.AsNoTracking().Where(p => p.AvatarId == id)
            .Select(p => p.Ciphertext).SingleOrDefaultAsync(ct);
        response.Headers.CacheControl = "no-store";
        return bytes == null ? Error(404, "avatar_not_found") : Results.Bytes(bytes, "application/octet-stream");
    }
}
