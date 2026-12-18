// ---------------------------------------------------------------------------
// OrgCommunicationPolicy.cs — "must these two devices talk in a business
// conversation instead?" (P1, plan §8a item 5)
// ---------------------------------------------------------------------------
// Owner decision: the DEFAULT stays that two members enrolled in the same
// organization may still talk anonymously outside of it (1:1, anonymous
// group, anonymous call) — a business group is opt-in per conversation. An
// organization can additionally switch on Organization.RequireBusinessConversations
// ("audit all communication between our members"); once on, the server
// refuses those anonymous paths between two ACTIVELY enrolled devices of that
// organization. The organization's auditor device is never enrolled (it sits
// behind Organization.AuditorDeviceId, not OrgEnrollment), so a lookup miss
// for it is naturally "allowed" — nothing special-cases it here.
//
// Business mode can be entirely disabled (BusinessModeOptions.Enabled ==
// false) — in that case this must return "allowed" WITHOUT touching
// AuditDbContext, same rule every other business-adjacent code path follows.
//
// The 1:1 send path is hot, and the enrollment data lives in the OTHER
// database (KB3: no cross-DB join), so a short in-memory cache per device
// pair avoids two extra queries on every message. Cache invalidation: none —
// same tradeoff AuditorLivenessService.IsAliveAsync already makes, just
// documented again here. The cache duration is configurable
// (Business:PolicyCacheSeconds) specifically so tests that flip the policy
// mid-test can set it to 0.
// ---------------------------------------------------------------------------

using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Options;
using CallType.Api.Configuration;
using CallType.Audit.Infrastructure;

namespace CallType.Api.Services;

public class OrgCommunicationPolicy(
    AuditDbContext auditDb,
    BusinessModeOptions businessMode,
    IMemoryCache cache,
    IOptions<BusinessOptions> options,
    DeviceListService deviceLists)
{
    /// <summary>
    /// True when deviceA and deviceB may talk outside a business conversation
    /// (the common case). False when both are actively enrolled in an
    /// organization whose RequireBusinessConversations policy is on, and the
    /// caller should reject with "business_conversation_required".
    /// </summary>
    public async Task<bool> IsAllowedAsync(Guid deviceA, Guid deviceB, CancellationToken ct)
    {
        if (!businessMode.Enabled) return true;

        // Cache first, under the RAW pair (before identity mapping): this keeps
        // the pre-multi-device hot-path cost (the legacy group loop checks up to
        // 256 pairs per message, and mapping first would add 2 queries each). A
        // link/unlink is therefore reflected after PolicyCacheSeconds, the same
        // staleness as enrollment changes. Order-independent key.
        var (low, high) = deviceA.CompareTo(deviceB) <= 0 ? (deviceA, deviceB) : (deviceB, deviceA);
        var cacheKey = $"org-comm-policy:{low}:{high}";
        if (cache.TryGetValue(cacheKey, out bool cached))
            return cached;

        // Enrollment belongs to the PRIMARY device; a companion is never in
        // OrgEnrollments. Companions inherit the rules of their identity, so
        // map both sides here: every caller (legacy and fan-out) is covered
        // without touching them, and no companion can step around
        // RequireBusinessConversations.
        (deviceA, deviceB) = await deviceLists.PrimariesOfAsync(deviceA, deviceB, ct);
        if (deviceA == deviceB) return true;

        var allowed = await ComputeAllowedAsync(deviceA, deviceB, ct);
        var duration = TimeSpan.FromSeconds(Math.Max(0, options.Value.PolicyCacheSeconds));
        if (duration > TimeSpan.Zero)
            cache.Set(cacheKey, allowed, duration);
        return allowed;
    }

    /// <summary>
    /// The same rule as <see cref="IsAllowedAsync"/> for two IDENTITIES the
    /// caller already resolved (primary device ids), with no cache and no
    /// mapping of its own. For a caller that holds the device-list write
    /// lock: its answer must be about the identities the lock holds still,
    /// while the cached path may answer for the pair as it was before a
    /// link (the cache is keyed by raw device ids).
    /// </summary>
    public async Task<bool> IsAllowedBetweenIdentitiesAsync(Guid identityA, Guid identityB, CancellationToken ct)
    {
        if (!businessMode.Enabled || identityA == identityB) return true;
        return await ComputeAllowedAsync(identityA, identityB, ct);
    }

    /// <summary>
    /// Admission check of spaces (arch-spaces-channels.md 3.5): true when ANY
    /// pair (a, b) with a from <paramref name="entering"/> and b from
    /// <paramref name="entering"/> or <paramref name="present"/> (a != b) may
    /// NOT talk. WHY a batch instead of IsAllowedAsync per pair: an open
    /// channel of a 100 member space is up to 4950 pairs, and the per-pair
    /// path costs two queries each. Here it is three queries for the whole
    /// set, no cache (membership writes are rare and must see fresh policy).
    /// Same rule as ComputeAllowedAsync: both identities actively enrolled
    /// in one organization that requires business conversations.
    /// </summary>
    public async Task<bool> AnyRefusedAsync(IReadOnlyCollection<Guid> entering, IReadOnlyCollection<Guid> present,
        CancellationToken ct)
    {
        if (!businessMode.Enabled || entering.Count == 0) return false;
        var all = entering.Concat(present).Distinct().ToList();
        var primaries = await deviceLists.PrimariesOfManyAsync(all, ct);
        var enteringIds = entering.Select(id => primaries[id]).ToHashSet();
        var allIds = primaries.Values.ToHashSet();
        if (allIds.Count < 2) return false;

        var enrollments = await auditDb.OrgEnrollments.AsNoTracking()
            .Where(e => allIds.Contains(e.DeviceId) && e.RevokedAt == null)
            .Select(e => new { e.OrganizationId, e.DeviceId })
            .ToListAsync(ct);
        if (enrollments.Count == 0) return false;
        var orgIds = enrollments.Select(e => e.OrganizationId).Distinct().ToList();
        var strict = (await auditDb.Organizations.AsNoTracking()
                .Where(o => orgIds.Contains(o.OrganizationId) && o.RequireBusinessConversations)
                .Select(o => o.OrganizationId).ToListAsync(ct))
            .ToHashSet();
        // Per strict organization: a refused pair exists when an entering
        // identity is enrolled there together with at least one OTHER
        // identity of the set.
        foreach (var org in strict)
        {
            var enrolled = enrollments.Where(e => e.OrganizationId == org).Select(e => e.DeviceId).ToHashSet();
            if (enrolled.Count >= 2 && enrolled.Any(enteringIds.Contains)) return true;
        }
        return false;
    }

    private async Task<bool> ComputeAllowedAsync(Guid deviceA, Guid deviceB, CancellationToken ct)
    {
        // Both devices' active enrollments, intersected in memory — a
        // cross-database join isn't possible (KB3), and this is at most a
        // handful of rows per device.
        var enrollments = await auditDb.OrgEnrollments.AsNoTracking()
            .Where(e => (e.DeviceId == deviceA || e.DeviceId == deviceB) && e.RevokedAt == null)
            .Select(e => new { e.OrganizationId, e.DeviceId })
            .ToListAsync(ct);

        var sharedOrgIds = enrollments.Where(e => e.DeviceId == deviceA).Select(e => e.OrganizationId)
            .Intersect(enrollments.Where(e => e.DeviceId == deviceB).Select(e => e.OrganizationId))
            .ToList();
        if (sharedOrgIds.Count == 0) return true;

        var anyRequiresBusinessConversations = await auditDb.Organizations.AsNoTracking()
            .Where(o => sharedOrgIds.Contains(o.OrganizationId) && o.RequireBusinessConversations)
            .AnyAsync(ct);
        return !anyRequiresBusinessConversations;
    }
}
