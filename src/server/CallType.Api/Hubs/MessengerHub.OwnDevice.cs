// ---------------------------------------------------------------------------
// MessengerHub.OwnDevice.cs - a reliable silent send to an OWN device only
// ---------------------------------------------------------------------------
// Spaces arch-spaces-channels.md 5.4. A space key opens everything in the
// space, and a device pushes it to the other devices of its own identity
// (a companion linked later). The sender checks its verified device list
// first, but that check and the send are two steps: the primary can revoke
// a companion in between, and the plain single-device relay would still
// hand the key over. Only the server sees the send and the list write in
// one order, so the rule is enforced here.
//
// SendReliableOwnDeviceMessageSilent(recipientDeviceId, messageId, body):
// stored and delivered like SendReliableMessageSilent (never a push), but
// only while sender and recipient are devices of ONE identity in the
// current device lists; otherwise HubException `not_own_device` and nothing
// is stored.
//
// WHY no race: the check, the insert and the live delivery run in one
// transaction that holds the device-list write lock in SHARED mode
// (DeviceListEndpoints.ListWriteLockKey; PUT device-list takes it
// exclusively). A list write therefore commits either before the check
// (rejected here) or after the delivery. The stored row records the
// identity (QueuedMessage.BoundIdentityId): a revocation deletes what is
// still queued for the removed device in its own transaction
// (DeviceListEndpoints.PutDeviceList), whoever of the identity sent it and
// whether that sender is still listed, and the replay hands it out only
// while the binding holds (MessengerHub.SendPendingAsync). Shared, so
// own-device sends of different users never wait for each other.
//
// The server cannot see what the envelope holds (E2E): the method is a
// relay with a stricter recipient rule, the app chooses it for `space-key`
// messages to its own identity. An old server answers "Failed to invoke";
// the app then sends nothing (no fallback to the unchecked relay) and the
// new device asks for its keys instead.
// ---------------------------------------------------------------------------

using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Endpoints;

namespace CallType.Api.Hubs;

public partial class MessengerHub
{
    public async Task SendReliableOwnDeviceMessageSilent(Guid recipientDeviceId, Guid messageId,
        string encryptedBodyBase64)
    {
        var ct = Context.ConnectionAborted;
        var sender = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        var body = DecodePayload(encryptedBodyBase64);
        await using var transaction = await db.Database.BeginTransactionAsync(ct);
        // The key is a compile-time constant, not user input.
        await db.Database.ExecuteSqlRawAsync(
            $"SELECT pg_advisory_xact_lock_shared({DeviceListEndpoints.ListWriteLockKey})", ct);
        var (senderPrimary, recipientPrimary) = await deviceLists.PrimariesOfAsync(sender, recipientDeviceId, ct);
        if (sender == recipientDeviceId || senderPrimary != recipientPrimary)
        {
            // Ids only: the body is opaque and must never reach a log.
            Context.GetHttpContext()?.RequestServices.GetRequiredService<ILogger<MessengerHub>>()
                .LogWarning("Own-device send refused: {Sender} and {Recipient} are not one identity",
                    sender, recipientDeviceId);
            throw new HubException("not_own_device");
        }
        // Bound to the identity, like the identity-bound relay: the stored
        // copy then goes with the RECIPIENT's membership alone. Without it a
        // revocation could only match "sent by a device still on the list",
        // and a copy queued by companion A survived when A was revoked
        // first and the recipient afterwards.
        var message = await queueService.EnqueueReliableAsync(recipientDeviceId, sender, messageId, body,
            cancellationToken: ct, boundIdentityId: senderPrimary);
        // Inside the transaction on purpose: the lock is still held, so the
        // recipient is still an own device when the message leaves. A commit
        // that fails afterwards only loses the stored copy of a message the
        // device already has.
        await DeliverAsync(message, senderPrimary, push: false);
        await transaction.CommitAsync(ct);
    }
}
