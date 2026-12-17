// ---------------------------------------------------------------------------
// SpaceInviteService.cs - invite links: create, list, revoke, re-wrap,
// preview and join (A14-A16)
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md
// 3.2 (A14-A16) and 5.3; arch-agent-api.md 3.1 note (allowBots).
//
// A link is a bearer capability: inviteId + a secret in the URL fragment that
// never reaches the server. The server holds SHA-256 of the auth token
// derived from that secret and the grant wrapped under another key derived
// from it. An invite is USABLE only while it is alive (not revoked, expired
// or used up) AND carries the current space key epoch, so a link never hands
// out a key that a removed member also holds. Every unusable case answers
// the same 404 invite_not_found: a link holder learns nothing about why.
// ---------------------------------------------------------------------------

using System.Security.Cryptography;
using System.Text;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;
using CallType.Api.Models;

namespace CallType.Api.Services;

public class SpaceInviteService(AppDbContext db, SpaceService spaces, ChannelMutationService channels,
    DeviceListService deviceLists, TimeProvider clock)
{
    private static readonly byte[] AuthDomain = [.. Encoding.UTF8.GetBytes("CallType-SpaceInvite-v1"), 0x00];

    /// <summary>SHA-256("CallType-SpaceInvite-v1" 0x00 authToken): what A14 stores and A16 compares.</summary>
    public static byte[] AuthTokenHash(byte[] authToken) => SHA256.HashData([.. AuthDomain, .. authToken]);

    public static byte[] ParseWrappedKey(string? base64)
    {
        byte[] bytes;
        try { bytes = Convert.FromBase64String(base64 ?? ""); }
        catch (FormatException) { throw new SpaceException(400, "invalid_invite"); }
        if (bytes.Length is < SpaceInvite.MinWrappedKeyBytes or > SpaceInvite.MaxWrappedKeyBytes)
            throw new SpaceException(400, "invalid_invite");
        return bytes;
    }

    private static InviteDto ToDto(SpaceInvite i, int spaceEpoch) => new(i.InviteId, i.CreatedBy, i.CreatedAt,
        i.ExpiresAt, i.MaxUses, i.Uses, i.RevokedAt is not null, i.AllowBots, i.KeyEpoch, i.KeyEpoch != spaceEpoch);

    private static KeyDto KeyOf(SpaceKeyEpoch k) => new(k.Epoch, Convert.ToBase64String(k.Commitment),
        Convert.ToBase64String(k.Signature), k.SignerDeviceId, k.SignerRole);

    /// <summary>
    /// Section 2: owner and admins always; a human member when
    /// membersCanInvite; a bot member never (a bot owner, D23, is an owner).
    /// </summary>
    private static bool MayInvite(Space space, string role, SpaceCaller caller) =>
        ChannelMutationService.IsSpaceAdmin(role) || (space.MembersCanInvite && !caller.IsBot);

    // -----------------------------------------------------------------------
    // A14 create
    // -----------------------------------------------------------------------

    public async Task<InviteDto> CreateAsync(Guid spaceId, CreateSpaceInviteRequest request, SpaceCaller caller,
        CancellationToken ct)
    {
        if (request.InviteId is not { } inviteId || inviteId == Guid.Empty || request.KeyEpoch is not { } keyEpoch)
            throw new SpaceException(400, "invalid_request");
        byte[] hash;
        try { hash = Convert.FromBase64String(request.AuthTokenHash ?? ""); }
        catch (FormatException) { throw new SpaceException(400, "invalid_invite"); }
        if (hash.Length != 32) throw new SpaceException(400, "invalid_invite");
        var wrappedKey = ParseWrappedKey(request.WrappedKey);
        if (request.MaxUses is { } max && (max < 1 || max > SpaceInvite.MaxUsesLimit))
            throw new SpaceException(400, "invalid_invite");
        var now = clock.GetUtcNow();
        if (request.ExpiresAt is { } expires && (expires <= now || expires > now + SpaceInvite.MaxLifetime))
            throw new SpaceException(400, "invalid_invite");

        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        if (!MayInvite(space, role, caller)) throw new SpaceException(403, "not_allowed");
        // "No expiry" is an owner and admin decision (owner question Q5).
        if (request.ExpiresAt is null && !ChannelMutationService.IsSpaceAdmin(role))
            throw new SpaceException(403, "not_allowed");
        // A link created now would carry a key the removed member holds.
        if (space.RekeyPending) throw new SpaceException(409, "rekey_pending");
        if (keyEpoch != space.KeyEpoch) throw new SpaceException(409, "stale_key_epoch");
        if (await db.SpaceInvites.AnyAsync(i => i.InviteId == inviteId, ct))
            throw new SpaceException(409, "invite_exists");
        var alive = await db.SpaceInvites.Where(i => i.SpaceId == spaceId && i.RevokedAt == null
                && (i.ExpiresAt == null || i.ExpiresAt > now) && (i.MaxUses == null || i.Uses < i.MaxUses))
            .CountAsync(ct);
        if (alive >= SpaceInvite.MaxActivePerSpace) throw new SpaceException(409, "invite_limit");

        var invite = new SpaceInvite
        {
            InviteId = inviteId, SpaceId = spaceId, CreatedBy = caller.Identity, CreatedAt = now,
            ExpiresAt = request.ExpiresAt, MaxUses = request.MaxUses, AllowBots = request.AllowBots ?? false,
            AuthTokenHash = hash, WrappedKey = wrappedKey, KeyEpoch = keyEpoch
        };
        db.SpaceInvites.Add(invite);
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
        return ToDto(invite, space.KeyEpoch);
    }

    // -----------------------------------------------------------------------
    // A15 list, revoke, re-wrap
    // -----------------------------------------------------------------------

    /// <summary>Owner and admins see every invite (provenance), others their own (a companion may read).</summary>
    public async Task<List<InviteDto>> ListAsync(Guid spaceId, SpaceCaller caller, CancellationToken ct)
    {
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var epoch = await db.Spaces.Where(s => s.SpaceId == spaceId).Select(s => s.KeyEpoch).SingleAsync(ct);
        var all = ChannelMutationService.IsSpaceAdmin(role);
        var rows = await db.SpaceInvites.AsNoTracking()
            .Where(i => i.SpaceId == spaceId && (all || i.CreatedBy == caller.Identity))
            .OrderBy(i => i.CreatedAt).ThenBy(i => i.InviteId).ToListAsync(ct);
        return rows.Select(i => ToDto(i, epoch)).ToList();
    }

    /// <summary>An invite of the space the caller may see (admin: all, else its own), or 404.</summary>
    private async Task<SpaceInvite> VisibleInviteAsync(Guid spaceId, Guid inviteId, Guid identity, string role,
        CancellationToken ct)
    {
        var invite = await db.SpaceInvites.SingleOrDefaultAsync(i => i.InviteId == inviteId && i.SpaceId == spaceId, ct);
        if (invite is null || (invite.CreatedBy != identity && !ChannelMutationService.IsSpaceAdmin(role)))
            throw new SpaceException(404, "invite_not_found");
        return invite;
    }

    public async Task RevokeAsync(Guid spaceId, Guid inviteId, SpaceCaller caller, CancellationToken ct)
    {
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var invite = await VisibleInviteAsync(spaceId, inviteId, caller.Identity, role, ct);
        invite.RevokedAt ??= clock.GetUtcNow();
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
    }

    /// <summary>
    /// Re-wrap after a rotation (5.3): only the creator holds the link
    /// secret, so only the creator can; the epoch must be the current one.
    /// </summary>
    public async Task<InviteDto> RewrapAsync(Guid spaceId, Guid inviteId, RewrapInviteRequest request,
        SpaceCaller caller, CancellationToken ct)
    {
        if (request.KeyEpoch is not { } keyEpoch) throw new SpaceException(400, "invalid_request");
        var wrappedKey = ParseWrappedKey(request.WrappedKey);
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var invite = await VisibleInviteAsync(spaceId, inviteId, caller.Identity, role, ct);
        if (invite.CreatedBy != caller.Identity) throw new SpaceException(403, "not_allowed");
        if (invite.RevokedAt is not null) throw new SpaceException(404, "invite_not_found");
        if (space.RekeyPending) throw new SpaceException(409, "rekey_pending");
        if (keyEpoch != space.KeyEpoch) throw new SpaceException(409, "stale_key_epoch");
        invite.WrappedKey = wrappedKey;
        invite.KeyEpoch = keyEpoch;
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
        return ToDto(invite, space.KeyEpoch);
    }

    // -----------------------------------------------------------------------
    // A16 preview and join
    // -----------------------------------------------------------------------

    private static SpaceException NotFound() => new(404, "invite_not_found");

    /// <summary>
    /// The invite and its space when the link is usable, else the generic
    /// 404. The token is compared in constant time; a malformed token is
    /// just a wrong token.
    /// </summary>
    private async Task<(SpaceInvite Invite, Space Space)> UsableAsync(InviteAccessRequest request, bool track,
        CancellationToken ct)
    {
        if (request.InviteId is not { } inviteId) throw NotFound();
        byte[] token;
        try { token = Convert.FromBase64String(request.AuthToken ?? ""); }
        catch (FormatException) { throw NotFound(); }
        var hash = AuthTokenHash(token);
        var invites = track ? db.SpaceInvites : db.SpaceInvites.AsNoTracking();
        var invite = await invites.SingleOrDefaultAsync(i => i.InviteId == inviteId, ct);
        if (invite is null || !CryptographicOperations.FixedTimeEquals(hash, invite.AuthTokenHash)) throw NotFound();
        var space = await db.Spaces.AsNoTracking()
            .SingleOrDefaultAsync(s => s.SpaceId == invite.SpaceId && s.DeletedAt == null, ct);
        // A stale invite (behind the current epoch) answers like a missing
        // one until its creator re-wraps it: an invite always carries the
        // CURRENT key (CR-01).
        if (space is null || !invite.IsAlive(clock.GetUtcNow()) || invite.KeyEpoch != space.KeyEpoch) throw NotFound();
        return (invite, space);
    }

    private async Task<KeyDto> CurrentKeyAsync(Space space, CancellationToken ct) =>
        KeyOf(await db.SpaceKeyEpochs.AsNoTracking()
            .SingleAsync(k => k.SpaceId == space.SpaceId && k.ScopeId == space.SpaceId && k.Epoch == space.KeyEpoch, ct));

    public async Task<InvitePreviewResponse> PreviewAsync(InviteAccessRequest request, SpaceCaller caller,
        CancellationToken ct)
    {
        var (invite, space) = await UsableAsync(request, track: false, ct);
        if (caller.IsBot && !invite.AllowBots) throw new SpaceException(403, "bots_not_allowed");
        var memberCount = await db.SpaceMembers.CountAsync(m => m.SpaceId == space.SpaceId, ct);
        var state = await db.SpaceBlobs.AsNoTracking().SingleOrDefaultAsync(
            b => b.SpaceId == space.SpaceId && b.ScopeId == space.SpaceId && b.Kind == SpaceBlob.KindState, ct);
        return new InvitePreviewResponse(space.SpaceId, memberCount, space.KeyEpoch, await CurrentKeyAsync(space, ct),
            Convert.ToBase64String(invite.WrappedKey), state is null ? null : SpaceKeyService.ToDto(state));
    }

    /// <summary>
    /// Join: ONE transaction under the space row lock that adds the identity
    /// like A6 (space row + the default channel and every open channel, with
    /// the admission and capacity checks of every channel it enters) and
    /// counts the use. A joiner therefore never ends up without channels
    /// (Buzz bug). Joining stays possible while RekeyPending: the invite
    /// carries the current key and nothing new is sealed under it meanwhile.
    /// </summary>
    public async Task<JoinSpaceResponse> JoinAsync(InviteAccessRequest request, SpaceCaller caller,
        SpaceChangeBatch batch, CancellationToken ct)
    {
        var (found, _) = await UsableAsync(request, track: false, ct);

        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        // Identity lock first (see LockIdentitiesAsync). The identity was
        // resolved before the lock: a link that moved this device under
        // another identity may have committed while this request waited, and
        // the join would then add an identity the caller no longer speaks
        // for. The client simply retries (it resolves again).
        await channels.LockIdentitiesAsync([caller.Device, caller.Identity], ct);
        if (await deviceLists.PrimaryOfAsync(caller.Device, ct) != caller.Identity)
            throw new SpaceException(409, "identity_changed");
        if (!await db.Devices.AnyAsync(d => d.DeviceId == caller.Identity, ct))
            throw new SpaceException(401, "unauthorized");
        Space space;
        try { space = await channels.LockSpaceAsync(found.SpaceId, ct); }
        catch (SpaceException) { throw NotFound(); }
        // Re-read under the lock: two joins racing for the last use, or a
        // rotation or revocation committed meanwhile.
        var (invite, _) = await UsableAsync(request, track: true, ct);
        if (caller.IsBot && !invite.AllowBots) throw new SpaceException(403, "bots_not_allowed");

        var role = await channels.SpaceRoleAsync(space.SpaceId, caller.Identity, ct);
        if (role is null)
        {
            var member = await channels.AddSpaceMemberAsync(space, caller.Identity, caller.IsBot, null,
                invite.InviteId, batch, ct, botEntersDefaultChannel: true);
            role = member.Role;
            invite.Uses++;
            invite.LastUsedAt = clock.GetUtcNow();
            await db.SaveChangesAsync(ct);
        }
        await tx.CommitAsync(ct);
        return new JoinSpaceResponse(space.SpaceId, role, space.KeyEpoch, await CurrentKeyAsync(space, ct),
            Convert.ToBase64String(invite.WrappedKey), space.DefaultChannelId);
    }

    // -----------------------------------------------------------------------
    // Cleanup (SpaceCleanupService)
    // -----------------------------------------------------------------------

    /// <summary>
    /// Deletes invites dead for 30 days (revoked, expired, used up) and
    /// staged rekeys past their 24 hours. Stale invites are alive and stay.
    /// </summary>
    public async Task<(int Invites, int Rekeys)> PurgeAsync(CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        var cutoff = now - SpaceInvite.PurgeAfter;
        var invites = await db.SpaceInvites.Where(i => i.RevokedAt < cutoff || i.ExpiresAt < cutoff
                || (i.MaxUses != null && i.Uses >= i.MaxUses && i.LastUsedAt < cutoff))
            .ExecuteDeleteAsync(ct);
        var rekeys = await db.SpaceRekeys.Where(r => r.ExpiresAt <= now).ExecuteDeleteAsync(ct);
        return (invites, rekeys);
    }
}

// ---------------------------------------------------------------------------
// Wire shapes (A14-A16). Binary values are base64.
// ---------------------------------------------------------------------------

public record CreateSpaceInviteRequest(Guid? InviteId, string? AuthTokenHash, string? WrappedKey, int? KeyEpoch,
    DateTimeOffset? ExpiresAt, int? MaxUses, bool? AllowBots);
public record InviteDto(Guid InviteId, Guid CreatedBy, DateTimeOffset CreatedAt, DateTimeOffset? ExpiresAt,
    int? MaxUses, int Uses, bool Revoked, bool AllowBots, int KeyEpoch, bool Stale);
public record RewrapInviteRequest(string? WrappedKey, int? KeyEpoch);
public record InviteAccessRequest(Guid? InviteId, string? AuthToken);
public record InvitePreviewResponse(Guid SpaceId, int MemberCount, int KeyEpoch, KeyDto Key, string WrappedKey,
    BlobDto? State);
public record JoinSpaceResponse(Guid SpaceId, string Role, int KeyEpoch, KeyDto Key, string WrappedKey,
    Guid DefaultChannelId);
