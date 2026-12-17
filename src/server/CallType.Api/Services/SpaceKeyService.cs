// ---------------------------------------------------------------------------
// SpaceKeyService.cs - encrypted blobs (A18, A19) and the staged rekey (A17)
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md
// 3.2 (A17-A19), 6.4 and 6.6; canvas gate arch-canvas-search-ask.md 1.1.
//
// The server cannot open a blob. What it enforces is the SLOT: who may write
// it (role gate, recorded as AuthorRole), under which key kind and epoch, at
// which version (optimistic concurrency), and never while the scope's key
// waits for a rotation (rekey_pending), so nothing new is sealed under a key
// a removed member still holds.
//
// The rotation is staged (decision D24): begin -> stage every slot -> commit
// in ONE transaction under the space row lock. The commit is the only place
// that moves an epoch and clears RekeyPending, and it does so together with
// replacing every blob of the scope, so no state exists in which the flag is
// cleared while a blob is still under the old epoch (AC-A16).
// ---------------------------------------------------------------------------

using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;
using CallType.Api.Models;

namespace CallType.Api.Services;

public class SpaceKeyService(AppDbContext db, SpaceService spaces, ChannelMutationService channels,
    TimeProvider clock)
{
    // -----------------------------------------------------------------------
    // Scopes
    // -----------------------------------------------------------------------

    /// <summary>A scope of a space: the space itself (Channel null) or one of its channels.</summary>
    private sealed record Scope(Guid ScopeId, Group? Channel)
    {
        public bool IsSpace => Channel is null;
        public bool IsOpenChannel => Channel?.Visibility == Group.VisibilityOpen;
    }

    private async Task<Scope> ScopeAsync(Space space, Guid scopeId, CancellationToken ct)
    {
        if (scopeId == space.SpaceId) return new Scope(scopeId, null);
        var group = await db.Groups.SingleOrDefaultAsync(g => g.GroupId == scopeId && g.SpaceId == space.SpaceId, ct)
            ?? throw new SpaceException(404, "channel_not_found");
        return new Scope(scopeId, group);
    }

    /// <summary>Key kind and epoch every write to the scope must use now (5.1).</summary>
    private static (string KeyKind, int Epoch) CurrentKey(Space space, Scope scope) =>
        scope.IsSpace ? (SpaceBlob.KeyKindSpace, space.KeyEpoch)
        : scope.IsOpenChannel ? (SpaceBlob.KeyKindOpen, space.KeyEpoch)
        : (SpaceBlob.KeyKindPrivate, scope.Channel!.KeyEpoch);

    /// <summary>An open channel's key derives from the space key, so the space flag decides.</summary>
    private static bool KeyPending(Space space, Scope scope) =>
        scope.IsSpace || scope.IsOpenChannel ? space.RekeyPending : scope.Channel!.RekeyPending;

    private Task<bool> IsChannelMemberAsync(Guid groupId, Guid identity, CancellationToken ct) =>
        db.GroupMembers.AnyAsync(m => m.GroupId == groupId && m.DeviceId == identity, ct);

    private Task<bool> IsChannelManagerAsync(Guid groupId, Guid identity, CancellationToken ct) =>
        db.GroupMembers.AnyAsync(m => m.GroupId == groupId && m.DeviceId == identity && m.Role == "admin", ct);

    /// <summary>
    /// "Member of the scope" (A18): any space member for the space scope, a
    /// member of the channel otherwise. Owner and admins outside a private
    /// channel manage it but never read it; a bot outside an open channel
    /// could derive its key (5.1 note) and is refused its blobs here.
    /// </summary>
    private async Task RequireScopeMemberAsync(Scope scope, Guid identity, CancellationToken ct)
    {
        if (!scope.IsSpace && !await IsChannelMemberAsync(scope.ScopeId, identity, ct))
            throw new SpaceException(404, "channel_not_found");
    }

    private static string ParseKind(string kind) => kind is SpaceBlob.KindState or SpaceBlob.KindCanvas
        ? kind
        : throw new SpaceException(400, "invalid_kind");

    public static BlobDto ToDto(SpaceBlob b) => new(b.Version, b.KeyKind, b.KeyEpoch, b.UpdatedBy, b.AuthorRole,
        b.UpdatedAt, Convert.ToBase64String(b.Ciphertext));

    private static Dictionary<string, object?> Conflict(SpaceBlob? current) =>
        new() { ["current"] = current is null ? null : ToDto(current) };

    // -----------------------------------------------------------------------
    // A18, A19 blobs
    // -----------------------------------------------------------------------

    public async Task<BlobDto> GetBlobAsync(Guid spaceId, Guid scopeId, string kind, SpaceCaller caller,
        CancellationToken ct)
    {
        kind = ParseKind(kind);
        await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var space = await db.Spaces.AsNoTracking().SingleAsync(s => s.SpaceId == spaceId, ct);
        var scope = await ScopeAsync(space, scopeId, ct);
        await RequireScopeMemberAsync(scope, caller.Identity, ct);
        var blob = await db.SpaceBlobs.AsNoTracking()
            .SingleOrDefaultAsync(b => b.SpaceId == spaceId && b.ScopeId == scopeId && b.Kind == kind, ct)
            ?? throw new SpaceException(404, "no_blob");
        return ToDto(blob);
    }

    /// <summary>
    /// The role a write of <paramref name="kind"/> to the scope is authorized
    /// under, recorded as AuthorRole, or the refusal (section 2 and epic F):
    /// space state = owner/admin; channel state = a channel manager who is a
    /// member (StateAuthorRole); canvas = owner/admin, for a CHANNEL canvas
    /// also its channel managers, every human member when canvasEdit =
    /// members, a bot member when botsEditCanvas.
    /// </summary>
    private async Task<string> WriteRoleAsync(Space space, Scope scope, string kind, SpaceCaller caller, string role,
        CancellationToken ct)
    {
        if (kind == SpaceBlob.KindState)
        {
            // State is management: the identity's role decides, whichever of
            // its devices writes (the device is recorded as the author).
            if (scope.IsSpace)
            {
                SpaceService.RequireSpaceAdmin(role);
                return role;
            }
            if (!await IsChannelManagerAsync(scope.ScopeId, caller.Identity, ct))
                throw new SpaceException(403, "not_allowed");
            return ChannelMutationService.StateAuthorRole(role);
        }

        // Canvas: a companion may publish (its identity's role decides).
        if (ChannelMutationService.IsSpaceAdmin(role)) return role;
        if (caller.IsBot)
            return space.BotsEditCanvas ? "bot" : throw new SpaceException(403, "canvas_edit_not_allowed");
        // WHY a manager under canvasEdit "admins" (owner decision 2026-12-11):
        // a channel manager is the admin of its channel. It already renames
        // the channel and re-seals its canvas in a rotation (A17), so a gate
        // that refused its direct write protected nothing. Recorded as
        // "manager" in both settings, so the canvas stays valid for readers
        // when the space switches back from "members" to "admins". The space
        // canvas has no manager: only owner and admin there.
        if (!scope.IsSpace && await IsChannelManagerAsync(scope.ScopeId, caller.Identity, ct))
            return "manager";
        return space.CanvasEdit == Space.CanvasEditMembers
            ? SpaceMember.RoleMember
            : throw new SpaceException(403, "canvas_edit_not_allowed");
    }

    /// <summary>A19: stores version baseVersion + 1 under the scope's current key.</summary>
    public async Task<BlobWriteResponse> PutBlobAsync(Guid spaceId, Guid scopeId, string kind, PutBlobRequest request,
        SpaceCaller caller, SpaceChangeBatch batch, CancellationToken ct)
    {
        kind = ParseKind(kind);
        if (request.BaseVersion is not { } baseVersion || baseVersion < 0 || request.KeyEpoch is not { } keyEpoch)
            throw new SpaceException(400, "invalid_request");

        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var scope = await ScopeAsync(space, scopeId, ct);
        await RequireScopeMemberAsync(scope, caller.Identity, ct);
        var authorRole = await WriteRoleAsync(space, scope, kind, caller, role, ct);
        var ciphertext = SpaceService.ParseBlob(request.Ciphertext, kind);

        if (KeyPending(space, scope)) throw new SpaceException(409, "rekey_pending");
        var (keyKind, epoch) = CurrentKey(space, scope);
        // The epoch alone does not name the key: after an open -> private
        // conversion both the space and the channel can be at epoch 1. A
        // writer that missed the conversion would seal under the open key
        // and the server would label the ciphertext "private" (unreadable
        // for the channel, readable with the open key). The optional
        // keyKind is checked here, under the space lock; absent = an old
        // client, epoch check only.
        if (keyEpoch != epoch || (request.KeyKind is { } sealedKind && sealedKind != keyKind))
            throw new SpaceException(409, "stale_key_epoch",
                new Dictionary<string, object?> { ["keyEpoch"] = epoch, ["keyKind"] = keyKind });
        var blob = await db.SpaceBlobs.SingleOrDefaultAsync(
            b => b.SpaceId == spaceId && b.ScopeId == scopeId && b.Kind == kind, ct);
        if ((blob?.Version ?? 0) != baseVersion)
            throw new SpaceException(409, "version_conflict", Conflict(blob));

        if (blob is null)
        {
            blob = new SpaceBlob { SpaceId = spaceId, ScopeId = scopeId, Kind = kind };
            db.SpaceBlobs.Add(blob);
        }
        blob.Version = baseVersion + 1;
        blob.KeyKind = keyKind;
        blob.KeyEpoch = epoch;
        // The authenticated DEVICE is the author (a companion for a canvas):
        // receivers check the blob's signed author against this value.
        blob.UpdatedBy = caller.Device;
        blob.AuthorRole = authorRole;
        blob.UpdatedAt = clock.GetUtcNow();
        blob.Ciphertext = ciphertext;
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        await AddScopeEventAsync(space.SpaceId, scope, kind, batch, ct);
        return new BlobWriteResponse(blob.Version, blob.KeyEpoch, blob.UpdatedBy, blob.AuthorRole, blob.UpdatedAt);
    }

    private async Task AddScopeEventAsync(Guid spaceId, Scope scope, string reason, SpaceChangeBatch batch,
        CancellationToken ct)
    {
        if (scope.IsSpace) batch.Add(await channels.SpaceIdentitiesAsync(spaceId, ct), spaceId, reason, spaceId);
        else await channels.AddChannelEventAsync(spaceId, scope.Channel!, reason, batch, ct);
    }

    // -----------------------------------------------------------------------
    // A17 staged rekey
    // -----------------------------------------------------------------------

    /// <summary>
    /// Every slot the rotation must replace, with its stored version:
    /// space scope = the space blobs and the blobs of every OPEN channel
    /// (their keys derive from the space key); a channel = its own blobs.
    /// Computed again at commit, so a slot created after begin (a first
    /// canvas, a new open channel) makes the commit incomplete instead of
    /// leaving it under the old key.
    /// </summary>
    private async Task<List<SpaceBlob>> SlotsAsync(Guid spaceId, Guid scopeId, bool spaceScope, CancellationToken ct)
    {
        if (!spaceScope)
            return await db.SpaceBlobs.Where(b => b.SpaceId == spaceId && b.ScopeId == scopeId)
                .OrderBy(b => b.ScopeId).ThenBy(b => b.Kind).ToListAsync(ct);
        var open = db.Groups.Where(g => g.SpaceId == spaceId && g.Visibility == Group.VisibilityOpen)
            .Select(g => g.GroupId);
        return await db.SpaceBlobs.Where(b => b.SpaceId == spaceId && (b.ScopeId == spaceId || open.Contains(b.ScopeId)))
            .OrderBy(b => b.ScopeId).ThenBy(b => b.Kind).ToListAsync(ct);
    }

    /// <summary>
    /// Who may rotate (section 2): the space key = owner or admin; a private
    /// channel key = a channel manager who is a member (owner and admins only
    /// when members), never a bot; a visibility change = a channel manager
    /// who is a member (a bot creator included). Returns the role the key
    /// is signed under (SignerRole).
    /// </summary>
    private async Task<string> RotatorRoleAsync(Scope scope, string? targetVisibility, SpaceCaller caller,
        string role, CancellationToken ct)
    {
        if (scope.IsSpace)
        {
            SpaceService.RequireSpaceAdmin(role);
            return role;
        }
        if (!await IsChannelMemberAsync(scope.ScopeId, caller.Identity, ct))
        {
            // A private channel the caller may not list answers like a missing one.
            var hidden = scope.Channel!.Visibility == Group.VisibilityPrivate && !ChannelMutationService.IsSpaceAdmin(role);
            throw hidden ? new SpaceException(404, "channel_not_found") : new SpaceException(403, "not_allowed");
        }
        if (!await IsChannelManagerAsync(scope.ScopeId, caller.Identity, ct))
            throw new SpaceException(403, "not_allowed");
        if (targetVisibility is null && caller.IsBot && !ChannelMutationService.IsSpaceAdmin(role))
            throw new SpaceException(403, "not_allowed");
        return ChannelMutationService.StateAuthorRole(role);
    }

    /// <summary>
    /// The epoch a rotation of the scope must target now: current + 1 for a
    /// random key (space, private channel, open to private); the current
    /// SPACE epoch for private to open (the blobs move to the derived key).
    /// </summary>
    private static int TargetEpoch(Space space, Scope scope, string? targetVisibility) =>
        scope.IsSpace ? space.KeyEpoch + 1
        : targetVisibility == Group.VisibilityOpen ? space.KeyEpoch
        : scope.Channel!.KeyEpoch + 1;

    private static void ValidateTarget(Space space, Scope scope, string? targetVisibility)
    {
        if (targetVisibility is not (null or Group.VisibilityOpen or Group.VisibilityPrivate))
            throw new SpaceException(400, "invalid_visibility");
        if (scope.IsSpace)
        {
            if (targetVisibility is not null) throw new SpaceException(400, "invalid_visibility");
            return;
        }
        var current = scope.Channel!.Visibility;
        // An open channel has no key of its own: it is rotated with the space.
        if (targetVisibility is null && current == Group.VisibilityOpen)
            throw new SpaceException(400, "invalid_request");
        if (targetVisibility == current) throw new SpaceException(400, "invalid_visibility");
        if (targetVisibility == Group.VisibilityPrivate && scope.ScopeId == space.DefaultChannelId)
            throw new SpaceException(409, "default_channel");
    }

    public async Task<RekeyBeginResponse> BeginAsync(Guid spaceId, RekeyBeginRequest request, SpaceCaller caller,
        CancellationToken ct)
    {
        if (request.ScopeId is not { } scopeId || request.Epoch is not { } epoch)
            throw new SpaceException(400, "invalid_request");
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var scope = await ScopeAsync(space, scopeId, ct);
        var target = request.TargetVisibility;
        // Who may SEE the channel is decided before anything about it is
        // validated: a space member outside a private channel must get the
        // same 404 as for an unknown id, not a 400 that confirms it exists.
        if (!scope.IsSpace && scope.Channel!.Visibility == Group.VisibilityPrivate
            && !ChannelMutationService.IsSpaceAdmin(role)
            && !await IsChannelMemberAsync(scope.ScopeId, caller.Identity, ct))
            throw new SpaceException(404, "channel_not_found");
        ValidateTarget(space, scope, target);
        await RotatorRoleAsync(scope, target, caller, role, ct);

        // Private to open has no new random key; everything else needs one.
        var toOpen = target == Group.VisibilityOpen;
        (byte[] Commitment, byte[] Signature)? key = null;
        if (toOpen)
        {
            if (request.Key is not null) throw new SpaceException(400, "invalid_key");
            // Staged blobs would be sealed under a space key a removed member holds.
            if (space.RekeyPending) throw new SpaceException(409, "rekey_pending");
        }
        else key = SpaceService.ParseKey(request.Key);

        var expected = TargetEpoch(space, scope, target);
        if (epoch != expected)
            throw new SpaceException(409, "stale_key_epoch");

        var now = clock.GetUtcNow();
        var running = await db.SpaceRekeys
            .Where(r => r.SpaceId == spaceId && r.ScopeId == scopeId && r.ExpiresAt > now).ToListAsync(ct);
        if (running.Any(r => r.StartedBy != caller.Device && r.StartedAt > now - SpaceRekey.TakeoverAfter))
            throw new SpaceException(409, "rekey_in_progress");
        // The caller's own earlier attempt is replaced (crash recovery that
        // began again). Another caller's attempt older than 10 minutes stays:
        // if it still commits first, this one gets stale_key_epoch.
        db.SpaceRekeys.RemoveRange(running.Where(r => r.StartedBy == caller.Device));

        var rekey = new SpaceRekey
        {
            RekeyId = Guid.NewGuid(), SpaceId = spaceId, ScopeId = scopeId, Epoch = epoch,
            Commitment = key?.Commitment, Signature = key?.Signature, TargetVisibility = target,
            StartedBy = caller.Device, StartedAt = now, ExpiresAt = now + SpaceRekey.Lifetime
        };
        db.SpaceRekeys.Add(rekey);
        await db.SaveChangesAsync(ct);
        var slots = await SlotsAsync(spaceId, scopeId, scope.IsSpace, ct);
        await tx.CommitAsync(ct);
        return new RekeyBeginResponse(rekey.RekeyId, space.MemberVersion,
            slots.Select(s => new RekeySlotDto(s.ScopeId, s.Kind, s.Version)).ToList(), rekey.ExpiresAt);
    }

    /// <summary>The caller's own, unexpired rekey of this space, or 404 rekey_not_found.</summary>
    private async Task<SpaceRekey> OwnRekeyAsync(Guid spaceId, Guid rekeyId, SpaceCaller caller, CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        return await db.SpaceRekeys.Include(r => r.Blobs).SingleOrDefaultAsync(
                r => r.RekeyId == rekeyId && r.SpaceId == spaceId && r.StartedBy == caller.Device && r.ExpiresAt > now,
                ct)
            ?? throw new SpaceException(404, "rekey_not_found");
    }

    public async Task StageAsync(Guid spaceId, Guid rekeyId, Guid scopeId, string kind, StageBlobRequest request,
        SpaceCaller caller, CancellationToken ct)
    {
        kind = ParseKind(kind);
        if (request.BaseVersion is not { } baseVersion) throw new SpaceException(400, "invalid_request");
        var ciphertext = SpaceService.ParseBlob(request.Ciphertext, kind);
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var rekey = await OwnRekeyAsync(spaceId, rekeyId, caller, ct);
        // Authority is re-checked NOW, before any slot or conflict data is
        // returned: a manager who lost the channel (removed, demoted, or the
        // channel converted) must not use an old rekey id to read the
        // current ciphertext through version_conflict.
        await RotatorRoleAsync(await ScopeAsync(space, rekey.ScopeId, ct), rekey.TargetVisibility, caller, role, ct);
        var slots = await SlotsAsync(spaceId, rekey.ScopeId, rekey.ScopeId == space.SpaceId, ct);
        var slot = slots.SingleOrDefault(s => s.ScopeId == scopeId && s.Kind == kind)
            ?? throw new SpaceException(400, "invalid_slot");
        // Early answer; the commit checks every slot again.
        if (slot.Version != baseVersion) throw new SpaceException(409, "version_conflict", Conflict(slot));

        var staged = rekey.Blobs.SingleOrDefault(b => b.ScopeId == scopeId && b.Kind == kind);
        if (staged is null)
        {
            staged = new SpaceRekeyBlob { RekeyId = rekeyId, ScopeId = scopeId, Kind = kind };
            db.SpaceRekeyBlobs.Add(staged);
        }
        staged.BaseVersion = baseVersion;
        staged.Ciphertext = ciphertext;
        staged.StagedAt = clock.GetUtcNow();
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);
    }

    /// <summary>
    /// A17 commit, ONE transaction under the space row lock: membership
    /// unchanged since begin, every slot staged at its current version ->
    /// blobs replaced, key epoch row stored, epoch moved, RekeyPending
    /// cleared, the caller's invites re-wrapped (others go stale), and for a
    /// visibility change the channel switched (private to open also adds
    /// every human member, refused atomically otherwise).
    /// </summary>
    public async Task<RekeyCommitResponse> CommitAsync(Guid spaceId, Guid rekeyId, RekeyCommitRequest request,
        SpaceCaller caller, SpaceChangeBatch batch, CancellationToken ct)
    {
        if (request.MemberVersion is not { } memberVersion) throw new SpaceException(400, "invalid_request");
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        // Identity fence first (ChannelMutationService.ShareListLockAsync).
        await channels.ShareListLockAsync(ct);
        var space = await channels.LockSpaceAsync(spaceId, caller, ct);
        var role = await spaces.RoleOr404Async(spaceId, caller.Identity, ct);
        var rekey = await OwnRekeyAsync(spaceId, rekeyId, caller, ct);
        var scope = await ScopeAsync(space, rekey.ScopeId, ct);
        var target = rekey.TargetVisibility;
        var toOpen = target == Group.VisibilityOpen;
        var signerRole = await RotatorRoleAsync(scope, target, caller, role, ct);

        // Exactly one of two rotators wins: the loser finds the epoch moved
        // (or the channel already converted) and does nothing more.
        // A plain private rotation whose channel became open, or a
        // conversion that already happened, is stale too.
        var visibilityMoved = !scope.IsSpace && (target is null
            ? scope.Channel!.Visibility != Group.VisibilityPrivate
            : scope.Channel!.Visibility == target);
        if (visibilityMoved || rekey.Epoch != TargetEpoch(space, scope, target))
            throw new SpaceException(409, "stale_key_epoch");
        // Begin validated the target, but the default channel can move onto
        // this channel between begin and commit; it must stay open.
        if (target == Group.VisibilityPrivate && rekey.ScopeId == space.DefaultChannelId)
            throw new SpaceException(409, "default_channel");
        if (toOpen && space.RekeyPending) throw new SpaceException(409, "rekey_pending");
        // A removal since begin is final for this rekey: K' may have reached
        // the removed identity, so a retry with the latest MemberVersion must
        // fail too (the client restarts the rotation with a new key).
        if (rekey.MemberRemoved)
            throw new SpaceException(409, "membership_changed",
                new Dictionary<string, object?> { ["memberVersion"] = space.MemberVersion, ["removed"] = true });
        if (memberVersion != space.MemberVersion)
            throw new SpaceException(409, "membership_changed",
                new Dictionary<string, object?> { ["memberVersion"] = space.MemberVersion, ["removed"] = false });

        var slots = await SlotsAsync(spaceId, rekey.ScopeId, scope.IsSpace, ct);
        var missing = slots.Where(s => !rekey.Blobs.Any(b => b.ScopeId == s.ScopeId && b.Kind == s.Kind))
            .Select(s => new RekeySlotDto(s.ScopeId, s.Kind, s.Version)).ToList();
        if (missing.Count > 0)
            throw new SpaceException(409, "rekey_incomplete", new Dictionary<string, object?> { ["missing"] = missing });
        foreach (var slot in slots)
        {
            var staged = rekey.Blobs.Single(b => b.ScopeId == slot.ScopeId && b.Kind == slot.Kind);
            if (staged.BaseVersion != slot.Version)
                throw new SpaceException(409, "version_conflict", new Dictionary<string, object?>
                {
                    ["scopeId"] = slot.ScopeId, ["kind"] = slot.Kind, ["current"] = ToDto(slot)
                });
        }

        var rewraps = request.Invites ?? [];
        if (rewraps.Count > 0 && !scope.IsSpace) throw new SpaceException(400, "invalid_request");
        var wrapped = rewraps.Select(i => (Id: i.InviteId, Key: SpaceInviteService.ParseWrappedKey(i.WrappedKey)))
            .ToList();

        var now = clock.GetUtcNow();
        foreach (var slot in slots)
        {
            var staged = rekey.Blobs.Single(b => b.ScopeId == slot.ScopeId && b.Kind == slot.Kind);
            slot.Version = staged.BaseVersion + 1;
            (slot.KeyKind, slot.KeyEpoch) = scope.IsSpace
                ? (slot.ScopeId == spaceId ? SpaceBlob.KeyKindSpace : SpaceBlob.KeyKindOpen, rekey.Epoch)
                : (toOpen ? SpaceBlob.KeyKindOpen : SpaceBlob.KeyKindPrivate, rekey.Epoch);
            slot.UpdatedBy = caller.Device;
            slot.AuthorRole = SlotAuthorRole(slot, role, caller);
            slot.UpdatedAt = now;
            slot.Ciphertext = staged.Ciphertext;
        }

        if (rekey.Commitment is { } commitment)
            db.SpaceKeyEpochs.Add(new SpaceKeyEpoch
            {
                SpaceId = spaceId, ScopeId = rekey.ScopeId, Epoch = rekey.Epoch, Commitment = commitment,
                Signature = rekey.Signature!, SignerDeviceId = caller.Device, SignerRole = signerRole, CreatedAt = now
            });

        if (scope.IsSpace)
        {
            space.KeyEpoch = rekey.Epoch;
            space.RekeyPending = false;
            space.RekeyPendingSince = null;
            // Only the rotator's own invites carry the new key; the others are
            // stale (KeyEpoch behind) until their creators re-wrap them (A15).
            var ids = wrapped.Select(w => w.Id).ToList();
            var own = await db.SpaceInvites.Where(i => i.SpaceId == spaceId && ids.Contains(i.InviteId)
                && i.CreatedBy == caller.Identity && i.RevokedAt == null).ToListAsync(ct);
            foreach (var invite in own)
            {
                invite.WrappedKey = wrapped.First(w => w.Id == invite.InviteId).Key;
                invite.KeyEpoch = rekey.Epoch;
            }
        }
        else
        {
            var group = scope.Channel!;
            group.RekeyPending = false;
            group.RekeyPendingSince = null;
            if (toOpen)
            {
                // Groups.KeyEpoch is kept (never reset): a later conversion
                // back to private continues above it (AC-A24).
                group.Visibility = Group.VisibilityOpen;
                await channels.EnterAllHumansAsync(space, group, ct);
                space.MemberVersion++;
            }
            else
            {
                group.KeyEpoch = rekey.Epoch;
                if (target == Group.VisibilityPrivate) group.Visibility = Group.VisibilityPrivate;
            }
        }

        db.SpaceRekeys.Remove(rekey);
        await db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        if (toOpen)
        {
            batch.Add(await channels.SpaceIdentitiesAsync(spaceId, ct), spaceId, "channels", rekey.ScopeId);
            batch.GroupChanged(rekey.ScopeId);
        }
        else
        {
            await AddScopeEventAsync(spaceId, scope, "key", batch, ct);
            if (target is not null) batch.GroupChanged(rekey.ScopeId);
        }
        return new RekeyCommitResponse(rekey.ScopeId, rekey.Epoch, space.MemberVersion);
    }

    /// <summary>
    /// The role a re-sealed slot is recorded under: owner or admin as
    /// themselves; a channel manager (plain member) as "manager", and a bot
    /// rotator of a canvas as "bot". A manager may write its channel's
    /// canvas also under canvasEdit "admins" (WriteRoleAsync), so a canvas
    /// it re-seals here is one it was allowed to write: readers accept the
    /// role "manager" for a channel canvas in both settings.
    /// </summary>
    private static string SlotAuthorRole(SpaceBlob slot, string role, SpaceCaller caller)
    {
        if (ChannelMutationService.IsSpaceAdmin(role)) return role;
        return slot.Kind == SpaceBlob.KindCanvas && caller.IsBot ? "bot" : "manager";
    }
}

// ---------------------------------------------------------------------------
// Wire shapes (A17-A19). Binary values are base64.
// ---------------------------------------------------------------------------

public record BlobDto(long Version, string KeyKind, int KeyEpoch, Guid UpdatedBy, string AuthorRole,
    DateTimeOffset UpdatedAt, string Ciphertext);
public record PutBlobRequest(long? BaseVersion, int? KeyEpoch, string? Ciphertext, string? KeyKind = null);
public record BlobWriteResponse(long Version, int KeyEpoch, Guid UpdatedBy, string AuthorRole, DateTimeOffset UpdatedAt);
public record RekeyBeginRequest(Guid? ScopeId, int? Epoch, KeyProofRequest? Key, string? TargetVisibility);
public record RekeySlotDto(Guid ScopeId, string Kind, long Version);
public record RekeyBeginResponse(Guid RekeyId, long MemberVersion, List<RekeySlotDto> Slots, DateTimeOffset ExpiresAt);
public record StageBlobRequest(long? BaseVersion, string? Ciphertext);
public record RekeyInviteRewrap(Guid InviteId, string? WrappedKey);
public record RekeyCommitRequest(long? MemberVersion, List<RekeyInviteRewrap>? Invites);
public record RekeyCommitResponse(Guid ScopeId, int Epoch, long MemberVersion);
