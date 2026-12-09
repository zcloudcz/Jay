// ---------------------------------------------------------------------------
// SpaceEndpoints.Keys.cs - invites (A14-A16), staged rekey (A17), blobs (A18, A19)
// ---------------------------------------------------------------------------
// Contract: docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md
// 3.2. Logic lives in SpaceInviteService and SpaceKeyService; these handlers
// only bind, resolve the caller and publish the collected hub events after
// the commit (RunAsync). Preview and join use the stricter "auth" rate policy
// (10 per minute per IP): an invite id plus a guessed token is a credential.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using CallType.Api.Services;

namespace CallType.Api.Endpoints;

public static partial class SpaceEndpoints
{
    private static void MapSpaceKeyEndpoints(WebApplication app)
    {
        app.MapPost("/spaces/{spaceId:guid}/invites", CreateInvite).RequireAuthorization().RequireRateLimiting("api");
        app.MapGet("/spaces/{spaceId:guid}/invites", ListInvites).RequireAuthorization().RequireRateLimiting("api");
        app.MapDelete("/spaces/{spaceId:guid}/invites/{inviteId:guid}", RevokeInvite)
            .RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/spaces/{spaceId:guid}/invites/{inviteId:guid}/key", RewrapInvite)
            .RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/spaces/invites/preview", PreviewInvite).RequireAuthorization().RequireRateLimiting("auth");
        app.MapPost("/spaces/join", JoinSpace).RequireAuthorization().RequireRateLimiting("auth");

        app.MapPost("/spaces/{spaceId:guid}/rekey", BeginRekey).RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/spaces/{spaceId:guid}/rekey/{rekeyId:guid}/blobs/{scopeId:guid}/{kind}", StageRekeyBlob)
            .RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/spaces/{spaceId:guid}/rekey/{rekeyId:guid}/commit", CommitRekey)
            .RequireAuthorization().RequireRateLimiting("api");

        app.MapGet("/spaces/{spaceId:guid}/blobs/{scopeId:guid}/{kind}", GetBlob)
            .RequireAuthorization().RequireRateLimiting("api");
        app.MapPut("/spaces/{spaceId:guid}/blobs/{scopeId:guid}/{kind}", PutBlob)
            .RequireAuthorization().RequireRateLimiting("api");
    }

    // ----- A14-A16 invites -----

    private static Task<IResult> CreateInvite(Guid spaceId, CreateSpaceInviteRequest request, ClaimsPrincipal user,
        SpaceService spaces, SpaceInviteService invites, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ =>
        {
            var invite = await invites.CreateAsync(spaceId, request, await spaces.CallerAsync(user, ct), ct);
            return Results.Created($"/spaces/{spaceId}/invites/{invite.InviteId}", invite);
        });

    private static Task<IResult> ListInvites(Guid spaceId, ClaimsPrincipal user, SpaceService spaces,
        SpaceInviteService invites, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ => Results.Ok(await invites.ListAsync(spaceId, await spaces.CallerAsync(user, ct), ct)));

    private static Task<IResult> RevokeInvite(Guid spaceId, Guid inviteId, ClaimsPrincipal user, SpaceService spaces,
        SpaceInviteService invites, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ =>
        {
            await invites.RevokeAsync(spaceId, inviteId, await spaces.CallerAsync(user, ct), ct);
            return Results.NoContent();
        });

    private static Task<IResult> RewrapInvite(Guid spaceId, Guid inviteId, RewrapInviteRequest request,
        ClaimsPrincipal user, SpaceService spaces, SpaceInviteService invites, ChannelMutationService channels,
        CancellationToken ct) =>
        RunAsync(channels, async _ => Results.Ok(
            await invites.RewrapAsync(spaceId, inviteId, request, await spaces.CallerAsync(user, ct), ct)));

    private static Task<IResult> PreviewInvite(InviteAccessRequest request, ClaimsPrincipal user, SpaceService spaces,
        SpaceInviteService invites, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ => Results.Ok(await invites.PreviewAsync(request, await spaces.CallerAsync(user, ct), ct)));

    private static Task<IResult> JoinSpace(InviteAccessRequest request, ClaimsPrincipal user, SpaceService spaces,
        SpaceInviteService invites, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async batch => Results.Ok(
            await invites.JoinAsync(request, await spaces.CallerAsync(user, ct), batch, ct)));

    // ----- A17 staged rekey -----

    private static Task<IResult> BeginRekey(Guid spaceId, RekeyBeginRequest request, ClaimsPrincipal user,
        SpaceService spaces, SpaceKeyService keys, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ =>
        {
            var begun = await keys.BeginAsync(spaceId, request, await spaces.CallerAsync(user, ct), ct);
            return Results.Created($"/spaces/{spaceId}/rekey/{begun.RekeyId}", begun);
        });

    private static Task<IResult> StageRekeyBlob(Guid spaceId, Guid rekeyId, Guid scopeId, string kind,
        StageBlobRequest request, ClaimsPrincipal user, SpaceService spaces, SpaceKeyService keys,
        ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ =>
        {
            await keys.StageAsync(spaceId, rekeyId, scopeId, kind, request, await spaces.CallerAsync(user, ct), ct);
            return Results.NoContent();
        });

    private static Task<IResult> CommitRekey(Guid spaceId, Guid rekeyId, RekeyCommitRequest request,
        ClaimsPrincipal user, SpaceService spaces, SpaceKeyService keys, ChannelMutationService channels,
        CancellationToken ct) =>
        RunAsync(channels, async batch => Results.Ok(
            await keys.CommitAsync(spaceId, rekeyId, request, await spaces.CallerAsync(user, ct), batch, ct)));

    // ----- A18, A19 blobs -----

    private static Task<IResult> GetBlob(Guid spaceId, Guid scopeId, string kind, ClaimsPrincipal user,
        SpaceService spaces, SpaceKeyService keys, ChannelMutationService channels, CancellationToken ct) =>
        RunAsync(channels, async _ => Results.Ok(
            await keys.GetBlobAsync(spaceId, scopeId, kind, await spaces.CallerAsync(user, ct), ct)));

    private static Task<IResult> PutBlob(Guid spaceId, Guid scopeId, string kind, PutBlobRequest request,
        ClaimsPrincipal user, SpaceService spaces, SpaceKeyService keys, ChannelMutationService channels,
        CancellationToken ct) =>
        RunAsync(channels, async batch => Results.Ok(
            await keys.PutBlobAsync(spaceId, scopeId, kind, request, await spaces.CallerAsync(user, ct), batch, ct)));
}
