using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;
using CallType.Api.Models;

namespace CallType.Api.Services;

public class DequeuedMessage
{
    public long Id { get; set; }
    public Guid MessageId { get; set; }
    public Guid SenderId { get; set; }
    public Guid? GroupId { get; set; }
    public byte[] EncryptedBody { get; set; } = [];
    public DateTimeOffset CreatedAt { get; set; }
    /// <summary>See <see cref="QueuedMessage.BoundIdentityId"/>.</summary>
    public Guid? BoundIdentityId { get; set; }
}

public class MessageQueueService(AppDbContext db)
{
    private static readonly TimeSpan MessageTtl = TimeSpan.FromDays(30);

    public async Task EnqueueAsync(Guid recipientId, Guid senderId, byte[] encryptedBody)
        => await EnqueueReliableAsync(recipientId, senderId, Guid.NewGuid(), encryptedBody);

    public async Task<QueuedMessage> EnqueueReliableAsync(Guid recipientId, Guid senderId,
        Guid messageId, byte[] encryptedBody, Guid? groupId = null, CancellationToken cancellationToken = default,
        Guid? boundIdentityId = null)
    {
        if (recipientId == Guid.Empty || senderId == Guid.Empty || messageId == Guid.Empty)
            throw new ArgumentException("Device and message IDs must be non-empty UUIDs");
        var now = DateTimeOffset.UtcNow;
        var expiresAt = now + MessageTtl;
        // The unique key plus ON CONFLICT makes concurrent sender retries idempotent.
        await db.Database.ExecuteSqlInterpolatedAsync($"""
            INSERT INTO "QueuedMessages" ("RecipientId", "SenderId", "MessageId", "GroupId", "EncryptedBody", "CreatedAt", "ExpiresAt", "BoundIdentityId")
            VALUES ({recipientId}, {senderId}, {messageId}, {groupId}, {encryptedBody}, {now}, {expiresAt}, {boundIdentityId})
            ON CONFLICT ("RecipientId", "SenderId", "MessageId") DO NOTHING
            """, cancellationToken);
        return await db.QueuedMessages.AsNoTracking().SingleAsync(m =>
            m.RecipientId == recipientId && m.SenderId == senderId && m.MessageId == messageId, cancellationToken);
    }

    // Retain the legacy method name for callers; fetching no longer removes messages.
    public async Task<List<DequeuedMessage>> DequeueAsync(Guid recipientId, CancellationToken cancellationToken = default)
    {
        var now = DateTimeOffset.UtcNow;
        await db.QueuedMessages.Where(m => m.RecipientId == recipientId && m.ExpiresAt <= now)
            .ExecuteDeleteAsync(cancellationToken);
        // Identity-bound copies (space keys for a member's device) are for a
        // device OF THAT IDENTITY. The queue is the second delivery point:
        // a copy accepted while the device was linked must not be collected
        // after it was removed. PUT device-list deletes such rows in its own
        // transaction; this covers every other way a device leaves an
        // identity (a deleted primary). One statement, so it sees one state
        // of the lists. This is cleanup only: the batch fetched below can be
        // overtaken by a revocation before it is sent, so the hub checks
        // every bound row once more under the list lock right before it
        // leaves (MessengerHub.SendPendingAsync, BindingHoldsAsync).
        await db.QueuedMessages
            .Where(m => m.RecipientId == recipientId && m.BoundIdentityId != null && m.AcknowledgedAt == null
                && m.BoundIdentityId != (db.DeviceListMembers.Where(l => l.DeviceId == recipientId)
                    .Select(l => (Guid?)l.PrimaryDeviceId).FirstOrDefault() ?? recipientId))
            .ExecuteDeleteAsync(cancellationToken);
        return await db.QueuedMessages.AsNoTracking()
            .Where(m => m.RecipientId == recipientId && m.AcknowledgedAt == null && m.ExpiresAt > now)
            .OrderBy(m => m.CreatedAt).ThenBy(m => m.Id)
            .Select(m => new DequeuedMessage { Id = m.Id, MessageId = m.MessageId,
                SenderId = m.SenderId, GroupId = m.GroupId, EncryptedBody = m.EncryptedBody, CreatedAt = m.CreatedAt,
                BoundIdentityId = m.BoundIdentityId })
            .ToListAsync(cancellationToken);
    }

    /// <summary>
    /// Whether a bound row fetched by <see cref="DequeueAsync"/> may still be
    /// handed to <paramref name="recipientId"/>: it exists, is unread, and
    /// the recipient is a device of the identity the row names. The caller
    /// holds the device-list write lock (shared) from before this check
    /// until the message has left, so the answer cannot go stale in
    /// between. One statement, one state of the lists.
    /// </summary>
    public Task<bool> BindingHoldsAsync(long id, Guid recipientId, CancellationToken cancellationToken = default) =>
        db.QueuedMessages.AnyAsync(m => m.Id == id && m.RecipientId == recipientId && m.AcknowledgedAt == null
            && m.BoundIdentityId == (db.DeviceListMembers.Where(l => l.DeviceId == recipientId)
                .Select(l => (Guid?)l.PrimaryDeviceId).FirstOrDefault() ?? recipientId), cancellationToken);

    public Task<int> AcknowledgeAsync(Guid recipientId, Guid senderId, Guid messageId,
        CancellationToken cancellationToken = default)
    {
        // Ciphertext is removed only on recipient acknowledgement. Keep a small
        // receipt until TTL so a sender retry cannot resurrect delivered content.
        return db.QueuedMessages.Where(m => m.RecipientId == recipientId && m.SenderId == senderId
                && m.MessageId == messageId && m.AcknowledgedAt == null)
            .ExecuteUpdateAsync(setters => setters.SetProperty(m => m.AcknowledgedAt, DateTimeOffset.UtcNow)
                .SetProperty(m => m.EncryptedBody, Array.Empty<byte>()), cancellationToken);
    }
}
