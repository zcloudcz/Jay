// ---------------------------------------------------------------------------
// MessengerHub.IdentityBound.cs - a reliable silent send to a device OF A
// NAMED IDENTITY only
// ---------------------------------------------------------------------------
// Spec 2026-12-17-any-device-management ("Keys for other members"), spaces
// arch-spaces-channels.md 5.4. A space or channel key for another member
// goes to that member's devices. The sender picks them from its STORED copy
// of the member's device list, which can be behind: the member revoked a
// device since. The plain single-device relay stores for any device id, so
// the key would reach the revoked device. Only the server knows the list as
// it is NOW, and only the server sees a send and a list write in one order,
// so the rule is enforced here, like for own devices (MessengerHub.OwnDevice).
//
// SendReliableIdentityDeviceMessageSilent(recipientIdentityId,
// recipientDeviceId, messageId, body): stored and delivered like
// SendReliableMessageSilent (never a push; same business and block rules;
// the bot inbound policy additionally admits an identity that shares a
// space with the bot, see below), but only while recipientDeviceId is a device of
// recipientIdentityId in the current device lists (the identity itself, or
// one of its listed companions). Otherwise HubException
// `not_identity_device` and nothing is stored.
//
// A device gets a key only when BOTH agree: the sender encrypted for it
// (it is in the list the sender verified) and the server still has it in
// that identity's list. A stale sender cannot add a reader, and the server
// cannot make a sender encrypt for a device it did not verify.
//
// WHY no race: check, insert and live delivery run in one transaction that
// holds the device-list write lock in SHARED mode (PUT device-list holds it
// exclusively). A list write commits either before the check (refused) or
// after the delivery. The stored row records the identity it was bound to
// (QueuedMessage.BoundIdentityId): a revocation deletes it in its own
// transaction, and the replay hands it out only while the binding holds,
// checked under the same lock right before the copy leaves
// (MessengerHub.SendPendingAsync).
//
// The server cannot see what the envelope holds (E2E) and learns no space
// or scope from this call: it is a relay with a stricter recipient rule,
// chosen by the app for `space-key` messages. An old server answers "Failed
// to invoke"; the app then sends the key to the member's primary only.
// ---------------------------------------------------------------------------

using Microsoft.AspNetCore.SignalR;
using Microsoft.EntityFrameworkCore;

namespace CallType.Api.Hubs;

public partial class MessengerHub
{
    public async Task SendReliableIdentityDeviceMessageSilent(Guid recipientIdentityId, Guid recipientDeviceId,
        Guid messageId, string encryptedBodyBase64)
    {
        var ct = Context.ConnectionAborted;
        var sender = GetCallerDeviceId() ?? throw new HubException("Invalid device identity");
        var body = DecodePayload(encryptedBodyBase64);
        await using var transaction = await db.Database.BeginTransactionAsync(ct);
        // First statement of the transaction (lock order, see ShareListLockAsync).
        await deviceLists.ShareListLockAsync(ct);
        var (senderPrimary, recipientPrimary) = await deviceLists.PrimariesOfAsync(sender, recipientDeviceId, ct);
        // The named identity must be a primary that exists, and the device
        // must be it or one of its companions RIGHT NOW. A device in no list
        // resolves to itself, so an unlinked device only ever matches its
        // own id, never its former primary.
        if (sender == recipientDeviceId || recipientPrimary != recipientIdentityId
            || !await db.Devices.AnyAsync(d => d.DeviceId == recipientDeviceId, ct))
        {
            // Ids only: the body is opaque and must never reach a log.
            Context.GetHttpContext()?.RequestServices.GetRequiredService<ILogger<MessengerHub>>()
                .LogWarning("Identity-bound send refused: {Recipient} is not a device of {Identity} (sender {Sender})",
                    recipientDeviceId, recipientIdentityId, sender);
            throw new HubException("not_identity_device");
        }
        // Business policy, over the two identities resolved ABOVE, under the
        // lock, and without the pair cache.
        //
        // WHY here and not as the first statement of the method (review 10):
        // before the lock the check saw the identities of that moment. A
        // link that committed while this call waited for the lock could
        // turn the sender (or the recipient) into a device of an enrolled
        // employee, and the key was then stored for a pair the organization
        // forbids. Everything this relay decides about "who is who" comes
        // from the one mapping the lock holds still. The cache is keyed by
        // raw device pair and may be older than the link, so it is skipped;
        // key messages are rare.
        if (!await communicationPolicy.IsAllowedBetweenIdentitiesAsync(senderPrimary, recipientPrimary, ct))
            throw new HubException("business_conversation_required");
        // Bot inbound policy and user block: not stored, not delivered, same
        // ack as a success (no oracle), like the plain relay, with ONE
        // difference: a bot in mode "owners" also takes this send from an
        // identity it shares a space with. This relay carries space and
        // channel keys; under the plain 1:1 rule a key from a rotating
        // admin who is no owner of the bot was dropped here while the
        // sender counted it as delivered (BotInboundPolicy.SharesSpaceAsync
        // has the full reason). The bot's ordinary 1:1 restriction is
        // untouched: every other relay keeps the strict rule, and the bot
        // runtime reads nothing but key messages from such a peer.
        if (await BotBlockedAsync(senderPrimary, [recipientDeviceId], null, spacePeersAdmitted: true) is { Count: > 0 })
            return;
        if (await UserBlockedAsync(senderPrimary, [recipientDeviceId]) is { Count: > 0 })
            return;
        var message = await queueService.EnqueueReliableAsync(recipientDeviceId, sender, messageId, body,
            cancellationToken: ct, boundIdentityId: recipientIdentityId);
        // Inside the transaction on purpose: the lock is still held, so the
        // recipient still belongs to the identity when the message leaves.
        await DeliverAsync(message, senderPrimary, push: false);
        await transaction.CommitAsync(ct);
    }
}
