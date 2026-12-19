// ---------------------------------------------------------------------------
// MessageEndpoints.cs - Pull the device's pending messages without the hub
// ---------------------------------------------------------------------------
// Background sync (spec 2026-12-19-background-sync): an app woken by a push
// fetches and acknowledges its queued messages over plain HTTP.
//
// WHY not the hub: a hub connection registers the device as online. A
// background connection would then take live messages and call offers away
// from push and ring, and a connection that dies silently keeps the device
// "online" for the keep-alive timeout, during which nothing is pushed. These
// endpoints only read and acknowledge; the device stays offline for the hub,
// so every later message still triggers its push.
//
// The caller device always comes from the JWT: a device can only ever read
// and acknowledge its own queue.
// ---------------------------------------------------------------------------

using System.Security.Claims;
using CallType.Api.Services;

namespace CallType.Api.Endpoints;

public static class MessageEndpoints
{
    public const int MaxPageSize = 50;
    public const int MaxAckItems = 100;

    public sealed record AckItem(Guid SenderId, Guid MessageId);

    public sealed record AckRequest(List<AckItem>? Items);

    public static WebApplication MapMessageEndpoints(this WebApplication app)
    {
        app.MapGet("/messages/pending", Pending).RequireAuthorization().RequireRateLimiting("api");
        app.MapPost("/messages/ack", Acknowledge).RequireAuthorization().RequireRateLimiting("api");
        return app;
    }

    private static IResult Invalid(string detail) => Results.Problem(title: "Invalid request", detail: detail,
        statusCode: StatusCodes.Status400BadRequest,
        extensions: new Dictionary<string, object?> { ["error"] = "invalid_request" });

    private static async Task<IResult> Pending(string? after, int? limit, ClaimsPrincipal user,
        MessageQueueService queue, DeviceListService deviceLists, CancellationToken ct)
    {
        var caller = AccountEndpoints.CallerDeviceId(user);
        if (caller is null) return Results.Unauthorized();
        var size = limit ?? MaxPageSize;
        if (size is < 1 or > MaxPageSize) return Invalid($"limit must be 1..{MaxPageSize}.");
        long afterId = 0;
        // The cursor is opaque to the client; here it is the queue row id.
        if (!string.IsNullOrEmpty(after) && (!long.TryParse(after, System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out afterId) || afterId < 0))
            return Invalid("after must be a cursor returned by this endpoint.");

        var (messages, more) = await queue.PendingPageAsync(caller.Value, afterId, size, ct);
        // Same hint as the hub replay: ONE query for all distinct senders.
        var primaries = await deviceLists.PrimariesOfManyAsync(
            messages.Select(m => m.SenderId).Distinct().ToList(), ct);
        return Results.Ok(new
        {
            // Field names equal the hub's ReceiveMessage, so the app feeds
            // the same map into the same inbox entry.
            messages = messages.Select(m => new
            {
                cursor = m.Id.ToString(System.Globalization.CultureInfo.InvariantCulture),
                messageId = m.MessageId,
                senderId = m.SenderId,
                senderPrimaryId = primaries.GetValueOrDefault(m.SenderId, m.SenderId),
                encryptedBody = Convert.ToBase64String(m.EncryptedBody),
                createdAt = m.CreatedAt,
                groupId = m.GroupId,
            }),
            more,
        });
    }

    private static async Task<IResult> Acknowledge(AckRequest request, ClaimsPrincipal user,
        MessageQueueService queue, CancellationToken ct)
    {
        var caller = AccountEndpoints.CallerDeviceId(user);
        if (caller is null) return Results.Unauthorized();
        if (request.Items is not { Count: >= 1 and <= MaxAckItems } items)
            return Invalid($"items must hold 1..{MaxAckItems} entries.");
        if (items.Any(i => i is null || i.SenderId == Guid.Empty || i.MessageId == Guid.Empty))
            return Invalid("senderId and messageId must be non-empty UUIDs.");
        // Idempotent like the hub's AcknowledgeMessage: an entry that is
        // unknown or already acknowledged changes nothing.
        foreach (var item in items)
            await queue.AcknowledgeAsync(caller.Value, item.SenderId, item.MessageId, ct);
        return Results.NoContent();
    }
}
