// ---------------------------------------------------------------------------
// CallEndpoints.cs - Decline a ringing call without the hub
// ---------------------------------------------------------------------------
// Spec 2026-11-06-call-ringing R7 and 2026-12-21-call-ring-fix-and-bug-report
// (C5): an Android app that was swiped away shows the incoming call from the
// ring push in a background isolate. "Decline" there has no app and no hub.
//
// WHY not the hub (same reason as MessageEndpoints): a hub connection made
// only to decline registers the device as online, takes the queued messages
// and the next call offers away from push and ring, and competes with the
// app's own connection when the app starts at that moment. This endpoint only
// removes the pending call and tells the caller; the device stays offline.
//
// The callee always comes from the JWT: a device declines only calls that
// ring on itself.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using CallType.Api.Hubs;
using CallType.Api.Services;
using Microsoft.AspNetCore.SignalR;

namespace CallType.Api.Endpoints;

public static class CallEndpoints
{
    public static WebApplication MapCallEndpoints(this WebApplication app)
    {
        app.MapPost("/calls/pending/{callId}/decline", Decline).RequireAuthorization().RequireRateLimiting("api");
        return app;
    }

    /// <summary>
    /// 204 also when nothing is pending for the id (already declined over the
    /// hub, cancelled, timed out): the answer must not tell a device which
    /// call ids exist, and a retry is safe.
    /// </summary>
    private static async Task<IResult> Decline(string callId, ClaimsPrincipal user, PendingCallStore pendingCalls,
        IHubContext<MessengerHub> hub, CancellationToken ct)
    {
        var caller = AccountEndpoints.CallerDeviceId(user);
        if (caller is null) return Results.Unauthorized();
        await MessengerHub.DeclinePendingCallAsync(pendingCalls, hub.Clients, caller.Value, callId, ct);
        return Results.NoContent();
    }
}
