// ---------------------------------------------------------------------------
// DeviceList.cs - multi-device: the signed list of an identity's companions
// ---------------------------------------------------------------------------
// The server is storage and routing only. Payload + Signature are the exact
// bytes the primary device signed; clients verify them, the server never
// does and is never trusted to. DeviceListMember is derived from the payload
// on every write and exists purely so the hub can answer "which devices
// belong to this identity" without parsing JSON on the hot path.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class DeviceList
{
    public Guid PrimaryDeviceId { get; set; }

    /// <summary>Only grows. Also the EF concurrency token (two writers race, one gets 409).</summary>
    public int Version { get; set; }

    public byte[] Payload { get; set; } = [];
    public byte[] Signature { get; set; } = [];
    public DateTimeOffset UpdatedAt { get; set; }

    public List<DeviceListMember> Members { get; set; } = [];
}

public class DeviceListMember
{
    /// <summary>Primary key: a device is a companion of at most one identity.</summary>
    public Guid DeviceId { get; set; }

    public Guid PrimaryDeviceId { get; set; }

    /// <summary>
    /// True when this device held member rows of ordinary groups as an
    /// identity of its own and they moved to the identity at the link
    /// (DeviceListEndpoints.MoveGroupRowsToIdentityAsync, or the 1.5.0 data
    /// migration). The move made the hub require this device from every
    /// sender of those groups; a sender on an app before 1.5.0 that knows
    /// the device as a contact cannot verify the list that names it and
    /// would be refused for good. The hub lets such a sender leave the
    /// device out (MessengerHub.FanoutAsync). Gone with the row at unlink
    /// and set again at the next link from <see cref="Device.FormerIdentity"/>,
    /// which keeps the history (review 16).
    /// </summary>
    public bool FormerIdentity { get; set; }
}
