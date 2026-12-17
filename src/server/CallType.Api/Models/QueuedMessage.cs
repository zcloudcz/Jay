// ---------------------------------------------------------------------------
// QueuedMessage.cs — Encrypted message waiting for delivery
// ---------------------------------------------------------------------------
// The server acts as a store-and-forward relay. Messages are opaque
// encrypted blobs (EncryptedBody) — the server cannot read them. They sit
// in the queue until the recipient device acknowledges persistence; the
// server then wipes ciphertext but retains deduplication metadata until expiry.
// ExpiresAt also bounds storage for abandoned devices.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class QueuedMessage
{
    /// <summary>
    /// Server-assigned surrogate key, auto-incremented. Provides a total
    /// order for delivery within a recipient's queue.
    /// </summary>
    public long Id { get; set; }
    public Guid MessageId { get; set; } = Guid.NewGuid();
    public Guid? GroupId { get; set; }
    public DateTimeOffset? AcknowledgedAt { get; set; }

    /// <summary>
    /// The DeviceId of the intended recipient. Indexed together with
    /// CreatedAt to support efficient "fetch all pending messages" queries.
    /// </summary>
    public Guid RecipientId { get; set; }

    /// <summary>
    /// The DeviceId of the sender. Stored so the recipient can route the
    /// decrypted payload to the correct conversation.
    /// </summary>
    public Guid SenderId { get; set; }

    /// <summary>
    /// The full encrypted message payload (Signal protocol ciphertext).
    /// The server treats this as an opaque blob — it never decrypts it.
    /// </summary>
    public byte[] EncryptedBody { get; set; } = [];

    public DateTimeOffset CreatedAt { get; set; }

    /// <summary>
    /// Set by the checked relays (MessengerHub.IdentityBound.cs for another
    /// member's device, MessengerHub.OwnDevice.cs for an own device): the
    /// identity (primary device id) the sender addressed through
    /// <see cref="RecipientId"/>. Such a row is handed out only while the
    /// recipient still is a device of that identity, and it is deleted when
    /// the device is removed from the identity's list. Null for every other
    /// message. The server still cannot read the body; this only says "this
    /// copy was meant for a device of identity X".
    /// </summary>
    public Guid? BoundIdentityId { get; set; }

    /// <summary>
    /// After this timestamp the message is eligible for garbage collection.
    /// Prevents unbounded storage growth from abandoned devices.
    /// </summary>
    public DateTimeOffset ExpiresAt { get; set; }
}
