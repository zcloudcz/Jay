using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;

namespace CallType.Api.Services;

/// <summary>
/// Routing lookups over device lists. "Identity" = primary device ID; a
/// device that is in no list is its own identity.
/// </summary>
public class DeviceListService(AppDbContext db)
{
    /// <summary>
    /// The identity fence: the device-list write lock in SHARED mode, as the
    /// FIRST statement of a transaction that decides by "which identity is
    /// this device" (spec 2026-12-17-any-device-management, "Identity fence").
    ///
    /// WHY: a row lock on a group or space does not stop PUT device-list,
    /// which holds this lock exclusively. Without the fence two lookups of
    /// one request could see two different mappings (a companion moved from
    /// one identity to another in between), so the identity that passed the
    /// authorization and the one whose row is changed could differ. Under
    /// the fence every lookup of the transaction sees ONE mapping.
    ///
    /// Shared, so requests never wait for each other on it; only a list
    /// write (rare, interactive) waits for the requests in flight. It must
    /// come before any identity, space or group lock: PUT device-list takes
    /// the list lock first and those afterwards, and a different order here
    /// could wait in a cycle.
    /// </summary>
    public Task ShareListLockAsync(CancellationToken ct) =>
        // The key is a compile-time constant, not user input.
        db.Database.ExecuteSqlRawAsync(
            $"SELECT pg_advisory_xact_lock_shared({Endpoints.DeviceListEndpoints.ListWriteLockKey})", ct);

    /// <summary>
    /// The same lock in EXCLUSIVE mode, for a transaction that CHANGES the
    /// mapping outside PUT device-list (device deletion, whose FK cascade
    /// removes list rows). First statement, same order rule as above.
    /// </summary>
    public Task TakeListLockAsync(CancellationToken ct) =>
        db.Database.ExecuteSqlRawAsync(
            $"SELECT pg_advisory_xact_lock({Endpoints.DeviceListEndpoints.ListWriteLockKey})", ct);

    public async Task<Guid> PrimaryOfAsync(Guid deviceId, CancellationToken ct) =>
        await db.DeviceListMembers.Where(m => m.DeviceId == deviceId)
            .Select(m => (Guid?)m.PrimaryDeviceId).FirstOrDefaultAsync(ct) ?? deviceId;

    /// <summary>Primary of each given device in ONE query; standalone devices map to themselves.</summary>
    public async Task<Dictionary<Guid, Guid>> PrimariesOfManyAsync(IReadOnlyCollection<Guid> deviceIds, CancellationToken ct)
    {
        var rows = await db.DeviceListMembers.Where(m => deviceIds.Contains(m.DeviceId))
            .Select(m => new { m.DeviceId, m.PrimaryDeviceId }).ToListAsync(ct);
        var map = deviceIds.ToDictionary(id => id, id => id);
        foreach (var r in rows) map[r.DeviceId] = r.PrimaryDeviceId;
        return map;
    }

    /// <summary>Both mappings in ONE query (policy hot path).</summary>
    public async Task<(Guid, Guid)> PrimariesOfAsync(Guid a, Guid b, CancellationToken ct)
    {
        var rows = await db.DeviceListMembers.Where(m => m.DeviceId == a || m.DeviceId == b)
            .Select(m => new { m.DeviceId, m.PrimaryDeviceId }).ToListAsync(ct);
        return (rows.FirstOrDefault(r => r.DeviceId == a)?.PrimaryDeviceId ?? a,
                rows.FirstOrDefault(r => r.DeviceId == b)?.PrimaryDeviceId ?? b);
    }

    /// <summary>
    /// Every device of the given identities: the primaries themselves plus
    /// their companions. A companion that deleted itself is already gone here
    /// (FK cascade), which is what lets a sender drop it without a new list.
    /// </summary>
    public async Task<HashSet<Guid>> DevicesOfAsync(IReadOnlyCollection<Guid> primaryIds, CancellationToken ct)
    {
        var devices = primaryIds.ToHashSet();
        devices.UnionWith(await db.DeviceListMembers
            .Where(m => primaryIds.Contains(m.PrimaryDeviceId))
            .Select(m => m.DeviceId).ToListAsync(ct));
        return devices;
    }
}
